<#
.SYNOPSIS
  本地 Breeze-TTS-2 广播级对白配音 + 自然尾韵 + 智能闪避混音工具：
  - 支持 -PrepGuidesDir 预合成逐段精确时间轴导轨 WAV（喂给 MiniMaxH3AddGuide 原生波形对口型）
  - 逐句两遍 loudnorm 校准至 -16 LUFS（TP -1.5 dBTP），支持室内纯净底噪（synthetic_room）与户外智能环境音（smart_bed）
  - 视频流无损 copy（零画质损失），硬校验 |A-V| < 20ms、底噪达标、人声信噪比 SNR >= 12dB

.EXAMPLE
  powershell -NoProfile -File .\Mix-DialogueAudio.ps1 -Video .\output\H3\jobs\demo\demo-final-1080p.mp4 -Storyboard .\storyboards\demo.json -Out .\demo-mixed.mp4
#>
param(
    [string]$Video = '',
    [string]$Out = '',
    [string]$Storyboard = '',
    [string]$Cues = '',
    [string]$PrepGuidesDir = '',
    [ValidateSet('synthetic_room', 'video_bed', 'smart_bed', 'mute')][string]$AmbientMode = 'synthetic_room',
    [double]$AmbientDb = -38.0,
    [double]$DialogueLufs = -16.0,
    [double]$DuckRatio = 6.0,
    [int]$OverlapFrames = 5,
    [string]$StemsDir = '',
    [switch]$Cpu,
    [switch]$RunAudit,
    [ValidateSet('airy', 'neutral', 'warm', 'night')][string]$Tone = 'neutral',
    [string]$Report = ''
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root
$DirectorPy = Join-Path $Root 'scripts\audio_director.py'
if (-not (Test-Path -LiteralPath $DirectorPy)) { throw "缺少脚本: $DirectorPy" }

$pyArgs = @(
    '--ambient-mode', $AmbientMode,
    '--ambient-db', (Format-InvariantFloat $AmbientDb 2),
    '--dialogue-lufs', (Format-InvariantFloat $DialogueLufs 2),
    '--duck-ratio', (Format-InvariantFloat $DuckRatio 2),
    '--overlap-frames', "$OverlapFrames",
    '--ffmpeg', $cfg.FfmpegExe,
    '--ffprobe', $cfg.FfprobeExe,
    '--voices-dir', $cfg.VoicesDir
)
if ($cfg.BreezeExe) { $pyArgs += @('--breeze-exe', $cfg.BreezeExe) }
if ($cfg.BreezeModel) { $pyArgs += @('--breeze-model', $cfg.BreezeModel) }

if ($PrepGuidesDir) {
    if ([string]::IsNullOrWhiteSpace($Storyboard)) { throw '-PrepGuidesDir 需要提供 -Storyboard' }
    $sbAbs = Resolve-WorkbenchPath $Storyboard $Root
    if (-not (Test-Path -LiteralPath $sbAbs)) { throw "分镜表不存在: $sbAbs" }
    $pyArgs += @('--prep-guides-dir', (Resolve-WorkbenchPath $PrepGuidesDir $Root), '--storyboard', $sbAbs)
} else {
    $vAbs = Resolve-WorkbenchPath $Video $Root
    if ([string]::IsNullOrWhiteSpace($Video) -or -not (Test-Path -LiteralPath $vAbs)) { throw "视频不存在: $Video" }
    if ([string]::IsNullOrWhiteSpace($Out)) { throw '必须提供 -Out' }
    if ([string]::IsNullOrWhiteSpace($Storyboard) -and [string]::IsNullOrWhiteSpace($Cues)) {
        throw '必须提供 -Storyboard 或 -Cues'
    }
    $pyArgs += @('--video', $vAbs, '--out', (Resolve-WorkbenchPath $Out $Root))
    if ($Storyboard) { $pyArgs += @('--storyboard', (Resolve-WorkbenchPath $Storyboard $Root)) }
    if ($Cues) { $pyArgs += @('--cues', (Resolve-WorkbenchPath $Cues $Root)) }
}
if ($StemsDir) { $pyArgs += @('--stems-dir', (Resolve-WorkbenchPath $StemsDir $Root)) }
if ($Cpu) { $pyArgs += '--cpu' }

$run = Invoke-PythonJson -PythonExe $cfg.PythonExe -ScriptPath $DirectorPy -Arguments $pyArgs
if ($run.Stdout) { Write-Output $run.Stdout }
if ($run.ExitCode -ne 0) {
    $detail = if ($run.Stderr) { " | stderr: $($run.Stderr.Trim())" } else { '' }
    throw "Mix-DialogueAudio 失败 (exit=$($run.ExitCode))$detail"
}
if ($RunAudit -and -not $PrepGuidesDir) {
    $auditScript = Join-Path $Root 'Audit-Episode.ps1'
    if (-not (Test-Path -LiteralPath $auditScript)) { throw "缺少审片脚本: $auditScript" }
    $outAbs = Resolve-WorkbenchPath $Out $Root
    $auditArgs = @{ Video = $outAbs; Tone = $Tone; ExpectDialogue = $true }
    if ($Report) { $auditArgs.Report = (Resolve-WorkbenchPath $Report $Root) }
    Write-Host "=== Mix-DialogueAudio -RunAudit -> 自动执行交付总检 ===" -ForegroundColor Cyan
    & $auditScript @auditArgs
    exit $LASTEXITCODE
}
exit 0
