<#
.SYNOPSIS
  基于 buffalo_l (det_10g + 2d106det fallback + w600k_r50 512维 ArcFace) 量化人脸相似度。
  支持单图、多角度参考图库（用分号分隔或传目录）以及 mp4 视频均匀抽帧；双人镜头请加 -BestMatch。

.EXAMPLE
  powershell -NoProfile -File .\Measure-FaceSimilarity.ps1 -Ref .\assets\ref_front.png -Target .\output\shot.png
  powershell -NoProfile -File .\Measure-FaceSimilarity.ps1 -Ref ".\ref1.png;.\ref2.png" -Video .\out.mp4 -BestMatch
#>
param(
    [string]$Ref = '',
    [Alias('Video')][Parameter(Mandatory = $true)][string]$Target,
    [int]$Frames = 10,
    [int]$FaceIndex = 0,
    [string]$ModelDir = '',
    [switch]$BestMatch,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root
$helper = Join-Path $Root 'scripts\face_sim_onnx.py'
if (-not (Test-Path -LiteralPath $helper)) { throw "缺少辅助脚本: $helper" }

if ([string]::IsNullOrWhiteSpace($Ref)) {
    if ($cfg.MaleRefs.Count -gt 0) {
        $Ref = $cfg.MaleRefs -join ';'
    } else {
        throw '必须提供 -Ref 参数（或在 workbench.config.json 的 characters.male_refs 中配置默认参考图）'
    }
}

$refResolved = @($Ref -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | ForEach-Object {
    $rp = Resolve-WorkbenchPath $_ $Root
    if (-not (Test-Path -LiteralPath $rp)) { throw "参考路径不存在: $rp" }
    $rp
}) -join ';'
$tgtAbs = Resolve-WorkbenchPath $Target $Root
if (-not (Test-Path -LiteralPath $tgtAbs)) { throw "目标路径不存在: $tgtAbs" }
$faceMode = if ($BestMatch) { 'best_match' } else { 'index' }

$pyArgs = @('--ref', $refResolved, '--target', $tgtAbs, '--frames', "$Frames", '--face-mode', $faceMode, '--face-index', "$FaceIndex")
if ($ModelDir) { $pyArgs += @('--model-dir', $ModelDir) } elseif ($cfg.InsightFaceDir) { $pyArgs += @('--model-dir', $cfg.InsightFaceDir) }

$run = Invoke-PythonJson -PythonExe $cfg.PythonExe -ScriptPath $helper -Arguments $pyArgs
if ($run.ExitCode -ne 0 -or $null -eq $run.Data) {
    throw "face_sim_onnx.py 失败 (exit=$($run.ExitCode)): $($run.Stderr)"
}

if ($Json) {
    Write-Output $run.Stdout
    return
}

$res = $run.Data
$verdictCn = switch ($res.verdict) {
    'SAME_PERSON' { '同人 (>=0.75)' }
    'SIMILAR'     { '相似 (0.55-0.75)' }
    'DIFFERENT'   { '不同人 (<0.55)' }
    default       { '未检出人脸' }
}

Write-Host ''
Write-Host ("=== 人脸相似度报告 ({0}) ===" -f [IO.Path]::GetFileName($tgtAbs)) -ForegroundColor Cyan
Write-Host ("参考库 : {0} 张 ({1})" -f $res.ref_count, $res.ref)
Write-Host ("目标   : {0}" -f $res.target)
Write-Host ("模式   : {0} (FaceIndex={1}) | 采样={2} | 有效={3} | 失败={4} ({5}%) | 2d106兜底={6}" -f `
    $res.face_mode, $res.face_index, $res.samples_total, $res.samples_valid, $res.fail_count, $res.fail_rate_pct, $res.fallback_count)
$vCol = switch ($res.verdict) { 'SAME_PERSON' { 'Green' } 'SIMILAR' { 'Yellow' } default { 'Red' } }
Write-Host ("统计   : mean={0} | min={1} | max={2} | 判读={3}" -f $res.mean, $res.min, $res.max, $verdictCn) -ForegroundColor $vCol
if ($res.warning) { Write-Host ("警告   : {0}" -f $res.warning) -ForegroundColor Yellow }
if ($res.frames) {
    $res.frames | Format-Table -AutoSize `
        @{ Label = '帧'; Expression = { $_.frame } },
        @{ Label = '时间(s)'; Expression = { $_.time_s } },
        @{ Label = 'Cosine'; Expression = { if ($null -ne $_.cosine) { '{0:F4}' -f $_.cosine } else { '-' } } },
        @{ Label = '人脸数'; Expression = { $_.faces_detected } },
        @{ Label = '2d106兜底'; Expression = { $_.fallback_2d106 } }
}
