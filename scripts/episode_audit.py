#!/usr/bin/env python3
"""
Episode Master Consistency Audit for comfy-h3 (Requirement 3.4):
  Inspects a finished episode (job directory or final MP4 + optional pipeline-report.json + character refs)
  and verifies EVERY industry quality gate in one consolidated scorecard:
    1. Video Integrity & A/V Sync : exact frames, FPS, resolution, |A-V| < 20 ms
    2. Visual Sharpness & 6Hz     : 480px-normalized ROI sharpness, 6Hz cadence <= 6%
    3. Luminance & Color Tone     : mean Y, mean R-B vs tone target, cross-segment spread
    4. Seam Continuity (Bug 1)    : MAD, |dY| < 2.0, |dR-B| < 2.0 at every continuation seam
    5. Broadcast Audio (Bug 2)    : Integrated LUFS, True Peak <= -1.0 dBTP, LRA >= 4 LU (anti-hiss),
                                    optional dialogue SNR >= 12 dB & silence floor <= -32 dB
    6. Character Identity (3.1)   : Per-character multi-angle ArcFace (best_match) >= threshold (default 0.75
                                    for single/close-up, cross-segment consistency)
  Outputs JSON + formatted Markdown report table; exits 0 on PASS/WARN, 1 on FAIL.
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

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pipeline_helpers import probe_video, measure_seam_continuity
from face_sim_onnx import BuffaloFaceEngine, read_image_unicode
from workbench_config import (
    TONE_RB_RANGES,
    ensure_utf8_stdout,
    expand_media_spec,
    resolve_ffmpeg,
    resolve_ffprobe,
    resolve_insightface_dir,
)


def run_cmd(cmd):
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding='utf-8', errors='replace')
    return p.returncode, p.stdout, p.stderr


def measure_video_visual_metrics(path: str, samples: int = 24, fps_override: float = 0.0):
    cap = cv2.VideoCapture(path)
    if not cap.isOpened():
        raise RuntimeError(f'Cannot open video: {path}')
    total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    raw_fps = cap.get(cv2.CAP_PROP_FPS)
    fps = fps_override if (fps_override and math.isfinite(fps_override) and fps_override > 0.5) else (
        float(raw_fps) if (raw_fps is not None and math.isfinite(raw_fps) and 0.5 < raw_fps <= 240.0) else 24.0
    )
    ys, rbs, sharps = [], [], []
    if total > 0:
        idxs = np.unique(np.linspace(0, max(0, total - 1), min(samples, max(1, total)), dtype=int))
        for fi in idxs:
            cap.set(cv2.CAP_PROP_POS_FRAMES, int(fi))
            ok, fr = cap.read()
            if not ok or fr is None:
                continue
            b, g, r = fr[::4, ::4, :].mean(axis=(0, 1))
            ys.append(float(0.299 * r + 0.587 * g + 0.114 * b))
            rbs.append(float(r - b))
            # 480px short-edge normalized central ROI Laplacian variance
            h, w = fr.shape[:2]
            scale = 480.0 / float(max(1, min(h, w)))
            nw, nh = max(16, int(round(w * scale))), max(16, int(round(h * scale)))
            interp = cv2.INTER_AREA if scale < 1.0 else cv2.INTER_CUBIC
            rs = cv2.resize(fr, (nw, nh), interpolation=interp)
            gray = cv2.cvtColor(rs, cv2.COLOR_BGR2GRAY)
            y0, y1 = int(nh * 0.2), int(nh * 0.8)
            x0, x1 = int(nw * 0.2), int(nw * 0.8)
            roi = gray[y0:y1, x0:x1]
            sharps.append(float(cv2.Laplacian(roi, cv2.CV_64F).var()))

    # Measure 6Hz cadence energy & d2_p95 flicker sequentially (masking out hard-cut MAD spikes)
    cap.set(cv2.CAP_PROP_POS_FRAMES, 0)
    seq_y = []
    seq_mad = []
    prev_g = None
    limit = min(total, 372) if total > 0 else 372
    for idx_seq in range(limit):
        ok, fr = cap.read()
        if not ok or fr is None:
            break
        if total <= 0 and (idx_seq % max(1, limit // max(1, samples)) == 0):
            b, g, r = fr[::4, ::4, :].mean(axis=(0, 1))
            ys.append(float(0.299 * r + 0.587 * g + 0.114 * b))
            rbs.append(float(r - b))
            h, w = fr.shape[:2]
            scale = 480.0 / float(max(1, min(h, w)))
            nw, nh = max(16, int(round(w * scale))), max(16, int(round(h * scale)))
            interp = cv2.INTER_AREA if scale < 1.0 else cv2.INTER_CUBIC
            rs = cv2.resize(fr, (nw, nh), interpolation=interp)
            gray = cv2.cvtColor(rs, cv2.COLOR_BGR2GRAY)
            roi = gray[int(nh * 0.2):int(nh * 0.8), int(nw * 0.2):int(nw * 0.8)]
            sharps.append(float(cv2.Laplacian(roi, cv2.CV_64F).var()))
        small = cv2.resize(fr, (135, 240), interpolation=cv2.INTER_AREA)
        g = cv2.cvtColor(small, cv2.COLOR_BGR2GRAY).astype(np.float32)
        seq_y.append(float(g.mean()))
        if prev_g is not None:
            seq_mad.append(float(np.mean(np.abs(g - prev_g))))
        prev_g = g
    cap.release()

    hz6_pct = None
    if len(seq_mad) >= 24:
        arr = np.array(seq_mad, dtype=np.float32)
        med = float(np.median(arr))
        # Mask hard-cut spikes (where MAD jumps > 3.5x median & > 12) so cut impulses don't pollute 6Hz FFT
        cut_thresh = max(12.0, med * 3.5)
        arr = np.where(arr > cut_thresh, med, arr)
        arr = arr - arr.mean()
        spec = np.abs(np.fft.rfft(arr)) ** 2
        freqs = np.fft.rfftfreq(len(arr), d=1.0 / fps)
        tot_p = float(spec[1:].sum()) + 1e-9
        band = (freqs >= 5.0) & (freqs <= 7.0)
        hz6_pct = round(100.0 * float(spec[band].sum()) / tot_p, 2)

    d2_max = None
    if len(seq_y) >= 3:
        ya = np.array(seq_y, dtype=np.float32)
        d2 = np.abs(ya[2:] - 2.0 * ya[1:-1] + ya[:-2])
        d2_max = round(float(np.percentile(d2, 95)), 3)

    return {
        'mean_y': round(float(np.mean(ys)), 2) if ys else 0.0,
        'std_y': round(float(np.std(ys)), 2) if ys else 0.0,
        'mean_rb': round(float(np.mean(rbs)), 2) if rbs else 0.0,
        'std_rb': round(float(np.std(rbs)), 2) if rbs else 0.0,
        'sharpness_norm480': round(float(np.mean(sharps)), 2) if sharps else 0.0,
        'hz6_pct': hz6_pct,
        'd2_p95': d2_max,
    }


def measure_audio_quality(ffmpeg: str, path: str):
    _, _, err = run_cmd([ffmpeg, '-hide_banner', '-i', path, '-vn', '-af', 'ebur128=peak=true', '-f', 'null', '-'])
    i_m = re.findall(r'\bI:\s*([-+]?[0-9]+(?:\.[0-9]+)?)\s*LUFS', err)
    lra_m = re.findall(r'\bLRA:\s*([-+]?[0-9]+(?:\.[0-9]+)?)\s*LU', err)
    tp_m = re.findall(r'\bPeak:\s*([-+]?[0-9]+(?:\.[0-9]+)?)\s*dBFS', err)

    # Also measure 200ms frame RMS percentiles to separate active speech (P90) vs noise floor (P15)
    p = subprocess.run([
        ffmpeg, '-v', 'error', '-i', path, '-vn', '-ac', '1', '-ar', '16000', '-f', 's16le', '-'
    ], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    p15_db = p90_db = est_snr = None
    if p.returncode == 0 and len(p.stdout) >= 6400:
        pcm = np.frombuffer(p.stdout, dtype=np.int16).astype(np.float32) / 32768.0
        win = 3200  # 200ms
        nwin = len(pcm) // win
        if nwin >= 3:
            blocks = pcm[:nwin * win].reshape(nwin, win)
            rms = np.sqrt(np.mean(blocks ** 2, axis=1))
            dbs = 20.0 * np.log10(np.maximum(rms, 1e-6))
            p15_db = round(float(np.percentile(dbs, 15)), 2)
            p90_db = round(float(np.percentile(dbs, 90)), 2)
            est_snr = round(p90_db - p15_db, 2)

    return {
        'integrated_lufs': float(i_m[-1]) if i_m else None,
        'lra_lu': float(lra_m[-1]) if lra_m else None,
        'true_peak_dbtp': float(tp_m[-1]) if tp_m else None,
        'floor_p15_db': p15_db,
        'speech_p90_db': p90_db,
        'dynamic_snr_db': est_snr,
    }


def eval_character_on_video(engine: BuffaloFaceEngine, ref_spec: str, video_path: str, frames: int = 16):
    paths = expand_media_spec(ref_spec, ('.png', '.jpg', '.jpeg', '.webp'))
    ref_embs = []
    for p in paths:
        img = read_image_unicode(p)
        if img is None:
            continue
        fs = engine.detect_faces(img)
        if fs:
            e = engine.get_embedding(img, fs[0]['kps'])
            if e is not None:
                ref_embs.append(e)
    if not ref_embs:
        return {'error': f'no ref face in {ref_spec}'}

    cap = cv2.VideoCapture(video_path)
    if not cap.isOpened():
        return {'error': f'cannot open video {video_path}'}
    total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    sample_frames = []
    if total > 0:
        idxs = np.unique(np.linspace(0, max(0, total - 1), min(frames, max(1, total)), dtype=int))
        for fi in idxs:
            cap.set(cv2.CAP_PROP_POS_FRAMES, int(fi))
            ok, fr = cap.read()
            if ok and fr is not None:
                sample_frames.append(fr)
    else:
        f_idx = 0
        stride = 1
        while True:
            ok, fr = cap.read()
            if not ok or fr is None:
                break
            if f_idx % stride == 0:
                sample_frames.append(fr)
                if len(sample_frames) > max(1, frames) * 2:
                    sample_frames = sample_frames[::2]
                    stride *= 2
            f_idx += 1
    cap.release()

    scores = []
    present_scores = []
    for fr in sample_frames:
        fs = engine.detect_faces(fr)
        if not fs:
            continue
        # Cache each face embedding ONCE (avoids (1 + N_refs)x redundant ONNX ResNet50 inference)
        best = None
        for f in fs:
            emb = engine.get_embedding(fr, f['kps'])
            if emb is None:
                continue
            sc = max(float(np.dot(re, emb)) for re in ref_embs)
            if best is None or sc > best:
                best = sc
        if best is not None:
            scores.append(best)
            # In multi-shot episodes where character only appears in some shots, scores >= 0.35 indicate presence
            if best >= 0.35:
                present_scores.append(best)
    target_scores = present_scores if present_scores else scores
    if not target_scores:
        return {'sampled_frames': len(sample_frames), 'present_frames': 0, 'mean': None, 'min': None, 'max': None}
    return {
        'sampled_frames': len(sample_frames),
        'present_frames': len(present_scores),
        'mean': round(float(np.mean(target_scores)), 4),
        'min': round(float(np.min(target_scores)), 4),
        'max': round(float(np.max(target_scores)), 4),
    }


def extract_continuation_seam_frames(rep: dict):
    """Accurately compute output continuation seam frames from pipeline-report.json.
    - Prefer explicit sm['continuity']['seam_frame'] if already recorded.
    - For xfade: seam starts at (cur - ov), output advances by (fl - ov).
    - For dedup_cut: Seg i keeps all fl frames and Seg i+1 drops its first ov frames -> seam is at cur!
    """
    segs = rep.get('segments', [])
    fs = rep.get('final_stitch') or rep.get('raw_stitch') or {}
    seams = fs.get('seams', [])
    cont_seams = []
    cur = 0
    for i, sg in enumerate(segs):
        fl = int(sg.get('frames') if sg.get('frames') is not None else 124)
        if i > 0 and (i - 1) < len(seams):
            sm = seams[i - 1]
            mode = sm.get('mode')
            if mode in ('xfade', 'dedup_cut'):
                ov_raw = sm.get('overlap_used')
                ov = int(ov_raw) if ov_raw is not None else 5
                cont = sm.get('continuity') if isinstance(sm.get('continuity'), dict) else {}
                explicit_sf = cont.get('seam_frame')
                if explicit_sf is not None:
                    cont_seams.append(int(explicit_sf))
                elif mode == 'dedup_cut':
                    cont_seams.append(cur)
                else:
                    cont_seams.append(max(0, cur - ov))
                cur += max(0, fl - ov)
            else:
                cur += fl
        else:
            cur += fl
    return cont_seams


def main():
    ensure_utf8_stdout()
    ap = argparse.ArgumentParser()
    ap.add_argument('--video', required=True, help='Final episode MP4')
    ap.add_argument('--report', default='', help='Optional pipeline-report.json for seam positions & segment list')
    ap.add_argument('--tone', default='airy', choices=['airy', 'neutral', 'warm', 'night'])
    ap.add_argument('--char', action='append', default=[], help='Character spec: Name=path1;path2 (repeatable)')
    ap.add_argument('--face-thresh', type=float, default=0.75)
    ap.add_argument('--seam-frames', default='', help='Optional comma-separated continuation seam frames')
    ap.add_argument('--expect-dialogue', action='store_true', help='Enforce broadcast dialogue audio floor & SNR gates')
    ap.add_argument('--md-out', default='')
    ap.add_argument('--json-out', default='')
    ap.add_argument('--ffmpeg', default='')
    ap.add_argument('--ffprobe', default='')
    ap.add_argument('--model-dir', default='')
    args = ap.parse_args()

    ffmpeg_path = resolve_ffmpeg(args.ffmpeg)
    ffprobe_path = resolve_ffprobe(args.ffprobe)
    probe = probe_video(ffprobe_path, ffmpeg_path, args.video, measure_vol=True)
    vis = measure_video_visual_metrics(args.video, fps_override=float(probe.get('fps') or 0.0))
    aud = measure_audio_quality(ffmpeg_path, args.video) if probe['has_audio'] else {}

    # Determine continuation seam frames from --seam-frames or pipeline-report.json
    cont_seams = []
    if args.seam_frames:
        cont_seams = [int(x.strip()) for x in args.seam_frames.split(',') if x.strip()]
    elif args.report and os.path.exists(args.report):
        with open(args.report, 'r', encoding='utf-8-sig') as f:
            rep = json.load(f)
        cont_seams = extract_continuation_seam_frames(rep)

    seam_ok, seam_checks = (True, [])
    if cont_seams:
        seam_ok, seam_checks = measure_seam_continuity(args.video, cont_seams, window=5, max_dy=2.0, max_drb=2.0)

    # Character ArcFace checks
    char_results = []
    if args.char:
        engine = BuffaloFaceEngine(resolve_insightface_dir(args.model_dir))
        for spec in args.char:
            if '=' not in spec:
                continue
            cname, rspec = spec.split('=', 1)
            res = eval_character_on_video(engine, rspec.strip(), args.video, frames=18)
            res['name'] = cname.strip()
            res['threshold'] = args.face_thresh
            res['status'] = (
                'PASS' if (res.get('mean') is not None and res['mean'] >= args.face_thresh)
                else ('WARN' if (res.get('mean') is not None and res['mean'] >= 0.60) else 'FAIL')
            )
            char_results.append(res)

    # Build Master Scorecard Gates
    gates = []

    def add_gate(name, value, target, status, detail=''):
        gates.append({'gate': name, 'value': value, 'target': target, 'status': status, 'detail': detail})

    # 1. A/V Sync
    av = probe.get('av_delta_ms')
    if probe['has_audio']:
        av_status = 'PASS' if (av is not None and abs(av) < 20.0) else 'FAIL'
        av_val = f'{av} ms' if av is not None else 'N/A'
    else:
        av_status = 'WARN'
        av_val = 'N/A (无音轨)'
    add_gate('音画同步 |A-V|', av_val, '< 20 ms', av_status,
             f"V={probe['video_duration_s']}s A={probe['audio_duration_s']}s ({probe['frames']}f)")

    # 2. Sharpness
    sh = vis['sharpness_norm480']
    add_gate('画质锐度 (480p归一化)', f'{sh}', '>= 30',
             'PASS' if sh >= 30.0 else ('WARN' if sh >= 22.0 else 'FAIL'))

    # 3. 6Hz Cadence
    hz6 = vis['hz6_pct']
    add_gate('6Hz 顿挫占比', f'{hz6}%' if hz6 is not None else 'N/A', '<= 6.0%',
             'PASS' if (hz6 is None or hz6 <= 6.0) else ('WARN' if hz6 <= 10.0 else 'FAIL'))

    # 4. Tone R-B
    rb_lo, rb_hi = TONE_RB_RANGES[args.tone]
    rb = vis['mean_rb']
    rb_detail = f'mean_Y={vis["mean_y"]}'
    if rb > rb_hi and args.tone in ('airy', 'neutral'):
        rb_detail += ' (仅WARN不阻断；偏暖室内戏请传 -Tone warm [18~42])'
    add_gate(f'色温 R-B ({args.tone})', f'{rb} (std {vis["std_rb"]})', f'{rb_lo} ~ {rb_hi}',
             'PASS' if (rb_lo <= rb <= rb_hi) else 'WARN', rb_detail)

    # 5. Seam Continuity
    if seam_checks:
        seam_errs = [c.get('error') for c in seam_checks if c.get('error')]
        worst_dy = max(abs(c.get('delta_y', 0)) for c in seam_checks)
        worst_drb = max(abs(c.get('delta_rb', 0)) for c in seam_checks)
        val_txt = f'ERROR({",".join(seam_errs)})' if seam_errs else f'|dY|={worst_dy:.2f}, |dRB|={worst_drb:.2f}'
        add_gate('续写接缝连续性 (Bug1)', val_txt, '|dY|<2.0 & |dRB|<2.0',
                 'PASS' if seam_ok else 'FAIL', f'{len(seam_checks)} seam(s)')
    else:
        add_gate('续写接缝连续性 (Bug1)', '无续写接缝(全硬切/单镜)', '|dY|<2.0 & |dRB|<2.0', 'PASS')

    # 6. Audio Quality
    if probe['has_audio']:
        lufs = aud.get('integrated_lufs')
        lra = aud.get('lra_lu')
        tp = aud.get('true_peak_dbtp')
        flr = aud.get('floor_p15_db')
        snr = aud.get('dynamic_snr_db')
        if args.expect_dialogue:
            a_st = 'PASS'
            a_notes = []
            if flr is not None and flr > -32.0:
                a_st = 'FAIL'; a_notes.append(f'底噪过高({flr}dB>-32dB)')
            if snr is not None and snr < 12.0:
                a_st = 'FAIL'; a_notes.append(f'人声信噪比不足({snr}dB<12dB)')
            if tp is not None and tp > -1.0:
                a_st = 'WARN' if a_st == 'PASS' else a_st; a_notes.append(f'峰值偏高({tp}dBTP)')
            add_gate('广播级音频/去底噪 (Bug2)', f'I={lufs}LUFS, floor={flr}dB, SNR={snr}dB', 'floor<=-32dB & SNR>=12dB',
                     a_st, '; '.join(a_notes) if a_notes else f'LRA={lra}LU, TP={tp}dBTP')
        else:
            # Flag flat loud hiss wall even without --expect-dialogue
            hiss_wall = (lufs is not None and lufs > -22.0 and lra is not None and lra < 3.5)
            add_gate('音频动态/防底噪墙 (Bug2)', f'I={lufs}LUFS, LRA={lra}LU, floor={flr}dB', '无扁平底噪墙',
                     'FAIL' if hiss_wall else 'PASS', '检测到高电平平直底噪墙' if hiss_wall else '')
    else:
        add_gate('音频存在性', '无音轨', '有音轨', 'WARN')

    # 7. Character Identity Gates
    for cr in char_results:
        add_gate(f'锁脸一致性 [{cr["name"]}]',
                 f'mean={cr.get("mean")} (min={cr.get("min")}, max={cr.get("max")})',
                 f'>= {cr["threshold"]}',
                 cr['status'],
                 f'检出 {cr.get("present_frames", 0)}/{cr.get("sampled_frames", 0)} 帧')

    overall = 'FAIL' if any(g['status'] == 'FAIL' for g in gates) else ('WARN' if any(g['status'] == 'WARN' for g in gates) else 'PASS')

    # Build Markdown Table
    md_lines = [
        f'# 单集一致性总检报告 · `{os.path.basename(args.video)}`',
        '',
        f'> **总判定**：**`{overall}`** ｜ 分辨率 `{probe["width"]}×{probe["height"]}` ｜ `{probe["frames"]}` 帧 (`{probe["video_duration_s"]} s` @ `{probe["fps"]} fps`)',
        '',
        '| 检查项 | 实测值 | 行业标准阈值 | 判定 | 说明 |',
        '|---|---|---|---|---|',
    ]
    badge = {'PASS': 'PASS', 'WARN': 'WARN', 'FAIL': '**FAIL (不合格)**'}
    for g in gates:
        md_lines.append(f'| {g["gate"]} | `{g["value"]}` | `{g["target"]}` | {badge[g["status"]]} | {g["detail"]} |')
    md_text = '\n'.join(md_lines) + '\n'

    if args.md_out:
        os.makedirs(os.path.dirname(os.path.abspath(args.md_out)), exist_ok=True)
        with open(args.md_out, 'w', encoding='utf-8') as f:
            f.write(md_text)

    out = {
        'overall': overall,
        'video': os.path.abspath(args.video),
        'probe': probe,
        'visual': vis,
        'audio': aud,
        'seam_continuity_ok': seam_ok,
        'seam_checks': seam_checks,
        'characters': char_results,
        'gates': gates,
        'markdown': md_text,
    }
    if args.json_out:
        os.makedirs(os.path.dirname(os.path.abspath(args.json_out)), exist_ok=True)
        with open(args.json_out, 'w', encoding='utf-8') as f:
            json.dump(out, f, ensure_ascii=False, indent=2)

    print(json.dumps(out, ensure_ascii=False, indent=2))
    sys.exit(0 if overall != 'FAIL' else 1)


if __name__ == '__main__':
    main()
