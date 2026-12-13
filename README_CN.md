# Open-ShortDrama-8GB（中文文档）

[English](README.md) | [简体中文](README_CN.md) | [环境与模型配置指南](docs/SETUP-AND-MODELS.md) | [性能调优与踩坑实录](docs/BENCHMARKS-AND-OPTIMIZATIONS.md)

**面向单卡 8 GB 消费级显卡（RTX 4060 Laptop 8 GB 实测）的本地 AI 短剧 / 短片全链路工业化制作工作台——竖屏 9:16 与横屏 16:9 对称支持。**

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![OS: Windows 10/11](https://img.shields.io/badge/OS-Windows%2010%2F11%20PowerShell-informational.svg)](docs/SETUP-AND-MODELS.md)
[![VRAM: 8 GB](https://img.shields.io/badge/VRAM-8GB%20RTX%204060%20Verified-blue.svg)](#优化前后实测对比rtx-4060-8-gb)
[![Aspect: 9:16 & 16:9](https://img.shields.io/badge/Aspect-9%3A16%20%26%2016%3A9%20Symmetrical-teal.svg)](#8-gb-显存安全档位与帧数上限)
[![Tests: 12/12 Zero-GPU](https://img.shields.io/badge/Tests-12%2F12%20Zero--GPU%20PASS-brightgreen.svg)](#3-分钟快速上手windows-1011)

---

## 为什么做这个项目？

社区里大部分 8 GB 开源视频方案只解决了“**怎么不爆显存跑出一段 5 秒无声片段**”。但当你真想用一台 8 GB 笔记本连续拍出 **8–15 个镜头、有真人感对口型配音、不换脸、不跳色、1080p 成片** 的短剧时，会撞上 7 道工程硬墙：

1. **8 GB 显存悬崖（`145,000` Dense Tokens）**：一旦跨线，Windows 会静默触发 WDDM 共享内存颠簸，4 分钟的段直接拖成 54 分钟。
2. **默认吞吐太慢**：未调优管线出 1 张首帧要 `~270 s`，渲 1 段 5 秒视频要 `460–500 s`。
3. **续写跳色与中间片黑屏**：多段续写接缝易出现明暗/色温跳变（`ΔY` / `ΔR-B`）；`CRF 0`（`High 4:4:4`）中间片在系统播放器/QuickTime 里直接黑屏。
4. **换脸、角色错绑、全员看镜头与比例变形**：把正脸直视卡喂进侧颜镜头会把人物视线拉回镜头；无门禁的分镜容易混入旧卡/裸卡/服装卡甚至互换角色卡；双人站立镜易出现长脖子或身高差失调。
5. **对口型失灵与语音戛然而止**：粗暴切静音会切秃句尾气声；`Air` 均衡器和 `rubberband` 会引入嘶声和相位回声；漏配 `guide_audio` 会让波形对口型静默失效。
6. **1080p 闪屏与塑料假面**：视频逐帧 `FaceDetailer` 会把 35mm 肌肤毛孔抹成磨皮假面；对 AI 运动镜头跑 FFmpeg `vidstab` 会产生马赛克块并让抖动暴涨 10 倍。
7. **跨 AI 协作与成片对账混乱**：人类制片、编剧 AI、导演执行 AI 之间缺少编译期机械契约（`New-H3Job.ps1 -ListGates`）、严格幂等 `-Resume` 和交付逐帧核账（`New-DeliveryManifest.ps1`）。

**Open-ShortDrama-8GB** 用一套零硬编码、可扩展多角色、自带 12/12 纯 CPU 自动化测试的本地工具链，把这 7 个坑全部做成代码级硬保障。

---

## 成本对比：本地 8 GB 电费 vs 商用云视频 API（拍 1 分钟 1080p 有声短剧）

| 制作方案 | 理想一遍过（12 镜 × 5 秒） | 真实制作（按 3–4× 抽卡返工） | 核心差异 |
|---|---:|---:|---|
| **Open-ShortDrama-8GB（本机 RTX 4060 8 GB）** | 约 0.25 度电（**≈ ¥0.15–0.20**） | 约 0.6 度电（**≈ ¥0.4–0.6**，耗时 ~2–3h） | **本地零审查**、无水印、全控权重/首尾帧/音轨、支持断点续跑 |
| **商用云视频 API（海螺 / 可灵 / Runway 等）** | 约 ¥22–130 / 分钟 | **约 ¥100–450+ / 分钟**（抽废片照扣费，且不含首帧出图与情绪配音） | 平台审查拦截、难以精确锁定多镜角色与波形口型 |

---

## 优化前后实测对比（RTX 4060 Laptop 8 GB）

所有数据均为 **RTX 4060 Laptop 8 GB（`8,188 MiB` 显存）** 实测记录：

| 环节 | 优化前 | 优化后 | 实际提升 | 核心手段 |
|---|---:|---:|---|---|
| **8189 首帧出图（1536, 28 步）** | `270.3 s`（`7.15 s/it`） | **`184.4 s`**（`4.61 s/it`） | **−31.8%** | `--use-sage-attention --fast fp16_accumulation cublas_ops --fast-disk --reserve-vram 0.50` |
| **8189 首帧出图（1024, `-Aspect`）** | `270.3 s`（4:3 手动裁切） | **`75.7 s`**（`1.72 s/it`） | **提速 3.57×** | `Render-RefImage.ps1 -Aspect 9:16/16:9` 自动裁切 `refs[0]`，原生出 `768×1376` / `1376×768` |
| **8190 主力视频（124f = 5.17 s）** | `460–500 s`（`672×1184`, 3 ref, `int8`） | **`213.8 s`**（`+45.3 s` 1080p 超分） | **提速 2.15×–2.34×** | `576×1024` + `w4a8_mixed` + `SageAttention2` + `BlockSparseAttention (sol-attn)` + `≤2` 隔离参考图 |
| **变长短段（73f = 3.04 s）** | 固定帧数拼接报错 | **`126.5 s`**（`+27 s` 超分） | **~2.6 分钟/段** | 逐段 `length` 混排（实测 `73f+124f=192/192f`，`|A-V|=0.0ms`，`sharpN=195.8`） |
| **原生 10.83 秒零接缝长镜（260f）** | `54+ 分钟`（WDDM 颠簸） | **`9.64 分钟`**（`480×832 × 260f`） | **提速 5.6×** | `120,120 < 145,000` tokens + `VAEDecodeTiled`，零接缝 |
| **桌面显存余量** | 桌面进程常驻占 600–1,100 MiB | **立省 `+300 ~ 1,000 MiB`** | 防爆显存 | `Set-RenderMode.ps1 -On / -Off` 渲染前暂停非核心 GPU 应用，结束后无损恢复 |
| **中间段播放兼容性** | `CRF 0`（4:4:4 黑屏，26 MB） | **`CRF 12`（`High/yuv420p`，~1.8 MB）** | **体积缩小 14×** | 视觉无损（`ΔY ≤ 0.1`），所有播放器直接可播 |

完整调优推导与**明确踩坑避雷清单**（例如为什么禁用 `QwenImage21Cache(cpu, int8)` 和 `vidstab`）见 [docs/BENCHMARKS-AND-OPTIMIZATIONS.md](docs/BENCHMARKS-AND-OPTIMIZATIONS.md)。

---

## 8 GB 显存安全档位与帧数上限

MiniMax-H3 `17k + 5` 帧网格的精确显存公式（`New-H3Job.ps1` 编译期以 `145,000` 为 L0 硬红线拦截）：

$$\text{Tokens} = \frac{W}{16} \times \frac{H}{16} \times \left(\frac{L - 5}{17} \times 5 + 2\right) \le 145{,}000$$

| 横竖屏对称预设（9:16 ↔ 16:9） | 分辨率 | 默认帧数 | 安全上限（`≤145k`） | 单段含 1080p 超分耗时 | 最佳用途 |
|---|---|---:|---:|---:|---|
| **快节奏变长短段** | `576×1024` / `1024×576` | `73f`（`3.04 s`） | **`209f`（`8.71 s`）** | `~2.6 min` | 反应镜、切镜、快节奏正反打 |
| **主力电影档（默认）** | `9x16-576x1024` / `16x9-1024x576` | `124f`（`5.17 s`） | **`209f`（`142.8k`）** | **`~4.3 min`** | 日常对白、MCU 锁脸、一镜到底拼接主力 |
| **原生超长单镜档** | `9x16-480x832` / `16x9-832x480` | `260f`（`10.83 s`） | **`311f`（`143.5k`）** | `~9.6 min` | 10.8 秒连续复杂动作或长独白，零接缝 |
| **大景别精雕档** | `9x16-672x1184` / `16x9-1280x704` | `124f`（`5.17 s`） | **`141f`（`130.5k`）** | `~6.5–7.8 min` | 大场景建筑、宽画幅双人同框 |
| **2× 慢韵插帧后处理** | 任意成片 + `Interpolate-Video.ps1` | `RIFE v4.26` | — | `+30 s` | 情绪慢镜、空镜留白（`124f → 247f`） |

---

## 核心技术亮点（相比普通开源工作流的差异）

1. **可扩展多角色注册表（`characters.registry`）**：新增第 3/4/N 个角色只需在 `workbench.config.json` 登记一条配置，**零改代码**即可自动打通编译白名单、逐段 `<Picture N>` 重映射、角色↔卡族别绑定、ONNX 首帧锁脸校验（`-Char id=path1;path2`）以及 `voices.json` 独立音色锁（`timbre_lock` / `tier_overrides`）。
2. **零绕过编译期安检门（`New-H3Job.ps1 -ListGates`）**：
   - 先做**真实路径归一化**（封死 `../`、`//`、`./`、路径穿越）再查**显式登记文件清单**（封死改名伪装）；
   - 角色与身份卡族别强绑定 + `X1/X2/X5` 防自洽绕过 + 手写 `prompt` / 非布尔 `no_face` / `WS` / `first_frame` 全量封堵；
   - 支持 `actor_beats[].on_screen = "partial"`（仅手/背影入画免脸卡）与服装卡并列仅提醒（WARN）不误杀。
3. **画质与锁脸组合拳（不假面、不闪屏）**：
   - 紧致头肩锁脸卡（零额外显存换 ~4× 人脸注意力权重）+ 逐段隔离离镜侧颜卡（根治看镜头传染）；
   - `Verify-FirstFrameIdentity.ps1`（ArcFace ≥ 0.62 + `<80px` 不可测阻断 + 5 点关键点偏航防 `-SideProfile` 滥用 + B7 下巴过低提醒）与 `Verify-CoupleGeometry.ps1`（站立身高差、自适应 YCrCb 颈部检测、`CU`/`ECU` 特写自动切 `-CloseUpMode`）；
   - `2xNomosUni` 65% + Lanczos 35% 光学 1080p 超分（保留 35mm 肌肤毛孔）+ Float32 边界锁色拼接（`|ΔY|<2.0`）。
4. **自然尾韵四档情绪配音 + 原生波形对口型**：Breeze-TTS-2 `Q8_0` 预合成四档情绪（`calm` / `dialogue` / `climax_a` / `climax_b`）+ `numpy` 尾韵保护（45ms 起音 + 240ms 尾韵 + 95ms 余弦淡出）→ 原生音频驱动 H3 口型 → `-c:v copy` 无损换轨混音（`|A-V| 0.0–0.67 ms`）。
5. **全流程可复现与交付对账**：`Run-LongVideoPipeline.ps1 -Resume` 按 `prompt` / 首尾帧 / 参考图 / 导轨音频 SHA-256 严格判断是否复用；`New-DeliveryManifest.ps1` 支持分镜 `delivery_sources` 声明与重叠帧数学自审，杜绝剪辑错帧。
6. **内置 AI 导演技能包**：随仓附带 `skills/ai-short-drama-director/SKILL.md`（v4.1），可直接挂载给 AI 智能体按统一工程规范编剧、审片与执行。

---

## 3 分钟快速上手（Windows 10/11）

> 所需模型权重、目录结构、唯一必需自定义节点（`ComfyUI-ClipProj`）及多角色注册示例，请见 **[docs/SETUP-AND-MODELS.md](docs/SETUP-AND-MODELS.md)**。

### 1. 安装依赖并初始化本地配置
```powershell
python -m pip install -r requirements.txt
Copy-Item .\workbench.config.example.json .\workbench.config.json
# 编辑 workbench.config.json：填入本地 paths.comfy_runtime、paths.python_exe、models.* 与 characters.registry
```
*（所有路径均支持 `H3_*` 环境变量；`workbench.config.json` 已加入 `.gitignore`，不会泄露本地配置。）*

### 2. 一键体检 & 跑通 12/12 纯 CPU 自动化测试（零显存）
```powershell
powershell -NoProfile -File .\Check-Environment.ps1
powershell -NoProfile -File .\Test-Workbench.ps1
```

### 3. 查看推荐基线、门禁清单并试跑示例分镜
```powershell
powershell -NoProfile -File .\New-H3Job.ps1 -PrintOptimal
powershell -NoProfile -File .\New-H3Job.ps1 -ListGates
powershell -NoProfile -File .\New-Storyboard.ps1 -Type daily -Aspect 9:16 -Shots 4 -Out .\storyboards\demo.json
# 零显存预演自带示例分镜：
powershell -NoProfile -File .\New-H3Job.ps1 -Storyboard .\examples\storyboards\04-outdoor-walk-onetake.json -DryRun -IgnoreMissingPaths
```

### 4. 标准六步制片流程
```powershell
# 0) 渲染前清理桌面显存（可选，完成后 -Off 无损恢复）
.\Set-RenderMode.ps1 -On

# 1) 8189 生成锁画幅首帧（1024 档 ~76s/张）并过锁脸/几何门禁
.\Render-RefImage.ps1 -Spec .\specs\shot01.json -Aspect 9:16
.\Verify-FirstFrameIdentity.ps1 -Image .\assets\scenes\shot01.png
.\Verify-CoupleGeometry.ps1 -Image .\assets\scenes\shot01.png

# 2) 预合成自然尾韵 Breeze-TTS-2 对口型导轨 WAV
.\Mix-DialogueAudio.ps1 -Storyboard .\storyboards\ep01.json -PrepGuidesDir .\output\H3\jobs\ep01\guide-audios

# 3) 编译分镜（全量 L0/L1 门禁；加 -VerifyFirstFrames 可自动联动首帧 ArcFace 预检）
.\New-H3Job.ps1 -Storyboard .\storyboards\ep01.json -Force

# 4) 8190 渲染 + Float32 边界锁色拼接 + 1080p 光学超分（支持严格幂等 -Resume）
.\Run-LongVideoPipeline.ps1 -JobConfig .\jobs\ep01.json -Resume

# 5) 无损换轨混音 + 7 项成片总检 + 交付逐帧核账清单
.\Mix-DialogueAudio.ps1 -Video .\output\H3\jobs\ep01\ep01-final-1080p.mp4 `
  -Storyboard .\storyboards\ep01.json -Out .\output\H3\jobs\ep01\ep01-master-1080p.mp4 `
  -AmbientMode smart_bed -AmbientDb -31 -RunAudit -Tone neutral `
  -Report .\output\H3\jobs\ep01\pipeline-report.json
.\New-DeliveryManifest.ps1 -DeliverVideo .\output\H3\jobs\ep01\ep01-master-1080p.mp4 -Storyboard .\storyboards\ep01.json

# 6) 封箱清理中间产物并恢复桌面进程
.\Clean-JobIntermediates.ps1 -All -IncludeExtras -Apply
.\Set-RenderMode.ps1 -Off
```

---

## 开源协议

MIT License — 详见 [LICENSE](LICENSE)。本仓库**不包含任何模型权重与私人素材**，MiniMax-H3、Qwen-Image、Breeze-TTS-2、InsightFace、NomosUni、RIFE 等模型权重遵循各自上游协议。
