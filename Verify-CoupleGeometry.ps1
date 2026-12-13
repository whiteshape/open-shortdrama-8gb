<#
.SYNOPSIS
  双人关键帧硬性角色比例与锁脸验收门禁（支持任意服装颜色的自适应 YCrCb 肤色肩颈检测）。
  校验四项硬指标（默认值来自 workbench.config.json，可按需覆盖）：
    1. 身高差 eye_delta_ratio ∈ [0.15, 0.38]（近乎平视，禁止巨人/落差过大）
    2. 男主肩颈比例 male_neck_ratio <= 0.42（禁止拉长脖子）
    3. 同框头身比 face_scale_ratio ∈ [0.80, 1.15]
    4. ArcFace 锁脸 male_sim >= 0.72 & female_sim >= 0.72（单人与双人模式均强制校验）
#>
param(
    [Parameter(Mandatory = $true)][string[]]$Image,
    [string]$MaleRef = '',
    [string]$FemaleRef = '',
    [string]$ModelDir = '',
    [switch]$SingleMale,
    [double]$EyeMin = -1.0,
    [double]$EyeMax = -1.0,
    [double]$NeckMax = -1.0,
    [double]$ScaleMin = -1.0,
    [double]$ScaleMax = -1.0,
    [double]$SimMin = -1.0,
    [switch]$RequireNeck,
    [switch]$CloseUpMode,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root

$sc = Join-Path $Root 'scripts\verify_couple_geometry.py'
if (-not (Test-Path -LiteralPath $sc)) { throw "缺少脚本: $sc" }

$eMin = if ($EyeMin -ge 0) { $EyeMin } else { $cfg.Geometry.EyeDeltaMin }
$eMax = if ($EyeMax -ge 0) { $EyeMax } else { $cfg.Geometry.EyeDeltaMax }
$nMax = if ($NeckMax -ge 0) { $NeckMax } else { $cfg.Geometry.MaleNeckMax }
$sMin = if ($ScaleMin -ge 0) { $ScaleMin } else { $cfg.Geometry.FaceScaleMin }
$sMax = if ($ScaleMax -ge 0) { $ScaleMax } else { $cfg.Geometry.FaceScaleMax }
$simM = if ($SimMin -ge 0) { $SimMin } else { $cfg.Geometry.SimMin }

$argList = @()
if ($MaleRef) { $argList += @('--male-ref', $MaleRef) }
if ($FemaleRef) { $argList += @('--female-ref', $FemaleRef) }
if ($ModelDir) { $argList += @('--model-dir', $ModelDir) } elseif ($cfg.InsightFaceDir) { $argList += @('--model-dir', $cfg.InsightFaceDir) }
if ($SingleMale) { $argList += '--single-male' }
if ($RequireNeck) { $argList += '--require-neck' }
if ($CloseUpMode) { $argList += '--skip-standing-geometry' }
$argList += @(
    '--eye-min', (Format-InvariantFloat $eMin 3),
    '--eye-max', (Format-InvariantFloat $eMax 3),
    '--neck-max', (Format-InvariantFloat $nMax 3),
    '--scale-min', (Format-InvariantFloat $sMin 3),
    '--scale-max', (Format-InvariantFloat $sMax 3),
    '--sim-min', (Format-InvariantFloat $simM 3)
)
if ($Json) { $argList += '--json' }
$argList += @($Image | ForEach-Object { Resolve-WorkbenchPath $_ $Root })

$res = Invoke-PythonJson -PythonExe $cfg.PythonExe -ScriptPath $sc -Arguments $argList
if ($res.Stdout) { Write-Output $res.Stdout }
elseif ($res.Stderr) { Write-Error $res.Stderr }
exit $res.ExitCode
