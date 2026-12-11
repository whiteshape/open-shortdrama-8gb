<#
.SYNOPSIS
  基于 ComfyUI 0.37+ 内置节点 FrameInterpolate（RIFE v4.26 Heavy / FILM fp16）做视频帧插值：
  - 默认模式（Duration2x）：将 24fps 5.2s（124 帧）插成 247 帧再按 24fps 封装 = 10.29s
  - 可选高帧率模式（-OutFps 48）：保持 5.2s 时长、流畅度翻倍到 48fps
  - 自动处理音轨（stretch / keep / none）+ Lock-Gpu + 原子输出 + 帧数校验
#>
param(
    [Parameter(Mandatory = $true)][string]$InputVideo,
    [Parameter(Mandatory = $true)][string]$OutFile,
    [string]$Model = '',
    [int]$Multiplier = 2,
    [double]$OutFps = 24.0,
    [ValidateSet('stretch', 'keep', 'none')][string]$AudioMode = 'stretch',
    [int]$Crf = 15,
    [switch]$ReuseServer,
    [switch]$KeepServer,
    [switch]$SkipGpuLock,
    [string]$LockOwner = 'antigravity',
    [int]$TimeoutSec = 600
)

$ErrorActionPreference = 'Stop'
$base = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $base 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $base

if ([string]::IsNullOrWhiteSpace($Model)) { $Model = $cfg.Models.VfiRife }
$python = $cfg.PythonExe
$ffmpeg = $cfg.FfmpegExe
$ffprobe = $cfg.FfprobeExe
$helperPy = Join-Path $base 'scripts\pipeline_helpers.py'
$lockScript = Join-Path $base 'Lock-Gpu.ps1'
$tplPath = Join-Path $base 'Interpolate-Video-2x-api.json'
$port = $cfg.VideoPort
$api = "http://$($cfg.VideoHost):$port"

$inAbs = Resolve-WorkbenchPath $InputVideo $base
if (-not (Test-Path -LiteralPath $inAbs)) { throw "输入视频不存在: $inAbs" }
$outAbs = Resolve-WorkbenchPath $OutFile $base

$probeRun = Invoke-PythonJson -PythonExe $python -ScriptPath $helperPy -Arguments @('probe', '--ffprobe', $ffprobe, '--ffmpeg', $ffmpeg, '--file', $inAbs)
if ($probeRun.ExitCode -ne 0 -or $null -eq $probeRun.Data) {
    throw "probe 输入视频失败 (exit=$($probeRun.ExitCode)): $($probeRun.Stderr)"
}
$inProbe = $probeRun.Data
$inFrames = [int]$inProbe.frames
if ($inFrames -le 1) { throw "输入视频帧数不足 ($inFrames): $inAbs" }
$expectedOutFrames = ($inFrames - 1) * $Multiplier + 1
$expectedDurSec = [math]::Round($expectedOutFrames / $OutFps, 6)
$inDurSec = [double]$inProbe.video_duration_s
$tempoFactor = if ($expectedDurSec -gt 0 -and $inDurSec -gt 0) { $inDurSec / $expectedDurSec } else { 1.0 }

$runId = Get-Date -Format 'yyyyMMdd-HHmmss'
$inputDir = Join-Path $base 'input'
if (-not (Test-Path -LiteralPath $inputDir)) { $null = New-Item -ItemType Directory -Path $inputDir -Force }
$inName = "vfi-in-$runId.mp4"
$inCopy = Join-Path $inputDir $inName
$outDir = Split-Path -Parent $outAbs
if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { $null = New-Item -ItemType Directory -Path $outDir -Force }

$lockAcquiredBySelf = $false
$proc = $null
$attachedExisting = $false
$partOut = "$outAbs.part.mp4"
$rawVfiPath = ''

try {
    if (-not $SkipGpuLock) {
        $lockFile = Join-Path $base '.gpu-lock.json'
        $alreadyMine = $false
        if (Test-Path -LiteralPath $lockFile) {
            try {
                $curL = Get-Content -LiteralPath $lockFile -Raw -Encoding utf8 | ConvertFrom-Json
                if ($curL -and [int]$curL.pid -eq $PID) { $alreadyMine = $true }
            } catch {}
        }
        if (-not $alreadyMine) {
            $etaMin = [math]::Max(10, [int][math]::Ceiling($TimeoutSec / 60.0) + 2)
            & $lockScript -Action acquire -Owner $LockOwner -Purpose "vfi:$Model" -EtaMinutes $etaMin -HolderPid $PID
            if ($LASTEXITCODE -ne 0) { throw "无法获取 GPU 锁 (exit=$LASTEXITCODE)" }
            $lockAcquiredBySelf = $true
        }
    }

    Copy-Item -LiteralPath $inAbs -Destination $inCopy -Force

    if ($ReuseServer) {
        try {
            $s = Invoke-RestMethod -Uri "$api/system_stats" -TimeoutSec 3
            if ($s) { $attachedExisting = $true; Write-Host "[VFI] Reusing active ComfyUI server on $api" -ForegroundColor Cyan }
        } catch {}
    }

    if (-not $attachedExisting) {
        if (-not $cfg.ComfyRuntime) { throw "未配置 ComfyUI runtime（workbench.config.json -> paths.comfy_runtime）" }
        $main = Join-Path $cfg.ComfyRuntime 'ComfyUI\main.py'
        $ports = if ($cfg.ConflictPorts.Count -gt 0) {
            Get-NetTCPConnection -LocalPort $cfg.ConflictPorts -State Listen -ErrorAction SilentlyContinue
        } else { $null }
        if ($ports) { throw "端口 ($($cfg.ConflictPorts -join '/')) 已被占用（如要复用请加 -ReuseServer）" }
        $logOut = Join-Path $env:TEMP "vfi-$runId.log"
        $logErr = Join-Path $env:TEMP "vfi-$runId.err.log"
        $argsList = @(
            '-s', $main, '--base-directory', $base,
            '--listen', $cfg.VideoHost, '--port', "$port",
            '--disable-auto-launch', '--preview-method', 'none', '--disable-api-nodes',
            '--disable-all-custom-nodes', '--fast-disk',
            '--reserve-vram', (Format-InvariantFloat $cfg.ReserveVramGb 2)
        )
        $sharedYaml = Join-Path $base 'shared-models.yaml'
        if (Test-Path -LiteralPath $sharedYaml) { $argsList += @('--extra-model-paths-config', $sharedYaml) }
        if ($cfg.WhitelistCustomNodes.Count -gt 0) { $argsList += (@('--whitelist-custom-nodes') + $cfg.WhitelistCustomNodes) }
        if ($cfg.UseSageAttention) { $argsList += '--use-sage-attention' }
        if ($cfg.FastMode) { $argsList += @('--fast', 'fp16_accumulation', 'cublas_ops') }

        $proc = Start-Process -FilePath $python -ArgumentList $argsList -WorkingDirectory $base `
            -RedirectStandardOutput $logOut -RedirectStandardError $logErr -PassThru -WindowStyle Hidden
        $ready = $false
        for ($i = 0; $i -lt 60; $i++) {
            if ($proc.HasExited) { throw "ComfyUI 启动失败 (exit=$($proc.ExitCode), logs: $logOut | $logErr)" }
            try { if (Invoke-RestMethod -Uri "$api/system_stats" -TimeoutSec 3) { $ready = $true; break } } catch {}
            Start-Sleep -Seconds 2
        }
        if (-not $ready) { throw "ComfyUI 启动超时 (logs: $logOut | $logErr)" }
    }

    $tpl = Get-Content -LiteralPath $tplPath -Raw -Encoding utf8 | ConvertFrom-Json
    $tpl.'1'.inputs.file = $inName
    $tpl.'3'.inputs.model_name = $Model
    $tpl.'4'.inputs.multiplier = $Multiplier
    $tpl.'5'.inputs.fps = [double]$OutFps
    $tpl.'6'.inputs.filename_prefix = "H3/Interp/vfi-$runId"
    $tpl.'6'.inputs.'format.codec.encoding.crf' = 0.0

    $g = @{}; foreach ($p in $tpl.PSObject.Properties) { $g[$p.Name] = $p.Value }
    $body = @{ prompt = $g } | ConvertTo-Json -Depth 20
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $resp = Invoke-RestMethod -Uri "$api/prompt" -Method Post -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 60
    $pidKey = $resp.prompt_id

    $consecErr = 0
    while ($true) {
        if ($sw.Elapsed.TotalSeconds -gt $TimeoutSec) { throw "FrameInterpolate 超时 (${TimeoutSec}s)" }
        if ($proc -and $proc.HasExited) { throw "ComfyUI 异常退出 (exit=$($proc.ExitCode))" }
        Start-Sleep -Seconds 2
        try {
            $hist = Invoke-RestMethod -Uri "$api/history/$pidKey" -TimeoutSec 15
            $consecErr = 0
        } catch {
            $consecErr++
            if ($consecErr -ge 10) { throw "轮询连续失败: $($_.Exception.Message)" }
            continue
        }
        if ($hist.PSObject.Properties[$pidKey]) {
            $entry = $hist.$pidKey
            if ($entry.status.status_str -eq 'error') {
                throw ("FrameInterpolate 报错: " + ($entry.status.messages | ConvertTo-Json -Depth 8 -Compress))
            }
            if ($entry.status.completed) { break }
        }
    }
    $sw.Stop()
    $vfiSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)

    $vfiOutDir = Join-Path $base 'output\H3\Interp'
    $rawVfi = Get-ChildItem -LiteralPath $vfiOutDir -Filter "vfi-$runId*.mp4" | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $rawVfi) { throw "未找到插帧输出: $vfiOutDir\vfi-$runId*.mp4" }
    $rawVfiPath = $rawVfi.FullName

    $sr = 32000
    $targetSamples = [int][math]::Round($expectedOutFrames * $sr / $OutFps)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    if ($AudioMode -eq 'none' -or -not $inProbe.has_audio) {
        & $ffmpeg -y -v error -i $rawVfiPath -c:v libx264 -crf "$Crf" -preset medium -pix_fmt yuv420p -fps_mode passthrough -an $partOut
    } elseif ($AudioMode -eq 'stretch' -and [math]::Abs($tempoFactor - 1.0) -gt 0.01) {
        $tRem = $tempoFactor
        $atempoChain = @()
        while ($tRem -lt 0.5) { $atempoChain += 'atempo=0.5'; $tRem = $tRem / 0.5 }
        while ($tRem -gt 2.0) { $atempoChain += 'atempo=2.0'; $tRem = $tRem / 2.0 }
        $atempoChain += ('atempo=' + (Format-InvariantFloat $tRem 5))
        $af = ($atempoChain -join ',') + ",aresample=$sr,aformat=channel_layouts=stereo,apad,atrim=start_sample=0:end_sample=$targetSamples,asetpts=N/SR/TB"
        & $ffmpeg -y -v error -i $rawVfiPath -i $inAbs -map '0:v:0' -map '1:a:0' `
            -c:v libx264 -crf "$Crf" -preset medium -pix_fmt yuv420p -fps_mode passthrough `
            -af $af -c:a aac -ar $sr -ac 2 -b:a 192k $partOut
    } else {
        $af = "aresample=$sr,aformat=channel_layouts=stereo,apad,atrim=start_sample=0:end_sample=$targetSamples,asetpts=N/SR/TB"
        & $ffmpeg -y -v error -i $rawVfiPath -i $inAbs -map '0:v:0' -map '1:a:0' `
            -c:v libx264 -crf "$Crf" -preset medium -pix_fmt yuv420p -fps_mode passthrough `
            -af $af -c:a aac -ar $sr -ac 2 -b:a 192k $partOut
    }
    $ffCode = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    if ($ffCode -ne 0) { throw "ffmpeg 封装插帧视频失败 (exit=$ffCode)" }

    $verRun = Invoke-PythonJson -PythonExe $python -ScriptPath $helperPy -Arguments @('verify', '--ffprobe', $ffprobe, '--ffmpeg', $ffmpeg, '--file', $partOut, '--expected-frames', "$expectedOutFrames", '--max-av-ms', '20')
    if ($verRun.ExitCode -ne 0 -or $null -eq $verRun.Data) {
        throw "插帧输出校验失败: $($verRun.Stdout) $($verRun.Stderr)"
    }
    Move-Item -LiteralPath $partOut -Destination $outAbs -Force
    $ver = $verRun.Data
    Write-Host ("[VFI OK] {0} | {1} -> {2}f ({3}s @ {4}fps) | vfi={5}s | av_delta={6}ms -> {7}" -f `
        $Model, $inFrames, $ver.frames, $ver.video_duration_s, $OutFps, $vfiSec, $ver.av_delta_ms, $outAbs) -ForegroundColor Green
} finally {
    if ($proc -and -not $KeepServer -and -not $proc.HasExited) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $inCopy -Force -ErrorAction SilentlyContinue
    if ($partOut -and (Test-Path -LiteralPath $partOut)) { Remove-Item -LiteralPath $partOut -Force -ErrorAction SilentlyContinue }
    if ($rawVfiPath -and (Test-Path -LiteralPath $rawVfiPath)) { Remove-Item -LiteralPath $rawVfiPath -Force -ErrorAction SilentlyContinue }
    if ($lockAcquiredBySelf) {
        try { & $lockScript -Action release -Owner $LockOwner -HolderPid $PID | Out-Null } catch {}
    }
}
exit 0
