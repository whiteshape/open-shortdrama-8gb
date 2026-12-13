#!/usr/bin/env python3
"""
Local Broadcast-Grade Dialogue TTS & Audio Director for comfy-h3:
  - Uses local Breeze-TTS-2.cpp (`breeze-cli.exe`) with saved `.breeze` voices
    (`male_magnetic` / `female_cool` in `assets/voices/`).
  - Aligns storyboard dialogue cues to exact multi-segment video timestamps
    (accounting for cut:true=0 overlap vs cut:false=5-frame overlap automatically).
  - Synthesizes clean Mandarin dialogue, trims dead air, normalizes dialogue to -16 LUFS
    (TP -1.5 dBTP), attenuates H3 room-tone ambient to <= -34 dB (< -32 dB), applies
    sidechain ducking while characters speak, and muxes with 0 ms A/V drift (video stream copy!).
  - Verifies post-mix speech RMS vs ambient floor RMS (SNR >= 12 dB) & |A-V| < 20 ms.
"""
import argparse
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import wave
import numpy as np

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
from workbench_config import (
    ensure_utf8_stdout,
    parse_fps,
    resolve_breeze_exe,
    resolve_breeze_model,
    resolve_ffmpeg,
    resolve_ffprobe,
    resolve_voices_dir,
    safe_float,
    safe_int,
)


def run_cmd(cmd, cwd=None):
    proc = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding='utf-8', errors='replace')
    return proc.returncode, proc.stdout, proc.stderr


def probe_media(ffprobe: str, path: str):
    cmd = [
        ffprobe, '-v', 'error', '-count_frames',
        '-show_entries', 'format=duration:stream=codec_type,r_frame_rate,avg_frame_rate,nb_read_frames,duration,sample_rate',
        '-of', 'json', path
    ]
    rc, out, err = run_cmd(cmd)
    if rc != 0:
        raise RuntimeError(f'ffprobe failed on {path}: {err.strip()}')
    d = json.loads(out)
    v_s = next((s for s in d.get('streams', []) if s.get('codec_type') == 'video'), None)
    a_s = next((s for s in d.get('streams', []) if s.get('codec_type') == 'audio'), None)
    fps = 24.0
    frames = 0
    v_dur = safe_float((d.get('format') or {}).get('duration'), 0.0)
    if v_s:
        frames = safe_int(v_s.get('nb_read_frames'), 0)
        fps = parse_fps(v_s.get('avg_frame_rate'), fallback=0.0) or parse_fps(v_s.get('r_frame_rate'), fallback=24.0)
        if frames > 0 and fps > 0:
            v_dur = frames / fps
    a_dur_raw = a_s.get('duration') if a_s else None
    a_dur = safe_float(a_dur_raw, default=-1.0) if a_s else -1.0
    a_dur_val = a_dur if a_dur >= 0.0 else None
    return {
        'frames': frames,
        'fps': fps,
        'v_dur': v_dur,
        'has_audio': a_s is not None,
        'a_dur': a_dur_val,
        'av_delta_ms': round((a_dur_val - v_dur) * 1000.0, 2) if (a_dur_val is not None and v_dur > 0) else None,
    }


def measure_vol_db(ffmpeg: str, path: str):
    _, _, err = run_cmd([ffmpeg, '-hide_banner', '-i', path, '-vn', '-af', 'volumedetect', '-f', 'null', '-'])
    m = re.search(r'mean_volume:\s*([-+]?[0-9]+(?:\.[0-9]+)?)\s*dB', err)
    mx = re.search(r'max_volume:\s*([-+]?[0-9]+(?:\.[0-9]+)?)\s*dB', err)
    return (float(m.group(1)) if m else None), (float(mx.group(1)) if mx else None)


def measure_ebur128(ffmpeg: str, path: str):
    _, _, err = run_cmd([ffmpeg, '-hide_banner', '-i', path, '-vn', '-af', 'ebur128=peak=true', '-f', 'null', '-'])
    i_m = re.findall(r'\bI:\s*([-+]?[0-9]+(?:\.[0-9]+)?)\s*LUFS', err)
    lra_m = re.findall(r'\bLRA:\s*([-+]?[0-9]+(?:\.[0-9]+)?)\s*LU', err)
    tp_m = re.findall(r'\bPeak:\s*([-+]?[0-9]+(?:\.[0-9]+)?)\s*dBFS', err)
    return {
        'integrated_lufs': float(i_m[-1]) if i_m else None,
        'lra_lu': float(lra_m[-1]) if lra_m else None,
        'true_peak_dbtp': float(tp_m[-1]) if tp_m else None,
    }


def wav_rms_segments(wav_path: str, active_windows: list):
    """Compute speech-window RMS dB vs non-speech floor RMS dB on a mono/stereo PCM WAV."""
    with wave.open(wav_path, 'rb') as wf:
        ch = wf.getnchannels()
        sr = wf.getframerate()
        n = wf.getnframes()
        raw = np.frombuffer(wf.readframes(n), dtype=np.int16).astype(np.float32) / 32768.0
    if ch > 1:
        raw = raw.reshape(-1, ch).mean(axis=1)
    mask = np.zeros(len(raw), dtype=bool)
    for st, en in active_windows:
        i0 = max(0, int(round(st * sr)))
        i1 = min(len(raw), int(round(en * sr)))
        if i1 > i0:
            mask[i0:i1] = True
    speech = raw[mask] if np.any(mask) else np.array([], dtype=np.float32)
    silence = raw[~mask] if np.any(~mask) else np.array([], dtype=np.float32)

    def to_db(arr):
        if arr.size == 0:
            return None
        r = float(np.sqrt(np.mean(arr ** 2)))
        return round(20.0 * math.log10(max(r, 1e-6)), 2)

    sp_db = to_db(speech)
    si_db = to_db(silence)
    snr = round(sp_db - si_db, 2) if (sp_db is not None and si_db is not None) else None
    return sp_db, si_db, snr


def load_voice_registry(voices_dir: str):
    reg_path = os.path.join(voices_dir, 'voices.json')
    if os.path.exists(reg_path):
        with open(reg_path, 'r', encoding='utf-8-sig') as f:
            return json.load(f)
    return {
        'male_gentle_crisp': {
            'voice': 'male_gentle_crisp',
            'default_tempo': 0.90,
            'default_instruction': '自然克制的清脆青年男声，温和沉稳，日常对话，不要播音腔。',
            'cfg_scale': 1.10,
        },
        'male_magnetic': {
            'voice': 'male_gentle_crisp',
            'default_tempo': 0.90,
            'default_instruction': '磁性低沉青年男声，沉稳克制，自然对话，不要播音腔。',
            'cfg_scale': 1.20,
        },
        'female_cool': {
            'voice': 'female_cool',
            'default_tempo': 1.0,
            'default_instruction': '高冷清冷年轻女声，克制疏离，自然生活对话，不要撒娇，不要播音腔。',
            'cfg_scale': 1.20,
        },
    }


def resolve_voice_for_subject(sb: dict, speaker_id: int, explicit_voice: str = ''):
    if explicit_voice:
        return explicit_voice
    for s in sb.get('subjects', []):
        if int(s.get('id', 0)) == int(speaker_id):
            if s.get('voice'):
                return str(s['voice'])
            desc = str(s.get('desc', '')).lower()
            if any(k in desc for k in ('man', 'male', 'boy', '男')):
                return 'male_gentle_crisp'
            return 'female_cool'
    return 'female_cool'


# Calibrated 4-tier emotion presets (synced with breeze_emotion_director.py)
_FEMALE_TIMBRE_LOCK = (
    '二十五岁中国年轻女性，保留原本高冷清冷有磁性的真实女声底色，全程真声发声不发假声，'
    '绝不做作夸张，绝不尖叫，不要播音腔，不要甜腻夹子音。'
)
_MALE_TIMBRE_LOCK = (
    'A clear, crisp young Chinese man in his early twenties preserving his natural bright frontal voice '
    'without heavy bass, authentic grounded chest voice, zero theatrical overacting, no announcer tone.'
)
EMOTION_TIER_PROFILES = {
    'calm': {
        'use_default_base': True,
        'cfg': 1.20,
        'tempo_f': 1.00,
        'tempo_m': 0.90,
        'female_delivery': '自然生活对话，语气平稳克制，句末留出自然呼吸收尾。',
        'male_delivery': 'Natural everyday calm conversational delivery with relaxed breathy ending.',
    },
    'dialogue': {
        'use_default_base': False,
        'cfg': 1.72,
        'tempo_f': 1.04,
        'tempo_m': 0.92,
        'female_delivery': '情绪自然饱满有温度的影视对话表演，声音放开不压抑，音调带生动起伏与真实呼吸感，语速紧凑自然，不冷淡不平淡。',
        'male_delivery': 'Warm, emotionally present cinema dialogue with genuine inflection and steady pacing.',
    },
    'climax_a': {
        'use_default_base': False,
        'cfg': 1.86,
        'tempo_f': 1.05,
        'tempo_m': 0.92,
        'female_delivery': '戏剧高潮动情时的炽热饱满倾诉，在原本清冷声线上让情绪彻底饱满滚烫起来，真声带自然微颤与气息感，前半句音调自然顺滑微微抬起，后半句声音发软自然回落，尾音温热散开。',
        'male_delivery': 'Deeply passionate intimate pleading with natural warmth and subtle vocal tremor, rising earnestly in the first half and softening gently at the end.',
    },
    'climax_b': {
        'use_default_base': False,
        'cfg': 1.98,
        'tempo_f': 1.06,
        'tempo_m': 0.93,
        'female_delivery': '戏剧高潮瞬间的激烈动情与真挚爆发，声线依旧是本人真声但情绪极其饱满滚烫，带呼吸急促感和喉咙微颤，起音自然不突兀、前段情绪集中上扬饱满，后段力竭般发软回落收尾，绝不尖锐假声，绝不平淡。',
        'male_delivery': 'Intense breathless intimate urgency preserving natural bright chest voice, rising in emotional heat then softening naturally at the end.',
    },
}
for _tp in EMOTION_TIER_PROFILES.values():
    _tp['female_inst'] = _tp['female_delivery'] if _tp['use_default_base'] else f"{_FEMALE_TIMBRE_LOCK} {_tp['female_delivery']}"
    _tp['male_inst'] = _tp['male_delivery'] if _tp['use_default_base'] else f"{_MALE_TIMBRE_LOCK} {_tp['male_delivery']}"


def normalize_tier_and_instruction(raw_tier: str, raw_inst: str):
    """Resolve emotion tier from explicit `tier` field or leading `[tier]` prefix in `instruction`."""
    tier = (raw_tier or '').strip().lower()
    inst = (raw_inst or '').strip()
    m = re.match(r'^\[(calm|dialogue|climax_a|climax_b|climax)\]\s*(.*)$', inst, flags=re.I | re.S)
    if m:
        if not tier:
            tier = m.group(1).lower()
        inst = m.group(2).strip()
    if tier == 'climax':
        tier = 'climax_b'
    if tier not in EMOTION_TIER_PROFILES:
        tier = ''
    return tier, inst


def resolve_cue_synthesis_params(cue: dict, vmeta: dict):
    """Return effective (full_inst, cfg_scale, base_tempo, applied_tier) for a cue.

    Supports arbitrary multi-character voices via optional voices.json fields:
      - gender: 'male' | 'female' (avoids guessing from voice name)
      - timbre_lock: custom per-character voice-preservation prompt
      - tier_overrides: {tier: {instruction?, delivery?, cfg_scale?|cfg?, tempo?, use_default_base?}}
    """
    vmeta = vmeta or {}
    vname = str(cue.get('voice', '')).lower()
    gender = str(vmeta.get('gender', '')).strip().lower()
    if gender in ('male', 'female'):
        is_male = (gender == 'male')
    else:
        is_male = ('male' in vname) and ('female' not in vname)

    tier, user_inst = normalize_tier_and_instruction(str(cue.get('tier', '')), str(cue.get('instruction', '')))
    base_inst = vmeta.get('default_instruction', '自然生活对话，清晰克制，不要播音腔，句末自然呼吸收尾。')
    cfg_default = float(vmeta.get('cfg_scale', 1.15))
    tempo_default = float(vmeta.get('default_tempo', 1.0))

    if tier and tier in EMOTION_TIER_PROFILES:
        tp = EMOTION_TIER_PROFILES[tier]
        all_ovr = vmeta.get('tier_overrides')
        tier_ovr = all_ovr.get(tier) if isinstance(all_ovr, dict) else None
        if not isinstance(tier_ovr, dict):
            tier_ovr = {}

        use_default_base = bool(tier_ovr.get('use_default_base', tp['use_default_base']))
        if tier_ovr.get('instruction'):
            tier_base = str(tier_ovr['instruction']).strip()
        elif use_default_base:
            tier_base = base_inst
        else:
            custom_lock = str(vmeta.get('timbre_lock') or '').strip()
            timbre_lock = custom_lock if custom_lock else (_MALE_TIMBRE_LOCK if is_male else _FEMALE_TIMBRE_LOCK)
            delivery = str(tier_ovr.get('delivery') or (tp['male_delivery'] if is_male else tp['female_delivery'])).strip()
            tier_base = f'{timbre_lock} {delivery}'.strip()

        full_inst = f'{tier_base} {user_inst}'.strip() if user_inst else tier_base

        ovr_cfg = tier_ovr.get('cfg_scale') if tier_ovr.get('cfg_scale') is not None else tier_ovr.get('cfg')
        if cue.get('cfg_scale') is not None:
            cfg_val = float(cue['cfg_scale'])
        elif ovr_cfg is not None:
            cfg_val = float(ovr_cfg)
        else:
            cfg_val = float(tp['cfg'])

        if cue.get('tempo') is not None:
            tempo_val = float(cue['tempo'])
        elif tier_ovr.get('tempo') is not None:
            tempo_val = float(tier_ovr['tempo'])
        else:
            tempo_val = float(tp['tempo_m'] if is_male else tp['tempo_f'])

        return full_inst, cfg_val, tempo_val, tier

    full_inst = f'{base_inst} {user_inst}'.strip() if user_inst else base_inst
    cfg_val = float(cue['cfg_scale']) if cue.get('cfg_scale') is not None else cfg_default
    tempo_val = float(cue['tempo']) if cue.get('tempo') is not None else tempo_default
    return full_inst, cfg_val, tempo_val, ''


def extract_cues_from_storyboard(sb_path: str, default_seg_frames: int = 124, overlap_frames: int = 5, fps: float = 24.0):
    with open(sb_path, 'r', encoding='utf-8-sig') as f:
        sb = json.load(f)
    seg_len = int(sb.get('length') or default_seg_frames)
    cues = []
    cur_frame = 0
    for idx, sg in enumerate(sb.get('segments', [])):
        is_cut = (idx == 0) or bool(sg.get('cut', False))
        this_len = int(sg.get('length') or seg_len)
        if idx > 0 and not is_cut:
            cur_frame -= overlap_frames
        seg_start_s = cur_frame / fps
        seg_dur_s = this_len / fps

        # Priority 1: explicit dialogue_cues array inside segment
        if sg.get('dialogue_cues'):
            for c_idx, dc in enumerate(sg['dialogue_cues']):
                text = str(dc.get('text') or dc.get('line') or '').strip()
                if not text:
                    continue
                offset_s = float(dc.get('offset_s', 0.45))
                spk = int(dc.get('speaker', sg.get('tts_speaker') or sg.get('speaker') or 1))
                voice = resolve_voice_for_subject(sb, spk, str(dc.get('voice', '')))
                raw_inst = str(dc.get('instruction') or dc.get('delivery') or '').strip()
                raw_tier = str(dc.get('tier') or sg.get('tts_tier') or '').strip()
                tier, inst = normalize_tier_and_instruction(raw_tier, raw_inst)
                max_dur = float(dc.get('max_dur_s', max(1.2, seg_dur_s - offset_s - 0.15)))
                cue_obj = {
                    'id': f'seg{idx + 1:02d}_c{c_idx + 1}',
                    'segment': idx + 1,
                    'start_s': round(seg_start_s + offset_s, 3),
                    'max_dur_s': round(max_dur, 3),
                    'voice': voice,
                    'text': text,
                    'tier': tier,
                    'instruction': inst,
                    'seed': int(dc.get('seed', 1000 + idx * 10 + c_idx)),
                }
                if dc.get('cfg_scale') is not None:
                    cue_obj['cfg_scale'] = float(dc['cfg_scale'])
                if dc.get('tempo') is not None:
                    cue_obj['tempo'] = float(dc['tempo'])
                cues.append(cue_obj)
        else:
            # Priority 2: segment-level line + tts_speaker/speaker
            text = str(sg.get('line') or '').strip()
            if text:
                spk = int(sg.get('tts_speaker') or sg.get('speaker') or 1)
                voice = resolve_voice_for_subject(sb, spk, str(sg.get('voice', '')))
                offset_s = float(sg.get('line_offset_s', 0.50))
                raw_inst = str(sg.get('tts_instruction') or sg.get('delivery') or '').strip()
                raw_tier = str(sg.get('tts_tier') or sg.get('tier') or '').strip()
                tier, inst = normalize_tier_and_instruction(raw_tier, raw_inst)
                max_dur = max(1.2, seg_dur_s - offset_s - 0.25)
                cues.append({
                    'id': f'seg{idx + 1:02d}_c1',
                    'segment': idx + 1,
                    'start_s': round(seg_start_s + offset_s, 3),
                    'max_dur_s': round(max_dur, 3),
                    'voice': voice,
                    'text': text,
                    'tier': tier,
                    'instruction': inst,
                    'seed': int(sg.get('tts_seed', 1000 + idx * 10)),
                })

        cur_frame += this_len
    return cues


def trim_pcm_preserve_tail(pcm: np.ndarray, sr: int) -> np.ndarray:
    """Pure numpy natural-tail trimming & raised-cosine envelope (safe for any length including <10ms)."""
    n = len(pcm)
    if n == 0:
        raise RuntimeError('Empty Breeze WAV output')

    win = max(1, int(sr * 0.010))  # 10ms RMS frames
    n_frames = n // win
    if n_frames == 0:
        # Ultra-short audio (<10ms): skip frame reshape and apply safe micro-taper
        clip = pcm.copy()
        avail_tail_samples = 0
    else:
        framed = pcm[:n_frames * win].reshape(n_frames, win)
        rms_db = 20.0 * np.log10(np.sqrt(np.mean(framed ** 2, axis=1) + 1e-12))

        active_start = np.where(rms_db > -46.0)[0]
        active_end = np.where(rms_db > -44.0)[0]
        if len(active_start) == 0 or len(active_end) == 0:
            s_idx, e_idx = 0, n
            last_speech_sample = n
        else:
            lead_samples = int(sr * 0.045)   # 45ms natural breath onset
            tail_samples = int(sr * 0.240)   # 240ms natural consonant/breath decay & pause after last -44dB frame
            s_idx = max(0, int(active_start[0]) * win - lead_samples)
            last_speech_sample = min(n, (int(active_end[-1]) + 1) * win)
            e_idx = min(n, last_speech_sample + tail_samples)

        clip = pcm[s_idx:e_idx].copy()
        avail_tail_samples = max(0, e_idx - last_speech_sample)

    fade_in_n = min(len(clip) // 4, int(sr * 0.015))
    if fade_in_n > 1:
        t_in = np.linspace(0.0, 1.0, fade_in_n, dtype=np.float32)
        clip[:fade_in_n] *= 0.5 * (1.0 - np.cos(math.pi * t_in))

    # Never chop active final consonant when avail_tail_samples is near 0:
    # bound fade-out to available quiet tail (minimum gentle 18ms de-click taper, max 95ms silky release).
    if avail_tail_samples >= int(sr * 0.100):
        target_fade_n = int(sr * 0.095)
    else:
        target_fade_n = max(int(sr * 0.018), avail_tail_samples)
    fade_out_n = min(len(clip) // 3, target_fade_n)
    if fade_out_n > 1:
        t_out = np.linspace(0.0, 1.0, fade_out_n, dtype=np.float32)
        clip[-fade_out_n:] *= 0.5 * (1.0 + np.cos(math.pi * t_out))

    # Ensure at least 120ms gentle breath-pause buffer after speech decay
    if avail_tail_samples < int(sr * 0.120):
        pad_n = int(sr * 0.120) - avail_tail_samples
        clip = np.concatenate([clip, np.zeros(pad_n, dtype=np.float32)])
    return clip


def build_loudnorm_filter(ffmpeg: str, in_wav: str, dialogue_lufs: float) -> str:
    """Two-pass exact loudnorm with finite-number guard (prevents crash on -inf/inf/nan FFmpeg stats)."""
    _, _, lerr = run_cmd([
        ffmpeg, '-hide_banner', '-i', in_wav,
        '-af', f'loudnorm=I={dialogue_lufs}:TP=-1.5:LRA=7:print_format=json',
        '-f', 'null', '-'
    ])
    jm = re.search(r'\{[^{}]*"input_i"[^{}]*\}', lerr, re.S)
    if jm:
        try:
            st = json.loads(jm.group(0))
            keys = ('input_i', 'input_lra', 'input_tp', 'input_thresh', 'target_offset')
            vals = [float(st[k]) for k in keys]
            if all(math.isfinite(v) for v in vals):
                return (
                    f'loudnorm=I={dialogue_lufs}:TP=-1.5:LRA=7:linear=true'
                    f':measured_I={st["input_i"]}:measured_LRA={st["input_lra"]}'
                    f':measured_TP={st["input_tp"]}:measured_thresh={st["input_thresh"]}'
                    f':offset={st["target_offset"]}'
                )
        except (ValueError, KeyError, TypeError, json.JSONDecodeError):
            pass
    return f'loudnorm=I={dialogue_lufs}:TP=-1.5:LRA=7'


def build_smart_bed_gain_envelope(total_samples: int, sr: int, cues: list, duck_gain: float = 0.045):
    """Build per-sample speech mask + raised-cosine ducking gain envelope (clamped safely to [0, total_samples])."""
    speech_mask = np.zeros(total_samples, dtype=bool)
    gain_env = np.ones(total_samples, dtype=np.float32)
    if total_samples <= 0:
        return speech_mask, gain_env
    ramp_down = int(sr * 0.160)
    ramp_up = int(sr * 0.220)
    for c in cues:
        i0 = max(0, min(total_samples, int(round((float(c['start_s']) - 0.14) * sr))))
        i1 = max(i0, min(total_samples, int(round((float(c['end_s']) + 0.08) * sr))))
        if i1 > i0:
            speech_mask[i0:i1] = True
            gain_env[i0:i1] = np.minimum(gain_env[i0:i1], duck_gain)
        d0 = max(0, i0 - ramp_down)
        if i0 > d0:
            t = np.linspace(0.0, 1.0, i0 - d0, dtype=np.float32)
            g = duck_gain + (1.0 - duck_gain) * 0.5 * (1.0 + np.cos(math.pi * t))
            gain_env[d0:i0] = np.minimum(gain_env[d0:i0], g)
        u1 = min(total_samples, i1 + ramp_up)
        if u1 > i1:
            t = np.linspace(0.0, 1.0, u1 - i1, dtype=np.float32)
            g = duck_gain + (1.0 - duck_gain) * 0.5 * (1.0 - np.cos(math.pi * t))
            gain_env[i1:u1] = np.minimum(gain_env[i1:u1], g)
    return speech_mask, gain_env


def trim_preserve_tail(raw_wav: str, out_wav: str, ffmpeg: str, base_tempo: float = 1.0, target_sr: int = 32000):
    """
    Replace aggressive FFmpeg reverse silenceremove (-42dB) with surgical numpy envelope trimming:
    - Keeps 45ms natural breath onset + 15ms cosine fade-in.
    - Detects last active speech frame (-44dB) and preserves up to 240ms of real breath release/pause.
    - Applies raised-cosine fade-out bounded by available quiet tail so endings never clip consonants.
    """
    hp_wav = raw_wav + '.hp32k.wav'
    pre_tempo_wav = out_wav + '.pretempo.wav'
    try:
        rc1, _, err1 = run_cmd([
            ffmpeg, '-y', '-v', 'error', '-i', raw_wav,
            '-af', f'highpass=f=75,aresample={target_sr}',
            '-ac', '1', '-ar', str(target_sr), hp_wav
        ])
        if rc1 != 0 or not os.path.exists(hp_wav):
            raise RuntimeError(f'highpass failed: {err1.strip()}')

        with wave.open(hp_wav, 'rb') as wf:
            sr = wf.getframerate()
            pcm = np.frombuffer(wf.readframes(wf.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0

        clip = trim_pcm_preserve_tail(pcm, sr)

        pcm_i16 = np.clip(clip * 32767.0, -32768.0, 32767.0).astype(np.int16)
        with wave.open(pre_tempo_wav, 'wb') as wf_out:
            wf_out.setnchannels(1)
            wf_out.setsampwidth(2)
            wf_out.setframerate(sr)
            wf_out.writeframes(pcm_i16.tobytes())

        if abs(base_tempo - 1.0) > 0.005:
            safe_t = max(0.75, min(1.30, base_tempo))
            rc2, _, err2 = run_cmd([
                ffmpeg, '-y', '-v', 'error', '-i', pre_tempo_wav,
                '-af', f'atempo={safe_t:.4f},aresample={target_sr}',
                '-ac', '1', '-ar', str(target_sr), out_wav
            ])
            if rc2 != 0 or not os.path.exists(out_wav):
                raise RuntimeError(f'atempo failed: {err2.strip()}')
        else:
            os.replace(pre_tempo_wav, out_wav)
    finally:
        for tmp_f in (hp_wav, pre_tempo_wav):
            if os.path.exists(tmp_f):
                try:
                    os.remove(tmp_f)
                except OSError:
                    pass


def synthesize_cue(breeze_exe: str, breeze_model: str, voices_dir: str, reg: dict, cue: dict, raw_wav: str, clean_wav: str, ffmpeg: str, use_cpu: bool = False):
    vname = cue['voice']
    vmeta = reg.get(vname, {})
    actual_voice = str(vmeta.get('voice') or vname)
    voice_file = os.path.join(voices_dir, f'{actual_voice}.breeze')
    full_inst, cfg_scale, base_tempo, applied_tier = resolve_cue_synthesis_params(cue, vmeta)

    cmd = [
        breeze_exe, breeze_model,
        '--text', cue['text'],
        '--instruction', full_inst,
        '--voices-dir', voices_dir,
        '--cfg-scale', f'{cfg_scale:.2f}',
        '--seed', str(cue.get('seed', 42)),
        '--max-new', '360',
        '--output', raw_wav,
    ]
    if os.path.exists(voice_file):
        cmd += ['--voice', actual_voice]
    if use_cpu:
        cmd += ['--cpu']

    rc, out, err = run_cmd(cmd)
    if rc != 0 or not os.path.exists(raw_wav):
        raise RuntimeError(f'breeze-cli failed for {cue["id"]} ({rc}): {err.strip()}')

    trim_preserve_tail(raw_wav, clean_wav, ffmpeg, base_tempo=base_tempo, target_sr=32000)

    with wave.open(clean_wav, 'rb') as wf:
        dur = wf.getnframes() / float(wf.getframerate())

    # If line slightly exceeds segment budget, gently speed up via pure time-domain atempo (<= 1.18x)
    atempo_applied = round(base_tempo, 3)
    max_dur = float(cue.get('max_dur_s', 0))
    if max_dur > 0 and dur > max_dur:
        ratio = min(1.18, dur / max_dur)
        tmp_fit = clean_wav + '.fit.wav'
        try:
            rc3, _, _ = run_cmd([ffmpeg, '-y', '-v', 'error', '-i', clean_wav, '-af', f'atempo={ratio:.4f}', '-ac', '1', '-ar', '32000', tmp_fit])
            if rc3 == 0 and os.path.exists(tmp_fit):
                os.replace(tmp_fit, clean_wav)
                atempo_applied = round(base_tempo * ratio, 3)
                with wave.open(clean_wav, 'rb') as wf:
                    dur = wf.getnframes() / float(wf.getframerate())
        finally:
            if os.path.exists(tmp_fit):
                try:
                    os.remove(tmp_fit)
                except OSError:
                    pass

    return {
        'id': cue['id'],
        'segment': cue.get('segment', 1),
        'voice': actual_voice,
        'used_saved_voice': os.path.exists(voice_file),
        'text': cue['text'],
        'start_s': float(cue['start_s']),
        'duration_s': round(dur, 3),
        'end_s': round(float(cue['start_s']) + dur, 3),
        'atempo': atempo_applied,
        'wav': clean_wav,
    }


def prep_segment_audio_guides(args):
    """
    Pre-synthesize per-segment padded Breeze WAVs for MiniMaxH3AddGuide(audio=..., frame_idx=0)
    so H3 generates frame-accurate lip-sync directly from our approved Breeze voices!
    """
    with open(args.storyboard, 'r', encoding='utf-8-sig') as f:
        sb = json.load(f)
    fps = 24.0
    sr = 32000
    default_len = int(sb.get('length') or 124)
    reg = load_voice_registry(args.voices_dir)
    os.makedirs(args.prep_guides_dir, exist_ok=True)

    cues_all = extract_cues_from_storyboard(args.storyboard, default_seg_frames=default_len, overlap_frames=args.overlap_frames, fps=fps)
    # Recompute each segment's local start offset & duration
    cur_f = 0
    seg_meta = []
    for idx, sg in enumerate(sb.get('segments', [])):
        is_cut = (idx == 0) or bool(sg.get('cut', False))
        slen = int(sg.get('length') or default_len)
        if idx > 0 and not is_cut:
            cur_f -= args.overlap_frames
        seg_meta.append({'seg': idx + 1, 'start_s': cur_f / fps, 'dur_s': slen / fps, 'samples': int(round((slen / fps) * sr))})
        cur_f += slen

    guides_out = []
    for sm in seg_meta:
        s_num = sm['seg']
        s_cues = [c for c in cues_all if int(c['segment']) == s_num]
        if not s_cues:
            guides_out.append({'segment': s_num, 'guide_audio': '', 'cues': []})
            continue
        norm_wavs = []
        rendered = []
        for c in s_cues:
            local_offset = max(0.0, round(float(c['start_s']) - sm['start_s'], 3))
            raw_w = os.path.join(args.prep_guides_dir, f'{c["id"]}_raw.wav')
            cln_w = os.path.join(args.prep_guides_dir, f'{c["id"]}_clean.wav')
            nrm_w = os.path.join(args.prep_guides_dir, f'{c["id"]}_norm.wav')
            rcue = synthesize_cue(args.breeze_exe, args.breeze_model, args.voices_dir, reg, c, raw_w, cln_w, args.ffmpeg, use_cpu=args.cpu)
            af_2p = build_loudnorm_filter(args.ffmpeg, cln_w, args.dialogue_lufs)
            rc_n, _, err_n = run_cmd([args.ffmpeg, '-y', '-v', 'error', '-i', cln_w, '-af', f'{af_2p},aresample={sr},aformat=channel_layouts=stereo', '-ar', str(sr), '-ac', '2', nrm_w])
            if rc_n != 0:
                raise RuntimeError(f'loudnorm failed: {err_n}')
            rcue['local_offset_s'] = local_offset
            norm_wavs.append((local_offset, nrm_w))
            rendered.append({k: v for k, v in rcue.items() if k != 'wav'})

        guide_wav = os.path.join(args.prep_guides_dir, f'seg{s_num:02d}-guide-audio.wav')
        ff_in = ['-y', '-v', 'error']
        fc = []
        lbls = []
        for idx2, (loc_off, nw) in enumerate(norm_wavs):
            ff_in += ['-i', nw]
            dms = max(0, int(round(loc_off * 1000.0)))
            fc.append(f'[{idx2}:a]adelay={dms}|{dms},apad[d{idx2}]')
            lbls.append(f'[d{idx2}]')
        if len(lbls) == 1:
            fc.append(f'{lbls[0]}atrim=start_sample=0:end_sample={sm["samples"]},asetpts=N/SR/TB[gout]')
        else:
            fc.append(f'{"".join(lbls)}amix=inputs={len(lbls)}:duration=longest:dropout_transition=0:normalize=0,atrim=start_sample=0:end_sample={sm["samples"]},asetpts=N/SR/TB[gout]')
        rc_g, _, err_g = run_cmd([args.ffmpeg] + ff_in + ['-filter_complex', ';'.join(fc), '-map', '[gout]', '-ar', str(sr), '-ac', '2', guide_wav])
        if rc_g != 0 or not os.path.exists(guide_wav):
            raise RuntimeError(f'guide wav build failed: {err_g}')
        guides_out.append({'segment': s_num, 'guide_audio': os.path.abspath(guide_wav), 'duration_s': round(sm['dur_s'], 3), 'cues': rendered})

    print(json.dumps({'ok': True, 'guides': guides_out}, ensure_ascii=False, indent=2))
    sys.exit(0)


def main():
    ensure_utf8_stdout()
    ap = argparse.ArgumentParser()
    ap.add_argument('--video', default='')
    ap.add_argument('--out', default='')
    ap.add_argument('--storyboard', default='')
    ap.add_argument('--cues', default='')
    ap.add_argument('--prep-guides-dir', default='', help='If set, pre-synthesize padded per-segment Breeze guide WAVs for MiniMaxH3AddGuide and exit')
    ap.add_argument('--voices-dir', default='')
    ap.add_argument('--breeze-exe', default='')
    ap.add_argument('--breeze-model', default='')
    ap.add_argument('--ffmpeg', default='')
    ap.add_argument('--ffprobe', default='')
    ap.add_argument('--ambient-mode', choices=['video_bed', 'smart_bed', 'synthetic_room', 'mute'], default='synthetic_room')
    ap.add_argument('--ambient-db', type=float, default=-38.0)
    ap.add_argument('--dialogue-lufs', type=float, default=-16.0)
    ap.add_argument('--duck-ratio', type=float, default=6.0)
    ap.add_argument('--overlap-frames', type=int, default=5)
    ap.add_argument('--cpu', action='store_true')
    ap.add_argument('--stems-dir', default='')
    args = ap.parse_args()

    args.voices_dir = resolve_voices_dir(args.voices_dir)
    args.breeze_exe = resolve_breeze_exe(args.breeze_exe)
    args.breeze_model = resolve_breeze_model(args.breeze_model)
    args.ffmpeg = resolve_ffmpeg(args.ffmpeg)
    args.ffprobe = resolve_ffprobe(args.ffprobe)

    if args.prep_guides_dir:
        if not args.storyboard:
            raise ValueError('--prep-guides-dir requires --storyboard')
        prep_segment_audio_guides(args)
        return
    if not args.video or not args.out:
        raise ValueError('--video and --out are required unless using --prep-guides-dir')

    vinfo = probe_media(args.ffprobe, args.video)
    if vinfo['v_dur'] <= 0:
        raise RuntimeError(f'Invalid video duration: {args.video}')

    if args.cues:
        with open(args.cues, 'r', encoding='utf-8-sig') as f:
            cues_raw = json.load(f)
        cues = cues_raw.get('cues', cues_raw) if isinstance(cues_raw, dict) else cues_raw
    elif args.storyboard:
        cues = extract_cues_from_storyboard(args.storyboard, overlap_frames=args.overlap_frames, fps=vinfo['fps'])
    else:
        raise ValueError('Either --storyboard or --cues is required')

    if not cues:
        raise RuntimeError('No dialogue cues found to synthesize')

    reg = load_voice_registry(args.voices_dir)
    sr = 32000
    total_samples = int(round(vinfo['v_dur'] * sr))

    tmp_obj = None
    if args.stems_dir:
        os.makedirs(args.stems_dir, exist_ok=True)
        work_dir = args.stems_dir
    else:
        tmp_obj = tempfile.TemporaryDirectory(prefix='h3audio_')
        work_dir = tmp_obj.name

    try:
        rendered_cues = []
        for c in cues:
            raw_w = os.path.join(work_dir, f'{c["id"]}_raw.wav')
            cln_w = os.path.join(work_dir, f'{c["id"]}.wav')
            rcue = synthesize_cue(args.breeze_exe, args.breeze_model, args.voices_dir, reg, c, raw_w, cln_w, args.ffmpeg, use_cpu=args.cpu)
            rendered_cues.append(rcue)

        # Prevent overlap between consecutive cues (push later cue slightly if needed)
        rendered_cues.sort(key=lambda x: x['start_s'])
        for i in range(1, len(rendered_cues)):
            prev_end = rendered_cues[i - 1]['end_s'] + 0.12
            if rendered_cues[i]['start_s'] < prev_end and prev_end < (vinfo['v_dur'] - 0.5):
                rendered_cues[i]['start_s'] = round(prev_end, 3)
                rendered_cues[i]['end_s'] = round(rendered_cues[i]['start_s'] + rendered_cues[i]['duration_s'], 3)

        # Step 1: Normalize EACH dialogue cue independently to target dialogue LUFS (-16 LUFS, TP -1.5 dBTP)
        # so sparse 2-line episodes don't get over-boosted when mixed with 7s of silence!
        norm_cues = []
        for rcue in rendered_cues:
            n_wav = os.path.join(work_dir, f'{rcue["id"]}_norm.wav')
            af_2p = build_loudnorm_filter(args.ffmpeg, rcue['wav'], args.dialogue_lufs)
            rc_n, _, err_n = run_cmd([
                args.ffmpeg, '-y', '-v', 'error', '-i', rcue['wav'],
                '-af', f'{af_2p},aresample={sr},aformat=channel_layouts=stereo',
                '-ar', str(sr), '-ac', '2', n_wav
            ])
            if rc_n != 0 or not os.path.exists(n_wav):
                raise RuntimeError(f'loudnorm failed for {rcue["id"]}: {err_n.strip()}')
            rcue['norm_wav'] = n_wav
            norm_cues.append(rcue)

        # Step 2: Assemble timeline dialogue stem (exact sample length)
        dlg_stem = os.path.join(work_dir, 'dialogue_stem.wav')
        ff_in = ['-y', '-v', 'error']
        fc_parts = []
        mix_labels = []
        for idx, rcue in enumerate(norm_cues):
            ff_in += ['-i', rcue['norm_wav']]
            delay_ms = max(0, int(round(rcue['start_s'] * 1000.0)))
            fc_parts.append(f'[{idx}:a]adelay={delay_ms}|{delay_ms},apad[d{idx}]')
            mix_labels.append(f'[d{idx}]')
        if len(mix_labels) == 1:
            fc_parts.append(f'{mix_labels[0]}atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB[dlg]')
        else:
            fc_parts.append(
                f'{"".join(mix_labels)}amix=inputs={len(mix_labels)}:duration=longest:dropout_transition=0:normalize=0,'
                f'atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB[dlg]'
            )
        rc_d, _, err_d = run_cmd(
            [args.ffmpeg] + ff_in + ['-filter_complex', ';'.join(fc_parts), '-map', '[dlg]', '-ar', str(sr), '-ac', '2', dlg_stem]
        )
        if rc_d != 0 or not os.path.exists(dlg_stem):
            raise RuntimeError(f'dialogue stem assembly failed: {err_d.strip()}')

        # Step 3: Build quiet ambient bed + ducking + final master WAV
        master_wav = os.path.join(work_dir, 'master_mix.wav')
        effective_ambient_mode = args.ambient_mode
        if args.ambient_mode == 'mute':
            rc_m, _, err_m = run_cmd([
                args.ffmpeg, '-y', '-v', 'error', '-i', dlg_stem,
                '-af', f'alimiter=limit=0.89:attack=3:release=40,atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB',
                '-ar', str(sr), '-ac', '2', master_wav
            ])
        elif args.ambient_mode == 'smart_bed' and vinfo['has_audio']:
            # Smart Outdoor / Natural Bed:
            # Keeps real H3 footsteps/wind/city ambiance during silent moments at target ambient_db (-31dB),
            # while smoothly ducking H3 native audio by -27dB via 160ms/220ms raised-cosine ramps during
            # Breeze speech windows (zero double-voice echo + zero dead-vacuum cutoffs!).
            raw_bed = os.path.join(work_dir, 'native_bed.wav')
            rc_b, _, err_b = run_cmd([
                args.ffmpeg, '-y', '-v', 'error', '-i', args.video, '-vn',
                '-af', f'aformat=channel_layouts=stereo,highpass=f=85,lowpass=f=6800,aresample={sr},apad,atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB',
                '-ar', str(sr), '-ac', '2', raw_bed
            ])
            if rc_b != 0 or not os.path.exists(raw_bed):
                raise RuntimeError(f'smart_bed extract failed: {err_b.strip()}')

            def read_stereo(p):
                with wave.open(p, 'rb') as wf:
                    arr = np.frombuffer(wf.readframes(wf.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0
                    ch = wf.getnchannels()
                arr = arr.reshape(-1, ch)
                if arr.shape[0] < total_samples:
                    arr = np.vstack([arr, np.zeros((total_samples - arr.shape[0], ch), dtype=np.float32)])
                return arr[:total_samples, :2]

            bed_pcm = read_stereo(raw_bed)
            dlg_pcm = read_stereo(dlg_stem)

            speech_mask, gain_env = build_smart_bed_gain_envelope(total_samples, sr, norm_cues, duck_gain=0.045)

            # Scale native bed using ONLY non-speech active regions (above -65dB) so silent guide_audio gaps don't distort scale
            non_speech = bed_pcm[~speech_mask] if np.any(~speech_mask) else bed_pcm
            ns_energy = np.abs(non_speech).mean(axis=1)
            active_ns = non_speech[ns_energy > 1e-4]
            ref_ns = active_ns if len(active_ns) > int(sr * 0.5) else non_speech
            cur_rms = float(np.sqrt(np.mean(ref_ns ** 2) + 1e-12))
            target_rms = 10.0 ** (args.ambient_db / 20.0)
            scale = min(1.8, max(0.02, target_rms / cur_rms))
            bed_scaled = bed_pcm * scale * gain_env[:, None]

            # Continuous warm outdoor/room gentle breeze air bed fills any silent gaps left by guide_audio segments
            breeze_wav = os.path.join(work_dir, 'breeze_air.wav')
            breeze_db = min(-34.0, args.ambient_db - 8.0)
            rc_br, _, err_br = run_cmd([
                args.ffmpeg, '-y', '-v', 'error',
                '-f', 'lavfi', '-i', f'anoisesrc=color=pink:r={sr}:a=0.02:d={vinfo["v_dur"] + 1.0:.3f}',
                '-af', f'aformat=channel_layouts=stereo,highpass=f=90,lowpass=f=1800,volume={breeze_db + 20.0:.2f}dB,atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB',
                '-ar', str(sr), '-ac', '2', breeze_wav
            ])
            if rc_br == 0 and os.path.exists(breeze_wav):
                air_floor = read_stereo(breeze_wav)
            else:
                air_floor = np.zeros_like(bed_scaled)

            # Duck gentle air_floor only slightly (-6dB) during speech; rely on alimiter (no global loudness pull-down)
            air_env = 0.50 + 0.50 * gain_env[:, None]
            mixed = dlg_pcm + bed_scaled + air_floor * air_env

            pre_lim = os.path.join(work_dir, 'smart_mix_pre.wav')
            with wave.open(pre_lim, 'wb') as wf_m:
                wf_m.setnchannels(2)
                wf_m.setsampwidth(2)
                wf_m.setframerate(sr)
                wf_m.writeframes(np.clip(mixed * 32767.0, -32768.0, 32767.0).astype(np.int16).tobytes())
            rc_m, _, err_m = run_cmd([
                args.ffmpeg, '-y', '-v', 'error', '-i', pre_lim,
                '-af', f'alimiter=limit=0.89:attack=3:release=40,atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB',
                '-ar', str(sr), '-ac', '2', master_wav
            ])
        else:
            if args.ambient_mode == 'video_bed' and vinfo['has_audio']:
                effective_ambient_mode = 'video_bed'
                amb_mv, _ = measure_vol_db(args.ffmpeg, args.video)
                att_db = min(0.0, max(-36.0, args.ambient_db - (amb_mv if amb_mv is not None else -20.0)))
                amb_in = ['-i', args.video, '-i', dlg_stem]
                amb_fc = (
                    f'[0:a]aformat=channel_layouts=stereo,highpass=f=90,lowpass=f=5500,'
                    f'volume={att_db:.2f}dB,aresample={sr},apad,atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB[amb];'
                    f'[1:a]asplit=2[dlg_sc][dlg_mix];'
                    f'[amb][dlg_sc]sidechaincompress=threshold=0.015:ratio={args.duck_ratio:.1f}:attack=15:release=220:makeup=1[amb_duck];'
                    f'[dlg_mix][amb_duck]amix=inputs=2:duration=first:normalize=0,'
                    f'alimiter=limit=0.89:attack=3:release=40,atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB[out]'
                )
            else:
                effective_ambient_mode = 'synthetic_room'
                amb_in = ['-f', 'lavfi', '-i', f'anoisesrc=color=pink:r={sr}:a=0.02:d={vinfo["v_dur"] + 1.0:.3f}', '-i', dlg_stem]
                amb_fc = (
                    f'[0:a]aformat=channel_layouts=stereo,highpass=f=80,lowpass=f=2200,'
                    f'volume={args.ambient_db + 20.0:.2f}dB,atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB[amb];'
                    f'[1:a]asplit=2[dlg_sc][dlg_mix];'
                    f'[amb][dlg_sc]sidechaincompress=threshold=0.015:ratio={args.duck_ratio:.1f}:attack=15:release=220:makeup=1[amb_duck];'
                    f'[dlg_mix][amb_duck]amix=inputs=2:duration=first:normalize=0,'
                    f'alimiter=limit=0.89:attack=3:release=40,atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB[out]'
                )
            rc_m, _, err_m = run_cmd([
                args.ffmpeg, '-y', '-v', 'error'
            ] + amb_in + ['-filter_complex', amb_fc, '-map', '[out]', '-ar', str(sr), '-ac', '2', master_wav])
        if rc_m != 0 or not os.path.exists(master_wav):
            raise RuntimeError(f'master mix failed: {err_m.strip()}')

        # Step 4: Mux master_wav onto original video with ZERO video re-encoding (stream copy!)
        out_dir = os.path.dirname(os.path.abspath(args.out))
        if out_dir:
            os.makedirs(out_dir, exist_ok=True)
        part_out = args.out + '.part.mp4'
        try:
            rc_x, _, err_x = run_cmd([
                args.ffmpeg, '-y', '-v', 'error',
                '-i', args.video, '-i', master_wav,
                '-map', '0:v:0', '-map', '1:a:0',
                '-c:v', 'copy',
                '-c:a', 'aac', '-ar', str(sr), '-ac', '2', '-b:a', '192k',
                part_out
            ])
            if rc_x != 0 or not os.path.exists(part_out):
                raise RuntimeError(f'mux failed: {err_x.strip()}')
            os.replace(part_out, args.out)
        finally:
            if os.path.exists(part_out):
                try:
                    os.remove(part_out)
                except OSError:
                    pass

        # Step 5: Objective post-mix audit
        out_probe = probe_media(args.ffprobe, args.out)
        ebur = measure_ebur128(args.ffmpeg, args.out)
        active_win = [(c['start_s'], c['end_s']) for c in norm_cues]
        sp_db, si_db, snr_db = wav_rms_segments(master_wav, active_win)
        errors = []
        if out_probe['av_delta_ms'] is None or abs(out_probe['av_delta_ms']) > 20.0:
            errors.append(f"av_drift({out_probe['av_delta_ms']}ms)")
        floor_limit = -22.0 if effective_ambient_mode == 'smart_bed' else -32.0
        if si_db is not None and si_db > floor_limit:
            errors.append(f"ambient_too_loud({si_db}dB > {floor_limit}dB)")
        if snr_db is not None and snr_db < 12.0:
            errors.append(f"low_dialogue_snr({snr_db}dB < 12dB)")

        report = {
            'ok': len(errors) == 0,
            'errors': errors,
            'out_file': os.path.abspath(args.out),
            'video_duration_s': round(out_probe['v_dur'], 4),
            'audio_duration_s': round(out_probe['a_dur'], 4) if out_probe['a_dur'] is not None else None,
            'av_delta_ms': out_probe['av_delta_ms'],
            'ambient_mode': effective_ambient_mode,
            'speech_rms_db': sp_db,
            'silence_floor_rms_db': si_db,
            'dialogue_snr_db': snr_db,
            'ebur128': ebur,
            'cues': [{k: v for k, v in c.items() if k not in ('wav', 'norm_wav')} for c in norm_cues],
        }
        print(json.dumps(report, ensure_ascii=False, indent=2))
        sys.exit(0 if report['ok'] else 1)
    finally:
        if tmp_obj is not None:
            tmp_obj.cleanup()


if __name__ == '__main__':
    main()
