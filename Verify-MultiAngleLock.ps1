<#
.SYNOPSIS
  多角度/跨镜头锁脸一致性验证工具（3.1 验收门禁）：
  - 计算每个角度或片段对参考图库的 ArcFace 相似度，以及 N×N 跨角度互算矩阵
  - 硬门槛默认 >= 0.75，可选生成带分数标注的可视化拼图（-SheetOut）
  - 全部通过退出码 0，任一角度低于阈值退出码 1

.EXAMPLE
  powershell -NoProfile -File .\Verify-MultiAngleLock.ps1 -Ref .\assets\ref_front.png -Targets .\assets\6-angles -Threshold 0.75 -SheetOut .\sheet.png
#>
param(
    [Parameter(Mandatory = $true)][string]$Ref,
    [Parameter(Mandatory = $true)][string]$Targets,
    [double]$Threshold = 0.75,
    [int]$Frames = 8,
    [string]$SheetOut = '',
    [string]$ModelDir = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root
$Helper = Join-Path $Root 'scripts\verify_multi_angle.py'
if (-not (Test-Path -LiteralPath $Helper)) { throw "缺少脚本: $Helper" }

$pyArgs = @('--ref', $Ref, '--targets', $Targets, '--threshold', (Format-InvariantFloat $Threshold 3), '--frames', "$Frames")
if ($SheetOut) { $pyArgs += @('--sheet-out', $SheetOut) }
if ($ModelDir) { $pyArgs += @('--model-dir', $ModelDir) } elseif ($cfg.InsightFaceDir) { $pyArgs += @('--model-dir', $cfg.InsightFaceDir) }

$run = Invoke-PythonJson -PythonExe $cfg.PythonExe -ScriptPath $Helper -Arguments $pyArgs
if ([string]::IsNullOrWhiteSpace($run.Stdout)) {
    throw "verify_multi_angle.py 无 JSON 输出 (exit=$($run.ExitCode)): $($run.Stderr)"
}
if ($Json) {
    Write-Output $run.Stdout
    exit $run.ExitCode
}

$res = $run.Data
if ($null -eq $res) { throw "无法解析 verify_multi_angle.py JSON: $($run.Stdout)" }
$color = if ($res.ok) { 'Green' } else { 'Red' }
Write-Host ''
Write-Host ("=== 多角度锁脸验证 ({0}) ===" -f $(if ($res.ok) { 'PASS' } else { 'FAIL' })) -ForegroundColor $color
Write-Host ("阈值 >= {0} | 目标数={1} | vs参考: mean={2}, min={3} | 跨角度互算: mean={4}, min={5}" -f `
    $res.threshold, $res.target_count, $res.mean_vs_ref, $res.min_vs_ref, $res.mean_pairwise, $res.min_pairwise)
$res.items | Format-Table -AutoSize `
    @{ Label = '角度/目标'; Expression = { $_.name } },
    @{ Label = 'vs参考 ArcFace'; Expression = { $_.vs_ref } },
    @{ Label = '判定'; Expression = { if ($_.pass_ref) { 'PASS' } else { 'FAIL' } } }
if ($res.sheet_out) { Write-Host ("对比拼图: {0}" -f $res.sheet_out) -ForegroundColor Cyan }
exit $run.ExitCode
