# 本地补丁与上游 `Niko1221/Strata` 差异清单及同步指南

> **当前基准上游版本**：`Niko1221/Strata v0.2.41`（Engine `0.1.93`）
> **本地专版目标**：Intel Arc B580 / B570（Battlemage `bmg-g21` 12 GB）AOT
> **当前统一补丁**：`patches/0.2.41-b580-qwen4-kit.patch`（13 个文件，+567 / -24 行）
> **上游 PR 策略**：当前暂缓向上游提 PR，先在本地长期验证稳定。

---

## 一、v0.2.41 合并内容

统一补丁覆盖以下五组改动，全部针对 `v0.2.41` 生成：

| 改动组 | 涉及文件 | 说明 |
|---|---|---|
| bmg-g21 AOT 精简与 native_router cache-bias | `engine/sycl/CMakeLists.txt`、`engine/sycl/include/strata/core/verify.hpp`、`engine/sycl/include/strata/kernels/native_router.hpp`、`engine/sycl/src/core/verify.cpp`、`engine/sycl/src/kernels/cuda/native_router.dp.cpp` | 保留上游新版 Qwen4RoutePlan / resident_plan_has_aux / native_router_plan_one / plan_many；`native_router_topk` 增加可选 `d_res` 参数。上游 `route_planned` 路径不读取 `d_res`，因此当 `STRATA_CACHE_BIAS > 0` 且有 `hits_.d_res` 时绕过 `route_planned`，改走带 `d_res` 的 `native_router_topk`。配合 `STRATA_CACHE_BIAS=0.35`、`STRATA_CACHE_BIAS_MIN_RANK=5`。 |
| SYCL `Q8_0` DFlash2 内核 | `engine/sycl/src/kernels/cuda/dflash2.dp.cpp` | 补齐 `df2_q8_tile` 与 SIMD16 pair `gemm8p_launch` / `gemm8p_nc`（`sycl::int4` + `STRATA_DP4A`），消除 `the SYCL drafter runs the Q4_0 pack only` 限制，单 exe 兼容 `Q4_0` / `Q8_0` DFlash2 pack。 |
| vram_fit `--prefill auto` 锁定 | `terminal/strata_control/vram_fit.py` | 允许 `user_args` 显式指定 `--prefill auto`，避免 12 GB 卡上被误降级为 256。 |
| Live TEMP 温度热切换 | `engine/sycl/src/program/generate.cpp` | 后台 stdin 支持 `TEMP <float>` 与 `READY <ctx> stop temp`；decode 每轮顶部热更新采样温度，配合增强 server 自动识别，旧 server 可回退 stop+resume。 |
| GGUF LoRA 私有内存注入（旧生产栈移植） | `engine/sycl/include/strata/core/gguf_lora.hpp`、`engine/sycl/src/core/gguf_lora.cpp`（新增）、`engine/sycl/src/core/native_head.cpp`、`engine/sycl/src/core/native_dense.cpp`、`engine/sycl/src/core/expert_source.cpp`、`engine/sycl/src/program/generate.cpp`、`engine/sycl/CMakeLists.txt` | 新增 `--lora-scaled FILE:SCALE`，在私有内存 / 私有专家 arena 中把 LoRA 合并进 embedding、dense 权重、各层 `ffn_down_exps` 专家权重与 `blk.1.ple_value.weight`；adapter 进入 session config fingerprint。 |

### LoRA 使用约束

- adapter GGUF 需满足：`general.type=adapter`、`general.architecture=qwen4exp`、`adapter.type=lora`、`adapter.lora_alpha` 为数值；张量为 F32、成对 `*.lora_a` / `*.lora_b` 且 rank-1；支持 BF16（type 30）与 Q4_K/Q5_K/Q6_K（type 12/13/14）。
- 需要 native 权重、PLE 与单卡私有专家 arena；与 `--mmap-experts`、`--stream-experts`、`--shared-expert-arena`、`--layer-split`、`--no-ple` 或 `STRATA_ARENA_MMAP` 不兼容，启动时会报错。
- 使用 `--lora-scaled` 时需把 `ggml-base.dll`、`libomp.dll` 复制到 `strata.exe` 同目录（Q4_K/Q5_K/Q6_K 权重的反量化/再量化通过它们完成）。
- LoRA 仅在 `engine/sycl` 路径移植，未接入 CUDA/HIP/Metal；未验证非 rank-1 或其它量化类型。
- 启动成功日志：`strata: LoRA 122/122 native targets applied in private memory (effective scale 1.8)`。如果 adapter 中某个目标没有被当前模型加载路径使用，`check_complete()` 会报 `LoRA: target not loaded`。

### v0.2.41 验证记录

- `git apply --check` 与 `git apply` 在干净的 `v0.2.41` 工作树上均通过；应用后为 13 个文件、+567 / -24 行。
- 构建脚本 `build-v0.2.41-bmg-g21.cmd`（VS 2026 Community x64 + Windows SDK 10.0.26100.0 + oneAPI 2026.2.0 icx + Ninja）在现有构建目录上做增量验证：重配置成功、ninja no work to do、退出码 0。
- 完整构建产出 `strata.exe` 后，在 B580 上通过 v0.2.41 控制端 `server.py` 启动，`/v1/status` 为 loaded、context 262152；短 `reasoning_effort=low` 请求正常返回。
- 基准脚本：`starta-New/bench-ab-off.py`，单轮 `reasoning_effort=off`、`temperature=0`。主表为 MTP 配置（`--mtp ... --spec 3`，DF2 未启用）：LoRA 与无 LoRA 的 decode 为中文 74.1 vs 74.1、Python 106.9 vs 106.7、文档 67.7 vs 68.0 tok/s；不同停止点输出长度不同（中文 964 vs 850、文档 478 vs 459），单轮数据不足以声称 LoRA 或 cache-bias 修复带来提速。
- DFlash2 补充测速（LoRA 开启，单轮，2026-12-23）：Q4_0 pack 中文 71.7（859 tok）、Python 114.8（1400）、文档 93.4（526）tok/s（原始 JSON：`docs/bench-v0.2.41-lora-df2-q4-0-20261223.json`）；Q8_0 pack 中文 73.1（979）、Python 111.3（1400）、文档 98.0（505）tok/s（原始 JSON：`docs/bench-v0.2.41-lora-df2-q8-0-20261223.json`）。与 MTP 主表同时存在 suffix-draft / VERIFY_PIPE / DF2 环境开关差异，非严格单变量；均为单轮，不能断言 Q8_0 稳定更快。
- 完整测试环境、配置与原始 JSON 见 [`docs/v0.2.41-lora-port-20261223.md`](v0.2.41-lora-port-20261223.md)、[`docs/bench-v0.2.41-lora-bias-20261223.json`](bench-v0.2.41-lora-bias-20261223.json)、[`docs/bench-v0.2.41-nolora-bias-20261223.json`](bench-v0.2.41-nolora-bias-20261223.json)。
- 本次未覆盖：128K/256K 长上下文、工具调用/多轮、视觉、其它 LoRA 形状/量化类型、CUDA/HIP/Metal 后端。

---

## 二、v0.2.41 同步与重建步骤

### 第 1 步：拉取上游 `v0.2.41` 到干净工作树
```powershell
Set-Location $upstreamDir
git fetch origin --tags
git checkout --detach v0.2.41
```

### 第 2 步：预检并应用统一补丁
```powershell
$patchDir = Join-Path $kitDir "patches"
git apply --check "$patchDir\0.2.41-b580-qwen4-kit.patch"
git apply "$patchDir\0.2.41-b580-qwen4-kit.patch"
```
若上游后续版本行号变化导致冲突，可先 `git apply --3way <patch>` 或按上表手动合入，再重新导出统一补丁。

### 第 3 步：编译 `bmg-g21` AOT 专版
```powershell
$env:STRATA_SRC = $upstreamDir
$env:BUILD_DIR = Join-Path $upstreamDir "build-v0.2.41-bmg-g21"
$env:VS_DEV_CMD = "C:\Program Files\Microsoft Visual Studio\18\Community\Common7\Tools\VsDevCmd.bat"
$env:ONESDK = "C:\Program Files (x86)\Intel\oneAPI"
cmd /c "$kitDir\build-v0.2.41-bmg-g21.cmd"
```
脚本可覆盖 `STRATA_SRC`（默认当前目录）、`BUILD_DIR`（默认 `%STRATA_SRC%\build-v0.2.41-bmg-g21`）、`VS_DEV_CMD`、`ONESDK`、`WDK_ROOT`、`WDK_VER`；CMake 参数为 `-DSTRATA_SYCL_AOT=bmg-g21 -DSTRATA_SYCL_PARITY=OFF -DSTRATA_SYCL_NO_ONEMKL=ON -DSTRATA_GEOMETRY=q4_lite -DSTRATA_Q4S=OFF`。

### 第 4 步：回归验证与导出新补丁
1. 用目标配置启动服务，确认 `/v1/status` 为 loaded；若启用 LoRA，确认日志出现 `LoRA N/N native targets`。
2. 至少跑 1 轮短 prefill/decode 基准与 1 轮固定长度生成（如本报告 Python 1400），并核对输出与原配置是否合理。
3. 若调整了补丁，从干净的 `v0.2.41` 基线重新 `git diff` 导出统一补丁并提交。

---

## 三、服务端增强（本地 `terminal/serve`，非统一引擎补丁）

仓库中的 `terminal/serve/server.py` 与 `terminal/serve/qwen4_session.py` 保留了本地增强（注意本次 v0.2.41 基准测试使用的是 starta-New 里的原版 v0.2.41 server，未启用这些增强）：

- 自动识别引擎 `READY ... temp` 能力并启用 **Live `TEMP` 零停顿热切换**（旧版引擎回退 stop+resume）。
- 思考温度分段随机退火（默认 `[[0.7, 0.8], [0.6, 0.7], [0.55, 0.65]]`，每 8000 tok 插入探索块，可选 `first_step_range`）。
- 修复非思考请求（`thinking=False`）未显式传温度时跳过 `answer_temp_range` 的 bug。
- 多槽本地硬盘 KV 缓存（`MultiSlotCache`，`kv_disk_slots: 5`、`kv_disk_min_tokens: 8192`）。
- Windows 空闲工作集修剪（`trim_ws_threshold_gib: 22`、`trim_ws_idle_s: 60`）。

---

## 四、历史基准：v0.2.30（Engine 0.1.79）

以下四个拆分补丁仍保留在 `patches/` 中，只适用于 `v0.2.30`，不要与 `v0.2.41` 统一补丁重复应用：

| 补丁文件 | 改动文件 | 改动目的 |
|---|---|---|
| `patches/0.1.79-bmg-g21-lean.patch` | `CMakeLists.txt`、`verify.hpp`、`verify.cpp`、`native_router.hpp`、`native_router.dp.cpp` | bmg-g21 AOT 精简与 `native_router` cache-bias（配合 `STRATA_CACHE_BIAS=0.55`、`STRATA_CACHE_BIAS_MIN_RANK=4`）。 |
| `patches/0.2.30-sycl-dflash2-q8_0.patch` | `engine/sycl/src/kernels/cuda/dflash2.dp.cpp` | SYCL `Q8_0` DFlash2 内核。 |
| `patches/0.2.30-vram-fit-user-prefill.patch` | `terminal/strata_control/vram_fit.py` | 允许 `--prefill auto`。 |
| `patches/0.1.79-live-temp-switch.patch` | `engine/sycl/src/program/generate.cpp` | Live `TEMP` 温度热切换。 |

旧版本服务端增强与调优记录保留在仓库历史及 `agent.md` 中。

---

## 五、本地运行时配置差异（非源码改动，历史记录）

- 常驻 GPU 策略：`lazy_load=false`、`idle_unload_s=0`、`vram_elastic` 关闭。
- 48 GB 桌面机防锁死：`STRATA_NO_LARGEPAGES=1` + `STRATA_RESIDENT_PIN=0`，配合 `trim_ws_threshold_gib=22` + `trim_ws_idle_s=60`。
- `--kv int8` + `--kv-resident 32768` + `--prompt-cache 1` + `--vram-reserve-mib 512`，配合多槽硬盘 KV 缓存。
- BIOS 开启 AVX-512（Ryzen 9000 等平台）可提升 CPU 回退专家速度。
- DFlash2 `Q4_0-causal` 甜点与思考预算收紧等参数属于旧版调优结论，需在新版上重新测量后再采用。
