#!/usr/bin/env python3
"""
Hard geometric & identity gate for couple keyframes (standing height ratio, neck compactness & ArcFace lock).

Measures:
  1. ArcFace identity match against configured Male & Female reference galleries (enforced in BOTH couple & --single-male modes)
  2. Standing height alignment: eye_delta_ratio = (female_eye_y - male_eye_y) / male_face_h
     Default PASS range [0.15, 0.38] (approx. ~7cm / ~1/3 face height near eye-level)
  3. Neck compactness: neck_ratio = (collar_y - chin_y) / male_face_h
     Adaptive YCrCb skin-to-fabric transition detector (works for black, white, beige, denim & colored collars;
     skips top 5% cast-shadow band below chin to avoid false 0.0 ratios). Default PASS <= 0.42
  4. Relative head scale: face_scale_ratio = female_face_h / male_face_h. Default PASS [0.80, 1.15]
"""
import argparse
import json
import os
import sys
import cv2
import numpy as np

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)
from face_sim_onnx import BuffaloFaceEngine, read_image_unicode
from workbench_config import (
    ensure_utf8_stdout,
    expand_media_spec,
    resolve_character_refs,
    resolve_geometry_defaults,
    resolve_insightface_dir,
)


def measure_collar_neck(img_bgr: np.ndarray, bbox: list, kps: np.ndarray):
    """Estimate visible neck length below chin to neckline/collar using adaptive YCrCb skin tracking.
    Works for BOTH dark tees and light/colored shirts while ignoring thin chin cast shadows.
    Returns (neck_ratio_or_None, method_str).
    """
    x1, y1, x2, y2 = bbox
    bh = max(1.0, float(y2 - y1))
    bw = max(1.0, float(x2 - x1))
    H, W = img_bgr.shape[:2]

    # Sample reference cheek/lower-face skin patch in YCrCb
    if kps is not None and np.all(np.isfinite(kps)):
        cx = float((kps[3, 0] + kps[4, 0]) * 0.5)
        nose_y = float(kps[2, 1])
        mouth_y = float((kps[3, 1] + kps[4, 1]) * 0.5)
    else:
        cx = float((x1 + x2) * 0.5)
        nose_y = float(y1 + bh * 0.55)
        mouth_y = float(y1 + bh * 0.78)

    # Extract cheek skin sample (left & right lower cheeks, avoiding mouth/eyes)
    skin_y0 = max(0, int(min(nose_y, mouth_y)))
    skin_y1 = min(H, int(max(nose_y, mouth_y) + bh * 0.06))
    skin_x0 = max(0, int(x1 + bw * 0.18))
    skin_x1 = min(W, int(x2 - bw * 0.18))
    skin_ycrcb = None
    if skin_y1 > skin_y0 + 2 and skin_x1 > skin_x0 + 4:
        patch = cv2.cvtColor(img_bgr[skin_y0:skin_y1, skin_x0:skin_x1], cv2.COLOR_BGR2YCrCb).astype(np.float32)
        skin_ycrcb = np.median(patch.reshape(-1, 3), axis=0)

    # Vertical strip directly beneath chin
    sx0 = max(0, int(cx - bw * 0.16))
    sx1 = min(W, int(cx + bw * 0.16))
    sy0 = max(0, int(y2))
    sy1 = min(H, int(y2 + bh * 1.05))
    if sy1 <= sy0 + 8 or sx1 <= sx0 + 4:
        return None, 'out_of_bounds'

    strip_bgr = img_bgr[sy0:sy1, sx0:sx1]
    strip_ycrcb = cv2.cvtColor(strip_bgr, cv2.COLOR_BGR2YCrCb).astype(np.float32)
    row_med = np.median(strip_ycrcb, axis=1)  # shape (rows, 3) -> Y, Cr, Cb

    # Skip top 5% band right under chin (prevents 1-4px chin cast shadow false-zero)
    start_i = max(3, int(round(bh * 0.05)))
    if start_i >= len(row_med) - 5:
        return None, 'strip_too_short'

    # Blend cheek skin with upper-neck skin (if upper neck is lit skin) for lighting robustness
    upper_end = min(len(row_med), start_i + max(4, int(round(bh * 0.10))))
    if skin_ycrcb is None:
        skin_ycrcb = np.median(row_med[start_i:upper_end], axis=0)

    dy = row_med[:, 0] - skin_ycrcb[0]
    dcr = row_med[:, 1] - skin_ycrcb[1]
    dcb = row_med[:, 2] - skin_ycrcb[2]
    # Weighted color distance (chroma-heavy so natural neck shadow isn't mistaken for shirt,
    # while white/beige/colored/dark collars clearly diverge from skin tone)
    dist = np.sqrt(0.30 * (dy ** 2) + 2.2 * (dcr ** 2) + 2.2 * (dcb ** 2))
    is_dark_collar = row_med[:, 0] < 66.0
    is_chroma_collar = dist > 26.0
    is_fabric = is_dark_collar | is_chroma_collar

    for i in range(start_i, len(is_fabric) - 4):
        if is_fabric[i:i + 5].all():
            method = 'dark_collar' if bool(is_dark_collar[i:i + 5].all()) else 'adaptive_skin_ycrcb'
            return round(i / bh, 3), method
    return None, 'collar_not_found'


def analyze_image(engine: BuffaloFaceEngine, img_path: str, m_embs: list, f_embs: list,
                  single_male: bool = False,
                  eye_min: float = 0.15, eye_max: float = 0.38,
                  neck_max: float = 0.42, scale_min: float = 0.80, scale_max: float = 1.15,
                  sim_min: float = 0.72, require_neck: bool = False,
                  skip_standing_geometry: bool = False):
    img = read_image_unicode(img_path)
    if img is None:
        return {'ok': False, 'image': os.path.basename(img_path), 'error': f'Cannot read {img_path}'}
    H, W = img.shape[:2]
    faces = engine.detect_faces(img)
    enriched = []
    for f in faces:
        emb = engine.get_embedding(img, f['kps'])
        ms = max(float(np.dot(me, emb)) for me in m_embs) if (emb is not None and m_embs) else None
        fs = max(float(np.dot(fe, emb)) for fe in f_embs) if (emb is not None and f_embs) else None
        x1, y1, x2, y2 = f['bbox']
        kps = f['kps']
        eye_y = float((kps[0, 1] + kps[1, 1]) * 0.5)
        nr, nmethod = measure_collar_neck(img, f['bbox'], kps)
        enriched.append({
            'bbox': [round(float(v), 1) for v in f['bbox']],
            'w': round(float(x2 - x1), 1),
            'h': round(float(y2 - y1), 1),
            'eye_y': round(eye_y, 1),
            'male_sim': round(ms, 4) if ms is not None else None,
            'female_sim': round(fs, 4) if fs is not None else None,
            'neck_ratio': nr,
            'neck_method': nmethod,
        })

    if single_male:
        if not enriched:
            return {'ok': False, 'image': os.path.basename(img_path), 'error': 'No face detected'}
        m = max(enriched, key=lambda d: (d['male_sim'] if d['male_sim'] is not None else -2.0))
        fails = []
        if m['neck_ratio'] is None and require_neck:
            fails.append(f"male_neck_unmeasurable ({m['neck_method']})")
        elif m['neck_ratio'] is not None and m['neck_ratio'] > neck_max:
            fails.append(f"male_neck_ratio={m['neck_ratio']} > {neck_max} (neck elongated)")
        if m_embs:
            if m['male_sim'] is None or m['male_sim'] < sim_min:
                fails.append(f"male_sim={m['male_sim']} < {sim_min}")
        return {
            'ok': len(fails) == 0,
            'image': os.path.basename(img_path),
            'size': [W, H],
            'male': m,
            'fails': fails,
        }

    if len(enriched) < 2:
        return {
            'ok': False,
            'image': os.path.basename(img_path),
            'faces_found': len(enriched),
            'error': 'Need 2 faces for couple geometry check',
        }

    # Role assignment: if embeddings exist, assign by highest cosine match; else fall back to height (higher face = male)
    if m_embs and f_embs:
        m = max(enriched, key=lambda d: (d['male_sim'] if d['male_sim'] is not None else -2.0))
        others = [d for d in enriched if d is not m]
        f = max(others, key=lambda d: (d['female_sim'] if d['female_sim'] is not None else -2.0))
    else:
        ordered = sorted(enriched, key=lambda d: d['eye_y'])
        m, f = ordered[0], ordered[1]

    eye_delta = round((f['eye_y'] - m['eye_y']) / max(1.0, m['h']), 3)
    crown_delta = round((f['bbox'][1] - m['bbox'][1]) / max(1.0, m['h']), 3)
    scale_ratio = round(f['h'] / max(1.0, m['h']), 3)
    short_edge = float(max(1, min(W, H)))
    face_width_576 = round(min(m['w'], f['w']) * (576.0 / short_edge), 1)

    fails = []
    if not skip_standing_geometry:
        if not (eye_min <= eye_delta <= eye_max):
            fails.append(f"height_eye_delta={eye_delta} outside [{eye_min}, {eye_max}]")
        if m['neck_ratio'] is None and require_neck:
            fails.append(f"male_neck_unmeasurable ({m['neck_method']})")
        elif m['neck_ratio'] is not None and m['neck_ratio'] > neck_max:
            fails.append(f"male_neck_ratio={m['neck_ratio']} > {neck_max} (male neck elongated)")
        if not (scale_min <= scale_ratio <= scale_max):
            fails.append(f"face_scale_ratio={scale_ratio} outside [{scale_min}, {scale_max}]")
    if m_embs and (m['male_sim'] is None or m['male_sim'] < sim_min):
        fails.append(f"male_sim={m['male_sim']} < {sim_min}")
    if f_embs and (f['female_sim'] is None or f['female_sim'] < sim_min):
        fails.append(f"female_sim={f['female_sim']} < {sim_min}")

    return {
        'ok': len(fails) == 0,
        'image': os.path.basename(img_path),
        'size': [W, H],
        'male': m,
        'female': f,
        'metrics': {
            'eye_delta_ratio': eye_delta,
            'crown_delta_ratio': crown_delta,
            'male_neck_ratio': m['neck_ratio'],
            'male_neck_method': m['neck_method'],
            'face_scale_ratio': scale_ratio,
            'min_face_w_at_576p': face_width_576,
            'male_sim': m['male_sim'],
            'female_sim': f['female_sim'],
        },
        'thresholds': {
            'eye_delta_ratio': [eye_min, eye_max],
            'male_neck_ratio_max': neck_max,
            'face_scale_ratio': [scale_min, scale_max],
            'sim_min': sim_min,
        },
        'fails': fails,
    }


def _load_ref_embs(engine: BuffaloFaceEngine, spec: str):
    if not spec:
        return []
    embs = []
    for p in expand_media_spec(spec):
        im = read_image_unicode(p)
        if im is None:
            continue
        fs = engine.detect_faces(im)
        if fs:
            e = engine.get_embedding(im, fs[0]['kps'])
            if e is not None:
                embs.append(e)
    return embs


def main():
    ensure_utf8_stdout()
    gdef = resolve_geometry_defaults()
    ap = argparse.ArgumentParser()
    ap.add_argument('images', nargs='+')
    ap.add_argument('--male-ref', default='')
    ap.add_argument('--female-ref', default='')
    ap.add_argument('--model-dir', default='')
    ap.add_argument('--single-male', action='store_true')
    ap.add_argument('--eye-min', type=float, default=gdef['eye_delta_min'])
    ap.add_argument('--eye-max', type=float, default=gdef['eye_delta_max'])
    ap.add_argument('--neck-max', type=float, default=gdef['male_neck_max'])
    ap.add_argument('--scale-min', type=float, default=gdef['face_scale_min'])
    ap.add_argument('--scale-max', type=float, default=gdef['face_scale_max'])
    ap.add_argument('--sim-min', type=float, default=gdef['sim_min'])
    ap.add_argument('--require-neck', action='store_true', help='Fail if collar neckline cannot be detected')
    ap.add_argument('--skip-standing-geometry', action='store_true', help='Close-up mode: skip standing height/neck/scale checks, keep ArcFace similarity')
    ap.add_argument('--json', action='store_true')
    args = ap.parse_args()

    model_dir = resolve_insightface_dir(args.model_dir)
    engine = BuffaloFaceEngine(model_dir)

    male_spec = resolve_character_refs('male', args.male_ref)
    female_spec = resolve_character_refs('female', args.female_ref)
    m_embs = _load_ref_embs(engine, male_spec)
    f_embs = _load_ref_embs(engine, female_spec)

    if male_spec and not m_embs:
        raise RuntimeError(f'Configured --male-ref yielded 0 detectable faces: {male_spec}')
    if (not args.single_male) and female_spec and not f_embs:
        raise RuntimeError(f'Configured --female-ref yielded 0 detectable faces: {female_spec}')

    results = []
    all_ok = True
    for p in args.images:
        r = analyze_image(
            engine, p, m_embs, f_embs,
            single_male=args.single_male,
            eye_min=args.eye_min, eye_max=args.eye_max,
            neck_max=args.neck_max, scale_min=args.scale_min, scale_max=args.scale_max,
            sim_min=args.sim_min, require_neck=args.require_neck,
            skip_standing_geometry=args.skip_standing_geometry,
        )
        results.append(r)
        if not r.get('ok'):
            all_ok = False

    if args.json:
        print(json.dumps(results[0] if len(results) == 1 else results, ensure_ascii=False, indent=2))
    else:
        for r in results:
            tag = 'PASS' if r.get('ok') else 'FAIL'
            print(f"[{tag}] {r.get('image')}")
            if 'metrics' in r:
                mt = r['metrics']
                print(
                    f"  eye_delta={mt['eye_delta_ratio']} (target {args.eye_min}..{args.eye_max}) | "
                    f"male_neck={mt['male_neck_ratio']} ({mt['male_neck_method']}, <= {args.neck_max}) | "
                    f"scale={mt['face_scale_ratio']} | faceW@576p={mt['min_face_w_at_576p']}px"
                )
                print(f"  male_sim={mt['male_sim']} | female_sim={mt['female_sim']}")
            elif 'male' in r:
                m = r['male']
                print(f"  male_neck={m['neck_ratio']} ({m['neck_method']}, <= {args.neck_max}) | male_sim={m['male_sim']} | h={m['h']}px")
            for fl in r.get('fails', []):
                print(f"  ! {fl}")
            if r.get('error'):
                print(f"  ! {r['error']}")
    sys.exit(0 if all_ok else 1)


if __name__ == '__main__':
    main()
