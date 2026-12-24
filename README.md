# Strata-B580-Qwen4-Kit（Intel Arc B580 本地满血部署与深度调优套件）

基于开源项目 [Niko1221/Strata](https://github.com/Niko1221/Strata)（MIT License）为 **Intel Arc B580 / B570（Battlemage `bmg-g21` 12 GB）** 深度调优编译的 **SYCL Xe2 XMX 专版套件**，开箱运行 **`Qwen4-35B-A3B`**（最高支持 **256K / 512K 流式 `kv int8`**），免安装 Intel oneAPI SDK。

---

**[2026-12-23 更新：v0.2.41 合并补丁与 GGUF LoRA 移植](docs/v0.2.41-lora-port-20261223.md)**

上游基准已升级到 `Niko1221/Strata v0.2.41`（Engine `0.1.93`）。新增统一补丁 [`patches/0.2.41-b580-qwen4-kit.patch`](patches/0.2.41-b580-qwen4-kit.patch)（13 个文件，+567 / -24 行），合并 `bmg-g21` AOT 精简与 `native_router` cache-bias、SYCL `Q8_0` DFlash2、`vram_fit --prefill auto`、Live TEMP，以及旧生产栈的 **GGUF LoRA 私有内存注入**。构建使用 [`build-v0.2.41-bmg-g21.cmd`](build-v0.2.41-bmg-g21.cmd)。实测 LoRA 122/122 目标全部生效、MTP-3 下 decode 与无 LoRA 对照同档；DFlash2 补测（单轮）：Q4_0 中文/Python/文档 71.7 / 114.8 / 93.4 tok/s，Q8_0 73.1 / 111.3 / 98.0 tok/s（详见报告）。旧 v0.2.30 的 4 个拆分补丁保留作历史参考。

**[2026-12-14 更新：xhigh 退火与有效输出检查](docs/b580-xhigh-20261214.md)**

旧四题表保留作历史记录。旧版原生脚本传入 `temp=0.45`，v0.2.30 SYCL 的 `GEN` 解析器读取 `temperature=` 并忽略未知键，默认温度为 0。历史运行缺少有效温度证据，不能将下表当作已验证的 0.45 采样成绩。


## 核心亮点

- **手写 SYCL `Q8_0` DFlash2 内核**：补齐上游 SYCL 后端缺失的 `df2_q8_tile` 与 SIMD16 pair `gemm8p_launch`（`STRATA_DP4A`），**同一个 `strata.exe` 同时兼容 `Q4_0` 与 `Q8_0` DFlash2 pack**；在 B580 上仅多占 153 MiB 显存，综合 Decode 稳涨 **`+5.13 tok/s`**、接受率 **`+3.1%`**（英文推理 `+5.9%`）。
- **256K 真实工况全档高速**：在 4 轮连续真实工程任务（英文架构文档 + 中文别墅外墙 3D 建模方案 + Three.js 网页前端 + 微信小程序，脚本标称 `temp=0.45`，实际未核实）下：
  - **`Q4_K_M`**：Prefill 峰值 **`1,782 tok/s`**，64K 综合 Decode **`108.98 tok/s`**，256K 满上下文仍稳 **`90.01 tok/s`**（HTTP 代码重构实战峰值 **`142.9 tok/s`**）。
  - **纯 `Q8_0`**：Prefill 峰值 **`1,513 tok/s`**，32K 综合 Decode **`91.62 tok/s`**，128K 仍稳 **`85.46 tok/s`**，256K **`69.37 tok/s`**。
- **清晰可维护的上游补丁体系**：当前基准为上游 `Niko1221/Strata v0.2.41`，全部本地修改收敛在单个 [`patches/0.2.41-b580-qwen4-kit.patch`](patches/0.2.41-b580-qwen4-kit.patch)（**13 个文件，+567 / -24 行**），覆盖 bmg-g21 AOT 精简、native_router cache-bias、SYCL Q8_0 DFlash2、vram_fit、Live TEMP 与 GGUF LoRA 移植；详见 [`docs/UPSTREAM_DIFF.md`](docs/UPSTREAM_DIFF.md) 与 [`docs/v0.2.41-lora-port-20261223.md`](docs/v0.2.41-lora-port-20261223.md)。旧 v0.2.30 的 4 个补丁仍保留在 `patches/` 作历史参考。

---

## 实测性能：`Q4_K_M` vs 纯 `Q8_0`（4K → 256K 真实业务工况）

> **测试平台**：Intel Arc B580 (12 GB) + AMD Ryzen 9 9900X + 48 GB DDR5（Windows 11）  
> **统一配置**：`Strata 0.1.79` Patched+Lean（`bmg-g21` AOT）+ **SYCL `Q8_0` DFlash2** (`--spec 7 --suffix-draft 8 --draft-conf 0.40`) + `--max-context 262152 --kv-resident 32768 --kv int8 --prefill auto --short-read 256 --vram-reserve-mib 640` + `STRATA_NO_LARGEPAGES=1`  
> **测试任务**：不做合成针海，每档连续跑 4 轮真实工程任务（R1 英文架构文档 / R2 中文别墅 3D 建模方案 / R3 Three.js 3D 选砖网页前端 / R4 微信小程序选砖报价模块，每档输出 `2,200 tokens`，脚本标称 `temp=0.45, top_p=0.95`）

![Intel Arc B580 Q4_K_M vs Q8_0 4K-256K Real Workload](docs/b580-q4-vs-q8-256k-real-workload.svg)

### 1. `Q4_K_M` 主模型（专家 18.6 GB，B580 常驻 `3,880` 槽）——日常推荐

| 上下文 | R1 Prefill | R1 首字延迟 | 多轮增量 TTFT | 英文文档 | 中文+3D建模 | 网页前端 | 小程序 | **4 轮综合 Decode** | DFlash2 接受率 | **4 轮真实总耗时** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **4K** | 1,437.4 tok/s | 2.85 s | 0.48 s | 88.7 | 101.4 | 98.0 | 103.4 | **97.53 tok/s** | 67.1% | 26.8 s |
| **8K** | 1,680.1 tok/s | 4.88 s | 1.01 s | 94.5 | 108.2 | 108.9 | 111.3 | **105.30 tok/s** | 69.0% | 28.8 s |
| **16K** | **1,782.0 tok/s** | 9.19 s | 0.74 s | 98.7 | 109.6 | 111.3 | 97.7 | **103.93 tok/s** | 69.3% | 32.5 s |
| **32K** | 1,770.6 tok/s | 18.51 s | **0.48 s** | 106.5 | 102.7 | 95.8 | 111.8 | **103.89 tok/s** | 69.2% | 41.1 s |
| **64K** | 1,648.1 tok/s | 39.77 s | 0.78 s | **114.5** | **111.7** | 96.8 | **115.2** | **108.98 tok/s** | **73.5%** | 62.2 s |
| **128K** | 1,404.2 tok/s | 93.35 s | 0.88 s | 93.8 | 102.0 | 95.5 | 101.9 | **98.17 tok/s** | 71.0% | 118.4 s |
| **256K** | **1,053.1 tok/s** | 239.30 s | 1.10 s | 89.0 | 91.2 | 85.1 | 95.4 | **90.01 tok/s** | 69.0% | 267.0 s |

### 2. 纯 `Q8_0` 主模型（专家 31.88 GB，B580 常驻 `2,211` 槽）——高精度档

| 上下文 | R1 Prefill | R1 首字延迟 | 多轮增量 TTFT | 英文文档 | 中文+3D建模 | 网页前端 | 小程序 | **4 轮综合 Decode** | DFlash2 接受率 | **4 轮真实总耗时** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **4K** | 497.6 tok/s* | 8.23 s | 0.68 s | 73.5 | 85.3 | 79.6 | 82.5 | **80.00 tok/s** | 66.8% | 37.7 s |
| **8K** | 1,446.6 tok/s | 5.66 s | 1.17 s | 72.7 | 82.2 | 80.1 | 74.4 | **77.18 tok/s** | 64.8% | 37.6 s |
| **16K** | **1,513.1 tok/s** | 10.83 s | 0.69 s | 77.3 | 83.1 | 77.1 | 78.3 | **78.88 tok/s** | 68.9% | 40.7 s |
| **32K** | 1,500.6 tok/s | 21.84 s | **0.66 s** | 83.7 | **96.4** | **91.6** | **95.9** | **91.62 tok/s** | 69.2% | 47.8 s |
| **64K** | 1,366.0 tok/s | 47.98 s | 1.20 s | **87.4** | 91.4 | 89.6 | 84.5 | **88.16 tok/s** | **72.3%** | 76.5 s |
| **128K** | 1,225.3 tok/s | 106.97 s | 1.88 s | 81.9 | 91.9 | 81.8 | 87.0 | **85.46 tok/s** | 71.8% | 138.3 s |
| **256K** | **947.5 tok/s** | 265.96 s | 0.83 s | 69.3 | 73.7 | 66.9 | 68.0 | **69.37 tok/s** | 68.0% | 300.1 s |

> *注：Q8_0 4K 档含首次冷盘分页加载开销；原始数据见 [`docs/bench-q4-vs-q8-256k.json`](docs/bench-q4-vs-q8-256k.json)。  
> 另附：此前 `512K` 上下文（4K → 400K，`temp=0`）全曲线实测见 [`docs/b580-512k-benchmark-4k-400k.svg`](docs/b580-512k-benchmark-4k-400k.svg)（400K 仍达 `84.13 tok/s`）。

### 3. 选型建议
- **`Q4_K_M`（绝大多数场景首选）**：4K–256K 比纯 `Q8_0` 快 **18%–30%**，256K 端到端省 33 秒，物理内存占用少 ~13 GB；搭配 `Q8_0` DFlash2 草稿，HTTP 代码重构实战可飙至 **`142.9 tok/s`**。
- **纯 `Q8_0`（48 GB+ 内存极客高精度档）**：适合对代码/复杂逻辑容错率要求极高的离线批处理，128K 下依然能跑出 **`85.5 tok/s`**。

---

## 硬件、内存与系统配置建议

- **显卡**：**Intel Arc B580 / B570（Battlemage `bmg-g21` 12 GB）**，更新至最新 Intel Arc 驱动（多显平台建议显示器插核显，将完整 12 GB 独显留给模型）。
- **内存与虚拟内存（重要）**：
  - 默认全量 Arena 模式下，`Q4_K_M` + 256K `kv int8` 实际物理内存占 `~21–32 GB`，虚拟提交（Commit）约 `33 GB`。
  - **强烈推荐低内存补集模式（`--resident-experts --resident-budget-gib 8`）**：显存装最热的 3,880 个专家，内存仅保留 8 GiB 热补集（极少数冷专家按需直读 NVMe），实测仅付出 **-8.4%** Decode 速度（`101.3 → 92.7 tok/s`），即可将 `strata.exe` 物理内存压至 **`8.7–15.3 GiB`**、虚拟提交直砍 **`-9.3 GiB`**（48 GB 机器整机内存从 **97% 降至 53%–65%**，32 GB 机器也能轻松流畅运行）。
  - 48 GB 桌面机同时建议在配置 `env` 中加 **`STRATA_NO_LARGEPAGES=1`**（零掉速，避免 2 MB 大页物理锁死），并将 Windows 页面文件设为 **自动管理** 或 **16–32 GB**。
  - 生产服务建议 **常驻 GPU**（`"lazy_load": false`, `"idle_unload_s": 0`, 关闭 `vram_elastic`），不卸载到内存；需要释放时直接完整卸载清空显存与内存。
- **硬盘**：NVMe SSD，剩余空间 ≥ 80 GB（存放 `Q4_K_M` + `PLE-BF16` + `Q8_0 DFlash2`）。
- **系统**：Windows 10/11 x64 + Python 3.10–3.12。

---

## 快速部署与本地维护

### 开箱使用（面向群友）
1. 前往 **[Releases](../../releases)** 下载整合包并解压至纯英文路径（如 `D:\Qwen4-B580`）。
2. 运行 **`1-一键下载并打包模型.cmd`**（支持 HuggingFace 官方源与国内 `hf-mirror.com`，打包完成后会根据本机内存推荐并引导选择默认省内存档位）。
3. 运行 **`2-一键启动服务.cmd`**，启动前会显示当前配置摘要：
   - **直接按回车**：沿用已保存配置秒启，暴露标准 OpenAI / Anthropic 接口 `http://127.0.0.1:8095/v1`（可直接接入 Cherry Studio / Open WebUI / Pi / Claude Code / Cursor）。
   - **输入 `c` 进入自定义设置菜单**（修改后自动写回 `config\strata-b580-q4km.json` 持久生效，同时锁定 `--kv int8` 与模型常驻显存不卸载）：
     - **内存模式 / 省内存档位**：关闭省内存（全量 Arena 满血）、全补集无盘读（`~11.7 GiB`）、省内存 `10 / 8 / 6 / 4 GiB` 档位
     - **其他自定义项**：上下文窗口（`64K / 128K / 256K`）、前缀缓存槽位（`--prompt-cache 3 / 1`）、显存预留（`--vram-reserve-mib 640 / 1152` 或自定义）、Prefill 策略（`auto / 2048`）、思考力度（`low / high / xhigh`）、采样温度预设（`0.45 / 0.75 / 0.0` 或自定义）、监听地址与端口（`127.0.0.1` 或局域网 `0.0.0.0`）、Windows 2MB 大页开关（`STRATA_NO_LARGEPAGES`），以及按本机内存**一键恢复推荐配置 (`r`)**。
   - **命令行直达示例**（免交互）：`2-一键启动服务.cmd -MemoryMode 8 -MaxContext 131072 -PromptCache 1 -NoPrompt`（`MemoryMode` 支持 `full / all / 10 / 8 / 6 / 4`）。

### 与上游 `Niko1221/Strata` 差异及升级同步
当前基准为上游 `v0.2.41`（Engine `0.1.93`），全部本地修改收敛在单个统一补丁中（暂缓向上游提 PR，待本地长期稳定后再评估）：
- [`patches/0.2.41-b580-qwen4-kit.patch`](patches/0.2.41-b580-qwen4-kit.patch) — bmg-g21 AOT 精简与 `native_router` cache-bias、SYCL Q8_0 DFlash2、vram_fit `--prefill auto`、Live TEMP、GGUF LoRA 私有内存注入
- [`build-v0.2.41-bmg-g21.cmd`](build-v0.2.41-bmg-g21.cmd) — VS 2026 + oneAPI icx + Ninja 的 bmg-g21 AOT 构建脚本
- [`docs/v0.2.41-lora-port-20261223.md`](docs/v0.2.41-lora-port-20261223.md) — 移植记录、LoRA 限制、构建/测试结果与基准 JSON 说明

旧的 `v0.2.30` 四个拆分补丁（`0.1.79-bmg-g21-lean.patch`、`0.2.30-sycl-dflash2-q8_0.patch`、`0.2.30-vram-fit-user-prefill.patch`、`0.1.79-live-temp-switch.patch`）保留在 `patches/` 目录作历史参考，应用到 `v0.2.41` 时只使用统一补丁。完整文件差异说明与上游升级重放步骤见 **[`docs/UPSTREAM_DIFF.md`](docs/UPSTREAM_DIFF.md)**，深度调优方法论与负优化避坑记录见 **[`agent.md`](agent.md)**。

---

## 致谢与协议

- 引擎核心来自 [Niko1221/Strata](https://github.com/Niko1221/Strata)（**MIT License**），本仓库保留原许可证与版权声明。
- 模型权重来自 [unsloth/Qwen4-35B-A3B-GGUF](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF)、RadixArk DFlash2 与 Qwen 官方团队。
