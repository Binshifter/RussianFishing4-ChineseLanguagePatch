<#
.SYNOPSIS
  一条命令发布「俄罗斯钓鱼4 汉化补丁」新版本。

.DESCRIPTION
  做四件事：
    1. 校验版本号未被使用（tag 不存在）；
    2. 在 GitHub 创建 Release（tag = 版本号，如 v4.0.26001）；
    3. 把补丁 zip 作为 Release 附件上传，附件名统一为 rf4-chinese-patch.zip，
       这样 README 里的 releases/latest/download 固定链接永远指向最新版；
    4. 更新 README 里的版本号文字，提交并推送。
  补丁不再进入 Git 历史，因此不消耗 Git LFS 配额。

  凭据来自本机 Git 凭据管理器（git credential fill），脚本内不保存任何 token。

.PARAMETER Version
  版本号，建议与补丁内的版本一致，例如 v4.0.26001。

.PARAMETER ZipPath
  要发布的 zip。省略时自动取目录下修改时间最新的 *.zip。

.PARAMETER Proxy
  HTTP 代理，默认 http://127.0.0.1:7897；设为空字符串则直连。

.PARAMETER NoPush
  只做 Release 与本地 README 修改，不提交、不推送。

.EXAMPLE
  .\publish-release.ps1 -Version v4.0.26001

.EXAMPLE
  .\publish-release.ps1 -Version v4.0.26001 -ZipPath '.\1226 全区域游戏客户端汉化补丁.zip'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$ZipPath,
    [string]$AssetName = 'rf4-chinese-patch.zip',
    [string]$Proxy = 'http://127.0.0.1:7897',
    [switch]$NoPush
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Step($msg) { Write-Host "==> $msg" -ForegroundColor Cyan }
function Fail($msg) { Write-Host "!! $msg" -ForegroundColor Red; exit 1 }

if ($Version -notmatch '^v?\d+(\.\d+)*$') { Fail "版本号格式不对：$Version（示例：v4.0.26001）" }
if ($Version -notlike 'v*') { $Version = "v$Version" }

$repo = $PSScriptRoot
if (-not $repo) { $repo = (Get-Location).Path }
Set-Location -LiteralPath $repo
if (-not (Test-Path -LiteralPath (Join-Path $repo '.git'))) { Fail "当前目录不是 Git 仓库：$repo" }

# ---------- 解析仓库与远程 ----------
$remoteUrl = (git remote get-url origin 2>$null)
if (-not $remoteUrl) { Fail '没有配置 origin 远程' }
$slug = ($remoteUrl -replace '\.git$', '') -replace '^.*github\.com[:/]', ''
if ($slug -notmatch '^[^/]+/[^/]+$') { Fail "无法从远程地址解析 owner/repo：$remoteUrl" }
Write-Step "仓库 $slug，准备发布 $Version"

# ---------- 定位 zip ----------
if (-not $ZipPath) {
    $zip = Get-ChildItem -LiteralPath $repo -Filter '*.zip' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $zip) { Fail '目录下没有找到 zip，请用 -ZipPath 指定' }
    $ZipPath = $zip.FullName
}
if (-not (Test-Path -LiteralPath $ZipPath)) { Fail "找不到 zip：$ZipPath" }
$zipItem = Get-Item -LiteralPath $ZipPath
Write-Step ("补丁 {0}（{1:N0} 字节）" -f $zipItem.Name, $zipItem.Length)
if ($zipItem.Length -gt 2GB) { Fail '单个 Release 附件上限 2GB' }

# ---------- 取凭据 ----------
$env:GIT_TERMINAL_PROMPT = '0'
$env:GCM_INTERACTIVE = 'never'
$credIn = Join-Path $env:TEMP ("rf4_cred_" + [guid]::NewGuid().ToString('N') + ".txt")
[IO.File]::WriteAllText($credIn, "protocol=https`nhost=github.com`n`n", (New-Object Text.UTF8Encoding($false)))
try {
    $credText = & cmd /c "git credential fill < `"$credIn`" 2>&1"
} finally {
    Remove-Item -LiteralPath $credIn -Force -ErrorAction SilentlyContinue
}
$token = ($credText | Select-String '^password=' | ForEach-Object { $_.Line.Substring(9) })
if (-not $token) { Fail '本机 Git 凭据里没有 github.com 的 token，请先执行一次 git push 完成登录' }
$headers = @{ Authorization = "Bearer $token"; 'User-Agent' = 'rf4-patch-publisher'; Accept = 'application/vnd.github+json' }

# ---------- 代理可用性 ----------
$useProxy = $false
if ($Proxy) {
    $up = [uri]$Proxy
    $useProxy = (Test-NetConnection -ComputerName $up.Host -Port $up.Port -InformationLevel Quiet -WarningAction SilentlyContinue)
    if ($useProxy) { Write-Step "走代理 $Proxy" } else { Write-Step "代理 $Proxy 不可用，改为直连" }
}
$proxyArg = if ($useProxy) { $Proxy } else { $null }

function Invoke-GitHub {
    param([string]$Method, [string]$Uri, $Body)
    $reqArgs = @{
        Method      = $Method
        Uri         = $Uri
        Headers     = $headers
        TimeoutSec  = 60
        ErrorAction = 'Stop'
    }
    if ($proxyArg) { $reqArgs.Proxy = $proxyArg }
    if ($null -ne $Body) {
        $reqArgs.ContentType = 'application/json'
        $reqArgs.Body = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 5))
    }
    Invoke-RestMethod @reqArgs
}

# ---------- 版本是否已存在 ----------
$exists = $false
try {
    Invoke-GitHub -Method Get -Uri "https://api.github.com/repos/$slug/releases/tags/$Version" | Out-Null
    $exists = $true
} catch {
    $detail = "$($_.Exception.Message) $($_.ErrorDetails.Message)"
    if ($detail -notmatch '404|Not Found') { Fail "查询版本失败：$detail" }
}
if ($exists) { Fail "版本 $Version 已存在，请换一个版本号" }

# ---------- 创建 Release ----------
Write-Step '创建 Release'
$release = Invoke-GitHub -Method Post -Uri "https://api.github.com/repos/$slug/releases" -Body @{
    tag_name   = $Version
    name       = $Version
    body       = "俄钓4 全客户端汉化补丁 $Version`n`n下载附件 $AssetName，解压后替换 Game\rf4_x64_Data\resources.assets"
    draft      = $false
    prerelease = $false
}
Write-Step "Release 已创建：$($release.html_url)"

# ---------- 上传附件（curl 流式上传） ----------
Write-Step '上传附件（大文件，需要几分钟）'
$uploadUrl = "https://uploads.github.com/repos/$slug/releases/$($release.id)/assets?name=$AssetName"
$curlrc = Join-Path $env:TEMP ("curlrc_rf4_" + [guid]::NewGuid().ToString('N'))
$cfgLines = @(
    "header = `"Authorization: Bearer $token`""
    'header = "User-Agent: rf4-patch-publisher"'
    'header = "Accept: application/vnd.github+json"'
    'header = "Content-Type: application/zip"'
)
[IO.File]::WriteAllText($curlrc, ($cfgLines -join "`n"), (New-Object Text.UTF8Encoding($false)))

try {
    $curlArgs = @('-K', $curlrc, '--upload-file', $ZipPath, '-X', 'POST', $uploadUrl,
        '-w', '\nHTTP=%{http_code} bytes=%{size_upload}\n', '--max-time', '1800', '--retry', '2')
    if ($proxyArg) { $curlArgs = @('-x', $proxyArg) + $curlArgs }
    $resp = & curl.exe @curlArgs 2>$null
    $respText = ($resp | Out-String).Trim()
    Write-Host $respText
    if ($respText -notmatch 'HTTP=201') { Fail "附件上传失败：$respText" }
} finally {
    Remove-Item -LiteralPath $curlrc -Force -ErrorAction SilentlyContinue
}

# ---------- 更新 README ----------
$readme = Join-Path $repo 'README.md'
if (Test-Path -LiteralPath $readme) {
    Write-Step '更新 README 版本号'
    $text = [IO.File]::ReadAllText($readme, [Text.Encoding]::UTF8)
    $latest = "https://github.com/$slug/releases/latest/download/$AssetName"
    $pattern = '\[[^\]]*\]\(https://github\.com/[^)]*/releases/latest/download/[^)]*\)'
    $replacement = "[汉化补丁 $Version（$AssetName）]($latest)"
    $newText = [regex]::Replace($text, $pattern, [System.Text.RegularExpressions.MatchEvaluator] { param($m) $replacement })
    if ($newText -ne $text) {
        [IO.File]::WriteAllText($readme, $newText, (New-Object Text.UTF8Encoding($false)))
        Write-Step 'README 已更新'
    } else {
        Write-Step 'README 无需改动'
    }
}

# ---------- 提交与推送 ----------
if ($NoPush) {
    Write-Step '已指定 -NoPush，跳过提交推送'
} else {
    $changed = (git status --porcelain -- README.md)
    if ($changed) {
        git add -- README.md
        git commit -m "发布 $Version" | Out-Null
        Write-Step '已提交 README 变更'
    }
    Write-Step '推送到 origin'
    $pushArgs = @('push', 'origin', 'HEAD:master')
    if ($proxyArg) { $pushArgs = @('-c', "http.proxy=$proxyArg") + $pushArgs }
    & git @pushArgs
    if ($LASTEXITCODE -ne 0) { Fail '推送失败，请检查网络或凭据' }
}

Write-Host ''
Write-Host "完成：$($release.html_url)" -ForegroundColor Green
Write-Host "固定下载地址：https://github.com/$slug/releases/latest/download/$AssetName" -ForegroundColor Green
