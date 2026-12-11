<#
.SYNOPSIS
  渲染前清理后台 GPU 显存占用进程，渲染后一键恢复（不碰系统服务、不碰浏览器除非显式指定）。

.EXAMPLE
  powershell -NoProfile -File .\Set-RenderMode.ps1 -Status
  powershell -NoProfile -File .\Set-RenderMode.ps1 -On
  powershell -NoProfile -File .\Set-RenderMode.ps1 -Off
#>
param(
    [switch]$On,
    [switch]$Off,
    [switch]$Status,
    [switch]$IncludeBrowsers
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$StateDir = Join-Path $Root 'cache'
$StateFile = Join-Path $StateDir 'render-mode-state.json'

# Default safe non-essential GPU consumers on Windows desktop
$DefaultTargets = @(
    'wallpaper32', 'wallpaper64', 'ui32',
    'GameViewer', 'GameViewerServer'
)
$BrowserTargets = @('chrome', 'msedge')

function Show-GpuVramStatus {
    Write-Host '=== GPU 显存实时状态 ===' -ForegroundColor Cyan
    $nv = & nvidia-smi --query-gpu=name,memory.used,memory.free,memory.total,temperature.gpu,power.draw --format=csv,noheader 2>$null
    if ($nv) { Write-Host ("  {0}" -f $nv) -ForegroundColor Yellow }
    $rows = Get-Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty CounterSamples |
        Where-Object { $_.CookedValue -gt 20MB } |
        Sort-Object CookedValue -Descending |
        ForEach-Object {
            if ($_.InstanceName -match 'pid_(\d+)_') {
                $p = Get-Process -Id ([int]$matches[1]) -ErrorAction SilentlyContinue
                [pscustomobject]@{
                    PID         = [int]$matches[1]
                    Name        = if ($p) { $p.ProcessName } else { 'unknown' }
                    DedicatedMB = [math]::Round($_.CookedValue / 1MB, 1)
                }
            }
        }
    if ($rows) {
        $rows | Select-Object -First 12 | Format-Table -AutoSize
    }
}

if (-not $On -and -not $Off) { $Status = $true }

if ($Status) {
    Show-GpuVramStatus
    if (Test-Path -LiteralPath $StateFile) {
        Write-Host "当前处于渲染模式（恢复记录存在: $StateFile）" -ForegroundColor Green
    }
    exit 0
}

if ($On) {
    $targets = @($DefaultTargets)
    if ($IncludeBrowsers) { $targets += $BrowserTargets }

    $beforeFree = [int]((& nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits 2>$null | Select-Object -First 1).Trim())
    $stopped = New-Object System.Collections.ArrayList
    $seenPaths = @{}

    foreach ($name in $targets) {
        $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
        foreach ($p in $procs) {
            $exePath = $null
            try { $exePath = $p.Path } catch {}
            if (-not $exePath) {
                try {
                    $cim = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $p.Id) -ErrorAction SilentlyContinue
                    if ($cim -and $cim.ExecutablePath) { $exePath = [string]$cim.ExecutablePath }
                } catch {}
            }
            try {
                Stop-Process -Id $p.Id -Force -ErrorAction Stop
                Write-Host ("  [已暂停] {0} (PID={1})" -f $name, $p.Id) -ForegroundColor Yellow
                if ($exePath -and (Test-Path -LiteralPath $exePath) -and -not $seenPaths.ContainsKey($exePath.ToLowerInvariant())) {
                    $seenPaths[$exePath.ToLowerInvariant()] = $true
                    $null = $stopped.Add([ordered]@{ name = $name; path = $exePath })
                }
            } catch {
                Write-Host ("  [跳过/需权限] {0} (PID={1}): {2}" -f $name, $p.Id, $_.Exception.Message) -ForegroundColor DarkYellow
            }
        }
    }

    if ($stopped.Count -gt 0) {
        if (-not (Test-Path -LiteralPath $StateDir)) { $null = New-Item -ItemType Directory -Path $StateDir -Force }
        $stateObj = [ordered]@{ saved_at = (Get-Date -Format o); apps = @($stopped) }
        [IO.File]::WriteAllText($StateFile, ($stateObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    }

    Start-Sleep -Seconds 2
    $afterFree = [int]((& nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits 2>$null | Select-Object -First 1).Trim())
    $delta = $afterFree - $beforeFree
    Write-Host ("=== 渲染模式已开启：空闲显存 {0} MiB -> {1} MiB ({2:+0;-0;0} MiB) ===" -f $beforeFree, $afterFree, $delta) -ForegroundColor Green
    exit 0
}

if ($Off) {
    if (-not (Test-Path -LiteralPath $StateFile)) {
        Write-Host '没有待恢复的渲染模式状态记录。' -ForegroundColor DarkGray
        exit 0
    }
    $state = Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($app in @($state.apps)) {
        if ($app.path -and (Test-Path -LiteralPath $app.path)) {
            $already = Get-Process -Name $app.name -ErrorAction SilentlyContinue
            if (-not $already) {
                try {
                    Start-Process -FilePath $app.path -ErrorAction Stop
                    Write-Host ("  [已恢复] {0}" -f $app.name) -ForegroundColor Green
                } catch {
                    Write-Host ("  [恢复失败] {0}: {1}" -f $app.name, $_.Exception.Message) -ForegroundColor DarkYellow
                }
            }
        }
    }
    Remove-Item -LiteralPath $StateFile -Force -ErrorAction SilentlyContinue
    Write-Host '=== 渲染模式已关闭并恢复桌面程序 ===' -ForegroundColor Cyan
    exit 0
}
