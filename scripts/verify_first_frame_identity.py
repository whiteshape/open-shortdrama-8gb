#!/usr/bin/env python3
"""
First-frame identity & face-size gate (CPU ONNX InsightFace buffalo_l).

Evaluates one or more keyframe images (or every unique first_frame in a storyboard JSON):
  - Rejects faces narrower than --min-face-px (default 80 px) as UNMEASURABLE (too small -> tighten framing)
  - Computes ArcFace cosine similarity against configured Female & Male reference galleries
  - Default thresholds: female >= 0.62, male >= 0.62 (or 0.42 with --side-profile)
  - Emits JSON to stdout and optional Markdown scorecard (--out-md); exits 1 if any frame fails.
"""
import argparse
import json
import os
import sys
import numpy as np

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from face_sim_onnx import BuffaloFaceEngine, read_image_unicode
from workbench_config import (
    ensure_utf8_stdout,
    expand_media_spec,
    load_config,
    resolve_character_refs,
    resolve_insightface_dir,
    resolve_repo_path,
)


def load_gallery_embeddings(engine: BuffaloFaceEngine, ref_paths: list):
    embs = []
    used = []
    for p in ref_paths:
        if not p or not os.path.exists(p):
            continue
        img = read_image_unicode(p)
        if img is None:
            continue
        faces = engine.detect_faces(img)
        if not faces:
            continue
        # Pick largest face in reference card
        best = max(faces, key=lambda f: (f['bbox'][2] - f['bbox'][0]) * (f['bbox'][3] - f['bbox'][1]))
        emb = engine.get_embedding(img, best['kps'])
        if emb is not None:
            embs.append(emb)
            used.append(os.path.basename(p))
    return embs, used


def evaluate_image(engine: BuffaloFaceEngine, img_path: str, f_embs: list, m_embs: list,
                   expected_role: str = 'auto', min_female: float = 0.62, min_male: float = 0.62,
                   min_face_px: int = 80, allow_small_face: bool = False,
                   side_profile: bool = False, side_profile_sim: float = 0.42):
    if not os.path.exists(img_path):
        return {
            'ok': False, 'status': 'MISSING', 'image': os.path.basename(img_path),
            'path': img_path, 'faces_found': 0, 'fails': [f'file_not_found: {img_path}'],
        }
    img = read_image_unicode(img_path)
    if img is None:
        return {
            'ok': False, 'status': 'UNREADABLE', 'image': os.path.basename(img_path),
            'path': img_path, 'faces_found': 0, 'fails': [f'cannot_read_image: {img_path}'],
        }
    H, W = img.shape[:2]
    faces = engine.detect_faces(img)
    if not faces:
        return {
            'ok': False, 'status': 'NO_FACE', 'image': os.path.basename(img_path),
            'path': img_path, 'size': [W, H], 'faces_found': 0,
            'fails': ['no_face_detected'],
        }

    enriched = []
    for f in faces:
        x1, y1, x2, y2 = [float(v) for v in f['bbox']]
        fw = round(x2 - x1, 1)
        fh = round(y2 - y1, 1)
        kps = f['kps']
        # Estimate true profile yaw from 5-point landmarks (le, re, nose, lm, rm)
        le_x, re_x, nose_x = float(kps[0, 0]), float(kps[1, 0]), float(kps[2, 0])
        d_eyes = abs(re_x - le_x)
        eye_span = d_eyes / max(1.0, fw)
        nose_off = abs(nose_x - 0.5 * (le_x + re_x)) / max(1.0, d_eyes)
        nose_outside = (nose_x < min(le_x, re_x)) or (nose_x > max(le_x, re_x))
        is_true_profile = bool(nose_outside or (eye_span < 0.26 and nose_off >= 0.65))

        emb = engine.get_embedding(img, kps)
        fs = max(float(np.dot(fe, emb)) for fe in f_embs) if (emb is not None and f_embs) else None
        ms = max(float(np.dot(me, emb)) for me in m_embs) if (emb is not None and m_embs) else None
        enriched.append({
            'bbox': [round(x1, 1), round(y1, 1), round(x2, 1), round(y2, 1)],
            'w': fw,
            'h': fh,
            'chin_y_pct': round((y2 / max(1.0, float(H))) * 100.0, 1),
            'eye_span': round(eye_span, 3),
            'nose_off': round(nose_off, 3),
            'is_true_profile': is_true_profile,
            'female_sim': round(fs, 4) if fs is not None else None,
            'male_sim': round(ms, 4) if ms is not None else None,
            'too_small': fw < float(min_face_px),
        })

    fails = []
    warns = []
    female_best = None
    male_best = None

    # Assign faces cleanly to female / male
    if len(enriched) == 1:
        f0 = enriched[0]
        if expected_role == 'female':
            female_best = f0
        elif expected_role == 'male':
            male_best = f0
        elif expected_role == 'both':
            fails.append('expected_both_faces_found_1')
            if (f0['female_sim'] or -2.0) >= (f0['male_sim'] or -2.0):
                female_best = f0
            else:
                male_best = f0
        else:
            if (f0['female_sim'] or -2.0) >= (f0['male_sim'] or -2.0):
                female_best = f0
            else:
                male_best = f0
    else:
        # 2+ faces: pick highest female_sim and highest remaining male_sim
        if expected_role == 'female':
            female_best = max(enriched, key=lambda d: (d['female_sim'] if d['female_sim'] is not None else -2.0))
        elif expected_role == 'male':
            male_best = max(enriched, key=lambda d: (d['male_sim'] if d['male_sim'] is not None else -2.0))
        else:
            female_best = max(enriched, key=lambda d: (d['female_sim'] if d['female_sim'] is not None else -2.0))
            others = [d for d in enriched if d is not female_best]
            male_best = max(others, key=lambda d: (d['male_sim'] if d['male_sim'] is not None else -2.0))

    def check_role(role_label: str, face_obj: dict, sim_key: str, min_sim: float, has_gallery: bool):
        if face_obj is None:
            return
        if face_obj['too_small']:
            msg = f"{role_label}_unmeasurable(face_w={face_obj['w']}px<{min_face_px}px -> tighten framing)"
            if allow_small_face:
                warns.append(msg)
            else:
                fails.append(msg)
                return
        eff_min = min_sim
        if side_profile:
            if face_obj.get('is_true_profile'):
                eff_min = min(min_sim, side_profile_sim)
            else:
                warns.append(f"{role_label}_side_profile_rejected(frontal_face: eye_span={face_obj.get('eye_span')}, nose_off={face_obj.get('nose_off')})")
        if has_gallery:
            sv = face_obj[sim_key]
            if sv is None or sv < eff_min:
                fails.append(f"{role_label}_sim={sv} < {eff_min}")

    check_role('female', female_best, 'female_sim', min_female, bool(f_embs))
    check_role('male', male_best, 'male_sim', min_male, bool(m_embs))

    unmeasurable = any('unmeasurable' in x for x in fails)
    status = 'PASS' if not fails else ('UNMEASURABLE' if unmeasurable else 'FAIL')
    return {
        'ok': len(fails) == 0,
        'status': status,
        'image': os.path.basename(img_path),
        'path': img_path,
        'size': [W, H],
        'faces_found': len(enriched),
        'female': female_best,
        'male': male_best,
        'fails': fails,
        'warns': warns,
    }


def main():
    ensure_utf8_stdout()
    ap = argparse.ArgumentParser()
    ap.add_argument('--images', default='', help='Semicolon-separated image paths')
    ap.add_argument('--storyboard', default='', help='Storyboard JSON to batch-audit all first_frame images')
    ap.add_argument('--female-refs', default='')
    ap.add_argument('--male-refs', default='')
    ap.add_argument('--expected-role', default='auto', choices=['auto', 'female', 'male', 'both'])
    ap.add_argument('--min-female-sim', type=float, default=0.62)
    ap.add_argument('--min-male-sim', type=float, default=0.62)
    ap.add_argument('--min-face-px', type=int, default=80)
    ap.add_argument('--side-profile', action='store_true')
    ap.add_argument('--allow-small-face', action='store_true')
    ap.add_argument('--model-dir', default='')
    ap.add_argument('--out-md', default='')
    args = ap.parse_args()

    model_dir = resolve_insightface_dir(args.model_dir)
    if not model_dir or not os.path.isdir(model_dir):
        print(json.dumps({'ok': False, 'error': f'InsightFace buffalo_l dir not found: {model_dir}'}, ensure_ascii=False))
        sys.exit(2)

    cfg_all = load_config()
    if args.female_refs:
        f_refs = expand_media_spec(args.female_refs)
    else:
        f_refs = expand_media_spec(resolve_character_refs('female'))
        if args.side_profile:
            for pp in ((cfg_all.get('characters') or {}).get('female_profile_refs') or []):
                f_refs.append(resolve_repo_path(pp))

    if args.male_refs:
        m_refs = expand_media_spec(args.male_refs)
    else:
        m_refs = expand_media_spec(resolve_character_refs('male'))
        if args.side_profile:
            for pp in ((cfg_all.get('characters') or {}).get('male_profile_refs') or []):
                m_refs.append(resolve_repo_path(pp))

    min_f = args.min_female_sim
    min_m = args.min_male_sim

    targets = []  # list of (label, path, expected_role)
    if args.storyboard:
        with open(args.storyboard, 'r', encoding='utf-8-sig') as fh:
            sb = json.load(fh)
        root_dir = os.path.dirname(os.path.dirname(os.path.abspath(args.storyboard)))
        seen = set()
        for idx, sg in enumerate(sb.get('segments', []), start=1):
            if sg.get('no_face'):
                continue
            ss = str(sg.get('shot_size', '')).upper()
            if ss in ('INSERT', 'INSERT_MACRO', 'WS', 'WIDE'):
                continue
            ff = str(sg.get('first_frame') or '').strip()
            if not ff:
                continue
            abs_ff = ff if os.path.isabs(ff) else os.path.normpath(os.path.join(root_dir, ff))
            if not os.path.exists(abs_ff):
                # Fallback relative to CWD
                abs_ff = os.path.abspath(ff)
            key = abs_ff.lower()
            if key in seen:
                continue
            seen.add(key)
            targets.append((f'seg{idx:02d}', abs_ff, args.expected_role))
    if args.images:
        for p in expand_media_spec(args.images):
            targets.append((os.path.basename(p), p, args.expected_role))

    if not targets:
        print(json.dumps({'ok': False, 'error': 'No target images provided (--images or --storyboard)'}, ensure_ascii=False))
        sys.exit(2)

    engine = BuffaloFaceEngine(model_dir)
    f_embs, f_used = load_gallery_embeddings(engine, f_refs)
    m_embs, m_used = load_gallery_embeddings(engine, m_refs)

    results = []
    for label, path, role in targets:
        r = evaluate_image(
            engine, path, f_embs, m_embs,
            expected_role=role, min_female=min_f, min_male=min_m,
            min_face_px=args.min_face_px, allow_small_face=args.allow_small_face,
            side_profile=args.side_profile, side_profile_sim=0.42,
        )
        r['label'] = label
        results.append(r)

    passed = sum(1 for r in results if r['ok'])
    failed = len(results) - passed
    summary = {
        'ok': failed == 0,
        'passed': passed,
        'failed': failed,
        'total': len(results),
        'thresholds': {
            'min_female_sim': min_f,
            'min_male_sim': min_m,
            'min_face_px': args.min_face_px,
            'side_profile': args.side_profile,
        },
        'female_gallery': f_used,
        'male_gallery': m_used,
        'results': results,
    }

    if args.out_md:
        md = [
            '# First-Frame Identity Gate Report',
            '',
            f'- **Summary**: `{passed}/{len(results)}` PASS (`{failed}` FAIL) | Thresholds: F >= `{min_f}`, M >= `{min_m}`, face_w >= `{args.min_face_px} px`',
            '',
            '| Label | Image | Status | Female (sim / w) | Male (sim / w) | Notes |',
            '|---|---|---|---|---|---|',
        ]
        for r in results:
            f_str = f"{r['female']['female_sim']} ({r['female']['w']}px)" if r.get('female') else '-'
            m_str = f"{r['male']['male_sim']} ({r['male']['w']}px)" if r.get('male') else '-'
            note = '; '.join((r.get('fails') or []) + (r.get('warns') or []))
            md.append(f"| {r['label']} | `{r['image']}` | **{r['status']}** | {f_str} | {m_str} | {note} |")
        os.makedirs(os.path.dirname(os.path.abspath(args.out_md)), exist_ok=True)
        with open(args.out_md, 'w', encoding='utf-8') as outf:
            outf.write('\n'.join(md) + '\n')

    print(json.dumps(summary, ensure_ascii=False, indent=2))
    sys.exit(0 if failed == 0 else 1)


if __name__ == '__main__':
    main()
