# Strata B580 (Qwen4-35B-A3B) 部署与模型调优指南

本文档记录在 **Intel Arc B580 + 系统共享内存（32GB–48GB RAM）** 环境下部署 `Qwen4-35B-A3B` 的实战调优方法、参数依据与运维经验，供后续维护、脚本迭代与 Agent 协作参考。

---

## 一、 核心矛盾与调优目标

1. **内存/显存常驻压力大**：35B MoE 模型全量专家权重加载进 RAM 并锁页给 B580 后，常驻占用可达 **~28–30 GB**。在 48GB 或更小内存的机器上长期空跑，会迅速挤占系统可用内存并触发 Windows 内存压缩（Memory Compression），拖慢整机响应。
2. **长上下文与缓存命中率的权衡**：多轮对话 / Agent 工具调用场景下，如果前缀 KV 缓存被频繁顶掉或缺失尾部检查点，每次请求都要从头 prefill 数万 token，首字等待时间（TTFT）会显著拉长。
3. **客户端兼容性**：部分客户端会固定传入较大的 `max_tokens`，在长上下文下容易触发 `400 invalid request`。

---

## 二、 调优参数与原因

### 1. 内存占用控制：按需加载 + 空闲自动卸载
```json
"lazy_load": true,
"idle_unload_s": 1800
```
* **原因**：
  * `lazy_load: true` 让服务启动时仅保留 Python HTTP 监听待命（几乎不占内存），收到第一条请求时再加载模型，避免开机/挂后台白白占用 30 GB RAM。
  * `idle_unload_s: 1800`（30 分钟）在“连续使用不频繁冷启动”与“闲置后归还整机内存”之间取得平衡；卸载前会自动保存会话状态，下次请求时自动重新加载。
* **上游默认建议**：是否设为默认开启需权衡——对内存紧张或日常兼顾其他工作的机器非常有效；但若作为纯专用推理机、希望首次请求零等待，可保持 `lazy_load: false`。

### 2. 动态 KV 显存分配：`--kv int8` + `--kv-grow`
* **原因**：
  * `--kv int8` 将 KV 缓存体积减半，兼顾长上下文容量与精度。
  * `--kv-grow` 让 KV 缓存按当前对话实际达到的长度动态增长，而不是启动时一次性按 `--max-context`（如 128K/256K）占满显存，把富余 VRAM 留给 Expert Cache。
* **副作用与认知**：随着单次对话推进到 4～6 万 token，KV 增长会逐步挤占 Expert Cache 槽位，导致 `expert cache` 命中率下降、生成速度（tok/s）有所回落，**但只影响速度，不影响输出质量**。

### 3. 预填充缓冲区：`--prefill 2048`
* **原因**：相比 `6144`，将 `--prefill` 降至 `2048` 可明显压低大上下文输入时的临时激活内存峰值，减少与专家缓存争抢，提升稳定性。

### 4. 对话前缀 KV 缓存：`--prompt-cache 3` + `--prompt-cache-tail`
* **原因**：
  * 每个检查点仅占用约 **118 MB** 内存，成本极低。设为 `1` 时，一旦同时开启多个对话或触发子任务，主对话的数万 token 缓存会被立刻顶掉；调至 `3` 可稳定保住主对话与并行任务缓存。
  * `--prompt-cache-tail` 在长 Prompt 末尾附近额外保留一个检查点，对 Agent 连续多轮工具调用非常有效，能避免每次只新增几百 token 却从头重算整段历史上下文。
* **排查参考**：
  * `expert cache XX% hit` 影响 **生成速度（tok/s）**；
  * Prompt 前缀缓存命中率影响 **首字延迟（TTFT / prefill 时间）**；
  * **两者均不影响模型回答质量**。若前端在系统提示词靠前位置注入动态变化内容（如实时时间戳），前缀缓存会从变化处失效，属于前缀一致性机制限制。

### 5. 自动适配输出上限：`"fit_max_tokens": true`
* **原因**：当客户端发送的 `prompt_tokens + max_tokens` 超过 `--max-context` 时，开启该项会自动将 `max_tokens` 裁剪到剩余可用窗口内，避免直接报错 `400 invalid request`。

---

## 三、 上游同步建议（面向 `Strata-B580-Qwen4-Kit`）

| 改动项 | 是否建议提交上游 | 说明 |
| :--- | :--- | :--- |
| `--prefill 2048` | 已存在 | 上游 `d55772c` 已合入 |
| `--kv-grow` | **建议提交** | 显著减少初始显存/共享内存预占 |
| `--prompt-cache 3` + `--prompt-cache-tail` | **建议提交** | 仅多占约百 MB 内存，大幅改善多轮/Agent 首字延迟 |
| `"fit_max_tokens": true` | **建议提交** | 消除客户端大 `max_tokens` 引发的 400 报错 |
| `"lazy_load": true` + `"idle_unload_s": 1800` | **建议可选/写进文档** | 适合日常兼顾办公的机器；若默认开启，首条请求会等待 1～2 分钟加载，可能被新手误以为卡死 |

---

## 四、 Strata v0.2.30 (`0.1.79`) B580 (`bmg-g21`) 补丁、去冗余与逐毫秒调优实测

针对上游 `Niko1221/Strata v0.2.30`（引擎 `0.1.79`），在 Intel Arc B580 (`bmg-g21`, Windows) 上完成了源码级补丁移植、冗余剥离与 `STRATA_VERIFY_PROFILE=1` GPU 硬件级逐阶段剖析。补丁文件已同步至 [patches/0.1.79-bmg-g21-lean.patch](patches/0.1.79-bmg-g21-lean.patch)。

### 1. 源码补丁与编译期去冗余（体积 `154.7 MB -> 126.9 MB`）
1. **移植 B580 缓存感知路由补丁**：在 `native_router.hpp`、`native_router.dp.cpp` 与 `verify.cpp` 恢复 `route_adaptive_256_top8`（`STRATA_CACHE_BIAS=0.45` + `STRATA_CACHE_BIAS_MIN_RANK=5`），将 Expert Cache 命中率从 `86%` 拉升至 `93%~95%`。
2. **移除 Windows `iq_kernels.dp.cpp` 禁用 FMA 选项**：移除 `engine/sycl/CMakeLists.txt` 中 Windows 专用的 `/fp:precise /clang:-ffp-contract=off`，恢复 GPU 专家解码的 FMA 融合乘加吞吐。
3. **编译期彻底剔除 `.strata v3 (Q4S)` 冗余**：CMake 构建增加 `-DSTRATA_Q4S=OFF`，剥离 19 个冗余编译单元（`q4s_expert.dp.cpp`、`q4_moe_cpu`、`zstd-dec` 等）与运行期 `#if defined(STRATA_HAVE_Q4S)` 分支。
4. **单卡消除双卡 EP 分支**：将 `verify.hpp` 中 `ep_on()` 固定返回 `false`，编译期死代码消除双卡 Expert Parallelism 逻辑。
5. **正确 AOT 目标**：上游官方预编译包为 `bmg-g31`（Arc Pro B60/B70），B580 必须使用 `-DSTRATA_SYCL_AOT=bmg-g21 -DSTRATA_SYCL_PARITY=OFF -DSTRATA_SYCL_NO_ONEMKL=ON -DSTRATA_GEOMETRY=q4_lite -DSTRATA_Q4S=OFF` 自行编译。

### 2. Windows + Level Zero 逐毫秒根因与极限加速开关
通过 `STRATA_VERIFY_PROFILE=1` 逐阶段硬件时钟定位，发现 `0.1.79` 在 Windows B580 上的两个默认负优化与三个上游隐藏加速开关：

| 环境变量 | 实测单步收益 | 原理说明 |
| :--- | :--- | :--- |
| `STRATA_SYCL_VMM=0` | **省 `-3.6 ms/window`** | 关闭 `0.1.79` 新增的 Level Zero VMM，消除 Windows WDDM 虚拟显存页表映射开销，同时恢复 MTP 接受率 |
| `STRATA_HOST_UNCACHED=0` | **省 `-2.9 ms/window`**（冷轮省 `10+ ms`） | `0.1.79` 通过 `ze_abi.hpp` 默认启用 `ZE_HOST_MEM_ALLOC_FLAG_BIAS_UNCACHED`，导致 CPU 专家池读写 doorbell 与激活张量全部绕过 CPU Cache、`waitCPU` 暴增 20 倍；关闭后 `waitCPU` 从 `3.00 ms` 跌回 `0.14 ms` |
| `STRATA_MMVQ_KREG=1` | **合计再省 `-2.8 ms/window`** | 启用 Q4_K/Q5_K/Q6_K/IQ4_XS 小 batch (1–8 列) KREG kernel，正好匹配 `--spec 3` (`T=4`) 验证窗口 |
| `STRATA_GR_FUSED=1` | 见上 | 启用双 kernel BF16 hyper-connection 读取 |
| `STRATA_IQ_DECODE_FAST=1` | 见上 | 启用更轻量的分组专家 IQ 解码 kernel |

### 3. 1:1 同口径实测对比（B580 12 GB + Ryzen 9 9900X，`--spec 3 --suffix-draft 3 --kv int8`）

#### (A) 原生单卡 `strata.exe` 短上下文（17 tok -> 192 decode，GPU 硬件时钟）
| 版本 / 配置 | Verify 窗口耗时 (`T=4`) | `waitCPU` | 原生 Decode |
| :--- | :---: | :---: | :---: |
| `0.1.74` 本地自定义版（基准） | `21.56 ms/window` | `0.13 ms` | `126.71 tok/s` |
| `0.1.79` 补丁+去冗余（默认 VMM/Uncached） | `27.71 ms/window` | `3.89 ms` | `100.63 tok/s` |
| `0.1.79` 补丁+去冗余 + `VMM=0` | `24.12 ms/window` | `2.90 ms` | `105.27 tok/s` |
| **`0.1.79` 补丁+去冗余 + 终极五开关** | **`18.75 ms/window` (-13%)** | **`0.14 ms`** | **`138.29 tok/s` (+9.1%)** |

#### (B) 生产 `server.py` 7.3K 长上下文（7,309 tok prompt + 512 decode，`temperature=0`，2 轮）
| 版本 / 配置 | Prefill (R1) | Decode (R1 / R2) | 端到端总耗时 (R1) |
| :--- | :---: | :---: | :---: |
| `0.1.79` 原版 `bmg-g21`（无补丁） | `1216.2 tok/s` | `56.6 / 58.6 tok/s` | `15 s` |
| `0.1.79` 补丁+去冗余（默认 env） | `1219.5 tok/s` | `65.3 / 66.7 tok/s` (+15%) | `14 s` |
| `0.1.79` 补丁+去冗余 + 终极五开关 | `1101.9 tok/s` | `72.6 / 78.1 tok/s` (+33%) | `13 s` |
| `0.1.74` 本地自定义版（现役） | `1011.6 tok/s` | **`85.7 / 86.6 tok/s`** | `13 s` |

> **选型结论（已由第 5 节进一步刷新）**：通过第 5 节的 `--kv-resident 32768 --kv int8` + `--mtp-q4 all` + `--prefill auto` + `--vram-reserve-mib 640` + `--short-read 256` 组合，`0.1.79` 精简补丁版已在 **4K → 400K 全上下文区间**全面反超 `0.1.74`。

---

## 五、512K 流式 KV（`--kv int8`）极限调优与 4K–400K 全曲线实测

基于 `0.1.79` 补丁+去冗余专版（`patches/0.1.79-bmg-g21-lean.patch`），我们在 Intel Arc B580 (12 GB) + Ryzen 9 9900X + 48 GB DDR5（Windows 11）上完成了 512K 上下文槽位流式 KV 与长输入 Prefill/Decode 极限调优，完整结果见 [`docs/b580-512k-benchmark-4k-400k.svg`](docs/b580-512k-benchmark-4k-400k.svg) 与 [`docs/bench-512k-curve-native.json`](docs/bench-512k-curve-native.json)。

### 1. 终极满血参数组合（纯 `--kv int8`，不动 KV 精度）
- **核心启动参数**：
  - `--max-context 524288 --kv-resident 32768 --kv int8`：将完整 512K INT8 KV 置于 pinned RAM（`5.16 GiB`；若日常只用 `--max-context 262152` 仅占 `2.58 GiB`），显存仅锁死 32K 活跃窗口，把腾出的 ~2+ GiB 显存全部让给 Expert Cache。
  - `--vram-reserve-mib 640`：由于 `--kv-resident 32768` 已锁死 KV 显存不再增长，将预留从 `1152` 降至 `640` 可再挤出 ~280 个专家槽位，使常驻槽位达到 **`3,745–3,748` slots（6.64 GiB VRAM，仍留 `574 MiB` 安全余量）**，Expert 命中率稳定 **`95.5%–96.4%`**。
  - `--mtp-q4 all --spec 3 --suffix-draft 3`：**本次最大提速杠杆**。4-bit 压缩 MTP 草稿层与输出头，32K 英文长思考每轮接受数从 `2.08` 飙升至 **`2.76 tok/round`（~79% 命中率）**，Decode 直接从 `87.7` 暴涨至 **`114.3–115.0 tok/s`**（`--spec 4 --mtp-q4 all` 在 32K 英文思考最高可达 **`117.37 tok/s`**，但 `--spec 3` 在多轮短回复下最稳）。
  - `--prefill auto`（自动借用 1,574 槽位跑 `8192` chunk）：24K–32K Prefill 从 `2048` chunk 的 `1,126 tok/s` 暴涨至 **`1,755–1,793 tok/s`**（+55%）；128K 以上若改为 `--prefill auto:16384` 可再将 128K Prefill 从 `1,383.5` 提至 **`1,456.8 tok/s`（+5.3%）**。
  - `--short-read 256`：让 ≤256 tokens 的多轮追问/短工具输出直接走 decode window 读入，跳过“借用 1,575 槽位 + ~450 ms 回填”的重型 prefill 路径，80-token 增量 TTFT 从 ~900 ms 砍半至 **`427–458 ms`**。
- **核心环境变量**：
  - `STRATA_SYCL_VMM=0`、`STRATA_HOST_UNCACHED=0`
  - `STRATA_MMVQ_KREG=1`、`STRATA_GR_FUSED=1`、`STRATA_IQ_DECODE_FAST=1`
  - `STRATA_QSA_SCORES_TRANSPOSED=1`、`STRATA_QSA_TOPK_SCAN=1`（24K+ 省 35% QSA scores+topk 开销）
  - `STRATA_SYCL_EXPERT_USM=1`、`STRATA_SYCL_EXPERT_REFILL_ASYNC=1`
  - `STRATA_CACHE_BIAS=0.55`、`STRATA_CACHE_BIAS_MIN_RANK=4`
- **系统级优化：Windows 2 MB Large Pages (`SeLockMemoryPrivilege`)**：
  - 给当前用户授予“锁定内存页”权限并重启后，消除 `VirtualAlloc error 1314`，`18.16 GiB` 模型 Expert Arena 走 2 MB 物理大页，页表项减少 512 倍，防止长时间后台挂机被 Windows 换出到页面文件。

### 2. 服务端 `vram_fit.py` 误降级避坑补丁（`patches/0.2.30-vram-fit-user-prefill.patch`）
- 上游 `0.2.30` 的 `terminal/strata_control/vram_fit.py`（L310）默认写死 `prefill_fixed=not str(pf).startswith("auto")`，在 12 GB B580 跑 256K/512K 时会误判显存不足并将 `--prefill auto` 强行降级为 `chunks of 256`（导致 API Prefill 暴跌 7 倍至 `241 tok/s`）。
- 修复：应用 `patches/0.2.30-vram-fit-user-prefill.patch`（允许 `user_args` 锁定 `--prefill`），并在 JSON 配置中加入 `"user_args": ["--vram-reserve-mib", "640", "--kv-resident", "32768", "--prefill", "auto"]`。实测修复后通过 `server.py` HTTP API 即可满血跑出 **`1,793.1 tok/s` Prefill** 与 **`101.2 tok/s` 峰值 Decode**。

### 3. 实测负优化项（请勿开启）
- **`STRATA_PROMPT_ATTN_UNION=1`**：在 24K（`1348 → 1321`）与 128K（`1456.8 → 1345.7 tok/s`）均实测变慢，保持关闭。
- **`--lookup-chain 2` + `--spec 5/6`**：显著拉长单轮 verify 窗口（`32–36 ms/rd`），英文思考 Decode 暴跌至 `57–68 tok/s`，保持关闭。
- **`--kv-grow`（Windows WDDM）**：强制依赖 `STRATA_SYCL_VMM=1`，在 Windows 下额外付出 `+3.6 ms/window` 惩罚；Windows 单卡 12 GB 优先用 `--kv-resident 32768` + `STRATA_SYCL_VMM=0`。

---

## 六、DFlash2 深度调优、手写 SYCL `Q8_0` 内核与桌面内存防锁死

### 1. 纯 DFlash2 替代 MTP + 参数甜点（`--spec 7 --suffix-draft 8 --draft-conf 0.40`）
- **不要同时开 `--draft dflash2` 和 `--mtp`**：MTP 仅作 fallback 不叠加加速，反而浪费 ~160 MiB 显存（少 ~200 专家槽位）。纯 DFlash2 可把常驻专家槽位拉到 `3,951`（Q4_0）/ `3,880`（Q8_0）。
- **11 组控制变量 A/B 结论**（[`docs/bench-dflash2-ab.json`](docs/bench-dflash2-ab.json)、[`docs/bench-dflash2-ab-part2.json`](docs/bench-dflash2-ab-part2.json)）：
  - **`--spec 7` 是黄金甜点**：正好匹配 DFlash2 `block_size = 8` 去掉当前 token 后的 7 个草稿槽；`--spec 4/5` 吃不满（`111–113 tok/s`），`--spec 8` 超出 block 拉高单步耗时（`113.5 tok/s`）。
  - **`--suffix-draft 8` 零显存白嫖**：代码重构与重复结构场景接受率直涨 `+2.5% ~ +5.1%`，HTTP 实战代码重构轮最高 **`142.9 tok/s`**。
  - **`--draft-conf 0.40` 为唯一最优平衡点**：调低（`0.30/0.35`）拖慢英文自由推理，调高（`0.50`）砍掉过多草稿导致均速跌至 `107.8 tok/s`。

### 2. SYCL `Q8_0` DFlash2 内核补丁（`patches/0.2.30-sycl-dflash2-q8_0.patch`）
- 上游 SYCL 后端（`engine/sycl/src/kernels/cuda/dflash2.dp.cpp`）原生仅实现 `Q4_0` 路径，加载 `Q8_0` pack 会直接报错 `df2_q8_tile: the SYCL drafter runs the Q4_0 pack only`。
- 我们在 `dflash2.dp.cpp` 中补齐了：
  1. `df2_q8_tile`：将 34 字节 GGML `Q8_0` block（2B fp16 scale + 32B int8）重排为与 CUDA 一致的 8-row × 512-col 分块 `qs` 平面（4096 B/step）与 `d` 平面。
  2. `gemm8p_launch` / `gemm8p_nc`：对称于 `gemm4p_launch` 的 SIMD16 pair 内核，直接按 `sycl::int4` 加载 16 字节 int8 权重执行 4 次 `STRATA_DP4A`，免去 Q4_0 的位运算解包。
- **实测收益**（[`docs/bench-dflash2-q8-vs-q4.json`](docs/bench-dflash2-q8-vs-q4.json)）：仅多占 `153 MiB` 显存（`-71` 槽位，`3,951 → 3,880`），3 轮综合 Decode 从 `120.01` 飙升至 **`125.14 tok/s`（+5.13 tok/s）**，总接受率 `74.3% → 77.4%`（英文推理 `+5.9%`），`tok/rd` 从 `2.85 → 3.30`。
- **单可执行文件双兼容**：编译后的同一个 `strata.exe` 同时支持 `Q4_0` 与 `Q8_0` 两种 DFlash2 pack（按 pack 内 tensor dtype 自动分发 `gemm4p_launch` / `gemm8p_launch`），**无需维护两个 exe 版本**；12 GB B580 日常直接推荐 `Q8_0` pack，`Q4_0` 仅作为显存紧张（高分屏接独显 / 多路并发）时的备选。

### 3. 48 GB 桌面机内存与 Commit 红线调优（`STRATA_NO_LARGEPAGES=1` + 页面文件）
- **物理内存锁死问题**：开启 Windows `SeLockMemoryPrivilege` 后，`strata.exe` 会用 2 MB Large Pages 把 `18.6 GiB` 专家池物理锁死在 RAM（不可分页），叠加 ~10–11 GiB WDDM 显存镜像与 2.58 GiB 256K 流式 KV 后，48 GB（45.66 GB 可用）机器总物理内存会顶到 `44.1 / 45.7 GB`（96.6%）。
  - **解法**：在日常生产配置 `env` 中加入 `"STRATA_NO_LARGEPAGES": "1"`（保留系统大页权限供压测随时启用）。实测 `Q4_0` 开大页 `119.72 tok/s` vs 关大页 `120.01 tok/s`，**零掉速**，物理内存占用立刻从 `96.6%` 降至 `~81%`（多腾出 ~7 GB 物理内存）。
- **虚拟内存提交（Commit Limit）红线问题**：满血 `strata.exe` 单进程虚拟提交约 `32.9 GB`，若 Windows 手动固定了较小的 `pagefile.sys`（如 9.5 GB，导致总 Commit Limit 仅 `54.9 GB`），即使物理内存还剩 8 GB，总 Commit 也会顶到 `98.7%` 引发浏览器/IDE 闪退。
  - **解法**：将 Windows 分页文件设为 **自动管理** 或手动扩充至 **初始 `16384 MB` / 最大 `32768 MB`**（仅作虚拟提交记账空间，实测硬盘仅写入 ~1 GB，不会狂写 SSD），重启后 Commit Limit 升至 `62–78 GB` 彻底消除红线。

### 4. 补集低内存模式实测（`--resident-experts --resident-budget-gib <N>`）
默认 `ArenaExpertSource` 会在内存保留全量 10,240 专家（`18.6 GiB`）并与显存 3,880 热专家（`6.88 GiB`）重复。启用 `--resident-experts`（`FileExpertSource` 补集模式）仅在内存保存显存未命中的补集专家，配合 `--resident-budget-gib` 可进一步将冷尾专家留在 NVMe SSD 按需读取（8K 代码实测，`--kv int8`，Q8_0 DFlash2，`STRATA_NO_LARGEPAGES=1`）：

| 档位 | `strata` 物理内存 (`WS`) | 虚拟提交 (`Priv`) | 整机内存占比 | Prefill | Decode | 速度变化 |
|---|---:|---:|---:|---:|---:|---:|
| 默认全量 Arena | 21.68 – 32.04 GiB | 32.72 GiB | 74% – 97% | 1,633.2 | 101.25 tok/s | 基准 |
| `--resident-experts`（全补集） | **14.91 GiB** | 29.30 GiB | 64.1% | **1,681.1** | 93.30 tok/s | -7.8% |
| **`--resident-experts --resident-budget-gib 8`（推荐）** | **8.68 – 15.33 GiB** | **23.46 GiB (-9.3G)** | **52.8% – 65.4%** | 1,406.9 | **92.72 tok/s** | **-8.4%** |
| `--resident-experts --resident-budget-gib 6` | 15.38 GiB | 21.78 GiB (-10.9G) | 65.7% | 1,422.1 | 89.15 tok/s | -11.9% |
| `--resident-experts --resident-budget-gib 4` | 15.52 GiB | 19.77 GiB (-13.0G) | 66.3% | 1,354.2 | 91.20 tok/s | -9.9% |

> **生产选型**：`--resident-experts --resident-budget-gib 8` 以 **-8.4%** 速度换回 **-6.4 GiB 物理内存与 -9.3 GiB 虚拟提交**，整机常驻 GPU 启动后内存仅 **52.8%**（24.1 / 45.7 GB），同时彻底消除 48 GB 桌面机 Commit 红线。


