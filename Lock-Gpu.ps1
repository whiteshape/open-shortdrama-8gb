<#
.SYNOPSIS
  GPU 独占锁（PID + 心跳 + 令牌防 TOCTOU 竞争 + 提权进程防误判）：单卡 8 GB 同一时刻只跑一个 AI 服务。
  - 长驻脚本传 -HolderPid $PID：启用 PID 存活检测 + 心跳上限兜底（兼容提权/管理员进程不误杀）
  - 命令行手工调用不传 -HolderPid：走 ETA + 心跳模式（pid=0）
  - 原子抢锁（CreateNew）与基于 token 校验的僵尸锁回收，消除并发抢锁 TOCTOU

.EXAMPLE
  powershell -NoProfile -File .\Lock-Gpu.ps1 -Action status
  powershell -NoProfile -File .\Lock-Gpu.ps1 -Action acquire -Owner director -Purpose "EP02" -EtaMinutes 18 -HolderPid $PID
  powershell -NoProfile -File .\Lock-Gpu.ps1 -Action release -Owner director -HolderPid $PID
#>
param(
    [ValidateSet('status', 'acquire', 'release', 'wait', 'renew')][string]$Action = 'status',
    [string]$Owner = '',
    [string]$Purpose = '',
    [int]$EtaMinutes = 30,
    [int]$TimeoutMinutes = 60,
    [int]$HolderPid = 0,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root
$Lock = Join-Path $Root '.gpu-lock.json'

function Test-PidAlive([int]$ProcId) {
    if ($ProcId -le 0) { return $false }
    try {
        $p = Get-Process -Id $ProcId -ErrorAction Stop
        if ($null -eq $p) { return $false }
        try {
            return (-not $p.HasExited)
        } catch [System.ComponentModel.Win32Exception] {
            # Access denied inspecting HasExited means the process IS alive (e.g. elevated/Admin holder)
            return $true
        } catch [System.UnauthorizedAccessException] {
            return $true
        }
    } catch {
        return $false
    }
}

function Read-Lock {
    $sawCorrupt = $false
    for ($try = 0; $try -lt 5; $try++) {
        if (-not (Test-Path -LiteralPath $Lock)) { return $null }
        try {
            $raw = [IO.File]::ReadAllText($Lock, [Text.UTF8Encoding]::new($false))
            if ([string]::IsNullOrWhiteSpace($raw)) {
                $sawCorrupt = $true
                Start-Sleep -Milliseconds 80
                continue
            }
            return ($raw | ConvertFrom-Json)
        } catch {
            $sawCorrupt = $true
            Start-Sleep -Milliseconds 80
        }
    }
    if ($sawCorrupt -and (Test-Path -LiteralPath $Lock)) {
        # Return synthetic stale object instead of silently pretending unlocked during a transient write
        return [pscustomobject]@{
            owner = 'corrupt-lock'; pid = 0; purpose = 'unreadable lock file'
            start = (Get-Date).AddHours(-2).ToString('o'); heartbeat = (Get-Date).AddHours(-2).ToString('o')
            eta_minutes = 1; token = 'corrupt'
        }
    }
    return $null
}

function Get-LockState($l) {
    if (-not $l) { return [pscustomobject]@{ IsLocked = $false; IsStale = $false; Reason = 'free'; AgeMin = 0.0; HeartbeatAgeMin = 0.0; PidAlive = $false } }
    if ($l.owner -eq 'corrupt-lock') {
        return [pscustomobject]@{ IsLocked = $true; IsStale = $true; Reason = 'corrupt lock file'; AgeMin = 120.0; HeartbeatAgeMin = 120.0; PidAlive = $false }
    }
    $now = Get-Date
    $age = ($now - [datetime]$l.start).TotalMinutes
    $hbTime = if ($l.PSObject.Properties['heartbeat'] -and $l.heartbeat) { [datetime]$l.heartbeat } else { [datetime]$l.start }
    $hbAge = ($now - $hbTime).TotalMinutes
    $lPid = if ($l.PSObject.Properties['pid'] -and $l.pid) { [int]$l.pid } else { 0 }
    $eta = if ($l.PSObject.Properties['eta_minutes'] -and $l.eta_minutes) { [double]$l.eta_minutes } else { 30.0 }

    if ($lPid -gt 0) {
        $alive = Test-PidAlive $lPid
        if (-not $alive) {
            return [pscustomobject]@{ IsLocked = $true; IsStale = $true; Reason = "holder PID $lPid dead"; AgeMin = $age; HeartbeatAgeMin = $hbAge; PidAlive = $false }
        }
        $hbCap = [math]::Max($eta + 10.0, 20.0)
        if ($hbAge -gt $hbCap) {
            return [pscustomobject]@{ IsLocked = $true; IsStale = $true; Reason = "PID $lPid heartbeat stale ($([math]::Round($hbAge,1))m > ${hbCap}m)"; AgeMin = $age; HeartbeatAgeMin = $hbAge; PidAlive = $true }
        }
        return [pscustomobject]@{ IsLocked = $true; IsStale = $false; Reason = "PID $lPid alive"; AgeMin = $age; HeartbeatAgeMin = $hbAge; PidAlive = $true }
    }
    $stale = ($hbAge -gt ($eta + 10.0))
    return [pscustomobject]@{ IsLocked = $true; IsStale = $stale; Reason = $(if ($stale) { "ETA timeout ($([math]::Round($hbAge,1))m)" } else { 'CLI ETA active' }); AgeMin = $age; HeartbeatAgeMin = $hbAge; PidAlive = $false }
}

function Write-LockAtomic([hashtable]$Obj, [bool]$AllowOverwrite = $false) {
    $json = ($Obj | ConvertTo-Json -Depth 4)
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
    if ($AllowOverwrite) {
        $tmp = "$Lock.tmp.$PID.$([guid]::NewGuid().ToString('N').Substring(0,6))"
        [IO.File]::WriteAllBytes($tmp, $bytes)
        try {
            if (Test-Path -LiteralPath $Lock) {
                [IO.File]::Replace($tmp, $Lock, $null)
            } else {
                Move-Item -LiteralPath $tmp -Destination $Lock -Force
            }
            return $true
        } catch {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            return $false
        }
    }
    try {
        $fs = [IO.File]::Open($Lock, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
        return $true
    } catch [IO.IOException] {
        return $false
    }
}

function Reclaim-StaleLockAtomic([string]$ExpectedToken, [string]$ExpectedStart) {
    # Re-verify token/start immediately before moving; if another process replaced the lock, abort cleanly!
    $reclaimPath = "$Lock.reclaim.$PID.$([guid]::NewGuid().ToString('N').Substring(0,6))"
    try {
        $latest = Read-Lock
        if (-not $latest) { return $true }
        $latTok = if ($latest.PSObject.Properties['token']) { [string]$latest.token } else { '' }
        $latStart = if ($latest.PSObject.Properties['start']) { [string]$latest.start } else { '' }
        if (($ExpectedToken -and $latTok -ne $ExpectedToken) -or ($ExpectedStart -and $latStart -ne $ExpectedStart)) {
            return $false
        }
        Move-Item -LiteralPath $Lock -Destination $reclaimPath -Force -ErrorAction Stop
        # Double-check moved content actually matches stale lock (if raced, restore it!)
        try {
            $moved = [IO.File]::ReadAllText($reclaimPath, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
            $mvTok = if ($moved.PSObject.Properties['token']) { [string]$moved.token } else { '' }
            if ($ExpectedToken -and $ExpectedToken -ne 'corrupt' -and $mvTok -and $mvTok -ne $ExpectedToken) {
                Move-Item -LiteralPath $reclaimPath -Destination $Lock -ErrorAction SilentlyContinue
                return $false
            }
        } catch {}
        Remove-Item -LiteralPath $reclaimPath -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        Remove-Item -LiteralPath $reclaimPath -Force -ErrorAction SilentlyContinue
        return $false
    }
}

function Show-Lock($l) {
    if (-not $l) { Write-Host 'GPU 空闲（无锁）' -ForegroundColor Green; return }
    $st = Get-LockState $l
    $left = [double]$l.eta_minutes - $st.AgeMin
    $pidTxt = if ($l.PSObject.Properties['pid'] -and [int]$l.pid -gt 0) { "$($l.pid) ($(if ($st.PidAlive) { '存活' } else { '已退出' }))" } else { '无(CLI ETA模式)' }
    $hbTxt = if ($l.PSObject.Properties['heartbeat'] -and $l.heartbeat) { "$($l.heartbeat) ($([math]::Round($st.HeartbeatAgeMin, 1)) min前)" } else { '无' }
    $state = if ($st.IsStale) {
        "僵尸锁（$($st.Reason)），可自动接管或 -Force release"
    } elseif ($left -gt 0) {
        "占用中（$($st.Reason)），预计还需 $([math]::Round($left,1)) 分钟"
    } else {
        "运行超时 $([math]::Round(-$left,1)) 分钟，持有方仍活跃（$($st.Reason)）"
    }
    Write-Host ("持有者: {0}`nPID   : {1}`n用途  : {2}`n开始  : {3}`n心跳  : {4}`n状态  : {5}" -f $l.owner, $pidTxt, $l.purpose, $l.start, $hbTxt, $state) -ForegroundColor Yellow
}

switch ($Action) {
    'status' {
        Show-Lock (Read-Lock)
        $ports = if ($cfg.ConflictPorts.Count -gt 0) {
            Get-NetTCPConnection -LocalPort $cfg.ConflictPorts -State Listen -ErrorAction SilentlyContinue
        } else { $null }
        if ($ports) { "监听端口: " + (($ports.LocalPort | Sort-Object -Unique) -join ', ') }
        else { '监听端口: 无' }
        exit 0
    }
    'acquire' {
        if (-not $Owner) { throw '需要 -Owner（director / optimizer / antigravity）' }
        $myPid = if ($HolderPid -gt 0) { $HolderPid } else { 0 }
        $cur = Read-Lock
        if ($cur) {
            $st = Get-LockState $cur
            $curPid = if ($cur.PSObject.Properties['pid'] -and $cur.pid) { [int]$cur.pid } else { 0 }
            $curTok = if ($cur.PSObject.Properties['token']) { [string]$cur.token } else { '' }
            if ($myPid -gt 0 -and $curPid -eq $myPid -and $cur.owner -eq $Owner) {
                $obj = [ordered]@{
                    owner = $Owner; pid = $myPid; purpose = $(if ($Purpose) { $Purpose } else { $cur.purpose })
                    start = $cur.start; heartbeat = (Get-Date).ToString('o'); eta_minutes = $EtaMinutes
                    token = $(if ($curTok) { $curTok } else { [guid]::NewGuid().ToString('N') })
                }
                [void](Write-LockAtomic $obj $true)
                Write-Host "已续租 GPU 锁：$Owner (PID=$myPid) / $($obj.purpose)" -ForegroundColor Green
                exit 0
            }
            if (-not $st.IsStale -and -not $Force) {
                Show-Lock $cur
                Write-Host "拒绝：GPU 正被 $($cur.owner) 占用（$($st.Reason)）。用 -Action wait 等，或等它 release。" -ForegroundColor Red
                exit 2
            }
            Write-Host "回收僵尸锁（$($st.Reason)），尝试原子接管..." -ForegroundColor DarkYellow
            if (-not (Reclaim-StaleLockAtomic $curTok ([string]$cur.start))) {
                $race = Read-Lock
                Show-Lock $race
                Write-Host '拒绝：另一进程已抢先接管僵尸锁。' -ForegroundColor Red
                exit 2
            }
        }
        $nowIso = (Get-Date).ToString('o')
        $obj = [ordered]@{
            owner = $Owner; pid = $myPid; purpose = $Purpose
            start = $nowIso; heartbeat = $nowIso; eta_minutes = $EtaMinutes
            token = [guid]::NewGuid().ToString('N')
        }
        if (-not (Write-LockAtomic $obj $false)) {
            $race = Read-Lock
            Show-Lock $race
            Write-Host '拒绝：并发抢锁失败，另一进程已先行获取 GPU 锁。' -ForegroundColor Red
            exit 2
        }
        $pidNote = if ($myPid -gt 0) { "PID=$myPid" } else { 'CLI-ETA' }
        Write-Host "已获取 GPU 锁：$Owner ($pidNote) / $Purpose / ETA ${EtaMinutes} 分钟" -ForegroundColor Green
        exit 0
    }
    'renew' {
        if (-not $Owner) { throw '需要 -Owner' }
        $cur = Read-Lock
        if (-not $cur) { throw '当前无 GPU 锁可续租' }
        if ($cur.owner -ne $Owner -and -not $Force) { throw "锁属于 $($cur.owner)，拒绝由 $Owner 续租" }
        $curPid = if ($cur.PSObject.Properties['pid'] -and $cur.pid) { [int]$cur.pid } else { 0 }
        if ($HolderPid -gt 0 -and $curPid -gt 0 -and $curPid -ne $HolderPid -and -not $Force) {
            throw "锁属于 PID=$curPid，拒绝由 PID=$HolderPid 续租"
        }
        $myPid = if ($HolderPid -gt 0) { $HolderPid } else { $curPid }
        $curTok = if ($cur.PSObject.Properties['token']) { [string]$cur.token } else { [guid]::NewGuid().ToString('N') }
        $obj = [ordered]@{
            owner = $cur.owner; pid = $myPid
            purpose = $(if ($Purpose) { $Purpose } else { $cur.purpose })
            start = $cur.start; heartbeat = (Get-Date).ToString('o')
            eta_minutes = $(if ($PSBoundParameters.ContainsKey('EtaMinutes')) { $EtaMinutes } else { [int]$cur.eta_minutes })
            token = $curTok
        }
        [void](Write-LockAtomic $obj $true)
        Write-Host "已刷新心跳：$($obj.owner) (PID=$myPid)" -ForegroundColor DarkGreen
        exit 0
    }
    'release' {
        $cur = Read-Lock
        if (-not $cur) { Write-Host '没有锁可释放' -ForegroundColor DarkGray; exit 0 }
        $curPid = if ($cur.PSObject.Properties['pid'] -and $cur.pid) { [int]$cur.pid } else { 0 }
        if ($cur.owner -ne $Owner -and -not $Force) {
            Show-Lock $cur
            throw "锁不属于 $Owner，拒绝释放（要强删加 -Force）"
        }
        if ($HolderPid -gt 0 -and $curPid -gt 0 -and $curPid -ne $HolderPid -and -not $Force) {
            Show-Lock $cur
            throw "锁属于 PID=$curPid，拒绝由 PID=$HolderPid 释放（要强删加 -Force）"
        }
        $curTok = if ($cur.PSObject.Properties['token']) { [string]$cur.token } else { '' }
        $recheck = Read-Lock
        if ($recheck) {
            $reTok = if ($recheck.PSObject.Properties['token']) { [string]$recheck.token } else { '' }
            if ($curTok -and $reTok -and $curTok -ne $reTok -and -not $Force) {
                throw "锁已被其他进程接管，拒绝误删"
            }
            Remove-Item -LiteralPath $Lock -Force -ErrorAction SilentlyContinue
        }
        Write-Host "已释放 GPU 锁（$($cur.owner)）" -ForegroundColor Green
        exit 0
    }
    'wait' {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.Elapsed.TotalMinutes -lt $TimeoutMinutes) {
            $cur = Read-Lock
            if (-not $cur) { Write-Host "GPU 空了，可以开工（等了 $([int]$sw.Elapsed.TotalSeconds) 秒）" -ForegroundColor Green; exit 0 }
            $st = Get-LockState $cur
            if ($st.IsStale) { Write-Host "检测到僵尸锁（$($st.Reason)），可接管" -ForegroundColor DarkYellow; exit 0 }
            Start-Sleep -Seconds 15
        }
        Write-Host "等满 $TimeoutMinutes 分钟仍未空出来" -ForegroundColor Red
        exit 3
    }
}
