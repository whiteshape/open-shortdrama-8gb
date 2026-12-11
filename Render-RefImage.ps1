<#
.SYNOPSIS
  参考图生成（Qwen-Image-2.1 原生 image-reference）：把一张或多张参考图喂给 TextEncodeQwenImage21，
  支持通过 ComfyUI HTTP API (/upload/image + /view) 或本机共享目录运行，逐张落盘 .meta.json。

.EXAMPLE
  powershell -NoProfile -File .\Render-RefImage.ps1 -Spec .\spec.json -DryRun
  powershell -NoProfile -File .\Render-RefImage.ps1 -Spec .\spec.json
#>
param(
    [Parameter(Mandatory = $true)][string]$Spec,
    [string]$Only = '',
    [string]$Aspect = '',
    [string]$CacheDevice = 'auto',
    [string]$CacheDtype = 'default',
    [switch]$DryRun,
    [switch]$SkipGpuLock,
    [string]$LockOwner = 'refgen',
    [int]$TimeoutSec = 1800,
    [int]$PollTimeoutSec = 60,
    [int]$MaxConsecutivePollErrors = 10,
    [string]$Api = ''
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root

if ([string]::IsNullOrWhiteSpace($Api)) { $Api = "http://$($cfg.ImageHost):$($cfg.ImagePort)" }
$BaseWorkflow = Join-Path $Root 'refgen-base.api.json'
$OutputRoots = @()
if ($cfg.ImageGenOutputs) { $OutputRoots += $cfg.ImageGenOutputs }
if ($cfg.ComfyRuntime) { $OutputRoots += (Join-Path $cfg.ComfyRuntime 'ComfyUI\output') }

if (-not (Test-Path -LiteralPath $BaseWorkflow)) { throw "缺少基准工作流: $BaseWorkflow" }
$specAbs = Resolve-WorkbenchPath $Spec $Root
$specCfg = Get-Content -LiteralPath $specAbs -Raw -Encoding UTF8 | ConvertFrom-Json
$items = @($specCfg.items)
if ($Only) { $items = @($items | Where-Object { $_.name -eq $Only }) }
if ($items.Count -eq 0) { throw "没有匹配条目: $Only" }

$lockScript = Join-Path $Root 'Lock-Gpu.ps1'
$lockAcquiredBySelf = $false
if (-not $DryRun) {
    try { $null = Invoke-RestMethod -Uri "$Api/system_stats" -TimeoutSec 5 }
    catch {
        Write-Host "图像服务 $Api 无响应，请先启动图像生成端 ComfyUI" -ForegroundColor Red
        exit 1
    }
    if (-not $SkipGpuLock -and (Test-Path -LiteralPath $lockScript)) {
        $etaMin = [math]::Max(5, $items.Count * 4)
        & $lockScript -Action acquire -Owner $LockOwner -HolderPid $PID -Purpose ("refgen:" + [IO.Path]::GetFileNameWithoutExtension($specAbs)) -EtaMin $etaMin
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to acquire GPU lock (exit=$LASTEXITCODE). If caller already acquired Lock-Gpu.ps1, pass -SkipGpuLock and release it manually."
        }
        $lockAcquiredBySelf = $true
    }
}

$clientId = [guid]::NewGuid().ToString()
$succeeded = New-Object System.Collections.ArrayList
$failed = New-Object System.Collections.ArrayList

try {
foreach ($it in $items) {
    $tempInputs = @()
    try {
        $wf = Get-Content -LiteralPath $BaseWorkflow -Raw -Encoding UTF8 | ConvertFrom-Json
        $refs = @($it.refs | ForEach-Object { Resolve-WorkbenchPath $_ $Root })
        if ($refs.Count -eq 0) { throw "[$($it.name)] 缺 refs" }
        foreach ($r in $refs) { if (-not (Test-Path -LiteralPath $r)) { throw "[$($it.name)] 参考图不存在: $r" } }

        $steps = if ($it.PSObject.Properties['steps'] -and [int]$it.steps -gt 0) { [int]$it.steps } else { 28 }
        $cfgVal = if ($it.PSObject.Properties['cfg'] -and [double]$it.cfg -gt 0) { [double]$it.cfg } else { 1.0 }
        $unetName = if ($it.PSObject.Properties['unet'] -and $it.unet) { [string]$it.unet } else { $cfg.Models.ImageUnet }
        $clipName = if ($it.PSObject.Properties['clip'] -and $it.clip) { [string]$it.clip } else { $cfg.Models.VideoTextEncoder }
        $vaeName  = if ($it.PSObject.Properties['vae']  -and $it.vae)  { [string]$it.vae  } else { $cfg.Models.ImageVae }
        $loraName = if ($it.PSObject.Properties['lora']) { [string]$it.lora } else { '' }
        $loraStrength = if ($it.PSObject.Properties['lora_strength']) { [double]$it.lora_strength } else { 1.0 }
        $seedIsRandom = -not ($it.PSObject.Properties['seed'] -and [int64]$it.seed -ne 0)
        $seed = if (-not $seedIsRandom) { [int64]$it.seed } else { Get-Random -Minimum 1 -Maximum 2000000000 }
        $res = if ($it.PSObject.Properties['resolution']) { [int]$it.resolution } else { 0 }
        if ($res -gt $cfg.RecommendedImageRes) {
            Write-Host ("[{0}] 提示：resolution={1} > 推荐首帧档 {2}（实测 1536 约 ~184s/张 vs 1024 约 ~76s/张）" -f $it.name, $res, $cfg.RecommendedImageRes) -ForegroundColor DarkYellow
        }
        $effAspect = if ($it.PSObject.Properties['aspect'] -and $it.aspect) { [string]$it.aspect } else { $Aspect }
        $effCacheDev = if ($it.PSObject.Properties['cache_device'] -and $it.cache_device) { [string]$it.cache_device } else { $CacheDevice }
        $effCacheDtype = if ($it.PSObject.Properties['cache_dtype'] -and $it.cache_dtype) { [string]$it.cache_dtype } else { $CacheDtype }
        $outTarget = Resolve-WorkbenchPath ([string]$it.out) $Root

        if ($DryRun) {
            Write-Host ("[DryRun] {0}: refs={1} steps={2} seed={3} res={4} aspect={5} cache={6}/{7} -> {8}" -f $it.name, $refs.Count, $steps, $seed, $res, $(if ($effAspect) { $effAspect } else { 'ref0' }), $effCacheDev, $effCacheDtype, $outTarget) -ForegroundColor Cyan
            Write-Host ("  prompt: " + ([string]$it.prompt).Substring(0, [Math]::Min(120, ([string]$it.prompt).Length)) + '...') -ForegroundColor DarkGray
            continue
        }

        # Optional target aspect lock: TextEncodeQwenImage21 inherits output ratio strictly from refs[0] (image_1).
        # If -Aspect / item.aspect is set (e.g. '9:16') and refs[0] differs by >2%, center-crop a temp copy of refs[0].
        if ($effAspect -and $effAspect -match '^(\d+(?:\.\d+)?)\s*[:x/]\s*(\d+(?:\.\d+)?)$') {
            $aw = [double]$matches[1]; $ah = [double]$matches[2]
            if ($aw -gt 0 -and $ah -gt 0) {
                $targetRatio = $aw / $ah
                $cropTmp = Join-Path ([IO.Path]::GetTempPath()) ("refgen-aspect-{0}-{1}.png" -f $it.name, ([guid]::NewGuid().ToString('N').Substring(0, 8)))
                $pyCrop = @"
import sys
from PIL import Image
src, dst, tr = sys.argv[1], sys.argv[2], float(sys.argv[3])
im = Image.open(src).convert('RGB')
w, h = im.size
cur = w / float(h)
if abs(cur - tr) / tr <= 0.02:
    print('KEEP')
else:
    if cur > tr:
        nw = max(32, int(round(h * tr)))
        x0 = (w - nw) // 2
        box = (x0, 0, x0 + nw, h)
    else:
        nh = max(32, int(round(w / tr)))
        y0 = (h - nh) // 2
        box = (0, y0, w, y0 + nh)
    im.crop(box).save(dst)
    print(f'CROPPED:{w}x{h}->{box[2]-box[0]}x{box[3]-box[1]}')
"@
                $cropOut = & $cfg.PythonExe -c $pyCrop $refs[0] $cropTmp (Format-InvariantFloat $targetRatio 6) 2>&1
                if ($LASTEXITCODE -eq 0 -and (($cropOut | Out-String) -match 'CROPPED:(\S+)')) {
                    Write-Host ("[{0}] 锁画幅 {1}: refs[0] 自动居中裁切 {2}" -f $it.name, $effAspect, $matches[1]) -ForegroundColor DarkCyan
                    $refs[0] = $cropTmp
                    $tempInputs += $cropTmp
                }
            }
        }

        $loadIds = @()
        $inputsDir = $cfg.ImageGenInputs
        for ($i = 0; $i -lt $refs.Count; $i++) {
            $ext = [IO.Path]::GetExtension($refs[$i])
            $dstName = ("refgen-{0}-{1}{2}" -f $it.name, ($i + 1), $ext)
            if ($inputsDir -and (Test-Path -LiteralPath $inputsDir)) {
                $dstPath = Join-Path $inputsDir $dstName
                Copy-Item -LiteralPath $refs[$i] -Destination $dstPath -Force
                $tempInputs += $dstPath
                $uploadedName = $dstName
            } else {
                # Portable ComfyUI HTTP upload fallback (zero local filesystem coupling!)
                $boundary = "----H3Boundary$([guid]::NewGuid().ToString('N'))"
                $fileBytes = [IO.File]::ReadAllBytes($refs[$i])
                $ms = New-Object System.IO.MemoryStream
                $swB = New-Object System.IO.StreamWriter($ms, [Text.UTF8Encoding]::new($false))
                $swB.Write("--$boundary`r`nContent-Disposition: form-data; name=`"overwrite`"`r`n`r`ntrue`r`n")
                $swB.Write("--$boundary`r`nContent-Disposition: form-data; name=`"image`"; filename=`"$dstName`"`r`nContent-Type: application/octet-stream`r`n`r`n")
                $swB.Flush()
                $ms.Write($fileBytes, 0, $fileBytes.Length)
                $swB.Write("`r`n--$boundary--`r`n")
                $swB.Flush()
                $upResp = Invoke-RestMethod -Uri "$Api/upload/image" -Method Post -ContentType "multipart/form-data; boundary=$boundary" -Body $ms.ToArray() -TimeoutSec 30
                $ms.Dispose()
                $uploadedName = if ($upResp.subfolder) { "$($upResp.subfolder)/$($upResp.name)" } else { $upResp.name }
            }
            $nodeId = [string](20 + $i)
            $wf | Add-Member -NotePropertyName $nodeId -NotePropertyValue @{ class_type = 'LoadImage'; inputs = @{ image = $uploadedName } } -Force
            $loadIds += $nodeId
        }

        $wf.'4'.inputs.prompt = [string]$it.prompt
        $wf.'4'.inputs.negative_prompt = if ($it.PSObject.Properties['negative']) { [string]$it.negative } else { '' }
        $wf.'4'.inputs.resolution = $res
        for ($i = 0; $i -lt $loadIds.Count; $i++) {
            $wf.'4'.inputs | Add-Member -NotePropertyName ("images.image_{0}" -f ($i + 1)) -NotePropertyValue @($loadIds[$i], 0) -Force
        }
        $wf.'5'.inputs.seed = $seed
        $wf.'5'.inputs.steps = $steps
        if ($unetName) { $wf.'1'.inputs.unet_name = $unetName }
        if ($clipName) { $wf.'2'.inputs.clip_name = $clipName }
        if ($vaeName -and $wf.PSObject.Properties['3']) { $wf.'3'.inputs.vae_name = $vaeName }
        $wf.'5'.inputs.cfg = $cfgVal
        $modelRef = @('1', 0)
        if ($loraName) {
            $wf | Add-Member -MemberType NoteProperty -Name '8' -Value @{ class_type = 'LoraLoaderModelOnly'; inputs = @{ model = $modelRef; lora_name = $loraName; strength_model = $loraStrength } } -Force
            $modelRef = @('8', 0)
        }
        if ($effCacheDev -and $effCacheDev -ne 'auto') {
            $wf | Add-Member -MemberType NoteProperty -Name '9' -Value @{ class_type = 'QwenImage21Cache'; inputs = @{ model = $modelRef; device = $effCacheDev; dtype = $effCacheDtype } } -Force
            $modelRef = @('9', 0)
        }
        $wf.'5'.inputs.model = $modelRef
        $wf.'7'.inputs.filename_prefix = "Qwen21-Ref/$($it.name)"

        $body = @{ prompt = $wf; client_id = $clientId } | ConvertTo-Json -Depth 20 -Compress
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $resp = Invoke-RestMethod -Uri "$Api/prompt" -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json; charset=utf-8' -TimeoutSec $PollTimeoutSec
        $pid2 = $resp.prompt_id
        Write-Host ("[{0}] 已提交 {1} (seed={2}{3})" -f $it.name, $pid2, $seed, $(if ($seedIsRandom) { ', random' } else { '' })) -ForegroundColor Yellow

        $done = $false; $hist = $null; $consecErr = 0
        while (-not $done) {
            Start-Sleep -Seconds 3
            try {
                $hist = Invoke-RestMethod -Uri "$Api/history/$pid2" -TimeoutSec $PollTimeoutSec
                $consecErr = 0
            } catch {
                $consecErr++
                Write-Host ("[{0}] 轮询异常 ({1}/{2}): {3}" -f $it.name, $consecErr, $MaxConsecutivePollErrors, $_.Exception.Message) -ForegroundColor DarkYellow
                if ($consecErr -ge $MaxConsecutivePollErrors) { throw "[$($it.name)] 连续 $consecErr 次轮询失败" }
                if ($sw.Elapsed.TotalSeconds -gt $TimeoutSec) { throw "[$($it.name)] 总超时 (${TimeoutSec}s)" }
                continue
            }
            if ($hist.PSObject.Properties[$pid2]) {
                $eCheck = $hist.$pid2
                if (($eCheck.status -and $eCheck.status.status_str -eq 'error') -or ($eCheck.status -and $eCheck.status.completed) -or ($eCheck.outputs -and $eCheck.outputs.PSObject.Properties.Count -gt 0)) {
                    $done = $true
                }
            }
            if ($sw.Elapsed.TotalSeconds -gt $TimeoutSec) { throw "[$($it.name)] 总超时 (${TimeoutSec}s)" }
        }

        $entry = $hist.$pid2
        if ($entry.status.status_str -and $entry.status.status_str -ne 'success') {
            throw ("ComfyUI 报错: " + ($entry.status.messages | ConvertTo-Json -Depth 6 -Compress))
        }
        $img = $null
        foreach ($n in $entry.outputs.PSObject.Properties.Name) {
            $o = $entry.outputs.$n
            if ($o.PSObject.Properties['images'] -and $o.images.Count -gt 0) { $img = $o.images[0]; break }
        }
        if (-not $img) { throw "输出节点无 images" }
        $dir = Split-Path -Parent $outTarget
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }

        $src = $null
        foreach ($r in $OutputRoots) {
            $cand = Join-Path (Join-Path $r $img.subfolder) $img.filename
            if (Test-Path -LiteralPath $cand) { $src = $cand; break }
        }
        if ($src) {
            Copy-Item -LiteralPath $src -Destination $outTarget -Force
        } else {
            # Portable ComfyUI HTTP /view download fallback!
            $qFn = [uri]::EscapeDataString([string]$img.filename)
            $qSub = [uri]::EscapeDataString([string]$img.subfolder)
            $qType = [uri]::EscapeDataString($(if ($img.type) { [string]$img.type } else { 'output' }))
            Invoke-WebRequest -Uri "$Api/view?filename=$qFn&subfolder=$qSub&type=$qType" -OutFile $outTarget -TimeoutSec 60
        }

        $metaPath = [IO.Path]::ChangeExtension($outTarget, '.meta.json')
        $meta = [ordered]@{
            name = $it.name; out = $outTarget; prompt_id = $pid2; seed = $seed; seed_was_random = $seedIsRandom
            steps = $steps; cfg = $cfgVal; resolution = $res; aspect = $effAspect
            cache_device = $effCacheDev; cache_dtype = $effCacheDtype
            unet = $wf.'1'.inputs.unet_name; clip = $wf.'2'.inputs.clip_name
            lora = $loraName; lora_strength = $loraStrength; refs = $refs
            prompt = [string]$it.prompt; negative = [string]$wf.'4'.inputs.negative_prompt
            elapsed_s = [math]::Round($sw.Elapsed.TotalSeconds, 2); timestamp = (Get-Date -Format o)
        }
        [IO.File]::WriteAllText($metaPath, ($meta | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))

        $null = $succeeded.Add($it.name)
        Write-Host ("[{0}] 完成 {1}s (seed={2}) -> {3}" -f $it.name, [int]$sw.Elapsed.TotalSeconds, $seed, $outTarget) -ForegroundColor Green
    } catch {
        Write-Host ("[{0}] 失败: {1}" -f $it.name, $_.Exception.Message) -ForegroundColor Red
        $null = $failed.Add([pscustomobject]@{ name = $it.name; error = $_.Exception.Message })
    } finally {
        foreach ($tp in $tempInputs) { Remove-Item -LiteralPath $tp -Force -ErrorAction SilentlyContinue }
    }
}
} finally {
    if ($lockAcquiredBySelf -and (Test-Path -LiteralPath $lockScript)) {
        try { & $lockScript -Action release -Owner $LockOwner -HolderPid $PID } catch {}
    }
}

if (-not $DryRun) {
    Write-Host ("=== Render-RefImage 汇总：成功 {0} / 失败 {1} ===" -f $succeeded.Count, $failed.Count) -ForegroundColor Cyan
    if ($failed.Count -gt 0) {
        foreach ($f in $failed) { Write-Host ("  FAIL {0}: {1}" -f $f.name, $f.error) -ForegroundColor Red }
        exit 1
    }
}
exit 0
