param(
    [string]$Endpoint = "",
    [string]$RepoId = "unsloth/Qwen4-35B-A3B-GGUF",
    [ValidateSet("", "full", "all", "12", "10", "8", "6", "4")]
    [string]$MemoryMode = ""
)
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$ModelsDir = Join-Path $Root "models"
$PackDir = Join-Path $ModelsDir "q4km-pack"
$MtpDir = Join-Path $ModelsDir "mtp-iq4nl-rt"
$ToolsDir = Join-Path $Root "terminal\tools"
$CfgDir = Join-Path $Root "config"
New-Item -ItemType Directory -Force -Path $ModelsDir, $CfgDir | Out-Null

# 1. Detect Python
$Python = (Get-Command python.exe -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike "*WindowsApps*" } | Select-Object -First 1).Source
if (-not $Python) {
    $cand = Join-Path $env:LOCALAPPDATA "Programs\Python\Python312\python.exe"
    if (Test-Path $cand) { $Python = $cand }
}
if (-not $Python) {
    Write-Host "[错误] 未检测到 Python 3.10~3.12，请先安装 Python 并勾选 Add to PATH。" -ForegroundColor Red
    exit 1
}
Write-Host "[1/4] 使用 Python: $Python" -ForegroundColor Cyan

# 2. Choose Mirror
if (-not $Endpoint) {
    Write-Host ""
    Write-Host "请选择模型下载源：" -ForegroundColor Yellow
    Write-Host "  [1] 国内镜像 https://hf-mirror.com （推荐，国内直连高速）"
    Write-Host "  [2] 官方源   https://huggingface.co"
    $choice = Read-Host "输入 1 或 2（默认 1）"
    if ($choice -eq "2") { $Endpoint = "https://huggingface.co" } else { $Endpoint = "https://hf-mirror.com" }
}
$env:HF_ENDPOINT = $Endpoint
$env:PYTHONUTF8 = "1"

# 3. Ensure Python deps
Write-Host "[2/4] 检查 Python 依赖 (numpy, huggingface_hub, gguf)..." -ForegroundColor Cyan
& $Python -m pip install --quiet --upgrade numpy huggingface_hub gguf

# 4. Download recommended Q4_K_M + PLE-BF16 + 2026-12-07 MTP
Write-Host "[3/4] 开始拉取推荐甜点组合（Q4_K_M + PLE-BF16 + 新版 MTP）..." -ForegroundColor Cyan
$dlPy = @"
import os
from pathlib import Path
from huggingface_hub import hf_hub_download, list_repo_files

repo = os.environ.get("STRATA_REPO_ID", "$RepoId")
out = Path(r"$ModelsDir")
files = list_repo_files(repo)

def pick(patterns):
    for pat in patterns:
        for f in files:
            if pat.lower() in f.lower() and f.lower().endswith(".gguf"):
                return f
    return None

targets = [
    ("主模型 Q4_K_M", pick(["Q4_K_M.gguf"])),
    ("PLE-BF16 词表", pick(["PLE-BF16.gguf", "PLE_BF16.gguf"])),
    ("MTP 投机权重", pick(["mtp", "MTP"])),
]
for label, fname in targets:
    if not fname:
        print(f"[警告] 仓库 {repo} 中未自动匹配到 {label}，请手动确认文件名。")
        continue
    dst = out / Path(fname).name
    if dst.exists():
        print(f"[跳过] {label} 已存在: {dst.name}")
        continue
    print(f"[下载] {label}: {fname} ...")
    hf_hub_download(repo_id=repo, filename=fname, local_dir=str(out), local_dir_use_symlinks=False)
"@
$dlPy | & $Python -
if ($LASTEXITCODE) { throw "模型下载失败，请检查网络或切换下载源。" }

# 5. Pack trunk + iq_pack + mtp_pack
Write-Host "[4/4] 正在打包 Strata 原生运行包（仅首次需要，约 1~2 分钟）..." -ForegroundColor Cyan
$q4File = Get-ChildItem $ModelsDir -Filter "*Q4_K_M*.gguf" | Select-Object -First 1
$pleFile = Get-ChildItem $ModelsDir -Filter "*PLE*.gguf" | Select-Object -First 1
$mtpFile = Get-ChildItem $ModelsDir -Filter "*mtp*.gguf" | Select-Object -First 1
if (-not $q4File -or -not $pleFile) { throw "models 目录下缺少 Q4_K_M 或 PLE-BF16 GGUF 文件。" }

$trunk = Join-Path $ModelsDir "supported-trunk40.gguf"
if (-not (Test-Path $trunk)) {
    & $Python -B (Join-Path $ToolsDir "qwen4_split_gguf.py") --gguf $q4File.FullName --out $trunk
    if ($LASTEXITCODE) { throw "qwen4_split_gguf 失败" }
}
if (-not (Test-Path (Join-Path $PackDir "native_experts.txt"))) {
    & $Python -B (Join-Path $ToolsDir "iq_pack.py") --gguf $trunk --out $PackDir --compat-bf16
    if ($LASTEXITCODE) { throw "iq_pack 失败" }
}
if ($mtpFile -and -not (Test-Path $MtpDir)) {
    & $Python -B (Join-Path $ToolsDir "mtp_pack.py") --gguf $mtpFile.FullName --out $MtpDir --quant iq4_nl
    if ($LASTEXITCODE) { throw "mtp_pack 失败" }
}

# Remove draft_vocab.bin if present (B580 pitfall: halves decode speed)
$badVocab = Join-Path $MtpDir "draft_vocab.bin"
if (Test-Path $badVocab) { Remove-Item -Force $badVocab }

# 6. Choose memory mode & write runtime config JSON
$totalRam = 0
try {
    $osInfo = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $totalRam = [math]::Round($osInfo.TotalVisibleMemorySize / 1MB, 1)
} catch {
    $totalRam = 0
}
if (-not $MemoryMode) {
    $recNum = if ($totalRam -ge 60) { "1" } elseif ($totalRam -ge 44) { "3" } else { "4" }
    Write-Host ""
    Write-Host "请选择默认内存模式（检测到本机物理内存: $totalRam GB，后续启动时可随时按 c 修改）：" -ForegroundColor Yellow
    Write-Host "  [1] 关闭省内存 · 全量 Arena 满血模式   (最快 100%，物理内存 ~22-32 GB，推荐 64 GB+)"
    Write-Host "  [2] 省内存 · 全补集无上限 (~11.7 GiB)  (约 -7.8% 速度，零 NVMe 冷读)"
    Write-Host "  [3] 省内存 · 10 GiB 高配档             (约 -7% 速度，物理内存 ~15-26 GB，48 GB 推荐)"
    Write-Host "  [4] 省内存 ·  8 GiB 甜点档             (约 -8% 速度，物理内存 ~9-15 GB，32/48 GB 最稳)"
    Write-Host "  [5] 省内存 ·  6 GiB 压缩档             (约 -11% 速度，虚拟提交直降 ~11 GiB，32 GB 多开)"
    Write-Host "  [6] 省内存 ·  4 GiB 极限档             (约 -10% 速度，虚拟提交直降 ~13 GiB，24-32 GB)"
    $mPick = Read-Host "输入 1-6（默认 $recNum）"
    if (-not $mPick -or -not $mPick.Trim()) { $mPick = $recNum }
    switch ($mPick.Trim()) {
        "1" { $MemoryMode = "full" }
        "2" { $MemoryMode = "all" }
        "3" { $MemoryMode = "10" }
        "4" { $MemoryMode = "8" }
        "5" { $MemoryMode = "6" }
        "6" { $MemoryMode = "4" }
        default { $MemoryMode = if ($totalRam -ge 60) { "full" } elseif ($totalRam -ge 44) { "10" } else { "8" } }
    }
}

$exePath = Join-Path $Root "bin\strata.exe"
$tokDir = Join-Path $PackDir "tokenizer"
$defaultCtx = if ($totalRam -ge 44) { "262152" } else { "131072" }
$argsList = @(
    "--native-dense-gguf", $trunk,
    "--ple-gguf", $pleFile.FullName,
    "--expert-cache", "auto",
    "--prefill", "auto",
    "--kv", "int8",
    "--kv-resident", "32768",
    "--max-context", $defaultCtx,
    "--prompt-cache", "1",
    "--prompt-cache-tail",
    "--short-read", "256",
    "--pcie-frac", "0",
    "--pack", $PackDir,
    "--native", $trunk,
    "--vram-reserve-mib", "512"
)
if (Test-Path $MtpDir) {
    $argsList += @("--mtp", $MtpDir, "--spec", "3", "--suffix-draft", "3")
}
if ($MemoryMode -ne "full") {
    $argsList += @("--resident-experts")
    if ($MemoryMode -ne "all") {
        $argsList += @("--resident-budget-gib", $MemoryMode)
    }
    $argsList += @("--adapt-async", "1")
}

$cfgObj = [ordered]@{
    exe = $exePath
    cwd = $ModelsDir
    user_args = @(
        "--vram-reserve-mib", "512",
        "--kv-resident", "32768",
        "--prefill", "auto"
    )
    args = $argsList
    env = [ordered]@{
        ONEAPI_DEVICE_SELECTOR = "level_zero:gpu"
        STRATA_SYCL_VMM = "0"
        STRATA_HOST_UNCACHED = "0"
        STRATA_MMVQ_KREG = "1"
        STRATA_GR_FUSED = "1"
        STRATA_IQ_DECODE_FAST = "1"
        STRATA_QSA_SCORES_TRANSPOSED = "1"
        STRATA_QSA_TOPK_SCAN = "1"
        STRATA_VERIFY_STEPPED = "0"
        STRATA_SH_STREAM = "0"
        STRATA_VERIFY_PIPE = "1"
        STRATA_VERIFY_SPLIT = "0"
        STRATA_DF2_LOOKUP_SKIP = "4"
        STRATA_RING_TIMEOUT_S = "10"
        STRATA_SYCL_EXPERT_USM = "1"
        STRATA_SYCL_EXPERT_REFILL_ASYNC = "1"
        STRATA_CACHE_BIAS = "0.55"
        STRATA_CACHE_BIAS_MIN_RANK = "4"
        STRATA_NO_LARGEPAGES = $(if ($totalRam -ge 60) { "0" } else { "1" })
        STRATA_RESIDENT_PIN = $(if ($totalRam -ge 60) { "1" } else { "0" })
    }
    tokenizer = $tokDir
    model_name = "Qwen4-35B-A3B-Strata-B580"
    arch = "qwen4exp_q4_lite"
    backend = "sycl"
    drafting_passthrough = $true
    parallel = 1
    reasoning_effort = "high"
    reasoning_adaptive_budget = [ordered]@{
        initial = 1536
        step = 1024
        max = 262152
        tool_success_max = 1280
        max_rechecks = 4
    }
    reasoning_temp_anneal = [ordered]@{
        start = 0.75
        mid = 0.65
        end = 0.6
        mid_tokens = 512
        end_tokens = 1024
        cycle_tokens = 0
        random_stage_ranges = @(
            @(0.7, 0.8),
            @(0.6, 0.7),
            @(0.55, 0.65)
        )
        random_step_range = @(512, 1024)
        explore_every_tokens = 8000
        explore_temp_range = @(0.7, 0.8)
        answer_temp_range = @(0.4, 0.5)
        answer_temp = 0.45
    }
    fit_max_tokens = $true
    host = "127.0.0.1"
    port = 8095
    sampling = [ordered]@{
        temperature = 0.45
        top_p = 0.95
        top_k = 20
        presence_penalty = 0.0
        penalty_last_n = 16
    }
    qwen4_session_mode = "normal"
    kv_disk_slots = 5
    kv_disk_min_tokens = 8192
    trim_ws_threshold_gib = $(if ($totalRam -ge 60) { 0 } else { 22 })
    trim_ws_idle_s = 60
    lazy_load = $false
    idle_unload_s = 0
}
$cfgOut = Join-Path $CfgDir "strata-b580-q4km.json"
[IO.File]::WriteAllText($cfgOut, ($cfgObj | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))

Write-Host ""
Write-Host "[完成] 所有模型与配置已就绪（内存模式: $MemoryMode，上下文: $defaultCtx）！" -ForegroundColor Green
Write-Host "       请双击 2-一键启动服务.cmd 启动；启动前输入 c 可随时修改省内存档位及其他自定义设置。" -ForegroundColor Green
