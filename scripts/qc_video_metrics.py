#!/usr/bin/env python3
"""
Resolution-normalized & tone-aware OpenCV + FFmpeg QC evaluator for MiniMax-H3 segments.
Hardened against: short/unindexed streams (total <= 0 or < 4), false 'Audio:' metadata matches,
unreadable video streams (0 decoded frames -> FAIL), NaN fps, and PS 5.1 stdout encoding.
"""
import argparse
import json
import math
import os
import re
import subprocess
import sys
import cv2
import numpy as np

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
from workbench_config import TONE_RB_RANGES as _BASE_TONES, ensure_utf8_stdout, resolve_ffmpeg

TONE_RB_RANGES = dict(_BASE_TONES)
TONE_RB_RANGES['auto'] = (8.0, 36.0)


def probe_audio_mean_volume(ffmpeg_path: str, video_path: str):
    cmd = [ffmpeg_path, '-hide_banner', '-i', video_path, '-vn', '-af', 'volumedetect', '-f', 'null', '-']
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding='utf-8', errors='replace')
    stderr = proc.stderr
    # Match actual ffmpeg stream declaration line (never raw metadata/filename substring)
    has_audio = bool(re.search(r'^\s*Stream #\d+:\d+[^:]*:\s+Audio:', stderr, re.M))
    if not has_audio:
        return False, None
    m = re.search(r'mean_volume:\s*([-+]?(?:[0-9]+(?:\.[0-9]+)?|inf))\s*dB', stderr, re.I)
    if not m:
        return True, None
    val_s = m.group(1).lower()
    if 'inf' in val_s:
        return True, -91.0
    return True, float(val_s)


def normalize_short_edge(gray: np.ndarray, target_short: int = 480) -> np.ndarray:
    h, w = gray.shape[:2]
    short = min(h, w)
    if short == target_short or short <= 0:
        return gray
    scale = target_short / float(short)
    nw = max(16, int(round(w * scale)))
    nh = max(16, int(round(h * scale)))
    interp = cv2.INTER_AREA if scale < 1.0 else cv2.INTER_CUBIC
    return cv2.resize(gray, (nw, nh), interpolation=interp)


def analyze_video(video_path: str, ffmpeg_path: str, samples: int = 24, norm_short: int = 480):
    cap = cv2.VideoCapture(video_path)
    if not cap.isOpened():
        raise RuntimeError(f'Cannot open video: {video_path}')
    total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    raw_fps = cap.get(cv2.CAP_PROP_FPS)
    fps = float(raw_fps) if (raw_fps is not None and math.isfinite(raw_fps) and raw_fps > 0) else 24.0
    width = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH) or 0)
    height = int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT) or 0)

    frames_list = []
    if total > 0:
        n = max(1, min(samples, total))
        idxs = np.unique(np.linspace(0, total - 1, n, dtype=int))
        for fi in idxs:
            cap.set(cv2.CAP_PROP_POS_FRAMES, int(fi))
            ok, frame = cap.read()
            if ok and frame is not None:
                frames_list.append(frame)
    else:
        # Bounded streaming fallback for unindexed containers (prevents RAM OOM)
        max_keep = max(1, int(samples))
        kept = []
        f_idx = 0
        stride = 1
        while True:
            ok, frame = cap.read()
            if not ok or frame is None:
                break
            if f_idx % stride == 0:
                kept.append(frame)
                if len(kept) > max_keep * 2:
                    kept = kept[::2]
                    stride *= 2
            f_idx += 1
        total = f_idx
        if kept:
            n = max(1, min(max_keep, len(kept)))
            idxs = np.unique(np.linspace(0, len(kept) - 1, n, dtype=int))
            frames_list = [kept[int(fi)] for fi in idxs]
    cap.release()

    ys, rbs, rois_norm, rois_raw, mads = [], [], [], [], []
    prev_norm = None
    black_run = 0
    max_black_run = 0

    for frame in frames_list:
        b, g, r = frame[:, :, 0].mean(), frame[:, :, 1].mean(), frame[:, :, 2].mean()
        y = 0.299 * r + 0.587 * g + 0.114 * b
        rb = r - b
        ys.append(float(y))
        rbs.append(float(rb))
        if y < 8.0:
            black_run += 1
            if black_run > max_black_run:
                max_black_run = black_run
        else:
            black_run = 0

        gray = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)
        h, w = gray.shape
        roi_raw = gray[int(h * 0.20):int(h * 0.80), int(w * 0.20):int(w * 0.80)]
        rois_raw.append(float(cv2.Laplacian(roi_raw, cv2.CV_64F).var()))

        gnorm = normalize_short_edge(gray, norm_short)
        nh, nw = gnorm.shape
        roi_n = gnorm[int(nh * 0.20):int(nh * 0.80), int(nw * 0.20):int(nw * 0.80)]
        rois_norm.append(float(cv2.Laplacian(roi_n, cv2.CV_64F).var()))

        if prev_norm is not None and prev_norm.shape == gnorm.shape:
            mad = float(np.mean(np.abs(gnorm.astype(np.float32) - prev_norm.astype(np.float32))))
            mads.append(mad)
        prev_norm = gnorm

    has_audio, mean_vol = probe_audio_mean_volume(ffmpeg_path, video_path)

    return {
        'file': os.path.abspath(video_path),
        'name': os.path.splitext(os.path.basename(video_path))[0],
        'width': width,
        'height': height,
        'frames': total,
        'decoded_samples': len(ys),
        'fps': round(fps, 3),
        'max_consecutive_black': max_black_run,
        'mad_median': round(float(np.median(mads)), 2) if mads else 0.0,
        'sharpness_roi': round(float(np.mean(rois_norm)), 1) if rois_norm else 0.0,
        'sharpness_raw': round(float(np.mean(rois_raw)), 1) if rois_raw else 0.0,
        'mean_y': round(float(np.mean(ys)), 1) if ys else 0.0,
        'mean_rb': round(float(np.mean(rbs)), 1) if rbs else 0.0,
        'has_audio': has_audio,
        'mean_volume_db': round(mean_vol, 1) if mean_vol is not None else None,
    }


def main():
    ensure_utf8_stdout()
    ap = argparse.ArgumentParser()
    ap.add_argument('--files', required=True, help='Semicolon-separated video paths')
    ap.add_argument('--ffmpeg', default='')
    ap.add_argument('--samples', type=int, default=24)
    ap.add_argument('--tone', default='auto', choices=list(TONE_RB_RANGES.keys()))
    ap.add_argument('--norm-short', type=int, default=480)
    ap.add_argument('--sharp-floor', type=float, default=30.0)
    ap.add_argument('--min-vol-db', type=float, default=-30.0)
    ap.add_argument('--allow-silent', action='store_true', help='Do not FAIL on silent/no-audio ambient clips')
    args = ap.parse_args()

    ffmpeg_path = resolve_ffmpeg(args.ffmpeg)
    paths = [p.strip() for p in args.files.split(';') if p.strip()]
    rows = [analyze_video(p, ffmpeg_path, args.samples, args.norm_short) for p in paths]

    rb_lo, rb_hi = TONE_RB_RANGES.get(args.tone, TONE_RB_RANGES['auto'])
    valid_sharps = [r['sharpness_roi'] for r in rows if r['decoded_samples'] > 0]
    ep_sharp_mean = float(np.mean(valid_sharps)) if valid_sharps else 0.0
    sharp_rel_thresh = (ep_sharp_mean * 0.75) if len(valid_sharps) > 1 else 0.0
    sharp_thresh = max(float(args.sharp_floor), sharp_rel_thresh)

    for r in rows:
        fails, warns = [], []
        if r['decoded_samples'] == 0:
            fails.append('no_decodable_video_frames')
        if r['max_consecutive_black'] >= 2:
            fails.append(f"black_frames({r['max_consecutive_black']})")
        if not args.allow_silent:
            if not r['has_audio']:
                fails.append('no_audio')
            elif r['mean_volume_db'] is None or r['mean_volume_db'] <= args.min_vol_db:
                fails.append(f"low_volume({r['mean_volume_db']}dB<={args.min_vol_db}dB)")

        if r['decoded_samples'] > 1 and r['mad_median'] < 0.5:
            warns.append(f"freeze(mad={r['mad_median']})")
        if r['sharpness_roi'] < sharp_thresh:
            warns.append(f"low_sharp({r['sharpness_roi']}<{sharp_thresh:.1f})")
        if r['mean_rb'] < rb_lo or r['mean_rb'] > rb_hi:
            warns.append(f"tone_rb({r['mean_rb']}!=[{rb_lo:.0f},{rb_hi:.0f}])")

        if fails:
            r['status'] = 'FAIL'
        elif warns:
            r['status'] = 'WARN'
        else:
            r['status'] = 'PASS'
        r['fails'] = fails
        r['warns'] = warns
        r['sharp_threshold'] = round(sharp_thresh, 1)
        r['tone'] = args.tone
        r['rb_range'] = [rb_lo, rb_hi]

    print(json.dumps({
        'segment_count': len(rows),
        'tone': args.tone,
        'norm_short_edge': args.norm_short,
        'rb_range': [rb_lo, rb_hi],
        'episode_sharpness_mean': round(ep_sharp_mean, 1),
        'has_fail': any(r['status'] == 'FAIL' for r in rows),
        'has_warn': any(r['status'] == 'WARN' for r in rows),
        'segments': rows,
    }, ensure_ascii=True))


if __name__ == '__main__':
    main()
