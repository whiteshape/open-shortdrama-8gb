<#
.SYNOPSIS
  三层分级垃圾清理脚本（Tier 2 单集结项封箱 / Tier 3 周期巡检）：
  默认仅预演列出清单（DryRun），加 -Apply 才执行删除，绝不触碰 models/、assets/、backups/、最终成片、segNN.mp4 源段与审计报告。

.EXAMPLE
  .\Clean-JobIntermediates.ps1 -All -IncludeExtras
  .\Clean-JobIntermediates.ps1 -All -ExcludeJob active-job -IncludeExtras -Apply
  .\Clean-JobIntermediates.ps1 -All -IncludeExtras -Apply
#>
param(
    [string]$Job = '',
    [switch]$All,
    [string[]]$ExcludeJob = @(),
    [switch]$IncludeExtras,
    [switch]$KeepStitched,
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root
$jobsRoot = Join-Path $Root 'output\H3\jobs'

$targets = @()
if ($All) {
    $targets = @(Get-ChildItem -LiteralPath $jobsRoot -Directory -ErrorAction SilentlyContinue)
} elseif ($Job) {
    $p = Join-Path $jobsRoot $Job
    if (-not (Test-Path -LiteralPath $p)) { throw "任务目录不存在: $p" }
    $targets = @(Get-Item -LiteralPath $p)
} else {
    throw "请给 -Job <名字> 或 -All"
}

$deadTempPattern = '^(raw-.*\.mp4|up-raw-.*\.mp4|up-sv-.*\.mp4|.*\.part\.mp4)$'
$heavyCachePattern = '^seg\d+-1080p\.mp4$'
$totalFreedBytes = [int64]0
$rows = @()

function Remove-FilesTracked([object[]]$FilesList) {
    $freed = [int64]0
    foreach ($f in @($FilesList)) {
        if (-not $f -or -not (Test-Path -LiteralPath $f.FullName)) { continue }
        $sz = [int64]$f.Length
        try {
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
            $freed += $sz
        } catch {
            Write-Warning ("跳过占用文件: {0} ({1})" -f $f.FullName, $_.Exception.Message)
        }
    }
    return $freed
}

foreach ($dir in $targets) {
    $isExcluded = $ExcludeJob -contains $dir.Name
    $allFiles = @(Get-ChildItem -LiteralPath $dir.FullName -File -ErrorAction SilentlyContinue)
    $hasFinal  = @($allFiles | Where-Object { $_.Name -like '*-final-1080p.mp4' -or $_.Name -like '*-master-1080p.mp4' -or $_.Name -like '*-FINAL-*.mp4' }).Count -gt 0
    $hasMaster = @($allFiles | Where-Object { $_.Name -like '*-master-1080p.mp4' -or $_.Name -like '*-FINAL-*.mp4' }).Count -gt 0

    $toDelete = New-Object System.Collections.ArrayList
    foreach ($f in @($allFiles | Where-Object { $_.Name -match $deadTempPattern })) {
        [void]$toDelete.Add($f)
    }
    if ($hasFinal -and -not $isExcluded) {
        foreach ($f in @($allFiles | Where-Object { $_.Name -match $heavyCachePattern })) {
            [void]$toDelete.Add($f)
        }
        if (-not $KeepStitched) {
            foreach ($f in @($allFiles | Where-Object { $_.Name -like '*-stitched-*.mp4' })) {
                [void]$toDelete.Add($f)
            }
        }
        if ($hasMaster) {
            $unmixedExact = "$($dir.Name)-final-1080p.mp4"
            foreach ($f in @($allFiles | Where-Object { $_.Name -ceq $unmixedExact })) {
                [void]$toDelete.Add($f)
            }
        }
        $gDir = Join-Path $dir.FullName 'guide-audios'
        if (Test-Path -LiteralPath $gDir) {
            foreach ($f in @(Get-ChildItem -LiteralPath $gDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '_(raw|norm|clean)\.wav$' })) {
                [void]$toDelete.Add($f)
            }
        }
    }

    if ($toDelete.Count -eq 0) { continue }
    $mb = [math]::Round((($toDelete | Measure-Object Length -Sum).Sum / 1MB), 1)
    $rows += [pscustomobject]@{
        Scope = "job:$($dir.Name)"
        Protected = if ($isExcluded) { 'active-cache-kept' } else { '' }
        Files = $toDelete.Count
        MB = $mb
    }
    if ($Apply) {
        $totalFreedBytes += (Remove-FilesTracked $toDelete.ToArray())
    }
}

if ($IncludeExtras) {
    $benchDir = Join-Path $Root 'jobs\bench'
    if (Test-Path -LiteralPath $benchDir) {
        $frameDirs = @(Get-ChildItem -LiteralPath $benchDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'frames$' })
        $fList = @()
        foreach ($fd in $frameDirs) { $fList += @(Get-ChildItem -LiteralPath $fd.FullName -Recurse -File -ErrorAction SilentlyContinue) }
        if ($fList.Count -gt 0) {
            $mb = [math]::Round((($fList | Measure-Object Length -Sum).Sum / 1MB), 1)
            $rows += [pscustomobject]@{ Scope = 'extra:jobs\bench\*-frames'; Protected = 'sheets-kept'; Files = $fList.Count; MB = $mb }
            if ($Apply) {
                $totalFreedBytes += (Remove-FilesTracked $fList)
                foreach ($fd in $frameDirs) { Remove-Item -LiteralPath $fd.FullName -Recurse -Force -ErrorAction SilentlyContinue }
            }
        }
    }
    $tempDir = Join-Path $Root 'temp'
    if (Test-Path -LiteralPath $tempDir) {
        $tFiles = @(Get-ChildItem -LiteralPath $tempDir -Recurse -File -ErrorAction SilentlyContinue)
        if ($tFiles.Count -gt 0) {
            $mb = [math]::Round((($tFiles | Measure-Object Length -Sum).Sum / 1MB), 1)
            $rows += [pscustomobject]@{ Scope = 'extra:temp'; Protected = ''; Files = $tFiles.Count; MB = $mb }
            if ($Apply) {
                $totalFreedBytes += (Remove-FilesTracked $tFiles)
                Get-ChildItem -LiteralPath $tempDir -Directory -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
    if ($cfg.ImageGenOutputs) {
        $qwenRefOut = Join-Path $cfg.ImageGenOutputs 'Qwen21-Ref'
        if (Test-Path -LiteralPath $qwenRefOut) {
            $qFiles = @(Get-ChildItem -LiteralPath $qwenRefOut -Recurse -File -ErrorAction SilentlyContinue)
            if ($qFiles.Count -gt 0) {
                $mb = [math]::Round((($qFiles | Measure-Object Length -Sum).Sum / 1MB), 1)
                $rows += [pscustomobject]@{ Scope = 'extra:image-outputs\Qwen21-Ref'; Protected = 'assets-kept'; Files = $qFiles.Count; MB = $mb }
                if ($Apply) {
                    $totalFreedBytes += (Remove-FilesTracked $qFiles)
                }
            }
        }
    }
}

$rows | Sort-Object MB -Descending | Format-Table -AutoSize
$sumMB = [math]::Round((($rows | Measure-Object MB -Sum).Sum), 1)
$freedMB = [math]::Round(($totalFreedBytes / 1MB), 1)

if ($Apply) {
    $driveRoot = [IO.Path]::GetPathRoot($Root)
    $driveName = $driveRoot.TrimEnd('\', ':')
    $drv = Get-PSDrive -Name $driveName -ErrorAction SilentlyContinue
    $freeTxt = if ($drv -and $null -ne $drv.Free) { ("当前 {0} 盘剩余 {1:N2} GiB" -f $driveName, ($drv.Free / 1GB)) } else { '' }
    Write-Host ("清理完成：已释放 {0:N1} MB（约 {1:N2} GB）{2}" -f $freedMB, ($freedMB / 1024.0), $(if ($freeTxt) { "，$freeTxt" } else { '' })) -ForegroundColor Green
} else {
    Write-Host ("预演完成：预计可释放 {0:N1} MB（约 {1:N2} GB）—— 加 -Apply 才执行删除" -f $sumMB, ($sumMB / 1024.0)) -ForegroundColor Yellow
}
