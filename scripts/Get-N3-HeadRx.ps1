param(
    [string]$OpenN3Dir = 'D:\OpenN3Display',
    [string]$Ref = '2f4fedfda2e79c7c730f160345759c437b8fbf0a'
)

$ErrorActionPreference = 'Stop'
$expectedSha = '0a8f1ee41c90d907a89104cd344732b89899f0376a4713257ef5e08360bfe445'
$binDir = Join-Path $OpenN3Dir 'bin'
New-Item -ItemType Directory -Force -Path $binDir | Out-Null
$dst = Join-Path $binDir 'n3_head_rx'
$tmp = "$dst.download.tmp"
$url = "https://raw.githubusercontent.com/nitinbngowda/OpenN3Display/$Ref/device/prebuilt/analog/n3_head_rx"

Write-Host "[Get-N3-HeadRx] Downloading n3_head_rx from OpenN3Display ($($Ref.Substring(0,7)))..." -ForegroundColor Cyan
curl.exe -fL --retry 3 -o $tmp $url
if ($LASTEXITCODE -ne 0) {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    throw "Download failed (curl exit $LASTEXITCODE)"
}

$gotSha = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLower()
if ($gotSha -ne $expectedSha) {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    throw "SHA-256 mismatch! expected=$expectedSha got=$gotSha"
}

Move-Item -LiteralPath $tmp -Destination $dst -Force
Write-Host "[Get-N3-HeadRx] OK: $dst (SHA-256 $($gotSha.Substring(0,12)))" -ForegroundColor Green
