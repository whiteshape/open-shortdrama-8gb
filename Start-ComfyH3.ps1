<#
.SYNOPSIS
  Start the local ComfyUI MiniMax-H3 video server using workbench.config.json settings.
#>
$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root

if (-not $cfg.ComfyRuntime -or -not (Test-Path -LiteralPath $cfg.ComfyRuntime)) {
    throw "ComfyUI runtime not found. Set paths.comfy_runtime in workbench.config.json (or H3_COMFY_RUNTIME)."
}
$python = $cfg.PythonExe
$main = Join-Path $cfg.ComfyRuntime 'ComfyUI\main.py'
if (-not (Test-Path -LiteralPath $main)) { throw "ComfyUI main.py not found: $main" }

$models = if ($cfg.ConflictProcesses.Count -gt 0) {
    Get-Process -Name $cfg.ConflictProcesses -ErrorAction SilentlyContinue
} else { $null }
$listeners = if ($cfg.ConflictPorts.Count -gt 0) {
    Get-NetTCPConnection -LocalPort $cfg.ConflictPorts -State Listen -ErrorAction SilentlyContinue
} else { $null }
if ($models -or $listeners) {
    throw "Close active conflicting AI services/ports ($($cfg.ConflictPorts -join ',')) before starting Comfy H3."
}

# Safe WSL2 check (ignores non-installed wsl stub and Docker Desktop utility distros)
if ($cfg.ConflictProcesses -contains 'llama-server' -and (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
    try {
        $running = @(wsl.exe --list --running --quiet 2>$null) | ForEach-Object { ($_ -replace "`0", '').Trim() } | Where-Object { $_ -and $_ -notmatch '^docker-desktop' -and $_ -notmatch '\s' }
        if ($LASTEXITCODE -eq 0) {
            foreach ($distribution in $running) {
                $null = wsl.exe --distribution $distribution --exec sh -c 'command -v pgrep >/dev/null 2>&1 && pgrep -x llama-server >/dev/null 2>&1' 2>$null
                if ($LASTEXITCODE -eq 0) { throw "Close llama-server in WSL distribution $distribution first." }
            }
        }
    } catch {
        if ($_.Exception.Message -match 'Close llama-server') { throw }
    }
}

$argsList = @(
    '-s', $main,
    '--base-directory', $Root,
    '--listen', $cfg.VideoHost,
    '--port', "$($cfg.VideoPort)",
    '--disable-auto-launch',
    '--preview-method', 'none',
    '--disable-api-nodes',
    '--disable-all-custom-nodes',
    '--fast-disk',
    '--reserve-vram', (Format-InvariantFloat $cfg.ReserveVramGb 2)
)
$sharedYaml = Join-Path $Root 'shared-models.yaml'
if (Test-Path -LiteralPath $sharedYaml) { $argsList += @('--extra-model-paths-config', $sharedYaml) }
if ($cfg.WhitelistCustomNodes.Count -gt 0) { $argsList += (@('--whitelist-custom-nodes') + $cfg.WhitelistCustomNodes) }
if ($cfg.UseSageAttention) { $argsList += '--use-sage-attention' }
if ($cfg.FastMode) { $argsList += @('--fast', 'fp16_accumulation', 'cublas_ops') }

& $python @argsList
exit $LASTEXITCODE
