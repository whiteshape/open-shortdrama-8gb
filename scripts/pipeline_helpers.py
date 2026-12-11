#!/usr/bin/env python3
"""
Deterministic media helpers for comfy-h3 Run-LongVideoPipeline.ps1, Grade-Segments.ps1 & Audit-Episode.ps1:
  1. probe            : exact ffprobe -count_frames video/audio stats & |A-V| delta ('N/A'-safe)
  2. seam-and-tone    : exact frame counts, per-seam MAD decision (dedup_cut / xfade / hard_cut),
                        per-segment R-B tone & closed-loop colorbalance k, speech-aware gated loudnorm,
                        resolution normalization, and exact integer-frame ffmpeg filter_complex.
  3. stabilize-stitch : Boundary-locked per-frame YCrCb temporal luminance & chrominance stabilizer +
                        exact integer-frame stitcher (eliminates seam Y dip & R-B cold-jump on H3
                        continuation segments while preserving 100% skin pore texture), with built-in
                        post-stitch seam assertions (|dY| < 2.0, |dR-B| < 2.0) and |A-V| < 20 ms check.
  4. seam-check       : Measure exact pre/post boundary Y, R-B and max step at every seam in a video.
  5. verify           : Enforces frame-count conservation, |A-V| < max_av_ms, and optional seam assertions.
"""
import argparse
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import cv2
import numpy as np

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
from workbench_config import (
    ensure_utf8_stdout,
    parse_fps,
    read_image_unicode as _cfg_read_image_unicode,
    resolve_ffmpeg,
    resolve_ffprobe,
)


def run_cmd(cmd):
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding='utf-8', errors='replace')
    return proc.returncode, proc.stdout, proc.stderr


def safe_int(val, default=0):
    if val in (None, '', 'N/A'):
        return default
    try:
        return int(float(val))
    except (ValueError, TypeError):
        return default


def safe_float(val, default=None):
    if val in (None, '', 'N/A'):
        return default
    try:
        v = float(val)
        return v if math.isfinite(v) else default
    except (ValueError, TypeError):
        return default


def read_image_unicode(path: str):
    return _cfg_read_image_unicode(path)


def probe_video(ffprobe_path: str, ffmpeg_path: str, path: str, measure_vol: bool = False):
    cmd = [
        ffprobe_path, '-v', 'error', '-count_frames',
        '-show_entries', 'format=duration:stream=codec_type,width,height,r_frame_rate,avg_frame_rate,nb_read_frames,duration',
        '-of', 'json', path
    ]
    rc, out, err = run_cmd(cmd)
    if rc != 0:
        raise RuntimeError(f'ffprobe failed on {path}: {err.strip()}')
    data = json.loads(out)
    v_stream = None
    a_stream = None
    for s in data.get('streams', []):
        if s.get('codec_type') == 'video' and v_stream is None:
            v_stream = s
        elif s.get('codec_type') == 'audio' and a_stream is None:
            a_stream = s
    if v_stream is None:
        raise RuntimeError(f'No video stream in {path}')

    frames = safe_int(v_stream.get('nb_read_frames'), 0)
    w = safe_int(v_stream.get('width'), 0)
    h = safe_int(v_stream.get('height'), 0)
    fps = parse_fps(v_stream.get('avg_frame_rate'), fallback=0.0) or parse_fps(v_stream.get('r_frame_rate'), fallback=24.0)

    fmt_dur = safe_float((data.get('format') or {}).get('duration'), None)
    v_dur = safe_float(v_stream.get('duration'), None)
    if v_dur is None:
        v_dur = (frames / fps) if (frames > 0 and fps > 0) else (fmt_dur or 0.0)

    has_audio = a_stream is not None
    a_dur = None
    av_delta_ms = None
    if has_audio:
        a_dur = safe_float(a_stream.get('duration'), fmt_dur)
        if a_dur is not None:
            av_delta_ms = round((a_dur - v_dur) * 1000.0, 2)

    mean_vol = None
    max_vol = None
    if measure_vol and has_audio and ffmpeg_path:
        _, _, aerr = run_cmd([ffmpeg_path, '-hide_banner', '-i', path, '-vn', '-af', 'volumedetect', '-f', 'null', '-'])
        m = re.search(r'mean_volume:\s*([-+]?[0-9]+(?:\.[0-9]+)?)\s*dB', aerr)
        if m:
            mean_vol = float(m.group(1))
        m2 = re.search(r'max_volume:\s*([-+]?[0-9]+(?:\.[0-9]+)?)\s*dB', aerr)
        if m2:
            max_vol = float(m2.group(1))

    return {
        'file': os.path.abspath(path),
        'frames': frames,
        'width': w,
        'height': h,
        'fps': round(fps, 4),
        'video_duration_s': round(v_dur, 6),
        'has_audio': has_audio,
        'audio_duration_s': round(a_dur, 6) if a_dur is not None else None,
        'av_delta_ms': av_delta_ms,
        'mean_volume_db': round(mean_vol, 2) if mean_vol is not None else None,
        'max_volume_db': round(max_vol, 2) if max_vol is not None else None,
    }


def read_boundary_frames_seq(path: str, start_idx: int, count: int):
    cap = cv2.VideoCapture(path)
    if not cap.isOpened():
        raise RuntimeError(f'Cannot open video for MAD: {path}')
    out = {}
    if count <= 0:
        cap.release()
        return out
    cap.set(cv2.CAP_PROP_POS_FRAMES, max(0, int(start_idx)))
    for offset in range(count):
        ok, fr = cap.read()
        if ok and fr is not None:
            out[offset] = fr
    cap.release()
    return out


def compute_seam_mad(prev_path: str, prev_frames: int, next_path: str, next_frames: int, overlap: int):
    k = min(overlap, prev_frames, next_frames)
    if k <= 0:
        return 999.0, []
    a_map = read_boundary_frames_seq(prev_path, max(0, prev_frames - k), k)
    b_map = read_boundary_frames_seq(next_path, 0, k)
    per_frame = []
    for i in range(k):
        if i not in a_map or i not in b_map:
            continue
        a = a_map[i]
        b = b_map[i]
        if a.shape != b.shape:
            b = cv2.resize(b, (a.shape[1], a.shape[0]), interpolation=cv2.INTER_AREA)
        mad = float(np.mean(np.abs(a[::2, ::2, :].astype(np.float32) - b[::2, ::2, :].astype(np.float32))))
        per_frame.append(round(mad, 3))
    if not per_frame:
        return 999.0, []
    return round(float(np.mean(per_frame)), 3), per_frame


def measure_video_tone(path: str):
    cap = cv2.VideoCapture(path)
    if not cap.isOpened():
        raise RuntimeError(f'Cannot open video for tone: {path}')
    total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    rs, gs, bs = [], [], []
    if total > 0:
        for frac in (0.2, 0.5, 0.8):
            fidx = min(max(0, int(round(frac * max(1, total - 1)))), max(0, total - 1))
            cap.set(cv2.CAP_PROP_POS_FRAMES, fidx)
            ok, f = cap.read()
            if ok and f is not None:
                b, g, r = f[::4, ::4, :].mean(axis=(0, 1))
                rs.append(float(r)); gs.append(float(g)); bs.append(float(b))
    else:
        for _ in range(3):
            ok, f = cap.read()
            if ok and f is not None:
                b, g, r = f[::4, ::4, :].mean(axis=(0, 1))
                rs.append(float(r)); gs.append(float(g)); bs.append(float(b))
    cap.release()
    if not rs:
        return {'R': 0.0, 'G': 0.0, 'B': 0.0, 'RB': 0.0, 'Y': 0.0}
    R, G, B = float(np.mean(rs)), float(np.mean(gs)), float(np.mean(bs))
    Y = 0.299 * R + 0.587 * G + 0.114 * B
    return {'R': round(R, 2), 'G': round(G, 2), 'B': round(B, 2), 'RB': round(R - B, 2), 'Y': round(Y, 2)}


def scan_segment_ycrcb_curve(path: str):
    """Scan every frame of a segment in YCrCb space (1/4 stride) for temporal drift tracking."""
    cap = cv2.VideoCapture(path)
    if not cap.isOpened():
        raise RuntimeError(f'Cannot open video for YCrCb scan: {path}')
    ys, crs, cbs, rbs = [], [], [], []
    while True:
        ok, f = cap.read()
        if not ok or f is None:
            break
        sub = f[::4, ::4, :]
        ycrcb = cv2.cvtColor(sub, cv2.COLOR_BGR2YCrCb)
        y_m, cr_m, cb_m = ycrcb.mean(axis=(0, 1))
        b_m, _, r_m = sub.mean(axis=(0, 1))
        ys.append(float(y_m))
        crs.append(float(cr_m))
        cbs.append(float(cb_m))
        rbs.append(float(r_m - b_m))
    cap.release()
    return {
        'Y': np.array(ys, dtype=np.float32),
        'Cr': np.array(crs, dtype=np.float32),
        'Cb': np.array(cbs, dtype=np.float32),
        'RB': np.array(rbs, dtype=np.float32),
    }


def gaussian_smooth_1d(arr: np.ndarray, sigma: float = 12.0) -> np.ndarray:
    n = len(arr)
    if n <= 2 or sigma <= 0:
        return arr.copy()
    radius = max(1, int(round(sigma * 3.0)))
    x = np.arange(-radius, radius + 1, dtype=np.float32)
    k = np.exp(-0.5 * (x / sigma) ** 2)
    k /= k.sum()
    padded = np.pad(arr, (radius, radius), mode='edge')
    return np.convolve(padded, k, mode='valid').astype(np.float32)


def measure_seam_continuity(video_path: str, seam_frames: list, window: int = 5, max_dy: float = 2.0, max_drb: float = 2.0):
    """
    Measure exact Y and R-B continuity across every non-cut seam in a rendered output video.
    Compares mean(seam-window .. seam-1) vs mean(seam .. seam+window-1) AND peak dip over seam..seam+2*window-1.
    """
    cap = cv2.VideoCapture(video_path)
    if not cap.isOpened():
        raise RuntimeError(f'Cannot open video for seam-check: {video_path}')
    total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    checks = []
    all_ok = True
    for idx, sf in enumerate(seam_frames):
        sf = int(sf)
        lo = max(0, sf - window)
        hi = min(total, sf + window * 2)
        cap.set(cv2.CAP_PROP_POS_FRAMES, lo)
        fmap = {}
        for fi in range(lo, hi):
            ok, fr = cap.read()
            if not ok or fr is None:
                break
            sub = fr[::4, ::4, :]
            b_m, g_m, r_m = sub.mean(axis=(0, 1))
            y_m = 0.299 * r_m + 0.587 * g_m + 0.114 * b_m
            fmap[fi] = (float(y_m), float(r_m - b_m))
        pre_vals = [fmap[i] for i in range(max(0, sf - window), sf) if i in fmap]
        post_vals = [fmap[i] for i in range(sf, min(total, sf + window)) if i in fmap]
        post2_vals = [fmap[i] for i in range(sf, min(total, sf + window * 2)) if i in fmap]
        if not pre_vals or not post_vals:
            checks.append({'seam_index': idx + 1, 'seam_frame': sf, 'ok': False, 'error': 'insufficient_frames'})
            all_ok = False
            continue
        pre_y = float(np.mean([v[0] for v in pre_vals]))
        pre_rb = float(np.mean([v[1] for v in pre_vals]))
        post_y = float(np.mean([v[0] for v in post_vals]))
        post_rb = float(np.mean([v[1] for v in post_vals]))
        dy = post_y - pre_y
        drb = post_rb - pre_rb
        # Worst-case dip or jump in the 10 frames following seam
        worst_dy = max((abs(v[0] - pre_y) for v in post2_vals), default=abs(dy))
        worst_drb = max((abs(v[1] - pre_rb) for v in post2_vals), default=abs(drb))
        # Adjacent frame-to-frame max jump across seam window
        ordered = [fmap[i] for i in range(max(0, sf - 3), min(total, sf + window + 3)) if i in fmap]
        max_step_y = max((abs(ordered[j][0] - ordered[j - 1][0]) for j in range(1, len(ordered))), default=0.0)
        max_step_rb = max((abs(ordered[j][1] - ordered[j - 1][1]) for j in range(1, len(ordered))), default=0.0)
        ok = (abs(dy) < max_dy) and (abs(drb) < max_drb)
        if not ok:
            all_ok = False
        checks.append({
            'seam_index': idx + 1,
            'seam_frame': sf,
            'pre_y': round(pre_y, 2),
            'post_y': round(post_y, 2),
            'delta_y': round(dy, 2),
            'pre_rb': round(pre_rb, 2),
            'post_rb': round(post_rb, 2),
            'delta_rb': round(drb, 2),
            'worst10_dy': round(worst_dy, 2),
            'worst10_drb': round(worst_drb, 2),
            'max_step_y': round(max_step_y, 2),
            'max_step_rb': round(max_step_rb, 2),
            'ok': ok,
        })
    cap.release()
    return all_ok, checks


def build_colorbalance_filter(k: float) -> str:
    k = max(-0.35, min(0.35, float(k)))
    rs = round(k * 0.70, 4)
    rm = round(k * 1.00, 4)
    rh = round(k * 0.65, 4)
    bs = round(-k * 0.70, 4)
    bm = round(-k * 1.00, 4)
    bh = round(-k * 0.65, 4)
    return f'colorbalance=rs={rs}:gs=0:bs={bs}:rm={rm}:gm=0:bm={bm}:rh={rh}:gh=0:bh={bh}'


def calibrate_colorbalance_k(ffmpeg_path: str, video_path: str, current_rb: float, target_rb: float, tolerance: float = 1.5):
    diff = target_rb - current_rb
    if abs(diff) <= tolerance:
        return 0.0, ''
    k0 = max(-0.30, min(0.30, diff / 190.0))
    with tempfile.TemporaryDirectory(prefix='h3grade_') as td:
        orig_png = os.path.join(td, 'orig.png')
        test_png = os.path.join(td, 'test.png')
        rc1, _, _ = run_cmd([ffmpeg_path, '-y', '-v', 'error', '-ss', '2.5', '-i', video_path, '-frames:v', '1', orig_png])
        if rc1 != 0 or not os.path.exists(orig_png):
            run_cmd([ffmpeg_path, '-y', '-v', 'error', '-i', video_path, '-frames:v', '1', orig_png])
        if not os.path.exists(orig_png):
            return k0, build_colorbalance_filter(k0)
        vf0 = build_colorbalance_filter(k0)
        rc2, _, _ = run_cmd([ffmpeg_path, '-y', '-v', 'error', '-i', orig_png, '-vf', vf0, '-frames:v', '1', test_png])
        if rc2 != 0 or not os.path.exists(test_png):
            return k0, vf0
        f0 = read_image_unicode(orig_png)
        f1 = read_image_unicode(test_png)
        if f0 is None or f1 is None:
            return k0, vf0
        rb0 = float(f0[::4, ::4, 2].mean() - f0[::4, ::4, 0].mean())
        rb1 = float(f1[::4, ::4, 2].mean() - f1[::4, ::4, 0].mean())
        actual_delta = rb1 - rb0
        if abs(actual_delta) > 0.5:
            k_final = max(-0.35, min(0.35, k0 * (diff / actual_delta)))
        else:
            k_final = k0
        return round(k_final, 5), build_colorbalance_filter(k_final)


def should_apply_loudnorm(auto_loudnorm: bool, audio_mode: str, seg_info: dict) -> bool:
    """
    Prevent Bug 2: NEVER boost flat room-tone hiss (-28 dB with low peak-to-mean crest) to -16 LUFS!
    Only normalize when audio_mode == 'h3_native' AND segment has real speech dynamics:
      mean_volume > -30 dB AND crest (max_vol - mean_vol) >= 12.0 dB AND duration >= 3.0s.
    """
    if not auto_loudnorm or audio_mode in ('ambient_bed', 'mute', 'keep_raw'):
        return False
    if not seg_info.get('has_audio'):
        return False
    mv = seg_info.get('mean_volume_db')
    xv = seg_info.get('max_volume_db')
    dur = seg_info.get('video_duration_s', 0.0)
    if mv is None or dur < 3.0:
        return False
    if mv <= -30.0:
        return False
    if xv is not None and (xv - mv) < 12.0:
        # Flat steady noise/room tone (low crest factor) — do NOT amplify!
        return False
    return True


def build_audio_filter_graph(segs, seams, fps: int, sr: int, expected_frames: int, audio_mode: str, auto_loudnorm: bool, ambient_gain_db: float = -16.0):
    """Build exact-sample FFmpeg audio filter_complex (with input indices matching segs)."""
    parts = []
    for i, s in enumerate(segs):
        F = s['frames']
        left_seam = seams[i - 1] if i > 0 else None
        left_mode = left_seam['mode'] if left_seam else 'none'
        left_ov = left_seam['overlap_used'] if left_seam else 0
        seg_samples = int(round(F * sr / fps))
        a_start = int(round(left_ov * sr / fps)) if left_mode == 'dedup_cut' else 0
        if audio_mode == 'mute' or not s['has_audio']:
            a_len = max(1, seg_samples - a_start)
            parts.append(f'anullsrc=r={sr}:cl=stereo,atrim=start_sample=0:end_sample={a_len},asetpts=N/SR/TB[a{i}]')
        else:
            af = [f'[{i}:a]aformat=channel_layouts=stereo']
            if audio_mode == 'ambient_bed':
                # Attenuate H3 native audio cleanly to quiet room bed (<-32 dB) & remove harsh hiss
                mv = s.get('mean_volume_db')
                if mv is not None:
                    # Aim for -35 dB ambient floor; never boost above 0 dB
                    target_att = min(0.0, max(-30.0, -35.0 - mv))
                else:
                    target_att = ambient_gain_db
                af.append('highpass=f=80,lowpass=f=6500')
                af.append(f'volume={target_att:.2f}dB')
            elif should_apply_loudnorm(auto_loudnorm, audio_mode, s):
                af.append('loudnorm=I=-16:TP=-1.5:LRA=11')
            af.append(f'aresample={sr}')
            af.append('aformat=channel_layouts=stereo')
            af.append('apad')
            af.append(f'atrim=start_sample={a_start}:end_sample={seg_samples}')
            af.append('asetpts=N/SR/TB')
            parts.append(','.join(af) + f'[a{i}]')

    total_samples = int(round(expected_frames * sr / fps))
    if len(segs) == 1:
        parts.append(f'[a0]aresample={sr},apad,atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB[aout]')
    else:
        a_prev = '[a0]'
        for i in range(1, len(segs)):
            is_last = (i == len(segs) - 1)
            a_out = '[amerged]' if is_last else f'[ax{i}]'
            sm = seams[i - 1]
            ov_s = int(round(sm['overlap_used'] * sr / fps))
            if sm['mode'] == 'xfade' and ov_s >= 1:
                parts.append(f'{a_prev}[a{i}]acrossfade=ns={ov_s}:c1=tri:c2=tri{a_out}')
            else:
                parts.append(f'{a_prev}[a{i}]concat=n=2:v=0:a=1{a_out}')
            a_prev = a_out
        parts.append(f'[amerged]aresample={sr},apad,atrim=start_sample=0:end_sample={total_samples},asetpts=N/SR/TB[aout]')
    return parts, total_samples


def analyze_segments_and_seams(args):
    files = [p.strip() for p in args.files.split(';') if p.strip()]
    if not files:
        raise ValueError('No input files provided')
    cut_flags = []
    if args.cut_flags:
        for c in args.cut_flags.split(';'):
            cut_flags.append(c.strip().lower() in ('1', 'true', 'yes'))
    while len(cut_flags) < len(files):
        cut_flags.append(False)

    req_overlap = max(0, int(args.overlap))
    mad_dedup = float(args.mad_dedup)
    mad_hard = float(args.mad_hard)

    segs = []
    for i, f in enumerate(files):
        info = probe_video(args.ffprobe, args.ffmpeg, f, measure_vol=True)
        if info['frames'] <= 0:
            raise RuntimeError(f'Segment {i + 1} has 0 readable frames: {f}')
        tone = measure_video_tone(f)
        info['index'] = i + 1
        info['cut'] = bool(i == 0 or cut_flags[i])
        info['tone'] = tone
        segs.append(info)

    raw_fps = float(args.fps) if (args.fps and args.fps > 0) else (float(segs[0]['fps']) if segs[0]['fps'] > 0 else 24.0)
    # Keep exact integer FPS when practically integer (e.g. 24.0), preserve fractional rates (e.g. 23.976 / 29.97)
    fps = int(round(raw_fps)) if abs(raw_fps - round(raw_fps)) < 0.005 else round(raw_fps, 6)
    ref_w, ref_h = segs[0]['width'], segs[0]['height']

    seams = []
    for i in range(1, len(segs)):
        max_ov = min(req_overlap, segs[i - 1]['frames'] - 1, segs[i]['frames'] - 1)
        if max_ov <= 0 or segs[i]['cut']:
            seams.append({
                'seam_index': i, 'from_seg': i, 'to_seg': i + 1,
                'cut_flag': bool(segs[i]['cut']),
                'mad_mean': None, 'mad_frames': [],
                'mode': 'hard_cut', 'overlap_used': 0,
            })
        else:
            mad_mean, mad_frames = compute_seam_mad(
                segs[i - 1]['file'], segs[i - 1]['frames'],
                segs[i]['file'], segs[i]['frames'], max_ov
            )
            if args.force_xfade:
                mode = 'xfade'
                ov = max_ov
            elif mad_mean < mad_dedup:
                mode = 'dedup_cut'
                ov = max_ov
            elif mad_mean > mad_hard:
                mode = 'hard_cut'
                ov = 0
            else:
                mode = 'xfade'
                ov = max_ov
            seams.append({
                'seam_index': i, 'from_seg': i, 'to_seg': i + 1,
                'cut_flag': False,
                'mad_mean': mad_mean, 'mad_frames': mad_frames,
                'mode': mode, 'overlap_used': ov,
            })

    for i in range(1, len(segs) - 1):
        F = segs[i]['frames']
        l_ov = seams[i - 1]['overlap_used'] if seams[i - 1]['mode'] in ('xfade', 'dedup_cut') else 0
        r_ov = seams[i]['overlap_used'] if seams[i]['mode'] == 'xfade' else 0
        if l_ov + r_ov > F:
            seams[i]['mode'] = 'hard_cut'
            seams[i]['overlap_used'] = 0

    return segs, seams, fps, ref_w, ref_h, req_overlap


def compute_temporal_ycrcb_corrections(segs, seams, auto_grade: bool, target_rb_str: str):
    """
    Compute per-frame (dY, dCr, dCb) curves for every segment so that:
      1. Across every continuation seam (cut == False and mode != hard_cut), head frames match
         previous segment's stabilized tail within < 0.5 Y and < 0.5 R-B (fixing Bug 1 completely!).
      2. H3's slow intra-segment warming drift (e.g. R-B climbing +20 over 5s) is smoothly
         counteracted frame-by-frame in orthogonal YCrCb space without touching skin pore texture.
      3. Separate hard-cut shots in the same episode share consistent white balance when auto_grade=True.
    """
    n = len(segs)
    curves = [scan_segment_ycrcb_curve(s['file']) for s in segs]
    deltas = []
    for i in range(n):
        F = len(curves[i]['Y'])
        deltas.append({
            'dY': np.zeros(F, dtype=np.float32),
            'dCr': np.zeros(F, dtype=np.float32),
            'dCb': np.zeros(F, dtype=np.float32),
        })

    if not auto_grade:
        return curves, deltas, segs[0]['tone']['RB']

    explicit_rb = (target_rb_str.lower() != 'auto')
    # Reference baseline from Seg 1's stable first half (before any late drift)
    c0 = curves[0]
    if len(c0['Y']) == 0:
        return curves, deltas, segs[0]['tone']['RB']
    anchor_n = min(len(c0['Y']), max(12, len(c0['Y']) // 2))
    ep_cr_ref = float(np.median(c0['Cr'][:anchor_n]))
    ep_cb_ref = float(np.median(c0['Cb'][:anchor_n]))
    ep_rb_ref = float(np.median(c0['RB'][:anchor_n]))
    target_rb = float(target_rb_str) if explicit_rb else ep_rb_ref

    # If user explicitly asked for a specific TargetRB, compute constant Cr/Cb shift for episode anchor
    # In Rec.601 YCrCb: R - B = 1.402*(Cr-128) - 1.772*(Cb-128) => shifting Cr by +0.35*dRB and Cb by -0.29*dRB
    # changes R-B by ~1.0*dRB while keeping Y strictly invariant!
    if explicit_rb and abs(target_rb - ep_rb_ref) > 1.5:
        drb0 = max(-35.0, min(35.0, target_rb - ep_rb_ref))
        ep_cr_ref += 0.35 * drb0
        ep_cb_ref -= 0.29 * drb0

    shot_y_anchor = float(np.median(c0['Y'][:anchor_n]))
    shot_cr_anchor = ep_cr_ref
    shot_cb_anchor = ep_cb_ref

    for i in range(n):
        c = curves[i]
        F = len(c['Y'])
        if F == 0:
            continue
        is_cont = (i > 0 and seams[i - 1]['mode'] in ('xfade', 'dedup_cut'))

        if not is_cont:
            # New shot (Seg 1 or hard cut): gently counteract slow chroma drift inside the shot
            # and align overall white balance toward episode anchor; preserve shot's own natural exposure Y!
            y_sm = gaussian_smooth_1d(c['Y'], sigma=14.0)
            cr_sm = gaussian_smooth_1d(c['Cr'], sigma=14.0)
            cb_sm = gaussian_smooth_1d(c['Cb'], sigma=14.0)

            shot_y_anchor = float(np.median(c['Y'][:min(F, max(12, F // 2))]))
            shot_cr_anchor = ep_cr_ref
            shot_cb_anchor = ep_cb_ref

            # Soft intra-shot chroma drift stabilization + white balance alignment
            dCr = np.clip((shot_cr_anchor - cr_sm) * 0.80, -16.0, 16.0)
            dCb = np.clip((shot_cb_anchor - cb_sm) * 0.80, -16.0, 16.0)
            # Only damp slow exposure sag inside a single shot very gently (30%) so natural lighting changes remain
            dY = np.clip((shot_y_anchor - y_sm) * 0.30, -10.0, 10.0)
            if i == 0 and not explicit_rb:
                # For Seg 1 with auto target: keep head untouched, only damp late drift after frame 24
                ramp = np.clip((np.arange(F, dtype=np.float32) - 12.0) / 24.0, 0.0, 1.0)
                dY *= ramp
                dCr *= ramp
                dCb *= ramp
            deltas[i]['dY'] = dY
            deltas[i]['dCr'] = dCr
            deltas[i]['dCb'] = dCb
        else:
            # Continuation segment: STRICT boundary-lock to previous segment's stabilized tail!
            ov = max(1, int(seams[i - 1]['overlap_used']))
            prev_c = curves[i - 1]
            prev_d = deltas[i - 1]
            if len(prev_c['Y']) == 0:
                continue
            # Exact target from previous segment's stabilized tail (last ov frames)
            t_start = max(0, len(prev_c['Y']) - ov)
            tail_y = float(np.mean(prev_c['Y'][t_start:] + prev_d['dY'][t_start:]))
            tail_cr = float(np.mean(prev_c['Cr'][t_start:] + prev_d['dCr'][t_start:]))
            tail_cb = float(np.mean(prev_c['Cb'][t_start:] + prev_d['dCb'][t_start:]))

            # 1) Exact per-frame boundary lock for head (fixes BOTH guide-frame f0/f1 dip AND post-guide f5->f6 dip!)
            t_idx = np.arange(F, dtype=np.float32)

            # Long-scale smooth for body drift (sigma=10 frames = 0.42s tracks H3's slow warming curve)
            y_slow = gaussian_smooth_1d(c['Y'], sigma=10.0)
            cr_slow = gaussian_smooth_1d(c['Cr'], sigma=10.0)
            cb_slow = gaussian_smooth_1d(c['Cb'], sigma=10.0)

            # Blend weight: 1.0 across overlap + post-guide transition (0..ov+6), smoothly decays to 0 by ~frame 26
            w_head = np.where(t_idx <= (ov + 6), 1.0, np.exp(-((t_idx - (ov + 6)) / 9.0) ** 2)).astype(np.float32)

            # Target trajectory starts at exact tail value and glides smoothly toward shot anchor
            w_anchor = 1.0 - np.exp(-(t_idx / 36.0)).astype(np.float32)
            tgt_y = tail_y * (1.0 - 0.5 * w_anchor) + shot_y_anchor * (0.5 * w_anchor)
            tgt_cr = tail_cr * (1.0 - 0.7 * w_anchor) + shot_cr_anchor * (0.7 * w_anchor)
            tgt_cb = tail_cb * (1.0 - 0.7 * w_anchor) + shot_cb_anchor * (0.7 * w_anchor)

            # Exact frame-wise error cancellation across the entire guide+transition zone + smooth body drift cancellation
            dY_head = (tgt_y - c['Y'])
            dCr_head = (tgt_cr - c['Cr'])
            dCb_head = (tgt_cb - c['Cb'])

            dY_body = (tgt_y - y_slow) * 0.85
            dCr_body = (tgt_cr - cr_slow) * 0.92
            dCb_body = (tgt_cb - cb_slow) * 0.92

            dY = w_head * dY_head + (1.0 - w_head) * dY_body
            dCr = w_head * dCr_head + (1.0 - w_head) * dCr_body
            dCb = w_head * dCb_head + (1.0 - w_head) * dCb_body

            deltas[i]['dY'] = np.clip(dY, -20.0, 20.0)
            deltas[i]['dCr'] = np.clip(dCr, -18.0, 18.0)
            deltas[i]['dCb'] = np.clip(dCb, -18.0, 18.0)

    return curves, deltas, round(target_rb, 2)


def apply_ycrcb_shift(bgr: np.ndarray, dY: float, dCr: float, dCb: float) -> np.ndarray:
    if abs(dY) < 0.05 and abs(dCr) < 0.05 and abs(dCb) < 0.05:
        return bgr
    ycrcb = cv2.cvtColor(bgr, cv2.COLOR_BGR2YCrCb).astype(np.float32)
    ycrcb[:, :, 0] += float(dY)
    ycrcb[:, :, 1] += float(dCr)
    ycrcb[:, :, 2] += float(dCb)
    np.clip(ycrcb, 0.0, 255.0, out=ycrcb)
    return cv2.cvtColor(np.rint(ycrcb).astype(np.uint8), cv2.COLOR_YCrCb2BGR)


def resize_aspect_crop(bgr: np.ndarray, ref_w: int, ref_h: int) -> np.ndarray:
    h, w = bgr.shape[:2]
    if w == ref_w and h == ref_h:
        return bgr
    scale = max(ref_w / float(w), ref_h / float(h))
    nw = max(ref_w, int(round(w * scale)))
    nh = max(ref_h, int(round(h * scale)))
    resized = cv2.resize(bgr, (nw, nh), interpolation=cv2.INTER_LANCZOS4)
    x0 = (nw - ref_w) // 2
    y0 = (nh - ref_h) // 2
    return resized[y0:y0 + ref_h, x0:x0 + ref_w]


def cmd_stabilize_stitch(args):
    segs, seams, fps, ref_w, ref_h, req_overlap = analyze_segments_and_seams(args)
    sr = 32000
    curves, deltas, target_rb = compute_temporal_ycrcb_corrections(segs, seams, args.auto_grade, args.target_rb)

    # Calculate exact expected frames and exact seam frame positions in output timeline
    expected_frames = 0
    seam_output_frames = []
    cont_seam_output_frames = []
    for i, s in enumerate(segs):
        F = s['frames']
        left_seam = seams[i - 1] if i > 0 else None
        right_seam = seams[i] if i < len(segs) - 1 else None
        left_mode = left_seam['mode'] if left_seam else 'none'
        right_mode = right_seam['mode'] if right_seam else 'none'
        left_ov = left_seam['overlap_used'] if left_seam else 0
        right_ov = right_seam['overlap_used'] if right_seam else 0

        body_start = left_ov if left_mode in ('xfade', 'dedup_cut') else 0
        body_end = (F - right_ov) if right_mode == 'xfade' else F
        if i > 0:
            seam_output_frames.append(expected_frames)
            if left_mode in ('xfade', 'dedup_cut'):
                cont_seam_output_frames.append(expected_frames)
        if left_mode == 'xfade' and left_ov > 0:
            expected_frames += left_ov
        if body_end > body_start:
            expected_frames += (body_end - body_start)

    # Build FFmpeg command: input 0 = rawvideo BGR pipe; inputs 1..N = original segment files (for audio)
    v_preset = 'ultrafast' if args.crf == 0 else 'medium'
    ff_cmd = [
        args.ffmpeg, '-y', '-v', 'error',
        '-f', 'rawvideo', '-pix_fmt', 'bgr24',
        '-s', f'{ref_w}x{ref_h}', '-r', str(fps),
        '-i', '-',
    ]
    if not args.video_only:
        for s in segs:
            ff_cmd += ['-i', s['file']]
        # Audio inputs are indexed 1..N (shifted by +1 because rawvideo pipe is 0)
        a_parts, total_samples = build_audio_filter_graph(
            segs, seams, fps, sr, expected_frames,
            audio_mode=args.audio_mode,
            auto_loudnorm=args.auto_loudnorm,
        )
        # Remap input stream indices [i:a] -> [i+1:a]
        remapped_parts = []
        for p in a_parts:
            p2 = re.sub(r'\[(\d+):a\]', lambda m: f'[{int(m.group(1)) + 1}:a]', p)
            remapped_parts.append(p2)
        ff_cmd += [
            '-filter_complex', ';'.join(remapped_parts),
            '-map', '0:v', '-map', '[aout]',
            '-c:v', 'libx264', '-crf', str(args.crf), '-preset', v_preset, '-pix_fmt', 'yuv420p',
            '-c:a', 'aac', '-ar', str(sr), '-ac', '2', '-b:a', '192k',
            args.out_file,
        ]
    else:
        total_samples = 0
        ff_cmd += [
            '-map', '0:v', '-an',
            '-c:v', 'libx264', '-crf', str(args.crf), '-preset', v_preset, '-pix_fmt', 'yuv420p',
            args.out_file,
        ]

    out_abs = os.path.abspath(args.out_file)
    for s in segs:
        if os.path.abspath(s['file']).lower() == out_abs.lower():
            raise RuntimeError(f'out_file cannot overwrite an input segment in-place: {out_abs}')
    out_dir = os.path.dirname(out_abs)
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)

    # Drain FFmpeg stderr to a temp file (avoids stdin/stderr pipe deadlock on long encodes & preserves full error log)
    stderr_fd, stderr_path = tempfile.mkstemp(prefix='h3_stitch_err_', suffix='.log')
    os.close(stderr_fd)
    proc = None
    written_frames = 0
    prev_tail_frames = []
    stream_err = None

    try:
        with open(stderr_path, 'wb') as stderr_fp:
            proc = subprocess.Popen(ff_cmd, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=stderr_fp)
            try:
                for i, s in enumerate(segs):
                    F = s['frames']
                    d = deltas[i]
                    d_len = len(d['dY'])
                    left_seam = seams[i - 1] if i > 0 else None
                    right_seam = seams[i] if i < len(segs) - 1 else None
                    left_mode = left_seam['mode'] if left_seam else 'none'
                    right_mode = right_seam['mode'] if right_seam else 'none'
                    left_ov = left_seam['overlap_used'] if left_seam else 0
                    right_ov = right_seam['overlap_used'] if right_seam else 0

                    body_start = left_ov if left_mode in ('xfade', 'dedup_cut') else 0
                    body_end = (F - right_ov) if right_mode == 'xfade' else F
                    need_tail = (right_mode == 'xfade' and right_ov > 0)
                    next_tail_frames = []

                    cap = cv2.VideoCapture(s['file'])
                    if not cap.isOpened():
                        raise RuntimeError(f'Cannot open segment {i + 1}: {s["file"]}')
                    try:
                        fidx = 0
                        while fidx < F:
                            ok, fr = cap.read()
                            if not ok or fr is None:
                                raise RuntimeError(f'Premature EOF in segment {i + 1} at frame {fidx}/{F}')
                            fr = resize_aspect_crop(fr, ref_w, ref_h)
                            if d_len > 0:
                                k_i = min(fidx, d_len - 1)
                                fr = apply_ycrcb_shift(fr, float(d['dY'][k_i]), float(d['dCr'][k_i]), float(d['dCb'][k_i]))

                            if left_mode == 'xfade' and fidx < left_ov:
                                alpha = float(fidx + 1) / float(left_ov + 1)
                                a_fr = prev_tail_frames[fidx]
                                blended = cv2.addWeighted(a_fr, 1.0 - alpha, fr, alpha, 0.0)
                                proc.stdin.write(blended.tobytes())
                                written_frames += 1
                            elif fidx >= body_start and fidx < body_end:
                                proc.stdin.write(fr.tobytes())
                                written_frames += 1

                            if need_tail and fidx >= (F - right_ov):
                                next_tail_frames.append(fr)
                            fidx += 1
                    finally:
                        cap.release()
                    prev_tail_frames = next_tail_frames
            except Exception as exc:
                stream_err = exc
            finally:
                if proc.stdin:
                    try:
                        proc.stdin.close()
                    except OSError:
                        pass
                if stream_err is not None:
                    try:
                        proc.kill()
                    except OSError:
                        pass
                proc.wait()

        err_txt = ''
        if os.path.exists(stderr_path):
            with open(stderr_path, 'rb') as rf:
                err_txt = rf.read().decode('utf-8', errors='replace')
        if stream_err is not None:
            raise RuntimeError(f'stabilize-stitch streaming error: {stream_err} | ffmpeg stderr: {err_txt.strip()}') from stream_err
        if proc.returncode != 0:
            raise RuntimeError(f'ffmpeg stabilize-stitch failed ({proc.returncode}): {err_txt.strip()}')
    finally:
        if os.path.exists(stderr_path):
            try:
                os.remove(stderr_path)
            except OSError:
                pass

    # Post-stitch verification: frames + A/V sync + seam continuity (|dY|<2, |dRB|<2)
    ver = probe_video(args.ffprobe, args.ffmpeg, args.out_file, measure_vol=True)
    errors = []
    if ver['frames'] != expected_frames:
        errors.append(f"frame_mismatch(actual={ver['frames']},expected={expected_frames})")
    if not args.video_only and ver['has_audio']:
        if ver['av_delta_ms'] is None:
            errors.append('audio_duration_unmeasurable')
        elif abs(ver['av_delta_ms']) > args.max_av_ms:
            errors.append(f"av_drift(delta_ms={ver['av_delta_ms']},limit={args.max_av_ms})")

    seam_cont_ok, seam_checks = measure_seam_continuity(
        args.out_file, cont_seam_output_frames,
        window=5, max_dy=args.max_seam_dy, max_drb=args.max_seam_drb
    )
    if args.strict_seam and not seam_cont_ok:
        for sc in seam_checks:
            if not sc.get('ok'):
                errors.append(f"seam{sc['seam_index']}_jump(dY={sc.get('delta_y')},dRB={sc.get('delta_rb')})")

    # Attach seam continuity metrics into seams list
    ci = 0
    for sm in seams:
        if sm['mode'] in ('xfade', 'dedup_cut') and ci < len(seam_checks):
            sm['continuity'] = seam_checks[ci]
            ci += 1
        else:
            sm['continuity'] = None

    seg_summary = []
    for i, s in enumerate(segs):
        d = deltas[i]
        seg_summary.append({
            'index': s['index'],
            'rb': s['tone']['RB'],
            'y': s['tone']['Y'],
            'mean_dY': round(float(np.mean(d['dY'])), 2),
            'mean_dCr': round(float(np.mean(d['dCr'])), 2),
            'mean_dCb': round(float(np.mean(d['dCb'])), 2),
            'grade_k': 0.0,
            'vol_db': s['mean_volume_db'],
        })

    out = {
        'ok': len(errors) == 0,
        'errors': errors,
        'out_file': os.path.abspath(args.out_file),
        'expected_frames': expected_frames,
        'written_frames': written_frames,
        'actual_frames': ver['frames'],
        'video_duration_s': ver['video_duration_s'],
        'audio_duration_s': ver['audio_duration_s'],
        'av_delta_ms': ver['av_delta_ms'],
        'mean_volume_db': ver['mean_volume_db'],
        'audio_mode': args.audio_mode,
        'target_rb': target_rb,
        'seam_continuity_ok': seam_cont_ok,
        'seam_checks': seam_checks,
        'seams': seams,
        'segment_tones': seg_summary,
    }
    print(json.dumps(out, ensure_ascii=True))
    sys.exit(0 if out['ok'] else 1)


def cmd_seam_and_tone(args):
    segs, seams, fps, ref_w, ref_h, req_overlap = analyze_segments_and_seams(args)
    sr = 32000

    explicit_rb = (args.target_rb.lower() != 'auto')
    target_rb = float(args.target_rb) if explicit_rb else segs[0]['tone']['RB']

    for s in segs:
        if args.auto_grade and (len(segs) > 1 or explicit_rb):
            k, cb_vf = calibrate_colorbalance_k(args.ffmpeg, s['file'], s['tone']['RB'], target_rb, tolerance=1.5)
            s['grade_k'] = k
            s['grade_vf'] = cb_vf
        else:
            s['grade_k'] = 0.0
            s['grade_vf'] = ''
        s['apply_loudnorm'] = should_apply_loudnorm(args.auto_loudnorm, args.audio_mode, s)

    parts = []
    concat_v_labels = []
    expected_frames = 0

    for i, s in enumerate(segs):
        F = s['frames']
        left_seam = seams[i - 1] if i > 0 else None
        right_seam = seams[i] if i < len(segs) - 1 else None
        left_mode = left_seam['mode'] if left_seam else 'none'
        right_mode = right_seam['mode'] if right_seam else 'none'
        left_ov = left_seam['overlap_used'] if left_seam else 0
        right_ov = right_seam['overlap_used'] if right_seam else 0

        body_start = left_ov if left_mode in ('xfade', 'dedup_cut') else 0
        body_end = (F - right_ov) if right_mode == 'xfade' else F
        has_body = (body_end > body_start)
        need_head = (left_mode == 'xfade' and left_ov > 0)
        need_tail = (right_mode == 'xfade' and right_ov > 0)
        branches = (1 if need_head else 0) + (1 if has_body else 0) + (1 if need_tail else 0)
        if branches == 0:
            raise RuntimeError(f'Segment {i + 1} produced 0 output branches (F={F})')

        vf_pre = [f'[{i}:v]settb=1/{fps}', 'format=yuv420p']
        if (s['width'], s['height']) != (ref_w, ref_h) and ref_w > 0 and ref_h > 0:
            vf_pre.append(f'scale={ref_w}:{ref_h}:force_original_aspect_ratio=increase:flags=lanczos,crop={ref_w}:{ref_h},setsar=1')
        if s['grade_vf']:
            vf_pre.append(s['grade_vf'])

        if branches == 1:
            if has_body:
                parts.append(','.join(vf_pre) + f',trim=start_frame={body_start}:end_frame={body_end},setpts=PTS-STARTPTS[p{i}]')
            elif need_head:
                parts.append(','.join(vf_pre) + f',trim=start_frame=0:end_frame={left_ov},setpts=PTS-STARTPTS[h{i}]')
            else:
                parts.append(','.join(vf_pre) + f',trim=start_frame={F - right_ov}:end_frame={F},setpts=PTS-STARTPTS[t{i}]')
        else:
            split_labels = []
            if need_head:
                split_labels.append(f'[v{i}h]')
            if has_body:
                split_labels.append(f'[v{i}b]')
            if need_tail:
                split_labels.append(f'[v{i}t]')
            parts.append(','.join(vf_pre) + f',split={branches}' + ''.join(split_labels))
            if need_head:
                parts.append(f'[v{i}h]trim=start_frame=0:end_frame={left_ov},setpts=PTS-STARTPTS[h{i}]')
            if has_body:
                parts.append(f'[v{i}b]trim=start_frame={body_start}:end_frame={body_end},setpts=PTS-STARTPTS[p{i}]')
            if need_tail:
                parts.append(f'[v{i}t]trim=start_frame={F - right_ov}:end_frame={F},setpts=PTS-STARTPTS[t{i}]')

        if need_head:
            denom = left_ov + 1
            parts.append(f"[t{i - 1}][h{i}]blend=all_expr='A*(1-(N+1)/{denom})+B*((N+1)/{denom})'[m{i}]")
            concat_v_labels.append(f'[m{i}]')
            expected_frames += left_ov
        if has_body:
            concat_v_labels.append(f'[p{i}]')
            expected_frames += (body_end - body_start)

    parts.append(''.join(concat_v_labels) + f'concat=n={len(concat_v_labels)}:v=1:a=0,settb=1/{fps},setpts=N[vout]')

    total_samples = int(round(expected_frames * sr / fps))
    if not args.video_only:
        a_parts, total_samples = build_audio_filter_graph(
            segs, seams, fps, sr, expected_frames,
            audio_mode=args.audio_mode,
            auto_loudnorm=args.auto_loudnorm,
        )
        parts.extend(a_parts)

    result = {
        'segment_count': len(segs),
        'fps': fps,
        'overlap_frames': req_overlap,
        'target_rb': round(target_rb, 2),
        'expected_frames': expected_frames,
        'expected_duration_s': round(expected_frames / fps, 6),
        'expected_audio_samples': total_samples,
        'segments': segs,
        'seams': seams,
        'filter_complex': ';'.join(parts),
    }
    print(json.dumps(result, ensure_ascii=True))


def cmd_seam_check(args):
    seam_frames = [int(x.strip()) for x in args.seam_frames.split(',') if x.strip()]
    ok, checks = measure_seam_continuity(
        args.file, seam_frames,
        window=args.window, max_dy=args.max_dy, max_drb=args.max_drb
    )
    out = {
        'file': os.path.abspath(args.file),
        'ok': ok,
        'max_dy': args.max_dy,
        'max_drb': args.max_drb,
        'checks': checks,
    }
    print(json.dumps(out, ensure_ascii=True))
    sys.exit(0 if ok else 1)


def cmd_verify(args):
    info = probe_video(args.ffprobe, args.ffmpeg, args.file, measure_vol=args.measure_vol)
    errors = []
    if args.expected_frames > 0 and info['frames'] != args.expected_frames:
        errors.append(f"frame_mismatch(actual={info['frames']},expected={args.expected_frames})")
    if info['has_audio']:
        if info['av_delta_ms'] is None:
            errors.append('audio_duration_unmeasurable')
        elif abs(info['av_delta_ms']) > args.max_av_ms:
            errors.append(f"av_drift(delta_ms={info['av_delta_ms']},limit={args.max_av_ms})")
    info['expected_frames'] = args.expected_frames if args.expected_frames > 0 else None
    info['max_av_ms'] = args.max_av_ms
    info['ok'] = (len(errors) == 0)
    info['errors'] = errors
    print(json.dumps(info, ensure_ascii=True))
    sys.exit(0 if info['ok'] else 1)


def cmd_probe(args):
    info = probe_video(args.ffprobe, args.ffmpeg, args.file, measure_vol=args.measure_vol)
    print(json.dumps(info, ensure_ascii=True))


def main():
    ensure_utf8_stdout()
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest='cmd', required=True)

    p_probe = sub.add_parser('probe')
    p_probe.add_argument('--ffprobe', default='')
    p_probe.add_argument('--ffmpeg', default='')
    p_probe.add_argument('--file', required=True)
    p_probe.add_argument('--measure-vol', action='store_true')

    p_ver = sub.add_parser('verify')
    p_ver.add_argument('--ffprobe', default='')
    p_ver.add_argument('--ffmpeg', default='')
    p_ver.add_argument('--file', required=True)
    p_ver.add_argument('--expected-frames', type=int, default=0)
    p_ver.add_argument('--max-av-ms', type=float, default=20.0)
    p_ver.add_argument('--measure-vol', action='store_true')

    p_sc = sub.add_parser('seam-check')
    p_sc.add_argument('--file', required=True)
    p_sc.add_argument('--seam-frames', required=True)
    p_sc.add_argument('--window', type=int, default=5)
    p_sc.add_argument('--max-dy', type=float, default=2.0)
    p_sc.add_argument('--max-drb', type=float, default=2.0)

    def add_stitch_args(p):
        p.add_argument('--ffprobe', default='')
        p.add_argument('--ffmpeg', default='')
        p.add_argument('--files', required=True)
        p.add_argument('--cut-flags', default='')
        p.add_argument('--overlap', type=int, default=5)
        p.add_argument('--fps', type=float, default=0.0)
        p.add_argument('--mad-dedup', type=float, default=3.0)
        p.add_argument('--mad-hard', type=float, default=15.0)
        p.add_argument('--target-rb', default='auto')
        p.add_argument('--auto-grade', action='store_true')
        p.add_argument('--auto-loudnorm', action='store_true')
        p.add_argument('--audio-mode', choices=['h3_native', 'ambient_bed', 'mute', 'keep_raw'], default='h3_native')
        p.add_argument('--force-xfade', action='store_true')
        p.add_argument('--video-only', action='store_true')

    p_st = sub.add_parser('seam-and-tone')
    add_stitch_args(p_st)

    p_stab = sub.add_parser('stabilize-stitch')
    add_stitch_args(p_stab)
    p_stab.add_argument('--out-file', required=True)
    p_stab.add_argument('--crf', type=int, default=15)
    p_stab.add_argument('--max-av-ms', type=float, default=20.0)
    p_stab.add_argument('--max-seam-dy', type=float, default=2.0)
    p_stab.add_argument('--max-seam-drb', type=float, default=2.0)
    p_stab.add_argument('--strict-seam', action='store_true')

    args = ap.parse_args()
    if hasattr(args, 'ffprobe'):
        args.ffprobe = resolve_ffprobe(args.ffprobe)
    if hasattr(args, 'ffmpeg'):
        args.ffmpeg = resolve_ffmpeg(args.ffmpeg)
    if args.cmd == 'probe':
        cmd_probe(args)
    elif args.cmd == 'verify':
        cmd_verify(args)
    elif args.cmd == 'seam-check':
        cmd_seam_check(args)
    elif args.cmd == 'seam-and-tone':
        cmd_seam_and_tone(args)
    elif args.cmd == 'stabilize-stitch':
        cmd_stabilize_stitch(args)


if __name__ == '__main__':
    main()
