<#
.SYNOPSIS
  One-command environment doctor for the 8 GB AI Short-Drama Workbench.
  Checks PowerShell, GPU/VRAM, FFmpeg/FFprobe, Python & packages, InsightFace ONNX models,
  ComfyUI runtime, Breeze-TTS-2 (optional), and workbench.config.json status.
#>
param([switch]$Json)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root

$checks = New-Object System.Collections.ArrayList
function Add-Check([string]$Name, [string]$Status, [string]$Value, [string]$Hint = '') {
    $null = $checks.Add([pscustomobject]@{ Check = $Name; Status = $Status; Value = $Value; Hint = $Hint })
}

# 1. Config file
$hasLocalCfg = Test-Path -LiteralPath (Join-Path $Root 'workbench.config.json')
Add-Check 'Config (workbench.config.json)' $(if ($hasLocalCfg) { 'PASS' } else { 'WARN' }) `
    $(if ($cfg.ConfigFile) { Split-Path -Leaf $cfg.ConfigFile } else { 'built-in defaults' }) `
    $(if (-not $hasLocalCfg) { 'Copy workbench.config.example.json -> workbench.config.json to customize local paths' } else { '' })

# 2. GPU / VRAM via nvidia-smi
$smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
if ($smi) {
    try {
        $gLine = @(& $smi.Source --query-gpu=name,memory.total,driver_version --format=csv,noheader)[0]
        Add-Check 'NVIDIA GPU / VRAM' 'PASS' $gLine.Trim() "Configured budget: $($cfg.VramGb) GB (max_tokens=$($cfg.MaxSafeDenseTokens))"
    } catch {
        Add-Check 'NVIDIA GPU / VRAM' 'WARN' 'nvidia-smi query failed' $_.Exception.Message
    }
} else {
    Add-Check 'NVIDIA GPU / VRAM' 'WARN' 'nvidia-smi not found' 'Install NVIDIA GPU drivers (CPU-only tests still work)'
}

# 3. FFmpeg / FFprobe
$ffOk = $false
try {
    $ffOut = @(& $cfg.FfmpegExe -version 2>$null)[0]
    if ($LASTEXITCODE -eq 0 -and $ffOut) { $ffOk = $true; Add-Check 'FFmpeg' 'PASS' $ffOut.Trim() $cfg.FfmpegExe }
} catch {}
if (-not $ffOk) { Add-Check 'FFmpeg' 'FAIL' $cfg.FfmpegExe 'Install FFmpeg (winget install Gyan.FFmpeg) or set paths.ffmpeg' }

$fpOk = $false
try {
    $fpOut = @(& $cfg.FfprobeExe -version 2>$null)[0]
    if ($LASTEXITCODE -eq 0 -and $fpOut) { $fpOk = $true; Add-Check 'FFprobe' 'PASS' $fpOut.Trim() $cfg.FfprobeExe }
} catch {}
if (-not $fpOk) { Add-Check 'FFprobe' 'FAIL' $cfg.FfprobeExe 'Ensure ffprobe is on PATH or set paths.ffprobe' }

# 4. Python + Core CV/DSP/ONNX packages
$pyOk = $false
try {
    $pyVer = (& $cfg.PythonExe --version 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -eq 0) {
        $pyOk = $true
        Add-Check 'Python Runtime' 'PASS' $pyVer $cfg.PythonExe
        $pkgCheck = & $cfg.PythonExe -c "import importlib.util, json; pkgs=['cv2','numpy','PIL','onnxruntime']; res={p:bool(importlib.util.find_spec(p)) for p in pkgs}; print(json.dumps(res))" 2>$null
        if ($LASTEXITCODE -eq 0 -and $pkgCheck) {
            $pm = $pkgCheck | ConvertFrom-Json
            $missing = @($pm.PSObject.Properties | Where-Object { -not $_.Value } | ForEach-Object { $_.Name })
            if ($missing.Count -eq 0) {
                Add-Check 'Python Packages' 'PASS' 'cv2, numpy, PIL, onnxruntime' ''
            } else {
                Add-Check 'Python Packages' 'FAIL' ("Missing: " + ($missing -join ', ')) 'pip install opencv-python numpy pillow onnxruntime'
            }
        }
    }
} catch {}
if (-not $pyOk) { Add-Check 'Python Runtime' 'FAIL' $cfg.PythonExe 'Set paths.python_exe in workbench.config.json or install Python 3.10+' }

# 5. ComfyUI runtime
$mainPy = if ($cfg.ComfyRuntime) { Join-Path $cfg.ComfyRuntime 'ComfyUI\main.py' } else { '' }
if ($mainPy -and (Test-Path -LiteralPath $mainPy)) {
    Add-Check 'ComfyUI Runtime' 'PASS' $cfg.ComfyRuntime "Video port $($cfg.VideoPort), Image port $($cfg.ImagePort)"
} else {
    Add-Check 'ComfyUI Runtime' 'WARN' $(if ($cfg.ComfyRuntime) { $cfg.ComfyRuntime } else { 'not configured' }) 'Set paths.comfy_runtime in workbench.config.json to run GPU rendering'
}

# 6. InsightFace buffalo_l ONNX
$detOnnx = if ($cfg.InsightFaceDir) { Join-Path $cfg.InsightFaceDir 'det_10g.onnx' } else { '' }
$recOnnx = if ($cfg.InsightFaceDir) { Join-Path $cfg.InsightFaceDir 'w600k_r50.onnx' } else { '' }
if ($detOnnx -and (Test-Path -LiteralPath $detOnnx) -and (Test-Path -LiteralPath $recOnnx)) {
    Add-Check 'InsightFace buffalo_l' 'PASS' $cfg.InsightFaceDir 'ArcFace & geometry gate ready'
} else {
    Add-Check 'InsightFace buffalo_l' 'WARN' $cfg.InsightFaceDir 'Optional for face-lock/geometry gates; download buffalo_l ONNX models'
}

# 7. Breeze-TTS-2 (optional local dialogue voice engine)
if ($cfg.BreezeExe -and (Test-Path -LiteralPath $cfg.BreezeExe) -and $cfg.BreezeModel -and (Test-Path -LiteralPath $cfg.BreezeModel)) {
    Add-Check 'Breeze-TTS-2 (Local TTS)' 'PASS' (Split-Path -Leaf $cfg.BreezeModel) $cfg.BreezeExe
} else {
    Add-Check 'Breeze-TTS-2 (Local TTS)' 'WARN' 'not configured' 'Optional: configure paths.breeze_exe & paths.breeze_model for native lip-sync TTS'
}

$hasFail = @($checks | Where-Object { $_.Status -eq 'FAIL' }).Count -gt 0
if ($Json) {
    @{ ok = (-not $hasFail); checks = $checks } | ConvertTo-Json -Depth 6
    exit $(if ($hasFail) { 1 } else { 0 })
}

Write-Host ''
Write-Host '================ AI Short-Drama Workbench · Environment Doctor ================' -ForegroundColor Cyan
foreach ($c in $checks) {
    $col = switch ($c.Status) { 'PASS' { 'Green' } 'WARN' { 'Yellow' } default { 'Red' } }
    Write-Host ("  [{0,-4}] {1,-30} | {2}" -f $c.Status, $c.Check, $c.Value) -ForegroundColor $col
    if ($c.Hint) { Write-Host ("         -> {0}" -f $c.Hint) -ForegroundColor DarkGray }
}
Write-Host ''
exit $(if ($hasFail) { 1 } else { 0 })
