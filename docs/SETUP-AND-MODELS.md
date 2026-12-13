# Setup, Models & Custom Nodes Guide (`Open-ShortDrama-8GB`)

[English README](../README.md) | [简体中文 README](../README_CN.md) | [Benchmarks & Optimizations](BENCHMARKS-AND-OPTIMIZATIONS.md)

This guide lists **every required tool, Python package, ComfyUI node, and model file** needed to go from a clean Windows 10/11 + NVIDIA 8 GB VRAM machine to full 1080p multi-shot short-drama production.

---

## 1. System & Hardware Requirements

| Component | Minimum | Verified Production Baseline |
|---|---|---|
| **OS** | Windows 10 / 11 (PowerShell 5.1+ or PowerShell 7) | Windows 11 + PowerShell 5.1 |
| **GPU** | NVIDIA GPU with **8 GB VRAM** (CUDA 12.x+) | **RTX 4060 Laptop 8 GB** (`8,188 MiB`) |
| **System RAM** | 16 GB (32 GB strongly recommended for weight offload) | 32 GB |
| **Disk Space** | ~45–60 GB free (models + job intermediates) | NVMe SSD |

> **Zero-GPU Dry-Run & Tests**: You can run `Check-Environment.ps1`, `Test-Workbench.ps1` (12/12 tests), and `New-H3Job.ps1 -DryRun` on **any Windows CPU machine** without downloading video weights.

---

## 2. Install Core Tools & Python Dependencies

### 2.1 FFmpeg / FFprobe
Install via WinGet (auto-discovered by `WorkbenchConfig.ps1` even if not yet on `PATH`):
```powershell
winget install Gyan.FFmpeg
```
Or point `paths.ffmpeg` / `paths.ffprobe` in `workbench.config.json` (or `H3_FFMPEG` / `H3_FFPROBE`) to your binaries.

### 2.2 Python 3.10+ Dependencies
Install the 4 core CPU-safe packages into your Python environment (or ComfyUI's `python_embeded`):
```powershell
python -m pip install -r requirements.txt
```
Included packages:
- `numpy>=1.24.0` — DSP natural-tail audio mixing, Float32 YCrCb seam stabilization, metrics
- `opencv-python>=4.8.0` — Frame QC, sharpness/6 Hz jitter, adaptive YCrCb neck/collar detection, face alignment
- `Pillow>=10.0.0` — Aspect-locked keyframe cropping (`Render-RefImage.ps1 -Aspect`)
- `onnxruntime>=1.16.0` — InsightFace `buffalo_l` SCRFD + ArcFace 512-d identity & geometry gates *(CPU works out-of-the-box; optionally swap for `onnxruntime-gpu`)*

### 2.3 ComfyUI Runtime (`>= 0.37.0`)
Install **ComfyUI Portable (Windows)** or a standard ComfyUI venv with PyTorch + CUDA, then set `paths.comfy_runtime` in `workbench.config.json` (expects `<comfy_runtime>\ComfyUI\main.py`).

#### Required Custom Nodes — **Only 1 Pack!**
Almost every node used by our 5 workflows (`MiniMaxH3*`, `BlockSparseAttention`, `TextEncodeQwenImage21`, `FrameInterpolate`, `UpscaleModelLoader`, `VAEDecodeAudio`) is **built directly into ComfyUI `>= 0.37.0` core**.

You only need **one** custom node pack:
1. **`ComfyUI-ClipProj`** (`>= v0.1.13`, `https://github.com/nicolab28/ComfyUI-ClipProj`) — provides `ClipProjApply`, allowing 8 GB GPUs to swap MiniMax-H3's 32B text encoder for Qwen3-VL-8B + a lightweight learned projection matrix.
   - `Start-ComfyH3.ps1` launches ComfyUI with `--disable-all-custom-nodes --whitelist-custom-nodes ComfyUI-ClipProj` for maximum startup speed and stability.

#### Optional GPU Speedup (Highly Recommended for 8 GB)
- **SageAttention2 (`sageattention`)**: Install inside ComfyUI's CUDA Python environment. Gives a major throughput boost alongside `--fast fp16_accumulation cublas_ops`.
- If you do **not** install SageAttention2, simply set `"use_sage_attention": false` in `workbench.config.json` to fall back cleanly to ComfyUI's built-in attention backend.

### 2.4 Breeze-TTS-2 CLI (Optional — for `breeze_lipsync` Chinese/Bilingual Voice)
- Install/build `breeze-cli.exe` (`Breeze-TTS-2.cpp`, Vulkan or CPU) and point `paths.breeze_exe` and `paths.breeze_model` in `workbench.config.json` (or `H3_BREEZE_EXE` / `H3_BREEZE_MODEL`).
- Place cloned speaker profiles (`<voice_name>.breeze`) and `voices.json` inside `assets/voices/`.
- Without Breeze-TTS-2, you can still use MiniMax-H3's native audio (`audio_mode: "h3_native"`) or silent video (`audio_mode: "mute"`).

---

## 3. Model Weights & Exact Directory Layout

Place weights under `<WORKBENCH_ROOT>\models\` (or share an existing ComfyUI `models/` folder by copying `shared-models.example.yaml` to `shared-models.yaml`).

| Stage | Expected Filename (in `workbench.config.example.json` & Workflows) | Folder | Config Key | Required? |
|---|---|---|---|---|
| **Video DiT (Recommended 8 GB)** | `minimax_h3_8b_w4a8.safetensors` | `models/diffusion_models/` | `models.video_unet` | **Yes** (pick w4a8 or int8) |
| **Video DiT (INT8 Alternative)** | `minimax_h3_8b_int8.safetensors` | `models/diffusion_models/` | `models.video_unet` | Optional alternative |
| **Shared Text Encoder** | `qwen3vl_8b_fp8.safetensors` | `models/text_encoders/` | `models.video_text_encoder` | **Yes** |
| **ClipProj Matrix (v3.1)** | `mmh3-8b-ClipProj-v3.1.safetensors` | `models/clip_projections/` | `models.clip_proj` | **Yes** (from `NicoLab28/ClipProj-MiniMax-H3`) |
| **Video VAE** | `minimax_h3_video_vae_int8_convrot.safetensors` | `models/vae/` | `models.video_vae` | **Yes** |
| **Audio VAE** | `minimax_h3_audio_vae_fp32.safetensors` | `models/vae/` | `models.audio_vae` | **Yes** |
| **Keyframe Gen DiT (`:8189`)** | `qwen_image_2.1_int8_convrot.safetensors` | `models/diffusion_models/` | `models.image_unet` | For `Render-RefImage.ps1` |
| **Keyframe Gen VAE (`:8189`)** | `qwen_image_2.1_vae_bf16.safetensors` | `models/vae/` | `models.image_vae` | For `Render-RefImage.ps1` |
| **1080p Upscaler (2× Default)** | `2xNomosUni_span_multijpg_ldl.safetensors` | `models/upscale_models/` | `models.upscale_2x` | Recommended |
| **1080p Upscaler (4× Fallback)** | `4xNomosWebPhoto_RealPLKSR.safetensors` | `models/upscale_models/` | `models.upscale_4x` | Optional |
| **2× Frame Interp (RIFE)** | `rife_v4.26_heavy.safetensors` | `models/frame_interpolation/` | `models.vfi_rife` | Optional (`Interpolate-Video.ps1`) |
| **ControlNet Union** | `minimax_h3_fun_controlnet_union_pruned_int8_convrot.safetensors` | `models/model_patches/` | `models.controlnet` | Optional |
| **InsightFace `buffalo_l`** | `det_10g.onnx` + `w600k_r50.onnx` | `models/insightface/models/buffalo_l/` *(or `%USERPROFILE%\.insightface\models\buffalo_l\`)* | `paths.insightface_model_dir` | For ArcFace & geometry gates |
| **Breeze-TTS-2 GGUF** | `breeze-tts-2-q8_0.gguf` *(recommended; `q4_k` also supported)* | `models/tts/` | `paths.breeze_model` | For `breeze_lipsync` |

> **Using Custom Filenames**: You do **not** have to rename your `.safetensors` files — just edit `models.*` inside your gitignored `workbench.config.json`.

---

## 4. Registering Your Own Characters (Multi-Character Registry)

Open-ShortDrama-8GB supports **arbitrary N characters** with zero code changes via `characters.registry` in `workbench.config.json`:

```json
"characters": {
  "registry": {
    "female_lead": {
      "role": "female",
      "display_name": "Female Lead",
      "voice": "female_cool",
      "family_tokens": ["female_lead", "female"],
      "identity_refs": [
        "assets/characters/female_lead/side_3q_right.png",
        "assets/characters/female_lead/tight_face_9x16.png"
      ],
      "profile_refs": ["assets/characters/female_lead/side_profile_right.png"],
      "approved_files": ["assets/characters/female_lead/3q_left.png"],
      "min_sim": 0.62,
      "side_profile_sim": 0.42,
      "banned_patterns": []
    },
    "char_03_boss": {
      "role": "supporting",
      "display_name": "Boss Chen",
      "voice": "male_deep",
      "family_tokens": ["char_03_boss", "boss"],
      "identity_refs": ["assets/characters/char_03_boss/side_3q_left.png"],
      "profile_refs": ["assets/characters/char_03_boss/side_profile_left.png"],
      "approved_files": [],
      "min_sim": 0.62,
      "side_profile_sim": 0.42,
      "banned_patterns": []
    }
  }
}
```

Once registered:
1. `New-H3Job.ps1` automatically whitelists those exact files (blocking unregistered renames and path traversal), remaps per-segment `<Picture N>` slots, and enforces role-to-card family binding;
2. `Verify-FirstFrameIdentity.ps1` automatically loads all registered character galleries for ONNX `buffalo_l` face-lock verification (or pass ad-hoc `-Char boss=path1;path2 -ExpectedChars female_lead,boss`).

---

## 5. Multi-Voice `voices.json` Schema (Optional Breeze-TTS-2)

For 3+ characters using `breeze_lipsync`, each voice entry in `assets/voices/voices.json` can declare its own `gender`, `timbre_lock`, and optional `tier_overrides`:

```json
{
  "voices": {
    "boss_deep": {
      "gender": "male",
      "default_instruction": "Calm authoritative middle-aged man, measured cadence, natural ending.",
      "timbre_lock": "Forty-year-old Chinese man with a grounded baritone voice, natural conversational breath, zero announcer tone.",
      "cfg_scale": 1.20,
      "default_tempo": 0.92,
      "tier_overrides": {
        "dialogue": { "cfg": 1.68, "tempo": 0.94 }
      }
    }
  }
}
```

---

## 6. First Verification Run (2 Minutes, 0 GPU)

```powershell
# 1) Create your local config (gitignored)
Copy-Item .\workbench.config.example.json .\workbench.config.json

# 2) Run environment doctor
powershell -NoProfile -File .\Check-Environment.ps1

# 3) Run full 12/12 zero-GPU automated test suite
powershell -NoProfile -File .\Test-Workbench.ps1

# 4) Dry-run compile an example storyboard
powershell -NoProfile -File .\New-H3Job.ps1 -Storyboard .\examples\storyboards\04-outdoor-walk-onetake.json -DryRun -IgnoreMissingPaths
```

If all 12 tests report `PASS`, your workbench is ready for live GPU production.
