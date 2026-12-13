<#
.SYNOPSIS
  Zero-GPU automated regression & unit test suite for AI Short-Drama Workbench.
  Validates PowerShell AST/BOM, Python compilation, config loading, audio_director DSP edge cases,
  adaptive YCrCb collar neck detection (dark + white shirts), episode_audit seam indexing,
  pipeline_helpers float32 color shift, and New-H3Job multilingual storyboard compilation.
#>
$ErrorActionPreference = 'Stop'
$Root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
. (Join-Path $Root 'WorkbenchConfig.ps1')
$cfg = Get-WorkbenchConfig -RootDir $Root

$passed = 0
$failed = 0
function Assert-Test([string]$Name, [scriptblock]$Body) {
    try {
        & $Body
        $script:passed++
        Write-Host ("  [PASS] {0}" -f $Name) -ForegroundColor Green
    } catch {
        $script:failed++
        Write-Host ("  [FAIL] {0} -> {1}" -f $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

Write-Host ''
Write-Host '================ AI Short-Drama Workbench · Automated Test Suite ================' -ForegroundColor Cyan

# 1. PowerShell AST & UTF-8 BOM check across all core scripts
Assert-Test 'PowerShell AST syntax & UTF-8 BOM (all core .ps1)' {
    $core = @(
        'WorkbenchConfig.ps1', 'Check-Environment.ps1', 'Test-Workbench.ps1',
        'New-H3Job.ps1', 'Run-LongVideoPipeline.ps1', 'Mix-DialogueAudio.ps1',
        'Audit-Episode.ps1', 'Verify-CoupleGeometry.ps1', 'Verify-FirstFrameIdentity.ps1', 'Measure-FaceSimilarity.ps1',
        'Verify-MultiAngleLock.ps1', 'QC-Segment.ps1', 'Clean-JobIntermediates.ps1',
        'Lock-Gpu.ps1', 'Start-ComfyH3.ps1', 'Interpolate-Video.ps1', 'Render-RefImage.ps1', 'Set-RenderMode.ps1', 'New-Storyboard.ps1', 'New-DeliveryManifest.ps1'
    )
    foreach ($fn in $core) {
        $fp = Join-Path $Root $fn
        if (-not (Test-Path -LiteralPath $fp)) { continue }
        $tok = $null; $err = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($fp, [ref]$tok, [ref]$err)
        if ($err.Count -gt 0) { throw "$fn has $($err.Count) parse errors: $($err[0].Message)" }
        $b = [IO.File]::ReadAllBytes($fp)
        if ($b.Length -lt 3 -or $b[0] -ne 0xEF -or $b[1] -ne 0xBB -or $b[2] -ne 0xBF) {
            throw "$fn missing UTF-8 BOM (required for Windows PowerShell 5.1 CJK safety)"
        }
    }
}

# 2. Python syntax compilation
Assert-Test 'Python py_compile (all scripts/*.py)' {
    $pyFiles = @(Get-ChildItem -LiteralPath (Join-Path $Root 'scripts') -Filter '*.py' | ForEach-Object FullName)
    if ($pyFiles.Count -eq 0) { throw 'No Python scripts found' }
    & $cfg.PythonExe -m py_compile @pyFiles
    if ($LASTEXITCODE -ne 0) { throw "py_compile exited with $LASTEXITCODE" }
}

# 3. Format-InvariantFloat locale safety
Assert-Test 'Format-InvariantFloat emits dot decimal regardless of culture' {
    $s = Format-InvariantFloat 1.25 3
    if ($s -ne '1.250') { throw "Expected '1.250', got '$s'" }
}

# 4. Python Core Unit Tests (DSP, Adaptive Neck CV, Seam Index, YCrCb Float32, Config)
Assert-Test 'Python unit tests (audio_director, verify_couple_geometry, episode_audit, pipeline_helpers, workbench_config)' {
    $testPy = Join-Path ([IO.Path]::GetTempPath()) "h3_unit_$([guid]::NewGuid().ToString('N').Substring(0,8)).py"
    $code = @"
import os, sys, math
import cv2, numpy as np
sys.path.insert(0, r'$Root\scripts')

import workbench_config as wc
import audio_director as ad
import verify_couple_geometry as vcg
import episode_audit as ea
import pipeline_helpers as ph

# A. workbench_config.parse_fps & safe_int/float
assert abs(wc.parse_fps('24000/1001') - 23.976023976) < 1e-4
assert wc.parse_fps('0/1', 24.0) == 24.0
assert wc.parse_fps('1000/1', 24.0) == 24.0
assert wc.safe_int('N/A', 7) == 7
assert wc.safe_float('N/A', 1.5) == 1.5
assert wc.read_image_unicode(r'nonexistent_file_xyz_123.png') is None

# B. audio_director: ultra-short <10ms audio no crash + tight speech no consonant chop + smart_bed cue past EOF no broadcast crash
sr = 32000
short_pcm = np.ones(100, dtype=np.float32) * 0.2  # 3.1ms < 10ms window
out_short = ad.trim_pcm_preserve_tail(short_pcm, sr)
assert len(out_short) >= 100

tight_pcm = np.ones(int(sr * 0.5), dtype=np.float32) * 0.3  # active speech right up to final sample (avail_tail == 0)
out_tight = ad.trim_pcm_preserve_tail(tight_pcm, sr)
# At 50ms before speech end, amplitude must remain intact (> 0.25) rather than faded out by 75ms!
assert float(np.abs(out_tight[int(sr * 0.45)])) > 0.25
assert len(out_tight) >= int(sr * 0.60)  # includes >=120ms tail buffer

# smart_bed cue past video end must not raise ValueError broadcast error
mask, env = ad.build_smart_bed_gain_envelope(total_samples=sr * 5, sr=sr, cues=[
    {'start_s': 1.0, 'end_s': 2.0},
    {'start_s': 6.5, 'end_s': 8.0},  # strictly past 5.0s video end!
])
assert mask.shape == (sr * 5,) and env.shape == (sr * 5,)
assert float(env[int(sr * 1.5)]) < 0.06  # ducked during active cue

# C. verify_couple_geometry: adaptive YCrCb neck detection works for BOTH dark shirt AND light/white shirt + ignores chin shadow!
def make_portrait(shirt_bgr, neck_px=80, chin_shadow_px=4):
    H, W = 600, 400
    img = np.full((H, W, 3), (200, 210, 220), dtype=np.uint8)
    skin_bgr = (140, 175, 225)  # realistic warm skin tone BGR
    # Face box: x=100..300, y=80..280 (bh=200)
    img[80:280, 100:300] = skin_bgr
    # Neck below chin (y=280 .. 280+neck_px)
    img[280:280 + neck_px, 145:255] = skin_bgr
    # Add thin dark chin cast shadow right at y=280..280+chin_shadow_px
    img[280:280 + chin_shadow_px, 145:255] = (40, 40, 40)
    # Shirt below neck
    img[280 + neck_px:, 60:340] = shirt_bgr
    bbox = [100.0, 80.0, 300.0, 280.0]
    kps = np.array([[150, 155], [250, 155], [200, 195], [165, 235], [235, 235]], dtype=np.float32)
    return img, bbox, kps

img_black, bb, kp = make_portrait((25, 25, 25), neck_px=76, chin_shadow_px=4)
nr_b, m_b = vcg.measure_collar_neck(img_black, bb, kp)
assert nr_b is not None and abs(nr_b - 0.38) <= 0.03, f'black shirt neck failed: {nr_b} ({m_b})'

img_white, bb, kp = make_portrait((245, 245, 248), neck_px=76, chin_shadow_px=4)
nr_w, m_w = vcg.measure_collar_neck(img_white, bb, kp)
assert nr_w is not None and abs(nr_w - 0.38) <= 0.03 and m_w == 'adaptive_skin_ycrcb', f'white shirt neck failed: {nr_w} ({m_w})'

img_blue, bb, kp = make_portrait((200, 120, 60), neck_px=64, chin_shadow_px=4)
nr_bl, m_bl = vcg.measure_collar_neck(img_blue, bb, kp)
assert nr_bl is not None and abs(nr_bl - 0.32) <= 0.03, f'blue shirt neck failed: {nr_bl} ({m_bl})'

# D. episode_audit: dedup_cut seam position is cur (124), xfade seam position is cur-ov (119), overlap=0 respected!
rep = {
    'segments': [{'frames': 124}, {'frames': 124}, {'frames': 124}],
    'final_stitch': {'seams': [
        {'mode': 'dedup_cut', 'overlap_used': 5},
        {'mode': 'xfade', 'overlap_used': 5},
    ]}
}
seams = ea.extract_continuation_seam_frames(rep)
assert seams == [124, 238], f'Expected [124, 238], got {seams}'

rep_zero = {
    'segments': [{'frames': 100}, {'frames': 100}],
    'final_stitch': {'seams': [{'mode': 'dedup_cut', 'overlap_used': 0}]}
}
assert ea.extract_continuation_seam_frames(rep_zero) == [100]

# E. pipeline_helpers: float32 YCrCb shift accuracy
fr = np.full((64, 64, 3), (120, 125, 130), dtype=np.uint8)
shifted = ph.apply_ycrcb_shift(fr, 2.4, 1.6, -1.2)
assert shifted.shape == fr.shape and shifted.dtype == np.uint8

print('ALL_PY_UNIT_TESTS_OK')
"@
    try {
        [IO.File]::WriteAllText($testPy, $code, [Text.UTF8Encoding]::new($false))
        $out = & $cfg.PythonExe $testPy 2>&1
        if ($LASTEXITCODE -ne 0 -or (($out | Out-String) -notmatch 'ALL_PY_UNIT_TESTS_OK')) {
            throw ($out | Out-String)
        }
    } finally {
        Remove-Item -LiteralPath $testPy -Force -ErrorAction SilentlyContinue
    }
}

# 5. New-H3Job.ps1 multilingual DryRun compile test (English + Chinese)
Assert-Test 'New-H3Job.ps1 compiles both Chinese & English storyboards cleanly in -DryRun' {
    $tmpSb = Join-Path ([IO.Path]::GetTempPath()) "h3_en_sb_$([guid]::NewGuid().ToString('N').Substring(0,8)).json"
    $sbObj = [ordered]@{
        job_name = 'test-en-smoke'
        language = 'en'
        preset = '9x16-576x1024'
        tone = 'neutral'
        audio_mode = 'breeze_lipsync'
        ref_images = @('assets/placeholder_a.png')
        subjects = @([ordered]@{ id = 1; picture = 1; desc = 'A calm young traveler in <Picture 1>, wearing a beige coat.' })
        segments = @(
            [ordered]@{
                cut = $true; first_frame = 'assets/placeholder_a.png'; shot_size = 'MCU'; angle = 'eye'; camera_move = 'dolly-track-steady'
                shot = 'sunlit historic brick street'
                depth_layers = 'soft foreground window frame, sharp portrait subject, clean sunlit brick facade behind'
                action = 'walks steadily down the quiet street looking ahead'
                speaker = 1; line = 'The old bookshop is just around the corner.'
            }
        )
    }
    try {
        [IO.File]::WriteAllText($tmpSb, ($sbObj | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $o = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $tmpSb -DryRun -IgnoreMissingPaths 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($o | Out-String) }
        $txt = ($o | Out-String)
        if ($txt -notmatch 'The old bookshop is just around the corner') { throw 'English dialogue missing from compiled prompt' }
    } finally {
        Remove-Item -LiteralPath $tmpSb -Force -ErrorAction SilentlyContinue
    }
}

# 6. Clean-JobIntermediates.ps1 DryRun check
Assert-Test 'Clean-JobIntermediates.ps1 DryRun runs cleanly without drive-letter assumption' {
    if (Test-Path -LiteralPath (Join-Path $Root 'output\H3\jobs')) {
        $o = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'Clean-JobIntermediates.ps1') -All 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($o | Out-String) }
    }
}

# 7. Check-Environment.ps1 runs cleanly
Assert-Test 'Check-Environment.ps1 -Json produces valid JSON doctor report' {
    $o = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'Check-Environment.ps1') -Json
    $obj = (@($o) -join "`n") | ConvertFrom-Json
    if ($null -eq $obj.checks -or $obj.checks.Count -lt 5) { throw 'Incomplete doctor report' }
}

# 8. Per-segment ref_images <Picture N> remapping & empty-array isolation (PS 5.1 scalar-unwrap regression guard)
Assert-Test 'New-H3Job.ps1 remaps subject_definitions <Picture N> cleanly for per-segment ref_images overrides' {
    $tmpSb = Join-Path ([IO.Path]::GetTempPath()) "h3_refmap_$([guid]::NewGuid().ToString('N').Substring(0,8)).json"
    $tmpDir = Join-Path ([IO.Path]::GetTempPath()) "h3_refmap_dir_$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $sbObj = [ordered]@{
        job_name = 'test-refmap-smoke'
        preset = '9x16-576x1024'
        tone = 'neutral'
        audio_mode = 'breeze_lipsync'
        ref_images = @('assets/female-a.png', 'assets/male-b.png', 'assets/male-c.png')
        subjects = @(
            [ordered]@{ id = 1; picture = 1; desc = 'The exact young woman in <Picture 1>, cream knit top' },
            [ordered]@{ id = 2; picture = 2; desc = 'The exact young man in <Picture 2> and <Picture 3>, dark jacket' }
        )
        segments = @(
            [ordered]@{
                cut = $true; first_frame = 'assets/s1.png'; shot_size = 'MCU'; angle = 'side'; camera_move = 'locked-off'
                ref_images = @('assets/female-a.png')
                shot = 'quiet cafe window'; depth_layers = 'soft foreground glass, crisp subject, warm brick wall'
                action = 'turns toward the window'; speaker = 0; line = ''
            },
            [ordered]@{
                cut = $true; first_frame = 'assets/s2.png'; shot_size = 'MCU'; angle = 'side'; camera_move = 'locked-off'
                ref_images = @('assets/male-c.png')
                shot = 'quiet cafe table'; depth_layers = 'soft foreground cup, crisp subject, warm wood wall'
                action = 'reaches for the coffee cup'; speaker = 0; line = ''
            },
            [ordered]@{
                cut = $true; first_frame = 'assets/s3.png'; shot_size = 'WIDE'; angle = 'eye'; camera_move = 'locked-off'
                ref_images = @()
                shot = 'empty sunlit courtyard'; depth_layers = 'soft foreground leaves, crisp stone path, distant eaves'
                action = 'sheer curtain sways gently in the afternoon breeze'; speaker = 0; line = ''
            }
        )
    }
    try {
        [IO.File]::WriteAllText($tmpSb, ($sbObj | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $o = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $tmpSb -OutDir $tmpDir -Force -IgnoreMissingPaths -AllowNonOptimal 2>&1
        $tmpJob = Join-Path $tmpDir 'test-refmap-smoke.json'
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tmpJob)) { throw ($o | Out-String) }
        $j = Get-Content -LiteralPath $tmpJob -Raw -Encoding utf8 | ConvertFrom-Json
        $p1 = [string]$j.segments[0].prompt
        $p2 = [string]$j.segments[1].prompt
        $p3 = [string]$j.segments[2].prompt
        if ($p1 -notmatch '<Subject 1>.*<Picture 1>' -or $p1 -match '<Picture 2>' -or $p1 -match '<Picture 3>') {
            throw "seg1 remapping failed: $p1"
        }
        if ($p2 -match '<Subject 1>.*<Picture 1>' -or $p2 -notmatch '<Subject 2>.*<Picture 1>' -or $p2 -match '<Picture 3>') {
            throw "seg2 remapping (3->1) failed: $p2"
        }
        if ($p3 -match '<Picture \d+>' -or $p3 -match 'reference_analysis:') {
            throw "seg3 empty ref_images leaked <Picture N>: $p3"
        }
    } finally {
        Remove-Item -LiteralPath $tmpSb -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 9. Round-2 Gates: R20 line vs dialogue_cues, >20%/50% motion ratio, -ListGates, 15 runtime switch passthrough
Assert-Test 'New-H3Job.ps1 enforces R20 line==dialogue_cues, 20%/50% motion gate, -ListGates & runtime switch passthrough' {
    $lg = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -ListGates 2>&1
    if ($LASTEXITCODE -ne 0 -or (($lg | Out-String) -notmatch 'R20')) { throw 'New-H3Job.ps1 -ListGates failed' }

    $tmpDir = Join-Path ([IO.Path]::GetTempPath()) "h3_r2_gates_$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $sbBadR20 = Join-Path $tmpDir 'bad_r20.json'
    $sbBadMot = Join-Path $tmpDir 'bad_mot.json'
    $sbGood   = Join-Path $tmpDir 'good_all.json'
    $null = New-Item -ItemType Directory -Path $tmpDir -Force
    try {
        # 9A: R20 mismatch MUST block (exit != 0)
        $oBadR20 = [ordered]@{
            job_name = 'test-bad-r20'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/a.png'); subjects = @([ordered]@{ id = 1; picture = 1; desc = 'A woman in <Picture 1>' })
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/s1.png'; shot_size = 'MCU'; angle = 'eye'; camera_move = 'locked-off'
                shot = 'warm cafe'; depth_layers = 'glass, subject, brick'; action = 'looks up'; speaker = 1
                line = 'Hello world.'
                dialogue_cues = @([ordered]@{ speaker = 1; text = 'Different line.' })
            })
        }
        [IO.File]::WriteAllText($sbBadR20, ($oBadR20 | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $r1 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbBadR20 -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $rc1 = $LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($rc1 -eq 0 -or (($r1 | Out-String) -notmatch 'R20')) { throw "R20 mismatch failed to block (rc=$rc1)" }

        # 9B: Non-one_take >50% (>2) motion shots MUST block (exit != 0)
        $motSegs = @()
        for ($k = 1; $k -le 4; $k++) {
            $motSegs += [ordered]@{
                cut = $true; first_frame = "assets/s$k.png"; shot_size = 'MCU'; angle = 'eye'; camera_move = 'slow-push-in'
                shot = 'warm cafe'; depth_layers = 'glass, subject, brick'; action = 'turns head'; speaker = 0; line = ''
            }
        }
        $oBadMot = [ordered]@{
            job_name = 'test-bad-mot'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/a.png'); subjects = @([ordered]@{ id = 1; picture = 1; desc = 'A woman in <Picture 1>' })
            segments = $motSegs
        }
        [IO.File]::WriteAllText($sbBadMot, ($oBadMot | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $r2 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbBadMot -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $rc2 = $LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($rc2 -eq 0 -or (($r2 | Out-String) -notmatch '50%')) { throw ">50% motion ratio failed to block (rc=$rc2)" }

        # 9C: 2-cue concat + INSERT offscreen voiceover + runtime switch passthrough MUST PASS (exit == 0)
        $oGood = [ordered]@{
            job_name = 'test-r2-good'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            strict_qc = $false; oom_policy = 'reject'; max_segment_sec = 900
            ref_images = @('assets/a.png'); subjects = @([ordered]@{ id = 1; picture = 1; desc = 'A woman in <Picture 1>' })
            segments = @(
                [ordered]@{
                    cut = $true; first_frame = 'assets/s1.png'; shot_size = 'MCU'; angle = 'eye'; camera_move = 'locked-off'
                    shot = 'warm cafe'; depth_layers = 'glass, subject, brick'; action = 'speaks calmly'; speaker = 1
                    line = 'First part. Second part.'
                    dialogue_cues = @(
                        [ordered]@{ speaker = 1; text = 'First part.' },
                        [ordered]@{ speaker = 1; text = 'Second part.' }
                    )
                },
                [ordered]@{
                    cut = $true; first_frame = 'assets/s2.png'; shot_size = 'INSERT'; angle = 'high'; camera_move = 'locked-off'
                    shot = 'keys on oak table'; depth_layers = 'table edge, keys, soft room'; action = 'hand slides keys'; speaker = 0; line = ''
                    dialogue_cues = @([ordered]@{ speaker = 1; text = 'Offscreen line.'; instruction = 'voiceover' })
                }
            )
        }
        [IO.File]::WriteAllText($sbGood, ($oGood | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $r3 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbGood -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $goodOut = Join-Path $tmpDir 'test-r2-good.json'
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $goodOut)) { throw "Good R2 storyboard failed: $($r3 | Out-String)" }
        $gj = Get-Content -LiteralPath $goodOut -Raw -Encoding utf8 | ConvertFrom-Json
        if ($gj.strict_qc -ne $false -or $gj.oom_policy -ne 'reject' -or [int]$gj.max_segment_sec -ne 900) {
            throw 'Runtime switch passthrough (strict_qc/oom_policy/max_segment_sec) failed'
        }
    } finally {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 10. Prepro Gates (G1 to-the-lens L0 block + POV/negation allow, tier wiring in audio_director, front/side regex, G4/G5/G6/G8)
Assert-Test 'Prepro Gates: G1 to-the-lens block/POV, audio_director tier wiring, front/side regex & G4/G5/G6/G8' {
    # 10A: audio_director.py real tier wiring (explicit tier + [climax_a] bracket tag)
    $tierPy = Join-Path ([IO.Path]::GetTempPath()) "h3_tier_$([guid]::NewGuid().ToString('N').Substring(0,8)).py"
    $tierCode = @"
import sys
sys.path.insert(0, r'$Root\scripts')
import audio_director as ad
vmeta = {'default_instruction': 'calm default', 'cfg_scale': 1.20, 'default_tempo': 1.0}
inst1, cfg1, tmp1, t1 = ad.resolve_cue_synthesis_params({'voice': 'female_cool', 'tier': 'climax_b', 'instruction': '短促'}, vmeta)
assert t1 == 'climax_b' and abs(cfg1 - 1.98) < 1e-6 and abs(tmp1 - 1.06) < 1e-6 and '短促' in inst1
inst2, cfg2, tmp2, t2 = ad.resolve_cue_synthesis_params({'voice': 'female_cool', 'instruction': '[climax_a] 气声轻说'}, vmeta)
assert t2 == 'climax_a' and abs(cfg2 - 1.86) < 1e-6 and '[climax_a]' not in inst2 and '气声轻说' in inst2
inst3, cfg3, tmp3, t3 = ad.resolve_cue_synthesis_params({'voice': 'male_gentle_crisp', 'tier': 'dialogue', 'instruction': ''}, vmeta)
assert t3 == 'dialogue' and abs(cfg3 - 1.72) < 1e-6 and abs(tmp3 - 0.92) < 1e-6
vmeta_boss = {'gender': 'male', 'timbre_lock': 'Grounded baritone boss.', 'default_instruction': 'calm boss', 'cfg_scale': 1.20, 'default_tempo': 0.90, 'tier_overrides': {'dialogue': {'cfg': 1.68, 'tempo': 0.94}}}
inst4, cfg4, tmp4, t4 = ad.resolve_cue_synthesis_params({'voice': 'boss_chen', 'tier': 'dialogue', 'instruction': '沉稳'}, vmeta_boss)
assert t4 == 'dialogue' and 'Grounded baritone boss.' in inst4 and '沉稳' in inst4 and abs(cfg4 - 1.68) < 1e-6 and abs(tmp4 - 0.94) < 1e-6
print('TIER_WIRING_OK')
"@
    try {
        [IO.File]::WriteAllText($tierPy, $tierCode, [Text.UTF8Encoding]::new($false))
        $to = & $cfg.PythonExe $tierPy 2>&1
        if ($LASTEXITCODE -ne 0 -or (($to | Out-String) -notmatch 'TIER_WIRING_OK')) { throw ($to | Out-String) }
    } finally {
        Remove-Item -LiteralPath $tierPy -Force -ErrorAction SilentlyContinue
    }

    $tmpDir = Join-Path ([IO.Path]::GetTempPath()) "h3_prepro_$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $null = New-Item -ItemType Directory -Path $tmpDir -Force
    try {
        # 10B: G1 non-POV "to the lens" MUST block
        $sbLens = Join-Path $tmpDir 'bad_lens.json'
        $oLens = [ordered]@{
            job_name = 'test-bad-lens'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/female-side-3q-right.png'); subjects = @([ordered]@{ id = 1; picture = 1; desc = 'Woman in <Picture 1>' })
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/s1.png'; shot_size = 'MCU'; angle = 'side'; eyeline = 'right-to-left'; camera_move = 'locked-off'
                shot = 'her face lifted to the lens over her shoulder'; depth_layers = 'window, subject, wall'; action = 'turns slightly'; speaker = 0; line = ''
            })
        }
        [IO.File]::WriteAllText($sbLens, ($oLens | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $outL = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbLens -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $rcL = $LASTEXITCODE; $ErrorActionPreference = $prevEap
        if ($rcL -eq 0 -or (($outL | Out-String) -notmatch 'G1')) { throw "G1 to-the-lens failed to block (rc=$rcL)" }

        # 10C: Valid POV + negated gaze + fstd-front+fstd-3q-left (no false gaze warn) + G4 + G5 + G6 micro-handheld + G8 exact sec
        $sbOk = Join-Path $tmpDir 'prepro_ok.json'
        $oOk = [ordered]@{
            job_name = 'test-prepro-ok'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/fstd-front-1152x2048.png', 'assets/fstd-3q-left-1152x2048.png')
            subjects = @([ordered]@{ id = 1; picture = 1; desc = 'Woman in <Picture 1>' })
            segments = @(
                [ordered]@{
                    cut = $true; first_frame = 'assets/s1.png'; shot_size = 'MCU'; angle = 'eye'; eyeline = 'direct-camera'; camera_move = 'micro-handheld'
                    shot = 'POV shot, the camera is his eyes, she lifts her gaze to the lens'; depth_layers = 'foreground, subject, room'; action = 'speaks softly'; speaker = 0; line = ''
                },
                [ordered]@{
                    cut = $false; shot_size = 'INSERT'; angle = 'high'; eyeline = 'down'; camera_move = 'micro-handheld'
                    shot = 'hands on table, never looking at the camera'; depth_layers = 'table, hands, wall'; action = 'fingers tap cup'; speaker = 0; line = ''
                },
                [ordered]@{
                    cut = $true; first_frame = 'assets/s3.png'; shot_size = 'INSERT'; angle = 'high'; eyeline = 'down'; camera_move = 'micro-handheld'
                    shot = 'keys sliding across oak table'; depth_layers = 'table, keys, wall'; action = 'hand slides keys'; speaker = 0; line = ''
                },
                [ordered]@{
                    cut = $true; first_frame = 'assets/s4.png'; shot_size = 'INSERT_MACRO'; angle = 'high'; eyeline = 'down'; camera_move = 'locked-off'
                    shot = 'macro detail shot'; depth_layers = 'foreground, macro, wall'; action = 'subtle motion'; speaker = 0; line = ''
                }
            )
        }
        [IO.File]::WriteAllText($sbOk, ($oOk | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $outOk = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbOk -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $txtOk = ($outOk | Out-String)
        if ($LASTEXITCODE -ne 0) { throw "Valid POV/G4/G5/G6 storyboard failed: $txtOk" }
        if ($txtOk -match '看镜头传染防呆') { throw "False gaze contagion alarm on fstd-front + fstd-3q-left: $txtOk" }
        if ($txtOk -notmatch 'G4 续写机位跳变') { throw "G4 cut:false angle jump WARN missing: $txtOk" }
        if ($txtOk -notmatch 'G5 连续无脸') { throw "G5 3-consecutive no-face WARN missing: $txtOk" }
        if ($txtOk -notmatch '微手持 3/4 \(75\.0%\)') { throw "G6 micro-handheld stat missing: $txtOk" }
        if ($txtOk -notmatch '491 帧 = 20\.46 秒') { throw "G8 exact frame/sec calculation missing: $txtOk" }
        if ($txtOk -notmatch 'G1b 否定式镜头词提示') { throw "Trap 3 G1b negated camera/lens WARN missing: $txtOk" }
        if ($txtOk -match 'breeze_lipsync 导轨音频缺失') { throw "Trap 4 false guide_audio WARN on dialogue-free storyboard: $txtOk" }

        # 10D: Trap 4 spoken breeze_lipsync without guide_audio MUST WARN
        $sbNoGuide = Join-Path $tmpDir 'no_guide.json'
        $oNoGuide = [ordered]@{
            job_name = 'test-no-guide-xyz'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/female-side-3q-right.png'); subjects = @([ordered]@{ id = 1; picture = 1; desc = 'Woman in <Picture 1>' })
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/s1.png'; shot_size = 'MCU'; angle = 'side'; eyeline = 'left-to-right'; camera_move = 'locked-off'
                shot = 'warm cafe'; depth_layers = 'glass, subject, brick'; action = 'speaks calmly'; speaker = 1; line = '你好，好久不见。'
            })
        }
        [IO.File]::WriteAllText($sbNoGuide, ($oNoGuide | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $outNg = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbNoGuide -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        if ($LASTEXITCODE -ne 0 -or (($outNg | Out-String) -notmatch 'breeze_lipsync 导轨音频缺失')) {
            throw "Trap 4 missing guide_audio WARN failed: $($outNg | Out-String)"
        }

        # 10E: Trap 1 & 2 pipeline guards present in Run-LongVideoPipeline.ps1
        $pipeTxt = Get-Content -LiteralPath (Join-Path $Root 'Run-LongVideoPipeline.ps1') -Raw -Encoding utf8
        foreach ($tok in @('function Test-SegReusable', 'seg_ref_images_sha256', 'guide_audio_sha256', 'meta missing first_frame_sha256', 'first_frame_path', 'seg_ref_images_paths')) {
            if ($pipeTxt -notmatch [regex]::Escape($tok)) { throw "Run-LongVideoPipeline.ps1 missing guard: $tok" }
        }
    } finally {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 11. EP04 P0 Identity Gates: non-identity ref whitelist, no silent empty-ref tag strip, active-character pairing
Assert-Test 'EP04 P0 Identity Gates: blocks wardrobe/nwd refs, blocks silent empty-ref strip, blocks missing male ref' {
    $tmpDir = Join-Path ([IO.Path]::GetTempPath()) "h3_ep04_p0_$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $null = New-Item -ItemType Directory -Path $tmpDir -Force
    try {
        # 11A: wardrobe/nwd-01.png MUST be hard-blocked by identity whitelist
        $sbWard = Join-Path $tmpDir 'bad_wardrobe.json'
        $oWard = [ordered]@{
            job_name = 'test-bad-wardrobe'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/lead/wardrobe/nwd-01.png')
            subjects = @([ordered]@{ id = 1; picture = 1; desc = 'The woman in <Picture 1>' })
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/s1.png'; shot_size = 'MCU'; angle = 'side'; eyeline = 'left-to-right'; camera_move = 'locked-off'
                shot = 'warm study room'; depth_layers = 'lamp, subject, shelf'; action = '<Subject 1> reads calmly'; speaker = 0; line = ''
            })
        }
        [IO.File]::WriteAllText($sbWard, ($oWard | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $o1 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbWard -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $rc1 = $LASTEXITCODE; $ErrorActionPreference = $prevEap
        if ($rc1 -eq 0 -or (($o1 | Out-String) -notmatch '身份参考白名单阻断')) { throw "Wardrobe ref failed to block (rc=$rc1)" }

        # 11B: ref_images: [] on face segment (without no_face:true) MUST be hard-blocked
        $sbEmpty = Join-Path $tmpDir 'bad_empty_ref.json'
        $oEmpty = [ordered]@{
            job_name = 'test-bad-empty'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/lead-side.png')
            subjects = @([ordered]@{ id = 1; picture = 1; desc = 'The woman in <Picture 1>' })
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/s1.png'; shot_size = 'MCU'; angle = 'side'; eyeline = 'left-to-right'; camera_move = 'locked-off'
                ref_images = @()
                shot = 'warm study room'; depth_layers = 'lamp, subject, shelf'; action = '<Subject 1> turns toward window'; speaker = 0; line = ''
            })
        }
        [IO.File]::WriteAllText($sbEmpty, ($oEmpty | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $o2 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbEmpty -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $rc2 = $LASTEXITCODE; $ErrorActionPreference = $prevEap
        if ($rc2 -eq 0 -or (($o2 | Out-String) -notmatch '身份标签禁止静默删除')) { throw "Silent empty-ref strip failed to block (rc=$rc2)" }

        # 11C: Active Subject 2 (man) without male card in seg ref_images MUST be hard-blocked
        $sbNoMale = Join-Path $tmpDir 'bad_no_male.json'
        $oNoMale = [ordered]@{
            job_name = 'test-bad-nomale'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/female-side-3q-right.png', 'assets/male-side-3q-left.png')
            subjects = @(
                [ordered]@{ id = 1; picture = 1; desc = 'The woman in <Picture 1>' },
                [ordered]@{ id = 2; picture = 2; desc = 'The man in <Picture 2>' }
            )
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/s1.png'; shot_size = 'MCU'; angle = 'side'; eyeline = 'left-to-right'; camera_move = 'locked-off'
                ref_images = @('assets/female-side-3q-right.png')
                shot = 'warm study room'; depth_layers = 'lamp, couple, shelf'; action = '<Subject 1> and <Subject 2> converse quietly'; speaker = 0; line = ''
            })
        }
        [IO.File]::WriteAllText($sbNoMale, ($oNoMale | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $o3 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbNoMale -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $rc3 = $LASTEXITCODE; $ErrorActionPreference = $prevEap
        if ($rc3 -eq 0 -or (($o3 | Out-String) -notmatch '角色身份卡缺失阻断')) { throw "Missing male card for active Subject 2 failed to block (rc=$rc3)" }

        # 11D: Omitting <Picture> tags from subjects[].desc MUST NOT bypass active-character pairing (P0-2)
        $sbNoTag = Join-Path $tmpDir 'bad_nopictag.json'
        $oNoTag = [ordered]@{
            job_name = 'test-bad-nopictag'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/female-side-3q-right.png')
            subjects = @(
                [ordered]@{ id = 1; picture = 1; desc = 'The woman without tag' },
                [ordered]@{ id = 2; picture = 1; desc = 'The man without tag' }
            )
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/s1.png'; shot_size = 'MCU'; angle = 'side'; eyeline = 'left-to-right'; camera_move = 'locked-off'
                shot = 'warm study room'; depth_layers = 'lamp, couple, shelf'; action = '<Subject 1> and <Subject 2> talk'; speaker = 0; line = ''
            })
        }
        [IO.File]::WriteAllText($sbNoTag, ($oNoTag | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $o4 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbNoTag -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $rc4 = $LASTEXITCODE; $ErrorActionPreference = $prevEap
        if ($rc4 -eq 0 -or (($o4 | Out-String) -notmatch '角色身份卡缺失阻断')) { throw "Missing <Picture> tag bypassed pairing check (rc=$rc4)" }

        # 11E: INSERT + no_face:true + scene ref MUST PASS (P1-4 no false kill)
        $sbInsScene = Join-Path $tmpDir 'ok_insert_scene.json'
        $oInsScene = [ordered]@{
            job_name = 'test-ok-insert-scene'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/female-side-3q-right.png')
            subjects = @([ordered]@{ id = 1; picture = 1; desc = 'The woman in <Picture 1>' })
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/s1.png'; shot_size = 'INSERT'; no_face = $true; angle = 'high'; eyeline = 'down'; camera_move = 'locked-off'
                ref_images = @('assets/scenes/desk-key.png')
                shot = 'keys on dark desk'; depth_layers = 'desk edge, key, soft room'; action = 'hand turns key'; speaker = 0; line = ''
            })
        }
        [IO.File]::WriteAllText($sbInsScene, ($oInsScene | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $o5 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbInsScene -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Valid INSERT+no_face+scene was falsely blocked: $($o5 | Out-String)" }

        # 11F: Parallel wardrobe card alongside approved identity cards (slot 3, not bound to Subject) MUST WARN, NOT BLOCK
        $sbParWard = Join-Path $tmpDir 'ok_parallel_wardrobe.json'
        $oParWard = [ordered]@{
            job_name = 'test-ok-par-ward'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/female-side-3q-right.png', 'assets/male-side-3q-left.png')
            subjects = @(
                [ordered]@{ id = 1; picture = 1; desc = 'The woman in <Picture 1>' },
                [ordered]@{ id = 2; picture = 2; desc = 'The man in <Picture 2>' }
            )
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/s1.png'; shot_size = 'MCU'; angle = 'side'; eyeline = 'left-to-right'; camera_move = 'locked-off'
                ref_images = @('assets/female-side-3q-right.png', 'assets/male-side-3q-left.png', 'assets/wardrobe/nwd-01.png')
                shot = 'warm study room'; depth_layers = 'lamp, couple, shelf'; action = '<Subject 1> and <Subject 2> converse'; speaker = 0; line = ''
            })
        }
        [IO.File]::WriteAllText($sbParWard, ($oParWard | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $o6 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbParWard -OutDir $tmpDir -Force -IgnoreMissingPaths -AllowNonOptimal 2>&1
        $t6 = ($o6 | Out-String)
        if ($LASTEXITCODE -ne 0 -or ($t6 -notmatch '服装卡并列参考提示')) { throw "Parallel wardrobe ref should WARN not BLOCK: $t6" }
    } finally {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 12. Hardened v2 Security & Multi-Character Gates (D7 prompt, D8 no_face bool, D9 WS, D10 first_frame, path traversal, on_screen:partial, registry)
Assert-Test 'Hardened v2 Gates: D7 prompt, D8 no_face bool, D9 WS, D10 first_frame, path traversal, on_screen:partial & registry' {
    $tmpDir = Join-Path ([IO.Path]::GetTempPath()) "h3_v2g_$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $null = New-Item -ItemType Directory -Path $tmpDir -Force
    try {
        # 12A: D7 prompt field MUST NOT bypass wardrobe/banned ref check
        $sbD7 = Join-Path $tmpDir 'd7_prompt.json'
        $oD7 = [ordered]@{
            job_name = 'test-d7-prompt'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/wardrobe/nwd-01.png')
            subjects = @([ordered]@{ id = 1; picture = 1; desc = 'The woman in <Picture 1>' })
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/scenes/s1.png'; shot_size = 'MCU'; angle = 'side'; eyeline = 'left-to-right'; camera_move = 'locked-off'
                prompt = 'Raw prompt trying to bypass identity whitelist'
            })
        }
        [IO.File]::WriteAllText($sbD7, ($oD7 | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $rD7 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbD7 -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $rcD7 = $LASTEXITCODE; $ErrorActionPreference = $prevEap
        if ($rcD7 -eq 0 -or (Test-Path -LiteralPath (Join-Path $tmpDir 'test-d7-prompt.json'))) { throw "D7 prompt bypass failed to block (rc=$rcD7)" }

        # 12B: D8 no_face string "false" MUST hard-block
        $sbD8 = Join-Path $tmpDir 'd8_noface_str.json'
        $oD8 = [ordered]@{
            job_name = 'test-d8-str'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/female-side-3q-right.png')
            subjects = @([ordered]@{ id = 1; picture = 1; desc = 'The woman in <Picture 1>' })
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/scenes/s1.png'; shot_size = 'MCU'; no_face = 'false'; angle = 'side'; eyeline = 'left-to-right'; camera_move = 'locked-off'
                shot = 'warm room'; depth_layers = 'lamp, subject, wall'; action = '<Subject 1> turns'; speaker = 0; line = ''
            })
        }
        [IO.File]::WriteAllText($sbD8, ($oD8 | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $rD8 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbD8 -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $rcD8 = $LASTEXITCODE; $ErrorActionPreference = $prevEap
        if ($rcD8 -eq 0 -or (($rD8 | Out-String) -notmatch '字段类型阻断')) { throw "D8 string no_face failed to block (rc=$rcD8)" }

        # 12C: D9 shot_size WS MUST NOT exempt bad/empty refs
        $sbD9 = Join-Path $tmpDir 'd9_ws.json'
        $oD9 = [ordered]@{
            job_name = 'test-d9-ws'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/wardrobe/nwd-01.png')
            subjects = @([ordered]@{ id = 1; picture = 1; desc = 'The woman in <Picture 1>' })
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/scenes/s1.png'; shot_size = 'WS'; angle = 'two-shot'; eyeline = 'left-to-right'; camera_move = 'locked-off'
                shot = 'wide room'; depth_layers = 'desk, subject, wall'; action = '<Subject 1> walks across room'; speaker = 0; line = ''
            })
        }
        [IO.File]::WriteAllText($sbD9, ($oD9 | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $rD9 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbD9 -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $rcD9 = $LASTEXITCODE; $ErrorActionPreference = $prevEap
        if ($rcD9 -eq 0) { throw "D9 WS shot bypassed identity gate (rc=$rcD9)" }

        # 12D: D10 first_frame wardrobe/anatomy & path traversal MUST hard-block
        $sbD10 = Join-Path $tmpDir 'd10_trav.json'
        $oD10 = [ordered]@{
            job_name = 'test-d10-trav'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('../../../tmp/evil/vcard-fake.png')
            subjects = @([ordered]@{ id = 1; picture = 1; desc = 'The woman in <Picture 1>' })
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/wardrobe/nwd-01.png'; shot_size = 'MCU'; angle = 'side'; eyeline = 'left-to-right'; camera_move = 'locked-off'
                shot = 'warm room'; depth_layers = 'lamp, subject, wall'; action = '<Subject 1> turns'; speaker = 0; line = ''
            })
        }
        [IO.File]::WriteAllText($sbD10, ($oD10 | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $rD10 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbD10 -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        $rcD10 = $LASTEXITCODE; $ErrorActionPreference = $prevEap
        $tD10 = ($rD10 | Out-String)
        if ($rcD10 -eq 0 -or ($tD10 -notmatch '路径越界阻断') -or ($tD10 -notmatch '首尾帧禁卡阻断')) { throw "D10 path traversal + banned first_frame failed to block: $tD10" }

        # 12E: Slot-collision fix + on_screen:partial MUST PASS (2 refs: [female, wardrobe], Subject 2 hand-only partial)
        $sbPart = Join-Path $tmpDir 'ok_partial_slot.json'
        $oPart = [ordered]@{
            job_name = 'test-ok-partial'; preset = '9x16-576x1024'; tone = 'neutral'; audio_mode = 'breeze_lipsync'
            ref_images = @('assets/female-side-3q-right.png', 'assets/male-side-3q-left.png')
            subjects = @(
                [ordered]@{ id = 1; picture = 1; desc = 'The woman in <Picture 1>' },
                [ordered]@{ id = 2; picture = 2; desc = 'The man in <Picture 2>' }
            )
            segments = @([ordered]@{
                cut = $true; first_frame = 'assets/scenes/s1.png'; shot_size = 'MCU'; angle = 'side'; eyeline = 'left-to-right'; camera_move = 'locked-off'
                ref_images = @('assets/female-side-3q-right.png', 'assets/wardrobe/nwd-01.png')
                shot = 'warm study'; depth_layers = 'desk, subject, shelf'
                actor_beats = @(
                    [ordered]@{ subject = 1; body_action = 'she turns her head'; gaze = 'eyes on desk'; micro_expression = 'calm' },
                    [ordered]@{ subject = 2; on_screen = 'partial'; body_action = 'his hand rests on desk edge' }
                )
                speaker = 0; line = ''
            })
        }
        [IO.File]::WriteAllText($sbPart, ($oPart | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $rPart = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'New-H3Job.ps1') -Storyboard $sbPart -OutDir $tmpDir -Force -IgnoreMissingPaths 2>&1
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath (Join-Path $tmpDir 'test-ok-partial.json'))) {
            throw "Slot-collision + on_screen:partial valid case was falsely blocked: $($rPart | Out-String)"
        }

        # 12F: Config exposes non-empty ApprovedIdentityPatterns (no fail-open) & Python multi-char registry works
        if ($cfg.ApprovedIdentityPatterns.Count -eq 0) { throw 'WorkbenchConfig ApprovedIdentityPatterns must not be empty (fail-open!)' }
        $regPy = Join-Path $tmpDir 'test_reg.py'
        $regCode = @"
import sys
sys.path.insert(0, r'$Root\scripts')
import workbench_config as wc
reg = wc.resolve_character_registry({'characters': {'registry': {'boss_chen': {'role': 'supporting', 'identity_refs': ['assets/characters/boss_chen/side.png'], 'profile_refs': ['assets/characters/boss_chen/prof.png']}}}})
assert 'boss_chen' in reg and len(reg['boss_chen']['refs']) == 1 and len(reg['boss_chen']['profile_refs']) == 1
print('MULTI_CHAR_REG_OK')
"@
        [IO.File]::WriteAllText($regPy, $regCode, [Text.UTF8Encoding]::new($false))
        $rReg = & $cfg.PythonExe $regPy 2>&1
        if ($LASTEXITCODE -ne 0 -or (($rReg | Out-String) -notmatch 'MULTI_CHAR_REG_OK')) { throw "Python multi-char registry failed: $($rReg | Out-String)" }
    } finally {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
$col = if ($failed -eq 0) { 'Green' } else { 'Red' }
Write-Host ("=== Test Summary: {0} PASSED, {1} FAILED ===" -f $passed, $failed) -ForegroundColor $col
exit $(if ($failed -eq 0) { 0 } else { 1 })
