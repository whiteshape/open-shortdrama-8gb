<#
.SYNOPSIS
  首帧身份与人脸尺寸硬门禁（纯 CPU ONNX buffalo_l，每帧 ~2–4 s）：
  - 女方 ArcFace >= 0.62、男方 >= 0.62（纯侧颜加 -SideProfile 降至 0.42）
  - 人脸宽 < 80 px 判 UNMEASURABLE（不可测 -> 需拉近构图，exit 1）
  - 支持单图/多图（-Image）或整份分镜批量核验（-Storyboard）并导出 Markdown 留痕（-OutMd）

.EXAMPLE
  powershell -NoProfile -File .\Verify-FirstFrameIdentity.ps1 -Image .\assets\scenes\shot01.png
  powershell -NoProfile -File .\Verify-FirstFrameIdentity.ps1 -Storyboard .\storyboards\ep04.json -OutMd .\anchors-review.md
#>
param(
    [string]$Image = '',
    [string]$Storyboard = '',
    [string]$FemaleRefs = '',
    [string]$MaleRefs = '',
    [string[]]$Char = @(),
    [string]$ExpectedChars = '',
    [ValidateSet('auto', 'female', 'male', 'both')][string]$ExpectedRole = 'auto',
    [double]$MinFemaleSim = 0.62,
    [double]$MinMaleSim = 0.62,
    [int]$MinFacePx = 80,
    [switch]$SideProfile,
    [switch]$AllowSmallFace,
    [string]$OutMd = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root
$helper = Join-Path $Root 'scripts\verify_first_frame_identity.py'
if (-not (Test-Path -LiteralPath $helper)) { throw "缺少辅助脚本: $helper" }
if ([string]::IsNullOrWhiteSpace($Image) -and [string]::IsNullOrWhiteSpace($Storyboard)) {
    throw '请提供 -Image 或 -Storyboard'
}

$pyArgs = @(
    '--expected-role', $ExpectedRole,
    '--min-female-sim', (Format-InvariantFloat $MinFemaleSim 3),
    '--min-male-sim', (Format-InvariantFloat $MinMaleSim 3),
    '--min-face-px', "$MinFacePx"
)
if ($Image) {
    $resolvedImgs = @($Image -split ';' | ForEach-Object { $_.Trim().Trim("'").Trim('"') } | Where-Object { $_ } | ForEach-Object { Resolve-WorkbenchPath $_ $Root })
    $pyArgs += @('--images', ($resolvedImgs -join ';'))
}
if ($Storyboard) {
    $pyArgs += @('--storyboard', (Resolve-WorkbenchPath $Storyboard $Root))
}
if ($FemaleRefs) { $pyArgs += @('--female-refs', $FemaleRefs) }
if ($MaleRefs)   { $pyArgs += @('--male-refs', $MaleRefs) }
foreach ($cSpec in @($Char)) { if ($cSpec) { $pyArgs += @('--char', $cSpec) } }
if ($ExpectedChars)  { $pyArgs += @('--expected-chars', $ExpectedChars) }
if ($SideProfile)    { $pyArgs += '--side-profile' }
if ($AllowSmallFace) { $pyArgs += '--allow-small-face' }
if ($OutMd)          { $pyArgs += @('--out-md', (Resolve-WorkbenchPath $OutMd $Root)) }
if ($cfg.InsightFaceDir) { $pyArgs += @('--model-dir', $cfg.InsightFaceDir) }

$run = Invoke-PythonJson -PythonExe $cfg.PythonExe -ScriptPath $helper -Arguments $pyArgs
if ($Json) {
    if ($run.Stdout) { Write-Output $run.Stdout }
    exit $run.ExitCode
}
if ($null -eq $run.Data) {
    throw "verify_first_frame_identity.py 执行失败 (exit=$($run.ExitCode)): $($run.Stderr)"
}
$d = $run.Data
if ($d.PSObject.Properties['error'] -and $d.error) {
    throw "首帧身份门禁错误: $($d.error)"
}

Write-Host ''
Write-Host ("=== 首帧身份硬门禁 ({0}/{1} PASS | F>={2}, M>={3}, face_w>={4}px) ===" -f $d.passed, $d.total, $d.thresholds.min_female_sim, $d.thresholds.min_male_sim, $d.thresholds.min_face_px) -ForegroundColor Cyan
foreach ($r in $d.results) {
    $fStr = if ($r.female) { "F=$($r.female.female_sim) ($($r.female.w)px)" } else { 'F=-' }
    $mStr = if ($r.male)   { "M=$($r.male.male_sim) ($($r.male.w)px)" }   else { 'M=-' }
    $note = (@($r.fails) + @($r.warns)) -join '; '
    $col  = switch ($r.status) { 'PASS' { 'Green' } 'UNMEASURABLE' { 'Yellow' } default { 'Red' } }
    Write-Host ("  [{0,-12}] {1,-8} {2,-32} {3,-20} {4,-20} {5}" -f $r.status, $r.label, $r.image, $fStr, $mStr, $note) -ForegroundColor $col
}
if ($OutMd) { Write-Host ("Markdown 报告已写入: {0}" -f (Resolve-WorkbenchPath $OutMd $Root)) -ForegroundColor Cyan }
Write-Host ''
exit $(if ($d.ok) { 0 } else { 1 })
