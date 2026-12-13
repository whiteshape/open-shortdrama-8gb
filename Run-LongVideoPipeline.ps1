param(
    [Parameter(Mandatory)][string]$JobConfig,
    [int]$StartSegment = 1,
    [int]$EndSegment = 0,
    [switch]$SkipUpscale,
    [switch]$SkipQC,
    [switch]$StrictQC,
    [switch]$SkipGpuLock,
    [string]$LockOwner = 'antigravity',
    [switch]$AllowMixedVersions,
    [ValidateSet('', 'downgrade', 'reject')][string]$OomPolicy = '',
    [int]$MaxSegmentSec = 0,
    [int]$StallTimeoutSec = 360,
    [switch]$ReuseServer,
    [switch]$KeepServer,
    [switch]$Resume
)

$ErrorActionPreference = 'Stop'
$base = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $base 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $base
$runtime = $cfg.ComfyRuntime
$python = $cfg.PythonExe
$main = if ($runtime) { Join-Path $runtime 'ComfyUI\main.py' } else { '' }
$comfyVerFile = if ($runtime) { Join-Path $runtime 'ComfyUI\comfyui_version.py' } else { '' }
$ffmpeg = $cfg.FfmpegExe
$ffprobe = $cfg.FfprobeExe
$helperPy = Join-Path $base 'scripts\pipeline_helpers.py'
$lockScript = Join-Path $base 'Lock-Gpu.ps1'
$qcScript = Join-Path $base 'QC-Segment.ps1'
$port = $cfg.VideoPort
$api = "http://$($cfg.VideoHost):$port"

if (!(Test-Path -LiteralPath $helperPy)) { throw "Missing helper script: $helperPy" }
if (!(Test-Path -LiteralPath $JobConfig)) { throw "JobConfig not found: $JobConfig" }

function Get-StringSha256([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Get-FileSha256Safe([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or !(Test-Path -LiteralPath $Path)) { return '' }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Snap-H3Length([int]$Len) {
    if ($Len -lt 5) { return 5 }
    if (($Len - 5) % 17 -eq 0) { return $Len }
    return [int](([math]::Ceiling(($Len - 5) / 17.0)) * 17 + 5)
}

function Get-H3DenseTokens([int]$W, [int]$H, [int]$SnappedLen) {
    $latF = [int]((($SnappedLen - 5) / 17) * 5 + 2)
    return [int64](($W / 16) * ($H / 16) * $latF)
}

function Get-DowngradeTier([int]$W, [int]$H) {
    $portrait = @(
        @(864, 1536),
        @(672, 1184),
        @(576, 1024),
        @(480, 832)
    )
    $landscape = @(
        @(1536, 864),
        @(1280, 704),
        @(1024, 576),
        @(832, 480)
    )
    $ladder = if ($H -ge $W) { $portrait } else { $landscape }
    $curPx = $W * $H
    foreach ($tier in $ladder) {
        if (($tier[0] * $tier[1]) -lt $curPx) { return $tier }
    }
    return $null
}

function Get-ComfyVersion {
    if (Test-Path -LiteralPath $comfyVerFile) {
        $m = [regex]::Match((Get-Content -LiteralPath $comfyVerFile -Raw), '__version__\s*=\s*["'']([^"'']+)["'']')
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return 'unknown'
}

function Invoke-HelperJson([string[]]$HArgs) {
    $r = Invoke-PythonJson -PythonExe $python -ScriptPath $helperPy -Arguments $HArgs
    return [pscustomobject]@{ ExitCode = $r.ExitCode; Raw = $(if ($r.Stdout) { $r.Stdout } else { $r.Stderr }); Json = $r.Data }
}

$runId = Get-Date -Format 'yyyyMMdd-HHmmss'
$jobRawText = Get-Content -LiteralPath $JobConfig -Raw -Encoding utf8
$job = $jobRawText | ConvertFrom-Json
$jobConfigSha = Get-StringSha256 $jobRawText
$jobName = [string]$job.job_name
if ([string]::IsNullOrWhiteSpace($jobName) -or $jobName -notmatch '^[A-Za-z0-9._-]+$') {
    throw "Invalid job_name (must match ^[A-Za-z0-9._-]+$): '$jobName'"
}
$jobOut = Join-Path $base ("output\H3\jobs\{0}" -f $jobName)
$null = New-Item -ItemType Directory -Path $jobOut -Force
$inputDir = Join-Path $base 'input'
$null = New-Item -ItemType Directory -Path $inputDir -Force

$toneName = if ($job.PSObject.Properties['tone'] -and ![string]::IsNullOrWhiteSpace($job.tone)) { [string]$job.tone } else { 'auto' }
$upscaleBlend = if ($job.PSObject.Properties['upscale_blend']) { [double]$job.upscale_blend } else { 0.75 }
$antiFlicker = if ($job.PSObject.Properties['anti_flicker']) { [bool]$job.anti_flicker } else { $true }
$opticalRealism = if ($job.PSObject.Properties['optical_realism']) { [bool]$job.optical_realism } else { $false }
$upscaleEngine = if ($job.PSObject.Properties['upscale_engine']) { [string]$job.upscale_engine } else { 'realplksr' }
$useSageAttn = if ($job.PSObject.Properties['use_sage_attention']) { [bool]$job.use_sage_attention } else { $false }
$enableTriton = if ($job.PSObject.Properties['enable_triton_backend']) { [bool]$job.enable_triton_backend } else { $false }
$fastFlags = if ($job.PSObject.Properties['fast_flags'] -and $job.fast_flags) { @($job.fast_flags) } else { @() }
$reserveVram = if ($job.PSObject.Properties['reserve_vram'] -and $null -ne $job.reserve_vram) { [double]$job.reserve_vram } else { 1.0 }
$vramHeadroom = if ($job.PSObject.Properties['vram_headroom'] -and $null -ne $job.vram_headroom) { [double]$job.vram_headroom } else { 0.0 }
$asyncOffload = if ($job.PSObject.Properties['async_offload_streams'] -and [int]$job.async_offload_streams -gt 0) { [int]$job.async_offload_streams } else { 0 }
$disableFastDisk = if ($job.PSObject.Properties['disable_fast_disk']) { [bool]$job.disable_fast_disk } else { $false }
$autoGrade = if ($job.PSObject.Properties['auto_grade']) { [bool]$job.auto_grade } else { $true }
$autoLoudnorm = if ($job.PSObject.Properties['auto_loudnorm']) { [bool]$job.auto_loudnorm } else { $true }
$targetRb = if ($job.PSObject.Properties['target_rb'] -and $null -ne $job.target_rb) { [string]$job.target_rb } else { 'auto' }
# StrictQC defaults to $true on delivery path (override via -StrictQC:$false or job JSON "strict_qc": false)
$strictQcEff = if ($PSBoundParameters.ContainsKey('StrictQC')) {
    [bool]$StrictQC
} elseif ($job.PSObject.Properties['strict_qc']) {
    [bool]$job.strict_qc
} else {
    $true
}
$chainRefVideo = $job.PSObject.Properties['chain_ref_video'] -and [bool]$job.chain_ref_video
$effectiveOomPolicy = if ($OomPolicy) { $OomPolicy } elseif ($job.PSObject.Properties['oom_policy'] -and $job.oom_policy) { [string]$job.oom_policy } else { 'downgrade' }
$effectiveMaxSegSec = if ($MaxSegmentSec -gt 0) { $MaxSegmentSec } elseif ($job.PSObject.Properties['max_segment_sec'] -and [int]$job.max_segment_sec -gt 0) { [int]$job.max_segment_sec } else { 1800 }
$effectiveStallSec = if ($job.PSObject.Properties['stall_timeout_sec'] -and [int]$job.stall_timeout_sec -gt 0) { [int]$job.stall_timeout_sec } else { $StallTimeoutSec }

$reqWidth = [int]$job.width
$reqHeight = [int]$job.height
$reqLength = [int]$job.length
$snappedLength = Snap-H3Length $reqLength
if ($snappedLength -ne $reqLength) {
    Write-Warning ("[Preflight] length={0} snapped to H3 17k+5 grid -> {1} frames" -f $reqLength, $snappedLength)
}
$activeWidth = $reqWidth
$activeHeight = $reqHeight
$oomDowngrades = @()

function Read-TailLinesSafe([string]$Path, [int]$MaxLines = 30) {
    if ([string]::IsNullOrWhiteSpace($Path) -or !(Test-Path -LiteralPath $Path)) { return @() }
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $len = $fs.Length
            $readLen = [int][math]::Min(16384, $len)
            if ($readLen -le 0) { return @() }
            $null = $fs.Seek($len - $readLen, [IO.SeekOrigin]::Begin)
            $buf = New-Object byte[] $readLen
            $got = $fs.Read($buf, 0, $readLen)
            $txt = [Text.Encoding]::UTF8.GetString($buf, 0, $got)
            # Cast to pure [string] so PS 5.1 ConvertTo-Json NEVER walks PSDrive/PSProvider NoteProperties!
            return @($txt -split "`r?`n" | Where-Object { $_ -ne '' } | Select-Object -Last $MaxLines | ForEach-Object { [string]$_ })
        } finally { $fs.Dispose() }
    } catch { return @() }
}

function Write-FailureJson([string]$Stage, [string]$Reason, [string]$ErrLogPath, [string]$ResCsvPath) {
    $errTail = @(Read-TailLinesSafe -Path $ErrLogPath -MaxLines 30)
    $resLines = @(Read-TailLinesSafe -Path $ResCsvPath -MaxLines 1)
    $lastRes = if ($resLines.Count -gt 0) { [string]$resLines[0] } else { '' }
    $failObj = [ordered]@{
        run_id = $runId
        job_name = $jobName
        failed_at = (Get-Date -Format o)
        stage = $Stage
        reason = $Reason
        requested_res = "${reqWidth}x${reqHeight}"
        active_res = "${activeWidth}x${activeHeight}"
        length = $snappedLength
        oom_downgrades = @($oomDowngrades)
        last_resource_sample = $lastRes
        err_log_tail = $errTail
    }
    $failRun = Join-Path $jobOut ("failure-{0}.json" -f $runId)
    $failLatest = Join-Path $jobOut 'failure.json'
    $jsonTxt = $failObj | ConvertTo-Json -Depth 6
    [IO.File]::WriteAllText($failRun, $jsonTxt, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($failLatest, $jsonTxt, [Text.UTF8Encoding]::new($false))
    Write-Host ("[FAILURE] Recorded -> {0} ({1}: {2})" -f $failRun, $Stage, $Reason) -ForegroundColor Red
}

# ---- D10: Configurable OOM Pre-flight check (default 8GB dense budget = 145,000 tokens / 950,000 px) ----
$maxSafeDenseTokens = if ($job.PSObject.Properties['max_safe_dense_tokens'] -and [int]$job.max_safe_dense_tokens -gt 0) { [int]$job.max_safe_dense_tokens } else { [int]$cfg.MaxSafeDenseTokens }
$maxSafePixels = if ($job.PSObject.Properties['max_safe_pixels'] -and [int]$job.max_safe_pixels -gt 0) { [int]$job.max_safe_pixels } else { [int]$cfg.MaxSafePixels }
$maxSegLength = $snappedLength
foreach ($sPre in $job.segments) {
    if ($sPre.PSObject.Properties['length'] -and [int]$sPre.length -gt 0) {
        $slPre = Snap-H3Length ([int]$sPre.length)
        if ($slPre -gt $maxSegLength) { $maxSegLength = $slPre }
    }
}
$initTokens = Get-H3DenseTokens $activeWidth $activeHeight $maxSegLength
if ($initTokens -gt $maxSafeDenseTokens -or ($activeWidth * $activeHeight) -gt $maxSafePixels) {
    $msg = "OOM preflight exceeded 8GB safe budget: ${activeWidth}x${activeHeight} x ${maxSegLength}f = $initTokens tokens (limit=$maxSafeDenseTokens, max_pixels=$maxSafePixels)"
    if ($effectiveOomPolicy -eq 'reject') {
        Write-FailureJson -Stage 'oom_preflight' -Reason $msg -ErrLogPath '' -ResCsvPath ''
        throw $msg
    }
    Write-Warning "[Preflight] $msg -> auto-downgrading resolution..."
    while ($true) {
        $nextTier = Get-DowngradeTier $activeWidth $activeHeight
        if ($null -eq $nextTier) {
            $failMsg = "OOM preflight: even lowest tier ${activeWidth}x${activeHeight} x ${maxSegLength}f exceeds 8GB dense budget ($((Get-H3DenseTokens $activeWidth $activeHeight $maxSegLength)) tokens)"
            Write-FailureJson -Stage 'oom_preflight' -Reason $failMsg -ErrLogPath '' -ResCsvPath ''
            throw $failMsg
        }
        $oldStr = "${activeWidth}x${activeHeight}"
        $activeWidth = [int]$nextTier[0]
        $activeHeight = [int]$nextTier[1]
        $newTok = Get-H3DenseTokens $activeWidth $activeHeight $maxSegLength
        $oomDowngrades += [ordered]@{ stage = 'preflight'; from = $oldStr; to = "${activeWidth}x${activeHeight}"; tokens = $newTok }
        Write-Warning ("[Preflight] Downgraded {0} -> {1}x{2} ({3} tokens)" -f $oldStr, $activeWidth, $activeHeight, $newTok)
        if ($newTok -le $maxSafeDenseTokens -and ($activeWidth * $activeHeight) -le $maxSafePixels) { break }
    }
}

$segCount = $job.segments.Count
if ($EndSegment -le 0 -or $EndSegment -gt $segCount) { $EndSegment = $segCount }

# Track all temporary files created in input/ so we clean them in finally (D17)
$createdInputFiles = New-Object System.Collections.ArrayList
function Add-TrackedInput([string]$FullPath) {
    if (-not $createdInputFiles.Contains($FullPath)) { $null = $createdInputFiles.Add($FullPath) }
}

# Job-scoped placeholder filenames in input/ BEFORE ComfyUI starts (LoadVideo dropdown validation)
$inPrefix = ("job-{0}-{1}" -f $jobName, $runId)
$guideName = "${inPrefix}-guide-tail5.mp4"
$upChunkName = "${inPrefix}-up-chunk.mp4"
function Ensure-Placeholder([string]$FileName) {
    $dst = Join-Path $inputDir $FileName
    if (!(Test-Path -LiteralPath $dst)) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & $ffmpeg -y -v error -f lavfi -i 'color=c=black:s=64x64:r=24:d=0.25' -f lavfi -i 'anullsrc=r=32000:cl=stereo' -t 0.25 -c:v libx264 -pix_fmt yuv420p -c:a aac $dst 2>$null
        $ec = $LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($ec -ne 0 -or !(Test-Path -LiteralPath $dst)) { throw "Ensure-Placeholder ffmpeg failed (exit=$ec) for $dst" }
        Add-TrackedInput $dst
    }
}

Ensure-Placeholder $guideName
Ensure-Placeholder $upChunkName
for ($k = 1; $k -le $segCount; $k++) {
    Ensure-Placeholder ("{0}-up-src-{1:D2}.mp4" -f $inPrefix, $k)
    Ensure-Placeholder ("{0}-ctrl-seg{1:D2}.mp4" -f $inPrefix, $k)
    $segChainFlag = ($job.segments[$k - 1].PSObject.Properties['chain_ref_video'] -and [bool]$job.segments[$k - 1].chain_ref_video)
    if ($chainRefVideo -or $segChainFlag) { Ensure-Placeholder ("{0}-chain-ref-{1:D2}.mp4" -f $inPrefix, $k) }
}

# Copy global references into job-scoped input/ filenames & compute sha256s for D07/D18
$refImgNames = @(); $refImgHashes = @()
if ($job.PSObject.Properties['ref_images'] -and $job.ref_images -and $job.ref_images.Count -gt 0) {
    for ($r = 0; $r -lt $job.ref_images.Count; $r++) {
        $srcImg = Resolve-WorkbenchPath ([string]$job.ref_images[$r]) $base
        if (!(Test-Path -LiteralPath $srcImg)) { throw "Missing ref_image: $srcImg" }
        $ext = [IO.Path]::GetExtension($srcImg)
        $dstImgName = ("{0}-pic{1}{2}" -f $inPrefix, ($r + 1), $ext)
        $dstPath = Join-Path $inputDir $dstImgName
        Copy-Item -LiteralPath $srcImg -Destination $dstPath -Force
        Add-TrackedInput $dstPath
        $refImgNames += $dstImgName
        $refImgHashes += (Get-FileSha256Safe $srcImg)
    }
}
$refAudNames = @(); $refAudHashes = @()
if ($job.PSObject.Properties['ref_audios'] -and $job.ref_audios -and $job.ref_audios.Count -gt 0) {
    for ($a = 0; $a -lt $job.ref_audios.Count; $a++) {
        $srcAud = Resolve-WorkbenchPath ([string]$job.ref_audios[$a]) $base
        if (!(Test-Path -LiteralPath $srcAud)) { throw "Missing ref_audio: $srcAud" }
        $ext = [IO.Path]::GetExtension($srcAud)
        $dstAudName = ("{0}-aud{1}{2}" -f $inPrefix, ($a + 1), $ext)
        $dstPath = Join-Path $inputDir $dstAudName
        Copy-Item -LiteralPath $srcAud -Destination $dstPath -Force
        Add-TrackedInput $dstPath
        $refAudNames += $dstAudName
        $refAudHashes += (Get-FileSha256Safe $srcAud)
    }
}
$refVidNames = @(); $refVidHashes = @()
if ($job.PSObject.Properties['ref_videos'] -and $job.ref_videos -and $job.ref_videos.Count -gt 0) {
    for ($v = 0; $v -lt $job.ref_videos.Count; $v++) {
        $srcVid = Resolve-WorkbenchPath ([string]$job.ref_videos[$v]) $base
        if (!(Test-Path -LiteralPath $srcVid)) { throw "Missing ref_video: $srcVid" }
        $ext = [IO.Path]::GetExtension($srcVid)
        $dstVidName = ("{0}-vid{1}{2}" -f $inPrefix, ($v + 1), $ext)
        $dstPath = Join-Path $inputDir $dstVidName
        Copy-Item -LiteralPath $srcVid -Destination $dstPath -Force
        Add-TrackedInput $dstPath
        $refVidNames += $dstVidName
        $refVidHashes += (Get-FileSha256Safe $srcVid)
    }
}
$segFirstFrames = @{}; $segFirstFrameHashes = @{}
$segLastFrames = @{}; $segLastFrameHashes = @{}
$segRefImgHashes = @{}; $segHasRefOverride = @{}
$segGuideAudioPaths = @{}; $segGuideAudioHashes = @{}
$jobAudioModeInit = if ($job.PSObject.Properties['audio_mode'] -and $job.audio_mode) { ([string]$job.audio_mode).ToLowerInvariant() } else { '' }
$spokenSegCountInit = 0
$guideBoundCountInit = 0
for ($k = 1; $k -le $segCount; $k++) {
    $sObj = $job.segments[$k - 1]
    if ($sObj.PSObject.Properties['first_frame'] -and ![string]::IsNullOrWhiteSpace($sObj.first_frame)) {
        $ffSrc = Resolve-WorkbenchPath ([string]$sObj.first_frame) $base
        if (!(Test-Path -LiteralPath $ffSrc)) { throw "Missing first_frame for seg ${k}: $ffSrc" }
        $ext = [IO.Path]::GetExtension($ffSrc)
        $dstFF = ("{0}-seg{1:D2}-ff{2}" -f $inPrefix, $k, $ext)
        $dstPath = Join-Path $inputDir $dstFF
        Copy-Item -LiteralPath $ffSrc -Destination $dstPath -Force
        Add-TrackedInput $dstPath
        $segFirstFrames[$k] = $dstFF
        $segFirstFrameHashes[$k] = (Get-FileSha256Safe $ffSrc)
    } else {
        $segFirstFrameHashes[$k] = ''
    }
    if ($sObj.PSObject.Properties['last_frame'] -and ![string]::IsNullOrWhiteSpace($sObj.last_frame)) {
        $lfSrc = Resolve-WorkbenchPath ([string]$sObj.last_frame) $base
        if (!(Test-Path -LiteralPath $lfSrc)) { throw "Missing last_frame for seg ${k}: $lfSrc" }
        $extLf = [IO.Path]::GetExtension($lfSrc)
        $dstLF = ("{0}-seg{1:D2}-lf{2}" -f $inPrefix, $k, $extLf)
        $dstLfPath = Join-Path $inputDir $dstLF
        Copy-Item -LiteralPath $lfSrc -Destination $dstLfPath -Force
        Add-TrackedInput $dstLfPath
        $segLastFrames[$k] = $dstLF
        $segLastFrameHashes[$k] = (Get-FileSha256Safe $lfSrc)
    } else {
        $segLastFrameHashes[$k] = ''
    }
    # Per-segment effective ref_images SHA-256 (fixes Trap 2: isolated seg ref_images no longer masked by global hashes)
    if ($sObj.PSObject.Properties['ref_images'] -and $null -ne $sObj.ref_images) {
        $segHasRefOverride[$k] = $true
        $perSegHashes = @()
        foreach ($srItem in @($sObj.ref_images)) {
            $srcSImg = Resolve-WorkbenchPath ([string]$srItem) $base
            if (!(Test-Path -LiteralPath $srcSImg)) { throw "Missing seg $k ref_image: $srcSImg" }
            $perSegHashes += (Get-FileSha256Safe $srcSImg)
        }
        $segRefImgHashes[$k] = ($perSegHashes -join ',')
    } else {
        $segHasRefOverride[$k] = $false
        $segRefImgHashes[$k] = ($refImgHashes -join ',')
    }
    # Guide audio pre-check & standard auto-bind (fixes Trap 4: breeze_lipsync silent missing guide_audio)
    $hasSpokenTag = ([string]$sObj.prompt) -match '<d>'
    if ($hasSpokenTag) { $spokenSegCountInit++ }
    $gPath = ''
    if ($sObj.PSObject.Properties['guide_audio'] -and ![string]::IsNullOrWhiteSpace($sObj.guide_audio)) {
        $gPath = Resolve-WorkbenchPath ([string]$sObj.guide_audio) $base
        if (!(Test-Path -LiteralPath $gPath)) { throw "Missing seg $k guide_audio: $gPath" }
    } elseif ($jobAudioModeInit -eq 'breeze_lipsync' -and $hasSpokenTag) {
        $autoGuide = Join-Path $jobOut ("guide-audios\seg{0:D2}-guide-audio.wav" -f $k)
        if (Test-Path -LiteralPath $autoGuide) {
            $gPath = $autoGuide
            Write-Host ("[Auto-Bind] Seg {0}: detected standard guide_audio -> {1}" -f $k, $gPath) -ForegroundColor Cyan
        }
    }
    if ($gPath) {
        $segGuideAudioPaths[$k] = $gPath
        $segGuideAudioHashes[$k] = (Get-FileSha256Safe $gPath)
        $guideBoundCountInit++
    } else {
        $segGuideAudioPaths[$k] = ''
        $segGuideAudioHashes[$k] = ''
    }
}
if ($jobAudioModeInit -eq 'breeze_lipsync' -and $spokenSegCountInit -gt 0 -and $guideBoundCountInit -eq 0) {
    Write-Warning ("[breeze_lipsync] 检测到 $spokenSegCountInit 段含 <d> 对白但 guide_audio = 0！口型将失去原生音频波形驱动；请先跑 Mix-DialogueAudio.ps1 -Storyboard <分镜> -PrepGuidesDir `"$jobOut\guide-audios`" 后再渲染！")
}

# Template hashes (D07 & D18)
$tplCutPath = Join-Path $base 'TriPRISM-8B-AV-api.json'
$tplContPath = Join-Path $base 'TriPRISM-Continue-AV-api.json'
$tplUpPath = Join-Path $base 'Upscale-Video-1080p-api.json'
$tplSvPath = Join-Path $base 'Upscale-SeedVR2-1080p-api.json'
$templateHashes = [ordered]@{
    cut_api = (Get-FileSha256Safe $tplCutPath)
    continue_api = (Get-FileSha256Safe $tplContPath)
    upscale_api = (Get-FileSha256Safe $tplUpPath)
    seedvr2_api = (Get-FileSha256Safe $tplSvPath)
}

# ---- D09: Self-locking GPU lock (PID + heartbeat; detect existing lock owned by caller/same PID to prevent deadlock/theft) ----
$lockAcquiredBySelf = $false
$lockFilePath = Join-Path $base '.gpu-lock.json'
if (-not $SkipGpuLock) {
    $alreadyHeldByThisPid = $false
    if (Test-Path -LiteralPath $lockFilePath) {
        try {
            $exLock = Get-Content -LiteralPath $lockFilePath -Raw -Encoding utf8 | ConvertFrom-Json
            if ($exLock -and $exLock.PSObject.Properties['pid'] -and [int]$exLock.pid -eq $PID) {
                $alreadyHeldByThisPid = $true
                Write-Output "[Lock] Reusing caller's GPU lock (owner=$($exLock.owner), PID=$PID)"
            }
        } catch {}
    }
    if (-not $alreadyHeldByThisPid) {
        $etaMin = [math]::Max(15, ($EndSegment - $StartSegment + 1) * 10 + $(if ($SkipUpscale) { 0 } else { 5 }))
        & $lockScript -Action acquire -Owner $LockOwner -Purpose ("pipeline:{0} ({1})" -f $jobName, $runId) -EtaMinutes $etaMin -HolderPid $PID
        if ($LASTEXITCODE -ne 0) {
            foreach ($tf in $createdInputFiles) { Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue }
            throw "Failed to acquire GPU lock (exit=$LASTEXITCODE)"
        }
        $lockAcquiredBySelf = $true
    }
}

$proc = $null
$monitor = $null
$serverLog = Join-Path $jobOut ("comfy-server-{0}.log" -f $runId)
$serverErr = Join-Path $jobOut ("comfy-server-{0}.err.log" -f $runId)
$resCsvRun = Join-Path $jobOut ("resources-{0}.csv" -f $runId)
$resCsvAll = Join-Path $jobOut 'resources.csv'

function Start-ComfyServer {
    if (-not $main -or !(Test-Path -LiteralPath $main)) {
        throw "ComfyUI runtime main.py not found (configure paths.comfy_runtime in workbench.config.json): $main"
    }
    $busy = if ($cfg.ConflictProcesses.Count -gt 0) { Get-Process -Name $cfg.ConflictProcesses -ErrorAction SilentlyContinue } else { $null }
    $ports = if ($cfg.ConflictPorts.Count -gt 0) { Get-NetTCPConnection -LocalPort $cfg.ConflictPorts -State Listen -ErrorAction SilentlyContinue } else { $null }
    if ($busy -or $ports) { throw "Close active conflicting AI services/ports ($($cfg.ConflictPorts -join '/')) before running LongVideoPipeline." }

    $argsList = @(
        '-s', $main,
        '--base-directory', $base,
        '--listen', $cfg.VideoHost, '--port', "$port",
        '--disable-auto-launch', '--preview-method', 'none', '--disable-api-nodes',
        '--disable-all-custom-nodes',
        $(if ($disableFastDisk) { '--disable-fast-disk' } else { '--fast-disk' }),
        '--reserve-vram', (Format-InvariantFloat $reserveVram 2)
    )
    $sharedYaml = Join-Path $base 'shared-models.yaml'
    if (Test-Path -LiteralPath $sharedYaml) { $argsList += @('--extra-model-paths-config', $sharedYaml) }
    if ($cfg.WhitelistCustomNodes.Count -gt 0) { $argsList += (@('--whitelist-custom-nodes') + $cfg.WhitelistCustomNodes) }
    if ($vramHeadroom -gt 0) { $argsList += @('--vram-headroom', (Format-InvariantFloat $vramHeadroom 2)) }
    if ($asyncOffload -gt 0) { $argsList += @('--async-offload', "$asyncOffload") }
    if ($useSageAttn) { $argsList += '--use-sage-attention' }
    if ($enableTriton) { $argsList += '--enable-triton-backend' }
    if ($fastFlags.Count -gt 0) {
        $argsList += '--fast'
        $argsList += $fastFlags
    }
    return Start-Process -FilePath $python -ArgumentList $argsList -WorkingDirectory $base `
        -RedirectStandardOutput $serverLog -RedirectStandardError $serverErr -PassThru -WindowStyle Hidden
}

function Stop-ComfyServer($ServerProc) {
    if ($null -ne $ServerProc) {
        if (!$ServerProc.HasExited) {
            try { Stop-Process -Id $ServerProc.Id -Force -ErrorAction SilentlyContinue } catch {}
            Start-Sleep -Seconds 2
        }
    }
    $leftover = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
    foreach ($c in $leftover) {
        if ($null -eq $ServerProc -or $c.OwningProcess -eq $ServerProc.Id) {
            try { Stop-Process -Id $c.OwningProcess -Force -ErrorAction SilentlyContinue } catch {}
        }
    }
}

function Wait-ComfyReady($ServerProc) {
    for ($i = 0; $i -lt 60; $i++) {
        if ($ServerProc.HasExited) { throw "ComfyUI exited during startup (exit=$($ServerProc.ExitCode))" }
        try {
            $s = Invoke-RestMethod -Uri "$api/system_stats" -TimeoutSec 3
            if ($s) { return }
        } catch {}
        Start-Sleep -Seconds 2
    }
    throw "ComfyUI did not become ready on $api within 120s"
}

function Get-ErrLogSignature([string]$Path) {
    if (!(Test-Path -LiteralPath $Path)) { return '0:' }
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $len = $fs.Length
            $readLen = [int][math]::Min(8192, $len)
            if ($readLen -gt 0) {
                $null = $fs.Seek($len - $readLen, [IO.SeekOrigin]::Begin)
                $buf = New-Object byte[] $readLen
                $got = $fs.Read($buf, 0, $readLen)
                $txt = [Text.Encoding]::UTF8.GetString($buf, 0, $got)
                $lines = @($txt -split "`r?`n" | Select-Object -Last 25)
                return ("{0}:{1}" -f $len, ($lines -join '|'))
            }
            return ("{0}:" -f $len)
        } finally { $fs.Dispose() }
    } catch { return 'err' }
}

# ---- D05: Dual-criteria watchdog (MaxWallSec + StallTimeoutSec with bounded HTTP timeout) ----
function Invoke-ComfyGraph([hashtable]$Graph, [string]$StageTag = 'segment') {
    $body = @{ prompt = $Graph } | ConvertTo-Json -Depth 20
    $submitTo = [math]::Max(5, [math]::Min(60, $effectiveMaxSegSec))
    $resp = Invoke-RestMethod -Uri "$api/prompt" -Method Post -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec $submitTo
    $pidKey = $resp.prompt_id
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $stallSw = [Diagnostics.Stopwatch]::StartNew()
    $lastSig = Get-ErrLogSignature $serverErr
    $consecHttpErr = 0

    while ($true) {
        $remWall = $effectiveMaxSegSec - $sw.Elapsed.TotalSeconds
        if ($remWall -le 0) {
            throw "[$StageTag] Hard wall timeout exceeded (${effectiveMaxSegSec}s)"
        }
        Start-Sleep -Seconds ([math]::Max(1, [math]::Min(3, [int][math]::Ceiling($remWall))))
        if ($proc -and $proc.HasExited) {
            throw "[$StageTag] ComfyUI exited unexpectedly (exit=$($proc.ExitCode))"
        }

        if ($proc) {
            $curSig = Get-ErrLogSignature $serverErr
            if ($curSig -ne $lastSig) {
                $lastSig = $curSig
                $stallSw.Restart()
            }
            if ($curSig -match 'OutOfMemoryError|CUDA out of memory|Allocation on device') {
                throw "[$StageTag] CUDA OOM detected in ComfyUI log"
            }
            if ($stallSw.Elapsed.TotalSeconds -gt $effectiveStallSec) {
                throw "[$StageTag] Stall watchdog triggered: zero log/step progress for ${effectiveStallSec}s (likely VRAM hang)"
            }
        }

        if ($sw.Elapsed.TotalSeconds -gt $effectiveMaxSegSec) {
            throw "[$StageTag] Hard wall timeout exceeded (${effectiveMaxSegSec}s)"
        }

        $pollTo = [math]::Max(3, [math]::Min(15, [int][math]::Ceiling($effectiveMaxSegSec - $sw.Elapsed.TotalSeconds)))
        try {
            $hist = Invoke-RestMethod -Uri "$api/history/$pidKey" -TimeoutSec $pollTo
            $consecHttpErr = 0
        } catch {
            $consecHttpErr++
            if ($proc -and $proc.HasExited) { throw "[$StageTag] ComfyUI exited unexpectedly (exit=$($proc.ExitCode))" }
            if ($sw.Elapsed.TotalSeconds -gt $effectiveMaxSegSec) {
                throw "[$StageTag] Hard wall timeout exceeded (${effectiveMaxSegSec}s)"
            }
            if ($consecHttpErr -ge 15) {
                throw "[$StageTag] 15 consecutive HTTP poll errors ($($_.Exception.Message))"
            }
            continue
        }

        if ($hist.PSObject.Properties[$pidKey]) {
            $entry = $hist.$pidKey
            if ($entry.status.status_str -eq 'error') {
                throw ("[$StageTag] ComfyUI execution error: " + ($entry.status.messages | ConvertTo-Json -Depth 10 -Compress))
            }
            if ($entry.status.completed) {
                $sw.Stop()
                return @{ prompt_id = $pidKey; elapsed_s = [math]::Round($sw.Elapsed.TotalSeconds, 2); entry = $entry }
            }
        }
    }
}

function Free-Comfy {
    Invoke-RestMethod -Uri "$api/free" -Method Post -ContentType 'application/json' -Body '{"unload_models":true,"free_memory":true}' -TimeoutSec 30 | Out-Null
    Start-Sleep -Seconds 3
}

function Run-Ffmpeg([string[]]$FArgs) {
    $ErrorActionPreference = 'Continue'
    $out = & $ffmpeg @FArgs 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($code -ne 0) {
        $tail = ($out | Select-Object -Last 12) -join "`n"
        throw "ffmpeg failed ($code): $tail"
    }
}

# ---- D01 + D02 + D03 + D04 + D06 + D14 + R3-Bug1/Bug2: Boundary-locked temporal YCrCb stabilized stitch + seam assertions ----
function Stitch-Segments([string[]]$Files, [string]$OutFile, [int]$OverlapFrames = 5, [int]$Crf = 15, [bool[]]$CutFlags = @(), [bool]$DoGrade = $true, [bool]$DoLoudnorm = $true) {
    $partFile = "$OutFile.part.mp4"
    Remove-Item -LiteralPath $partFile -Force -ErrorAction SilentlyContinue

    $cutStr = ($CutFlags | ForEach-Object { if ($_) { '1' } else { '0' } }) -join ';'
    $jobAudioMode = 'h3_native'
    if ($job.PSObject.Properties['audio_mode'] -and $job.audio_mode) {
        $am = ([string]$job.audio_mode).ToLowerInvariant()
        if ($am -in @('h3_native', 'ambient_bed', 'mute', 'keep_raw')) { $jobAudioMode = $am }
        elseif ($am -in @('tts_external', 'breeze_lipsync')) { $jobAudioMode = 'ambient_bed' }
    }

    if ($Files.Count -gt 1) {
        # Multi-segment: use boundary-locked temporal YCrCb stabilizer + exact frame/audio stitch + |dY|<2 / |dRB|<2 seam assertion
        $hArgs = @(
            'stabilize-stitch',
            '--ffprobe', $ffprobe,
            '--ffmpeg', $ffmpeg,
            '--files', ($Files -join ';'),
            '--cut-flags', $cutStr,
            '--overlap', "$OverlapFrames",
            '--target-rb', $targetRb,
            '--audio-mode', $jobAudioMode,
            '--crf', "$Crf",
            '--max-av-ms', '20',
            '--max-seam-dy', '2.0',
            '--max-seam-drb', '2.0',
            '--out-file', $partFile
        )
        if ($DoGrade) { $hArgs += '--auto-grade' }
        if ($DoLoudnorm) { $hArgs += '--auto-loudnorm' }

        $stabRes = Invoke-HelperJson $hArgs
        if ($stabRes.ExitCode -ne 0 -or $null -eq $stabRes.Json -or -not $stabRes.Json.ok) {
            Remove-Item -LiteralPath $partFile -Force -ErrorAction SilentlyContinue
            throw "Stabilized stitch FAILED for ${OutFile}: $($stabRes.Raw)"
        }
        $s = $stabRes.Json
        Move-Item -LiteralPath $partFile -Destination $OutFile -Force

        $seamDesc = @($s.seams | ForEach-Object {
            $c = $_.continuity
            if ($null -ne $c) {
                $flag = if ($c.ok) { 'OK' } else { 'WARN' }
                "s$($_.seam_index):$($_.mode)(mad=$($_.mad_mean),dY=$($c.delta_y),dRB=$($c.delta_rb),$flag)"
            } else {
                "s$($_.seam_index):$($_.mode)(mad=$($_.mad_mean))"
            }
        }) -join ','

        if (-not $s.seam_continuity_ok) {
            Write-Warning ("[Stitch SEAM WARN] {0}: seam continuity exceeded |dY|<2 or |dRB|<2 -> {1}" -f [IO.Path]::GetFileName($OutFile), $seamDesc)
        }
        Write-Host ("[Stitch OK] {0}: frames={1}/{2}, av_delta={3}ms, audio={4}({5}dB), seams={6}" -f `
            [IO.Path]::GetFileName($OutFile), $s.actual_frames, $s.expected_frames, $s.av_delta_ms, $s.audio_mode, $s.mean_volume_db, $seamDesc) -ForegroundColor Green

        return [ordered]@{
            out_file = $OutFile
            expected_frames = [int]$s.expected_frames
            actual_frames = [int]$s.actual_frames
            video_duration_s = $s.video_duration_s
            audio_duration_s = $s.audio_duration_s
            av_delta_ms = $s.av_delta_ms
            audio_mode = $s.audio_mode
            mean_volume_db = $s.mean_volume_db
            target_rb = $s.target_rb
            seam_continuity_ok = [bool]$s.seam_continuity_ok
            seam_checks = $s.seam_checks
            seams = $s.seams
            segment_tones = $s.segment_tones
        }
    }

    # Single-segment fast path via FFmpeg filter_complex
    $hArgs = @(
        'seam-and-tone',
        '--ffprobe', $ffprobe,
        '--ffmpeg', $ffmpeg,
        '--files', ($Files -join ';'),
        '--cut-flags', $cutStr,
        '--overlap', "$OverlapFrames",
        '--target-rb', $targetRb,
        '--audio-mode', $jobAudioMode
    )
    if ($DoGrade -and $Files.Count -gt 1) { $hArgs += '--auto-grade' }
    if ($DoLoudnorm) { $hArgs += '--auto-loudnorm' }

    $planRes = Invoke-HelperJson $hArgs
    if ($planRes.ExitCode -ne 0 -or $null -eq $planRes.Json) {
        throw "seam-and-tone analysis failed: $($planRes.Raw)"
    }
    $plan = $planRes.Json

    $inArgs = @('-y')
    for ($i = 0; $i -lt $Files.Count; $i++) { $inArgs += @('-i', $Files[$i]) }

    $vPreset = if ($Crf -eq 0) { 'ultrafast' } else { 'medium' }
    $allArgs = $inArgs + @(
        '-filter_complex', [string]$plan.filter_complex,
        '-map', '[vout]', '-map', '[aout]',
        '-c:v', 'libx264', '-crf', "$Crf", '-preset', $vPreset, '-pix_fmt', 'yuv420p', '-fps_mode', 'passthrough',
        '-c:a', 'aac', '-ar', '32000', '-ac', '2', '-b:a', '192k', $partFile
    )
    Run-Ffmpeg $allArgs

    # D01 + D02 hard assertion: exact frame conservation & |A-V| < 20ms
    $verRes = Invoke-HelperJson @('verify', '--ffprobe', $ffprobe, '--ffmpeg', $ffmpeg, '--file', $partFile, '--expected-frames', "$($plan.expected_frames)", '--max-av-ms', '20', '--measure-vol')
    if ($verRes.ExitCode -ne 0 -or $null -eq $verRes.Json -or -not $verRes.Json.ok) {
        Remove-Item -LiteralPath $partFile -Force -ErrorAction SilentlyContinue
        throw "Post-stitch verification FAILED for ${OutFile}: $($verRes.Raw)"
    }

    Move-Item -LiteralPath $partFile -Destination $OutFile -Force
    Write-Host ("[Stitch OK] {0}: frames={1}/{2}, av_delta={3}ms, audio={4}({5}dB), seams={6}" -f `
        [IO.Path]::GetFileName($OutFile), $verRes.Json.frames, $plan.expected_frames, $verRes.Json.av_delta_ms, $jobAudioMode, $verRes.Json.mean_volume_db, `
        (($plan.seams | ForEach-Object { "s$($_.seam_index):$($_.mode)(mad=$($_.mad_mean))" }) -join ',')) -ForegroundColor Green
    return [ordered]@{
        out_file = $OutFile
        expected_frames = [int]$plan.expected_frames
        actual_frames = [int]$verRes.Json.frames
        video_duration_s = $verRes.Json.video_duration_s
        audio_duration_s = $verRes.Json.audio_duration_s
        av_delta_ms = $verRes.Json.av_delta_ms
        audio_mode = $jobAudioMode
        mean_volume_db = $verRes.Json.mean_volume_db
        target_rb = $plan.target_rb
        seam_continuity_ok = $true
        seam_checks = @()
        seams = $plan.seams
        segment_tones = @($plan.segments | ForEach-Object { [ordered]@{ index = $_.index; rb = $_.tone.RB; grade_k = $_.grade_k; vol_db = $_.mean_volume_db } })
    }
}

function Build-SegMeta([int]$Idx, [string]$PromptSha, [string]$TplSha, [int]$W, [int]$H, [int]$Frames, [int]$ActualFrames) {
    $samplerName = if ($job.PSObject.Properties['sampler_name'] -and $job.sampler_name) { [string]$job.sampler_name } else { 'euler' }
    $schedName = if ($job.PSObject.Properties['scheduler'] -and $job.scheduler) { [string]$job.scheduler } else { 'simple' }
    $segRefObj = $job.segments[$Idx - 1]
    $ffRawPath = if ($segRefObj.PSObject.Properties['first_frame'] -and $segRefObj.first_frame) { [string]$segRefObj.first_frame } else { '' }
    $lfRawPath = if ($segRefObj.PSObject.Properties['last_frame'] -and $segRefObj.last_frame) { [string]$segRefObj.last_frame } else { '' }
    $effRefsArr = if ($segRefObj.PSObject.Properties['ref_images'] -and $null -ne $segRefObj.ref_images) { @($segRefObj.ref_images | ForEach-Object { [string]$_ }) } else { @($job.ref_images | ForEach-Object { [string]$_ }) }
    $gaRawPath = if ($segGuideAudioPaths.ContainsKey($Idx)) { [string]$segGuideAudioPaths[$Idx] } else { '' }
    $pTxt = [string]$segRefObj.prompt
    $pPrev = if ($pTxt.Length -gt 240) { $pTxt.Substring(0, 240) + '...' } else { $pTxt }
    return [ordered]@{
        run_id = $runId
        segment_id = $Idx
        unet_name = [string]$job.unet_name
        width = $W
        height = $H
        length = $Frames
        actual_frames = $ActualFrames
        steps = [int]$job.steps
        seed = ([int64]$job.seed + $Idx - 1)
        sampler_name = $samplerName
        scheduler = $schedName
        prompt_sha256 = $PromptSha
        prompt_preview = $pPrev
        template_sha256 = $TplSha
        ref_images_sha256 = ($refImgHashes -join ',')
        seg_ref_images_paths = $effRefsArr
        seg_ref_images_sha256 = $segRefImgHashes[$Idx]
        ref_audios_sha256 = ($refAudHashes -join ',')
        first_frame_path = $ffRawPath
        first_frame_sha256 = $segFirstFrameHashes[$Idx]
        last_frame_path = $lfRawPath
        last_frame_sha256 = $segLastFrameHashes[$Idx]
        guide_audio_path = $gaRawPath
        guide_audio_sha256 = $segGuideAudioHashes[$Idx]
        created_at = (Get-Date -Format o)
    }
}

# Unified strict segment reuse predicate (used by BOTH -Resume -SkipUpscale precheck AND main -Resume loop; fixes Traps 1 & 2)
function Test-SegReusable([int]$Idx, [string]$SegFile, [string]$SegMetaFile, [int]$ExpLen, [string]$PromptSha) {
    if (!(Test-Path -LiteralPath $SegFile) -or !(Test-Path -LiteralPath $SegMetaFile)) { return $null }
    try {
        $rm = Get-Content -LiteralPath $SegMetaFile -Raw -Encoding utf8 | ConvertFrom-Json
        $rp = Invoke-HelperJson @('probe', '--ffprobe', $ffprobe, '--file', $SegFile)
        if ($rp.ExitCode -ne 0 -or $null -eq $rp.Json -or [int]$rp.Json.frames -ne $ExpLen) { return $null }
        if ([string]$rm.prompt_sha256 -ne $PromptSha) { return $null }
        if ([int]$rm.width -ne $activeWidth -or [int]$rm.height -ne $activeHeight) { return $null }
        if ([string]$rm.unet_name -ne [string]$job.unet_name) { return $null }
        $expSeed = [int64]$job.seed + $Idx - 1
        if ($rm.PSObject.Properties['seed'] -and [int64]$rm.seed -ne $expSeed) { return $null }
        if ($rm.PSObject.Properties['steps'] -and [int]$rm.steps -ne [int]$job.steps) { return $null }

        # Trap 1: missing first_frame_sha256 is NEVER silently treated as a match -> WARN & force safe re-render
        $ffExp = if ($segFirstFrameHashes.ContainsKey($Idx)) { [string]$segFirstFrameHashes[$Idx] } else { '' }
        if (-not $rm.PSObject.Properties['first_frame_sha256']) {
            Write-Warning ("[Seg $Idx] [Resume] meta missing first_frame_sha256 (legacy meta) -> forcing safe re-render")
            return $null
        }
        if ([string]$rm.first_frame_sha256 -ne $ffExp) { return $null }

        $lfExp = if ($segLastFrameHashes.ContainsKey($Idx)) { [string]$segLastFrameHashes[$Idx] } else { '' }
        if ($lfExp -and (-not $rm.PSObject.Properties['last_frame_sha256'] -or [string]$rm.last_frame_sha256 -ne $lfExp)) { return $null }
        if ($rm.PSObject.Properties['last_frame_sha256'] -and [string]$rm.last_frame_sha256 -ne $lfExp) { return $null }

        # Trap 2: verify per-segment isolated ref_images hash (if seg overrides ref_images and legacy meta lacks seg_ref_images_sha256 -> WARN & re-render)
        $segRefExp = if ($segRefImgHashes.ContainsKey($Idx)) { [string]$segRefImgHashes[$Idx] } else { '' }
        if ($rm.PSObject.Properties['seg_ref_images_sha256']) {
            if ([string]$rm.seg_ref_images_sha256 -ne $segRefExp) { return $null }
        } elseif ($segHasRefOverride[$Idx]) {
            Write-Warning ("[Seg $Idx] [Resume] segment overrides ref_images but legacy meta lacks seg_ref_images_sha256 -> forcing safe re-render")
            return $null
        } elseif (-not $rm.PSObject.Properties['ref_images_sha256'] -or [string]$rm.ref_images_sha256 -ne $segRefExp) {
            return $null
        }

        # Trap 4: if guide_audio changed/added, re-render to apply waveform lip-sync
        $gaExp = if ($segGuideAudioHashes.ContainsKey($Idx)) { [string]$segGuideAudioHashes[$Idx] } else { '' }
        $gaMeta = if ($rm.PSObject.Properties['guide_audio_sha256']) { [string]$rm.guide_audio_sha256 } else { '' }
        if ($gaMeta -ne $gaExp) { return $null }

        return $rp
    } catch {
        return $null
    }
}

try {
    $needComfy = ($StartSegment -le $EndSegment) -or (-not $SkipUpscale)
    if ($needComfy -and $Resume -and $SkipUpscale) {
        $allCanReuse = $true
        for ($chkIdx = $StartSegment; $chkIdx -le $EndSegment; $chkIdx++) {
            $chkSeg = $job.segments[$chkIdx - 1]
            $chkFile = Join-Path $jobOut ("seg{0:D2}.mp4" -f $chkIdx)
            $chkMeta = Join-Path $jobOut ("seg{0:D2}.meta.json" -f $chkIdx)
            $chkLen = if ($chkSeg.PSObject.Properties['length'] -and [int]$chkSeg.length -gt 0) { Snap-H3Length ([int]$chkSeg.length) } else { $snappedLength }
            $chkSha = Get-StringSha256 ([string]$chkSeg.prompt)
            if ($null -eq (Test-SegReusable -Idx $chkIdx -SegFile $chkFile -SegMetaFile $chkMeta -ExpLen $chkLen -PromptSha $chkSha)) {
                $allCanReuse = $false; break
            }
        }
        if ($allCanReuse) {
            $needComfy = $false
            Write-Host "[Resume] All target segments verified on disk (prompt/res/unet/seed/steps/first_frame/seg_ref_images/guide_audio) & -SkipUpscale active -> skipping ComfyUI server launch" -ForegroundColor Cyan
        }
    }
    $reusedExistingServer = $false
    if ($needComfy) {
        if ($ReuseServer) {
            try {
                $sCheck = Invoke-RestMethod -Uri "$api/system_stats" -TimeoutSec 3
                if ($sCheck) {
                    $reusedExistingServer = $true
                    Write-Output "Reusing active ComfyUI server on $api (run_id=$runId)"
                }
            } catch {}
        }
        if (-not $reusedExistingServer) {
            $proc = Start-ComfyServer
        }
    }

    # D08: Per-run resources CSV + non-truncating cumulative resources.csv (UTF-8 no-BOM, multi-GPU safe) + D09 heartbeat renew
    $monitor = Start-Job -ArgumentList $resCsvRun, $resCsvAll, $lockScript, $LockOwner, $PID, $lockAcquiredBySelf -ScriptBlock {
        param($destRun, $destAll, $lockPs, $ownerName, $holderId, $doRenew)
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $hdr = "time,available_ram_mib,commit_used_mib,commit_free_mib,gpu_used_mib,gpu_free_mib,gpu_temp_c,gpu_power_w,gpu_util_pct`r`n"
        [IO.File]::WriteAllText($destRun, $hdr, $utf8NoBom)
        if (-not (Test-Path -LiteralPath $destAll)) { [IO.File]::WriteAllText($destAll, $hdr, $utf8NoBom) }
        $tick = 0
        while ($true) {
            try {
                $m = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory
                $cu = [math]::Round($m.CommittedBytes / 1MB)
                $cl = [math]::Round($m.CommitLimit / 1MB)
                $gRaw = @(& nvidia-smi --query-gpu=memory.used,memory.free,temperature.gpu,power.draw,utilization.gpu --format=csv,noheader,nounits)
                $gFirst = if ($gRaw.Count -gt 0) { ([string]$gRaw[0]).Trim() -replace ', ',',' } else { '0,0,0,0,0' }
                $line = ("{0},{1},{2},{3},{4}`r`n" -f (Get-Date -Format o), $m.AvailableMBytes, $cu, ($cl - $cu), $gFirst)
                [IO.File]::AppendAllText($destRun, $line, $utf8NoBom)
                [IO.File]::AppendAllText($destAll, $line, $utf8NoBom)
            } catch {}
            $tick++
            if ($doRenew -and ($tick % 10 -eq 0)) {
                try { & $lockPs -Action renew -Owner $ownerName -HolderPid $holderId | Out-Null } catch {}
            }
            Start-Sleep -Seconds 3
        }
    }

    if ($needComfy -and -not $reusedExistingServer) {
        Wait-ComfyReady $proc
        Write-Output "ComfyUI ready on $api (PID=$($proc.Id), run_id=$runId)"
    } elseif ($reusedExistingServer) {
        Write-Output "ComfyUI reused on $api (skip cold start, run_id=$runId)"
    } else {
        Write-Output "Stitch-only mode (no ComfyUI startup needed, run_id=$runId)"
    }

    $comfyVersion = Get-ComfyVersion
    $report = [ordered]@{
        run_id = $runId
        job_name = $jobName
        job_config_path = (Resolve-Path -LiteralPath $JobConfig).Path
        job_config_sha256 = $jobConfigSha
        comfyui_version = $comfyVersion
        started_at = (Get-Date -Format o)
        unet_name = [string]$job.unet_name
        requested_res = "${reqWidth}x${reqHeight}"
        active_res = "${activeWidth}x${activeHeight}"
        length = $snappedLength
        steps = [int]$job.steps
        seed = [int64]$job.seed
        sampler_name = $(if ($job.PSObject.Properties['sampler_name'] -and $job.sampler_name) { [string]$job.sampler_name } else { 'euler' })
        scheduler = $(if ($job.PSObject.Properties['scheduler'] -and $job.scheduler) { [string]$job.scheduler } else { 'simple' })
        tone = $toneName
        anti_flicker = $antiFlicker
        optical_realism = $opticalRealism
        upscale_engine = $upscaleEngine
        upscale_model = $(if ($job.PSObject.Properties['upscale_model']) { [string]$job.upscale_model } else { '' })
        upscale_blend = $upscaleBlend
        use_sage_attention = $useSageAttn
        fast_flags = $fastFlags
        reserve_vram = $reserveVram
        disable_fast_disk = $disableFastDisk
        async_offload_streams = $asyncOffload
        chain_ref_video = $chainRefVideo
        oom_downgrades = $oomDowngrades
        template_hashes = $templateHashes
        ref_images = @($job.ref_images)
        ref_images_sha256 = $refImgHashes
        ref_audios_sha256 = $refAudHashes
        server_log = $serverLog
        server_err_log = $serverErr
        resources_csv = $resCsvRun
        segments = @()
    }

    $runtimeDowngradedOnce = $false
    $prevSegRerendered = $false
    for ($idx = $StartSegment; $idx -le $EndSegment; $idx++) {
        $seg = $job.segments[$idx - 1]
        $segTag = ("{0}-seg{1:D2}" -f $jobName, $idx)
        $segFile = Join-Path $jobOut ("seg{0:D2}.mp4" -f $idx)
        $segMetaFile = Join-Path $jobOut ("seg{0:D2}.meta.json" -f $idx)
        $isCutSeg = ($idx -eq 1) -or ($seg.PSObject.Properties['cut'] -and [bool]$seg.cut)
        $promptSha = Get-StringSha256 ([string]$seg.prompt)
        $tplUsedSha = if ($isCutSeg) { $templateHashes.cut_api } else { $templateHashes.continue_api }
        $segLenResume = if ($seg.PSObject.Properties['length'] -and [int]$seg.length -gt 0) { Snap-H3Length ([int]$seg.length) } else { $snappedLength }

        # Idempotent auto-resume (-Resume): skip already-verified matching segments cleanly (uses unified Test-SegReusable)
        if ($Resume -and ($isCutSeg -or -not $prevSegRerendered)) {
            $rpReuse = Test-SegReusable -Idx $idx -SegFile $segFile -SegMetaFile $segMetaFile -ExpLen $segLenResume -PromptSha $promptSha
            if ($null -ne $rpReuse) {
                Write-Host ("[Seg $idx] [Resume] Reusing verified segment -> $segFile (${segLenResume}f, prompt/res/unet/seed/steps/first_frame/seg_ref_images/guide_audio matched)" -f $idx) -ForegroundColor Cyan
                $report.segments += [ordered]@{
                    id = $idx; elapsed_s = 0.0; file = $segFile; reused = $true
                    frames = [int]$rpReuse.Json.frames; seed = ([int64]$job.seed + $idx - 1)
                    prompt_sha256 = $promptSha; template_sha256 = $tplUsedSha
                    resolution = "${activeWidth}x${activeHeight}"
                }
                continue
            }
        }
        $prevSegRerendered = $true

        $segDone = $false
        while (-not $segDone) {
            try {
                # Honor per-segment length, chain_ref_video, vae_tiled & optional text_encoder overrides
                $segLength = if ($seg.PSObject.Properties['length'] -and [int]$seg.length -gt 0) { Snap-H3Length ([int]$seg.length) } else { $snappedLength }
                $segChainRef = $chainRefVideo -or ($seg.PSObject.Properties['chain_ref_video'] -and [bool]$seg.chain_ref_video)
                $segVaeTiled = if ($seg.PSObject.Properties['vae_tiled'] -and $seg.vae_tiled) { $seg.vae_tiled } elseif ($job.PSObject.Properties['vae_tiled'] -and $job.vae_tiled) { $job.vae_tiled } else { $null }
                $segTeName = if ($job.PSObject.Properties['text_encoder'] -and ![string]::IsNullOrWhiteSpace($job.text_encoder)) { [string]$job.text_encoder } else { $cfg.Models.VideoTextEncoder }

                if ($isCutSeg) {
                    $tpl = Get-Content -LiteralPath $tplCutPath -Raw -Encoding utf8 | ConvertFrom-Json
                    $tpl.'1'.inputs.unet_name = $job.unet_name
                    if ($segTeName -and $tpl.PSObject.Properties['2']) { $tpl.'2'.inputs.clip_name = $segTeName }
                    $tpl.'5'.inputs.width = $activeWidth
                    $tpl.'5'.inputs.height = $activeHeight
                    $tpl.'5'.inputs.length = $segLength
                    $tpl.'5'.inputs.prompt = $seg.prompt
                    $tpl.'6'.inputs.noise_seed = ([int64]$job.seed + $idx - 1)
                    $tpl.'8'.inputs.steps = [int]$job.steps
                } else {
                    $prevFile = Join-Path $jobOut ("seg{0:D2}.mp4" -f ($idx - 1))
                    if (!(Test-Path -LiteralPath $prevFile)) { throw "Missing previous segment $prevFile" }
                    $prevProbe = Invoke-HelperJson @('probe', '--ffprobe', $ffprobe, '--file', $prevFile)
                    if ($prevProbe.ExitCode -ne 0 -or $null -eq $prevProbe.Json) { throw "Cannot probe previous segment $prevFile" }
                    $totalFrames = [int]$prevProbe.Json.frames
                    $startFrame = $totalFrames - 5
                    $startSec = Format-InvariantFloat ([math]::Round($startFrame / 24.0, 6)) 6
                    $guideMp4 = Join-Path $inputDir $guideName
                    Write-Output "[Seg $idx] Extracting lossless 5-frame+audio guide from $prevFile (frames $startFrame..$($totalFrames-1), t=${startSec}s)..."
                    Run-Ffmpeg @('-y', '-i', $prevFile, '-vf', "select='gte(n,$startFrame)',setpts=PTS-STARTPTS",
                        '-af', "atrim=start=$startSec,asetpts=PTS-STARTPTS",
                        '-c:v', 'libx264', '-crf', '0', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-r', '24',
                        '-c:a', 'aac', '-ar', '32000', '-ac', '2', '-b:a', '192k', $guideMp4)

                    $tpl = Get-Content -LiteralPath $tplContPath -Raw -Encoding utf8 | ConvertFrom-Json
                    $tpl.'1'.inputs.unet_name = $job.unet_name
                    if ($segTeName -and $tpl.PSObject.Properties['2']) { $tpl.'2'.inputs.clip_name = $segTeName }
                    $tpl.'5'.inputs.width = $activeWidth
                    $tpl.'5'.inputs.height = $activeHeight
                    $tpl.'5'.inputs.length = $segLength
                    $tpl.'5'.inputs.prompt = $seg.prompt
                    $tpl.'6'.inputs.noise_seed = ([int64]$job.seed + $idx - 1)
                    $tpl.'8'.inputs.steps = [int]$job.steps
                    $tpl.'20'.inputs.file = $guideName
                }

                # D14 (2026-12-10): CRF 12 visually-lossless High/yuv420p intermediate (avoids CRF 0 High 4:4:4 Predictive player black-screen)
                $rawPrefix = ("H3/jobs/{0}/raw-seg{1:D2}-{2}" -f $jobName, $idx, $runId)
                $tpl.'14'.inputs = [pscustomobject]@{
                    format = 'mp4'
                    'format.codec' = 'h264'
                    'format.codec.encoding' = 're-encode'
                    'format.codec.encoding.crf' = 12.0
                    filename_prefix = $rawPrefix
                    video = @('13', 0)
                }

                $g = @{}
                foreach ($p in $tpl.PSObject.Properties) { $g[$p.Name] = $p.Value }
                if ($job.PSObject.Properties['sampler_name'] -and ![string]::IsNullOrWhiteSpace($job.sampler_name)) {
                    $g['7'].inputs.sampler_name = [string]$job.sampler_name
                }
                if ($job.PSObject.Properties['scheduler'] -and ![string]::IsNullOrWhiteSpace($job.scheduler)) {
                    $g['8'].inputs.scheduler = [string]$job.scheduler
                }
                $activeModelNode = '17'
                if ($useSageAttn) {
                    $g['17'].inputs.model = @('1', 0)
                    $g.Remove('16')
                    Write-Output "[Seg $idx] Attention backend: SageAttention2 (--use-sage-attention)"
                } elseif ($job.PSObject.Properties['attention_backend'] -and ![string]::IsNullOrWhiteSpace($job.attention_backend)) {
                    $g['16'].inputs.attention = [string]$job.attention_backend
                }
                if ($job.PSObject.Properties['sparse_attention'] -and $job.sparse_attention) {
                    $sa = $job.sparse_attention
                    $saTau = if ($sa -is [PSCustomObject] -and $sa.PSObject.Properties['tau']) { [double]$sa.tau } else { 1.3 }
                    $saStart = if ($sa -is [PSCustomObject] -and $sa.PSObject.Properties['start_percent']) { [double]$sa.start_percent } else { 0.2 }
                    $saEnd = if ($sa -is [PSCustomObject] -and $sa.PSObject.Properties['end_percent']) { [double]$sa.end_percent } else { 1.0 }
                    $saExtra = if ($sa -is [PSCustomObject] -and $sa.PSObject.Properties['extra_tokens']) { [int]$sa.extra_tokens } else { 256 }
                    $saMinTok = if ($sa -is [PSCustomObject] -and $sa.PSObject.Properties['min_tokens']) { [int]$sa.min_tokens } else { 12288 }
                    $saSink = if ($sa -is [PSCustomObject] -and $sa.PSObject.Properties['sink_conditioning']) { [string]$sa.sink_conditioning } else { 'exact_kv_and_rows' }
                    $g['18'] = @{
                        inputs = @{
                            model = @('17', 0); selection = 'sol-attn'; 'selection.tau' = $saTau
                            start_percent = $saStart; end_percent = $saEnd; dense_blocks = ''
                            min_tokens = $saMinTok; extra_tokens = $saExtra; sink_conditioning = $saSink; verbose = $true
                        }
                        class_type = 'BlockSparseAttention'
                    }
                    $activeModelNode = '18'
                    $g['8'].inputs.model = @('18', 0)
                    $g['9'].inputs.model = @('18', 0)
                    Write-Output "[Seg $idx] BlockSparseAttention enabled (sol-attn tau=$saTau)"
                }

                # Optional Multimodal Ref2VA + Per-Segment Isolated ref_images (supports [] to clear refs on empty shots) + opt-in chain_ref_video
                $segRefImgNames = @($refImgNames)
                if ($seg.PSObject.Properties['ref_images'] -and $null -ne $seg.ref_images) {
                    $segRefImgNames = @()
                    for ($srIdx = 0; $srIdx -lt $seg.ref_images.Count; $srIdx++) {
                        $srcSImg = Resolve-WorkbenchPath ([string]$seg.ref_images[$srIdx]) $base
                        if (!(Test-Path -LiteralPath $srcSImg)) { throw "Missing seg $idx ref_image: $srcSImg" }
                        $extS = [IO.Path]::GetExtension($srcSImg)
                        $dstSName = ("{0}-seg{1:D2}-refimg-{2}{3}" -f $inPrefix, $idx, $srIdx, $extS)
                        $dstSPath = Join-Path $inputDir $dstSName
                        Copy-Item -LiteralPath $srcSImg -Destination $dstSPath -Force
                        Add-TrackedInput $dstSPath
                        $segRefImgNames += $dstSName
                    }
                }
                $segRefVids = @($refVidNames)
                if ($segChainRef -and $idx -gt 1) {
                    $prevSegForRef = Join-Path $jobOut ("seg{0:D2}.mp4" -f ($idx - 1))
                    if (Test-Path -LiteralPath $prevSegForRef) {
                        $chainName = ("{0}-chain-ref-{1:D2}.mp4" -f $inPrefix, $idx)
                        Copy-Item -LiteralPath $prevSegForRef -Destination (Join-Path $inputDir $chainName) -Force
                        $segRefVids += $chainName
                    }
                }
                if ($segRefImgNames.Count -gt 0 -or $refAudNames.Count -gt 0 -or $segRefVids.Count -gt 0) {
                    $refSize = if ($job.PSObject.Properties['ref_image_size']) { [string]$job.ref_image_size } else { 'match' }
                    $refInputs = @{
                        clip = @('15', 0); vae = @('3', 0); audio_vae = @('4', 0)
                        prompt = $seg.prompt; width = $activeWidth; height = $activeHeight; length = $segLength
                        ref_image_size = $refSize
                    }
                    for ($r = 0; $r -lt $segRefImgNames.Count; $r++) {
                        $loadId = [string](40 + $r)
                        $g[$loadId] = @{ inputs = @{ image = $segRefImgNames[$r] }; class_type = 'LoadImage' }
                        $refInputs["ref_images.ref_image_$r"] = @($loadId, 0)
                    }
                    for ($v = 0; $v -lt $segRefVids.Count; $v++) {
                        $vidLoadId = [string](70 + $v)
                        $vidCompId = [string](75 + $v)
                        $g[$vidLoadId] = @{ inputs = @{ file = $segRefVids[$v] }; class_type = 'LoadVideo' }
                        $g[$vidCompId] = @{ inputs = @{ video = @($vidLoadId, 0) }; class_type = 'GetVideoComponents' }
                        $refInputs["ref_videos.ref_video_$v"] = @($vidCompId, 0)
                        if ($job.PSObject.Properties['ref_video_include_audio'] -and [bool]$job.ref_video_include_audio) {
                            $refInputs["ref_video_audios.ref_video_audio_$v"] = @($vidCompId, 1)
                        }
                    }
                    for ($a = 0; $a -lt $refAudNames.Count; $a++) {
                        $audLoadId = [string](60 + $a)
                        $g[$audLoadId] = @{ inputs = @{ audio = $refAudNames[$a] }; class_type = 'LoadAudio' }
                        $refInputs["ref_audios.ref_audio_$a"] = @($audLoadId, 0)
                    }
                    $g['5'] = @{ inputs = $refInputs; class_type = 'MiniMaxH3ReferenceToVideo' }
                    Write-Output "[Seg $idx] Ref2VA enabled: $($segRefImgNames.Count) img ($refSize, isolated=$($seg.PSObject.Properties['ref_images'] -ne $null)), $($segRefVids.Count) vid, $($refAudNames.Count) aud"
                }

                if ($isCutSeg -and $segFirstFrames.ContainsKey($idx)) {
                    $g['50'] = @{ inputs = @{ image = $segFirstFrames[$idx] }; class_type = 'LoadImage' }
                    $g['51'] = @{
                        inputs = @{ positive = @('5', 0); vae = @('3', 0); latent = @('5', 1); image = @('50', 0); frame_idx = 0 }
                        class_type = 'MiniMaxH3AddGuide'
                    }
                    $g['9'].inputs.conditioning = @('51', 0)
                    Write-Output "[Seg $idx] First-frame keyframe lock enabled: $($segFirstFrames[$idx])"
                }

                # R4 Breakthrough: Native Waveform-Locked Lip-Sync via MiniMaxH3AddGuide(audio=..., audio_vae=@('4',0), frame_idx=0)
                if ($segGuideAudioPaths.ContainsKey($idx) -and ![string]::IsNullOrWhiteSpace($segGuideAudioPaths[$idx])) {
                    $gAudSrc = $segGuideAudioPaths[$idx]
                    if (!(Test-Path -LiteralPath $gAudSrc)) { throw "Missing seg $idx guide_audio: $gAudSrc" }
                    $gAudExt = [IO.Path]::GetExtension($gAudSrc)
                    $gAudName = ("{0}-seg{1:D2}-guide-audio{2}" -f $inPrefix, $idx, $gAudExt)
                    $gAudDst = Join-Path $inputDir $gAudName
                    Copy-Item -LiteralPath $gAudSrc -Destination $gAudDst -Force
                    Add-TrackedInput $gAudDst
                    $g['52'] = @{ inputs = @{ audio = $gAudName }; class_type = 'LoadAudio' }
                    $curCond = $g['9'].inputs.conditioning
                    $g['53'] = @{
                        inputs = @{
                            positive = $curCond
                            audio_vae = @('4', 0)
                            latent = @('5', 1)
                            audio = @('52', 0)
                            frame_idx = 0
                        }
                        class_type = 'MiniMaxH3AddGuide'
                    }
                    $g['9'].inputs.conditioning = @('53', 0)
                    Write-Output "[Seg $idx] Native Audio-Driven Lip-Sync guide enabled: $gAudName (frame_idx=0)"
                }

                # One-Take / FL2VA Bridge: Optional last-frame anchor via chained MiniMaxH3AddGuide(frame_idx=-1)
                if ($segLastFrames.ContainsKey($idx)) {
                    $g['54'] = @{ inputs = @{ image = $segLastFrames[$idx] }; class_type = 'LoadImage' }
                    $curCondLf = $g['9'].inputs.conditioning
                    $g['55'] = @{
                        inputs = @{
                            positive = $curCondLf
                            vae = @('3', 0)
                            latent = @('5', 1)
                            image = @('54', 0)
                            frame_idx = -1
                        }
                        class_type = 'MiniMaxH3AddGuide'
                    }
                    $g['9'].inputs.conditioning = @('55', 0)
                    Write-Output "[Seg $idx] Last-frame bridge lock enabled (One-Take / FL2VA target): $($segLastFrames[$idx]) (frame_idx=-1)"
                }

                if ($seg.PSObject.Properties['control_video'] -and ![string]::IsNullOrWhiteSpace($seg.control_video)) {
                    $ctrlStrength = if ($seg.PSObject.Properties['control_strength']) { [double]$seg.control_strength } else { 0.9 }
                    $ctrlFile = Resolve-WorkbenchPath ([string]$seg.control_video) $base
                    if (Test-Path -LiteralPath $ctrlFile) {
                        $dstName = ("{0}-ctrl-seg{1:D2}.mp4" -f $inPrefix, $idx)
                        Copy-Item -LiteralPath $ctrlFile -Destination (Join-Path $inputDir $dstName) -Force
                        $ctrlFile = $dstName
                    }
                    $cnPatchName = if ($job.PSObject.Properties['controlnet_model'] -and ![string]::IsNullOrWhiteSpace($job.controlnet_model)) { [string]$job.controlnet_model } else { $cfg.Models.ControlNet }
                    $g['30'] = @{ inputs = @{ name = $cnPatchName }; class_type = 'ModelPatchLoader' }
                    $g['31'] = @{ inputs = @{ file = $ctrlFile }; class_type = 'LoadVideo' }
                    $g['32'] = @{ inputs = @{ video = @('31', 0) }; class_type = 'GetVideoComponents' }
                    $g['33'] = @{
                        inputs = @{
                            model = @($activeModelNode, 0); model_patch = @('30', 0); vae = @('3', 0)
                            strength = $ctrlStrength; start_percent = 0.0; end_percent = 1.0; control_video = @('32', 0)
                        }
                        class_type = 'MiniMaxH3FunControlNetApply'
                    }
                    $g['8'].inputs.model = @('33', 0)
                    $g['9'].inputs.model = @('33', 0)
                    Write-Output "[Seg $idx] ControlNet enabled: $ctrlFile (strength=$ctrlStrength)"
                }

                if ($segVaeTiled) {
                    $vt = $segVaeTiled
                    $vtTile = if ($vt -is [PSCustomObject] -and $vt.PSObject.Properties['tile_size']) { [int]$vt.tile_size } else { 512 }
                    $vtOv = if ($vt -is [PSCustomObject] -and $vt.PSObject.Properties['overlap']) { [int]$vt.overlap } else { 64 }
                    $vtTSize = if ($vt -is [PSCustomObject] -and $vt.PSObject.Properties['temporal_size']) { [int]$vt.temporal_size } else { 64 }
                    $vtTOv = if ($vt -is [PSCustomObject] -and $vt.PSObject.Properties['temporal_overlap']) { [int]$vt.temporal_overlap } else { 8 }
                    $g['11'] = @{
                        inputs = @{ samples = @('10', 0); vae = @('3', 0); tile_size = $vtTile; overlap = $vtOv; temporal_size = $vtTSize; temporal_overlap = $vtTOv }
                        class_type = 'VAEDecodeTiled'
                    }
                }

                Write-Output "[Seg $idx] Rendering $segTag (${activeWidth}x${activeHeight}, ${segLength}f, $($job.steps) steps, High CRF 12)..."
                $res = Invoke-ComfyGraph $g ("seg{0:D2}" -f $idx)

                # D06: Strict output lookup by runId prefix + exact ffprobe frame-count check
                $rawOut = Get-ChildItem -LiteralPath $jobOut -Filter ("raw-seg{0:D2}-{1}*.mp4" -f $idx, $runId) | Sort-Object LastWriteTime -Descending | Select-Object -First 1
                if (!$rawOut) { throw "Output for segment $idx (run=$runId) not found in $jobOut" }
                $segProbe = Invoke-HelperJson @('probe', '--ffprobe', $ffprobe, '--file', $rawOut.FullName)
                if ($segProbe.ExitCode -ne 0 -or $null -eq $segProbe.Json) { throw "ffprobe failed on $($rawOut.FullName)" }
                if ([int]$segProbe.Json.frames -ne $segLength) {
                    throw "Segment $idx frame count mismatch: got $($segProbe.Json.frames), expected $segLength"
                }

                # Atomic copy to segNN.mp4 + write segNN.meta.json (D06 & D18) + Tier-1 auto-clean raw-seg temp
                $segPart = "$segFile.part.mp4"
                Copy-Item -LiteralPath $rawOut.FullName -Destination $segPart -Force
                Move-Item -LiteralPath $segPart -Destination $segFile -Force
                Remove-Item -LiteralPath $rawOut.FullName -Force -ErrorAction SilentlyContinue
                $segMeta = Build-SegMeta -Idx $idx -PromptSha $promptSha -TplSha $tplUsedSha -W $activeWidth -H $activeHeight -Frames $segLength -ActualFrames ([int]$segProbe.Json.frames)
                [IO.File]::WriteAllText($segMetaFile, ($segMeta | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

                Write-Output "[Seg $idx] Done in $($res.elapsed_s)s -> $segFile (verified $($segProbe.Json.frames)f)"
                $report.segments += [ordered]@{
                    id = $idx; elapsed_s = $res.elapsed_s; file = $segFile
                    frames = [int]$segProbe.Json.frames; seed = ([int64]$job.seed + $idx - 1)
                    prompt_sha256 = $promptSha; template_sha256 = $tplUsedSha
                    resolution = "${activeWidth}x${activeHeight}"
                }
                $segDone = $true
            } catch {
                $errMsg = $_.Exception.Message
                $isOomOrStall = ($errMsg -match 'OOM|OutOfMemoryError|Allocation on device|Stall watchdog|out of memory')
                if ($isOomOrStall -and -not $runtimeDowngradedOnce -and $effectiveOomPolicy -eq 'downgrade') {
                    $nextTier = Get-DowngradeTier $activeWidth $activeHeight
                    if ($null -ne $nextTier) {
                        if ($idx -gt 1 -and $StartSegment -gt 1) {
                            $msgMix = "Runtime OOM on resumed seg $idx (${activeWidth}x${activeHeight}): cannot downgrade mid-resume without breaking earlier segments; re-run full job at $($nextTier[0])x$($nextTier[1])"
                            Write-FailureJson -Stage ("render-seg{0:D2}" -f $idx) -Reason $msgMix -ErrLogPath $serverErr -ResCsvPath $resCsvRun
                            throw $msgMix
                        }
                        $runtimeDowngradedOnce = $true
                        $oldRes = "${activeWidth}x${activeHeight}"
                        $activeWidth = [int]$nextTier[0]
                        $activeHeight = [int]$nextTier[1]
                        $oomDowngrades += [ordered]@{ stage = "runtime-seg$idx"; from = $oldRes; to = "${activeWidth}x${activeHeight}"; reason = $errMsg }
                        $report.active_res = "${activeWidth}x${activeHeight}"
                        $report.oom_downgrades = $oomDowngrades
                        $serverLog = Join-Path $jobOut ("comfy-server-{0}-retry1.log" -f $runId)
                        $serverErr = Join-Path $jobOut ("comfy-server-{0}-retry1.err.log" -f $runId)
                        Write-Warning ("[Seg $idx] OOM/Stall caught ($errMsg) -> restarting ComfyUI and retrying at ${activeWidth}x${activeHeight}...")
                        Stop-ComfyServer $proc
                        $proc = Start-ComfyServer
                        Wait-ComfyReady $proc
                        if ($idx -gt 1) {
                            $report.segments = @()
                            $idx = 0
                            break
                        }
                        continue
                    }
                }
                Write-FailureJson -Stage ("render-seg{0:D2}" -f $idx) -Reason $errMsg -ErrLogPath $serverErr -ResCsvPath $resCsvRun
                throw
            }
        }
    }

    # ---- D06 + D18: Strict segment collection & version consistency check before stitching ----
    $rawSegs = @()
    $cutFlags = @()
    $mismatches = @()
    $tplWarnings = @()
    for ($idx = 1; $idx -le $segCount; $idx++) {
        $f = Join-Path $jobOut ("seg{0:D2}.mp4" -f $idx)
        $mf = Join-Path $jobOut ("seg{0:D2}.meta.json" -f $idx)
        if (!(Test-Path -LiteralPath $f)) {
            $missMsg = "Missing segment seg{0:D2}.mp4 (expected $segCount segments); refusing to build partial master" -f $idx
            Write-FailureJson -Stage 'collect_segments' -Reason $missMsg -ErrLogPath $serverErr -ResCsvPath $resCsvRun
            throw $missMsg
        }
        $sObjLen = $job.segments[$idx - 1]
        $expSegLen = if ($sObjLen.PSObject.Properties['length'] -and [int]$sObjLen.length -gt 0) { Snap-H3Length ([int]$sObjLen.length) } else { $snappedLength }
        $pChk = Invoke-HelperJson @('probe', '--ffprobe', $ffprobe, '--file', $f)
        if ($pChk.ExitCode -ne 0 -or $null -eq $pChk.Json -or [int]$pChk.Json.frames -ne $expSegLen) {
            $corruptMsg = "Segment seg{0:D2}.mp4 invalid frame count (got $($pChk.Json.frames), expected $expSegLen)" -f $idx
            Write-FailureJson -Stage 'verify_segments' -Reason $corruptMsg -ErrLogPath $serverErr -ResCsvPath $resCsvRun
            throw $corruptMsg
        }
        # Physical invariants (resolution & fps): ALWAYS hard-blocked, never bypassed by -AllowMixedVersions
        if ([int]$pChk.Json.width -ne $activeWidth -or [int]$pChk.Json.height -ne $activeHeight) {
            $resMsg = ("Segment seg{0:D2}.mp4 resolution mismatch ({1}x{2} != {3}x{4}); refusing incompatible stitch" -f $idx, $pChk.Json.width, $pChk.Json.height, $activeWidth, $activeHeight)
            Write-FailureJson -Stage 'verify_segments' -Reason $resMsg -ErrLogPath $serverErr -ResCsvPath $resCsvRun
            throw $resMsg
        }
        if ($null -ne $pChk.Json.fps -and [math]::Abs([double]$pChk.Json.fps - 24.0) -gt 0.25) {
            $fpsMsg = ("Segment seg{0:D2}.mp4 fps mismatch ({1} != 24.0); refusing incompatible stitch" -f $idx, $pChk.Json.fps)
            Write-FailureJson -Stage 'verify_segments' -Reason $fpsMsg -ErrLogPath $serverErr -ResCsvPath $resCsvRun
            throw $fpsMsg
        }
        if (-not $AllowMixedVersions) {
            $sObj = $job.segments[$idx - 1]
            $isCutExpect = ($idx -eq 1) -or ($sObj.PSObject.Properties['cut'] -and [bool]$sObj.cut)
            $expPromptSha = Get-StringSha256 ([string]$sObj.prompt)
            $expTplSha = if ($isCutExpect) { $templateHashes.cut_api } else { $templateHashes.continue_api }
            $expSeed = [int64]$job.seed + $idx - 1
            $expSampler = if ($job.PSObject.Properties['sampler_name'] -and $job.sampler_name) { [string]$job.sampler_name } else { 'euler' }
            $expSched = if ($job.PSObject.Properties['scheduler'] -and $job.scheduler) { [string]$job.scheduler } else { 'simple' }
            $expRefImgs = ($refImgHashes -join ',')
            $expRefAuds = ($refAudHashes -join ',')
            $expFF = $segFirstFrameHashes[$idx]
            if (!(Test-Path -LiteralPath $mf)) {
                $mismatches += "seg{0:D2}: missing .meta.json (legacy unverified segment)" -f $idx
            } else {
                $m = Get-Content -LiteralPath $mf -Raw -Encoding utf8 | ConvertFrom-Json
                $diffs = @()
                if ([string]$m.prompt_sha256 -ne $expPromptSha) { $diffs += 'prompt_sha256' }
                if ([int64]$m.seed -ne $expSeed) { $diffs += "seed($($m.seed)!=$expSeed)" }
                if ([int]$m.width -ne $activeWidth -or [int]$m.height -ne $activeHeight) { $diffs += "res($($m.width)x$($m.height)!=${activeWidth}x${activeHeight})" }
                # Non-semantic workflow template hash drift (e.g. CRF/metadata tweak): WARN only, do not block single-segment re-renders
                if ([string]$m.template_sha256 -ne $expTplSha) { $tplWarnings += ("seg{0:D2}" -f $idx) }
                if ([string]$m.unet_name -ne [string]$job.unet_name) { $diffs += "unet_name($($m.unet_name)!=$($job.unet_name))" }
                if ($m.PSObject.Properties['steps'] -and [int]$m.steps -ne [int]$job.steps) { $diffs += "steps($($m.steps)!=$($job.steps))" }
                if ($m.PSObject.Properties['sampler_name'] -and [string]$m.sampler_name -ne $expSampler) { $diffs += 'sampler_name' }
                if ($m.PSObject.Properties['scheduler'] -and [string]$m.scheduler -ne $expSched) { $diffs += 'scheduler' }
                if ($m.PSObject.Properties['seg_ref_images_sha256']) {
                    if ([string]$m.seg_ref_images_sha256 -ne [string]$segRefImgHashes[$idx]) { $diffs += 'seg_ref_images_sha256' }
                } elseif ($segHasRefOverride[$idx]) {
                    $diffs += 'seg_ref_images_sha256(legacy-global-only)'
                } elseif ($m.PSObject.Properties['ref_images_sha256'] -and [string]$m.ref_images_sha256 -ne $expRefImgs) {
                    $diffs += 'ref_images_sha256'
                }
                if ($m.PSObject.Properties['ref_audios_sha256'] -and [string]$m.ref_audios_sha256 -ne $expRefAuds) { $diffs += 'ref_audios_sha256' }
                if (-not $m.PSObject.Properties['first_frame_sha256']) { $diffs += 'first_frame_sha256(missing)' }
                elseif ([string]$m.first_frame_sha256 -ne $expFF) { $diffs += 'first_frame_sha256' }
                if ($m.PSObject.Properties['guide_audio_sha256'] -and [string]$m.guide_audio_sha256 -ne [string]$segGuideAudioHashes[$idx]) { $diffs += 'guide_audio_sha256' }
                if ($diffs.Count -gt 0) { $mismatches += ("seg{0:D2}: {1}" -f $idx, ($diffs -join ', ')) }
            }
        }
        $rawSegs += $f
        $sObj = $job.segments[$idx - 1]
        $cutFlags += [bool]($idx -eq 1 -or ($sObj.PSObject.Properties['cut'] -and [bool]$sObj.cut))
    }
    if ($tplWarnings.Count -gt 0) {
        Write-Warning ("[version_consistency] Non-blocking template_sha256 drift on {0} (workflow template changed e.g. CRF/encoding; resolution/fps/unet still verified)" -f ($tplWarnings -join ', '))
    }
    if ($mismatches.Count -gt 0) {
        $mixMsg = "Version mismatch across segments (refusing mixed-version stitch; pass -AllowMixedVersions to override semantic/UNet diffs): " + ($mismatches -join ' | ')
        Write-FailureJson -Stage 'version_consistency' -Reason $mixMsg -ErrLogPath $serverErr -ResCsvPath $resCsvRun
        throw $mixMsg
    }

    $stitchedRaw = Join-Path $jobOut ("{0}-stitched-{1}x{2}.mp4" -f $jobName, $activeWidth, $activeHeight)
    Write-Output "[Stitch] Stitching $($rawSegs.Count) verified segments -> $stitchedRaw"
    $rawStitchMeta = Stitch-Segments -Files $rawSegs -OutFile $stitchedRaw -OverlapFrames 5 -Crf 14 -CutFlags $cutFlags -DoGrade $autoGrade -DoLoudnorm $autoLoudnorm
    $report.stitched_raw = $stitchedRaw
    $report.raw_stitch = $rawStitchMeta

    $deliveryTarget = $stitchedRaw

    if (!$SkipUpscale) {
        Free-Comfy
        $upList = @()
        $upTimes = @()
        $wOut = [int]$job.upscale_width
        $hOut = [int]$job.upscale_height
        $invBlend = [math]::Round(1.0 - $upscaleBlend, 3)

        if ($upscaleEngine -eq 'seedvr2') {
            $svColor = if ($job.PSObject.Properties['seedvr2_color_correction']) { [string]$job.seedvr2_color_correction } else { 'wavelet' }
            $svOverlap = if ($job.PSObject.Properties['seedvr2_temporal_overlap']) { [int]$job.seedvr2_temporal_overlap } else { 2 }
            $svChunkFrames = if ($job.PSObject.Properties['seedvr2_frames_per_chunk']) { [int]$job.seedvr2_frames_per_chunk } else { 0 }
            Write-Output "[Upscale] Native SeedVR2 3B INT8 temporal diffusion 1080p upscale (color=$svColor, overlap=$svOverlap)..."
            for ($i = 0; $i -lt $rawSegs.Count; $i++) {
                $srcClip = $rawSegs[$i]
                $segIdx = $i + 1
                $upSeg = Join-Path $jobOut ("seg{0:D2}-1080p.mp4" -f $segIdx)
                $outsideRange = ($segIdx -lt $StartSegment) -or ($EndSegment -gt 0 -and $segIdx -gt $EndSegment)
                if ($outsideRange -and (Test-Path -LiteralPath $upSeg)) {
                    $upProbe = Invoke-HelperJson @('probe', '--ffprobe', $ffprobe, '--file', $upSeg)
                    $srcProbe = Invoke-HelperJson @('probe', '--ffprobe', $ffprobe, '--file', $srcClip)
                    if ($upProbe.ExitCode -eq 0 -and $srcProbe.ExitCode -eq 0 -and $upProbe.Json -and $srcProbe.Json -and ([int]$upProbe.Json.frames -eq [int]$srcProbe.Json.frames) -and ([int]$upProbe.Json.width -eq $wOut) -and ([int]$upProbe.Json.height -eq $hOut)) {
                        $upList += $upSeg
                        $upTimes += 0.0
                        Write-Output "[Upscale SeedVR2 Seg $segIdx] Reused existing 1080p ($($upProbe.Json.frames)f ${wOut}x${hOut}) -> $upSeg"
                        continue
                    }
                }
                $inName = ("{0}-up-src-{1:D2}.mp4" -f $inPrefix, $segIdx)
                Copy-Item -LiteralPath $srcClip -Destination (Join-Path $inputDir $inName) -Force

                $upTpl = Get-Content -LiteralPath $tplSvPath -Raw -Encoding utf8 | ConvertFrom-Json
                $upTpl.'1'.inputs.file = $inName
                $upTpl.'5'.inputs.width = $wOut
                $upTpl.'5'.inputs.height = $hOut
                $upTpl.'8'.inputs.temporal_overlap = $svOverlap
                if ($svChunkFrames -gt 0) {
                    $upTpl.'8'.inputs.chunking_mode = 'manual'
                    $upTpl.'8'.inputs | Add-Member -NotePropertyName 'chunking_mode.frames_per_chunk' -NotePropertyValue $svChunkFrames -Force
                }
                $upTpl.'10'.inputs.seed = ([int64]$job.seed + $segIdx)
                $upTpl.'13'.inputs.color_correction_method = $svColor
                $upTpl.'15'.inputs.filename_prefix = ("H3/jobs/{0}/up-sv-seg{1:D2}-{2}" -f $jobName, $segIdx, $runId)
                $ug = @{}
                foreach ($p in $upTpl.PSObject.Properties) { $ug[$p.Name] = $p.Value }
                $uRes = Invoke-ComfyGraph $ug ("seedvr2-seg{0:D2}" -f $segIdx)
                Free-Comfy
                $upRaw = Get-ChildItem -LiteralPath $jobOut -Filter ("up-sv-seg{0:D2}-{1}*.mp4" -f $segIdx, $runId) | Sort-Object LastWriteTime -Descending | Select-Object -First 1
                if (!$upRaw) { throw "SeedVR2 output for seg $segIdx not found" }
                $upSeg = Join-Path $jobOut ("seg{0:D2}-1080p.mp4" -f $segIdx)
                Copy-Item -LiteralPath $upRaw.FullName -Destination $upSeg -Force
                Remove-Item -LiteralPath $upRaw.FullName -Force -ErrorAction SilentlyContinue
                $upList += $upSeg
                $upTimes += $uRes.elapsed_s
                Write-Output "[Upscale SeedVR2 Seg $segIdx] Done in $($uRes.elapsed_s)s -> $upSeg"
            }
        } else {
            Write-Output "[Upscale] Anti-flicker O(1) lossless-intermediate 1080p upscale ($($job.upscale_model), blend=$upscaleBlend, optical=$opticalRealism)..."
            $is4xModel = ([string]$job.upscale_model -notmatch '^2x')
            $skipPreDenoise = if ($job.PSObject.Properties['skip_pre_denoise']) { [bool]$job.skip_pre_denoise } else { !$is4xModel }
            $inPixels = $activeWidth * $activeHeight
            $chunkFrames = if ($is4xModel -and $inPixels -ge 500000) { 42 } else { 0 }
            $chunkOverlap = 8

            for ($i = 0; $i -lt $rawSegs.Count; $i++) {
                $srcClip = $rawSegs[$i]
                $segIdx = $i + 1
                $upSeg = Join-Path $jobOut ("seg{0:D2}-1080p.mp4" -f $segIdx)
                $outsideRange = ($segIdx -lt $StartSegment) -or ($EndSegment -gt 0 -and $segIdx -gt $EndSegment)
                if ($outsideRange -and (Test-Path -LiteralPath $upSeg)) {
                    $upProbe = Invoke-HelperJson @('probe', '--ffprobe', $ffprobe, '--file', $upSeg)
                    $srcProbe = Invoke-HelperJson @('probe', '--ffprobe', $ffprobe, '--file', $srcClip)
                    if ($upProbe.ExitCode -eq 0 -and $srcProbe.ExitCode -eq 0 -and $upProbe.Json -and $srcProbe.Json -and ([int]$upProbe.Json.frames -eq [int]$srcProbe.Json.frames) -and ([int]$upProbe.Json.width -eq $wOut) -and ([int]$upProbe.Json.height -eq $hOut)) {
                        $upList += $upSeg
                        $upTimes += 0.0
                        Write-Output "[Upscale RealPLKSR Seg $segIdx] Reused existing 1080p ($($upProbe.Json.frames)f ${wOut}x${hOut}) -> $upSeg"
                        continue
                    }
                }
                $inName = ("{0}-up-src-{1:D2}.mp4" -f $inPrefix, $segIdx)
                $inPath = Join-Path $inputDir $inName

                if ($antiFlicker -and !$skipPreDenoise) {
                    Run-Ffmpeg @('-y', '-i', $srcClip,
                        '-vf', 'atadenoise=0a=0.015:0b=0.03:1a=0.015:1b=0.03:2a=0.015:2b=0.03:s=5',
                        '-c:v', 'libx264', '-crf', '0', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-r', '24',
                        '-c:a', 'copy', $inPath)
                } else {
                    Copy-Item -LiteralPath $srcClip -Destination $inPath -Force
                }

                $segUpElapsed = 0.0
                $upRawPath = $null
                if ($chunkFrames -gt 0) {
                    # D15: Overlapping 8-frame chunks + integer-frame linear blend (no hard 42-frame seams)
                    $cProbe = Invoke-HelperJson @('probe', '--ffprobe', $ffprobe, '--file', $inPath)
                    $totalFrames = [int]$cProbe.Json.frames
                    $stride = $chunkFrames - $chunkOverlap
                    $chunkOutFiles = @()
                    $chunkIdx = 0
                    $sf = 0
                    while ($sf -lt $totalFrames) {
                        $ef = [math]::Min($sf + $chunkFrames - 1, $totalFrames - 1)
                        $chunkIdx++
                        $chunkInPath = Join-Path $inputDir $upChunkName
                        Run-Ffmpeg @('-y', '-i', $inPath,
                            '-vf', ("select='between(n,{0},{1})',setpts=N/24/TB" -f $sf, $ef),
                            '-fps_mode', 'passthrough', '-c:v', 'libx264', '-crf', '0', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p',
                            '-an', $chunkInPath)

                        $upTpl = Get-Content -LiteralPath $tplUpPath -Raw -Encoding utf8 | ConvertFrom-Json
                        $upTpl.'1'.inputs.file = $upChunkName
                        $upTpl.'3'.inputs.model_name = $job.upscale_model
                        $upTpl.'5'.inputs.width = $wOut
                        $upTpl.'5'.inputs.height = $hOut
                        $upTpl.'5'.inputs.crop = 'center'
                        $upTpl.'6'.inputs.PSObject.Properties.Remove('audio')
                        $upTpl.'7'.inputs.filename_prefix = ("H3/jobs/{0}/up-raw-seg{1:D2}-c{2:D2}-{3}" -f $jobName, $segIdx, $chunkIdx, $runId)
                        $ug = @{}
                        foreach ($p in $upTpl.PSObject.Properties) { $ug[$p.Name] = $p.Value }
                        $uRes = Invoke-ComfyGraph $ug ("up4x-seg{0:D2}-c{1:D2}" -f $segIdx, $chunkIdx)
                        $segUpElapsed += $uRes.elapsed_s
                        Free-Comfy
                        $cOut = Get-ChildItem -LiteralPath $jobOut -Filter ("up-raw-seg{0:D2}-c{1:D2}-{2}*.mp4" -f $segIdx, $chunkIdx, $runId) | Sort-Object LastWriteTime -Descending | Select-Object -First 1
                        if (!$cOut) { throw "Upscaled chunk $chunkIdx for seg $segIdx not found" }
                        $chunkOutFiles += $cOut.FullName
                        if ($ef -ge ($totalFrames - 1)) { break }
                        $sf += $stride
                    }
                    # Blend overlapping chunks with exact frame conservation using pipeline_helpers.py --force-xfade
                    $upRawPath = Join-Path $jobOut ("up-raw-seg{0:D2}-merged-{1}.mp4" -f $segIdx, $runId)
                    $cPlanRes = Invoke-HelperJson @('seam-and-tone', '--ffprobe', $ffprobe, '--ffmpeg', $ffmpeg, '--files', ($chunkOutFiles -join ';'), '--overlap', "$chunkOverlap", '--force-xfade', '--video-only')
                    if ($cPlanRes.ExitCode -ne 0 -or $null -eq $cPlanRes.Json) { throw "4x chunk blend plan failed: $($cPlanRes.Raw)" }
                    $cInArgs = @('-y')
                    foreach ($cf in $chunkOutFiles) { $cInArgs += @('-i', $cf) }
                    $cInArgs += @('-i', $srcClip)
                    $aIdx = $chunkOutFiles.Count
                    Run-Ffmpeg ($cInArgs + @(
                        '-filter_complex', [string]$cPlanRes.Json.filter_complex,
                        '-map', '[vout]', '-map', "${aIdx}:a:0?",
                        '-c:v', 'libx264', '-crf', '0', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-fps_mode', 'passthrough',
                        '-c:a', 'copy', $upRawPath
                    ))
                    foreach ($cf in $chunkOutFiles) { Remove-Item -LiteralPath $cf -Force -ErrorAction SilentlyContinue }
                } else {
                    $upTpl = Get-Content -LiteralPath $tplUpPath -Raw -Encoding utf8 | ConvertFrom-Json
                    $upTpl.'1'.inputs.file = $inName
                    $upTpl.'3'.inputs.model_name = $job.upscale_model
                    $upTpl.'5'.inputs.width = $wOut
                    $upTpl.'5'.inputs.height = $hOut
                    $upTpl.'5'.inputs.crop = 'center'
                    if ($antiFlicker) { $upTpl.'7'.inputs.'format.codec.encoding.crf' = 0.0 }
                    $upTpl.'7'.inputs.filename_prefix = ("H3/jobs/{0}/up-raw-seg{1:D2}-{2}" -f $jobName, $segIdx, $runId)
                    $ug = @{}
                    foreach ($p in $upTpl.PSObject.Properties) { $ug[$p.Name] = $p.Value }
                    $uRes = Invoke-ComfyGraph $ug ("up2x-seg{0:D2}" -f $segIdx)
                    $segUpElapsed = $uRes.elapsed_s
                    $upRaw = Get-ChildItem -LiteralPath $jobOut -Filter ("up-raw-seg{0:D2}-{1}*.mp4" -f $segIdx, $runId) | Sort-Object LastWriteTime -Descending | Select-Object -First 1
                    if (!$upRaw) { throw "Upscaled output for seg $segIdx not found" }
                    $upRawPath = $upRaw.FullName
                }

                $upSeg = Join-Path $jobOut ("seg{0:D2}-1080p.mp4" -f $segIdx)
                $upscaleProfile = if ($job.PSObject.Properties['upscale_profile'] -and $job.upscale_profile) { ([string]$job.upscale_profile).ToLowerInvariant() } else { 'cinema' }
                if ($antiFlicker) {
                    $effBlend = $upscaleBlend
                    if ($upscaleProfile -eq 'anti_boil') {
                        # Bright high-detail outdoor architecture/foliage profile:
                        # Avoid unsharp/noise (which amplify 2D per-frame brick & leaf boiling), use temporal atadenoise + calmer 55/45 blend
                        $effBlend = [math]::Min($upscaleBlend, 0.55)
                        $tailFilter = "deflicker=mode=pm:size=5,atadenoise=0a=0.018:0b=0.035:1a=0.018:1b=0.035:2a=0.018:2b=0.035:s=7"
                    } elseif ($opticalRealism) {
                        $tailFilter = "deflicker=mode=pm:size=5,unsharp=3:3:0.35:3:3:0.0,noise=alls=2:allf=t+u"
                    } else {
                        $tailFilter = "deflicker=mode=pm:size=5,atadenoise=0a=0.01:0b=0.02:1a=0.01:1b=0.02:2a=0.01:2b=0.02:s=5"
                    }
                    $effInv = [math]::Round((1.0 - $effBlend), 4)
                    # D13 (#16): Aspect-preserving increase+crop (0% stretch!) + D14 (#11): lossless CRF 0 intermediate
                    $fc = "[0:v]format=yuv420p[up];[1:v]scale=${wOut}:${hOut}:force_original_aspect_ratio=increase:flags=lanczos,crop=${wOut}:${hOut},format=yuv420p[orig];[up][orig]mix=inputs=2:weights='${effBlend} ${effInv}',${tailFilter}[vout]"
                    Run-Ffmpeg @('-y', '-i', $upRawPath, '-i', $srcClip, '-filter_complex', $fc,
                        '-map', '[vout]', '-map', '0:a?',
                        '-c:v', 'libx264', '-crf', '0', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-fps_mode', 'passthrough',
                        '-c:a', 'copy', $upSeg)
                } else {
                    Copy-Item -LiteralPath $upRawPath -Destination $upSeg -Force
                }
                # Tier-1 auto-clean: delete dead up-raw-* temp once segNN-1080p.mp4 is safely written (keeps segNN-1080p.mp4 for incremental cache reuse!)
                if ($upRawPath -and (Test-Path -LiteralPath $upSeg)) {
                    Remove-Item -LiteralPath $upRawPath -Force -ErrorAction SilentlyContinue
                }
                $upList += $upSeg
                $upTimes += [math]::Round($segUpElapsed, 2)
                Write-Output "[Upscale Seg $segIdx] Done in $([math]::Round($segUpElapsed, 2))s -> $upSeg"
            }
        }

        $final1080 = Join-Path $jobOut ("{0}-final-1080p.mp4" -f $jobName)
        Write-Output "[Stitch 1080p] Single-generation delivery encode + stitch ($($upList.Count) segs) -> $final1080"
        $finalStitchMeta = Stitch-Segments -Files $upList -OutFile $final1080 -OverlapFrames 5 -Crf 15 -CutFlags $cutFlags -DoGrade $autoGrade -DoLoudnorm $autoLoudnorm
        if ($job.PSObject.Properties['stabilize'] -and [bool]$job.stabilize) {
            Write-Warning "[Stabilize] FFmpeg vidstab is disabled on AI cinema dolly/crane shots (causes zoom pumping & macroblock artifacts); rely on steady-dolly prompts + anti_boil temporal smoothing."
        }
        $report.upscale_times_s = $upTimes
        $report.final_1080p = $final1080
        $report.final_stitch = $finalStitchMeta
        $deliveryTarget = $final1080
        Write-Output "[Upscale] Final 1080p -> $final1080"
    }

    # ---- D12 (#13): Automatic QC gate wired into pipeline ----
    $qcStatus = 'SKIPPED'
    $qcFailed = $false
    $qcTone = if ($toneName -in @('auto', 'airy', 'neutral', 'warm', 'night')) { $toneName } else { 'auto' }
    if (-not $SkipQC -and (Test-Path -LiteralPath $qcScript)) {
        $qcMinVol = -30.0
        $qcAllowSilent = $false
        $jobAudioMode = if ($job.PSObject.Properties['audio_mode'] -and $job.audio_mode) { ([string]$job.audio_mode).ToLowerInvariant() } else { '' }
        if ($jobAudioMode -eq 'mute') {
            $qcAllowSilent = $true
        } elseif ($jobAudioMode -in @('tts_external', 'breeze_lipsync', 'ambient_bed')) {
            # Pre-mix raw H3 foley is intentionally soft (replaced/mixed in Mix-DialogueAudio.ps1)
            $qcMinVol = -50.0
        }
        Write-Output "[QC] Running QC-Segment.ps1 on $deliveryTarget (tone=$qcTone, minVol=${qcMinVol}dB, allowSilent=$qcAllowSilent, strict=$strictQcEff)..."
        $qcExit = 0
        try {
            $ErrorActionPreference = 'Continue'
            $qcParams = @{ Path = $deliveryTarget; OutDir = $jobOut; Tone = $qcTone; MinVolumeDb = $qcMinVol }
            if ($qcAllowSilent) { $qcParams['AllowSilent'] = $true }
            & $qcScript @qcParams
            $qcExit = $LASTEXITCODE
            $ErrorActionPreference = 'Stop'
        } catch {
            $ErrorActionPreference = 'Stop'
            Write-Warning "[QC] QC-Segment.ps1 raised exception: $($_.Exception.Message)"
            $qcExit = 1
        }
        $qcJsonPath = Join-Path $jobOut 'qc-report.json'
        $report.qc_report_path = $qcJsonPath
        if (Test-Path -LiteralPath $qcJsonPath) {
            $qcObj = Get-Content -LiteralPath $qcJsonPath -Raw -Encoding utf8 | ConvertFrom-Json
            $qcFailed = [bool]$qcObj.has_fail
            $qcStatus = if ($qcFailed) { 'FAIL' } elseif ($qcObj.has_warn) { 'WARN' } else { 'PASS' }
            $report.qc_summary = $qcObj
        } else {
            $qcFailed = ($qcExit -ne 0)
            $qcStatus = if ($qcFailed) { 'FAIL' } else { 'PASS' }
        }
        $report.qc_status = $qcStatus
        $report.qc_failed = $qcFailed
        if ($qcFailed) {
            Write-Warning "[QC] Segment FAILED quality gate (status=$qcStatus, see $qcJsonPath)"
            if ($strictQcEff) {
                Write-FailureJson -Stage 'qc_gate' -Reason "StrictQC blocked delivery (see $qcJsonPath)" -ErrLogPath $serverErr -ResCsvPath $resCsvRun
                throw "QC FAILED and strict_qc is active (default=true; pass -StrictQC:`$false or set strict_qc:false to override): $qcJsonPath"
            }
        }
    }

    # ---- D07: Immutable per-run report + latest pipeline-report.json ----
    $report.finished_at = (Get-Date -Format o)
    $reportRunPath = Join-Path $jobOut ("pipeline-report-{0}.json" -f $runId)
    $reportLatestPath = Join-Path $jobOut 'pipeline-report.json'
    $repJson = $report | ConvertTo-Json -Depth 12
    [IO.File]::WriteAllText($reportRunPath, $repJson, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($reportLatestPath, $repJson, [Text.UTF8Encoding]::new($false))
    Write-Output "[Report] Written -> $reportRunPath"
} catch {
    # Ensure stitch/upscale/unexpected exceptions also leave failure.json
    $failLatestPath = Join-Path $jobOut 'failure.json'
    $alreadyWritten = (Test-Path -LiteralPath (Join-Path $jobOut ("failure-{0}.json" -f $runId)))
    if (-not $alreadyWritten) {
        try { Write-FailureJson -Stage 'pipeline' -Reason $_.Exception.Message -ErrLogPath $serverErr -ResCsvPath $resCsvRun } catch {}
    }
    throw
} finally {
    if (-not $KeepServer -and -not $reusedExistingServer) {
        Stop-ComfyServer $proc
    } elseif ($KeepServer -and $proc -and !$proc.HasExited) {
        Write-Output "[KeepServer] Leaving ComfyUI server alive on $api (PID=$($proc.Id)) for next job"
    }
    if ($monitor) {
        Stop-Job -Job $monitor -ErrorAction SilentlyContinue
        Remove-Job -Job $monitor -ErrorAction SilentlyContinue
    }
    # D17 (#18): Clean up job-scoped temporary files from input/
    foreach ($tf in $createdInputFiles) {
        Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue
    }
    # D09 (#5): Release only self-acquired GPU lock (no -Force so we never steal another process's lock)
    if ($lockAcquiredBySelf) {
        try { & $lockScript -Action release -Owner $LockOwner -HolderPid $PID | Out-Null } catch {}
    }
}
exit 0
