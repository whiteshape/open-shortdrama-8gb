# Open-ShortDrama-8GB

[English](README.md) | [简体中文](README_CN.md) | [Setup & Models Guide](docs/SETUP-AND-MODELS.md) | [Benchmarks & Playbook](docs/BENCHMARKS-AND-OPTIMIZATIONS.md)

**An industrial-grade local AI short-drama & video production workbench (9:16 vertical & 16:9 horizontal) engineered for consumer 8 GB VRAM GPUs — battle-tested on an RTX 4060 Laptop 8 GB.**

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![OS: Windows 10/11](https://img.shields.io/badge/OS-Windows%2010%2F11%20PowerShell-informational.svg)](docs/SETUP-AND-MODELS.md)
[![VRAM: 8 GB](https://img.shields.io/badge/VRAM-8GB%20RTX%204060%20Verified-blue.svg)](#before-vs-after-optimization-benchmarks)
[![Aspect: 9:16 & 16:9](https://img.shields.io/badge/Aspect-9%3A16%20%26%2016%3A9%20Symmetrical-teal.svg)](#8-gb-vram-presets--safe-frame-ceilings)
[![Tests: 12/12 Zero-GPU](https://img.shields.io/badge/Tests-12%2F12%20Zero--GPU%20PASS-brightgreen.svg)](#3-minute-quickstart-windows-1011)

---

## Why This Exists

Most open-source AI video repos stop at **"how to run a single 5-second silent clip without OOM."** Turning a consumer **8 GB laptop GPU** into a **repeatable multi-shot short-drama studio** fails on seven deeper production bottlenecks:

1. **8 GB VRAM Token Cliff (`145,000` dense tokens)** — crossing it silently triggers Windows WDDM shared-memory thrashing (4 min → 54 min).
2. **Slow Baseline Throughput** — default unoptimized pipelines take `~270 s` per keyframe and `460–500 s` per 5 s clip.
3. **Continuation Seam Jumps & Black-Screen Intermediates** — multi-segment extensions suffer exposure/color shifts (`ΔY` / `ΔR-B`), while `CRF 0` (`High 4:4:4`) intermediates play as black screens in Windows/QuickTime.
4. **Face Drift, Role Swaps, Camera-Stare Contagion & Bad Geometry** — feeding frontal cards into side shots forces characters to stare at the camera; unguarded references allow wrong-character or unapproved cards to slip into GPU renders; standing two-shots elongate necks or break height ratios.
5. **Lip-Sync & Voice Cutoffs** — aggressive silence trimming chops sentence endings; `Air` EQ and `rubberband` add hiss and phase echo; missing `guide_audio` silently disables waveform lip-sync.
6. **1080p Flicker & Plastic Skin** — naive upscalers and heavy `FaceDetailer` smear 35mm skin pores; FFmpeg `vidstab` introduces macroblocks and 10× jitter on moving AI shots.
7. **Unverified Multi-Shot Assembly & Cross-AI Chaos** — human producers, Scriptwriter AIs, and Director/Execution AIs lack compile-time contracts (`New-H3Job.ps1 -ListGates`), idempotent `-Resume`, and delivery frame reconciliation (`New-DeliveryManifest.ps1`).

**Open-ShortDrama-8GB** solves all seven in a modular, zero-hardcode, extensible multi-character local workbench.

---

## Local 8 GB Cost vs. Cloud Video APIs (1-Minute 1080p Short Drama)

| Production Path | Ideal 1-Pass Cost (12 × 5 s) | Realistic Cost (3–4× Retakes) | Key Tradeoff |
|---|---:|---:|---|
| **Open-ShortDrama-8GB (Local RTX 4060 8 GB)** | ~0.25 kWh (**~\$0.03**) | ~0.6 kWh (**~\$0.07**, ~2–3 h GPU) | **Zero censorship**, zero watermarks, full control of anchors/weights/audio, idempotent `-Resume` |
| **Cloud Video APIs (Hailuo / Kling / Runway)** | ~\$3.00–\$18.00 / min | **~\$12–\$60+ / min** (retakes billed per sec; excludes TTS & keyframe gen) | Platform moderation blocks, opaque face/lip-sync control |

---

## Before vs. After Optimization Benchmarks (RTX 4060 8 GB)

All numbers below were measured directly on an **RTX 4060 Laptop 8 GB (`8,188 MiB` VRAM)**:

| Stage | Before Optimization | After Optimization | Real Gain | Key Tuning |
|---|---:|---:|---|---|
| **Keyframe Gen (`:8189`, 1536, 28 steps)** | `270.3 s` (`7.15 s/it`) | **`184.4 s`** (`4.61 s/it`) | **−31.8%** | `--use-sage-attention --fast fp16_accumulation cublas_ops --fast-disk --reserve-vram 0.50` |
| **Keyframe Gen (`:8189`, 1024, `-Aspect`)** | `270.3 s` (4:3 + manual crop) | **`75.7 s`** (`1.72 s/it`) | **3.57× faster** | `Render-RefImage.ps1 -Aspect 9:16/16:9` auto-crops `refs[0]` → native `768×1376` / `1376×768` |
| **Video Render (`:8190`, 124f = 5.17 s)** | `460–500 s` (`672×1184`, 3 ref, `int8`) | **`213.8 s`** (`+45.3 s` 1080p upscale) | **2.15×–2.34× faster** | `576×1024` + `w4a8_mixed` + `SageAttention2` + `BlockSparseAttention (sol-attn, start=0.20)` + `≤2` isolated refs |
| **Variable-Length Short Beat (`73f = 3.04 s`)** | Blocked by fixed-length stitcher | **`126.5 s`** (`+27 s` upscale) | **~2.6 min/seg** | Per-segment `length` mixing (`73f+124f = 192/192f`, `|A-V|=0.0ms`, `sharpN=195.8`) |
| **Native 10.83 s Single-Take (`260f`)** | `54+ min` (`576×1024 × 260f` WDDM) | **`9.64 min`** (`480×832 × 260f`) | **5.6× faster** | `120,120 < 145,000` tokens + `VAEDecodeTiled`, zero seams |
| **Desktop VRAM Headroom** | ~600–1,100 MiB occupied | **`+300 ~ 1,000 MiB` freed** | Prevents OOM/thrash | `Set-RenderMode.ps1 -On / -Off` cleanly pauses & restores background GPU apps |
| **Intermediate Video Playback** | `CRF 0` (4:4:4 black screen, 26 MB) | **`CRF 12` (`High/yuv420p`, ~1.8 MB)** | **14× smaller** | Visually lossless (`ΔY ≤ 0.1`), 100% playable in every player |

Full math derivations and **What NOT to Do** (rejected pitfalls like `QwenImage21Cache(cpu, int8)` and `vidstab`) are documented in [docs/BENCHMARKS-AND-OPTIMIZATIONS.md](docs/BENCHMARKS-AND-OPTIMIZATIONS.md).

---

## 8 GB VRAM Presets & Safe Frame Ceilings

Exact dense-token formula on MiniMax-H3's `17k + 5` frame grid (enforced as an **L0 compile-time hard block** at `145,000` tokens):

$$\text{Tokens} = \frac{W}{16} \times \frac{H}{16} \times \left(\frac{L - 5}{17} \times 5 + 2\right) \le 145{,}000$$

| Symmetrical Preset (9:16 ↔ 16:9) | Resolution | Default Length | Safe Max Length (`≤145k`) | Typical Total Time (Render + 1080p) | Best For |
|---|---|---:|---:|---:|---|
| **Fast Beat (Variable-Length)** | `576×1024` / `1024×576` | `73f` (`3.04 s`) | **`209f` (`8.71 s`)** | `~2.6 min` | Reaction shots, cutaways, fast shot-reverse-shot |
| **Mainline Cinema (Default)** | `9x16-576x1024` / `16x9-1024x576` | `124f` (`5.17 s`) | **`209f` (`142.8k`)** | **`~4.3 min`** | Daily dialogue, MCU face-lock, one-take stitching |
| **Extended Single-Take** | `9x16-480x832` / `16x9-832x480` | `260f` (`10.83 s`) | **`311f` (`143.5k`)** | `~9.6 min` | Continuous 10.8 s action or monologue with 0 seams |
| **Wide / Heavy Detail** | `9x16-672x1184` / `16x9-1280x704` | `124f` (`5.17 s`) | **`141f` (`130.5k`)** | `~6.5–7.8 min` | Large architectural scenes or wide two-shots |
| **2× Slow-Motion Post** | Any MP4 + `Interpolate-Video.ps1` | `RIFE v4.26` | — | `+30 s` | Emotional slow-mo (`124f → 247f / 10.29 s`) |

---

## 1-Minute Architecture Overview

```text
[Human Producer / Scriptwriter AI]
        │  New-Storyboard.ps1 → JSON Storyboard (9:16 or 16:9, actor_beats, dialogue_cues)
        ▼
[New-H3Job.ps1 (-PrintOptimal / -ListGates / -VerifyFirstFrames)]
        │  3–5 s CPU L0/L1 compiler gates (zero-bypass, fail-closed):
        │  • Canonical real-path resolution + explicit characters.registry file allowlist
        │  • Role-to-card family binding, X1/X2/X5 fail-closed checks, on_screen:partial|absent
        │  • Aspect >8% & Token >145k hard blocks + G1 anti-camera-stare + R20 dialogue match
        │  • Standing couple pixel geometry & CloseUpMode (-CloseUpMode) ArcFace gate
        │  • Per-segment ref_images isolation + automatic <Picture N> remapping
        ▼
[Render-RefImage.ps1 (Image :8189)]           ← Qwen-Image 2.1 (-Aspect 9:16/16:9, ~76 s/img)
                                                Self-managed atomic GPU lock + Verify-FirstFrameIdentity.ps1
        │
        ▼
[Mix-DialogueAudio.ps1 -PrepGuidesDir]        ← Local Breeze-TTS-2 Q8_0 (4-tier emotion & config-driven
                                                multi-voice timbre_lock) → natural-tail guide WAVs
        │
        ▼
[Run-LongVideoPipeline.ps1 (Video :8190)]     ← MiniMax-H3 8B (w4a8_mixed + SageAttention2 + sol-attn):
                                                • Per-segment isolated Ref2VA + auto-bound guide_audio
                                                • cut:false 5-frame extension + last_frame bridge
                                                • Strict idempotent -Resume (hashes prompt/frames/refs/audio)
                                                • Float32 boundary-locked YCrCb seam stabilization
                                                • 2xNomosUni 65/35 optical 1080p upscale (CRF 15)
                                                • Default-on strict_qc gate + full seg*.meta.json provenance
        │
        ▼
[Mix-DialogueAudio.ps1 -RunAudit]             ← Stream-copy (-c:v copy) mix + 7-gate Audit-Episode.ps1
  + [New-DeliveryManifest.ps1]                  + frame-level delivery reconciliation (delivery_sources)
```

---

## Key Engineering Highlights

- **Extensible Multi-Character Registry (`characters.registry`)**: Add Character #3, #4, or #N in `workbench.config.json` with zero code changes. Compiler whitelists, per-segment `<Picture N>` remapping, role-to-card family binding, ONNX `Verify-FirstFrameIdentity.ps1` (`-Char id=path1;path2`), and `voices.json` multi-voice `timbre_lock` all scale automatically.
- **Zero-Bypass Compile-Time Identity & Security Gates (`New-H3Job.ps1 -ListGates`)**: Resolves every asset path to its canonical real path under the repo root (blocking `../`, `//`, `./`, and path traversal), enforces an explicit registered file allowlist (blocking renamed fakes), binds each active subject to its matching character family, blocks raw `prompt` / non-bool `no_face` / `WS` / `first_frame` / `X1`–`X5` bypasses, and cleanly supports `on_screen: "partial"` for hand/back-only shots.
- **Yaw-Guarded First-Frame Identity & Couple Geometry Gates**: `Verify-FirstFrameIdentity.ps1` runs CPU ONNX `buffalo_l` (`ArcFace >= 0.62`, `<80 px` unmeasurable block, 5-point landmark yaw guard so `-SideProfile` only relaxes on true side profiles, plus `chin_y > 65%` framing warning); `Verify-CoupleGeometry.ps1` checks standing height delta, adaptive YCrCb neck ratio (dark & light collars), and switches automatically to `-CloseUpMode` on `CU`/`ECU` two-shots.
- **True Zero-Cut One-Take + `last_frame` Bridging**: Chains 5-frame continuation (`cut: false`) with `MiniMaxH3AddGuide(frame_idx = -1)` and **Float32 Boundary-Locked YCrCb Seam Stabilization** (`|ΔY| < 2.0`, `|ΔR-B| < 2.0`).
- **Breeze-TTS-2 `Q8_0` 4-Tier Emotion & Natural-Tail Lip-Sync**: `dialogue_cues[].tier` (`calm` / `dialogue` / `climax_a` / `climax_b`) + `voices.json` per-voice `timbre_lock` / `tier_overrides` + numpy tail protection (`45 ms` onset + `240 ms` release tail + `95 ms` cosine fade) drive MiniMax-H3's native audio waveform lip-sync, followed by `-c:v copy` broadcast mixing (`synthetic_room` / `smart_bed`).
- **Provenance & Delivery Reconciliation (`New-DeliveryManifest.ps1`)**: Every segment records real `first_frame_path`, `last_frame_path`, `seg_ref_images_paths`, `guide_audio_path`, and SHA-256 hashes; `New-DeliveryManifest.ps1` verifies `ffprobe` frames against `delivery_sources` and overlap math (`(rawSum - actualFrames) % 5 == 0`) to eliminate silent assembly drift.
- **Drop-In AI Director Skill**: Ships `skills/ai-short-drama-director/SKILL.md` (v4.1, 9:16 & 16:9) with L0–L3 rule arbitration and P0/P1/P2 multi-agent review protocol.

---

## Real 8 GB Quality Scorecard (RTX 4060 Laptop 8 GB)

| Benchmark Scenario | Specs & Runtime | Measured Quality Metrics |
|---|---|---|
| **Indoor Multi-Shot Drama (40.7 s, 8 shots)** | `576×1024 × 124f` → `1080p` (`cinema`) | `977/977f`, `|A-V| 0.67 ms`, `sharpN 176.5`, `6Hz 1.16%`, 3/3 seams `|ΔY|<0.9 & |ΔRB|<0.8`, `SNR +54.7 dB` |
| **Variable-Length Mix (`73f + 124f`, 8.0 s)** | `576×1024` (`w4a8 + sol-attn`, `126.5 s + 213.8 s`) | `192/192f`, `|A-V| 0.0 ms`, `sharpN 195.8`, seam `|ΔY| 0.10 / |ΔRB| 0.10`, 6/6 Audit PASS |
| **Outdoor Walk One-Take (10.13 s, 0 cuts)** | 2 segs `MCU` + `35°` pan to clean sky `last_frame` | `243/243f`, `|A-V| 0.0 ms`, `6Hz 0.29%`, dynamic ArcFace `0.6814` (max `0.7104`), `smart_bed SNR +22.4 dB` |
| **Rain Neon City Reflections (5.17 s)** | `576×1024 × 124f` → `1080p` | `sharpN 598.4`, `6Hz 0.65%`, wet reflections & clear umbrella rain physics |
| **Rooftop Gale & Sparks VFX (5.17 s)** | `576×1024 × 124f` → `1080p` | `sharpN 166.7`, `6Hz 1.24%`, Peak VRAM `7,470 MiB` |
| **Long Native Single-Take (10.83 s, 0 seams)** | `480×832 × 260f + VAEDecodeTiled` (`9.64 min`) | `260/260f`, `120k < 145k` tokens (**5.6× faster** than 576×260f), `|A-V| 0.67 ms` |

---

## 3-Minute Quickstart (Windows 10/11)

> Need model download folders, ComfyUI custom node setup (`ComfyUI-ClipProj` only!), or multi-character registration? See **[docs/SETUP-AND-MODELS.md](docs/SETUP-AND-MODELS.md)**.

### 1. Install Dependencies & Local Config
```powershell
python -m pip install -r requirements.txt
Copy-Item .\workbench.config.example.json .\workbench.config.json
# Edit workbench.config.json: set paths.comfy_runtime, paths.python_exe, models.*, and characters.registry
```
*(All paths also support `H3_*` environment variables. `workbench.config.json` is gitignored.)*

### 2. Run Environment Doctor & 12/12 Zero-GPU Test Suite
```powershell
powershell -NoProfile -File .\Check-Environment.ps1
powershell -NoProfile -File .\Test-Workbench.ps1
```

### 3. Inspect Optimal Defaults, Gates & Scaffold a Storyboard
```powershell
powershell -NoProfile -File .\New-H3Job.ps1 -PrintOptimal
powershell -NoProfile -File .\New-H3Job.ps1 -ListGates
powershell -NoProfile -File .\New-Storyboard.ps1 -Type daily -Aspect 9:16 -Shots 4 -Out .\storyboards\demo.json
# Dry-run an included example storyboard:
powershell -NoProfile -File .\New-H3Job.ps1 -Storyboard .\examples\storyboards\04-outdoor-walk-onetake.json -DryRun -IgnoreMissingPaths
```

### 4. Production Six-Step Flow
```powershell
# 0) Free desktop VRAM before heavy GPU runs (optional, restores cleanly with -Off)
.\Set-RenderMode.ps1 -On

# 1) Generate aspect-locked keyframes (~76 s/img @ 1024) & verify identity/geometry
.\Render-RefImage.ps1 -Spec .\specs\shot01.json -Aspect 9:16
.\Verify-FirstFrameIdentity.ps1 -Image .\assets\scenes\shot01.png
.\Verify-CoupleGeometry.ps1 -Image .\assets\scenes\shot01.png

# 2) Pre-synthesize natural-tail Breeze-TTS-2 guide WAVs (auto-bound during compile/render)
.\Mix-DialogueAudio.ps1 -Storyboard .\storyboards\ep01.json -PrepGuidesDir .\output\H3\jobs\ep01\guide-audios

# 3) Compile storyboard with full L0/L1 gates (add -VerifyFirstFrames for automatic ArcFace preflight)
.\New-H3Job.ps1 -Storyboard .\storyboards\ep01.json -Force

# 4) Render + YCrCb stabilize + 1080p optical upscale (idempotent -Resume + default strict_qc)
.\Run-LongVideoPipeline.ps1 -JobConfig .\jobs\ep01.json -Resume

# 5) Stream-copy broadcast dialogue mix + 7-gate audit + delivery manifest reconciliation
.\Mix-DialogueAudio.ps1 -Video .\output\H3\jobs\ep01\ep01-final-1080p.mp4 `
  -Storyboard .\storyboards\ep01.json -Out .\output\H3\jobs\ep01\ep01-master-1080p.mp4 `
  -AmbientMode smart_bed -AmbientDb -31 -RunAudit -Tone neutral `
  -Report .\output\H3\jobs\ep01\pipeline-report.json
.\New-DeliveryManifest.ps1 -DeliverVideo .\output\H3\jobs\ep01\ep01-master-1080p.mp4 -Storyboard .\storyboards\ep01.json

# 6) Tier-2 intermediate cleanup & restore desktop apps
.\Clean-JobIntermediates.ps1 -All -IncludeExtras -Apply
.\Set-RenderMode.ps1 -Off
```

---

## Repository Structure

```text
open-shortdrama-8gb/
├── README.md / README_CN.md            # Bilingual documentation (English & 简体中文)
├── requirements.txt                    # Exact CPU-safe Python dependencies (4 packages)
├── WorkbenchConfig.ps1                 # Single-source config, multi-char registry & UTF-8 JSON runner
├── workbench.config.example.json       # Copy to workbench.config.json (gitignored)
├── shared-models.example.yaml          # Optional ComfyUI shared-model-paths config
├── Check-Environment.ps1               # 1-command environment doctor
├── Test-Workbench.ps1                  # 12/12 zero-GPU automated regression & unit test suite
├── New-Storyboard.ps1                  # 9:16 & 16:9 storyboard scaffolder synced to optimal defaults
├── New-H3Job.ps1                       # Multilingual compiler, zero-bypass L0/L1 gates, -VerifyFirstFrames
├── Run-LongVideoPipeline.ps1           # End-to-end 8 GB render, FL2VA bridge, strict -Resume & 1080p
├── Mix-DialogueAudio.ps1               # Breeze-TTS-2 Q8_0 4-tier lip-sync, smart_bed & -RunAudit
├── Audit-Episode.ps1                   # 7-gate episode scorecard (A/V, sharpN, 6Hz, seams, SNR, ArcFace)
├── New-DeliveryManifest.ps1            # Frame-level provenance & delivery_sources reconciliation
├── Verify-FirstFrameIdentity.ps1       # Multi-character ONNX buffalo_l & yaw-guarded -SideProfile gate
├── Verify-CoupleGeometry.ps1           # Standing height, adaptive YCrCb neck & -CloseUpMode gate
├── Measure-FaceSimilarity.ps1          # Standalone ONNX buffalo_l ArcFace evaluator
├── Verify-MultiAngleLock.ps1           # N×N cross-angle character consistency matrix
├── QC-Segment.ps1                      # Resolution-normalized segment quality inspector
├── Interpolate-Video.ps1               # RIFE v4.26 / FILM 2× frame interpolation wrapper
├── Render-RefImage.ps1                 # ComfyUI keyframe generator (-Aspect 9:16/16:9 + auto GPU lock)
├── Set-RenderMode.ps1                  # Desktop GPU VRAM reclaimer (+300~1,000 MiB)
├── Clean-JobIntermediates.ps1          # Dry-run-first three-tier disk maintenance
├── Lock-Gpu.ps1                        # PID + heartbeat + token-verified atomic GPU lock
├── Start-ComfyH3.ps1                   # Config-driven ComfyUI video server launcher
├── scripts/                            # 9 modular Python DSP, CV, ONNX, audit & FFmpeg helpers
├── skills/ai-short-drama-director/     # Drop-in AI Agent Director Skill (v4.1, 9:16 & 16:9)
├── examples/storyboards/               # 4 clean SFW ready-to-compile storyboard templates
└── docs/                               # Setup & models guide, benchmarks, pacing & maintenance guides
```

## License

MIT — see [LICENSE](LICENSE). Model weights (MiniMax-H3, Qwen-Image, Breeze-TTS-2, InsightFace, NomosUni, RIFE) are NOT bundled and remain subject to their respective upstream licenses.
