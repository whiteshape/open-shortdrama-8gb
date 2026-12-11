<#
.SYNOPSIS
  新分镜脚手架生成器：直接从 workbench.config.json 读取最新推荐最优配置（preset / max_refs / steps / audio_mode），
  生成零漂移、开箱即用的竖屏(9:16)或横屏(16:9)分镜 JSON 骨架，创意剧情与运镜完全交由导演自由填写。

.EXAMPLE
  powershell -NoProfile -File .\New-Storyboard.ps1 -Type daily -Aspect 9:16 -Shots 4 -Out storyboards\ep-demo.json
  powershell -NoProfile -File .\New-Storyboard.ps1 -Type drama -Aspect 16:9 -Shots 6 -Out storyboards\ep-wide.json
#>
param(
    [ValidateSet('daily', 'drama', 'action')][string]$Type = 'daily',
    [ValidateSet('9:16', '16:9')][string]$Aspect = '9:16',
    [ValidateRange(1, 30)][int]$Shots = 4,
    [string]$Name = '',
    [Parameter(Mandatory = $true)][string]$Out,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root

$outAbs = Resolve-WorkbenchPath $Out $Root
if ((Test-Path -LiteralPath $outAbs) -and -not $Force) {
    throw "目标分镜已存在: $outAbs（加 -Force 覆盖）"
}
$jobName = if ($Name) { $Name } else { [IO.Path]::GetFileNameWithoutExtension($outAbs) }
$preset = if ($Aspect -eq '16:9') { $cfg.RecommendedPreset16x9 } else { $cfg.RecommendedPreset }
$tone = if ($Type -eq 'daily') { 'neutral' } else { 'warm' }

# Pick up to RecommendedMaxRefs (default 2) off-camera side refs if configured locally, else portable placeholders
function Convert-ToRel([string]$AbsPath) {
    if ([string]::IsNullOrWhiteSpace($AbsPath)) { return '' }
    $rNorm = $Root.TrimEnd('\', '/')
    if ($AbsPath.StartsWith($rNorm, [StringComparison]::OrdinalIgnoreCase)) {
        return ($AbsPath.Substring($rNorm.Length).TrimStart('\', '/') -replace '\\', '/')
    }
    return ($AbsPath -replace '\\', '/')
}

$pickFemale = @($cfg.FemaleRefs | Where-Object { $_ -match 'side-3q' } | Select-Object -First 1)
if ($pickFemale.Count -eq 0 -and $cfg.FemaleRefs.Count -gt 0) { $pickFemale = @($cfg.FemaleRefs[0]) }
$pickMale = @($cfg.MaleRefs | Where-Object { $_ -match 'side-3q' } | Select-Object -First 1)
if ($pickMale.Count -eq 0 -and $cfg.MaleRefs.Count -gt 0) { $pickMale = @($cfg.MaleRefs[0]) }

$refList = New-Object System.Collections.ArrayList
if ($pickFemale.Count -gt 0) { $null = $refList.Add((Convert-ToRel $pickFemale[0])) } else { $null = $refList.Add('assets/character_a_side_3q.png') }
if ($cfg.RecommendedMaxRefs -ge 2) {
    if ($pickMale.Count -gt 0) { $null = $refList.Add((Convert-ToRel $pickMale[0])) } else { $null = $refList.Add('assets/character_b_side_3q.png') }
}

$segs = New-Object System.Collections.ArrayList
for ($i = 1; $i -le $Shots; $i++) {
    $isFirst = ($i -eq 1)
    $eyeline = if (($i % 2) -eq 1) { 'left-to-right' } else { 'right-to-left' }
    $seg = [ordered]@{
        cut          = $true
        length       = 124
        first_frame  = ("assets/scenes/{0}-seg{1:D2}-ff.png" -f $jobName, $i)
        shot_size    = 'MCU'
        angle        = if ($isFirst) { 'two-shot' } elseif (($i % 2) -eq 1) { '3q-r' } else { '3q-l' }
        eyeline      = $eyeline
        camera_move  = 'locked-off'
        shot         = "TODO: describe setting and lighting for shot $i"
        depth_layers = 'soft foreground element, crisp sharp subject in mid-ground, natural airy background depth'
        action       = "TODO: describe natural action for shot $i; eyes stay focused on scene partner or object, never staring at camera"
        actor_beats  = @(
            [ordered]@{ subject = 1; gaze = 'looking toward subject 2'; micro_expression = 'natural subtle expression'; body_action = 'TODO' },
            [ordered]@{ subject = 2; gaze = 'looking toward subject 1'; micro_expression = 'composed understated expression'; body_action = 'TODO' }
        )
        speaker      = 0
        line         = ''
    }
    $null = $segs.Add($seg)
}

$sbObj = [ordered]@{
    _generated_by = "New-Storyboard.ps1 (synced from workbench.config.json defaults)"
    job_name      = $jobName
    preset        = $preset
    tone          = $tone
    audio_mode    = $cfg.DefaultAudioMode
    length        = 124
    steps         = $cfg.RecommendedSteps
    ref_images    = @($refList)
    subjects      = @(
        [ordered]@{ id = 1; picture = 1; desc = 'Subject 1 (matches <Picture 1>)' },
        [ordered]@{ id = 2; picture = $(if ($refList.Count -ge 2) { 2 } else { 1 }); desc = 'Subject 2 (matches <Picture 2>)' }
    )
    segments      = @($segs)
}

$parent = Split-Path -Parent $outAbs
if ($parent -and -not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
[IO.File]::WriteAllText($outAbs, ($sbObj | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))

Write-Host ''
Write-Host ("=== 新分镜骨架已生成 -> {0} ===" -f $outAbs) -ForegroundColor Green
Write-Host ("  类型={0} | 画幅={1} | 预设={2} (推荐最优 ✓) | 参考图={3} 张 (<=上限 {4} ✓) | 步数={5} | 段数={6}" -f $Type, $Aspect, $preset, $refList.Count, $cfg.RecommendedMaxRefs, $cfg.RecommendedSteps, $Shots) -ForegroundColor Cyan
Write-Host ("  下一步：填完剧情/台词并准备好 {0} 首帧后，跑 .\New-H3Job.ps1 -Storyboard '{1}' -DryRun" -f $Aspect, $Out) -ForegroundColor DarkGray
