# Strata-B580-Qwen4-Kit（Intel Arc B580 本地满血部署一键包）

基于开源项目 [Niko1221/Strata](https://github.com/Niko1221/Strata)（MIT License）为 **Intel Arc B580 (12 GB)** 深度调优编译的 **SYCL Xe2 XMX (`bmg-g21`) 专版一键部署套件**，面向群友开箱即用运行 **`Qwen4-35B-A3B`**，免安装 Intel oneAPI SDK。

---

## 实测性能（Intel Arc B580 12 GB + Ryzen 9 9900X + 48 GB RAM）

### 最新：`Strata 0.1.79` Patched+Lean（`bmg-g21` AOT）· 512K 流式 KV 全曲线实测（4K → 400K）

> 配置：`--max-context 524288 --kv-resident 32768 --kv int8 --prefill auto (8192) --spec 3 --mtp-q4 all --vram-reserve-mib 640 --short-read 256` | `3,745–3,748` 常驻专家槽位（Dedicated VRAM `10.91 / 12.0 GiB`）| Windows `2 MB Large Pages` | 语料：真实 Strata 代码库，每档 3 轮（R1 英文架构 + 埋针 / R2 中文分析 / R3 代码实战，合计 `4,200 tokens` 输出）

![Intel Arc B580 512K Streaming KV Benchmark (4K - 400K)](docs/b580-512k-benchmark-4k-400k.svg)

| 上下文 | R1 满额 Prefill | 3 轮输出 | R1 英文 | R2 中文 | R3 代码 | **3 轮综合 Decode** | 单轮耗时 | 针海 |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| **4K** (4,062) | **1,523.8 tok/s** (2.7s) | 4,200 tok | 108.21 | 108.45 | 112.69 | **109.74 tok/s** | 22.22 ms | ✅ |
| **8K** (8,157) | **1,746.5 tok/s** (4.7s) | 3,685 tok | 113.74 | 105.45 | 109.39 | **110.00 tok/s** | 22.59 ms | ✅ |
| **16K** (16,347) | **1,793.5 tok/s** (9.1s) | 4,200 tok | 112.16 | 111.42 | 109.55 | **111.03 tok/s** | 23.01 ms | ✅ |
| **32K** (32,731) | **1,755.3 tok/s** (18.6s) | 4,200 tok | **115.04** | 108.80 | 108.00 | **110.53 tok/s** | 24.02 ms | ✅ |
| **64K** (65,498) | **1,622.1 tok/s** (40.4s) | 4,200 tok | 104.67 | **111.76** | 98.07 | **104.54 tok/s** | 24.83 ms | ✅ |
| **128K** (131,032) | **1,383.5 tok/s** (94.7s) | 4,200 tok | 98.22 | 96.16 | 92.57 | **95.59 tok/s** | 26.01 ms | ✅ |
| **256K** (262,104) | **1,021.0 tok/s** (256.7s) | 4,200 tok | 87.59 | 86.82 | 89.74 | **88.04 tok/s** | 28.66 ms | ✅ |
| **400K** (409,560) | **785.0 tok/s** (521.7s) | 4,200 tok | 83.79 | 85.60 | 83.02 | **84.13 tok/s** | 29.56 ms | ✅ |

- **100 倍上下文（4K → 400K）**：单轮步进仅从 `22.2 ms` 增至 `29.6 ms`，综合 Decode 仍稳在 **`84.1 tok/s`**（仅下降 `-23%`），8 / 8 全档位针海 100% 精准命中；原始实测 JSON 见 [`docs/bench-512k-curve-native.json`](docs/bench-512k-curve-native.json)，补丁与深度调优细节见 [`agent.md`](agent.md) 与 [`patches/`](patches/)。

### 进阶加速：手写 SYCL `Q8_0` DFlash2 内核（8K 代码库 3 轮实测 · `125.14 tok/s`）

> 上游 Strata SYCL 后端原生仅支持 `Q4_0` DFlash2 pack；本仓库新增补丁 [`patches/0.2.30-sycl-dflash2-q8_0.patch`](patches/0.2.30-sycl-dflash2-q8_0.patch)，补齐 `df2_q8_tile` 与 SIMD16 pair `gemm8p_launch` 内核（`STRATA_DP4A`），全程锁定 `--kv int8 --kv-resident 32768` + `STRATA_NO_LARGEPAGES=1`（防止 48 GB 桌面内存锁死）：

| DFlash2 组合 | 专家槽位 | **3 轮综合 Decode** | **总接受率** | tok/rd | 英文 (t=0.45) | 代码 (t=0.45) | 确定性 (t=0) |
|---|---:|---:|---:|---:|---:|---:|---:|
| `Q4_0` 基线 (`--spec 6 --suffix-draft 3`) | 3,951 | 118.02 tok/s | 69.2% | 2.79 | 110.5 | 128.5 | 116.0 |
| `Q4_0` 调优 (`--spec 7 --suffix-draft 8`) | 3,951 | 120.01 tok/s | 74.3% | 2.85 | 111.4 | 127.0 | 123.8 |
| **`Q8_0` 补丁 (`--spec 7 --suffix-draft 8`)** | **3,880** | **125.14 tok/s (+5.13)** | **77.4% (+3.1%)** | **3.30** | **114.5 (74.5%)** | **134.6 (80.8%)** | **129.2 (76.4%)** |

- **HTTP 生产接口实战代码重构**：在 `8095` 上连续 3 轮写代码/重构/单测（2,049 tok），平均 **`124.4 tok/s`**，代码重构轮峰值 **`142.9 tok/s`**（接受率 `78.5%`）。原始数据见 [`docs/bench-dflash2-q8-vs-q4.json`](docs/bench-dflash2-q8-vs-q4.json)。
- **单可执行文件双兼容**：打上补丁后的**同一个 `strata.exe` 自动兼容 `Q4_0` 和 `Q8_0` 两种 DFlash2 pack**，无需维护两份 exe；日常 12 GB B580 直接推荐 `Q8_0` pack。
- **48 GB 桌面机内存建议**：日常配置建议加 `STRATA_NO_LARGEPAGES=1`（零掉速，物理内存从 96% 降至 ~81%），并将 Windows 虚拟内存设为自动管理或 `16–32 GB`（避免 `strata.exe` 33 GB 提交撞上系统 Commit 上限）。

### 历史基线：`0.1.74` 各量化档位对照（176K 上下文）

> 开启新版 2026-12-07 MTP 投机采样（`iq4_nl`, `--spec 3 --suffix-draft 3`）+ `--prefill 2048` 显存置换优化 + B580 Xe2 XMX/DPAS 原生加速（176K 超长上下文实测）：

| 量化档位 | 专家体积 | B580 显存槽 (命中率) | 实时 Decode 速度 | 新增 Prefill 速度 | 适用人群 |
|---|---:|---:|---:|---:|---|
| **`Q4_K_M`（默认推荐）** | **18.16 GiB** | **2,934 槽 (~91%)** | **104 – 121 tok/s** | **800 – 1,033 tok/s** | **32 GB+ 内存通用甜点档** |
| `混合 Q4/Q6/Q8` | 23.33 GiB | ~2,031 槽 (~89%) | 85 – 93 tok/s | 700 – 900 tok/s | 48 GB 内存进阶平衡档 |
| `纯 Q8_0` | 31.88 GiB | **1,672 槽 (~83%)** | **83 – 94.9 tok/s** | **574 – 708 tok/s** | **48 GB+ 内存高精建模/代码档** |

- **多轮 Prompt Cache 复用**：默认开启 `--prompt-cache 2`，多轮对话自动复用 90%–99% 历史 KV，增量补读 TTFT 低至 `0.11 – 0.37s`。
- **暴露标准 OpenAI 接口**：`http://127.0.0.1:8095/v1`（可直接接入 Cherry Studio / Open WebUI / Pi / Claude Code / Cursor 等任意客户端）

---

## 硬件与环境要求

- **显卡**：**Intel Arc B580 / B570（Battlemage `bmg-g21` 12 GB）**，需更新至最新 Intel Arc 显卡驱动  
  > 注意：当前预编译 `strata.exe` 为 `bmg-g21` AOT 专编，不支持 Arc A770/A750（Alchemist）。
- **内存**：推荐 **32 GB 及以上**（运行默认 `Q4_K_M`）；如需跑 `Q8_0` 推荐 48 GB+。
- **硬盘**：建议 **NVMe SSD**，剩余空间 ≥ 80 GB（存放 `Q4_K_M` + `PLE-BF16` + `MTP`）。
- **系统与运行环境**：Windows 10/11 x64 + Python 3.10–3.12（`intel-runtime` 已内置在 Release 包内，无需安装 oneAPI）。

---

## 三步开箱即用

### 第 1 步：下载绿色整合包
前往本仓库 **[Releases](../../releases)** 页面，下载最新版 `strata-b580-qwen4-win64-v0.1.74.zip`，解压到 **纯英文路径**（如 `D:\Qwen4-B580`）。

### 第 2 步：一键下载推荐模型并自动打包
双击运行 **`1-一键下载并打包模型.cmd`**：
- 支持选择 **HuggingFace 官方源** 或 **国内镜像（`https://hf-mirror.com`）**；
- 自动拉取推荐甜点组合（来自 `unsloth/Qwen4-35B-A3B-GGUF`）：
  1. `Qwen4-35B-A3B-Q4_K_M.gguf`（主模型，推荐首选）
  2. `Qwen4-35B-A3B-PLE-BF16.gguf`（PLE 词表，SSD 直读不占显存）
  3. `mtp-Qwen4-35B-A3B-Q8_0-20261207.gguf`（新版 MTP 投机草稿权重）
- 自动执行 Strata 原生切分与 `iq_pack` / `mtp_pack` 打包，并生成 `config\strata-b580-q4km.json`。

### 第 3 步：一键启动本地 OpenAI 服务
双击运行 **`2-一键启动服务.cmd`**：
- 自动注入 B580 满血环境变量与避坑参数，启动 `http://127.0.0.1:8095/v1`；
- 在客户端中填写：
  - **API Base URL**：`http://127.0.0.1:8095/v1`
  - **API Key**：任意非空字符（如 `local`）
  - **Model ID**：`Qwen4-35B-A3B-Strata-B580`
- 不用时双击 **`3-卸载模型释放显存.cmd`** 一键释放显存与内存。

---

## B580 实测避坑清单（脚本已默认规避，勿手动改动）

1. **禁止添加 `--mtp-draft-vocab` 或在 `--mtp` 目录放入 `draft_vocab.bin`**：会触发慢速 gathered draft head，多占 170 MiB 显存且 Decode 速度腰斩。
2. **禁止开启 `STRATA_TOPK_MASS`**：会破坏 SYCL 静态核路径，Decode 暴跌至 10–14 tok/s。
3. **MTP 与显存预留保持 `--spec 3 --suffix-draft 3 --prefill 2048 --vram-reserve-mib 1152`**：`--spec 4/5` 接受率下降反而变慢；128K/176K 长上下文下若 `--vram-reserve-mib` 低于 `1024`，Windows WDDM 易触发 PCIe 共享显存分页导致速度腰斩。
4. **多显平台建议把显示器插在核显上**：可把 B580 完整 12 GB 显存全部让给专家缓存，速度最高可再提 20%+。

---

## 致谢与协议

- 引擎核心来自 [Niko1221/Strata](https://github.com/Niko1221/Strata)（**MIT License**），本仓库保留原许可证与版权声明。
- 推荐量化权重来自 [unsloth/Qwen4-35B-A3B-GGUF](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF) 与 Qwen 官方团队。
