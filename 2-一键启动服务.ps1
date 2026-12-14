param(
    [int]$Port = 0,
    [string]$BindHost = "",
    [ValidateSet("", "full", "all", "12", "10", "8", "6", "4")]
    [string]$MemoryMode = "",
    [ValidateSet(0, 65536, 131072, 262152)]
    [int]$MaxContext = 0,
    [ValidateSet(0, 1, 2, 3)]
    [int]$PromptCache = 0,
    [int]$VramReserveMiB = 0,
    [ValidateSet("", "auto", "2048")]
    [string]$Prefill = "",
    [ValidateSet("", "low", "high", "xhigh")]
    [string]$ReasoningEffort = "",
    [string]$Temperature = "",
    [ValidateSet("", "0", "1")]
    [string]$NoLargePages = "",
    [switch]$Configure,
    [switch]$NoPrompt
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

function Get-TotalRamGiB {
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        return [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
    } catch {
        return 0
    }
}

function Remove-FlagWithValue([System.Collections.Generic.List[string]]$ArgList, [string]$Flag) {
    for ($i = $ArgList.Count - 1; $i -ge 0; $i--) {
        if ($ArgList[$i] -eq $Flag) {
            if ($i + 1 -lt $ArgList.Count) { $ArgList.RemoveAt($i + 1) }
            $ArgList.RemoveAt($i)
        }
    }
}

function Remove-FlagOnly([System.Collections.Generic.List[string]]$ArgList, [string]$Flag) {
    for ($i = $ArgList.Count - 1; $i -ge 0; $i--) {
        if ($ArgList[$i] -eq $Flag) {
            $ArgList.RemoveAt($i)
        }
    }
}

function Set-FlagWithValue([System.Collections.Generic.List[string]]$ArgList, [string]$Flag, [string]$Value) {
    Remove-FlagWithValue $ArgList $Flag
    [void]$ArgList.Add($Flag)
    [void]$ArgList.Add($Value)
}

function Get-FlagValue([string[]]$ArgArray, [string]$Flag, [string]$DefaultVal) {
    for ($i = 0; $i -lt $ArgArray.Count - 1; $i++) {
        if ($ArgArray[$i] -eq $Flag) { return [string]$ArgArray[$i + 1] }
    }
    return $DefaultVal
}

function Ensure-Prop($Obj, [string]$Name, $Value) {
    $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
}

function Get-CurrentConfigSummary($Cfg) {
    $argsArr = @()
    if ($Cfg.args) { $argsArr = @($Cfg.args | ForEach-Object { [string]$_ }) }
    $hasResident = ($argsArr -contains "--resident-experts")
    $budget = Get-FlagValue $argsArr "--resident-budget-gib" ""
    $memMode = "full"
    $memLabel = "关闭省内存（全量 Arena 满血模式）"
    if ($hasResident) {
        if ($budget) {
            $memMode = $budget
            $memLabel = "省内存补集模式（--resident-budget-gib $budget）"
        } else {
            $memMode = "all"
            $memLabel = "省内存全补集模式（无上限 ~11.7 GiB，零盘读）"
        }
    }
    $ctx = Get-FlagValue $argsArr "--max-context" "131072"
    $pcache = Get-FlagValue $argsArr "--prompt-cache" "3"
    $vramRes = Get-FlagValue $argsArr "--vram-reserve-mib" "640"
    $prefill = Get-FlagValue $argsArr "--prefill" "auto"
    $effort = if ($Cfg.PSObject.Properties.Name -contains "reasoning_effort" -and $Cfg.reasoning_effort) { [string]$Cfg.reasoning_effort } else { "high" }
    $temp = "默认"
    if ($Cfg.PSObject.Properties.Name -contains "sampling" -and $Cfg.sampling -and ($Cfg.sampling.PSObject.Properties.Name -contains "temperature")) {
        $temp = [string]$Cfg.sampling.temperature
    }
    $listenHost = if ($Cfg.PSObject.Properties.Name -contains "host" -and $Cfg.host) { [string]$Cfg.host } else { "127.0.0.1" }
    $listenPort = if ($Cfg.PSObject.Properties.Name -contains "port" -and $Cfg.port) { [int]$Cfg.port } else { 8095 }
    $noLp = "1"
    if ($Cfg.env -and ($Cfg.env.PSObject.Properties.Name -contains "STRATA_NO_LARGEPAGES")) {
        $noLp = [string]$Cfg.env.STRATA_NO_LARGEPAGES
    }
    return [ordered]@{
        MemoryMode     = $memMode
        MemoryLabel    = $memLabel
        MaxContext     = $ctx
        PromptCache    = $pcache
        VramReserveMiB = $vramRes
        Prefill        = $prefill
        Effort         = $effort
        Temperature    = $temp
        Host           = $listenHost
        Port           = $listenPort
        NoLargePage    = $noLp
    }
}

function Apply-UserSelection(
    $Cfg,
    [string]$SelMem,
    [int]$SelCtx,
    [int]$SelPCache,
    [int]$SelVramRes,
    [string]$SelPrefill,
    [string]$SelEffort,
    [string]$SelTemp,
    [string]$SelHost,
    [int]$SelPort,
    [string]$SelNoLp
) {
    $argList = [System.Collections.Generic.List[string]]::new()
    if ($Cfg.args) {
        foreach ($a in $Cfg.args) { [void]$argList.Add([string]$a) }
    }
    $userArgs = [System.Collections.Generic.List[string]]::new()
    if ($Cfg.PSObject.Properties.Name -contains "user_args" -and $Cfg.user_args) {
        foreach ($ua in $Cfg.user_args) { [void]$userArgs.Add([string]$ua) }
    }

    if ($SelMem) {
        Remove-FlagOnly $argList "--resident-experts"
        Remove-FlagWithValue $argList "--resident-budget-gib"
        Remove-FlagWithValue $argList "--adapt-async"
        if ($SelMem -ne "full") {
            [void]$argList.Add("--resident-experts")
            if ($SelMem -ne "all") {
                [void]$argList.Add("--resident-budget-gib")
                [void]$argList.Add($SelMem)
            }
            [void]$argList.Add("--adapt-async")
            [void]$argList.Add("1")
        }
    }

    if ($SelCtx -gt 0) {
        Set-FlagWithValue $argList "--max-context" ([string]$SelCtx)
    }

    if ($SelPCache -gt 0) {
        Set-FlagWithValue $argList "--prompt-cache" ([string]$SelPCache)
    }

    if ($SelVramRes -ge 256) {
        Set-FlagWithValue $argList "--vram-reserve-mib" ([string]$SelVramRes)
        Set-FlagWithValue $userArgs "--vram-reserve-mib" ([string]$SelVramRes)
    }

    if ($SelPrefill) {
        Set-FlagWithValue $argList "--prefill" $SelPrefill
        Set-FlagWithValue $userArgs "--prefill" $SelPrefill
    }

    # Always keep KV INT8 locked and model resident in VRAM
    Set-FlagWithValue $argList "--kv" "int8"
    $Cfg.args = @($argList)
    if ($userArgs.Count -gt 0) {
        Ensure-Prop $Cfg "user_args" @($userArgs)
    }

    if ($SelEffort) {
        Ensure-Prop $Cfg "reasoning_effort" $SelEffort
    }

    if ($SelTemp -ne "") {
        $tVal = 0.0
        if ([double]::TryParse($SelTemp, [ref]$tVal) -and $tVal -ge 0.0 -and $tVal -le 2.0) {
            if (-not ($Cfg.PSObject.Properties.Name -contains "sampling") -or -not $Cfg.sampling) {
                Ensure-Prop $Cfg "sampling" ([pscustomobject]@{
                    temperature      = $tVal
                    top_p            = 0.95
                    top_k            = 20
                    presence_penalty = 0.0
                    penalty_last_n   = 16
                })
            } else {
                Ensure-Prop $Cfg.sampling "temperature" $tVal
                if ($tVal -ge 0.65) {
                    Ensure-Prop $Cfg.sampling "presence_penalty" 0.12
                } else {
                    Ensure-Prop $Cfg.sampling "presence_penalty" 0.0
                }
            }
        }
    }

    if ($SelHost) {
        Ensure-Prop $Cfg "host" $SelHost
    }
    if ($SelPort -ge 1 -and $SelPort -le 65535) {
        Ensure-Prop $Cfg "port" $SelPort
    }

    if (-not ($Cfg.PSObject.Properties.Name -contains "env") -or -not $Cfg.env) {
        Ensure-Prop $Cfg "env" ([pscustomobject]@{})
    }
    if ($SelNoLp -in @("0", "1")) {
        Ensure-Prop $Cfg.env "STRATA_NO_LARGEPAGES" $SelNoLp
    }

    # Always keep model resident in VRAM (no elastic RAM offload)
    Ensure-Prop $Cfg "lazy_load" $false
    Ensure-Prop $Cfg "idle_unload_s" 0
}

$cfgObj = Get-Content -LiteralPath $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$totalRam = Get-TotalRamGiB
$cur = Get-CurrentConfigSummary $cfgObj
$configChanged = $false

# 1. Direct CLI overrides (non-interactive friendly)
$hasCliOverride = ($MemoryMode -ne "") -or ($MaxContext -gt 0) -or ($PromptCache -gt 0) -or `
                  ($VramReserveMiB -gt 0) -or ($Prefill -ne "") -or ($ReasoningEffort -ne "") -or `
                  ($Temperature -ne "") -or ($BindHost -ne "") -or ($Port -gt 0) -or ($NoLargePages -ne "")
if ($hasCliOverride) {
    Apply-UserSelection $cfgObj $MemoryMode $MaxContext $PromptCache $VramReserveMiB $Prefill $ReasoningEffort $Temperature $BindHost $Port $NoLargePages
    $configChanged = $true
    $cur = Get-CurrentConfigSummary $cfgObj
}

# 2. Interactive summary & menu
$runWizard = $Configure.IsPresent
if (-not $NoPrompt -and -not $runWizard -and -not $hasCliOverride) {
    Write-Host "==================================================================" -ForegroundColor Cyan
    Write-Host "  Strata B580 当前运行配置（本机物理内存: $totalRam GB）" -ForegroundColor Cyan
    Write-Host "  内存模式   : $($cur.MemoryLabel)" -ForegroundColor Yellow
    Write-Host "  上下文/缓存: $($cur.MaxContext) tokens | prompt-cache=$($cur.PromptCache) | kv=int8" -ForegroundColor Gray
    Write-Host "  显存/预填充: vram-reserve=$($cur.VramReserveMiB) MiB | prefill=$($cur.Prefill)" -ForegroundColor Gray
    Write-Host "  推理/采样  : effort=$($cur.Effort) | temp=$($cur.Temperature) | 显存常驻不卸载" -ForegroundColor Gray
    $lpText = if ($cur.NoLargePage -eq "0") { "开启 2MB 大页" } else { "关闭大页锁死 (推荐)" }
    Write-Host "  监听/大页  : http://$($cur.Host):$($cur.Port) | $lpText" -ForegroundColor Gray
    Write-Host "==================================================================" -ForegroundColor Cyan
    $ans = Read-Host "直接按 [回车] 立即启动；输入 [c] 进入自定义设置菜单"
    if ($ans -and $ans.Trim().ToLower() -eq "c") {
        $runWizard = $true
    }
}

if ($runWizard) {
    while ($true) {
        $cur = Get-CurrentConfigSummary $cfgObj
        $lpLabel = if ($cur.NoLargePage -eq "0") { "允许 2MB 大页 (STRATA_NO_LARGEPAGES=0)" } else { "关闭大页锁死 (STRATA_NO_LARGEPAGES=1)" }
        Write-Host ""
        Write-Host "================ Strata B580 自定义设置菜单（本机内存 $totalRam GB）================" -ForegroundColor Cyan
        Write-Host "  [1] 内存模式 / 省内存档位 : $($cur.MemoryLabel)" -ForegroundColor Yellow
        Write-Host "  [2] 上下文窗口上限        : $($cur.MaxContext) tokens"
        Write-Host "  [3] 前缀缓存槽位          : $($cur.PromptCache)"
        Write-Host "  [4] 显存预留 (VRAM)       : $($cur.VramReserveMiB) MiB"
        Write-Host "  [5] Prefill 策略          : $($cur.Prefill)"
        Write-Host "  [6] 思考力度 (effort)     : $($cur.Effort)"
        Write-Host "  [7] 采样温度 (temp)       : $($cur.Temperature)"
        Write-Host "  [8] 监听地址与端口        : $($cur.Host):$($cur.Port)"
        Write-Host "  [9] Windows 2MB 大页策略  : $lpLabel"
        Write-Host "  [r] 按本机内存一键恢复推荐配置" -ForegroundColor Green
        Write-Host "  [0] 保存并启动服务（直接按回车亦可）" -ForegroundColor Green
        Write-Host "  注：--kv int8 与模型常驻显存策略已锁定以保证精度与稳定性。" -ForegroundColor DarkGray
        Write-Host "==================================================================================" -ForegroundColor Cyan
        $pick = Read-Host "请选择要修改的编号 (0-9 / r)"
        if (-not $pick -or $pick.Trim() -eq "0") { break }

        switch ($pick.Trim().ToLower()) {
            "1" {
                Write-Host ""
                Write-Host "选择内存模式 / 省内存档位：" -ForegroundColor Yellow
                Write-Host "  [1] 关闭省内存 · 全量 Arena 满血模式   (最快 100%，物理内存 ~22-32 GB，推荐 64 GB+)"
                Write-Host "  [2] 省内存 · 12 GiB / 全补集 (~11.7G)  (约 -7.8% 速度，零 NVMe 冷读)"
                Write-Host "  [3] 省内存 · 10 GiB 高配档             (约 -7% 速度，物理内存 ~15-26 GB，48 GB 推荐)"
                Write-Host "  [4] 省内存 ·  8 GiB 甜点档             (约 -8% 速度，物理内存 ~9-15 GB，32/48 GB 最稳)"
                Write-Host "  [5] 省内存 ·  6 GiB 压缩档             (约 -11% 速度，虚拟提交直降 ~11 GiB，32 GB 多开)"
                Write-Host "  [6] 省内存 ·  4 GiB 极限档             (约 -10% 速度，虚拟提交直降 ~13 GiB，24-32 GB)"
                $rec = if ($totalRam -ge 60) { "1" } elseif ($totalRam -ge 44) { "3" } else { "4" }
                $v = Read-Host "输入 1-6（本机推荐 $rec，直接回车取消）"
                $m = ""
                switch ($v.Trim()) {
                    "1" { $m = "full" }
                    "2" { $m = "all" }
                    "3" { $m = "10" }
                    "4" { $m = "8" }
                    "5" { $m = "6" }
                    "6" { $m = "4" }
                }
                if ($m) {
                    Apply-UserSelection $cfgObj $m 0 0 0 "" "" "" "" 0 ""
                    $configChanged = $true
                }
            }
            "2" {
                Write-Host ""
                Write-Host "选择上下文窗口上限 (--max-context)：" -ForegroundColor Yellow
                Write-Host "  [1] 131072 (128K，省 ~2-3 GB 内存，日常推荐)"
                Write-Host "  [2] 262152 (256K，超长对话/代码库)"
                Write-Host "  [3]  65536 ( 64K，32 GB 机器极限省内存)"
                $v = Read-Host "输入 1-3（直接回车取消）"
                $c = 0
                switch ($v.Trim()) {
                    "1" { $c = 131072 }
                    "2" { $c = 262152 }
                    "3" { $c = 65536 }
                }
                if ($c -gt 0) {
                    Apply-UserSelection $cfgObj "" $c 0 0 "" "" "" "" 0 ""
                    $configChanged = $true
                }
            }
            "3" {
                Write-Host ""
                Write-Host "选择前缀缓存槽位数 (--prompt-cache)：" -ForegroundColor Yellow
                Write-Host "  [1] 3 槽（推荐，多对话/Agent 不易互相顶掉缓存）"
                Write-Host "  [2] 1 槽（可再省 ~2-4 GB 内存，适合单会话低内存机器）"
                $v = Read-Host "输入 1-2（直接回车取消）"
                $p = 0
                switch ($v.Trim()) {
                    "1" { $p = 3 }
                    "2" { $p = 1 }
                }
                if ($p -gt 0) {
                    Apply-UserSelection $cfgObj "" 0 $p 0 "" "" "" "" 0 ""
                    $configChanged = $true
                }
            }
            "4" {
                Write-Host ""
                Write-Host "选择显存预留 (--vram-reserve-mib)：" -ForegroundColor Yellow
                Write-Host "  [1]  640 MiB（推荐，多挤 ~280 专家槽位，适合核显输出或轻桌面）"
                Write-Host "  [2] 1152 MiB（保守稳妥，适合高分屏直插 B580 或同时运行显卡应用）"
                Write-Host "  也可以直接输入自定义整数（256-4096）"
                $v = Read-Host "输入 1 / 2 或自定义 MiB（直接回车取消）"
                $vr = 0
                if ($v.Trim() -eq "1") { $vr = 640 }
                elseif ($v.Trim() -eq "2") { $vr = 1152 }
                elseif ([int]::TryParse($v.Trim(), [ref]$vr) -and $vr -ge 256 -and $vr -le 4096) { }
                else { $vr = 0 }
                if ($vr -ge 256) {
                    Apply-UserSelection $cfgObj "" 0 0 $vr "" "" "" "" 0 ""
                    $configChanged = $true
                }
            }
            "5" {
                Write-Host ""
                Write-Host "选择 Prefill 策略 (--prefill)：" -ForegroundColor Yellow
                Write-Host "  [1] auto（推荐，大上下文 Prefill 可达 1,750+ tok/s）"
                Write-Host "  [2] 2048（温和模式，压低长输入瞬时显存/内存峰值）"
                $v = Read-Host "输入 1-2（直接回车取消）"
                $pf = ""
                if ($v.Trim() -eq "1") { $pf = "auto" }
                elseif ($v.Trim() -eq "2") { $pf = "2048" }
                if ($pf) {
                    Apply-UserSelection $cfgObj "" 0 0 0 $pf "" "" "" 0 ""
                    $configChanged = $true
                }
            }
            "6" {
                Write-Host ""
                Write-Host "选择默认思考力度 (reasoning_effort)：" -ForegroundColor Yellow
                Write-Host "  [1] low  （简短思考，响应最快）"
                Write-Host "  [2] high （均衡推理，日常推荐）"
                Write-Host "  [3] xhigh（深度长考，适合复杂代码与架构任务）"
                $v = Read-Host "输入 1-3（直接回车取消）"
                $ef = ""
                switch ($v.Trim()) {
                    "1" { $ef = "low" }
                    "2" { $ef = "high" }
                    "3" { $ef = "xhigh" }
                }
                if ($ef) {
                    Apply-UserSelection $cfgObj "" 0 0 0 "" $ef "" "" 0 ""
                    $configChanged = $true
                }
            }
            "7" {
                Write-Host ""
                Write-Host "选择默认采样温度预设 (sampling.temperature)：" -ForegroundColor Yellow
                Write-Host "  [1] 0.45（均衡高速推荐，DFlash2 草稿接受率高，中文/代码均快）"
                Write-Host "  [2] 0.75（创意与深度发散，自动配 presence_penalty=0.12）"
                Write-Host "  [3] 0.0 （确定性贪心采样，代码/工具调用峰值速度）"
                Write-Host "  也可以直接输入 0.0 ~ 1.5 之间的任意小数"
                $v = Read-Host "输入 1-3 或自定义温度（直接回车取消）"
                $tp = ""
                if ($v.Trim() -eq "1") { $tp = "0.45" }
                elseif ($v.Trim() -eq "2") { $tp = "0.75" }
                elseif ($v.Trim() -eq "3") { $tp = "0" }
                elseif ($v.Trim() -ne "") { $tp = $v.Trim() }
                if ($tp -ne "") {
                    Apply-UserSelection $cfgObj "" 0 0 0 "" "" $tp "" 0 ""
                    $configChanged = $true
                }
            }
            "8" {
                Write-Host ""
                Write-Host "设置监听地址与端口：" -ForegroundColor Yellow
                Write-Host "  [1] 仅本机访问 127.0.0.1（默认安全）"
                Write-Host "  [2] 局域网共享 0.0.0.0（手机/其他电脑可连）"
                $hChoice = Read-Host "监听地址选 1 或 2（直接回车保持 $($cur.Host)）"
                $newHost = ""
                if ($hChoice.Trim() -eq "1") { $newHost = "127.0.0.1" }
                elseif ($hChoice.Trim() -eq "2") { $newHost = "0.0.0.0" }
                $pChoice = Read-Host "监听端口（当前 $($cur.Port)，直接回车保持不变）"
                $newPort = 0
                if ($pChoice -and [int]::TryParse($pChoice.Trim(), [ref]$newPort) -and $newPort -ge 1 -and $newPort -le 65535) { }
                else { $newPort = 0 }
                if ($newHost -or $newPort -gt 0) {
                    Apply-UserSelection $cfgObj "" 0 0 0 "" "" "" $newHost $newPort ""
                    $configChanged = $true
                }
            }
            "9" {
                Write-Host ""
                Write-Host "Windows 2MB 大页策略：" -ForegroundColor Yellow
                Write-Host "  [1] 关闭大页锁死 STRATA_NO_LARGEPAGES=1（推荐，零掉速且防止桌面卡顿）"
                Write-Host "  [2] 允许 2MB 大页 STRATA_NO_LARGEPAGES=0（仅推荐 64 GB+ 专用机）"
                $v = Read-Host "输入 1-2（直接回车取消）"
                $lp = ""
                if ($v.Trim() -eq "1") { $lp = "1" }
                elseif ($v.Trim() -eq "2") { $lp = "0" }
                if ($lp) {
                    Apply-UserSelection $cfgObj "" 0 0 0 "" "" "" "" 0 $lp
                    $configChanged = $true
                }
            }
            "r" {
                $recMem = if ($totalRam -ge 60) { "full" } elseif ($totalRam -ge 44) { "10" } else { "8" }
                $recCtx = if ($totalRam -ge 44) { 262152 } else { 131072 }
                $recLp = if ($totalRam -ge 60) { "0" } else { "1" }
                Apply-UserSelection $cfgObj $recMem $recCtx 3 640 "auto" "high" "0.45" "127.0.0.1" 8095 $recLp
                $configChanged = $true
                Write-Host "[已重置] 已按本机 $totalRam GB 内存应用推荐档位（内存模式=$recMem，上下文=$recCtx）。" -ForegroundColor Green
            }
            default {
                Write-Host "[提示] 无效选项，请输入 0-9 或 r。" -ForegroundColor Yellow
            }
        }
    }
}

$cur = Get-CurrentConfigSummary $cfgObj
if ($configChanged) {
    [IO.File]::WriteAllText($CfgPath, ($cfgObj | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
    Write-Host "[已保存] 自定义配置已写入 $CfgPath" -ForegroundColor Green
}

$EffectiveHost = if ($BindHost) { $BindHost } else { $cur.Host }
$EffectivePort = if ($Port -gt 0) { $Port } else { $cur.Port }

$Python = (Get-Command python.exe -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike "*WindowsApps*" } | Select-Object -First 1).Source
if (-not $Python) {
    $cand = Join-Path $env:LOCALAPPDATA "Programs\Python\Python312\python.exe"
    if (Test-Path $cand) { $Python = $cand }
}
if (-not $Python) { throw "未找到 Python 3.10~3.12" }

$env:PATH = "$IntelRt;$env:PATH"
$env:ONEAPI_DEVICE_SELECTOR = "level_zero:gpu"
$env:PYTHONUTF8 = "1"

$displayHost = if ($EffectiveHost -eq "0.0.0.0") { "127.0.0.1" } else { $EffectiveHost }
Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host "  Strata B580 SYCL 本地服务启动中..." -ForegroundColor Cyan
Write-Host "  内存模式   : $($cur.MemoryLabel)" -ForegroundColor Yellow
Write-Host "  上下文/缓存: $($cur.MaxContext) tokens | prompt-cache=$($cur.PromptCache) | kv=int8" -ForegroundColor Gray
Write-Host "  显存/推理  : vram-reserve=$($cur.VramReserveMiB) MiB | prefill=$($cur.Prefill) | effort=$($cur.Effort) | temp=$($cur.Temperature)" -ForegroundColor Gray
Write-Host "  OpenAI API : http://${displayHost}:$EffectivePort/v1  (绑定 $EffectiveHost)" -ForegroundColor Green
Write-Host "  Web UI     : http://${displayHost}:$EffectivePort/" -ForegroundColor Green
Write-Host "  Model ID   : $($cfgObj.model_name)" -ForegroundColor Green
Write-Host "==================================================================" -ForegroundColor Cyan

& $Python -u $ServerPy --engine strata --config $CfgPath --host $EffectiveHost --port $EffectivePort
