#!/usr/bin/env python3
"""
Unified zero-dependency configuration & shared utilities for the AI Short-Drama Workbench.

Resolution priority (deterministic & open-source friendly):
  1. Explicit CLI argument (if provided and non-empty)
  2. Environment variable (H3_*)
  3. Local gitignored workbench.config.json at repository root
  4. Portable auto-discovery (PATH, WinGet dynamic glob, repo-relative defaults)
"""
import glob
import json
import math
import os
import shutil
import sys
from typing import Any, Dict, List, Optional, Sequence

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(SCRIPTS_DIR)

# Single canonical tone R-B ranges shared by qc_video_metrics.py and episode_audit.py
TONE_RB_RANGES = {
    'airy':    (6.0, 28.0),
    'neutral': (8.0, 28.0),
    'warm':    (18.0, 42.0),
    'night':   (2.0, 30.0),
}

_CONFIG_CACHE: Optional[Dict[str, Any]] = None


def ensure_utf8_stdout() -> None:
    """Prevent UnicodeEncodeError / mojibake when stdout is redirected on Windows."""
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, 'reconfigure'):
            try:
                stream.reconfigure(encoding='utf-8', errors='replace')
            except Exception:
                pass


def load_config(config_path: Optional[str] = None, force_reload: bool = False) -> Dict[str, Any]:
    global _CONFIG_CACHE
    if _CONFIG_CACHE is not None and not force_reload and config_path is None:
        return _CONFIG_CACHE

    candidates = []
    if config_path:
        candidates.append(config_path)
    env_cfg = os.environ.get('H3_WORKBENCH_CONFIG', '').strip()
    if env_cfg:
        candidates.append(env_cfg)
    candidates.append(os.path.join(REPO_ROOT, 'workbench.config.json'))
    candidates.append(os.path.join(REPO_ROOT, 'workbench.config.example.json'))

    data: Dict[str, Any] = {}
    for p in candidates:
        if p and os.path.isfile(p):
            try:
                with open(p, 'r', encoding='utf-8-sig') as f:
                    parsed = json.load(f)
                if isinstance(parsed, dict):
                    data = parsed
                    break
            except Exception:
                continue

    if config_path is None:
        _CONFIG_CACHE = data
    return data


def _cfg_get(cfg: Dict[str, Any], *keys: str, default: Any = None) -> Any:
    cur: Any = cfg
    for k in keys:
        if not isinstance(cur, dict) or k not in cur:
            return default
        cur = cur[k]
    return cur if cur not in (None, '') else default


def resolve_repo_path(path_str: Optional[str], base_dir: Optional[str] = None) -> str:
    """Resolve relative paths cleanly against REPO_ROOT (or custom base_dir)."""
    if not path_str:
        return ''
    s = str(path_str).strip()
    if not s:
        return ''
    s = os.path.expandvars(os.path.expanduser(s))
    if os.path.isabs(s):
        return os.path.normpath(s)
    root = base_dir if base_dir else REPO_ROOT
    return os.path.normpath(os.path.join(root, s))


def _find_winget_binary(exe_name: str) -> str:
    """Portable WinGet FFmpeg lookup using %LOCALAPPDATA% (no hardcoded usernames/versions)."""
    local_app = os.environ.get('LOCALAPPDATA', '')
    if not local_app:
        return ''
    pattern = os.path.join(local_app, 'Microsoft', 'WinGet', 'Packages', 'Gyan.FFmpeg*', '*', 'bin', exe_name)
    matches = sorted(glob.glob(pattern), reverse=True)
    for m in matches:
        if os.path.isfile(m):
            return m
    return ''


def resolve_binary(cli_val: Optional[str], env_key: str, cfg_key: str, exe_names: Sequence[str],
                   winget_fallback: bool = False) -> str:
    if cli_val and str(cli_val).strip():
        return resolve_repo_path(cli_val)
    ev = os.environ.get(env_key, '').strip()
    if ev:
        return resolve_repo_path(ev)
    cfg = load_config()
    cv = _cfg_get(cfg, 'paths', cfg_key)
    if cv:
        rp = resolve_repo_path(cv)
        if os.path.isfile(rp):
            return rp
    for name in exe_names:
        found = shutil.which(name)
        if found:
            return found
    if winget_fallback:
        for name in exe_names:
            wg = _find_winget_binary(name)
            if wg:
                return wg
    return exe_names[0]


def resolve_ffmpeg(cli_val: Optional[str] = None) -> str:
    return resolve_binary(cli_val, 'H3_FFMPEG', 'ffmpeg', ('ffmpeg.exe', 'ffmpeg'), winget_fallback=True)


def resolve_ffprobe(cli_val: Optional[str] = None) -> str:
    return resolve_binary(cli_val, 'H3_FFPROBE', 'ffprobe', ('ffprobe.exe', 'ffprobe'), winget_fallback=True)


def resolve_insightface_dir(cli_val: Optional[str] = None) -> str:
    if cli_val and str(cli_val).strip():
        return resolve_repo_path(cli_val)
    ev = os.environ.get('H3_INSIGHTFACE_DIR', '').strip()
    if ev:
        return resolve_repo_path(ev)
    cfg = load_config()
    cv = _cfg_get(cfg, 'paths', 'insightface_model_dir')
    if cv:
        rp = resolve_repo_path(cv)
        if os.path.isdir(rp):
            return rp
    for cand in (
        os.path.join(REPO_ROOT, 'models', 'insightface', 'models', 'buffalo_l'),
        os.path.expanduser(os.path.join('~', '.insightface', 'models', 'buffalo_l')),
    ):
        if os.path.isdir(cand):
            return cand
    return os.path.join(REPO_ROOT, 'models', 'insightface', 'models', 'buffalo_l')


def resolve_breeze_exe(cli_val: Optional[str] = None) -> str:
    if cli_val and str(cli_val).strip():
        return resolve_repo_path(cli_val)
    ev = os.environ.get('H3_BREEZE_EXE', '').strip()
    if ev:
        return resolve_repo_path(ev)
    cfg = load_config()
    cv = _cfg_get(cfg, 'paths', 'breeze_exe')
    if cv:
        return resolve_repo_path(cv)
    for name in ('breeze-cli.exe', 'breeze-cli'):
        found = shutil.which(name)
        if found:
            return found
    return os.path.join(REPO_ROOT, 'runtime', 'breeze', 'breeze-cli.exe')


def resolve_breeze_model(cli_val: Optional[str] = None) -> str:
    if cli_val and str(cli_val).strip():
        return resolve_repo_path(cli_val)
    ev = os.environ.get('H3_BREEZE_MODEL', '').strip()
    if ev:
        return resolve_repo_path(ev)
    cfg = load_config()
    cv = _cfg_get(cfg, 'paths', 'breeze_model')
    if cv:
        return resolve_repo_path(cv)
    return os.path.join(REPO_ROOT, 'models', 'tts', 'breeze-tts-2-q4_k.gguf')


def resolve_voices_dir(cli_val: Optional[str] = None) -> str:
    if cli_val and str(cli_val).strip():
        return resolve_repo_path(cli_val)
    ev = os.environ.get('H3_VOICES_DIR', '').strip()
    if ev:
        return resolve_repo_path(ev)
    cfg = load_config()
    cv = _cfg_get(cfg, 'paths', 'voices_dir', default='assets/voices')
    return resolve_repo_path(cv)


def resolve_character_registry(cfg: Optional[Dict[str, Any]] = None) -> Dict[str, Dict[str, Any]]:
    """Return normalized multi-character registry (merges characters.registry with legacy female_refs/male_refs)."""
    if cfg is None:
        cfg = load_config()
    chars = cfg.get('characters') if isinstance(cfg.get('characters'), dict) else {}
    reg_raw = chars.get('registry') if isinstance(chars.get('registry'), dict) else {}

    def _norm_paths(val) -> List[str]:
        if isinstance(val, str):
            val = [p.strip() for p in val.split(';') if p.strip()]
        if not isinstance(val, list):
            return []
        out: List[str] = []
        for p in val:
            if p:
                rp = resolve_repo_path(str(p))
                if rp and rp not in out:
                    out.append(rp)
        return out

    registry: Dict[str, Dict[str, Any]] = {}
    for cid, ent in reg_raw.items():
        if not isinstance(ent, dict):
            continue
        role = str(ent.get('role') or cid).strip()
        refs = _norm_paths(ent.get('identity_refs') or ent.get('refs') or [])
        profs = _norm_paths(ent.get('profile_refs') or [])
        tokens = [str(t).strip() for t in (ent.get('family_tokens') or ent.get('aliases') or [cid, role]) if str(t).strip()]
        registry[str(cid)] = {
            'id': str(cid),
            'role': role,
            'display_name': str(ent.get('display_name') or cid),
            'voice': str(ent.get('voice') or ''),
            'aliases': tokens,
            'refs': refs,
            'profile_refs': profs,
            'min_sim': float(ent.get('min_sim', 0.62)),
            'side_profile_sim': float(ent.get('side_profile_sim', 0.42)),
        }

    # Merge legacy male_refs / female_refs if present (always keep legacy galleries intact)
    for leg_role, leg_key, leg_prof_key in (
        ('female', 'female_refs', 'female_profile_refs'),
        ('male', 'male_refs', 'male_profile_refs'),
    ):
        leg_refs = _norm_paths(chars.get(leg_key) or [])
        leg_profs = _norm_paths(chars.get(leg_prof_key) or [])
        # Find matching entry by id or role
        target_id = None
        for cid, ent in registry.items():
            if cid == leg_role or ent.get('role') == leg_role:
                target_id = cid
                break
        if target_id is not None:
            for rp in leg_refs:
                if rp not in registry[target_id]['refs']:
                    registry[target_id]['refs'].append(rp)
            for pp in leg_profs:
                if pp not in registry[target_id]['profile_refs']:
                    registry[target_id]['profile_refs'].append(pp)
        elif leg_refs or leg_profs:
            registry[leg_role] = {
                'id': leg_role,
                'role': leg_role,
                'display_name': leg_role,
                'voice': '',
                'aliases': [leg_role],
                'refs': leg_refs,
                'profile_refs': leg_profs,
                'min_sim': 0.62,
                'side_profile_sim': 0.42,
            }
    return registry


def resolve_character_refs(role: str, cli_val: Optional[str] = None, include_profile: bool = False) -> str:
    """Resolve semicolon-separated character reference paths for any registered character id/role ('female', 'male', or custom)."""
    if cli_val and str(cli_val).strip():
        parts = [resolve_repo_path(p) for p in str(cli_val).split(';') if p.strip()]
        return ';'.join(parts)
    role_clean = (role or '').strip()
    if role_clean == 'male':
        env_keys = ['H3_MALE_REF', 'H3_CHAR_MALE_REF']
    elif role_clean == 'female':
        env_keys = ['H3_FEMALE_REF', 'H3_CHAR_FEMALE_REF']
    else:
        safe_env = ''.join(ch if ch.isalnum() else '_' for ch in role_clean.upper())
        env_keys = [f'H3_CHAR_{safe_env}_REF']
    for ek in env_keys:
        ev = os.environ.get(ek, '').strip()
        if ev:
            parts = [resolve_repo_path(p) for p in ev.split(';') if p.strip()]
            return ';'.join(parts)
    cfg = load_config()
    reg = resolve_character_registry(cfg)
    role_low = role_clean.lower()
    matched = reg.get(role_clean)
    if matched is None:
        for ent in reg.values():
            if ent.get('role', '').lower() == role_low or role_low in [a.lower() for a in ent.get('aliases', [])]:
                matched = ent
                break
    if matched is not None:
        out = list(matched.get('refs') or [])
        if include_profile:
            for pp in (matched.get('profile_refs') or []):
                if pp not in out:
                    out.append(pp)
        return ';'.join(out)
    cfg_key = 'male_refs' if role_low == 'male' else ('female_refs' if role_low == 'female' else f'{role_low}_refs')
    vals = _cfg_get(cfg, 'characters', cfg_key, default=[])
    if isinstance(vals, str):
        vals = [p.strip() for p in vals.split(';') if p.strip()]
    if isinstance(vals, list):
        return ';'.join(resolve_repo_path(p) for p in vals if p)
    return ''


def resolve_geometry_defaults() -> Dict[str, float]:
    cfg = load_config()
    g = _cfg_get(cfg, 'characters', 'couple_geometry', default={})
    if not isinstance(g, dict):
        g = {}
    return {
        'eye_delta_min': float(g.get('eye_delta_min', 0.15)),
        'eye_delta_max': float(g.get('eye_delta_max', 0.38)),
        'male_neck_max': float(g.get('male_neck_max', 0.42)),
        'face_scale_min': float(g.get('face_scale_min', 0.80)),
        'face_scale_max': float(g.get('face_scale_max', 1.15)),
        'sim_min': float(g.get('sim_min', 0.72)),
    }


def read_image_unicode(path: str):
    """Unicode-safe OpenCV image reader that returns None (never raises) on missing/corrupt files."""
    import cv2
    import numpy as np
    if not path or not os.path.isfile(path):
        return None
    try:
        data = np.fromfile(path, dtype=np.uint8)
        if data.size == 0:
            return None
        return cv2.imdecode(data, cv2.IMREAD_COLOR)
    except Exception:
        return None


def safe_int(val: Any, default: int = 0) -> int:
    try:
        if val is None or val == '' or str(val).upper() == 'N/A':
            return default
        return int(float(val))
    except (ValueError, TypeError):
        return default


def safe_float(val: Any, default: float = 0.0) -> float:
    try:
        if val is None or val == '' or str(val).upper() == 'N/A':
            return default
        v = float(val)
        return v if math.isfinite(v) else default
    except (ValueError, TypeError):
        return default


def parse_fps(rate_str: Any, fallback: float = 24.0) -> float:
    """Safely parse FFprobe fractional frame rates like '24000/1001' or '24/1', rejecting 0/1 or VFR 1000/1."""
    if not rate_str:
        return fallback
    s = str(rate_str).strip()
    if not s or s.upper() == 'N/A':
        return fallback
    try:
        if '/' in s:
            num_s, den_s = s.split('/', 1)
            num, den = float(num_s), float(den_s)
            if den <= 0.0 or num <= 0.0:
                return fallback
            fps = num / den
        else:
            fps = float(s)
        if not math.isfinite(fps) or fps <= 0.5 or fps > 240.0:
            return fallback
        return fps
    except (ValueError, ZeroDivisionError):
        return fallback


def expand_media_spec(spec: str, exts: Sequence[str] = ('.png', '.jpg', '.jpeg', '.webp')) -> List[str]:
    out: List[str] = []
    exts_l = tuple(e.lower() for e in exts)
    for item in [p.strip() for p in str(spec or '').split(';') if p.strip()]:
        rp = resolve_repo_path(item)
        if os.path.isdir(rp):
            for fn in sorted(os.listdir(rp)):
                if fn.lower().endswith(exts_l):
                    out.append(os.path.join(rp, fn))
        elif os.path.isfile(rp):
            out.append(rp)
    return out
