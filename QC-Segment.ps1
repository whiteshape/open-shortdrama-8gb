<#
.SYNOPSIS
  对单段或整集 mp4 执行分辨率归一化 + 色调自适应五项质检（黑帧/卡帧/归一化中心ROI锐度/音轨响度/色温R-B），
  输出 qc-report.json + qc-report.csv，控制台一行一段，存在 FAIL 返回退出码 1。

.EXAMPLE
  powershell -NoProfile -File .\QC-Segment.ps1 -Path .\output\H3\jobs\demo -Tone airy
  powershell -NoProfile -File .\QC-Segment.ps1 -Path ".\a.mp4;.\b.mp4" -Tone neutral -MinVolumeDb -42
#>
param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string]$OutDir = '',
    [int]$Samples = 24,
    [ValidateSet('auto', 'airy', 'neutral', 'warm', 'night')][string]$Tone = 'auto',
    [double]$SharpFloor = 30.0,
    [double]$MinVolumeDb = -30.0,
    [switch]$AllowSilent
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root
$helper = Join-Path $Root 'scripts\qc_video_metrics.py'
if (-not (Test-Path -LiteralPath $helper)) { throw "缺少辅助脚本: $helper" }

$files = @()
$rawParts = @($Path -split ';' | ForEach-Object { $_.Trim().Trim("'").Trim('"') } | Where-Object { $_ })
foreach ($p in $rawParts) {
    $abs = Resolve-WorkbenchPath $p $Root
    if (-not (Test-Path -LiteralPath $abs)) { throw "路径不存在: $abs" }
    if (Test-Path -LiteralPath $abs -PathType Container) {
        $segs = @(Get-ChildItem -LiteralPath $abs -Filter 'seg*-1080p.mp4' | Where-Object { $_.Name -match '^seg\d+-1080p\.mp4$' } | Sort-Object Name)
        if ($segs.Count -eq 0) {
            $segs = @(Get-ChildItem -LiteralPath $abs -Filter 'seg*.mp4' | Where-Object { $_.Name -match '^seg\d+\.mp4$' } | Sort-Object Name)
        }
        if ($segs.Count -eq 0) {
            $segs = @(Get-ChildItem -LiteralPath $abs -Filter '*.mp4' | Sort-Object Name)
        }
        $files += @($segs | ForEach-Object { $_.FullName })
        if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = $abs }
    } else {
        $files += $abs
        if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = Split-Path -Parent $abs }
    }
}
if ($files.Count -eq 0) { throw "未找到可检 mp4: $Path" }
$null = New-Item -ItemType Directory -Path $OutDir -Force

$pyArgs = @(
    '--files', ($files -join ';'),
    '--ffmpeg', $cfg.FfmpegExe,
    '--samples', "$Samples",
    '--tone', $Tone,
    '--sharp-floor', (Format-InvariantFloat $SharpFloor 2),
    '--min-vol-db', (Format-InvariantFloat $MinVolumeDb 2)
)
if ($AllowSilent) { $pyArgs += '--allow-silent' }

$run = Invoke-PythonJson -PythonExe $cfg.PythonExe -ScriptPath $helper -Arguments $pyArgs
if ($run.ExitCode -ne 0 -or $null -eq $run.Data) {
    throw "qc_video_metrics.py 失败 (exit=$($run.ExitCode)): $($run.Stderr)"
}
$res = $run.Data

$jsonPath = Join-Path $OutDir 'qc-report.json'
$csvPath = Join-Path $OutDir 'qc-report.csv'
[IO.File]::WriteAllText($jsonPath, $run.Stdout, [Text.UTF8Encoding]::new($false))

$csvRows = @()
foreach ($s in $res.segments) {
    $volStr = if ($s.has_audio -and $null -ne $s.mean_volume_db) { ('{0:F1}dB' -f $s.mean_volume_db) } else { 'NO_AUDIO' }
    $note = (@($s.fails) + @($s.warns)) -join '; '
    $line = "{0,-24} {1,-4}  sharpN {2,5:F1} (raw {3,5:F1})  mad {4,4:F2}  Y {5,5:F1}  R-B {6,5:F1}  vol {7,8}" -f `
        $s.name, $s.status, $s.sharpness_roi, $s.sharpness_raw, $s.mad_median, $s.mean_y, $s.mean_rb, $volStr
    if ($note) { $line += "  [$note]" }
    $color = switch ($s.status) { 'PASS' { 'Green' } 'WARN' { 'Yellow' } default { 'Red' } }
    Write-Host $line -ForegroundColor $color

    $csvRows += [pscustomobject]@{
        name = $s.name
        status = $s.status
        resolution = ("{0}x{1}" -f $s.width, $s.height)
        sharpness_norm480 = $s.sharpness_roi
        sharpness_raw = $s.sharpness_raw
        sharp_threshold = $s.sharp_threshold
        mad_median = $s.mad_median
        mean_y = $s.mean_y
        mean_rb = $s.mean_rb
        tone = $s.tone
        has_audio = $s.has_audio
        mean_volume_db = $s.mean_volume_db
        max_consecutive_black = $s.max_consecutive_black
        issues = $note
        file = $s.file
    }
}
$csvRows | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding utf8
Write-Host ("QC 报告 (tone={0}): {1} | {2}" -f $Tone, $jsonPath, $csvPath) -ForegroundColor Cyan

if ($res.has_fail) { exit 1 }
exit 0
