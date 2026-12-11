# 磁盘与产物维护规矩 v2（D 盘 · comfy-h3 三层分级清理标准）

> **核心原则**：**既不“随时乱删”破坏增量续拍缓存，也不“攒到爆盘”**；通过 **Tier 1 实时自动清零 + Tier 2 单集结项封箱 + Tier 3 周期/水位巡检** 三层机制，保持任何时候 **D 盘剩余 ≥ 120 GiB、`output\` 常态 ≤ 2 GB**。

---

## 一、三层分级清理标准（2026-12-08 升级固化）

| 层级 | 触发时机 | 清理对象 | 保留对象 | 执行方式 |
|---|---|---|---|---|
| **Tier 1 · 实时自动清零** | **每渲染/超分完 1 段** | 已落盘拷贝后的死临时文件：`raw-seg*.mp4`、`up-raw-seg*.mp4`、`up-sv-seg*.mp4` | `segNN.mp4`（576p 源段）+ **`segNN-1080p.mp4`（留作在制增量续拍缓存！）** | **全自动**：已内置进 `Run-LongVideoPipeline.ps1`，零手动 |
| **Tier 2 · 单集结项封箱** | **一集最终审片定稿后** | 完结任务的 `segNN-1080p.mp4`（CRF 0 单段 ~140 MB）、`*-stitched-*.mp4`、已有 `-master-1080p` 时冗余的 `*-final-1080p.mp4`、`guide-audios/*_(raw\|norm\|clean).wav`、`jobs\bench\*-frames\` 临时抽帧目录、`image-generation\outputs\Qwen21-Ref\*` 重复副本 | **最终成片**（`*-master-1080p.mp4` / `*-FINAL-*.mp4`）、**`segNN.mp4`（576p 源段，仅 ~28 MB/段，可随时重拼重超分）**、`*.meta.json`、`pipeline-report*.json`、`episode-audit*`、关键审片拼图（`*-sheet.png`） | 跑一次：`.\Clean-JobIntermediates.ps1 -All -IncludeExtras -Apply` |
| **Tier 3 · 周期 / 水位巡检** | **每周一次**，或 **`output\` > 4 GB** / **D 盘 < 120 GiB** | 同 Tier 2 + `comfy-h3\temp\*` + `_trash` 超 7 天归档 + 过期实验目录 | **绝不触碰五大红线资产**（见下） | 先不带 `-Apply` 预演清单，核对后加 `-Apply` |

> **在制保护技巧**：若当前有一集正在逐镜续拍、想顺手清其他历史垃圾又不丢本集 1080p 复用缓存，使用 `-ExcludeJob <任务名>`：
> ```powershell
> .\Clean-JobIntermediates.ps1 -All -ExcludeJob capstone-intimate-romance-15s -IncludeExtras -Apply
> ```

---

## 二、硬水位红线

| 监控项 | 正常基线 | 预警/触发清理线 | 动作 |
|---|---:|---:|---|
| D 盘剩余空间 | ≥ 155 GiB | < 120 GiB | 立即执行 Tier 2/3 清理 |
| `comfy-h3\output` | ≤ 2.0 GB | > 4.0 GB | 跑 `Clean-JobIntermediates.ps1 -All -IncludeExtras -Apply` |
| `image-generation\outputs\Qwen21-Ref` | ≤ 50 MB | > 150 MB | 确认所需图已在 `assets\` 后由 `-IncludeExtras` 清理 |
| `jobs\bench` | ≤ 150 MB | > 300 MB | 清理 `*-frames\` 临时抽帧目录（保留 `*-sheet.png` 拼图） |

---

## 三、五大不可触碰红线（脚本内已硬编码保护）

1. **严禁删 `models\`**（约 47–48 GB 底座与超分权重，重下耗时长且难对齐版本）；
2. **严禁删 `assets\`**（主角多角度卡、场景关键帧、已锁定 Breeze 音色包 `assets\voices\`）；
3. **严禁删 `backups\` 最近两份**（系统回滚唯一保险）；
4. **严禁删最终交付母片**（`*-master-1080p.mp4`、`*-FINAL-*.mp4`）与审计报告（`episode-audit*`、`pipeline-report*`）；
5. **严禁删 `segNN.mp4`（576p 源段）与 `segNN.meta.json`**（单段仅 ~28 MB，保留即可在不重算 H3 的前提下随时重剪、重混音或重超分）。

---

## 四、标准三条命令速查

```powershell
cd <WORKBENCH_ROOT>

# 1. 预演可释放空间（只列清单，不删除）
.\Clean-JobIntermediates.ps1 -All -IncludeExtras

# 2. 单集结项一键封箱清理（释放 CRF 0 重中间件与重复副本）
.\Clean-JobIntermediates.ps1 -All -IncludeExtras -Apply

# 3. 核对 D 盘剩余与 output 占用
Get-PSDrive D | Select-Object @{n='D_Free_GiB';e={[math]::Round($_.Free/1GB,2)}}
```

---

## 交付前必做：转一份可播版（2026-12-09 用户反馈"视频全是黑屏"）

**症状**：`seg01.mp4` 用 Windows 播放器 / 浏览器打开是全黑，或直接拒绝播放。

**不是文件坏了**。`ffprobe` 显示：

```
codec_name=h264
profile=High 4:4:4 Predictive     ← 问题在这
pix_fmt=yuv420p
bit_rate=40,526,666               ← CRF 0 无损的代价
```

`High 4:4:4 Predictive` 这个 profile，Windows 媒体播放器、电影和电视、Chrome/Edge 内嵌播放器**基本都不解码**，表现就是黑屏。ffmpeg 自己能解，抽帧完全正常。

**修法**：不要去改流水线的编码参数（中间产物用 CRF 0 是有意为之，保证多次拼接不掉画质）。**只出交付副本**：

```powershell
ffmpeg -y -i input.mp4 -c:v libx264 -profile:v high -level 4.0 -pix_fmt yuv420p ^
       -crf 18 -preset medium -movflags +faststart -c:a aac -b:a 192k -ac 2 output-playable.mp4
```

参数要点：`-profile:v high`（去掉 4:4:4）、`-pix_fmt yuv420p`、`-c:a aac`（**保留音轨，别加 -an**）

**实测对照**（sample-job seg01）：26.3 MB → **1.8 MB**，抽帧平均亮度原片 108.7 / 99.1 / 92.7，转档后 108.8 / 99.2 / 92.7，**差 ≤0.1，肉眼无差**。

**纪律**：
- 原片永远保留，`*-playable.mp4` 只作交付与审查用
- 给人看的、发出去的，一律用 `-playable` 版本
- 最终成片（`*-final-1080p.mp4`）同样要转一份
---

## 交付硬规则：**能播 + 有声**（2026-12-09 用户两次反馈后立为铁律）

用户原话：「以后视频都生成正常可以看并且有配音，这个加入规则别忘了」。

任何交给用户看的视频，**必须同时满足下面两条**，缺一条就算没做完：

### 1. 能正常播放

用 `ffmpeg -c:v libx264 -profile:v high -pix_fmt yuv420p -crf 18 -c:a aac` 转一份 `*-playable.mp4`（**别加 -an**）。
原片是 `High 4:4:4 Predictive`，Windows 与浏览器一律黑屏。

### 2. 必须有声音

流水线渲出来的是**默片段**——`dialogue_cues` 只是台账，不会自动合成。缺声音的唯一原因就是漏了下面两步：

```
① 合台词：Synthesize-BreezeEmotion.ps1 -Text "..." -Voice female_cool -Tier dialogue|climax_b
          → 产出 wav，路径写进 segment 的 guide_audio 字段
② 渲完混音：Mix-DialogueAudio.ps1（-c:v copy，不重编码）
```

自检（缺一条就是没做完）：

```powershell
ffprobe -v error -select_streams a -show_entries stream=codec_name -of csv=p=0 <文件>   # 必须有输出
ffprobe -v error -select_streams v:0 -show_entries stream=profile -of csv=p=0 <文件>   # 必须是 High
```

**这两条对最终成片 `*-final-1080p.mp4` 同样适用。**
---

## 铁律：**默认不要 `-SkipUpscale`**（2026-12-09 用户质问后定）

用户原话：「我记得当时反重力一个也就七八分钟，它是全部一起进行的。为什么你这个反而还要再重新渲染一次，这么慢呢……为什么不是当时一开始就是好的？」

**事实**：管线本来就是**一次出 1080p** 的。单段成本 ≈ **400 s 渲染 + 60–120 s 超分 ≈ 8 分钟**，和以前一模一样。

**我犯的两个错**：

| # | 错 | 代价 |
|---|---|---|
| 1 | 为了"快审"加 `-SkipUpscale`，交出 576×1024 母版 | 交付物 15 MB vs 应有 ~85 MB，用户以为画质规则没执行 |
| 2 | 发现问题后整条重跑 | **管线不复用既有 segment**（无缓存判断），7 段全部重算，多花 ~50 分钟 |

**规则**：
1. **默认必须带超分跑**（不加 `-SkipUpscale`）。真要快审，最多只跑 `-StartSegment 1 -EndSegment 1` 一段，**且明确告诉用户"这是低分辨率样片，正式版会重跑"**。
2. **不要在"快审"和"正式"之间反复横跳**——一次跑对比两次跑便宜得多。
3. 交付前自检：`ffprobe` 看到 `width=1080 height=1920` 才算正式版；看到 576×1024 就是样片。

**参考体积**（1080×1920 / 17–24 Mbps）：

| 时长 | 约体积 |
|---|---|
| 5 s | 20 MB |
| 10 s | 26–29 MB |
| 35 s | **80–90 MB** |
| 40 s | 91 MB |

**已知限制（不改代码，只记录）**：`Run-LongVideoPipeline.ps1` 重跑时不检测 `segNN.mp4` 是否已存在，一律重渲。要单段修补只能用 `-StartSegment N -EndSegment N`。