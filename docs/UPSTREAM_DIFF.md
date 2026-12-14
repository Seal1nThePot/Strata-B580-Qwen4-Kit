# 本地补丁与上游 `Niko1221/Strata` 差异清单及同步指南

> **基准上游版本**：`Niko1221/Strata v0.2.30`（Engine `0.1.79`）  
> **本地专版目标**：Intel Arc B580 / B570（Battlemage `bmg-g21` 12 GB）AOT  
> **上游 PR 策略**：当前暂缓向上游提 PR，先通过独立 `.patch` 文件在本地长期验证稳定；待上游发布新版本时按本文流程无痛重放（Rebase / Apply）。

---

## 一、与上游的差异文件总览

全部引擎/控制层改动被拆分为 **4 个相互独立、互不冲突的补丁文件**，均保存在仓库 `patches/` 目录（另附 `terminal/serve/server.py` 服务端增强）：

| 补丁文件 | 改动文件 | 改动目的与核心收益 |
|---|---|---|
| [`patches/0.1.79-bmg-g21-lean.patch`](../patches/0.1.79-bmg-g21-lean.patch) | `engine/sycl/CMakeLists.txt`<br>`engine/sycl/include/strata/core/verify.hpp`<br>`engine/sycl/src/core/verify.cpp`<br>`engine/sycl/include/strata/kernels/native_router.hpp`<br>`engine/sycl/src/kernels/cuda/native_router.dp.cpp` | 1. 精简 `bmg-g21` AOT 编译目标。<br>2. 优化 B580 `native_router` 的 `cache_bias` 路由内核（配合 `STRATA_CACHE_BIAS=0.55`、`STRATA_CACHE_BIAS_MIN_RANK=4`），降低 CPU 回退专家比例与 verify 窗口延迟。 |
| [`patches/0.2.30-sycl-dflash2-q8_0.patch`](../patches/0.2.30-sycl-dflash2-q8_0.patch) | `engine/sycl/src/kernels/cuda/dflash2.dp.cpp` | 为 Intel SYCL 后端补齐 **`df2_q8_tile`** 与 SIMD16 pair **`gemm8p_launch` / `gemm8p_nc`**（`sycl::int4` + `STRATA_DP4A`），消除上游 `the SYCL drafter runs the Q4_0 pack only` 限制，使**同一个 `strata.exe` 自动兼容 `Q4_0` 和 `Q8_0` 两种 DFlash2 pack**（+5.13 tok/s、接受率 +3.1%）。 |
| [`patches/0.2.30-vram-fit-user-prefill.patch`](../patches/0.2.30-vram-fit-user-prefill.patch) | `terminal/strata_control/vram_fit.py` | 修复 `server.py` 经由 `vram_fit` 在 12 GB B580 跑 256K/512K 时误将 `--prefill auto` 降级为 `chunks of 256`（导致 Prefill 暴跌 7 倍）的问题，允许 `user_args` 显式锁定 `--prefill auto`。 |
| [`patches/0.1.79-live-temp-switch.patch`](../patches/0.1.79-live-temp-switch.patch) | `engine/sycl/src/program/generate.cpp` | 新增后台 stdin 指令 **`TEMP <float>`** 与 `READY <ctx> stop temp` 能力声明，在每轮 decode 顶部零开销热更新采样温度（无需 stop+resume 停顿 `~1.5 s`），长思考端到端提速 `+11%`。 |

> **服务端增强（`terminal/serve/server.py` + `terminal/serve/qwen4_session.py`）**：
> - 自动识别引擎 `READY ... temp` 能力并启用 **Live `TEMP` 零停顿热切换**（旧版引擎自动回退到 stop+resume）。
> - 支持思考温度分段随机退火（默认 `[[0.7, 0.8], [0.6, 0.7], [0.55, 0.65]]`，每 `8000` tok 插入探索块，可选 `first_step_range` 首段低温）。
> - 修复非思考请求（`thinking=False`）未显式传温度时跳过 `answer_temp_range` 的 bug。
> - 新增 **多槽本地硬盘 KV 缓存（`MultiSlotCache`，`kv_disk_slots: 5`、`kv_disk_min_tokens: 8192`）**：单对话连续运行 0 写盘开销；切对话自动落盘当前长对话并按最长公共前缀 `2–4 s` 恢复目标对话，消灭多长对话切换的 `20–90 s` 冷 Prefill，且 0 额外内存占用。
> - 新增 Windows 空闲工作集修剪（`trim_ws_threshold_gib: 22`、`trim_ws_idle_s: 60`），连续工作全程热态，空闲 60 秒且 `WS` 超阈值时自动调用 `SetProcessWorkingSetSize(-1, -1)` 释放冷页。

---

## 二、上游更新后如何保留本地改动（标准同步流程）

当 `Niko1221/Strata` 发布新版本（例如 `v0.2.31` 或 `v0.3.0`）时，按以下 4 步即可在几分钟内完成同步并保留全部本地优化：

2026-12-14 已将补丁统一为 UTF-8、LF，四份补丁依次应用到 v0.2.30 的独立 Git 索引后，与本地八份修改文件一致。v0.2.31 与 v0.2.30 的 `engine/sycl` 子树相同，`terminal/serve/server.py` 有变化。切换前请单独检查本地服务端增强。以下示例中 `$upstreamDir` 和 `$kitDir` 分别指向上游与本套件的本地仓库根目录。

### 第 1 步：拉取上游最新源码到干净分支
```powershell
Set-Location $upstreamDir
git fetch origin --tags
git checkout -b local-bmg-g21-v0.2.31 v0.2.31
```

### 第 2 步：逐个预检并应用本地补丁
```powershell
$patchDir = Join-Path $kitDir "patches"

# 1. bmg-g21 精简与路由加速补丁
git apply --check "$patchDir\0.1.79-bmg-g21-lean.patch"
git apply "$patchDir\0.1.79-bmg-g21-lean.patch"

# 2. SYCL Q8_0 DFlash2 内核补丁（若上游已原生支持 df2_q8_tile 则可跳过此补丁）
git apply --check "$patchDir\0.2.30-sycl-dflash2-q8_0.patch"
git apply "$patchDir\0.2.30-sycl-dflash2-q8_0.patch"

# 3. vram_fit --prefill auto 锁定补丁（若上游已修复则可跳过此补丁）
git apply --check "$patchDir\0.2.30-vram-fit-user-prefill.patch"
git apply "$patchDir\0.2.30-vram-fit-user-prefill.patch"

# 4. 引擎运行期 Live TEMP 零停顿温度热切换补丁
git apply --check "$patchDir\0.1.79-live-temp-switch.patch"
git apply "$patchDir\0.1.79-live-temp-switch.patch"
```
> 若某补丁因上游代码行号变化出现 `--check` 冲突，可使用 `git apply --3way <patch>` 自动三方合并，或按上表对应文件手动合入并重新导出补丁覆盖 `patches/`。

### 第 3 步：重新编译 `bmg-g21` AOT 专版 `strata.exe`
```powershell
cmd /c "H:\Qwen4-35B-A3B\.runtime\strata-0.2.30-bmg-g21\build-bmg-g21-patched.cmd"
```

### 第 4 步：回归验证与导出新补丁
1. 跑 `bench-q4-vs-q8-256k.py` 或至少 1 轮 8K/32K 真实工况确认 `expert_slots`、`Prefill`、`Decode` 和 `DFlash2` 接受率无回退。
2. 若调整了补丁，重新 `git diff` 覆盖 `patches/*.patch` 并提交到本仓库。

---

## 三、本地运行时配置差异（非源码改动）

除上述 C++/Python 补丁外，本地生产配置（`strata-mtp-pi-256k.json`）相对上游默认值的关键定制：
- **常驻 GPU 策略**：`"lazy_load": false`、`"idle_unload_s": 0`、`vram_elastic` 关闭（不自动卸到内存；手动卸载时连同进程一并彻底释放显存与内存）。
- **48 GB 桌面机内存防锁死**：`"STRATA_NO_LARGEPAGES": "1"` + `"STRATA_RESIDENT_PIN": "0"`（实测零掉速，避免专家池锁死不可分页 WDDM 共享内存，搭配 `"trim_ws_threshold_gib": 22` + `"trim_ws_idle_s": 60` 空闲自动修剪冷页）。
- **强制 `--kv int8` + `--kv-resident 32768` + `--prompt-cache 1` + `--vram-reserve-mib 512`**：256K 完整 INT8 KV，显存锁死 32K 窗口，把 12 GB 显存最大限度留给专家缓存，并配合多槽硬盘 KV 缓存（`kv_disk_slots: 5`）实现多长对话秒切。
- **BIOS 开启 AVX-512（Ryzen 9000 等平台）**：实测 CPU 回退专家提速约 `+38%`（86.9 → 119.9 tok/s）。
- **纯 DFlash2 `Q4_0-causal` 甜点（推荐 `nxtlvltech/DBlaze-FT-Qwen4-35B-A3B` 重训版打包为 `--q4_0`）**：`--draft dflash2 --draft-tap block-input --draft-conf 0.40 --spec 7 --suffix-draft 8` + `STRATA_VERIFY_PIPE=1` + `STRATA_DF2_LOOKUP_SKIP=4`（比 `Q8_0` 省 `128 MiB` VRAM 多塞 ~70 个热专家槽、Prefill `+8.4%`、Decode 实测提升 `+3.6% ~ +19.6%`；不叠加 `--mtp`）。
- **收紧自适应思考预算**：`reasoning_adaptive_budget` 设为 `initial: 1536`、`tool_success_max: 1280`（`max: 262152` 保留），减少简单工具返回时的冗余思考，显著缩短端到端 Agent 任务总耗时。
