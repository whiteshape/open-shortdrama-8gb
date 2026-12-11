# 8 GB VRAM Optimization & Benchmark Playbook (RTX 4060 8 GB Verified)

This document summarizes every verified speedup, VRAM optimization, exact token ceiling, and rejected pitfall discovered while building **Open-ShortDrama-8GB** on a consumer **RTX 4060 Laptop 8 GB (8,188 MiB VRAM)**.

---

## 1. Before vs. After Speed Benchmarks

| Pipeline Stage | Unoptimized Baseline | Optimized Production Stack | Speedup / Impact |
|---|---:|---:|---|
| **Keyframe Gen (`:8189`, 1536, 28 steps, 2 ref)** | `270.3 s` (`7.15 s/it`) | **`184.4 s`** (`4.61 s/it`) | **−31.8% faster** (`--use-sage-attention --fast fp16_accumulation cublas_ops --fast-disk --reserve-vram 0.50`) |
| **Keyframe Gen (`:8189`, 1024, `-Aspect 9:16/16:9`)** | `270.3 s` (4:3 + manual crop) | **`75.7 s`** (`1.72 s/it`) | **3.57× faster**, native `768×1376` / `1376×768` via auto-cropped `refs[0]` |
| **Video Render (`:8190`, 124f = 5.17 s)** | `460–500 s` (`672×1184`, 3 ref, `int8`) | **`213.8 s`** (`576×1024`, ≤2 ref, `w4a8_mixed + sol-attn`) | **2.15×–2.34× faster** (`+45.3 s` 1080p optical upscale → `~4.3 min` total/seg) |
| **Variable-Length Short Beat (`73f = 3.04 s`)** | Rejected by fixed-length stitcher | **`126.5 s`** (`+27 s` upscale) | **~2.6 min/seg**; mixes cleanly with `124f`/`175f` (`192/192f`, `|A-V|=0.0ms`, `sharpN=195.8`) |
| **Native 10.83 s Single-Take (`260f`, 0 seams)** | `54+ min` (`576×1024 × 260f` WDDM thrash) | **`9.64 min`** (`480×832 × 260f + VAEDecodeTiled`) | **5.6× faster** by staying under `145,000` dense tokens (`120,120 tok`) |
| **Desktop VRAM Headroom (`Set-RenderMode.ps1`)** | Desktop apps consume 600–1,100 MiB | **`+300 ~ 1,000 MiB` reclaimed** | Suspends wallpaper/overlay/remote-desktop helpers cleanly and restores on `-Off` |
| **Segment Intermediate Compatibility** | `CRF 0` (`High 4:4:4 Predictive` → black screen on Windows/QuickTime) | **`CRF 12` (`High / yuv420p`)** | Visually lossless (`ΔY ≤ 0.1`), 100% playable in all media players, ~14× smaller |

---

## 2. Exact 8 GB Token Cliff Formula & Safe Frame Ceilings

MiniMax-H3 requires segment lengths on the **`17k + 5`** grid (`5, 22, 39, 56, 73, 90, 107, 124, 141, 158, 175, 192, 209, 226, 243, 260, 311`). Crossing **`145,000` dense tokens** on 8 GB Windows GPUs triggers silent WDDM shared-memory swapping (6×–9× slowdown).

$$\text{Tokens} = \frac{W}{16} \times \frac{H}{16} \times \left(\frac{L - 5}{17} \times 5 + 2\right) \le 145{,}000$$

| Frames (`17k+5`) | Duration (24 fps) | `672×1184` | `576×1024` / `1024×576` | `480×832` / `832×480` |
|---:|---:|---:|---:|---:|
| `73f` | `3.04 s` | `68,376` ✅ | `50,688` ✅ | `34,320` ✅ |
| `124f` | `5.17 s` | `114,996` ✅ | **`85,248` ✅ Default** | `57,720` ✅ |
| `141f` | `5.88 s` | **`130,536` ✅ Max** | `96,768` ✅ | `65,520` ✅ |
| `158f` | `6.58 s` | `146,076` ❌ | `108,288` ✅ | `73,320` ✅ |
| `175f` | `7.29 s` | `161,616` ❌ | `119,808` ✅ | `81,120` ✅ |
| `192f` | `8.00 s` | `177,156` ❌ | `131,328` ✅ | `88,920` ✅ |
| `209f` | `8.71 s` | `192,696` ❌ | **`142,848` ✅ True Max** | `96,720` ✅ |
| `243f` | `10.13 s` | `223,776` ❌ | `165,888` ❌ | `112,320` ✅ |
| `260f` | `10.83 s` | `239,316` ❌ | `177,408` ❌ | **`120,120` ✅ Long Take** |
| `311f` | `12.96 s` | `285,936` ❌ | `211,968` ❌ | **`143,520` ✅ Hard Max** |

`New-H3Job.ps1` enforces this ceiling as an **L0 hard block** at compile time (3–5 s on CPU) before any GPU time is spent.

---

## 3. Verified Architectural Optimizations

1. **BlockSparseAttention (`sol-attn`) Done Safely**:
   - Early sparse-attention experiments failed because sparsifying step 0 corrupted composition.
   - Locking **`start_percent = 0.20`**, **`tau = 1.3`**, **`extra_tokens = 256`**, **`min_tokens = 12288`**, and **`sink_conditioning = exact_kv_and_rows`** keeps the first 20% of denoising steps 100% dense for layout & identity, then accelerates the remaining 80% cleanly (`6Hz < 1.5%`).
2. **Per-Segment Isolated `ref_images` + Automatic `<Picture N>` Remapping**:
   - Each additional reference image adds ~40 s/seg of attention overhead and can leak frontal gaze into side-profile shots.
   - Segments can specify `"ref_images": [...]` (≤2 angle-matched cards) or `"ref_images": []` (empty scenery). `New-H3Job.ps1` automatically remaps `<Picture N>` inside `subject_definitions:` and strips unused character tags.
3. **Strict Idempotent `-Resume` & Three-Tier `version_consistency`**:
   - Every `segNN.meta.json` hashes `prompt_sha256`, `width/height`, `unet_name`, `seed`, `steps`, `first_frame_sha256`, `last_frame_sha256`, **`seg_ref_images_sha256`**, and **`guide_audio_sha256`**.
   - Updating a single segment's anchor PNG, reference card, or guide WAV automatically invalidates only that segment on `-Resume` instead of silently reusing stale video.
   - Stitching permanently hard-blocks physical mismatches (`frames`, `width×height`, `fps`), treats non-semantic `template_sha256` changes as WARN-only, and guards mixed UNet weights behind `-AllowMixedVersions`.
4. **Breeze-TTS-2 `Q8_0` + End-to-End 4-Tier Emotion Wiring**:
   - Upgrading from `Q4_K` to `Q8_0` eliminates metallic quantization artifacts.
   - `dialogue_cues[].tier` (`calm`, `dialogue`, `climax_a`, `climax_b`) or `[tier]` prefixes map directly to calibrated `cfg_scale` (`1.20 / 1.72 / 1.86 / 1.98`), speaking tempo, and timbre-preservation instructions in `scripts/audio_director.py`.
   - `New-H3Job.ps1` and `Run-LongVideoPipeline.ps1` auto-bind standard `guide-audios/segNN-guide-audio.wav` files and warn loudly if `breeze_lipsync` has spoken dialogue with zero guide WAVs.
5. **Pre-Production Compiler Gates (`New-H3Job.ps1 -ListGates`)**:
   - Runs in **3–5 seconds on CPU** to prevent **400+ seconds** of wasted GPU rendering: aspect deviation `> 8%`, token cliff `> 145k`, G1 non-POV `to the lens / at the camera` contradiction block, G1b CFG=1 negated-phrase warning, R20 exact `line == dialogue_cues[].text` consistency, standing couple pixel geometry gate, G4 `cut:false` angle-jump warning, G5 consecutive no-face warning, G6 split active-motion vs `micro-handheld` telemetry, and G8 exact 24 fps duration estimator.

---

## 4. What NOT to Do (Verified Pitfalls & Rejected Experiments)

- **Do NOT force `QwenImage21Cache(cpu, int8)` on `:8189`**: Triggers `RuntimeError: aimdo memory compile error` on ComfyUI; keep default `auto` cache with `--use-sage-attention --fast`.
- **Do NOT run FFmpeg `vidstab` on AI camera moves**: Causes zoom pumping, macroblock smearing, and up to 10× higher 6 Hz jitter; use `locked-off` / steady-dolly prompts + `cinema` 65/35 optical upscale instead.
- **Do NOT use `anti_boil` (`atadenoise`) on close-up portraits**: Smears 35mm skin pores into plastic wax; reserve `anti_boil` strictly for distant static architecture/foliage.
- **Do NOT apply `Air` high-shelf EQ boost or `rubberband` pitch/time-stretch on Breeze-TTS-2**: `Air` amplifies 8 kHz+ hiss; `rubberband` adds phase echo. Use pure time-domain `atempo` + numpy natural-tail preservation (`45 ms` onset + `240 ms` tail + `95 ms` cosine fade).
- **Do NOT put `NOT AT THE CAMERA` in CFG=1 positive prompts**: 8-step distilled CFG=1 models ignore negative prompts and can still attend to `camera`/`lens` tokens; describe concrete positive gaze targets instead.