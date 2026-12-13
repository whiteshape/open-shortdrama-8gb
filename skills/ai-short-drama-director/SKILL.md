---
name: ai-short-drama-director
description: 工业级本地 AI 短剧/视频导演与全链路制作技能（v4.1 竖屏 9:16 & 横屏 16:9 通用开源标准版，适配单卡 8 GB 显存如 RTX 4060：Qwen-Image 2.1 + MiniMax-H3 + Breeze-TTS-2）。涵盖一分钟全局架构、跨 AI 协作与 P0/P1/P2 审查分工、L0–L3 规则仲裁优先级、横竖屏通用变长档位、真·一镜到底与尾帧桥接、紧致头肩锁脸与画幅/视线机械门禁、原生波形对口型自然尾韵混音、1080p 超分选型及单集一致性总检。当用户提出拍短剧/横屏短片、写分镜、交接剧本给制作管线、修复锁脸/抖动/配音/审查返工问题或规划开源架构时调用。
---

# AI 短剧 / 视频导演与全链路制作技能（`ai-short-drama-director` v4.1 · 横竖屏通用）

> **定位**：面向**单卡 8 GB 消费级显卡（实测 RTX 4060 8 GB）**的电影级**竖屏（9:16）与横屏（16:9）通用**端到端工业化制片规范。  
> **设计原则**：将**通用制片架构（第 1–4 节，可直接开源复用）**与**本机实例绑定（第 5–6 节，含路径/角色卡/音色）**清晰分层，确保任何新接手的编剧 AI、导演 AI 或 GitHub 协作者都能在 **60 秒内看懂全局并直接开工**。

---

## 一、一分钟看懂全局：架构全景与角色分工

```text
[1. 编剧 AI / 人类制片]
   输出：剧情梗概 + 节拍表 + 标准分镜 JSON（景别 / 运镜 / actor_beats / 台词）
          │
          ▼
[2. 分镜编译与防呆门禁]  New-H3Job.ps1 + Verify-CoupleGeometry.ps1 (CPU)
   拦截：漏写视线、扯脸词、省略号、素白墙、站立身高差/肩颈漂移、超显存悬崖
          │
          ▼
[3. 同光向首帧/尾帧定妆]  8189 文生图/图生图服务 (Qwen-Image 2.1 / NoctQ_V4) → 出图后立即释放显存
   校验：双人站立首帧强制过像素几何门禁 + ArcFace 锁脸校验
          │
          ▼
[4. 角色台词预合成]      Breeze-TTS-2 (Vulkan) → 导出逐段精确时间轴导轨 WAV 后释放显存
   工艺：numpy 自然尾韵保护（保留 45ms 起音 + 240ms 尾韵 + 95ms 余弦淡出，彻底消灭戛然而止）
          │
          ▼
[5. 8190 核心视频与超分]  Run-LongVideoPipeline.ps1 (MiniMax-H3 8B INT8 + SageAttention2)
   能力：3 图紧致头肩 Ref2VA + 原生音频波形对口型 + cut:false 5 帧无缝续写 + last_frame 尾帧桥接
         → YCrCb 边界锁色拼接 → 卸载主模型后 2xNomosUni 65/35 光学 1080p 超分（单代 CRF 15）
          │
          ▼
[6. 无损换轨混音与总检]  Mix-DialogueAudio.ps1 (-c:v copy) + Audit-Episode.ps1
   交付：1080p 母片 MP4 + 六/九宫格审片图 + audit-scorecard.md（完成后跑 Tier 2 清理）
```

### 三方协作黄金分工与规则仲裁（L0–L3）
- **人类制片人**：定 1–3 句剧情方向与情绪调性、批准关键帧/分镜、最终审片。
- **编剧 AI**：按本技能「第二、三节」的 8 GB 扬长避短边界和分镜契约，输出**起承转合节拍 + 逐镜 `actor_beats` + 自然口语台词（禁省略号）**。
- **导演 / 制作 AI**：端到端执行编译（过 `New-H3Job.ps1` 机械 Linter）、8189 定妆与门禁筛选、Breeze 预配、8190 渲染超分（支持 `-Resume` 幂等续跑）、混音总检与磁盘封箱清理。
- **规则冲突确定性优先级（2026-12-10 用户明确校准：以专业标准为主，不把随口建议奉为铁律）**：
  - **L0 物理与代码门禁**（显存 ≤145k tokens、`17k+5`、画幅合规 L0 硬拦截、`New-H3Job.ps1` / `Audit-Episode.ps1` 硬门禁）> **L1 专业分镜规范与本机实测基线**（本文件 `SKILL.md` + `BASELINE-METRICS.md` + 实测证据，**作为日常主执行标准**）> **L2 用户偏好与创作方向**（`USER-RULES.md` —— 仅「不可逆/授权/交付底线如不删原图、可播有声」刚性生效，用户讨论中的场景化建议按专业分镜标准灵活吸收优化，不机械死守）> **L3 临时风格探索**。
- **多智能体审查铁律（废除「取最严」）**：
  - 凡可机械判定的规则全部交 `New-H3Job.ps1` / `Audit-Episode.ps1`；审查员**只描述问题、不直接下达"重出图/重排"命令**，结论按 **P0（客观可证伪硬伤，须指明第几秒/哪张图，才可阻断）/ P1（高风险提示，附前提条件与置信度，由主导演权衡重做成本拍板）/ P2（锦上添花，默认不返工）** 分级；历史复现**不能直接判死前提已变化的新条件**（例如已锁首帧）。

---

## 二、8 GB 显卡速查表：规格档位与扬长避短边界

### 2.1 显存悬崖、变长支持与核心规格（8 GB Token 上限 = `145,000`）
公式：`Tokens = (W/16) × (H/16) × (((L - 5) / 17) × 5 + 2)`（`New-H3Job.ps1` 编译期已自动对超 `145k` 段落实施 **L0 硬拦截**，防止进管线静默降档破坏已有段 `-Resume` 匹配）。  
**各分辨率严格安全帧数上限（`17k+5` 网格，混长时严禁跨线）**：
- **`672×1184`**（`3,108 tok/t`）：`124f = 115k`、**上限 `141f = 130.5k`**（`158f = 146k` 即超限！）
- **`576×1024` / `1024×576`**（`2,304 tok/t`）：`73f = 50k`、`124f = 85k`、`175f = 120k`、`192f = 131k`、**真上限 `209f = 142.8k`（`8.71 s`）**（`226f/243f/260f` 均超限！）
- **`480×832` / `832×480`**（`1,560 tok/t`）：`243f = 112k`、**`260f = 120k`**（10.83 s 单镜主力）

| 档位（竖屏 9:16 / 横屏 16:9 完全对称） | 分辨率 × 帧数（时长） | Tokens | 2026-12-10 实测耗时（含 1080p 超分） | 最佳用途 |
|---|---|---:|---:|---|
| **快节奏变长短段** | 竖 `576×1024` / 横 `1024×576` × `73f`（`3.04 s`） | `50k` | `~2.6 min`（渲染 `126 s` + 超分 `27 s`） | 反应镜、过场、情绪转折、快节奏正反打 |
| **主力精雕档（默认）** | 竖 `9x16-576x1024` / 横 `16x9-1024x576` × `124f`（`5.17 s`） | `85k` | `~4.3 min`（`w4a8_mixed + sol-attn` 渲染 `214 s` + 超分 `45 s`） | 日常对话、近景锁脸、电影感横屏叙事、一镜到底拼接主力 |
| **加长单镜档** | 竖 `576×1024` / 横 `1024×576` × `175f`（`7.29 s`） | `120k` | `~6.0 min` | 较长连贯动作与独白（零接缝，仍低于 145k 悬崖） |
| **原生超长单镜档** | 竖 `9x16-480x832` / 横 `16x9-832x480` × `260f` + `vae_tiled`（`10.83 s`） | `120k` | `~9.0–10.5 min` | 复杂持续动作、大招式、真 10.8 秒零接缝长对白 |
| **高清大画幅横屏** | `16x9-1280x704` × `124f`（`sol-attn` 开启） | `130k` | `~6.0–7.0 min` | 大场景建筑/风光/宽画幅双人同框（8189 首帧配 `-Aspect 16:9`） |
| **慢韵插帧后处理** | 任意横/竖成片 + `Interpolate-Video.ps1`（`RIFE ×2`） | — | `+30 s`（独立后处理，非 `Run-LongVideoPipeline` 内置） | 情绪慢镜、眼神拉丝、空镜留白（124f → 247f / 10.29 s） |

### 2.2 创作扬长避短对照表（编剧 AI 必看）

| ✅ 8 GB 实测强项（追平高端卡 85–90% 观感，大力发挥） | ❌ 8 GB / 8 步物理红线（主动规避，不强行展示劣势） |
|---|---|
| 室内双人近景/特写对戏、肩颈/捧脸/拥抱/轻吻等细腻肌肤交互 | 大空间跨度 + 满屏细碎密树冠/杂乱树叶摇臂（易糊与高频沸腾） |
| 户外胸上 `MCU` 散步对话 + 干净砖石/玻璃建筑 + 小跨度 `~35°` 摇出晴空 `last_frame` | 挂对口型的段做 180° 绕背环绕（正脸参考与绕背打架，抖动爆 23×） |
| 暴雨霓虹镜面反射、透明伞面流雨、低机位疾推（实测 `sharpN 598`） | 极端密集流体大水花（中后段偶现偏对称水环）与近景高速粗粒子拖尾 |
| 暮色高楼天台强风风衣/发丝 + 火星/电弧实拍风 VFX（实测 `4.87 min`） | 180° 超视野环绕无 `last_frame` 锚定（背面背景偶发脑补多余物件） |
| 5 秒纯空镜物象隐喻留白（纱帘/光影/窗外飞鸟）+ 1.2s 画音同步淡黑 | 对 AI 运动镜头跑 FFmpeg `vidstab`（会产生马赛克块且反增抖动 10×） |

---

## 三、通用工业制片五大模块铁律（开源可复用）

### A. 真·一镜到底与运镜调度
1. **一镜到底优先原则**：本管线已打通 **`cut: false` 5 帧无缝续写 + `MiniMaxH3AddGuide(frame_idx = -1)` `last_frame` 尾帧桥接**（分镜顶层设 `"one_take": true`）。同空间推进（`push-in-to-cu`）、步行跟拍（`dolly-track-steady`）、侧移（`dolly-side-glide`）与摇出空镜（`glide-pan-right` / `glide-to-window` / `crane-rise` + `last_frame`）一律优先无缝续写；仅跨房间/跨时间或快节奏正反打才用 `cut: true` 硬切。
2. **运镜与对口型解耦**：凡挂 `guide_audio` 对口型的段，只用 `locked-off` / `dolly-track-steady` / `dolly-side-glide`（≤30° 稳态钢轨）；大幅摇臂/摇出留给收尾无台词段或末尾 3 秒并配干净 `last_frame`。

### B. 8 GB 锁脸最优解与角色几何门禁
1. **Tier 1 零闪屏三板斧（2026 开源社区对比结论）**：
   - **9:16 紧致头肩锁脸卡叠喂**：主角参考图裁切至头肩占画面宽 ~55–65%（零额外显存换取 ~4× 身份注意力 Token，完胜易产生 2D 逐帧闪屏与美颜假面的视频 `FaceDetailer`/`CodeFormer`，也优于怕侧颜发丝遮挡的 `ReActor` 换脸）。
   - **户外对话强制 `MCU` 胸上景别**：保证 576p 下单人脸宽 `≥ 120 px`（避免 `MS` 缩成 `75 px` 糊脸）。
   - **8189 首帧锁画幅与提速规范（2026-12-10 实测）**：`TextEncodeQwenImage21` 严格继承 `refs[0]`（第 1 张参考图）的宽高比，因此**出竖构图前先确认 `refs[0]` 是竖图（横构图先确认是横图）**，或传 `Render-RefImage.ps1 -Aspect 9:16` / `-Aspect 16:9` 自动居中裁切 `refs[0]` 并配 `resolution: 1024`（原生出 `768×1376` / `1376×768`，仅 **~76 秒/张**）；`Render-RefImage.ps1` 现已内置 `Lock-Gpu.ps1` 自动抢锁并在 `finally` 必释放（调用方不再手动抢放锁；仅手动持锁时传 `-SkipGpuLock`）。`New-H3Job.ps1` 编译期若检测到首帧/尾帧与目标预设画幅偏差 >8% 将**直接 L0 硬拦截阻断**（确需放行须显式传 `-IgnoreLintErrors`）。8189 启用 `--use-sage-attention --fast fp16_accumulation cublas_ops`，缓存保持默认 `auto`（勿强制开 `QwenImage21Cache(cpu, int8)` 防 `aimdo` 报错）。
   - **逐段隔离 `ref_images`（唯一标准 schema + 自动 `<Picture N>` 重映射）**：引擎权重排序为 **`参考图内容 > 结构化前缀（shot_size/eyeline）> 自由文本`**，单镜只喂 **1–2 张同角度参考卡**（每多 1 张多耗 ~40 s/段）。分镜 JSON 里直接在单段 `segments[i]` 写 **`"ref_images": ["assets/...png"]`** 即**完整覆写**顶层 `ref_images`，`New-H3Job.ps1` 编译期会自动将 `subject_definitions:` 中的 `<Picture N>` 重映射至该段真实序号并剥离未入选角色的 `<Picture>`；空镜写 **`"ref_images": []`** 即清空人物参考且无残留引用；省略该字段则继承顶层。侧颜/对戏只喂离镜 45°/80° 卡、剔除直视正脸卡（根治“全员看镜头传染”）。
   - **难体位 / 侧视防视线漂移三步法（2026-12-10 实测，不设脆弱 2D CV 躯干门禁）**：遮挡严重的亲密/侧视体位（如大角度侧身/强遮挡贴近构图）若到中段扭头看镜头，根因通常是首帧躯干朝向偏镜头 + 喂了多张正/3/4 脸卡拉回视线。按三步根治：① 首帧先保几何轴线纯侧 90° 平行（前后人物躯干轴线保持平行、不正面转向镜头）；② 该段切掉正/3/4 脸卡引力，只喂 80° 纯侧颜卡或直接 `"ref_images": []`（100% 吃锁定的首帧）；③ 难动作先用 `480×832 × 73f`（~75s）快速探路，确认不漂再升高清。
2. **克制微表情防变形**：对清冷/克制型主角**严禁写 `smile` / `wide grin` / `laughing` / `clear lip movement`**，统一写 `composed understated expression, relaxed cheeks, minimal jaw drop, subtle restrained lip articulation, no wide grin`。
3. **双人站立像素级几何门禁**：8189 双人站立首帧**严禁只写模糊的 `slightly taller`**，必须明写视觉水平对齐（如女主眼线齐男主颧骨、头顶齐男主前额、双肩近乎平齐、紧凑短颈），出图后必须过 `Verify-CoupleGeometry.ps1`（`New-H3Job.ps1` 编译期自动复查），不通过严禁进 8190。
4. **可扩展多角色注册表与编译期身份零绕过（2026-12-13）**：
   - 新增第 3/4/N 个角色只需在 `workbench.config.json` 的 `characters.registry` 登记 `id`、`family_tokens`、`identity_refs`、`profile_refs`、`approved_identity_patterns` 与 `banned_patterns`，`New-H3Job.ps1` 逐段 `<Picture N>` 重映射与 `Verify-FirstFrameIdentity.ps1`（支持 `-Char id=path1;path2` / `-ExpectedChars`）自动生效，无需改代码。
   - **L0 零绕过门禁**：手写 `prompt`、`no_face` 非布尔字符串、`WS` 全景、`first_frame` 塞坏卡、以及 `../` 路径穿越全部编译期阻断；局部入画（仅手/背影）在 `actor_beats[]` 显式标 `"on_screen": "partial"` 免脸卡，服装卡与已验收身份卡并列自动 WARN 不阻断；正式编译可加 `-VerifyFirstFrames` 一键联动 ArcFace + `<80px` + 5 点偏航真侧颜门禁，交付后用 `New-DeliveryManifest.ps1` 自动对账首帧与帧数。

### C. 表演调度、景深构图与超分选型
1. **同框角色强制 `actor_beats`**：画面内每个角色必须分别写明 `body_action`（肢体节奏）、`gaze`（肯定式具体视线落点，如看向对方眉眼或桌面物体；仅手/背影标 `"on_screen": "partial"`）与 `micro_expression`。
2. **三层电影景深 `depth_layers`**：前景微虚化 + 主体轮廓光与真实 35mm 肌肤毛孔（`NO AI beauty smoothing`）+ 层次化中远景，消灭素白墙与棚拍割裂感。
3. **亲密交互与留白节奏**：抱起/落床起手帧须双人睁眼直视，闭眼依偎留在动态后半段；收官优先追加 5 秒纯空镜物象隐喻留白 + 1.2–1.5s 画音同步淡黑。
4. **1080p 超分双档分流**：
   - **`"upscale_profile": "cinema"`（默认主力，人像/运动近景必选）**：`2xNomosUni` 65% + Lanczos 35% 光学混合 + 轻 `deflicker` + 微胶片颗粒，保留真实 35mm 皮肤毛孔；
   - **`"upscale_profile": "anti_boil"`（仅限静态远景高密建筑）**：7 帧 `atadenoise` 稳帧，**严禁用于近景运动人像**（会把真实皮肤涂成 AI 美颜脸并拖糊移动天空）。

### D. 原生波形对口型与广播级本地混音
1. 全流程默认 `"audio_mode": "breeze_lipsync"`：预合成 Breeze（推荐 **`Q8_0`** 权重）导轨 WAV → 8190 原生 `MiniMaxH3AddGuide(audio=..., frame_idx=0)` 驱动口型 → 后期 `Mix-DialogueAudio.ps1` 零画质重编码（`-c:v copy`）纯净替换音轨，彻底零双人声。
2. **四档情绪导演与自然尾韵（`tier` 已全链路接通）**：`dialogue_cues[]` 支持直接写 `"tier": "calm" | "dialogue" | "climax_a" | "climax_b"`（或 `instruction` 写 `[climax_a]` 前缀，由 `audio_director.py` 自动映射真实 `cfg_scale` `1.20/1.72/1.86/1.98` + `tempo`；其中 `calm` 沿用 `voices.json` 原版默认指令不覆写，`dialogue / climax_a / climax_b` 自动注入原声线锁），独立精调走 `Synthesize-BreezeEmotion.ps1 -Tier climax_b`；`audio_director.py` 保留 `45ms` 起音 + `240ms` 尾韵 + `95ms` 余弦淡出；**室内戏**用 `-AmbientMode synthetic_room -AmbientDb -38`（超净底噪），**户外/日常戏**用 `-AmbientMode smart_bed -AmbientDb -31`（保留真实环境音 + 说话窗口柔和闪避），一问一答间隔控在 `~1.0s`。
3. **音频禁区**：严禁加 `Air` 高频提升（会拉高 8 kHz+ 电流嘶声）；严禁 `rubberband`（相位回声，语速微调只用纯时域 `atempo`）；严禁台词写 `……` 省略号（卡字怪停顿）；拟声词由人工从完整表演中按耳截取，不靠脚本孤立硬切。

### E. 8 GB 显存严格串行、渲染模式与磁盘治理
1. **三服务严格串行 + 渲染前清显存**：开渲前跑 `.\Set-RenderMode.ps1 -On`（暂停壁纸/远程桌面等非核心显存占用，实测立省 `+300~1000 MiB` 显存），完成后 `.\Set-RenderMode.ps1 -Off` 无损恢复；`8189` 出图 → 关闭释放 → `Breeze` 预配退出 → `8190` 渲染超分（默认 `w4a8_mixed` + `BlockSparseAttention` 保持草稿/定稿同开关一致；段中间输出为 `High / yuv420p` `crf=12` 任何播放器直接可播不黑屏）。
2. **三层清理标准（`kb/MAINTENANCE.md`）**：Tier 1 流水线自动清 `raw-*`/`up-raw-*`；Tier 2 单集封箱跑 `Clean-JobIntermediates.ps1 -All -IncludeExtras -Apply`；**交付成片命名须与 `{jobName}-final-1080p.mp4` 词干不同**（避开 Windows NTFS 大小写不敏感撞名）。

---

## 四、标准六步执行命令（复制即跑）

```powershell
# 0. 开工前 1 秒查看当前最新推荐最优配置 + 完整门禁清单（BLOCK/WARN 一目了然）+ 生成空白分镜骨架
powershell -NoProfile -File .\New-H3Job.ps1 -PrintOptimal
powershell -NoProfile -File .\New-H3Job.ps1 -ListGates
powershell -NoProfile -File .\New-Storyboard.ps1 -Type daily -Aspect 9:16 -Shots 6 -Out .\storyboards\<ep>.json

# 1. 双人站立首帧过硬性几何与锁脸门禁（不通过不进 8190；8189 出图用 -Aspect 9:16/16:9 + resolution:1024）
powershell -NoProfile -File .\Verify-CoupleGeometry.ps1 -Image .\assets\scenes\<shot>.png

# 2. 预合成自然尾韵 Breeze 对口型导轨 WAV（Vulkan，跑完自动退出释显存）
powershell -NoProfile -File .\Mix-DialogueAudio.ps1 -Storyboard .\storyboards\<ep>.json -PrepGuidesDir .\output\H3\jobs\<ep>\guide-audios

# 3. 编译分镜与自动门禁（-DryRun 打印全部横幅不阻断便于排查；正式编译 exit 1 硬拦截：画幅>8% / >145k / R20 line≠dialogue_cues / 站立双人几何失败 / 运动镜>50% / 非最优配置；支持分镜顶层透传 strict_qc/oom_policy 等 15 个运行时开关）
powershell -NoProfile -File .\New-H3Job.ps1 -Storyboard .\storyboards\<ep>.json -Force

# 4. 8190 渲染与 1080p 超分（先 Set-RenderMode -On；中断续跑加 -Resume；strict_qc 默认 true [QC FAIL 即 exit 1，放宽传 -StrictQC:$false]；版本校验：分辨率/帧数/帧率永久硬拦、template_sha256 仅 WARN、混 UNet 须 -AllowMixedVersions）
powershell -NoProfile -File .\Run-LongVideoPipeline.ps1 -JobConfig .\jobs\<ep>.json -Resume

# 5. 无损换轨混音 + 一键串联单集总检（室内用 synthetic_room -38；户外用 smart_bed -31；偏暖室内戏传 -Tone warm）
#    加上 -RunAudit 会在写出 master 成片后自动执行 Audit-Episode.ps1 -ExpectDialogue，任一 FAIL 透传 exit 1 阻断交付
powershell -NoProfile -File .\Mix-DialogueAudio.ps1 `
  -Video .\output\H3\jobs\<ep>\<ep>-final-1080p.mp4 `
  -Storyboard .\storyboards\<ep>.json `
  -Out .\output\H3\jobs\<ep>\<ep>-master-1080p.mp4 `
  -AmbientMode smart_bed -AmbientDb -31 `
  -RunAudit -Tone neutral -Report .\output\H3\jobs\<ep>\pipeline-report.json

# 6. 也可按需独立复跑总检（对齐 scripts/episode_audit.py：|A-V|<20ms、锐度>=30 PASS / 22-30 WARN / <22 FAIL、6Hz<=6% PASS / 6-10% WARN / >10% FAIL、色温R-B仅WARN[偏暖室内用-Tone warm]、接缝|dY|<2&|dRB|<2）+ 结项清理
powershell -NoProfile -File .\Audit-Episode.ps1 -Video .\output\H3\jobs\<ep>\<ep>-master-1080p.mp4 -Report .\output\H3\jobs\<ep>\pipeline-report.json -Tone neutral -ExpectDialogue -MdOut .\output\H3\jobs\<ep>\audit-scorecard.md
powershell -NoProfile -File .\Clean-JobIntermediates.ps1 -All -IncludeExtras -Apply
```

---

## 五、实例配置约定（通过 `workbench.config.json` 零硬编码接入）

1. 复制 `workbench.config.example.json` 为 `workbench.config.json`（已被 `.gitignore` 忽略），填入本机 `comfy_runtime`、`python_exe`、可选 `breeze_exe` / `insightface_model_dir` 及模型文件名。
2. 运行 `.\Check-Environment.ps1` 检查 GPU/FFmpeg/Python/ONNX 环境，再跑 `.\Test-Workbench.ps1` 验证全套回归测试通过。
3. 主角参考卡建议统一放入 `assets/<character>/`（含 9:16 紧致头肩锁脸卡 + 正/左/右多角度），并在 `workbench.config.json` 的 `characters.male_refs` / `characters.female_refs` 与 `couple_geometry` 中配置默认比例门禁阈值。

### 关联文档与示例模板
- 剧本节奏与分镜示例：`docs/DRAMA-RHYTHM-AND-SCRIPTS.md` · `examples/storyboards/`
- 三层磁盘维护规范：`docs/MAINTENANCE.md`