# Strata-B580-Qwen4-Kit（Intel Arc B580 本地满血部署一键包）

基于开源项目 [Niko1221/Strata](https://github.com/Niko1221/Strata)（MIT License）为 **Intel Arc B580 (12 GB)** 深度调优编译的 **SYCL Xe2 XMX (`bmg-g21`) 专版一键部署套件**，面向群友开箱即用运行 **`Qwen4-35B-A3B`**，免安装 Intel oneAPI SDK。

---

## 实测性能（Intel Arc B580 12 GB + Ryzen 9 9900X + 48 GB RAM）

> 开启新版 2026-12-07 MTP 投机采样（`iq4_nl`, `--spec 3 --suffix-draft 3`）+ `--prefill 2048` 显存置换优化 + B580 Xe2 XMX/DPAS 原生加速（176K 超长上下文实测）：

| 量化档位 | 专家体积 | B580 显存槽 (命中率) | 实时 Decode 速度 | 新增 Prefill 速度 | 适用人群 |
|---|---:|---:|---:|---:|---|
| **`Q4_K_M`（默认推荐）** | **18.16 GiB** | **2,934 槽 (~91%)** | **104 – 121 tok/s** | **800 – 1,033 tok/s** | **32 GB+ 内存通用甜点档** |
| `混合 Q4/Q6/Q8` | 23.33 GiB | ~2,031 槽 (~89%) | 85 – 93 tok/s | 700 – 900 tok/s | 48 GB 内存进阶平衡档 |
| `纯 Q8_0` | 31.88 GiB | **1,672 槽 (~83%)** | **83 – 94.9 tok/s** | **574 – 708 tok/s** | **48 GB+ 内存高精建模/代码档** |

- **多轮 Prompt Cache 复用**：默认开启 `--prompt-cache 2`，多轮对话自动复用 90%–99% 历史 KV，增量补读 TTFT 低至 `0.11 – 0.37s`。
- **暴露标准 OpenAI 接口**：`http://127.0.0.1:8095/v1`（可直接接入 Cherry Studio / Open WebUI / Pi / Claude Code / Cursor 等任意客户端）

---

## 为什么把 `--prefill` 从 `6144` 降到 `2048` 反而大幅提速？（数学原理）

在 12 GB 显存的 Arc B580 上运行 35B MoE 模型（18–32 GiB 专家权重），性能瓶颈不是算力而是**常驻显存专家槽数量**。降低 `--prefill` 块大小的本质是一次**显存预算的最优重分配**：

### 1. 显存守恒方程
B580 实际可用专用显存 $V_{\text{usable}}$（Windows WDDM 不触发 PCIe 分页的红线约为 $10.6\text{–}10.8\text{ GiB}$）按如下方程分配：

$$V_{\text{expert}} = V_{\text{usable}} - V_{\text{dense+head+MTP}} - V_{\text{KV}}(C) - V_{\text{prefill}}(B) - V_{\text{reserve}}$$

其中预填工作区显存 $V_{\text{prefill}}(B)$ 与 chunk 长度 $B$ 近似线性相关：
- 当 $B = 6144$ 时，预填缓冲会一次性预占约 **`4.12 GiB`** 显存；
- 当 $B = 2048$ 时，预填缓冲骤降至约 **`1.4 GiB`**，**净释放 $\Delta V \approx +2.7\text{ GiB}$ 专用显存给常驻专家缓存 $V_{\text{expert}}$**。

### 2. MoE 路由幂律分布与 Amdahl 延迟模型
设单个专家体积为 $s_e$，释放的显存新增专家槽数 $\Delta S = \lfloor \Delta V / s_e \rfloor$（`Q4` 约增 `+800–1,000` 槽，`Q8_0` 约增 `+700–800` 槽，接近翻倍）。
每生成一个 token 需激活 $N_{\text{act}} = 8 \times 40 = 320$ 个专家，单步生成耗时为：

$$t_{\text{step}}(S) = t_{\text{dense+attn}} + N_{\text{act}} \cdot \Big[ h(S)\cdot t_{\text{GPU}} + \big(1 - h(S)\big)\cdot t_{\text{CPU}} \Big]$$

由于冷专家回退 CPU 推理受主内存带宽限制，单次 miss 代价远高于 GPU 常驻计算（$t_{\text{CPU}} \approx 8\text{–}15\times t_{\text{GPU}}$）。当显存命中率 $h(S)$ 随槽位增加从 $75\% \to 85\%\text{–}91\%$ 时，CPU 拖尾项 $(1 - h(S))\cdot t_{\text{CPU}}$ 直接腰斩，**Decode 速度暴涨 $+30\%\text{–}+50\%$**（`Q4` 冲上 `104–121 tok/s`，`Q8_0` 从 `62` 飙升至 `83–94.9 tok/s`）。

### 3. 端到端任务总耗时（Wall-Clock）极值分析
在多轮对话与长思维链（Reasoning + Code）任务中，单轮端到端总耗时为：

$$T_{\text{total}}(B) = \frac{P_{\text{new}}}{R_{\text{prefill}}(B)} + \frac{G}{R_{\text{decode}}(S(B))}$$

开启 `--prompt-cache 2` 后，历史上下文直接复用，每轮实际新增读取 $P_{\text{new}}$ 通常仅 `1,000–5,000 tok`，而输出长度 $G$（含思考链与代码）常达 `4,000–12,000 tok`。代入 B580 实测值（以 $P_{\text{new}} = 4,000,\ G = 8,000$ 为例）：
- **$B = 6144$**：Prefill 约 `1,600 tok/s`（`2.5s`）+ Decode 约 `75 tok/s`（`106.7s`）= **`109.2s`**；
- **$B = 2048$**：Prefill 约 `950 tok/s`（`4.2s`，**仅多花 `+1.7s`**）+ Decode 约 `108 tok/s`（`74.1s`，**狂省 `-32.6s`**）= **`78.3s`**（**总耗时直降 `-28.3%`**；若为 `Q8_0`，节省幅度超过 **`-35%`**）。

因此，**只要不是一次性盲读 10 万 token 却只回答 10 个字的极端纯阅读场景，在 12 GB 显卡上将 `--prefill` 降至 `2048` 都是严格的数学最优解。**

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
