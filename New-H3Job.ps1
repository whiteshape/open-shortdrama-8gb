<#
.SYNOPSIS
  分镜表 -> H3 可执行任务 JSON 编译器与编译期门禁（写中文分镜，自动拼官方四段式 prompt + 分级拦截）。
  门禁定位：本脚本是「硬门禁 + 风险提示器」双层体系（运行 .\New-H3Job.ps1 -ListGates 可查看完整门禁清单及每条的 BLOCK/WARN 行为）：
    - [HARD-BLOCK]    结构/路径/台词语法错误：直接 throw (exit 1)，不可绕过
    - [L0/L1-BLOCK]   画幅>8% / 显存>145k / R20 line≠dialogue_cues / 站立双人几何失败 / 运动镜>50%：正式编译 exit 1 硬阻断（-IgnoreLintErrors 显式放行）
    - [OPTIMAL-BLOCK] 偏离推荐最优配置（重预设 / >2 ref / int8 / 关稀疏）：正式编译 exit 1 硬阻断（-AllowNonOptimal 显式放行）
    - [WARN]          创作与节奏提示（如运动镜 20%-50%、台词字数、省略号、看镜头文件名特征）：打印提示，exit 0

.EXAMPLE
  # 查看所有门禁及其 BLOCK / WARN 行为
  powershell -NoProfile -File .\New-H3Job.ps1 -ListGates

.EXAMPLE
  # 只预演，不写文件：看拼出来的 prompt 和所有横幅
  powershell -NoProfile -File .\New-H3Job.ps1 -Storyboard .\examples\storyboards\01-daily-warm-srs.json -DryRun

.EXAMPLE
  # 正式产出 -> jobs\<job_name>.json
  powershell -NoProfile -File .\New-H3Job.ps1 -Storyboard .\examples\storyboards\01-daily-warm-srs.json -Force

.EXAMPLE
  # 换种子重出一版（不覆盖老文件）
  powershell -NoProfile -File .\New-H3Job.ps1 -Storyboard .\storyboards\daily-rainy-morning-ep01.json -Seed 777 -Suffix v2
.EXAMPLE
  # 批量编译多个分镜（-File 传多值统一用分号分隔字符串）
  powershell -NoProfile -File .\New-H3Job.ps1 -Storyboard ".\storyboards\a.json;.\storyboards\b.json" -DryRun
#>
param(
    [string]$Storyboard = '',   # 单个或多个分镜路径（用 ; 分隔，兼容 -File）；仅查配置/门禁可改传 -PrintOptimal / -ListGates
    [string]$OutDir = '',
    [int64]$Seed = 0,
    [string]$Suffix = '',
    [string]$Preset = '',   # 覆盖分镜表里的 preset：9x16-576x1024 / 16x9-1024x576 等（兼容旧名）
    [string]$Tone = '',     # 覆盖分镜表里的 tone：airy / neutral / warm / night
    [switch]$Force,
    [switch]$DryRun,
    [switch]$IgnoreMissingPaths,
    [switch]$IgnoreLintErrors,
    [switch]$AllowNonOptimal,
    [switch]$VerifyFirstFrames,
    [switch]$PrintOptimal,
    [switch]$ListGates
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root

if ($ListGates) {
    Write-Host ''
    Write-Host '================ New-H3Job.ps1 编译期门禁完整清单（BLOCK vs WARN）================' -ForegroundColor Cyan
    Write-Host ''
    Write-Host '[1] HARD-BLOCK（不可绕过，任意模式下均直接 throw / exit 1）' -ForegroundColor Red
    @(
        '  - 缺 -Storyboard / 分镜文件不存在 / job_name 非 ^[A-Za-z0-9._-]+$'
        '  - 未知 preset / 未知 tone / length < 5'
        '  - subjects 为空 / id 重复 / desc 空 / audio 索引越界'
        '  - 缺 action 且缺 actor_beats（未手写整段 prompt 时）'
        '  - speaker > 0 但不存在于 subjects / 缺 line / h3_native 缺 audio 索引 / line 含引号或换行'
        '  - ref_images / ref_audios / first_frame / last_frame 文件缺失（可传 -IgnoreMissingPaths 降级占位）'
        '  - 目标 job JSON 已存在且未传 -Force / -Suffix'
    ) | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host ''
    Write-Host '[2] L0/L1-BLOCK（正式编译 exit 1 硬阻断；-DryRun 打印不中断；可显式传 -IgnoreLintErrors 放行）' -ForegroundColor Magenta
    @(
        '  - L0 画幅偏差 > 8%（first_frame / last_frame 与目标预设宽高比不符）'
        '  - L0 显存悬崖 > 145,000 tokens（672x1184<=141f | 576x1024/1024x576<=209f | 480x832/832x480<=260f）'
        '  - L0 身份参考正向白名单与路径边界：所有参考图/首尾帧必须位于项目目录内（防路径穿越），且仅放行已验收/注册表角色身份卡（wardrobe/ 与已验收卡并列时 WARN，单喂或绑角色槽 BLOCK；first_frame 禁止直接塞未登记卡/旧卡/服装卡/解剖图）'
        '  - L0 禁止绕过身份门禁：手写 prompt 字段同样强制执行全套身份/首帧/no_face 门禁；no_face 须为严格 JSON 布尔 true/false；WS/WIDE 不再自动免检'
        '  - L0 禁止静默删身份标签：带脸段写 ref_images: [] 且未声明 no_face:true（或非无角色 INSERT 空镜）直接阻断'
        '  - L0 角色身份卡成对校验：全露脸出场角色（未标 on_screen:"partial"|"absent"）未匹配到有效 <Picture> 卡时直接阻断'
        '  - L0 角色身份槽位越界 X1：subjects[].picture 指向的槽位超出 ref_images 数量（顶层没给卡却声明了 <Picture N>）→ L0 阻断（原为硬 throw，现改为可列明细的 L0 BLOCK，仍 exit 1 不写 job）'
        '  - L0 有角色必须有卡 X1：本段有角色出场（未标 partial/absent）却整段 0 张有效身份卡（顶层与段级 ref_images 都省略/空数组）→ 直接阻断，不再依赖"段级显式写 ref_images: []"才拦'
        '  - L0 无脸自相矛盾 X2：no_face:true 却仍有角色 full 出场（含缺省 on_screen）/ 有台词 / 被 shot|action|prompt 点名 → 直接阻断；INSERT/INSERT_MACRO + 无台词 + refs 只有场景图的合法空镜豁免（降为 WARN）'
        '  - L0 双人镜身份卡数量 X3：angle=two-shot 按实际全露脸角色数校验（>= max(2, full 角色数) 张族别一致的有效卡）；on_screen:"partial" 不再整体免除双人镜校验'
        '  - L0 族别不可推导 X5：本段 >=2 个角色出场且某角色未写 char_id/voice、desc 无性别特征词时直接阻断（禁止用被校验的身份卡反推族别自洽通过；单角色段仍允许反推）'
        '  - L0 看镜头自相矛盾 G1：非 POV 段 shot/action/actor_beats/depth_layers 出现正向 to the lens / at the camera / into the camera / toward the camera（POV 放行须同时满足 eyeline=direct-camera 且声明镜头即对方眼睛）'
        '  - L0 台词一致性 R20：同段 line 与 dialogue_cues[].text 拼接结果逐字符不一致'
        '  - L0 站立双人几何门禁：angle=two-shot 或双人站立首帧（自动排除床/卧/坐/跪/拥抱/插入镜；可设 skip_geometry_check:true 跳过或 require_geometry_check:true 强制）调用 Verify-CoupleGeometry.ps1 未通过（仅正式编译执行）'
        '  - L1 主动运镜占比超限：非 one_take 剧本主动位移运镜（push/pull/dolly/pan/tilt/track/orbit/crane/glide）> 50% 且 > 2 镜'
    ) | ForEach-Object { Write-Host $_ -ForegroundColor Magenta }
    Write-Host ''
    Write-Host '[3] OPTIMAL-BLOCK（正式编译 exit 1 硬阻断；-DryRun 打印不中断；可显式传 -AllowNonOptimal 放行）' -ForegroundColor Yellow
    @(
        '  - preset 重于推荐预设（如 672x1184 > 576x1024）'
        '  - 有效参考图峰值 > 推荐上限（默认 2 张/段）'
        '  - 显式覆盖旧重权重 int8_convrot / 关闭 sparse_attention / steps > 8'
    ) | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
    Write-Host ''
    Write-Host '[4] WARN（仅打印风险提示，exit 0 不阻断）' -ForegroundColor DarkYellow
    @(
        '  - 帧数未对齐 17k+5 网格（自动向上吸附）/ 画幅轻度偏差 2%-8% / 未知 shot_size|angle|eyeline|camera_move|tier'
        '  - G4 续写机位跳变：cut:false 段的 angle / shot_size 与上一段不一致'
        '  - G5 连续无脸段计数（R12）：连续 > 2 段无脸镜头（INSERT / INSERT_MACRO / WS / ref_images:[] / 无脸描述）'
        '  - G6 运镜与微手持提示：非 one_take 主动运镜 > 20% 且 <= 50%（>1 镜）；或微手持 micro-handheld > 50%（单独统计并报百分比，不再漏计成 0%）'
        '  - 看镜头传染逐文件分类警告（正脸卡 front/tight-face/clothed-card/standard-card/livingroom-card/card-f* vs 离镜卡 side/profile/3q-left/3q-right）'
        '  - 素白墙 / 双人缺 actor_beats / 男主扯脸词 / 省略号 / room tone / 台词字数 / direct-camera > 25%'
        '  - speaker=0 且 line 为空但 dialogue_cues 有台词（非 INSERT/画外音场景）'
    ) | ForEach-Object { Write-Host $_ -ForegroundColor DarkYellow }
    Write-Host ''
    Write-Host '[5] 管线期默认门禁（Run-LongVideoPipeline.ps1）' -ForegroundColor Cyan
    @(
        '  - strict_qc 默认 = true（QC has_fail 即 exit 1 阻断；放宽需传 -StrictQC:$false 或分镜/job 写 "strict_qc": false）'
        '  - version_consistency：分辨率/帧数/帧率永久硬阻断；template_sha256 仅 WARN；UNet/语义混拼需 -AllowMixedVersions'
        '  - 支持从分镜顶层透传 15 个运行时开关（strict_qc / oom_policy / max_segment_sec / auto_grade 等）到 job JSON'
    ) | ForEach-Object { Write-Host $_ -ForegroundColor Cyan }
    Write-Host ''
    exit 0
}

if ($PrintOptimal) {
    Write-Host ''
    Write-Host '================ 当前推荐最优配置（来源：workbench.config.json）================' -ForegroundColor Cyan
    Write-Host ("  竖屏主力预设    : {0}  (85,248 tokens @ 124f | 实测 ~214s/段 [条件: 576x1024+2ref+w4a8+sol-attn]; 672x1184+3ref 实测 ~404-428s/段)" -f $cfg.RecommendedPreset) -ForegroundColor Green
    Write-Host ("  横屏主力预设    : {0}  (85,248 tokens @ 124f | 与竖屏算力对称 | 真上限 209f)" -f $cfg.RecommendedPreset16x9) -ForegroundColor Green
    Write-Host ("  参考图上限      : <= {0} 张/段  ({1})" -f $cfg.RecommendedMaxRefs, $cfg.RecommendedRefPolicy) -ForegroundColor Green
    Write-Host ("  视频主力权重    : {0}" -f $cfg.Models.VideoUnet) -ForegroundColor Green
    Write-Host ("  步数 / 显存留白 : steps={0} | reserve_vram={1} GB | SageAttention={2} | Fast={3} | BlockSparse=on(start=0.20)" -f $cfg.RecommendedSteps, $cfg.ReserveVramGb, $cfg.UseSageAttention, $cfg.FastMode) -ForegroundColor Green
    Write-Host ("  8189 首帧推荐   : resolution={0} + -Aspect 9:16/16:9  (实测 ~76s/张；1536约 ~184s/张)" -f $cfg.RecommendedImageRes) -ForegroundColor Green
    Write-Host ("  语音默认模式    : {0}  (Breeze-TTS-2 Q8_0 | 情绪强档用 Synthesize-BreezeEmotion.ps1)" -f $cfg.DefaultAudioMode) -ForegroundColor Green
    Write-Host ("  各分辨率帧上限  : 672x1184 <= 141f | 576x1024/1024x576 <= 209f(142.8k/8.71s) | 480x832/832x480 <= 260f" -f $null) -ForegroundColor DarkCyan
    Write-Host ("  门禁说明        : -DryRun 打印全部横幅不阻断(exit 0)；正式编译即 exit 1 硬拦；全量清单见 .\New-H3Job.ps1 -ListGates" -f $null) -ForegroundColor DarkYellow
    Write-Host ("  快速建新分镜    : .\New-Storyboard.ps1 -Type daily -Aspect 9:16 -Shots 6 -Out storyboards\ep.json" -f $null) -ForegroundColor Yellow
    Write-Host ''
    exit 0
}
if ([string]::IsNullOrWhiteSpace($Storyboard)) {
    throw '缺少 -Storyboard 参数（查看推荐配置：.\New-H3Job.ps1 -PrintOptimal；查看门禁清单：.\New-H3Job.ps1 -ListGates）'
}

# 兼容 powershell -File 传分号分隔的多个分镜路径（不按逗号拆分，避免路径含逗号被截断）
$sbItems = @($Storyboard -split ';' | ForEach-Object { $_.Trim().Trim("'").Trim('"') } | Where-Object { $_ })
if ($sbItems.Count -gt 1) {
    foreach ($oneSb in $sbItems) {
        $passParams = @{ Storyboard = $oneSb; OutDir = $OutDir; Seed = $Seed; Suffix = $Suffix; Preset = $Preset; Tone = $Tone; Force = $Force; DryRun = $DryRun; IgnoreMissingPaths = $IgnoreMissingPaths; IgnoreLintErrors = $IgnoreLintErrors; AllowNonOptimal = $AllowNonOptimal }
        & $PSCommandPath @passParams
    }
    return
}
$Storyboard = $sbItems[0]
if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = Join-Path $Root 'jobs' }

# ---------------------------------------------------------------- 预设（主名称显式带真实分辨率；保留旧别名兼容历史分镜表）
$Presets = @{
    '9x16-576x1024' = [ordered]@{
        width = 576; height = 1024; upscale_width = 1080; upscale_height = 1920
        upscale_blend = 0.65; aspect = 'vertical 9:16'; use_sparse = $true; true_aspect = '9:16 (0.5625)'
    }
    '9x16-672x1184' = [ordered]@{
        width = 672; height = 1184; upscale_width = 1080; upscale_height = 1920
        upscale_blend = 0.65; aspect = 'vertical 9:16'; use_sparse = $true; true_aspect = '672x1184 (0.5676, +0.9% -> center-crop to 9:16)'
    }
    '9x16-480x832' = [ordered]@{
        width = 480; height = 832; upscale_width = 1080; upscale_height = 1920
        upscale_blend = 0.65; aspect = 'vertical 9:16'; use_sparse = $false; true_aspect = '480x832 (0.5769, +2.56% -> center-crop to 9:16)'
    }
    '16x9-1024x576' = [ordered]@{
        width = 1024; height = 576; upscale_width = 1920; upscale_height = 1080
        upscale_blend = 0.65; aspect = 'horizontal 16:9'; use_sparse = $true; true_aspect = '16:9 (1.7778, 85k tokens 主力横屏)'
    }
    '16x9-1280x704' = [ordered]@{
        width = 1280; height = 704; upscale_width = 1920; upscale_height = 1080
        upscale_blend = 0.65; aspect = 'horizontal 16:9'; use_sparse = $true; true_aspect = '1280x704 (32px H3-safe -> center-crop 16:9, 130k tokens 高清横屏)'
    }
    '16x9-832x480' = [ordered]@{
        width = 832; height = 480; upscale_width = 1920; upscale_height = 1080
        upscale_blend = 0.65; aspect = 'horizontal 16:9'; use_sparse = $false; true_aspect = '832x480 (120k@260f 原生10.83s超长横屏)'
    }
}
$PresetAliases = @{
    '9x16-closeup-fast' = '9x16-576x1024'
    '9x16-closeup'      = '9x16-672x1184'
    '9x16-draft'        = '9x16-480x832'
    '16x9-fast'         = '16x9-1024x576'
    '16x9-cinema'       = '16x9-1024x576'
    '16x9-hd'           = '16x9-1280x704'
    '16x9-draft'        = '16x9-832x480'
    '16x9-1280x720'     = '16x9-1280x704'
}

# 色调预设：决定"这段片子的底子是黄还是白"，比后期调色有效得多
$TonePresets = [ordered]@{
    'airy'    = 'soft neutral daylight from a large window at 5200K white balance, bright airy interior with white walls and pale oak floor, clean whites, lifted shadows, neutral skin tones, no yellow cast, no amber tint, no orange grading'
    'neutral' = 'even diffused daylight at 5600K, neutral white balance, gentle natural contrast, true-to-life skin tones, clean whites, no colour cast'
    'warm'    = 'warm late-afternoon sun at 3400K raking through the window, honey-toned highlights, warm deep shadows, golden skin highlights'
    'night'   = 'cool lamp-lit interior with soft practical light pools, deep shadows, 4800K key light on the face so skin stays neutral, warm practical lamps only in the background'
}

$TextureLook = $cfg.DefaultTextureLook

$DefaultCamera = 'Locked-off static tripod camera, zero camera movement, no push-in, no zoom, continuous single take, no cuts inside the shot'

# 行业标准镜头语言映射表（景别 / 机位角度 / 运动方式 / 视线轴线）
$ShotSizeMap = @{
    'ECU'    = 'extreme close-up on eyes and micro-expressions on an 85mm cinema lens at f/2.0'
    'CU'     = 'tight close-up framing face and shoulders on an 85mm cinema lens at f/2.0'
    'MCU'    = 'medium close-up framing chest-up on a 50mm cinema prime at f/2.4'
    'MS'     = 'medium shot framing waist-up on a 35mm cinema prime at f/2.8'
    'WS'     = 'wide establishing shot showing full interior space on a 24mm lens at f/5.6'
    'INSERT'       = 'tight insert detail shot of hands or prop on an 85mm macro lens at f/4.0, no faces in frame'
    'INSERT_MACRO' = 'tight macro insert detail shot on a 100mm macro cinema lens at f/5.6, crisp skin and surface texture, no faces, no head, no torso in frame'
}
$AngleMap = @{
    'eye'        = 'eye-level straight-on angle'
    'ots-l'      = 'over-the-shoulder angle from behind the left foreground shoulder looking right'
    'ots-r'      = 'over-the-shoulder angle from behind the right foreground shoulder looking left'
    'low'        = 'subtle low-angle looking slightly up for quiet presence'
    'high'       = 'subtle high-angle looking slightly down'
    'profile-l'  = 'clean left three-quarter profile view'
    'profile-r'  = 'clean right three-quarter profile view'
    '3q-l'       = 'left three-quarter portrait angle'
    '3q-r'       = 'right three-quarter portrait angle'
    'two-shot'   = 'balanced two-shot framing both characters in frame'
    'empty-shot' = 'poetic atmospheric empty-shot framing environment and symbolic details with no humans'
}
$CameraMoveMap = @{
    'static'                = 'Locked-off static tripod camera, zero camera movement, no push-in, no zoom, continuous single take'
    'locked-off'            = 'Locked-off static tripod camera, zero camera movement, no push-in, no zoom, continuous single take'
    'micro-handheld'        = 'Subtle organic breathing handheld stillness, no push-in, no zoom, continuous single take'
    'slow-push-in'          = 'Very gentle motivated slow push-in toward the eyes at the emotional beat, smooth cinema dolly'
    'slow-pull-out'         = 'Gentle motivated slow pull-out revealing the room, smooth cinema dolly'
    'pan-left'              = 'Slow motivated pan left following gaze, locked tripod head'
    'pan-right'             = 'Slow motivated pan right following gaze, locked tripod head'
    'tilt-up'               = 'Slow motivated tilt up from hands to face, locked tripod head'
    'tilt-down'             = 'Slow motivated tilt down from face to hands, locked tripod head'
    'follow-track'          = 'Smooth Steadicam continuous tracking shot gliding backward in front of walking subjects with natural parallax across buildings and trees, uninterrupted single take'
    'dolly-track-steady'    = 'Ultra-smooth heavy cinema dolly mounted on leveled steel tracks gliding steadily backward in front of walking subjects, rock-steady locked horizon, zero handheld wobble, zero vertical bobbing, uninterrupted continuous single take'
    'dolly-side-glide'      = 'Ultra-smooth heavy cinema dolly mounted on leveled steel tracks gliding gently along a subtle 30-degree diagonal side arc beside the walking subjects, rock-steady locked horizon, zero rapid spinning, zero handheld shake, uninterrupted continuous single take'
    'orbit-arc'             = 'Fluid cinematic Steadicam orbital arc sweeping smoothly from front to three-quarter side-behind the subjects, revealing architectural depth in one uninterrupted continuous take'
    'push-in-to-cu'         = 'Continuous smooth cinema dolly push-in gliding steadily from medium shot into an intimate close-up with zero hard cuts'
    'pull-back-reveal'      = 'Smooth continuous Steadicam dolly pull-back expanding from close subject to grand architectural environment in one unbroken shot'
    'crane-rise'            = 'Silky uninterrupted upward jib crane rise tilting smoothly from street-level subjects up past sunlit tree canopies and building facades toward the open sky, continuous single take'
    'glide-pan-left'        = 'Fluid Steadicam continuous pan left connecting two spatial zones organically with zero cuts'
    'glide-pan-right'       = 'Fluid Steadicam continuous pan right connecting two spatial zones organically with zero cuts'
    'glide-to-window'       = 'Silky continuous Steadicam glide drifting smoothly away from the characters past billowing curtains toward the sunlit window scenery in one unbroken poetic shot'
    'dynamic-dolly-through' = 'Dynamic low-angle sweeping Steadicam push-in gliding swiftly forward through rain and reflections along the street, dramatic cinematic momentum, continuous single take'
    'fast-orbit-vfx'        = 'Energetic sweeping 180-degree cinematic Steadicam orbit and subtle rise around the subject amidst flying sparks and wind, dramatic cinema lens momentum, continuous single take'
}
$EyelineMap = @{
    'left-to-right' = 'subject positioned screen-left looking toward screen-right (180-degree axis locked)'
    'right-to-left' = 'subject positioned screen-right looking toward screen-left (180-degree axis locked)'
    'direct-camera' = 'direct eye contact toward the lens'
    'down'          = 'eyeline directed downward toward prop or hands'
    'up'            = 'eyeline directed slightly upward'
    'center'        = 'centered balanced composition'
}

# ---------------------------------------------------------------- 工具函数
function Get-CjkCount([string]$s) {
    if ([string]::IsNullOrEmpty($s)) { return 0 }
    return ([regex]::Matches($s, '[\u4e00-\u9fff]')).Count
}

$script:Warnings = New-Object System.Collections.ArrayList
function Add-Warn([string]$msg) { $null = $script:Warnings.Add($msg) }
$script:Blocks = New-Object System.Collections.ArrayList
function Add-Block([string]$msg) { $null = $script:Blocks.Add($msg) }

$script:RootFullPrefix = ([IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar)
$script:ApprovedFileSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($afCfg in @($cfg.ApprovedIdentityFiles)) {
    if ($afCfg) { $null = $script:ApprovedFileSet.Add(([string]$afCfg).Replace('\', '/').TrimStart('/').ToLowerInvariant()) }
}

function Resolve-CanonicalRelativePath([string]$rawPath, [string]$label) {
    if ([string]::IsNullOrWhiteSpace($rawPath)) { return '' }
    if ($rawPath -match '[\x00-\x1F]') {
        Add-Block ("L0 路径非法阻断（$label）：路径含控制字符")
        return $null
    }
    $colonCheck = if ($rawPath -match '^[A-Za-z]:') { $rawPath.Substring(2) } else { $rawPath }
    if ($colonCheck.Contains(':')) {
        Add-Block ("L0 路径非法阻断（$label）：路径含非法冒号/备用数据流 '$rawPath'")
        return $null
    }
    try {
        $full = Resolve-WorkbenchPath $rawPath $Root
    } catch {
        Add-Block ("L0 路径非法阻断（$label）：无法解析路径 '$rawPath'")
        return $null
    }
    if (-not $full.StartsWith($script:RootFullPrefix, [StringComparison]::OrdinalIgnoreCase) -or $full.Length -le $script:RootFullPrefix.Length) {
        Add-Block ("L0 路径越界阻断（$label）：$rawPath 解析后越出工作目录（$full）；禁止路径穿越或外部目录绕过白名单")
        return $null
    }
    $rel = [regex]::Replace($full.Substring($script:RootFullPrefix.Length).Replace('\', '/').TrimStart('/'), '/+', '/')
    try {
        $roundTrip = [IO.Path]::GetFullPath((Join-Path $Root $rel))
        if ($roundTrip -ine $full) {
            Add-Block ("L0 路径不一致阻断（$label）：规范化后往返路径不一致（$rawPath -> $rel）")
            return $null
        }
    } catch {
        Add-Block ("L0 路径非法阻断（$label）：往返校验失败 '$rawPath'")
        return $null
    }
    return $rel
}

function Get-PathCharacterFamily([string]$canonRel) {
    if ([string]::IsNullOrWhiteSpace($canonRel)) { return '' }
    $pLow = $canonRel.Replace('\', '/').TrimStart('/').ToLowerInvariant()
    if ($cfg.PSObject.Properties['ApprovedFileToCharId'] -and $null -ne $cfg.ApprovedFileToCharId -and $cfg.ApprovedFileToCharId.ContainsKey($pLow)) {
        return [string]$cfg.ApprovedFileToCharId[$pLow]
    }
    if ($pLow -match '(^|/)(wardrobe|anatomy-ref|scenes)/|(^|/)(nwd-|fwd-|scene-|macro-|pose-)') { return '' }
    if ($cfg.PSObject.Properties['CharacterRegistry'] -and $null -ne $cfg.CharacterRegistry -and $cfg.CharacterRegistry.Count -gt 0) {
        $bestId = ''
        $bestLen = 0
        foreach ($ent in $cfg.CharacterRegistry.Values) {
            foreach ($tok in @($ent.FamilyTokens)) {
                $tLow = ([string]$tok).ToLowerInvariant()
                if (-not $tLow) { continue }
                if ($pLow.Contains($tLow) -and $tLow.Length -gt $bestLen) {
                    $bestId = [string]$ent.Id
                    $bestLen = $tLow.Length
                }
            }
        }
        if ($bestId) { return $bestId }
    }
    if ($pLow -match 'female') { return 'female' }
    if ($pLow -match 'male')   { return 'male' }
    return ''
}

function Get-SubjectCharacterFamily($sObj, [string[]]$canonGlobals, [int]$SubjectCount = 1, [string]$GateLabel = '') {
    # 优先级：char_id -> voice -> desc 文本特征 -> 兜底全局图族别（不因互换 picture 编号而被欺骗）
    # 注意：最后一级（按 picture 反推被校验卡的族别）只在"本段只有 1 个角色出场"时才允许，见下方 X5 闸
    if ($sObj.PSObject.Properties['char_id'] -and $sObj.char_id) {
        $cidQ = ([string]$sObj.char_id).Trim()
        if ($cfg.PSObject.Properties['CharacterRegistry'] -and $cfg.CharacterRegistry.Contains($cidQ)) { return $cidQ }
        return $cidQ.ToLowerInvariant()
    }
    if ($sObj.PSObject.Properties['voice'] -and $sObj.voice) {
        $vLow = ([string]$sObj.voice).Trim().ToLowerInvariant()
        if ($cfg.PSObject.Properties['CharacterRegistry'] -and $null -ne $cfg.CharacterRegistry) {
            foreach ($ent in $cfg.CharacterRegistry.Values) {
                if ($ent.Voice -and ([string]$ent.Voice).ToLowerInvariant() -eq $vLow) { return [string]$ent.Id }
            }
        }
        if ($vLow -match 'female|woman|girl') { return 'female' }
        if ($vLow -match 'male|man|boy')      { return 'male' }
    }
    $dTxt = if ($sObj.PSObject.Properties['desc']) { [string]$sObj.desc } else { '' }
    if ($dTxt) {
        $isFemDesc = ($dTxt -match '(?i)\b(woman|female|girl|heroine|lady)\b|女主')
        $isMalDesc = ($dTxt -match '(?i)\b(man|male|boy|hero|gentleman)\b|男主')
        if ($isFemDesc -and -not $isMalDesc) {
            if ($cfg.PSObject.Properties['CharacterRegistry'] -and $null -ne $cfg.CharacterRegistry) {
                foreach ($ent in $cfg.CharacterRegistry.Values) { if ($ent.Role -eq 'female') { return [string]$ent.Id } }
            }
            return 'female'
        }
        if ($isMalDesc -and -not $isFemDesc) {
            if ($cfg.PSObject.Properties['CharacterRegistry'] -and $null -ne $cfg.CharacterRegistry) {
                foreach ($ent in $cfg.CharacterRegistry.Values) { if ($ent.Role -eq 'male') { return [string]$ent.Id } }
            }
            return 'male'
        }
    }
    # ---------------- X5 堵漏：族别禁止"用被校验的那张卡反推"自洽回落 ----------------
    # 能走到这里说明 char_id / voice / desc 三条都推不出族别。单角色出场不存在错绑问题，沿用 picture 反推；
    # 多角色出场还继续反推，"女绑男卡 / 互换 <Picture> 编号" 就永远自洽通过 → 必须补 char_id 或 voice。
    if ($SubjectCount -ge 2) {
        $sidFb = if ($sObj.PSObject.Properties['id']) { [int]$sObj.id } else { 0 }
        $dFb = if ($sObj.PSObject.Properties['desc']) { [string]$sObj.desc } else { '' }
        $dFbSnippet = if ($dFb.Length -gt 36) { $dFb.Substring(0, 36) + '…' } else { $dFb }
        Add-Block ("L0 族别不可推导阻断（X5，$GateLabel）：<Subject $sidFb> 未写 char_id、未写（或写了不匹配的）voice，desc 里也没有可判定性别的特征词（woman/man/female/male/girl/boy/女主/男主），而本段有 $SubjectCount 个角色出场 —— 禁止用本段被校验的身份卡反推族别（否则换卡、互换 <Picture> 编号都能自洽通过）；请给该角色补 char_id（如 female_lead / male_lead）或 voice（如 female_cool / male_gentle_crisp）。desc 片段：'$dFbSnippet'")
        return ''
    }
    if ($sObj.PSObject.Properties['picture'] -and [int]$sObj.picture -gt 0 -and [int]$sObj.picture -le $canonGlobals.Count) {
        $gp = $canonGlobals[[int]$sObj.picture - 1]
        if ($gp) { return (Get-PathCharacterFamily $gp) }
    }
    return ''
}

function Test-FamilyMatch([string]$subjFam, [string]$cardFam, [bool]$isPlaceholderCard) {
    if ([string]::IsNullOrWhiteSpace($subjFam)) { return $true }
    if ([string]::IsNullOrWhiteSpace($cardFam)) { return $isPlaceholderCard }
    if ($subjFam -ieq $cardFam) { return $true }
    if ($cfg.PSObject.Properties['CharacterRegistry'] -and $null -ne $cfg.CharacterRegistry) {
        $sRole = $subjFam.ToLowerInvariant()
        $cRole = $cardFam.ToLowerInvariant()
        if ($cfg.CharacterRegistry.Contains($subjFam)) { $sRole = ([string]$cfg.CharacterRegistry[$subjFam].Role).ToLowerInvariant() }
        if ($cfg.CharacterRegistry.Contains($cardFam)) { $cRole = ([string]$cfg.CharacterRegistry[$cardFam].Role).ToLowerInvariant() }
        if ($sRole -and $cRole -and $sRole -eq $cRole -and ($subjFam -in @('female', 'male') -or $cardFam -in @('female', 'male'))) {
            return $true
        }
    }
    return $false
}

function Test-PathExists([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return $true }
    $rp = Resolve-WorkbenchPath $p $Root
    return (Test-Path -LiteralPath $rp)
}

# ---------------------------------------------------------------- 读分镜表
if (-not (Test-Path -LiteralPath $Storyboard)) { throw "分镜表不存在: $Storyboard" }
$sb = Get-Content -LiteralPath $Storyboard -Raw -Encoding UTF8 | ConvertFrom-Json

$presetName = '9x16-576x1024'
if ($sb.PSObject.Properties['preset'] -and $sb.preset) { $presetName = [string]$sb.preset }
if ($Preset) { $presetName = $Preset }
if ($PresetAliases.ContainsKey($presetName)) {
    $canon = $PresetAliases[$presetName]
    if ($presetName -ne '9x16-closeup-fast') {
        Add-Warn "旧预设名 '$presetName' 已映射为显式分辨率预设 '$canon'（$($Presets[$canon].true_aspect)）"
    }
    $presetName = $canon
}
if (-not $Presets.ContainsKey($presetName)) {
    throw "未知 preset: $presetName（可选：$($Presets.Keys -join ' / ')）"
}
$P = $Presets[$presetName]

$jobName = [IO.Path]::GetFileNameWithoutExtension($Storyboard)
if ($sb.PSObject.Properties['job_name'] -and $sb.job_name) { $jobName = [string]$sb.job_name }
if ($Suffix) { $jobName = "$jobName-$Suffix" }
if ($jobName -notmatch '^[A-Za-z0-9._-]+$') { throw "job_name 只能是英文/数字/._- : $jobName" }

$seed = [int64]0
if ($Seed -ne 0) { $seed = $Seed }
elseif ($sb.PSObject.Properties['seed'] -and [int64]$sb.seed -ne 0) { $seed = [int64]$sb.seed }
else { $seed = [int64](Get-Random -Minimum 100000000 -Maximum 1999999999) }

$length = 124; if ($sb.PSObject.Properties['length']) { $length = [int]$sb.length }
if ($length -lt 5) { throw "length 不能小于 5 帧: $length" }
if (($length - 5) % 17 -ne 0) {
    $snapped = [int](([math]::Ceiling(($length - 5) / 17.0)) * 17 + 5)
    Add-Warn "length=$length 不在 H3 的 17k+5 网格上，模型会自动向上吸附到 $snapped 帧（$([math]::Round($snapped/24.0, 2))s）"
    $length = $snapped
}
if ($length -gt 362) {
    Add-Warn "length=$length 超出 H3 训练上限 362 帧（15.08s），画质与显存均无保证"
}
$steps = 8;    if ($sb.PSObject.Properties['steps']) { $steps = [int]$sb.steps }
# 色调：命令行 -Tone > 分镜表 tone > 默认 airy（轻快明亮生活感）
$toneName = 'airy'
if ($sb.PSObject.Properties['tone'] -and $sb.tone) { $toneName = [string]$sb.tone }
if ($Tone) { $toneName = $Tone }
if (-not $TonePresets.Contains($toneName)) { throw "未知 tone: $toneName（可选：$($TonePresets.Keys -join ' / ')）" }
# tone 永远生效（管光与色）；look 只覆盖"质感词"部分
$textureTail = if ($sb.PSObject.Properties['look'] -and $sb.look) { [string]$sb.look } else { $TextureLook }
$look = "$($TonePresets[$toneName]), $textureTail"

# 参考图 / 参考音频（全局，顺序决定 <Picture N> / <Audio N>）
$refImages = @(); if ($sb.PSObject.Properties['ref_images'] -and $sb.ref_images) { $refImages = @($sb.ref_images) }
$refAudios = @(); if ($sb.PSObject.Properties['ref_audios'] -and $sb.ref_audios) { $refAudios = @($sb.ref_audios) }

$canonGlobalRefs = @()
foreach ($rp in $refImages) {
    $cRel = Resolve-CanonicalRelativePath ([string]$rp) '全局 ref_images'
    $canonGlobalRefs += $(if ($null -ne $cRel) { $cRel } else { '' })
    if ($null -ne $cRel -and -not (Test-PathExists $cRel)) {
        $msg = "ref_image 不存在: $rp"
        if ($IgnoreMissingPaths) { Add-Warn "[占位] $msg" } else { throw $msg }
    }
}
foreach ($rp in $refAudios) {
    $cRelA = Resolve-CanonicalRelativePath ([string]$rp) '全局 ref_audios'
    if ($null -ne $cRelA -and -not (Test-PathExists $cRelA)) {
        $msg = "ref_audio 不存在: $rp"
        if ($IgnoreMissingPaths) { Add-Warn "[占位] $msg" } else { throw $msg }
    }
}

# 角色卡
$subjects = @()
if ($sb.PSObject.Properties['subjects']) { $subjects = @($sb.subjects) }
if ($subjects.Count -eq 0) { throw '分镜表缺少 subjects（至少 1 个角色）' }

$subjById = @{}
foreach ($s in $subjects) {
    $sid = [int]$s.id
    if ($subjById.ContainsKey($sid)) { throw "subjects id 重复: $sid" }
    if ([string]::IsNullOrWhiteSpace($s.desc)) { throw "subjects[$sid] 缺 desc" }
    $subjById[$sid] = $s
    $aIdx = 0
    if ($s.PSObject.Properties['audio']) { $aIdx = [int]$s.audio }
    if ($aIdx -gt 0) {
        if ($aIdx -gt $refAudios.Count) { throw "subjects[$sid].audio = $aIdx 超出 ref_audios 数量 ($($refAudios.Count))" }
    }
    if ($s.PSObject.Properties['picture']) {
        $pIdx = [int]$s.picture
        if ($pIdx -gt $refImages.Count) {
            Add-Block ("L0 角色身份槽位越界阻断（X1，全局）：subjects[$sid].picture = $pIdx 超出 ref_images 数量 ($($refImages.Count))；角色声明了第 $pIdx 个身份槽，但整片根本没有对应参考卡（顶层 ref_images 缺省或为空）—— 这就是「有角色没卡」。请补 ref_images，或删掉该 picture 绑定，或把该段改成 no_face 空镜")
        }
    }
}

# 参考图说明（可不写，走默认）
$picNotes = @()
if ($sb.PSObject.Properties['picture_notes'] -and $sb.picture_notes) { $picNotes = @($sb.picture_notes) }

# ---------------------------------------------------------------- 逐段编译
$audioMode = 'h3_native'
if ($sb.PSObject.Properties['audio_mode'] -and $sb.audio_mode) {
    $audioMode = ([string]$sb.audio_mode).ToLowerInvariant()
}

function Test-ImageAspectCompliance([string]$RelOrAbsPath, [int]$TargetW, [int]$TargetH, [string]$Label) {
    if ([string]::IsNullOrWhiteSpace($RelOrAbsPath)) { return }
    $abs = Resolve-WorkbenchPath $RelOrAbsPath $Root
    if (-not (Test-Path -LiteralPath $abs)) { return }
    try {
        Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
        $im = [System.Drawing.Image]::FromFile($abs)
        try {
            $iw = [double]$im.Width; $ih = [double]$im.Height
        } finally { $im.Dispose() }
        if ($iw -gt 0 -and $ih -gt 0 -and $TargetW -gt 0 -and $TargetH -gt 0) {
            $curR = $iw / $ih; $tgtR = [double]$TargetW / [double]$TargetH
            $diffPct = [math]::Round(([math]::Abs($curR - $tgtR) / $tgtR) * 100.0, 1)
            if ($diffPct -gt 8.0) {
                Add-Block ("L0 画幅硬拦截（{0}）：图尺寸 {1}x{2} (比 {3:N2}) 与预设 {4}x{5} (比 {6:N2}) 偏差 {7}% > 8%，H3 首帧会静默拉伸变形！请先用 Render-RefImage.ps1 -Aspect {8} 重出或裁切（确需强行放行加 -IgnoreLintErrors）" -f $Label, [int]$iw, [int]$ih, $curR, $TargetW, $TargetH, $tgtR, $diffPct, $(if ($TargetW -gt $TargetH) { '16:9' } else { '9:16' }))
            } elseif ($diffPct -gt 2.0) {
                Add-Warn ("画幅轻度偏差（{0}）：图尺寸 {1}x{2} 与预设 {3}x{4} 偏差 {5}% (2%–8% 区间，会有轻微拉伸，建议对齐比例)" -f $Label, [int]$iw, [int]$ih, $TargetW, $TargetH, $diffPct)
            }
        }
    } catch {}
}

function Test-FrameAnchorCompliance([string]$FramePath, [string]$Label, [string]$ExplicitKind, [bool]$IsMacroNoFace) {
    if ([string]::IsNullOrWhiteSpace($FramePath)) { return $null }
    $fNorm = Resolve-CanonicalRelativePath $FramePath $Label
    if ([string]::IsNullOrWhiteSpace($fNorm)) { return $null }

    $wardrobePat = '(?i)(^|/)wardrobe/|(^|/)(nwd|fwd)[-_]'
    $hardBadPat  = '(?i)(^|/)anatomy-ref/|(^|/)pose[-_]'
    $macroPat    = '(?i)(^|/)macro[-_]'
    $bannedPats  = @($cfg.BannedIdentityPatterns)

    if ($fNorm -match $wardrobePat -or $fNorm -match $hardBadPat) {
        Add-Block ("L0 首尾帧禁卡阻断（$Label）：禁止将服装卡/解剖图/姿势图（$fNorm）直接当作首尾帧！")
        return $fNorm
    }
    foreach ($bp in $bannedPats) {
        if ($bp -and ($fNorm -match $bp)) {
            Add-Block ("L0 首尾帧禁卡阻断（$Label）：$fNorm 命中禁用角色卡黑名单，禁止绕过 ref_images 通过首尾帧喂入渲染！")
            return $fNorm
        }
    }
    if ($fNorm -match $macroPat) {
        if (-not ($IsMacroNoFace -and $ExplicitKind -eq 'scene' -and ($fNorm -match '(?i)^assets/macro[-_][^/]+$'))) {
            Add-Block ("L0 首尾帧禁卡阻断（$Label）：macro 首帧（$fNorm）仅允许在 INSERT_MACRO + no_face:true + first_frame_kind:`"scene`" 时使用！")
        }
        return $fNorm
    }
    if ($script:ApprovedFileSet.Contains($fNorm.ToLowerInvariant())) {
        Add-Block ("L0 首尾帧身份卡误用阻断（$Label）：$fNorm 是角色身份参考卡而非场景首帧，禁止直接作首尾帧（即使声明 first_frame_kind:`"scene`" 也不放行）；请先渲染场景关键帧到 assets/scenes/")
        return $fNorm
    }
    $isSyntheticPlaceholder = $IgnoreMissingPaths -and (-not (Test-PathExists $fNorm))
    if ($isSyntheticPlaceholder) { return $fNorm }

    # 严格要求规范化后的真实路径必须位于允许的场景首帧目录（删除 first_frame_kind:"scene" 无条件放行逃生口）
    $isAllowedSceneDir = ($fNorm -match '(?i)^(assets/scenes|assets/examples/scenes|assets/examples/[^/]+/angles|output|runs)/') -and ($fNorm -notmatch '(?i)^runs/cards/')
    if ($isAllowedSceneDir) { return $fNorm }

    Add-Block ("L0 首尾帧来源白名单阻断（$Label）：真实路径 $fNorm 不在允许的场景首帧目录（assets/scenes/ | output/ | runs/）；禁止用角色目录文件或自声明 first_frame_kind:`"scene`" 绕过")
    return $fNorm
}

$segments = @()
$idx = 0
$motionShotCount = 0
$handheldShotCount = 0
$directCamCount = 0
$consecNoFaceCount = 0
$totalNoFaceCount = 0
$negLensWarnSegs = @()
$spokenMissingGuideSegs = @()
$prevSegMeta = $null
$totalSegCount = @($sb.segments).Count
foreach ($sg in @($sb.segments)) {
    $idx++
    $isCut = $false
    if ($sg.PSObject.Properties['cut']) { $isCut = [bool]$sg.cut }
    if ($idx -eq 1) { $isCut = $true }   # 首段必然是切点

    # ---------------- [前置硬门禁：无论是否手写 prompt 字段，全部按规范化真实路径 + 注册表 + 角色族别强制执行] ----------------
    # D8: no_face 严格 JSON 布尔类型校验（禁止 "false" / "True" / 0 / 1 等非布尔值绕过）
    $explicitNoFaceBool = $false
    if ($sg.PSObject.Properties['no_face'] -and $null -ne $sg.no_face) {
        if ($sg.no_face -isnot [bool]) {
            Add-Block ("L0 字段类型阻断（第${idx}段）：no_face 必须为严格 JSON 布尔值 true/false，禁止字符串或数字（当前类型=$($sg.no_face.GetType().Name), 值='$($sg.no_face)'）")
        } else {
            $explicitNoFaceBool = [bool]$sg.no_face
        }
    }

    $segSsPreUp = if ($sg.PSObject.Properties['shot_size'] -and $sg.shot_size) { ([string]$sg.shot_size).ToUpperInvariant() } else { '' }
    $segAngPreLow = if ($sg.PSObject.Properties['angle'] -and $sg.angle) { ([string]$sg.angle).ToLowerInvariant() } else { '' }
    $rawPromptTxt = if ($sg.PSObject.Properties['prompt'] -and $sg.prompt) { [string]$sg.prompt } else { '' }
    $rawActionTxt = if ($sg.PSObject.Properties['action'] -and $sg.action) { [string]$sg.action } else { '' }
    $rawShotTxt   = if ($sg.PSObject.Properties['shot'] -and $sg.shot) { [string]$sg.shot } else { '' }
    $segSpeakerPre = if ($sg.PSObject.Properties['speaker']) { [int]$sg.speaker } else { 0 }
    $segLinePre    = if ($sg.PSObject.Properties['line'] -and $sg.line) { ([string]$sg.line).Trim() } else { '' }

    $cueSpeakerIds = New-Object System.Collections.Generic.HashSet[int]
    if ($sg.PSObject.Properties['dialogue_cues'] -and $sg.dialogue_cues) {
        foreach ($dcPre in @($sg.dialogue_cues)) {
            if ($dcPre.PSObject.Properties['speaker'] -and [int]$dcPre.speaker -gt 0) {
                $null = $cueSpeakerIds.Add([int]$dcPre.speaker)
            }
        }
    }

    # 预解析 actor_beats 可见性三态（full | partial | absent），并对 absent 做说话人/正文交叉核对（防自声明逃生口）
    $coveredActorIds  = @{}
    $fullFaceActorIds = @{}
    $partialActorIds  = @{}
    $absentActorIds   = @{}
    $nonFaceActorIds  = @{}
    if ($sg.PSObject.Properties['actor_beats'] -and $sg.actor_beats) {
        foreach ($abPre in @($sg.actor_beats)) {
            $abSidPre = [int]$abPre.subject
            $coveredActorIds[$abSidPre] = $true
            $visState = 'full'
            if ($abPre.PSObject.Properties['on_screen'] -and $null -ne $abPre.on_screen -and -not [string]::IsNullOrWhiteSpace([string]$abPre.on_screen)) {
                $visState = ([string]$abPre.on_screen).Trim().ToLowerInvariant()
                if ($visState -notin @('full', 'partial', 'absent')) {
                    Add-Warn "第${idx}段 actor_beats[<Subject $abSidPre>] 未知 on_screen='$visState'（仅支持 full|partial|absent），按 full 处理"
                    $visState = 'full'
                }
            }
            if ($visState -eq 'absent') {
                $absentConflict = @()
                if ($segSpeakerPre -eq $abSidPre -and $segLinePre) { $absentConflict += "speaker=$abSidPre 且含台词" }
                elseif ($segSpeakerPre -eq $abSidPre) { $absentConflict += "speaker=$abSidPre" }
                if ($cueSpeakerIds.Contains($abSidPre)) { $absentConflict += "dialogue_cues 含 speaker=$abSidPre" }
                if ($rawActionTxt -match "<Subject\s+$abSidPre>" -or $rawShotTxt -match "<Subject\s+$abSidPre>" -or $rawPromptTxt -match "<Subject\s+$abSidPre>") {
                    $absentConflict += "shot/action/prompt 正文点名 <Subject $abSidPre>"
                }
                if ($absentConflict.Count -gt 0) {
                    Add-Block ("L0 自声明矛盾阻断（第${idx}段）：<Subject $abSidPre> 声明 on_screen:`"absent`"，但本段存在冲突（$($absentConflict -join '；')）；画内仅手/背影请标 `"partial`"，露脸请补身份卡")
                    $fullFaceActorIds[$abSidPre] = $true
                } else {
                    $absentActorIds[$abSidPre] = $true
                    $nonFaceActorIds[$abSidPre] = $true
                }
            } elseif ($visState -eq 'partial') {
                $partialActorIds[$abSidPre] = $true
                $nonFaceActorIds[$abSidPre] = $true
            } else {
                $fullFaceActorIds[$abSidPre] = $true
            }
        }
    }

    # 逐段实际生效参考图 -> 全部先行规范化为真实相对路径（彻底消灭 ../、//、./ 字符串伪装）
    $hasSegRefOverride = ($sg.PSObject.Properties['ref_images'] -and $null -ne $sg.ref_images)
    $effSegRefs = @(if ($hasSegRefOverride) { $sg.ref_images } else { $refImages })
    $canonSegRefs = @()
    if ($hasSegRefOverride) {
        foreach ($srp in $effSegRefs) {
            $cSeg = Resolve-CanonicalRelativePath ([string]$srp) "第${idx}段 ref_images"
            $canonSegRefs += $(if ($null -ne $cSeg) { $cSeg } else { '' })
            if ($null -ne $cSeg -and -not (Test-PathExists $cSeg)) {
                $msg = "第${idx}段 ref_image 不存在: $srp"
                if ($IgnoreMissingPaths) { Add-Warn "[占位] $msg" } else { throw $msg }
            }
        }
    } else {
        $canonSegRefs = @($canonGlobalRefs)
    }

    # 判定是否存在全露脸出场角色（供 D9 & 缺卡检查统一复用）
    $hasActiveFullSubject = $false
    foreach ($sPre in $subjects) {
        $sidPre = [int]$sPre.id
        if ($nonFaceActorIds.ContainsKey($sidPre)) { continue }
        if (($segSpeakerPre -eq $sidPre) -or $fullFaceActorIds.ContainsKey($sidPre) -or ($rawActionTxt -match "<Subject\s+$sidPre>") -or ($rawPromptTxt -match "<Subject\s+$sidPre>")) {
            $hasActiveFullSubject = $true
            break
        }
    }

    # D9: 移除 WS/WIDE 免检；INSERT/INSERT_MACRO 仅在无全露脸角色时免检；空景无参考图启发式仅限 ref_images:[] 且无角色
    $isPureInsertNoFace = ($segSsPreUp -in @('INSERT', 'INSERT_MACRO')) -and (-not $hasActiveFullSubject)
    $isEmptySceneryNoRefs = ($effSegRefs.Count -eq 0) -and ($segSpeakerPre -eq 0) -and (-not $hasActiveFullSubject) -and ($coveredActorIds.Count -eq 0) -and (($rawShotTxt + ' ' + $rawActionTxt) -match '(?i)\b(empty|scenery|courtyard|sky|no\s+faces?|faceless|headless)\b|空镜|无脸')
    $segExplicitNoFace = $explicitNoFaceBool -or $isPureInsertNoFace -or $isEmptySceneryNoRefs
    $isMacroNoFaceSeg = $explicitNoFaceBool -and ($segSsPreUp -eq 'INSERT_MACRO')

    # ============ [预闸 X1 / X2：与段内 ref_images 数量无关的 fail-closed 判据，优先级高于所有既有身份闸] ============
    # 本段"实际露脸出场"的 subject：未被标 on_screen partial/absent，且（有 full beat / 是说话人 / 被 shot|action|prompt 点名）。
    # 完全没有 actor_beats 时无法证明角色不在画内 —— 按 fail-closed 计为出镜（X1「省略 ref_images」的典型形态正是如此）。
    $segOnFaceSubjIds = New-Object System.Collections.ArrayList
    foreach ($sX1 in $subjects) {
        $sidX1 = [int]$sX1.id
        if ($nonFaceActorIds.ContainsKey($sidX1)) { continue }
        $isOnFaceX1 = $false
        if ($coveredActorIds.Count -eq 0) { $isOnFaceX1 = $true }
        elseif ($fullFaceActorIds.ContainsKey($sidX1)) { $isOnFaceX1 = $true }
        elseif ($segSpeakerPre -eq $sidX1) { $isOnFaceX1 = $true }
        elseif (($rawShotTxt -match "<Subject\s+$sidX1>") -or ($rawActionTxt -match "<Subject\s+$sidX1>") -or ($rawPromptTxt -match "<Subject\s+$sidX1>")) { $isOnFaceX1 = $true }
        if ($isOnFaceX1) { $null = $segOnFaceSubjIds.Add($sidX1) }
    }
    $segOnFaceSubjTxt = (@($segOnFaceSubjIds) | ForEach-Object { "<Subject $_>" }) -join '、'
    $segUsableRefCount = @($canonSegRefs | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }).Count

    # X1（fail-open）：有角色出场就必须有身份卡 —— 不再依赖"段级显式写 ref_images: []"才拦
    if ($segOnFaceSubjIds.Count -gt 0 -and -not $segExplicitNoFace -and $segUsableRefCount -eq 0) {
        Add-Block ("L0 角色身份卡缺失阻断（X1，第${idx}段）：本段有角色出场（$segOnFaceSubjTxt）但整段没有任何可用身份参考卡——顶层 ref_images 与段级 ref_images 都没写、是空数组，或写进来的卡全被路径边界/白名单闸判为不可用（当前有效卡 0 张）；模型没有身份锚点只能随机换脸。请补对应角色的已登记身份卡（写进 ref_images，并让 subject.picture / desc 里的 <Picture N> 指向它）；若本段确实无人出镜，请改成真正的空镜：shot_size=`"INSERT`" 或 `"INSERT_MACRO`" + `"no_face`": true + 只给场景图")
    }

    # X2（fail-open）：no_face:true 与"角色实际在画面中"矛盾 —— 堵掉拿 no_face 当免检牌
    if ($explicitNoFaceBool) {
        $nfFullConflicts = New-Object System.Collections.ArrayList
        $nfHardConflicts = New-Object System.Collections.ArrayList
        $nfHasDialogue = (($segSpeakerPre -gt 0) -and (-not [string]::IsNullOrWhiteSpace($segLinePre))) -or ($cueSpeakerIds.Count -gt 0)
        foreach ($sX2 in $subjects) {
            $sidX2 = [int]$sX2.id
            if ($nonFaceActorIds.ContainsKey($sidX2)) { continue }   # 已声明 partial/absent：画外音、只出手/背影，合法
            if ($fullFaceActorIds.ContainsKey($sidX2)) { $null = $nfFullConflicts.Add("<Subject $sidX2> 在 actor_beats 里是 full（或没写 on_screen 按 full 计）") }
            if ($segSpeakerPre -eq $sidX2 -and -not [string]::IsNullOrWhiteSpace($segLinePre)) { $null = $nfHardConflicts.Add("<Subject $sidX2> 有台词（speaker=$sidX2）") }
            if (($rawShotTxt -match "<Subject\s+$sidX2>") -or ($rawActionTxt -match "<Subject\s+$sidX2>") -or ($rawPromptTxt -match "<Subject\s+$sidX2>")) { $null = $nfHardConflicts.Add("shot/action/prompt 正文点名 <Subject $sidX2>") }
        }
        if (($nfFullConflicts.Count + $nfHardConflicts.Count) -gt 0) {
            $nfTxt = ((@($nfFullConflicts) + @($nfHardConflicts)) | Where-Object { $_ }) -join '；'
            # 合法空镜豁免：INSERT/INSERT_MACRO + 无台词 + 正文不点名 + refs 里没有任何角色身份卡（纯场景图）
            $segRefIdCardCount = 0
            foreach ($ccX2 in $canonSegRefs) {
                if ((-not [string]::IsNullOrWhiteSpace([string]$ccX2)) -and (Get-PathCharacterFamily ([string]$ccX2))) { $segRefIdCardCount++ }
            }
            $emptyMirrorExempt = ($segSsPreUp -in @('INSERT', 'INSERT_MACRO')) -and (-not $nfHasDialogue) -and ($nfHardConflicts.Count -eq 0) -and ($segRefIdCardCount -eq 0)
            if ($emptyMirrorExempt) {
                Add-Warn "第${idx}段声明 no_face:true，但 actor_beats 里仍写了 full 角色调度（$nfTxt）；本段是 INSERT/INSERT_MACRO 空镜、无台词、refs 只有场景图，按合法空镜放行——若不是空镜请把这些 beat 改标 on_screen:`"partial`" 或删掉 `"no_face`""
            } else {
                Add-Block ("L0 无脸自相矛盾阻断（X2，第${idx}段）：声明 `"no_face`": true，但该角色实际在画面中 —— $nfTxt。no_face 不是免检牌：真的露脸就删掉 no_face 并补身份卡；只出手/背影请把该 subject 的 actor_beats[].on_screen 标 `"partial`"；纯画外音请标 `"absent`"")
            }
        }
    }

    # 首帧 / 尾帧规范化真实路径、存在性、画幅 + D10 禁卡/来源白名单门禁
    $ff = ''
    $ffCanon = $null
    $ffKind = if ($sg.PSObject.Properties['first_frame_kind'] -and $sg.first_frame_kind) { ([string]$sg.first_frame_kind).Trim().ToLowerInvariant() } else { '' }
    if ($sg.PSObject.Properties['first_frame'] -and $sg.first_frame) { $ff = [string]$sg.first_frame }
    if ($ff -and -not $isCut) { Add-Warn "第${idx}段不是 cut 段，first_frame 会被管线忽略（first_frame 只在 cut 段生效）" }
    if ($isCut -and -not $ff) { Add-Warn "第${idx}段是切点但没有 first_frame，画质与人物一致性会靠 <Picture 1> 硬扛" }
    if ($ff) {
        $ffCanon = Test-FrameAnchorCompliance $ff "第${idx}段 first_frame" $ffKind $isMacroNoFaceSeg
        if ($ffCanon) {
            if (-not (Test-PathExists $ffCanon)) {
                $msg = "第${idx}段 first_frame 不存在: $ff"
                if ($IgnoreMissingPaths) { Add-Warn "[占位] $msg" } else { throw $msg }
            } elseif ($isCut) {
                Test-ImageAspectCompliance $ffCanon ([int]$P.width) ([int]$P.height) "第${idx}段 first_frame"
            }
        }
    }

    $lf = ''
    $lfCanon = $null
    $lfKind = if ($sg.PSObject.Properties['last_frame_kind'] -and $sg.last_frame_kind) { ([string]$sg.last_frame_kind).Trim().ToLowerInvariant() } else { '' }
    if ($sg.PSObject.Properties['last_frame'] -and $sg.last_frame) {
        $lf = [string]$sg.last_frame
        $lfCanon = Test-FrameAnchorCompliance $lf "第${idx}段 last_frame" $lfKind $isMacroNoFaceSeg
        if ($lfCanon) {
            if (-not (Test-PathExists $lfCanon)) {
                $msg = "第${idx}段 last_frame 不存在: $lf"
                if ($IgnoreMissingPaths) { Add-Warn "[占位] $msg" } else { throw $msg }
            } else {
                Test-ImageAspectCompliance $lfCanon ([int]$P.width) ([int]$P.height) "第${idx}段 last_frame"
            }
        }
    }

    # 预计算全局 <Picture G> -> 段内 <Picture S> 精确映射（全部基于规范化真实路径 + 注册表族别）
    $globalToSegPic = @{}
    if ($hasSegRefOverride -and $canonSegRefs.Count -gt 0) {
        for ($gi = 0; $gi -lt $canonGlobalRefs.Count; $gi++) {
            $gPath = ([string]$canonGlobalRefs[$gi]).ToLowerInvariant()
            if (-not $gPath) { continue }
            $matchedIdx = 0
            for ($si2 = 0; $si2 -lt $canonSegRefs.Count; $si2++) {
                if (([string]$canonSegRefs[$si2]).ToLowerInvariant() -eq $gPath) {
                    $matchedIdx = $si2 + 1; break
                }
            }
            if ($matchedIdx -eq 0) {
                $gFam = Get-PathCharacterFamily $gPath
                if ($gFam) {
                    for ($si2 = 0; $si2 -lt $canonSegRefs.Count; $si2++) {
                        $sFam = Get-PathCharacterFamily ([string]$canonSegRefs[$si2])
                        if ($sFam -and $sFam -eq $gFam) {
                            $matchedIdx = $si2 + 1; break
                        }
                    }
                }
            }
            if ($matchedIdx -gt 0) { $globalToSegPic[$gi + 1] = $matchedIdx }
        }
    }

    # 计算本段真正被角色占用的段内身份槽位（按主身份槽重映射，避免 [女卡, 服装卡] 与全局男主槽 2 撞号）
    $segMappedSubjSlots = New-Object System.Collections.Generic.HashSet[int]
    foreach ($sSlotObj in $subjects) {
        $gSlot = 0
        if ($sSlotObj.PSObject.Properties['picture'] -and [int]$sSlotObj.picture -gt 0) {
            $gSlot = [int]$sSlotObj.picture
        } else {
            $mFirstPic = [regex]::Match([string]$sSlotObj.desc, '<Picture\s+(\d+)>', 'IgnoreCase')
            if ($mFirstPic.Success) { $gSlot = [int]$mFirstPic.Groups[1].Value }
        }
        if ($gSlot -gt 0) {
            if ($hasSegRefOverride) {
                if ($globalToSegPic.ContainsKey($gSlot)) { $null = $segMappedSubjSlots.Add([int]$globalToSegPic[$gSlot]) }
            } else {
                $null = $segMappedSubjSlots.Add($gSlot)
            }
        }
    }

    # L0 身份参考显式登记白名单硬闸（严格作用于规范化真实路径；含 no_face 段也必须过白名单）
    $wardrobeRefPattern = '(?i)(^|/)wardrobe/|(^|/)(nwd|fwd)[-_]'
    $hardBadRefPattern  = '(?i)(^|/)anatomy-ref/|(^|/)(macro|pose)[-_]'
    $sceneRefPattern    = '(?i)^(assets/scenes|assets/examples/scenes)/|(^|/)scene[-_]'
    $bannedPatterns     = @($cfg.BannedIdentityPatterns)

    if ($canonSegRefs.Count -gt 0) {
        if ($segExplicitNoFace) {
            # Step 5: 无脸段同样必须过黑名单 + 正向白名单（仅允许规范化 assets/scenes/ 或已显式登记的身份卡）
            for ($ri = 0; $ri -lt $canonSegRefs.Count; $ri++) {
                $rNfCanon = [string]$canonSegRefs[$ri]
                if (-not $rNfCanon) { continue }
                if ($rNfCanon -match $hardBadRefPattern -or $rNfCanon -match $wardrobeRefPattern) {
                    Add-Block ("L0 无脸段禁卡阻断（第${idx}段）：即使声明 no_face，也禁止将服装/解剖/姿势图（$rNfCanon）喂入 ref_images")
                    continue
                }
                $hitNfBan = $false
                foreach ($bp in $bannedPatterns) {
                    if ($bp -and ($rNfCanon -match $bp)) { $hitNfBan = $true; break }
                }
                if ($hitNfBan) {
                    Add-Block ("L0 无脸段禁卡阻断（第${idx}段）：$rNfCanon 命中禁用卡黑名单，禁止借 no_face 绕过渲染")
                    continue
                }
                $isNfScene = ($rNfCanon -match '(?i)^(assets/scenes|assets/examples/scenes)/')
                $isNfRegistered = $script:ApprovedFileSet.Contains($rNfCanon.ToLowerInvariant())
                $isNfPlaceholder = $IgnoreMissingPaths -and (-not (Test-PathExists $rNfCanon))
                if (-not ($isNfScene -or $isNfRegistered -or $isNfPlaceholder)) {
                    Add-Block ("L0 无脸段白名单阻断（第${idx}段）：$rNfCanon 既非 assets/scenes/ 场景图，也未在 characters.registry 登记为已验收直投卡（禁止借 no_face 喂入母锚/未登记卡）")
                }
            }
        } else {
            $approvedIdCount = 0
            $distinctIdFamilies = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            $wardrobeRefs = @()
            $sceneRefs    = @()
            $unapprovedRefs = @()
            for ($ri = 0; $ri -lt $canonSegRefs.Count; $ri++) {
                $rCanon = [string]$canonSegRefs[$ri]
                if (-not $rCanon) { continue }
                if ($rCanon -match $hardBadRefPattern) {
                    Add-Block ("L0 身份参考白名单阻断（第${idx}段）：禁止将解剖/姿势图（$rCanon）放入 ref_images 当身份源！请改用已登记角色身份卡")
                } elseif ($rCanon -match $wardrobeRefPattern) {
                    $wardrobeRefs += [pscustomobject]@{ idx1 = ($ri + 1); path = $rCanon }
                } elseif ($rCanon -match $sceneRefPattern) {
                    $sceneRefs += [pscustomobject]@{ idx1 = ($ri + 1); path = $rCanon }
                } else {
                    $hitBanned = $false
                    foreach ($bp in $bannedPatterns) {
                        if ($bp -and ($rCanon -match $bp)) { $hitBanned = $true; break }
                    }
                    if ($hitBanned) {
                        $unapprovedRefs += $rCanon
                    } else {
                        $isSyntheticPlaceholder = $IgnoreMissingPaths -and (-not (Test-PathExists $rCanon))
                        $isApproved = $isSyntheticPlaceholder -or $script:ApprovedFileSet.Contains($rCanon.ToLowerInvariant())
                        if ($isApproved) {
                            $approvedIdCount++
                            $cf = Get-PathCharacterFamily $rCanon
                            $famKey = if ($cf) { $cf } else { "placeholder_$ri" }
                            $null = $distinctIdFamilies.Add($famKey)
                        } else {
                            $unapprovedRefs += $rCanon
                        }
                    }
                }
            }
            foreach ($ur in $unapprovedRefs) {
                Add-Block ("L0 身份参考白名单阻断（第${idx}段）：真实路径 $ur 未在 characters.registry 显式登记为已验收直投身份卡（禁止未登记卡/旧人卡/直视母锚/未登记改名卡）；登记清单见 workbench.config.json characters.registry")
            }
            foreach ($wrInfo in $wardrobeRefs) {
                if ($approvedIdCount -eq 0 -or $segMappedSubjSlots.Contains([int]$wrInfo.idx1)) {
                    Add-Block ("L0 身份参考白名单阻断（第${idx}段）：禁止将服装卡（$($wrInfo.path)）绑为角色身份槽（<Picture $($wrInfo.idx1)>）或脱离已验收角色卡单独喂入！")
                } else {
                    Add-Warn "服装卡并列参考提示（WARN，第${idx}段）：$($wrInfo.path) 与已验收角色卡并列出现（未绑角色身份槽），不阻断，但请确认不会反向覆盖本段服装描述"
                }
            }
            foreach ($srInfo in $sceneRefs) {
                if ($approvedIdCount -eq 0 -or $segMappedSubjSlots.Contains([int]$srInfo.idx1)) {
                    Add-Block ("L0 身份参考白名单阻断（第${idx}段）：禁止将场景/首帧图（$($srInfo.path)）绑为角色身份源（<Picture $($srInfo.idx1)>）或脱离角色卡单独喂入；空镜请设 `"no_face`": true 或 shot_size=`"INSERT`"")
                }
            }
            # Step 4 / X3: 双人镜 two-shot 数量校验按「实际出场的全露脸角色数」算，on_screen:"partial" 不再整体免除
            # （旧写法 `$partialActorIds.Count -eq 0` 会让"标一个 partial"把整段校验免掉；two-shot 本身就是双人同框，两张脸都在画面里）
            if ($segAngPreLow -eq 'two-shot') {
                $twoShotNeedCards = [Math]::Max(2, [int]$segOnFaceSubjIds.Count)
                if ($distinctIdFamilies.Count -lt $twoShotNeedCards) {
                    $tsFullTxt = if ($segOnFaceSubjIds.Count -gt 0) { (@($segOnFaceSubjIds) | ForEach-Object { "<Subject $_>" }) -join '、' } else { '（本段无全露脸角色）' }
                    Add-Block ("L0 双人镜身份卡数量不足阻断（X3，第${idx}段）：angle='two-shot' 是双人同框，至少需要 $twoShotNeedCards 个不同角色的已登记身份卡（按实际出场角色数校验：本段全露脸角色 $tsFullTxt，当前有效卡 $($distinctIdFamilies.Count) 个）；on_screen:`"partial`" 不再整体免除双人镜校验——它只能说明该角色本段不是主体取景，说明不了「两人同框时他的脸也在画面里」；请补齐另一方角色卡，或把本段改成单人景别（CU/MS/OTS/3q-l/3q-r）并把另一方标 `"partial`"")
                }
            }
        }
    }

    # P0 #3: 禁止对带脸段使用 ref_images: [] 静默删空身份标签（无论是否手写 prompt）
    if ($hasSegRefOverride -and $effSegRefs.Count -eq 0 -and -not $segExplicitNoFace) {
        Add-Block ("L0 身份标签禁止静默删除（第${idx}段）：本段设 ref_images: [] 但非显式无脸空镜（未设布尔 no_face:true 且非无角色 INSERT）；清空参考卡会导致模型随机换脸，请补角色身份卡或明确标 `"no_face`": true")
    }

    # 直接给了成品 prompt 就原样使用（但前置身份/首帧/no_face/缺卡/族别绑定门禁已强制执行）
    $composed = ''
    if ($rawPromptTxt) {
        if (-not $segExplicitNoFace -and $canonSegRefs.Count -gt 0) {
            foreach ($sChkP in $subjects) {
                $sidP = [int]$sChkP.id
                if ($nonFaceActorIds.ContainsKey($sidP)) { continue }
                $isActiveP = ($segSpeakerPre -eq $sidP) -or $fullFaceActorIds.ContainsKey($sidP) -or ($rawPromptTxt -match "<Subject\s+$sidP>")
                if ($isActiveP) {
                    $gSlotP = if ($sChkP.PSObject.Properties['picture'] -and [int]$sChkP.picture -gt 0) { [int]$sChkP.picture } else { 0 }
                    $segSlotP = 0
                    if ($gSlotP -gt 0) {
                        if ($hasSegRefOverride) { if ($globalToSegPic.ContainsKey($gSlotP)) { $segSlotP = [int]$globalToSegPic[$gSlotP] } }
                        elseif ($gSlotP -le $canonSegRefs.Count) { $segSlotP = $gSlotP }
                    }
                    if ($segSlotP -le 0) {
                        Add-Block ("L0 角色身份卡缺失阻断（第${idx}段 prompt 模式）：<Subject $sidP> 在本段出场但未匹配到有效身份参考卡；请补齐对应角色卡，若本段仅手/背影请标 on_screen:`"partial`"，不出脸请设 `"no_face`": true")
                    } else {
                        $subjFamP = Get-SubjectCharacterFamily $sChkP $canonGlobalRefs ([int]$segOnFaceSubjIds.Count) "第${idx}段 prompt 模式"
                        $cPathP = [string]$canonSegRefs[$segSlotP - 1]
                        $cFamP = Get-PathCharacterFamily $cPathP
                        $isPhP = $IgnoreMissingPaths -and (-not (Test-PathExists $cPathP))
                        if ($subjFamP -and -not (Test-FamilyMatch $subjFamP $cFamP $isPhP)) {
                            Add-Block ("L0 角色与身份卡族别不匹配阻断（第${idx}段 prompt 模式）：<Subject $sidP> 期望族别 '$subjFamP'，但 <Picture $segSlotP> ($cPathP) 属于 '$cFamP'！禁止互换或错绑角色卡")
                        }
                    }
                }
            }
        }
        $composed = $rawPromptTxt
    }
    else {
        # 组装镜头语言：结构化字段 (shot_size / angle / eyeline) + 自由描述 shot
        $shotBits = New-Object System.Collections.ArrayList
        if ($sg.PSObject.Properties['shot_size'] -and $sg.shot_size) {
            $ssKey = ([string]$sg.shot_size).ToUpperInvariant()
            if ($ShotSizeMap.ContainsKey($ssKey)) { $null = $shotBits.Add($ShotSizeMap[$ssKey]) }
            else { Add-Warn "第${idx}段未知 shot_size='$ssKey'（支持 ECU/CU/MCU/MS/WS/INSERT/INSERT_MACRO）" }
        }
        if ($sg.PSObject.Properties['angle'] -and $sg.angle) {
            $angKey = ([string]$sg.angle).ToLowerInvariant()
            if ($AngleMap.ContainsKey($angKey)) { $null = $shotBits.Add($AngleMap[$angKey]) }
            else { Add-Warn "第${idx}段未知 angle='$angKey'（支持 eye/ots-l/ots-r/low/high/profile-l/profile-r/3q-l/3q-r/two-shot）" }
        }
        if ($sg.PSObject.Properties['eyeline'] -and $sg.eyeline) {
            $elKey = ([string]$sg.eyeline).ToLowerInvariant()
            if ($elKey -eq 'direct-camera') { $directCamCount++ }
            if ($EyelineMap.ContainsKey($elKey)) { $null = $shotBits.Add($EyelineMap[$elKey]) }
            else { Add-Warn "第${idx}段未知 eyeline='$elKey'" }
        }
        $isOffCamShot = ($sg.PSObject.Properties['angle'] -and ([string]$sg.angle -match 'profile|3q|ots|two-shot|side')) -or ($sg.PSObject.Properties['eyeline'] -and ([string]$sg.eyeline -match 'left-to-right|right-to-left'))
        if ($isOffCamShot -and $effSegRefs.Count -gt 0) {
            # 逐文件分类（统一命名规范：离镜侧颜含 side/profile/3q-left/3q-right；正脸含 front/tight-face/clothed-card/standard-card/livingroom-card/card-f*）
            $frontCardNames = @()
            $sideCardNames  = @()
            foreach ($rfp in $effSegRefs) {
                $bn = [IO.Path]::GetFileName([string]$rfp).ToLowerInvariant()
                $isSideFile = ($bn -match '(^|[-_])(side|profile)([-_.]|$)|3q[-_](left|right)') -and ($bn -notmatch '(^|[-_])front([-_.]|$)')
                $isFrontFile = (-not $isSideFile) -and ($bn -match '(^|[-_])(front|tight-face|clothed-card|standard-card|livingroom-card)([-_.]|$)|^card-f\d+|front-ref|front-3q-v2')
                if ($isSideFile) { $sideCardNames += $bn }
                if ($isFrontFile) { $frontCardNames += $bn }
            }
            if ($frontCardNames.Count -gt 0 -and $sideCardNames.Count -eq 0) {
                Add-Warn "看镜头传染防呆：第${idx}段为侧颜/对戏，但参考图含正脸直视卡（$($frontCardNames -join ', ')）且无离镜侧颜卡，易导致全员看镜头；请在该段独立配置 ref_images 使用离镜侧颜卡"
            }
        }
        if ($sg.PSObject.Properties['shot'] -and $sg.shot) { $null = $shotBits.Add([string]$sg.shot) }
        if ($sg.PSObject.Properties['depth_layers'] -and $sg.depth_layers) { $null = $shotBits.Add([string]$sg.depth_layers) }
        $shot = if ($shotBits.Count -gt 0) { ($shotBits -join ', ') } else { 'medium close-up shot' }

        # 画面丰富度防呆提示（避免素白墙单调构图）
        if ($shot -match 'plain\s+(pale|white)\s+wall' -and $shot -notmatch 'curtain|lamp|bokeh|sofa|plant|table|rim light|foreground|shadow') {
            Add-Warn "第${idx}段画面偏单调（仅写素白墙）：建议补 depth_layers（前景虚化+主体轮廓光+中远景氛围灯/沙发/窗帘景深）"
        }

        # 结构化双人独立表演字段 actor_beats（彻底防止非说话方呆盯镜头或漏微表情；on_screen=partial/absent 不催 gaze/micro_expression）
        $actorBeatTexts = New-Object System.Collections.ArrayList
        if ($sg.PSObject.Properties['actor_beats'] -and $sg.actor_beats) {
            foreach ($ab in @($sg.actor_beats)) {
                $abSid = [int]$ab.subject
                $isNonFaceBeat = $nonFaceActorIds.ContainsKey($abSid)
                $abParts = New-Object System.Collections.ArrayList
                if ($ab.PSObject.Properties['body_action'] -and $ab.body_action) { $null = $abParts.Add([string]$ab.body_action) }
                if ($ab.PSObject.Properties['gaze'] -and $ab.gaze) { $null = $abParts.Add("gaze: $($ab.gaze)") }
                elseif (-not $isNonFaceBeat) { Add-Warn "第${idx}段 actor_beats[<Subject $abSid>] 缺少 gaze（视线落点），极易呆盯镜头！" }
                if ($ab.PSObject.Properties['micro_expression'] -and $ab.micro_expression) { $null = $abParts.Add("expression: $($ab.micro_expression)") }
                elseif (-not $isNonFaceBeat) { Add-Warn "第${idx}段 actor_beats[<Subject $abSid>] 缺少 micro_expression（微表情调度）！" }
                if ($abParts.Count -gt 0) {
                    $null = $actorBeatTexts.Add("<Subject $abSid>: " + ($abParts -join '; ') + '.')
                }
            }
        }

        $action = ''
        if ($sg.PSObject.Properties['action']) { $action = [string]$sg.action }
        if ([string]::IsNullOrWhiteSpace($action) -and $actorBeatTexts.Count -gt 0) {
            $action = ($actorBeatTexts -join ' ')
        }
        elseif ($actorBeatTexts.Count -gt 0) {
            $action = "$action " + ($actorBeatTexts -join ' ')
        }
        if ([string]::IsNullOrWhiteSpace($action)) { throw "第${idx}段缺 action 或 actor_beats（英文动作与表演描述）" }

        # G1 L0 硬阻断：非 POV 段禁止在正文写正向「to the lens / at the camera / into the camera / toward the camera」
        $g1Parts = New-Object System.Collections.ArrayList
        if ($sg.PSObject.Properties['shot'] -and $sg.shot) { $null = $g1Parts.Add([string]$sg.shot) }
        if ($sg.PSObject.Properties['action'] -and $sg.action) { $null = $g1Parts.Add([string]$sg.action) }
        if ($sg.PSObject.Properties['depth_layers'] -and $sg.depth_layers) { $null = $g1Parts.Add([string]$sg.depth_layers) }
        if ($sg.PSObject.Properties['actor_beats'] -and $sg.actor_beats) {
            foreach ($abChk in @($sg.actor_beats)) {
                if ($abChk.PSObject.Properties['gaze'] -and $abChk.gaze) { $null = $g1Parts.Add([string]$abChk.gaze) }
                if ($abChk.PSObject.Properties['body_action'] -and $abChk.body_action) { $null = $g1Parts.Add([string]$abChk.body_action) }
            }
        }
        $g1RawTxt = ($g1Parts -join ' ')
        # 先检测否定式镜头词（坑3：H3 为 cfg=1 蒸馏模型，不篡改用户 prompt，但明确 WARN 提示新分镜改肯定式落点 B0-3）
        $g1NegPattern = '(?i)\b(?:never|not|no|avoid(?:ing)?|without|refus\w*|don''t|do\s+not|neither\b[^.]{0,25})\s+(?:[\w''-]+\s+){0,4}(?:to\s+the\s+lens|into\s+the\s+lens|at\s+the\s+lens|on\s+the\s+lens|at\s+the\s+camera|into\s+the\s+camera|toward\s+the\s+camera|found\s+the\s+lens)\b'
        if ($g1RawTxt -match $g1NegPattern) {
            $negLensWarnSegs += $idx
        }
        # 剔除显式否定子句后再查正向看镜头词，避免误杀旧模板
        $g1CleanTxt = [regex]::Replace($g1RawTxt, $g1NegPattern, ' ')
        $g1Match = [regex]::Match($g1CleanTxt, '(?i)\b(to\s+the\s+lens|into\s+the\s+lens|at\s+the\s+lens|at\s+the\s+camera|into\s+the\s+camera|toward\s+the\s+camera|found\s+the\s+lens)\b')
        if ($g1Match.Success) {
            $segElLow = if ($sg.PSObject.Properties['eyeline'] -and $sg.eyeline) { ([string]$sg.eyeline).ToLowerInvariant() } else { '' }
            $povScopeTxt = $g1RawTxt + ' ' + $look
            $hasPovDecl = ($povScopeTxt -match '(?i)(camera\s+is\s+(his|her|their)\s+(eyes|face)|looking\s+at\s+(his|her)\s+face,?\s*which\s+is\s+where\s+the\s+camera\s+is|first[- ]person\s+pov|\bpov\b|镜头就是(他|她)的(眼睛|脸))')
            if (-not ($segElLow -eq 'direct-camera' -and $hasPovDecl)) {
                Add-Block ("L0 看镜头自相矛盾阻断（G1，第${idx}段）：非 POV 段正文命中正向看镜头词「$($g1Match.Value)」（eyeline='$segElLow'）；如确为 POV 请设 eyeline='direct-camera' 并显式声明 'the camera is his/her eyes'，否则请删除看镜头表述改为具体人物/物体落点")
            }
        }

        # 双人同框防呆校验：凡 two-shot 或同时出现 <Subject 1>/<Subject 2> 时，强制检查双人是否都有独立表演调度
        $isTwoShot = (($sg.PSObject.Properties['angle'] -and ([string]$sg.angle).ToLowerInvariant() -eq 'two-shot') -or ($action -match '<Subject 1>' -and $action -match '<Subject 2>'))
        if ($isTwoShot -and $subjects.Count -ge 2) {
            if ($coveredActorIds.Count -lt 2) {
                Add-Warn "双人表演防呆：第${idx}段为双人同框，建议用 actor_beats 分别写明两位主角的 gaze（绝不呆看镜头）、micro_expression 与 body_action"
            }
        }

        $speaker = 0
        if ($sg.PSObject.Properties['speaker']) { $speaker = [int]$sg.speaker }
        $line = ''
        if ($sg.PSObject.Properties['line']) { $line = [string]$sg.line }

        # 男主神态锁脸防呆：避免 smile/grin/clear lip movement 过度拉扯脸部肌肉破坏 v2 原神态
        $maleIds = @($subjects | Where-Object { ([string]$_.desc) -match '(?i)\b(man|male|boy)\b' } | ForEach-Object { [int]$_.id })
        $isMaleFocused = ($maleIds -contains $speaker) -or ($isTwoShot -and $maleIds.Count -gt 0)
        if ($isMaleFocused -and $action -match '(?i)\b(wide grin|broad smile|big smile|laughing|clear natural lip movement|half-smile)\b' -and $action -notmatch '(?i)(no|zero) wide grin') {
            Add-Warn "男主锁脸防呆：第${idx}段含易拉扯脸肌词（smile/grin/clear lip），易导致男主失去原脸神态；建议改用克制微表情 + 'no wide grin, minimal facial muscle movement'"
        }

        # Breeze 标点防呆：禁止省略号导致卡字怪停顿
        if ($line -match '……|\.\.\.') {
            Add-Warn "第${idx}段 line 含省略号（……/...），Breeze 易出现异常卡字停顿，请改用正常中文逗号或句号"
        }
        $cueTexts = New-Object System.Collections.ArrayList
        $cueHasOffscreenHint = $false
        if ($sg.PSObject.Properties['dialogue_cues'] -and $sg.dialogue_cues) {
            foreach ($dc in @($sg.dialogue_cues)) {
                $dcTxt = ''
                if ($dc.PSObject.Properties['text'] -and $dc.text) { $dcTxt = [string]$dc.text }
                elseif ($dc.PSObject.Properties['line'] -and $dc.line) { $dcTxt = [string]$dc.line }
                if ($dcTxt -match '……|\.\.\.') {
                    Add-Warn "第${idx}段 dialogue_cues 含省略号（……/...），请改用正常中文标点"
                }
                if (-not [string]::IsNullOrWhiteSpace($dcTxt)) {
                    $null = $cueTexts.Add($dcTxt.Trim())
                }
                if ($dc.PSObject.Properties['tier'] -and ![string]::IsNullOrWhiteSpace([string]$dc.tier)) {
                    $tierLow = ([string]$dc.tier).Trim().ToLowerInvariant()
                    if ($tierLow -notin @('calm', 'dialogue', 'climax_a', 'climax_b', 'climax')) {
                        Add-Warn "第${idx}段 dialogue_cues 未知 tier='$($dc.tier)'（支持 calm / dialogue / climax_a / climax_b）"
                    }
                }
                if ($dc.PSObject.Properties['instruction'] -and ([string]$dc.instruction) -match '画外|voiceover|off-?screen') {
                    $cueHasOffscreenHint = $true
                }
            }
        }
        # R20 硬门禁：同段 line 与 dialogue_cues[].text 逐字符一致校验（支持双人多条 cue 拼接；放行 INSERT/画外音场景）
        if ($cueTexts.Count -gt 0) {
            $lineNorm = ($line -replace '\s+', '')
            $cuesNorm = (($cueTexts -join '') -replace '\s+', '')
            if (-not [string]::IsNullOrWhiteSpace($lineNorm)) {
                if ($lineNorm -ne $cuesNorm) {
                    Add-Block ("L0 台词一致性阻断（R20，第${idx}段）：line='$line' 与 dialogue_cues[].text 拼接='$($cueTexts -join '')' 不一致！口型与配音/字幕将错位")
                }
            } else {
                $ssCheck = if ($sg.PSObject.Properties['shot_size'] -and $sg.shot_size) { ([string]$sg.shot_size).ToUpperInvariant() } else { '' }
                $isOffscreenShot = ($ssCheck -in @('INSERT', 'INSERT_MACRO', 'WS', 'ECU')) -or $cueHasOffscreenHint -or ($shot -match '(?i)off-?screen|voiceover|画外')
                if (-not $isOffscreenShot) {
                    Add-Warn "R20 台词提示（第${idx}段）：speaker=0 且 line 为空，但 dialogue_cues 含台词（'$($cueTexts -join ' / ')'）；若非画外音/无脸镜头，请补齐 speaker 与 line 防止口型错位"
                }
            }
        }

        $delivery = 'calm and natural'
        if ($sg.PSObject.Properties['delivery'] -and $sg.delivery) { $delivery = [string]$sg.delivery }

        # 运镜优先取结构化 camera_move，其次 camera，默认 locked-off（严控推镜滥用）
        $camera = $DefaultCamera
        $camMoveName = 'locked-off'
        if ($sg.PSObject.Properties['camera_move'] -and $sg.camera_move) {
            $camMoveName = ([string]$sg.camera_move).ToLowerInvariant()
            if ($CameraMoveMap.ContainsKey($camMoveName)) { $camera = $CameraMoveMap[$camMoveName] }
            else { Add-Warn "第${idx}段未知 camera_move='$camMoveName'，已回退 locked-off" }
        }
        elseif ($sg.PSObject.Properties['camera'] -and $sg.camera) {
            $camera = [string]$sg.camera
            $camMoveName = $camera.ToLowerInvariant()
        }
        if ($camMoveName -match 'push|pull|dolly|zoom|pan|tilt|track|orbit|crane|glide') {
            $motionShotCount++
        } elseif ($camMoveName -match 'handheld') {
            $handheldShotCount++
        }

        $sound = ''
        if ($sg.PSObject.Properties['sound']) { $sound = [string]$sg.sound }
        if ([string]::IsNullOrWhiteSpace($sound)) {
            $sound = if ($audioMode -in @('tts_external', 'breeze_lipsync', 'ambient_bed', 'mute')) { 'Very soft faint natural foley only, near-silent interior.' } else { 'Natural soft foley only, minimal background noise.' }
        }
        if ($sound -match 'room tone' -and $audioMode -eq 'h3_native') {
            Add-Warn "第${idx}段 sound 含 'room tone' 且未开 tts_external：H3 会把持续哗哗底噪烤进音轨，建议设 audio_mode='breeze_lipsync' 并用 Mix-DialogueAudio.ps1 配本地 Breeze 台词"
        }

        $music = 'None.'
        if ($sg.PSObject.Properties['music'] -and $sg.music) { $music = [string]$sg.music }

        $extra = ''
        if ($sg.PSObject.Properties['extra'] -and $sg.extra) { $extra = [string]$sg.extra }

        # ---- 台词校验（支持中文 / 英文 / auto 多语种 + breeze_lipsync / tts_external / h3_native）
        $speech = ''
        $langMode = if ($sb.PSObject.Properties['language'] -and $sb.language) { ([string]$sb.language).ToLowerInvariant() } else { $cfg.DefaultLanguage.ToLowerInvariant() }
        if ($speaker -gt 0) {
            if (-not $subjById.ContainsKey($speaker)) { throw "第${idx}段 speaker=$speaker 不存在于 subjects" }
            $sj = $subjById[$speaker]
            $aIdx = 0; if ($sj.PSObject.Properties['audio']) { $aIdx = [int]$sj.audio }
            if ([string]::IsNullOrWhiteSpace($line)) { throw "第${idx}段 speaker=$speaker 但没写 line" }
            if ($audioMode -eq 'h3_native' -and $aIdx -le 0) { throw "第${idx}段有台词，但 subjects[$speaker] 没绑定 audio 索引（配 ref_audios 后填 audio: N，或改 audio_mode='breeze_lipsync'）" }
            if ($line -match '[\u201c\u201d"]') { throw "第${idx}段台词里不要带任何引号（<d> 标签内不加引号）" }
            if ($line -match "`n") { throw "第${idx}段台词不能换行" }
            $cjk = Get-CjkCount $line
            $segLenNow = if ($sg.PSObject.Properties['length'] -and [int]$sg.length -gt 0) { [int]$sg.length } else { $length }
            $isChineseLine = ($cjk -gt 0) -or ($langMode -eq 'zh')
            if ($isChineseLine) {
                $maxCjk = if ($segLenNow -ge 200) { 38 } else { 18 }
                if ($cjk -eq 0 -and $langMode -eq 'zh') { Add-Warn "第${idx}段声明为中文剧本但台词未含汉字（如写英文请设 language='en' 或 'auto'）" }
                elseif ($cjk -lt 4) { Add-Warn "第${idx}段台词只有 $cjk 个汉字，口型会显得空（建议 8–16）" }
                if ($cjk -gt $maxCjk) { Add-Warn "第${idx}段台词 $cjk 个汉字，当前时长内语速偏快（建议 <=$maxCjk 字）" }
            } else {
                $wordCount = @($line.Trim() -split '\s+' | Where-Object { $_ }).Count
                $maxWords = if ($segLenNow -ge 200) { 42 } else { 22 }
                if ($wordCount -gt $maxWords) { Add-Warn "第${idx}段台词 $wordCount 词，当前时长内语速偏快（建议 <=$maxWords 词）" }
            }
            $langPhrase = if ($cjk -gt 0) { 'in Mandarin Chinese, ' } else { '' }
            if ($aIdx -gt 0 -and $audioMode -eq 'h3_native') {
                $speech = "<Subject $speaker> speaks ${langPhrase}$delivery, with natural synchronized lip movements matching the voice timbre of <Audio $aIdx>, saying <d>$line</d>"
            } elseif ($audioMode -eq 'breeze_lipsync') {
                # 原生 MiniMaxH3AddGuide(audio=...) 波形对口型模式：克制自然微口型，绝不夸张张大嘴拉变形脸肌！
                $speech = "<Subject $speaker> speaks softly ${langPhrase}$delivery, with subtle understated lip articulation gently synchronized to the anchored guide soundtrack, minimal jaw drop and relaxed cheeks preserving exact facial likeness, saying <d>$line</d>"
            } else {
                # 纯外置配音（无 guide_audio 时）：不写 <d> 避免 H3 另念一遍造成双人声重合，只做轻柔面部交流神态
                $speech = "<Subject $speaker> speaks gently with subtle calm facial expression and soft breath, $delivery"
            }
        }
        else {
            if (-not [string]::IsNullOrWhiteSpace($line) -and $audioMode -eq 'h3_native') {
                Add-Warn "第${idx}段 speaker=0 却写了 line，H3 不会出声（如需外置 Breeze 配音请设 audio_mode='breeze_lipsync'）"
            }
        }

        $listener = ''
        if ($sg.PSObject.Properties['listener'] -and $sg.listener) { $listener = [string]$sg.listener }

        $body = "[Shot $idx] Photorealistic $($P.aspect) cinema $shot. $action"
        if ($speech) { $body = "$body $speech" }
        if ($listener) { $body = "$body $listener" }
        if ($extra) { $body = "$body $extra" }
        $body = "$body $camera. $look."

        $lines = New-Object System.Collections.ArrayList
        $null = $lines.Add('subject_definitions:')
        # 复用前置硬门禁阶段已算好的 $globalToSegPic 与 $segExplicitNoFace
        foreach ($s in $subjects) {
            $sDesc = [string]$s.desc
            if ($hasSegRefOverride) {
                $matchesPic = [regex]::Matches($sDesc, '<Picture\s+(\d+)>', 'IgnoreCase')
                $seenMapped = New-Object System.Collections.Generic.HashSet[int]
                # Replace right-to-left to avoid offset shift & avoid double-remapping
                for ($mi = $matchesPic.Count - 1; $mi -ge 0; $mi--) {
                    $m = $matchesPic[$mi]
                    $oldN = [int]$m.Groups[1].Value
                    $rep = ''
                    if ($effSegRefs.Count -gt 0 -and $globalToSegPic.ContainsKey($oldN)) {
                        $newN = $globalToSegPic[$oldN]
                        if ($seenMapped.Add($newN)) { $rep = "<Picture $newN>" }
                    }
                    $sDesc = $sDesc.Substring(0, $m.Index) + $rep + $sDesc.Substring($m.Index + $m.Length)
                }
                # Clean dangling conjunctions/prepositions left by removed tags
                $sDesc = [regex]::Replace($sDesc, '\b(in|from|matching|matches)\s+(?:and|,|/)\s+(<Picture\s+\d+>)', '$1 $2', 'IgnoreCase')
                $sDesc = [regex]::Replace($sDesc, '(<Picture\s+\d+>)\s+(?:and|,|/)\s*(?=[,\.\)]|$)', '$1', 'IgnoreCase')
                $sDesc = [regex]::Replace($sDesc, '\s*\b(?:in|from|matching|matches)\s*(?:(?:and|,|/)\s*)*(?=[,\.\)]|$)', '', 'IgnoreCase')
                $sDesc = [regex]::Replace($sDesc, '\s*\(\s*\)', '')
                $sDesc = ([regex]::Replace($sDesc, '\s{2,}', ' ') -replace '\s+,', ',').Trim()
            }
            # P0 #4 + Step 4: 全露脸出场角色必须有对应且族别一致的身份卡（on_screen:"partial"|"absent" 免脸卡；不写 <Picture> 标签不得绕过；互换或跨族别错绑角色卡直接阻断）
            if (-not $segExplicitNoFace -and $canonSegRefs.Count -gt 0) {
                $sidInt = [int]$s.id
                $isNonFaceSubj = $nonFaceActorIds.ContainsKey($sidInt)
                $isActiveSubj = (-not $isNonFaceSubj) -and (
                    ($speaker -eq $sidInt) -or
                    $fullFaceActorIds.ContainsKey($sidInt) -or
                    ($rawActionTxt -match "<Subject\s+$sidInt>")
                )
                if ($isActiveSubj) {
                    $remappedPics = @([regex]::Matches($sDesc, '<Picture\s+(\d+)>', 'IgnoreCase') | ForEach-Object { [int]$_.Groups[1].Value })
                    if ($remappedPics.Count -eq 0) {
                        Add-Block ("L0 角色身份卡缺失阻断（第${idx}段）：<Subject $sidInt> 在本段出场但未匹配到任何有效身份参考卡（<Picture> 被剥离、未标注或 ref_images 缺少该角色卡）；请补齐对应角色卡，仅手/背影请标 on_screen:`"partial`"，全段不出脸请设 `"no_face`": true")
                    } else {
                        $subjFamS = Get-SubjectCharacterFamily $s $canonGlobalRefs ([int]$segOnFaceSubjIds.Count) "第${idx}段"
                        $boundIndices = New-Object System.Collections.Generic.HashSet[int]
                        foreach ($rpIdx in $remappedPics) { if ($rpIdx -ge 1 -and $rpIdx -le $canonSegRefs.Count) { $null = $boundIndices.Add($rpIdx) } }
                        $gPrim = if ($s.PSObject.Properties['picture'] -and [int]$s.picture -gt 0) { [int]$s.picture } else { 0 }
                        $segPrim = 0
                        if ($gPrim -gt 0) {
                            if ($hasSegRefOverride) { if ($globalToSegPic.ContainsKey($gPrim)) { $segPrim = [int]$globalToSegPic[$gPrim] } }
                            elseif ($gPrim -le $canonSegRefs.Count) { $segPrim = $gPrim }
                        }
                        if ($segPrim -ge 1 -and $segPrim -le $canonSegRefs.Count) { $null = $boundIndices.Add($segPrim) }
                        $hasMatchingIdCard = $false
                        foreach ($bIdx in $boundIndices) {
                            $cPathS = [string]$canonSegRefs[$bIdx - 1]
                            if (-not $cPathS) { continue }
                            $isSceneCard = ($cPathS -match '(?i)^(assets/scenes|assets/examples/scenes)/')
                            $cFamS = Get-PathCharacterFamily $cPathS
                            $isPhS = $IgnoreMissingPaths -and (-not (Test-PathExists $cPathS))
                            if ($cFamS -and $subjFamS -and -not (Test-FamilyMatch $subjFamS $cFamS $isPhS)) {
                                Add-Block ("L0 角色与身份卡族别不匹配阻断（第${idx}段）：<Subject $sidInt> 期望族别 '$subjFamS'，但 <Picture $bIdx> ($cPathS) 属于 '$cFamS'！禁止互换或跨族别错绑角色卡")
                            } elseif (-not $isSceneCard -and (Test-FamilyMatch $subjFamS $cFamS $isPhS)) {
                                $hasMatchingIdCard = $true
                            }
                        }
                        if (-not $hasMatchingIdCard -and $subjFamS) {
                            Add-Block ("L0 角色与身份卡族别不匹配阻断（第${idx}段）：<Subject $sidInt>（族别 '$subjFamS'）未绑定到任何匹配的本角色身份卡！")
                        }
                    }
                }
            }
            $null = $lines.Add("- <Subject $($s.id)>: $sDesc")
        }

        $segPicNotes = @(if ($sg.PSObject.Properties['picture_notes'] -and $sg.picture_notes) { $sg.picture_notes })
        if ($effSegRefs.Count -gt 0 -or $refAudios.Count -gt 0) {
            $null = $lines.Add('reference_analysis:')
            for ($i = 0; $i -lt $effSegRefs.Count; $i++) {
                $note = "Reference image $($i + 1) for identity, wardrobe, lighting and composition."
                if ($i -lt $segPicNotes.Count -and $segPicNotes[$i]) {
                    $note = [string]$segPicNotes[$i]
                } elseif (-not $hasSegRefOverride -and $i -lt $picNotes.Count -and $picNotes[$i]) {
                    $note = [string]$picNotes[$i]
                } elseif ($hasSegRefOverride) {
                    $gMatch = [array]::IndexOf($refImages, $effSegRefs[$i])
                    if ($gMatch -ge 0 -and $gMatch -lt $picNotes.Count -and $picNotes[$gMatch]) { $note = [string]$picNotes[$gMatch] }
                }
                $null = $lines.Add("- <Picture $($i + 1)>: $note")
            }
            for ($i = 0; $i -lt $refAudios.Count; $i++) {
                $owner = @($subjects | Where-Object { $_.PSObject.Properties['audio'] -and [int]$_.audio -eq ($i + 1) })
                $ownerTxt = if ($owner.Count -gt 0) { " for <Subject $($owner[0].id)>" } else { '' }
                $null = $lines.Add("- <Audio $($i + 1)>: Voice timbre, pitch and speaking cadence reference$ownerTxt.")
            }
        }

        $null = $lines.Add("integrated_multimodal_description: $body")
        $null = $lines.Add("overall_soundscape: $sound")
        $null = $lines.Add("non_diegetic_music: $music")
        $composed = ($lines -join "`n")
    }

    $segObj = [ordered]@{
        id          = $idx
        first_frame = $ff
        cut         = $isCut
        prompt      = $composed
    }
    if ($lf) { $segObj.last_frame = $lf }
    $effSegLen = [int]$length
    if ($sg.PSObject.Properties['length'] -and [int]$sg.length -gt 0) {
        $sl = [int]$sg.length
        if (($sl - 5) % 17 -ne 0) {
            $sl = [int](([math]::Ceiling(($sl - 5) / 17.0)) * 17 + 5)
            Add-Warn "第${idx}段 length 已向上吸附到 $sl 帧（17k+5 网格）"
        }
        $segObj.length = $sl
        $effSegLen = $sl
    }
    # L0 编译期显存悬崖硬拦截：防止超 145k tokens 进管线触发静默降档（破坏已有段 -Resume 分辨率匹配！）
    $segTokens = [int](([int]$P.width / 16) * ([int]$P.height / 16) * (((($effSegLen - 5) / 17) * 5) + 2))
    $tokLimit = if ($cfg.MaxSafeDenseTokens -gt 0) { [int]$cfg.MaxSafeDenseTokens } else { 145000 }
    if ($segTokens -gt $tokLimit) {
        Add-Block ("L0 显存悬崖硬拦截（第${idx}段）：$($P.width)x$($P.height) x ${effSegLen}f = $segTokens tokens > $tokLimit 上限！开渲会被预检静默降档并破坏已有段 -Resume 匹配（672x1184 安全上限=141f；576x1024/1024x576 真上限=209f [142.8k/8.71s]；243f/260f 须整片用 480x832/832x480）")
    }
    if ($sg.PSObject.Properties['chain_ref_video']) { $segObj.chain_ref_video = [bool]$sg.chain_ref_video }
    if ($sg.PSObject.Properties['vae_tiled'] -and $sg.vae_tiled) { $segObj.vae_tiled = $sg.vae_tiled }
    if ($sg.PSObject.Properties['ref_images'] -and $null -ne $sg.ref_images) {
        $segObj.ref_images = @($sg.ref_images)
    }
    $hasSegSpoken = ($sg.PSObject.Properties['speaker'] -and [int]$sg.speaker -gt 0) -or
        ($sg.PSObject.Properties['line'] -and ![string]::IsNullOrWhiteSpace([string]$sg.line)) -or
        ($sg.PSObject.Properties['dialogue_cues'] -and @($sg.dialogue_cues).Count -gt 0)
    if ($sg.PSObject.Properties['guide_audio'] -and ![string]::IsNullOrWhiteSpace($sg.guide_audio)) {
        $segObj.guide_audio = [string]$sg.guide_audio
    } elseif ($audioMode -eq 'breeze_lipsync' -and $hasSegSpoken) {
        $autoGuideRel = ("output\H3\jobs\{0}\guide-audios\seg{1:D2}-guide-audio.wav" -f $jobName, $idx)
        if (Test-Path -LiteralPath (Resolve-WorkbenchPath $autoGuideRel $Root)) {
            $segObj.guide_audio = $autoGuideRel
        } else {
            $spokenMissingGuideSegs += $idx
        }
    }
    # L0 站立双人几何门禁（正式编译时硬阻断；覆盖 two-shot 及站立/行走双人镜，自动排除床/卧/坐/跪/拥抱/插入镜防误杀；支持 skip_geometry_check / require_geometry_check）
    $skipGeom = ($sg.PSObject.Properties['skip_geometry_check'] -and [bool]$sg.skip_geometry_check)
    $reqGeom  = ($sg.PSObject.Properties['require_geometry_check'] -and [bool]$sg.require_geometry_check)
    $geomScript = Join-Path $PSScriptRoot 'Verify-CoupleGeometry.ps1'
    $ffResolved = if ($ff) { Resolve-WorkbenchPath $ff $Root } else { '' }
    $segAngLow  = if ($sg.PSObject.Properties['angle'] -and $sg.angle) { ([string]$sg.angle).ToLowerInvariant() } else { '' }
    $segSsUp    = if ($sg.PSObject.Properties['shot_size'] -and $sg.shot_size) { ([string]$sg.shot_size).ToUpperInvariant() } else { '' }
    $geomCtxTxt = (@(
        $(if ($sg.PSObject.Properties['shot']) { [string]$sg.shot } else { '' }),
        $(if ($sg.PSObject.Properties['action']) { [string]$sg.action } else { '' }),
        $(if ($sg.PSObject.Properties['depth_layers']) { [string]$sg.depth_layers } else { '' }),
        $(if ($ffResolved) { [IO.Path]::GetFileNameWithoutExtension($ffResolved) } else { '' })
    ) -join ' ')
    $isCloseUpCouple = ($segSsUp -in @('CU', 'ECU')) -and ($segAngLow -eq 'two-shot')
    $isNonStandingPose = ($segSsUp -in @('CU', 'ECU', 'INSERT', 'INSERT_MACRO')) -or
        ($segAngLow -in @('high', 'low', 'ots-l', 'ots-r', 'overhead', 'pov')) -or
        ($geomCtxTxt -match '(?i)\b(bed|mattress|lying|lie on|lies on|kneel|kneeling|sitting|sit on|sitbed|seated|couch|sofa|kiss|nearkiss|embrace|bent over|on all fours|pillow|sheets|prone|bedside)\b|床|躺|坐|跪|抱|吻')
    $isStandingTwoShot = $reqGeom -or (
        ($segAngLow -eq 'two-shot' -and -not $isNonStandingPose) -or
        (
            ($effSegRefs.Count -ge 2 -or ($geomCtxTxt -match '<Subject 1>' -and $geomCtxTxt -match '<Subject 2>')) -and
            (-not $isNonStandingPose) -and
            ($geomCtxTxt -match '(?i)\b(standing|stand side by side|standing face|walk|walking|strolling)\b|站立|并肩站|站着|散步')
        )
    )
    if (-not $DryRun -and -not $skipGeom -and $ffResolved -and (Test-Path -LiteralPath $ffResolved) -and ($isStandingTwoShot -or $isCloseUpCouple) -and (Test-Path -LiteralPath $geomScript)) {
        try {
            $geomRunArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $geomScript, '-Image', $ffResolved, '-Json')
            if ($isCloseUpCouple -and -not $reqGeom) { $geomRunArgs += '-CloseUpMode' }
            $gJson = & powershell @geomRunArgs 2>$null
            if ($gJson) {
                $gObj = (@($gJson) -join "`n") | ConvertFrom-Json
                if (-not $gObj.ok) {
                    $reasons = if ($gObj.fails) { ($gObj.fails -join '; ') } else { $gObj.error }
                    $modeTag = if ($isCloseUpCouple -and -not $reqGeom) { '特写相似度' } else { '角色几何' }
                    Add-Block ("L0 ${modeTag}门禁未通过（第${idx}段首帧 $([IO.Path]::GetFileName($ffResolved))）：$reasons（严禁进 8190；非站立/抱姿/特写可显式设 skip_geometry_check:true）")
                }
            }
        } catch {
            Add-Warn "角色几何门禁跳过（第${idx}段首帧检查异常：$($_.Exception.Message)）"
        }
    }
    # G4：cut:false 续写段同机位校验（angle / shot_size 与上一段不一致时警告，防跨机位硬续写过动）
    $curCamLow = if ($sg.PSObject.Properties['camera_move'] -and $sg.camera_move) { ([string]$sg.camera_move).ToLowerInvariant() } else { 'locked-off' }
    if (-not $isCut -and $null -ne $prevSegMeta) {
        $g4Diffs = @()
        if ($segAngLow -and $prevSegMeta.angle -and ($segAngLow -ne $prevSegMeta.angle)) {
            $g4Diffs += "angle($($prevSegMeta.angle)->$segAngLow)"
        }
        if ($segSsUp -and $prevSegMeta.shot_size -and ($segSsUp -ne $prevSegMeta.shot_size)) {
            # 允许相邻景别平滑推拉（如 MS->CU / MCU->CU），仅在跨两档或切入 INSERT/WS 时告警
            $scaleOrder = @{ 'WS' = 1; 'MS' = 2; 'MCU' = 3; 'CU' = 4; 'ECU' = 5 }
            $isAdjacentZoom = ($scaleOrder.ContainsKey($prevSegMeta.shot_size) -and $scaleOrder.ContainsKey($segSsUp) -and [math]::Abs($scaleOrder[$prevSegMeta.shot_size] - $scaleOrder[$segSsUp]) -le 1)
            if (-not $isAdjacentZoom) {
                $g4Diffs += "shot_size($($prevSegMeta.shot_size)->$segSsUp)"
            }
        }
        if ($g4Diffs.Count -gt 0) {
            Add-Warn "G4 续写机位跳变提示（第${idx}段 cut:false）：与第$($idx-1)段不一致（$($g4Diffs -join ', ')）；画面框变了应设 cut:true + 专属首帧，否则易引发 67% 过动与接缝异常"
        }
    }
    $prevSegMeta = [pscustomobject]@{ angle = $segAngLow; shot_size = $segSsUp; camera_move = $curCamLow }

    # G5：连续无脸段计数（R12，建议连续 <= 2 段无脸）
    $isNoFaceSeg = ($segSsUp -in @('INSERT', 'INSERT_MACRO', 'WS')) -or
        ($hasSegRefOverride -and $effSegRefs.Count -eq 0) -or
        (($geomCtxTxt -match '(?i)\b(no\s+faces?|faceless|headless)\b|无脸|纯空镜') -and ($geomCtxTxt -notmatch '<Subject [12]>'))
    if ($isNoFaceSeg) {
        $consecNoFaceCount++
        $totalNoFaceCount++
        if ($consecNoFaceCount -eq 3) {
            Add-Warn "G5 连续无脸提示（R12，第$($idx - 2)–${idx}段）：已连续 3 段以上无脸镜头（规范建议 <= 2 段），容易让观众出戏"
        }
    } else {
        $consecNoFaceCount = 0
    }

    $segments += $segObj
}

if ($totalSegCount -ge 3 -and $directCamCount -gt [math]::Ceiling($totalSegCount * 0.25)) {
    Add-Warn "视线防呆：本片有 $directCamCount/$totalSegCount 段写了 eyeline='direct-camera'（超过 25%）；打破第四面墙应为例外而非默认，建议对戏改为 left-to-right / right-to-left"
}
if ($look -match '(?i)\b(?:never|not|no|neither\b[^.]{0,25})\s+(?:[\w''-]+\s+){0,4}(?:to\s+the\s+lens|at\s+the\s+camera|into\s+the\s+camera|toward\s+the\s+camera|on\s+the\s+lens)\b' -or $negLensWarnSegs.Count -gt 0) {
    $negScope = if ($negLensWarnSegs.Count -gt 0) { "look + 第$($negLensWarnSegs -join ',')段" } else { '顶层 look' }
    Add-Warn "G1b 否定式镜头词提示（CFG=1 风险，$negScope）：正文含否定式 camera/lens 词句（编译器保持原文不篡改）；H3 为 cfg=1 蒸馏模型，新分镜建议删除否定句、改用肯定式具体视线落点（B0-3）"
}
if ($audioMode -eq 'breeze_lipsync' -and $spokenMissingGuideSegs.Count -gt 0) {
    Add-Warn "breeze_lipsync 导轨音频缺失（坑4）：第$($spokenMissingGuideSegs -join ',')段含台词但未找到 guide_audio（也未在 output\H3\jobs\$jobName\guide-audios\ 找到预合成 WAV）；直接开渲口型将失去音频波形驱动，请先运行 Mix-DialogueAudio.ps1 -Storyboard <分镜> -PrepGuidesDir .\output\H3\jobs\$jobName\guide-audios"
}

$isOneTakeScript = ($sb.PSObject.Properties['one_take'] -and [bool]$sb.one_take) -or (@($segments | Where-Object { -not $_.cut }).Count -ge [math]::Max(1, ($totalSegCount - 1)))
$motionRatio = if ($totalSegCount -gt 0) { [math]::Round(100.0 * $motionShotCount / $totalSegCount, 1) } else { 0.0 }
$handheldRatio = if ($totalSegCount -gt 0) { [math]::Round(100.0 * $handheldShotCount / $totalSegCount, 1) } else { 0.0 }
$lockedShotCount = [math]::Max(0, $totalSegCount - $motionShotCount - $handheldShotCount)
if ($totalSegCount -ge 2 -and -not $isOneTakeScript) {
    if ($motionRatio -gt 50.0 -and $motionShotCount -gt 2) {
        Add-Block ("L1 运镜门禁阻断（G6）：非一镜到底剧本主动位移运镜占比 ${motionRatio}% (${motionShotCount}/${totalSegCount}) > 50%（8GB 易发 6Hz 抖动）；日常/分切戏请压回 locked-off，若确需连续运镜请在分镜顶层加 `"one_take`": true")
    } elseif ($motionRatio -gt 20.0 -and $motionShotCount -gt 1) {
        Add-Warn "G6 运镜提示：当前非一镜到底剧本主动位移运镜占比 ${motionRatio}% (${motionShotCount}/${totalSegCount}) > 20% 创作推荐线（>50% 且 >2 镜将硬阻断）；建议日常戏以 locked-off 为主"
    }
    if ($handheldRatio -gt 50.0 -and $handheldShotCount -gt 2) {
        Add-Warn "G6 微手持提示：当前 micro-handheld 占比 ${handheldRatio}% (${handheldShotCount}/${totalSegCount})；戏剧近景允许但不叠推拉，日常对话建议压回 locked-off"
    }
}

# ---------------------------------------------------------------- 组装任务（优先分镜表覆盖，其次 workbench.config.json）
$jobUnet = if ($sb.PSObject.Properties['unet_name'] -and $sb.unet_name) { [string]$sb.unet_name } else { $cfg.Models.VideoUnet }
$jobTe   = if ($sb.PSObject.Properties['text_encoder'] -and $sb.text_encoder) { [string]$sb.text_encoder } else { $cfg.Models.VideoTextEncoder }
$jobUpM  = if ($sb.PSObject.Properties['upscale_model'] -and $sb.upscale_model) { [string]$sb.upscale_model } else { $cfg.Models.Upscale2x }
$jobUpE  = if ($sb.PSObject.Properties['upscale_engine'] -and $sb.upscale_engine) { [string]$sb.upscale_engine } else { 'realplksr' }
$jobSage = if ($sb.PSObject.Properties['use_sage_attention']) { [bool]$sb.use_sage_attention } else { [bool]$cfg.UseSageAttention }
$jobFast = if ($sb.PSObject.Properties['fast_flags'] -and $sb.fast_flags) { @($sb.fast_flags) } elseif ($cfg.FastMode) { @('fp16_accumulation', 'cublas_ops') } else { @() }

$job = [ordered]@{
    job_name           = $jobName
    tone               = $toneName
    audio_mode         = $audioMode
    unet_name          = $jobUnet
    text_encoder       = $jobTe
    width              = [int]$P.width
    height             = [int]$P.height
    length             = [int]$length
    steps              = [int]$steps
    seed               = [int64]$seed
    sampler_name       = 'euler'
    scheduler          = 'simple'
    ref_image_size     = 'match'
    ref_images         = @($refImages)
    ref_audios         = @($refAudios)
    use_sage_attention = $jobSage
    enable_triton_backend = $false
    reserve_vram       = [double]$cfg.ReserveVramGb
    fast_flags         = $jobFast
    upscale_engine     = $jobUpE
    upscale_model      = $jobUpM
    upscale_width      = [int]$P.upscale_width
    upscale_height     = [int]$P.upscale_height
    upscale_blend      = [double]$P.upscale_blend
    skip_pre_denoise   = $true
    anti_flicker       = $true
    optical_realism    = $true
    upscale_profile    = if ($sb.PSObject.Properties['upscale_profile'] -and $sb.upscale_profile) { [string]$sb.upscale_profile } else { $cfg.DefaultUpscaleProfile }
    stabilize          = if ($sb.PSObject.Properties['stabilize']) { [bool]$sb.stabilize } else { $false }
    segments           = @($segments)
}
if ($sb.PSObject.Properties['sparse_attention']) {
    if ($sb.sparse_attention -is [bool]) {
        if ($sb.sparse_attention) {
            $job.sparse_attention = [ordered]@{
                tau               = 1.3
                start_percent     = 0.20
                end_percent       = 1.0
                extra_tokens      = 256
                min_tokens        = 12288
                sink_conditioning = 'exact_kv_and_rows'
            }
        }
    } elseif ($null -ne $sb.sparse_attention) {
        $job.sparse_attention = $sb.sparse_attention
    }
} elseif ($P.use_sparse) {
    $job.sparse_attention = [ordered]@{
        tau               = 1.3
        start_percent     = 0.20
        end_percent       = 1.0
        extra_tokens      = 256
        min_tokens        = 12288
        sink_conditioning = 'exact_kv_and_rows'
    }
}
# 透传分镜表顶层显式声明的 15 个管线运行时开关到 job JSON（未写则保持管线默认，不改变旧产出）
foreach ($rtKey in @(
    'strict_qc', 'oom_policy', 'max_segment_sec', 'stall_timeout_sec',
    'max_safe_dense_tokens', 'max_safe_pixels', 'vram_headroom',
    'async_offload_streams', 'disable_fast_disk', 'auto_grade',
    'auto_loudnorm', 'target_rb', 'ref_video_include_audio',
    'ref_image_size', 'chain_ref_video'
)) {
    if ($sb.PSObject.Properties[$rtKey] -and $null -ne $sb.$rtKey) {
        $job[$rtKey] = $sb.$rtKey
    }
}

$json = $job | ConvertTo-Json -Depth 10
if (-not (Test-Path -LiteralPath $OutDir)) { $null = New-Item -ItemType Directory -Path $OutDir -Force }
$outPath = Join-Path $OutDir ("{0}.json" -f $jobName)

# ---------------------------------------------------------------- P0/P1 最优配置对照检查 + 生效配置横幅
$optIssues = New-Object System.Collections.ArrayList
$optPresetKey = if ([int]$P.width -gt [int]$P.height) { $cfg.RecommendedPreset16x9 } else { $cfg.RecommendedPreset }
if (-not $Presets.ContainsKey($optPresetKey)) { $optPresetKey = '9x16-576x1024' }
$optP = $Presets[$optPresetKey]
$curBaseTok = [int](([int]$P.width / 16) * ([int]$P.height / 16) * (((([int]$length - 5) / 17) * 5) + 2))
$optBaseTok = [int](([int]$optP.width / 16) * ([int]$optP.height / 16) * (((([int]$length - 5) / 17) * 5) + 2))
$presetHeavier = ([int]$P.width * [int]$P.height) -gt ([int]$optP.width * [int]$optP.height)
if ($presetHeavier) {
    $attnExtraPct = [math]::Round((([math]::Pow(([double]$curBaseTok / [math]::Max(1.0, [double]$optBaseTok)), 2) - 1.0) * 100.0), 0)
    $null = $optIssues.Add("preset=$presetName ($curBaseTok tokens) > 推荐 $optPresetKey ($optBaseTok tokens)：Attention 约 +${attnExtraPct}%，预计慢 ~100–150 秒/段")
}

$maxEffRefs = 0
foreach ($sgChk in $segments) {
    $cntR = if ($sgChk.Contains('ref_images')) { @($sgChk.ref_images).Count } else { $refImages.Count }
    if ($cntR -gt $maxEffRefs) { $maxEffRefs = $cntR }
}
if ($maxEffRefs -gt $cfg.RecommendedMaxRefs) {
    $extraR = $maxEffRefs - $cfg.RecommendedMaxRefs
    $null = $optIssues.Add("有效参考图峰值 ${maxEffRefs} 张 > 推荐上限 $($cfg.RecommendedMaxRefs) 张（每多 1 张全程算 Attention，预计 +$($extraR * 40) 秒/段；$($cfg.RecommendedRefPolicy)）")
}
if ($sb.PSObject.Properties['unet_name'] -and $sb.unet_name -and ([string]$sb.unet_name -ne [string]$cfg.Models.VideoUnet) -and ([string]$sb.unet_name -match 'int8_convrot')) {
    $null = $optIssues.Add("分镜显式覆盖 unet_name=$($sb.unet_name)（19.6 GB），未采用当前推荐轻量权重 $($cfg.Models.VideoUnet)（预计慢 ~70–90 秒/段）")
}
if ($P.use_sparse -and -not $job.Contains('sparse_attention')) {
    $null = $optIssues.Add("分镜显式关闭了 sparse_attention（sol-attn），预计慢 ~50–70 秒/段")
}
if ([int]$steps -gt $cfg.RecommendedSteps) {
    $null = $optIssues.Add("steps=$steps > 推荐 $($cfg.RecommendedSteps) 步")
}

# 粗略单段耗时估算（基于 2026-12-10 实测：576x1024/124f/2ref/w4a8/sparse ≈ 215s）
$estSegSec = [math]::Round(215.0 * [math]::Pow(([double]$curBaseTok / 85248.0), 1.35))
if ($maxEffRefs -gt 2) { $estSegSec += ($maxEffRefs - 2) * 40 }
if ($jobUnet -match 'int8_convrot') { $estSegSec += 80 }
if (-not $job.Contains('sparse_attention') -and ([int]$P.width * [int]$P.height) -ge (576 * 1024)) { $estSegSec += 55 }
$estTotalMin = [math]::Round(($estSegSec * $segments.Count) / 60.0, 0)

# ---------------------------------------------------------------- 报告
Write-Host ''
Write-Host "=== 分镜编译报告 ===" -ForegroundColor Cyan
Write-Host ("任务名   : {0}" -f $jobName)
Write-Host ("预设     : {0}  {1}x{2} -> {3}x{4}   seed={5}   tone={6}" -f $presetName, $P.width, $P.height, $P.upscale_width, $P.upscale_height, $seed, $toneName)
$estFrames = 0
$cutSegCount = 0
$contSegCount = 0
for ($si = 0; $si -lt $segments.Count; $si++) {
    $segF = if ($segments[$si].Contains('length')) { [int]$segments[$si].length } else { [int]$length }
    if ($si -gt 0 -and -not $segments[$si].cut) { $estFrames -= 5; $contSegCount++ } else { $cutSegCount++ }
    $estFrames += $segF
}
$estSecExact = [math]::Round($estFrames / 24.0, 2)
Write-Host ("参考图   : 全局 {0} 张 / 单段峰值 {1} 张   参考音频: {2} 条   音频模式: {3}" -f $refImages.Count, $maxEffRefs, $refAudios.Count, $audioMode)
Write-Host ("成片预估 : {0} 段（{1} 硬切 + {2} 续写[-{3}f]）= {4} 帧 = {5:N2} 秒 @ 24fps  | 无脸段: {6}" -f $segments.Count, $cutSegCount, $contSegCount, ($contSegCount * 5), $estFrames, $estSecExact, $totalNoFaceCount)
Write-Host ("运镜统计 : 主动位移 {0}/{1} ({2:N1}%) | 微手持 {3}/{1} ({4:N1}%) | 固定 {5}/{1}" -f $motionShotCount, $totalSegCount, $motionRatio, $handheldShotCount, $handheldRatio, $lockedShotCount)
Write-Host ''
Write-Host "=== 本次生效渲染配置 ===" -ForegroundColor Cyan
$presetTag = if ($presetHeavier) { "⚠ 偏离推荐 $optPresetKey" } else { '与推荐一致 ✓' }
$refTag    = if ($maxEffRefs -gt $cfg.RecommendedMaxRefs) { "⚠ 超推荐上限 $($cfg.RecommendedMaxRefs) 张" } else { '与推荐一致 ✓' }
$sparseTag = if ($job.Contains('sparse_attention')) { 'on' } else { 'off' }
Write-Host ("  preset      {0,-16} ({1:N0} tokens @ {2}f, {3})" -f $presetName, $curBaseTok, $length, $presetTag) -ForegroundColor $(if ($presetHeavier) { 'Yellow' } else { 'Green' })
Write-Host ("  refs(peak)  {0,-16} ({1})" -f "$maxEffRefs 张", $refTag) -ForegroundColor $(if ($maxEffRefs -gt $cfg.RecommendedMaxRefs) { 'Yellow' } else { 'Green' })
Write-Host ("  unet        {0}" -f $jobUnet) -ForegroundColor Gray
Write-Host ("  runtime     steps={0} | sage={1} | fast={2} | blocksparse={3} | reserve={4} GB" -f $steps, $jobSage, ($jobFast.Count -gt 0), $sparseTag, $cfg.ReserveVramGb) -ForegroundColor Gray
Write-Host ("  估算耗时    约 {0} 秒/段 x {1} 段 ≈ {2} 分钟（不含超分）" -f $estSegSec, $segments.Count, $estTotalMin) -ForegroundColor Cyan
Write-Host ''
Write-Host ("{0,-4} {1,-6} {2,-6} {3,-10} {4}" -f '段', 'cut', '说话人', '台词汉字', '景别')
foreach ($sg in $segments) {
    $sObj = @($sb.segments)[$sg.id - 1]
    $spk = 0; if ($sObj.PSObject.Properties['speaker']) { $spk = [int]$sObj.speaker }
    $ln = '';  if ($sObj.PSObject.Properties['line']) { $ln = [string]$sObj.line }
    $shot = ''; if ($sObj.PSObject.Properties['shot']) { $shot = [string]$sObj.shot }
    Write-Host ("{0,-4} {1,-6} {2,-6} {3,-10} {4}" -f $sg.id, $(if ($sg.cut) { '是' } else { '续写' }), $spk, (Get-CjkCount $ln), $shot)
}
Write-Host ''
if ($script:Blocks.Count -gt 0) {
    Write-Host "--- L0 硬拦截 $($script:Blocks.Count) 条 ---" -ForegroundColor Red
    foreach ($b in $script:Blocks) { Write-Host "  [BLOCK] $b" -ForegroundColor Red }
    Write-Host ''
}
if ($script:Warnings.Count -gt 0) {
    Write-Host "--- 警告 $($script:Warnings.Count) 条 ---" -ForegroundColor Yellow
    foreach ($w in $script:Warnings) { Write-Host "  ! $w" -ForegroundColor Yellow }
    Write-Host ''
}
if ($optIssues.Count -gt 0) {
    Write-Host "================ ⚠ 非最优配置拦截 ($($optIssues.Count) 项偏离推荐基线) ================" -ForegroundColor Red
    foreach ($oi in $optIssues) { Write-Host "  [OPT] $oi" -ForegroundColor Yellow }
    Write-Host "  查看当前推荐配置：.\New-H3Job.ps1 -PrintOptimal" -ForegroundColor DarkCyan
    Write-Host "  如确需保留当前重配置（例如续跑旧片），请显式加 -AllowNonOptimal 确认放行。" -ForegroundColor Red
    Write-Host ''
}

if ($script:Blocks.Count -gt 0 -and -not $DryRun -and -not $IgnoreLintErrors) {
    throw "编译被 $($script:Blocks.Count) 条 L0 硬拦截阻断（请先修复，或显式传 -IgnoreLintErrors 放行）"
}
if ($optIssues.Count -gt 0 -and -not $DryRun -and -not $AllowNonOptimal) {
    throw "编译被 $($optIssues.Count) 项非最优配置阻断（避免静默覆盖推荐优化；确需强行使用请显式加 -AllowNonOptimal）"
}

if ($DryRun) {
    Write-Host "--- 预演：第 1 段拼出来的 prompt ---" -ForegroundColor Green
    if ($segments.Count -gt 0) { Write-Host $segments[0].prompt } else { Write-Host "(无分段)" -ForegroundColor DarkYellow }
    Write-Host ''
    Write-Host "（未写文件。去掉 -DryRun 即产出: $outPath）" -ForegroundColor DarkGray
}
else {
    if ((Test-Path -LiteralPath $outPath) -and -not $Force) {
        throw "目标已存在: $outPath（加 -Force 覆盖，或加 -Suffix 另存）"
    }
    [IO.File]::WriteAllText($outPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "已写出: $outPath" -ForegroundColor Green
    if ($VerifyFirstFrames) {
        $ffScript = Join-Path $Root 'Verify-FirstFrameIdentity.ps1'
        if (Test-Path -LiteralPath $ffScript) {
            Write-Host ''
            Write-Host '[Preflight] 正在执行首帧 ArcFace 身份硬门禁 (-VerifyFirstFrames)...' -ForegroundColor Cyan
            & powershell -NoProfile -ExecutionPolicy Bypass -File $ffScript -Storyboard $Storyboard
            if ($LASTEXITCODE -ne 0) {
                Remove-Item -LiteralPath $outPath -Force -ErrorAction SilentlyContinue
                throw "首帧身份硬门禁未通过（已撤回 $outPath；请替换不合格首帧或复核角色卡）"
            }
        }
    }
    Write-Host ''
    Write-Host '下一步（先确认 8189 已关闭，8GB 显存必须串行）:' -ForegroundColor Cyan
    Write-Host ("  & '{0}' -JobConfig '{1}'" -f (Join-Path $Root 'Run-LongVideoPipeline.ps1'), $outPath)
    Write-Host ("  中断续跑加 -Resume；快审加 -SkipUpscale；只重跑某段加 -StartSegment N -EndSegment N" -f $null)
}
