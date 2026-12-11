<#
.SYNOPSIS
  单集一致性总检脚本（自动化交付门禁）：
  检查音画同步 |A-V|<20ms、480p归一化锐度、6Hz顿挫、色温R-B、亮度Y、
  续写接缝连续性 (|dY|<2 & |dR-B|<2)、广播级音频/去底噪 (floor<=-32dB & SNR>=12dB)、
  以及各主角多角度 ArcFace 锁脸一致性。输出总表与 Markdown/JSON，不合格返回 exit 1。

.EXAMPLE
  powershell -NoProfile -File .\Audit-Episode.ps1 -Video .\output\H3\jobs\demo\demo-master-1080p.mp4 -ExpectDialogue
#>
param(
    [Parameter(Mandatory = $true)][string]$Video,
    [string]$Report = '',
    [ValidateSet('airy', 'neutral', 'warm', 'night')][string]$Tone = 'airy',
    [string[]]$Characters = @(),
    [double]$FaceThreshold = 0.75,
    [string]$SeamFrames = '',
    [string]$ModelDir = '',
    [switch]$ExpectDialogue,
    [string]$MdOut = '',
    [string]$JsonOut = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root
$Helper = Join-Path $Root 'scripts\episode_audit.py'
if (-not (Test-Path -LiteralPath $Helper)) { throw "缺少脚本: $Helper" }

$vAbs = Resolve-WorkbenchPath $Video $Root
if (-not (Test-Path -LiteralPath $vAbs)) { throw "视频不存在: $vAbs" }
if ([string]::IsNullOrWhiteSpace($Report)) {
    $autoRep = Join-Path (Split-Path -Parent $vAbs) 'pipeline-report.json'
    if (Test-Path -LiteralPath $autoRep) { $Report = $autoRep }
}

$pyArgs = @(
    '--video', $vAbs,
    '--tone', $Tone,
    '--face-thresh', (Format-InvariantFloat $FaceThreshold 3),
    '--ffmpeg', $cfg.FfmpegExe,
    '--ffprobe', $cfg.FfprobeExe
)
if ($ModelDir) { $pyArgs += @('--model-dir', $ModelDir) } elseif ($cfg.InsightFaceDir) { $pyArgs += @('--model-dir', $cfg.InsightFaceDir) }
if ($Report) { $pyArgs += @('--report', (Resolve-WorkbenchPath $Report $Root)) }
if ($SeamFrames) { $pyArgs += @('--seam-frames', $SeamFrames) }
if ($ExpectDialogue) { $pyArgs += '--expect-dialogue' }
if ($MdOut) { $pyArgs += @('--md-out', (Resolve-WorkbenchPath $MdOut $Root)) }
if ($JsonOut) { $pyArgs += @('--json-out', (Resolve-WorkbenchPath $JsonOut $Root)) }
foreach ($rawC in $Characters) {
    if ([string]::IsNullOrWhiteSpace($rawC)) { continue }
    $parts = [regex]::Split($rawC, '\|+|,(?=[^=,;\\/:]+=)')
    foreach ($c in $parts) {
        $ct = $c.Trim()
        if ($ct) { $pyArgs += @('--char', $ct) }
    }
}

$run = Invoke-PythonJson -PythonExe $cfg.PythonExe -ScriptPath $Helper -Arguments $pyArgs
if ([string]::IsNullOrWhiteSpace($run.Stdout)) {
    throw "episode_audit.py 无 JSON 输出 (exit=$($run.ExitCode)): $($run.Stderr)"
}
if ($Json) {
    Write-Output $run.Stdout
    exit $run.ExitCode
}

$res = $run.Data
if ($null -eq $res) { throw "无法解析 episode_audit.py JSON: $($run.Stdout)" }
$hdrCol = switch ($res.overall) { 'PASS' { 'Green' } 'WARN' { 'Yellow' } default { 'Red' } }
Write-Host ''
Write-Host ("================ 单集一致性总检 [{0}] : {1} ================" -f $res.overall, [IO.Path]::GetFileName($vAbs)) -ForegroundColor $hdrCol
foreach ($g in $res.gates) {
    $col = switch ($g.status) { 'PASS' { 'Green' } 'WARN' { 'Yellow' } default { 'Red' } }
    Write-Host ("  [{0,-4}] {1,-24} | 实测: {2,-36} | 标准: {3} {4}" -f $g.status, $g.gate, $g.value, $g.target, $(if ($g.detail) { "($($g.detail))" } else { '' })) -ForegroundColor $col
}
Write-Host ''
exit $run.ExitCode
