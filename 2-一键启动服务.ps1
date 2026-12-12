param(
    [int]$Port = 8095
)
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$CfgPath = Join-Path $Root "config\strata-b580-q4km.json"
$ServerPy = Join-Path $Root "terminal\serve\server.py"
$IntelRt = Join-Path $Root "intel-runtime"

if (-not (Test-Path $CfgPath)) {
    Write-Host "[提示] 未找到配置文件，请先双击运行 1-一键下载并打包模型.cmd" -ForegroundColor Yellow
    exit 1
}
if (-not (Test-Path (Join-Path $Root "bin\strata.exe"))) {
    Write-Host "[错误] 缺少 bin\strata.exe，请从 GitHub Releases 下载完整绿色整合包。" -ForegroundColor Red
    exit 1
}

$Python = (Get-Command python.exe -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike "*WindowsApps*" } | Select-Object -First 1).Source
if (-not $Python) {
    $cand = Join-Path $env:LOCALAPPDATA "Programs\Python\Python312\python.exe"
    if (Test-Path $cand) { $Python = $cand }
}
if (-not $Python) { throw "未找到 Python 3.10~3.12" }

$env:PATH = "$IntelRt;$env:PATH"
$env:ONEAPI_DEVICE_SELECTOR = "level_zero:gpu"
$env:PYTHONUTF8 = "1"

Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host "  Strata B580 SYCL 本地服务启动中..." -ForegroundColor Cyan
Write-Host "  OpenAI API : http://127.0.0.1:$Port/v1" -ForegroundColor Green
Write-Host "  Web UI     : http://127.0.0.1:$Port/" -ForegroundColor Green
Write-Host "  Model ID   : Qwen4-35B-A3B-Strata-B580" -ForegroundColor Green
Write-Host "==================================================================" -ForegroundColor Cyan

& $Python -u $ServerPy --engine strata --config $CfgPath --host 127.0.0.1 --port $Port
