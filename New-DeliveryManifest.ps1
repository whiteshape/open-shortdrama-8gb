<#
.SYNOPSIS
  多作业拼接交付账目清单生成器（0 GPU，纯 CPU ffprobe + meta.json 核账）：
  自动逐段追溯交付成片的真实来源 job、段号、净帧数、首帧路径与 SHA-256、参考图路径，
  核对 ffprobe 实片总帧数是否与源分段总和一致，并与声明分镜 JSON 交叉对账（杜绝 A 少 158f / B 多 158f 总账凑巧相等）。

.EXAMPLE
  powershell -NoProfile -File .\New-DeliveryManifest.ps1 `
    -DeliverVideo .\output\H3\deliver\EP04-A-final-1080p.mp4 `
    -Sources "output\H3\jobs\ep04-A:1..6;output\H3\jobs\ep04-A-append:1..2" `
    -Storyboard .\storyboards\ep04-after-class-v4-A.json `
    -Out .\output\H3\deliver\DELIVERY-MANIFEST-A.md
#>
param(
    [Parameter(Mandatory = $true)][Alias('Video')][string]$DeliverVideo,
    [string]$Sources = '',
    [string]$Storyboard = '',
    [Alias('OutMd')][string]$Out = '',
    [int]$OverlapFrames = 5
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root
$helperPy = Join-Path $Root 'scripts\pipeline_helpers.py'

$videoAbs = Resolve-WorkbenchPath $DeliverVideo $Root
if (-not (Test-Path -LiteralPath $videoAbs)) { throw "交付视频不存在: $videoAbs" }
if ([string]::IsNullOrWhiteSpace($Out)) {
    $Out = Join-Path (Split-Path -Parent $videoAbs) ("DELIVERY-MANIFEST-{0}.md" -f [IO.Path]::GetFileNameWithoutExtension($videoAbs))
} else {
    $Out = Resolve-WorkbenchPath $Out $Root
}

$vProbe = Invoke-PythonJson -PythonExe $cfg.PythonExe -ScriptPath $helperPy -Arguments @('probe', '--ffprobe', $cfg.FfprobeExe, '--file', $videoAbs)
if ($vProbe.ExitCode -ne 0 -or $null -eq $vProbe.Data) { throw "ffprobe 探测失败: $videoAbs" }
$actualFrames = [int]$vProbe.Data.frames
$actualDur    = [double]$vProbe.Data.video_duration_s
$actualRes    = "$($vProbe.Data.width)x$($vProbe.Data.height)"

# Parse Sources: "jobDir1:1..6;jobDir2:1,2" or auto-discover matching jobs under output\H3\jobs when -Sources omitted
$rows = @()
$sumRawFrames = 0
if ([string]::IsNullOrWhiteSpace($Sources)) {
    $jobsRoot = Join-Path $Root 'output\H3\jobs'
    $vStem = [IO.Path]::GetFileNameWithoutExtension($videoAbs)
    $autoParts = @()
    if (Test-Path -LiteralPath $jobsRoot) {
        $allJobs = @(Get-ChildItem -LiteralPath $jobsRoot -Directory | Where-Object { $_.Name -notmatch '^_' } | Sort-Object Name)
        if ($vStem -match '^(ep\d+)-([A-Za-z])(?:-|$)') {
            $epTag = $Matches[1].ToLowerInvariant()
            $partTag = $Matches[2].ToUpperInvariant()
            $matched = @($allJobs | Where-Object { $_.Name -match "(?i)^$epTag-.*-$partTag($|-)" })
            foreach ($mj in $matched) { $autoParts += $mj.FullName }
        } else {
            $cleanStem = ($vStem -replace '-(final|master)-1080p$', '')
            $matched = @($allJobs | Where-Object { $_.Name -ieq $cleanStem })
            foreach ($mj in $matched) { $autoParts += $mj.FullName }
        }
    }
    if ($autoParts.Count -eq 0) { throw "未传 -Sources 且未能从 output\H3\jobs 自动推断来源作业（视频：$vStem）" }
    $Sources = ($autoParts -join ';')
}
$rawParts = @($Sources -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
foreach ($part in $rawParts) {
    $jobSpec = $part
    $segSpec = ''
    if ($part -match '^(.+):([0-9.,\-]+)$') {
        $jobSpec = $Matches[1]
        $segSpec = $Matches[2]
    }
    $jobDir = Resolve-WorkbenchPath $jobSpec $Root
    if (-not (Test-Path -LiteralPath $jobDir)) { throw "源作业目录不存在: $jobDir" }
    $jobName = Split-Path -Leaf $jobDir
    $segIds = @()
    if ($segSpec) {
        foreach ($tok in ($segSpec -split ',')) {
            if ($tok -match '^(\d+)\.\.(\d+)$') {
                for ($n = [int]$Matches[1]; $n -le [int]$Matches[2]; $n++) { $segIds += $n }
            } elseif ($tok -match '^(\d+)-(\d+)$') {
                for ($n = [int]$Matches[1]; $n -le [int]$Matches[2]; $n++) { $segIds += $n }
            } elseif ($tok -match '^\d+$') {
                $segIds += [int]$tok
            }
        }
    } else {
        $segIds = @(Get-ChildItem -LiteralPath $jobDir -Filter 'seg*.mp4' | Where-Object { $_.Name -match '^seg(\d+)\.mp4$' } | Sort-Object Name | ForEach-Object { [int]([IO.Path]::GetFileNameWithoutExtension($_.Name) -replace '\D', '') })
    }

    $jobJsonPath = Join-Path $Root ("jobs\{0}.json" -f $jobName)
    $jobDef = $null
    if (Test-Path -LiteralPath $jobJsonPath) {
        try { $jobDef = Get-Content -LiteralPath $jobJsonPath -Raw -Encoding utf8 | ConvertFrom-Json } catch { $jobDef = $null }
    }

    foreach ($sid in $segIds) {
        $segMp4  = Join-Path $jobDir ("seg{0:D2}.mp4" -f $sid)
        $segMeta = Join-Path $jobDir ("seg{0:D2}.meta.json" -f $sid)
        if (-not (Test-Path -LiteralPath $segMp4)) { throw "缺少源段文件: $segMp4" }
        $sp = Invoke-PythonJson -PythonExe $cfg.PythonExe -ScriptPath $helperPy -Arguments @('probe', '--ffprobe', $cfg.FfprobeExe, '--file', $segMp4)
        $sf = if ($sp.ExitCode -eq 0 -and $sp.Data) { [int]$sp.Data.frames } else { 0 }
        $ffPath = '-'; $ffSha = '-'; $refsStr = '-'; $unet = '-'
        if (Test-Path -LiteralPath $segMeta) {
            $m = Get-Content -LiteralPath $segMeta -Raw -Encoding utf8 | ConvertFrom-Json
            $fullFfSha = if ($m.PSObject.Properties['first_frame_sha256'] -and $m.first_frame_sha256) { ([string]$m.first_frame_sha256).ToLowerInvariant() } else { '' }
            $fullRefsSha = if ($m.PSObject.Properties['seg_ref_images_sha256'] -and $m.seg_ref_images_sha256) { ([string]$m.seg_ref_images_sha256).ToLowerInvariant() } else { '' }
            if ($m.PSObject.Properties['first_frame_path'] -and $m.first_frame_path) {
                $ffPath = [IO.Path]::GetFileName([string]$m.first_frame_path)
            }
            if ($fullFfSha) { $ffSha = $fullFfSha.Substring(0, [math]::Min(12, $fullFfSha.Length)) }
            if ($m.PSObject.Properties['seg_ref_images_paths'] -and $m.seg_ref_images_paths) {
                $refsStr = (@($m.seg_ref_images_paths) | ForEach-Object { [IO.Path]::GetFileName([string]$_) }) -join ', '
            } elseif ($fullRefsSha) {
                $refsStr = 'sha:' + $fullRefsSha.Substring(0, [math]::Min(12, $fullRefsSha.Length))
            }
            # Legacy meta fallback: verify jobs/<jobName>.json paths against recorded SHA-256
            if ($null -ne $jobDef -and $jobDef.PSObject.Properties['segments']) {
                $jSeg = @($jobDef.segments | Where-Object { [int]$_.id -eq $sid })
                if ($jSeg.Count -eq 0 -and $sid -ge 1 -and $sid -le @($jobDef.segments).Count) {
                    $jSeg = @(@($jobDef.segments)[$sid - 1])
                }
                if ($jSeg.Count -gt 0) {
                    $js = $jSeg[0]
                    if ($ffPath -eq '-') {
                        $candFf = if ($js.PSObject.Properties['first_frame'] -and $js.first_frame) { [string]$js.first_frame } else { '' }
                        if ($candFf) {
                            $candAbs = Resolve-WorkbenchPath $candFf $Root
                            if ($fullFfSha -and (Test-Path -LiteralPath $candAbs)) {
                                $h = (Get-FileHash -LiteralPath $candAbs -Algorithm SHA256).Hash.ToLowerInvariant()
                                if ($h -eq $fullFfSha) { $ffPath = ([IO.Path]::GetFileName($candAbs) + ' (sha-ok)') }
                            }
                        } elseif (-not $fullFfSha -and $js.PSObject.Properties['cut'] -and (-not [bool]$js.cut)) {
                            $ffPath = '(cut:false 尾帧续写)'
                        }
                    }
                    if ($refsStr -like 'sha:*' -or $refsStr -eq '-') {
                        $candRefs = @()
                        if ($js.PSObject.Properties['ref_images'] -and $js.ref_images) { $candRefs = @($js.ref_images) }
                        elseif ($jobDef.PSObject.Properties['ref_images'] -and $jobDef.ref_images) { $candRefs = @($jobDef.ref_images) }
                        if ($candRefs.Count -gt 0 -and $fullRefsSha) {
                            $hashes = @()
                            $allExist = $true
                            foreach ($cr in $candRefs) {
                                $crAbs = Resolve-WorkbenchPath ([string]$cr) $Root
                                if (Test-Path -LiteralPath $crAbs) { $hashes += (Get-FileHash -LiteralPath $crAbs -Algorithm SHA256).Hash.ToLowerInvariant() }
                                else { $allExist = $false; break }
                            }
                            if ($allExist -and (($hashes -join ',') -eq $fullRefsSha)) {
                                $refsStr = (@($candRefs | ForEach-Object { [IO.Path]::GetFileName([string]$_) }) -join ', ') + ' (sha-ok)'
                            }
                        }
                    }
                }
            }
            if ($m.PSObject.Properties['unet_name'] -and $m.unet_name) { $unet = [string]$m.unet_name }
        }
        $sumRawFrames += $sf
        $rows += [pscustomobject]@{
            Order = $rows.Count + 1
            Job   = $jobName
            Seg   = ("seg{0:D2}" -f $sid)
            Frames = $sf
            FirstFrame = $ffPath
            FirstFrameSha = $ffSha
            Refs = $refsStr
            Unet = $unet
        }
    }
}

$sbFrames = $null
$sbSegs = $null
$sbDriftNote = '未提供分镜对账'
if ($Storyboard) {
    $sbAbs = Resolve-WorkbenchPath $Storyboard $Root
    if (-not (Test-Path -LiteralPath $sbAbs)) { throw "分镜文件不存在: $sbAbs" }
    $sb = Get-Content -LiteralPath $sbAbs -Raw -Encoding utf8 | ConvertFrom-Json
    $defLen = if ($sb.PSObject.Properties['length'] -and [int]$sb.length -gt 0) { [int]$sb.length } else { 124 }
    $sbF = 0; $sbIdx = 0
    foreach ($sg in @($sb.segments)) {
        $sbIdx++
        $l = if ($sg.PSObject.Properties['length'] -and [int]$sg.length -gt 0) { [int]$sg.length } else { $defLen }
        $isCut = ($sbIdx -eq 1) -or ($sg.PSObject.Properties['cut'] -and [bool]$sg.cut)
        if (-not $isCut) { $sbF -= $OverlapFrames }
        $sbF += $l
    }
    $sbFrames = $sbF
    $sbSegs = $sbIdx
    $deltaSb = $actualFrames - $sbFrames
    $sbDriftNote = if ($deltaSb -eq 0 -and $rows.Count -eq $sbSegs) {
        "MATCH（分镜 $sbSegs 段 / $sbFrames 帧 == 实片 $actualFrames 帧）"
    } else {
        "DRIFT ⚠（分镜 $sbSegs 段 / $sbFrames 帧 vs 实片 $($rows.Count) 源段 / $actualFrames 帧，帧差 $deltaSb）"
    }
}

$deltaRaw = $actualFrames - $sumRawFrames
$md = @(
    ('# 交付账目清单 · {0}' -f [IO.Path]::GetFileName($videoAbs)),
    '',
    ('- **交付文件**：`{0}`' -f $videoAbs),
    ('- **实片规格**：`{0}` ｜ **`{1}` 帧 (`{2:N2} s`)**' -f $actualRes, $actualFrames, $actualDur),
    ('- **源段汇总**：`{0}` 段，原始帧总和 `{1}` 帧（与实片帧差 `{2}` 帧，正常仅等于 `cut:false` 续写重叠 `-5f × 续写段数`）' -f $rows.Count, $sumRawFrames, $deltaRaw),
    ('- **分镜对账**：{0}' -f $sbDriftNote),
    ('- **生成时间**：{0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')),
    '',
    '| # | 来源 Job | 段号 | 源帧数 | 首帧文件 | 首帧 SHA256(前12) | 生效参考图 |',
    '|---:|---|---|---:|---|---|---|'
)
foreach ($r in $rows) {
    $md += ('| {0} | `{1}` | `{2}` | {3} | `{4}` | `{5}` | `{6}` |' -f $r.Order, $r.Job, $r.Seg, $r.Frames, $r.FirstFrame, $r.FirstFrameSha, $r.Refs)
}
$mdText = ($md -join "`n") + "`n"
[IO.File]::WriteAllText($Out, $mdText, [Text.UTF8Encoding]::new($false))
Write-Host ("[Manifest] 已写出 -> {0} (actual={1}f, rawSum={2}f, sb={3})" -f $Out, $actualFrames, $sumRawFrames, $sbDriftNote) -ForegroundColor Cyan
Write-Output $mdText
exit 0
