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
    resolve_character_registry,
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
                   side_profile: bool = False, side_profile_sim: float = 0.42,
                   extra_galleries: dict = None, expected_chars: list = None):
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

    # Unified multi-character gallery map (always retains legacy female / male keys)
    galleries = {}
    if f_embs:
        galleries['female'] = {'embs': f_embs, 'min_sim': min_female, 'side_sim': side_profile_sim}
    if m_embs:
        galleries['male'] = {'embs': m_embs, 'min_sim': min_male, 'side_sim': side_profile_sim}
    for cid, ginfo in (extra_galleries or {}).items():
        if cid in ('female', 'male') and cid in galleries:
            continue
        if ginfo and ginfo.get('embs'):
            galleries[cid] = {
                'embs': ginfo['embs'],
                'min_sim': float(ginfo.get('min_sim', 0.62)),
                'side_sim': float(ginfo.get('side_sim', side_profile_sim)),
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
        sims = {}
        for cid, ginfo in galleries.items():
            if emb is not None and ginfo['embs']:
                sims[cid] = round(max(float(np.dot(ge, emb)) for ge in ginfo['embs']), 4)
        fs = sims.get('female')
        ms = sims.get('male')
        enriched.append({
            'bbox': [round(x1, 1), round(y1, 1), round(x2, 1), round(y2, 1)],
            'w': fw,
            'h': fh,
            'chin_y_pct': round((y2 / max(1.0, float(H))) * 100.0, 1),
            'eye_span': round(eye_span, 3),
            'nose_off': round(nose_off, 3),
            'is_true_profile': is_true_profile,
            'sims': sims,
            'female_sim': fs,
            'male_sim': ms,
            'too_small': fw < float(min_face_px),
        })

    fails = []
    warns = []
    assigned = {}

    if expected_chars:
        # Multi-character 1-to-1 greedy assignment for explicitly requested character IDs
        used_faces = set()
        for cid in expected_chars:
            cands = [(i, d) for i, d in enumerate(enriched) if i not in used_faces]
            if not cands:
                fails.append(f'missing_expected_char:{cid}')
                continue
            best_i, best_d = max(cands, key=lambda pair: (pair[1]['sims'].get(cid) if pair[1]['sims'].get(cid) is not None else -2.0))
            assigned[cid] = best_d
            used_faces.add(best_i)
    elif len(galleries) > 2 or (expected_role == 'auto' and any(k not in ('female', 'male') for k in galleries)):
        # General N-character auto-assignment (greedy max cosine similarity without face collision)
        pairs = []
        for fi, d in enumerate(enriched):
            for cid, sv in d['sims'].items():
                if sv is not None:
                    pairs.append((sv, fi, cid))
        pairs.sort(reverse=True)
        used_f, used_c = set(), set()
        for sv, fi, cid in pairs:
            if fi in used_f or cid in used_c:
                continue
            assigned[cid] = enriched[fi]
            used_f.add(fi)
            used_c.add(cid)
    else:
        # Legacy 2-character female / male assignment (preserves exact prior behavior)
        if len(enriched) == 1:
            f0 = enriched[0]
            if expected_role == 'female':
                assigned['female'] = f0
            elif expected_role == 'male':
                assigned['male'] = f0
            elif expected_role == 'both':
                fails.append('expected_both_faces_found_1')
                if (f0['female_sim'] or -2.0) >= (f0['male_sim'] or -2.0):
                    assigned['female'] = f0
                else:
                    assigned['male'] = f0
            else:
                if (f0['female_sim'] or -2.0) >= (f0['male_sim'] or -2.0):
                    assigned['female'] = f0
                else:
                    assigned['male'] = f0
        else:
            if expected_role == 'female':
                assigned['female'] = max(enriched, key=lambda d: (d['female_sim'] if d['female_sim'] is not None else -2.0))
            elif expected_role == 'male':
                assigned['male'] = max(enriched, key=lambda d: (d['male_sim'] if d['male_sim'] is not None else -2.0))
            else:
                fb = max(enriched, key=lambda d: (d['female_sim'] if d['female_sim'] is not None else -2.0))
                assigned['female'] = fb
                others = [d for d in enriched if d is not fb]
                assigned['male'] = max(others, key=lambda d: (d['male_sim'] if d['male_sim'] is not None else -2.0))

    for cid, face_obj in assigned.items():
        if face_obj is None:
            continue
        if face_obj['chin_y_pct'] > 65.0:
            warns.append(f"{cid}_chin_low(chin_y={face_obj['chin_y_pct']}%>65% -> B7 framing warning)")
        if face_obj['too_small']:
            msg = f"{cid}_unmeasurable(face_w={face_obj['w']}px<{min_face_px}px -> tighten framing)"
            if allow_small_face:
                warns.append(msg)
            else:
                fails.append(msg)
                continue
        ginfo = galleries.get(cid)
        if not ginfo or not ginfo.get('embs'):
            continue
        eff_min = float(ginfo['min_sim'])
        if side_profile:
            if face_obj.get('is_true_profile'):
                eff_min = min(eff_min, float(ginfo['side_sim']))
            else:
                warns.append(f"{cid}_side_profile_rejected(frontal_face: eye_span={face_obj.get('eye_span')}, nose_off={face_obj.get('nose_off')})")
        sv = face_obj['sims'].get(cid)
        if sv is None or sv < eff_min:
            fails.append(f"{cid}_sim={sv} < {eff_min}")

    female_best = assigned.get('female')
    male_best = assigned.get('male')
    unmeasurable = any('unmeasurable' in x for x in fails)
    status = 'PASS' if not fails else ('UNMEASURABLE' if unmeasurable else 'FAIL')
    return {
        'ok': len(fails) == 0,
        'status': status,
        'image': os.path.basename(img_path),
        'path': img_path,
        'size': [W, H],
        'faces_found': len(enriched),
        'characters': assigned,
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
    ap.add_argument('--char', action='append', default=[], help='Extra character gallery: char_id=path1;path2 (repeatable)')
    ap.add_argument('--expected-role', default='auto', choices=['auto', 'female', 'male', 'both'])
    ap.add_argument('--expected-chars', default='', help='Comma-separated expected character IDs (overrides --expected-role)')
    ap.add_argument('--min-sim', type=float, default=0.62)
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
    reg = resolve_character_registry(cfg_all)
    if args.female_refs:
        f_refs = expand_media_spec(args.female_refs)
    else:
        f_refs = expand_media_spec(resolve_character_refs('female', include_profile=args.side_profile))

    if args.male_refs:
        m_refs = expand_media_spec(args.male_refs)
    else:
        m_refs = expand_media_spec(resolve_character_refs('male', include_profile=args.side_profile))

    extra_ref_specs = {}
    for cid, ent in reg.items():
        if ent.get('role') in ('female', 'male') or cid in ('female', 'male'):
            continue
        rlist = list(ent.get('refs') or [])
        if args.side_profile:
            for pp in (ent.get('profile_refs') or []):
                if pp not in rlist:
                    rlist.append(pp)
        if rlist:
            extra_ref_specs[cid] = {
                'paths': rlist,
                'min_sim': float(ent.get('min_sim', args.min_sim)),
                'side_sim': float(ent.get('side_profile_sim', 0.42)),
            }
    for spec in (args.char or []):
        if '=' not in str(spec):
            continue
        cid, rspec = str(spec).split('=', 1)
        cid = cid.strip()
        if not cid:
            continue
        extra_ref_specs[cid] = {
            'paths': expand_media_spec(rspec),
            'min_sim': args.min_sim,
            'side_sim': 0.42,
        }

    min_f = args.min_female_sim
    min_m = args.min_male_sim
    cli_expected_chars = [c.strip() for c in str(args.expected_chars or '').split(',') if c.strip()]

    targets = []  # list of (label, path, expected_role, expected_chars)
    if args.storyboard:
        with open(args.storyboard, 'r', encoding='utf-8-sig') as fh:
            sb = json.load(fh)
        root_dir = os.path.dirname(os.path.dirname(os.path.abspath(args.storyboard)))
        subj_char_map = {}
        for s in (sb.get('subjects') or []):
            try:
                sid = int(s.get('id', 0))
            except Exception:
                continue
            if s.get('char_id'):
                subj_char_map[sid] = str(s['char_id']).strip()
        seen = set()
        for idx, sg in enumerate(sb.get('segments', []), start=1):
            if sg.get('no_face') is True:
                continue
            ss = str(sg.get('shot_size', '')).upper()
            if ss in ('INSERT', 'INSERT_MACRO'):
                continue
            ff = str(sg.get('first_frame') or '').strip()
            if not ff:
                continue
            abs_ff = ff if os.path.isabs(ff) else os.path.normpath(os.path.join(root_dir, ff))
            if not os.path.exists(abs_ff):
                abs_ff = os.path.abspath(ff)
            key = abs_ff.lower()
            if key in seen:
                continue
            seen.add(key)
            seg_exp_chars = list(cli_expected_chars)
            if not seg_exp_chars and subj_char_map:
                for ab in (sg.get('actor_beats') or []):
                    vis = str(ab.get('on_screen') or 'full').strip().lower()
                    if vis in ('partial', 'absent'):
                        continue
                    try:
                        asid = int(ab.get('subject', 0))
                    except Exception:
                        continue
                    cid = subj_char_map.get(asid)
                    if cid and cid not in seg_exp_chars:
                        seg_exp_chars.append(cid)
            targets.append((f'seg{idx:02d}', abs_ff, args.expected_role, seg_exp_chars))
    if args.images:
        for p in expand_media_spec(args.images):
            targets.append((os.path.basename(p), p, args.expected_role, list(cli_expected_chars)))

    if not targets:
        print(json.dumps({'ok': False, 'error': 'No target images provided (--images or --storyboard)'}, ensure_ascii=False))
        sys.exit(2)

    engine = BuffaloFaceEngine(model_dir)
    f_embs, f_used = load_gallery_embeddings(engine, f_refs)
    m_embs, m_used = load_gallery_embeddings(engine, m_refs)
    extra_galleries = {}
    extra_used = {}
    for cid, einfo in extra_ref_specs.items():
        embs, used = load_gallery_embeddings(engine, einfo['paths'])
        if embs:
            extra_galleries[cid] = {'embs': embs, 'min_sim': einfo['min_sim'], 'side_sim': einfo['side_sim']}
            extra_used[cid] = used

    results = []
    for label, path, role, exp_chars in targets:
        r = evaluate_image(
            engine, path, f_embs, m_embs,
            expected_role=role, min_female=min_f, min_male=min_m,
            min_face_px=args.min_face_px, allow_small_face=args.allow_small_face,
            side_profile=args.side_profile, side_profile_sim=0.42,
            extra_galleries=extra_galleries, expected_chars=exp_chars or None,
        )
        r['label'] = label
        results.append(r)

    passed = sum(1 for r in results if r['ok'])
    failed = len(results) - passed
    all_galleries = {'female': f_used, 'male': m_used}
    all_galleries.update(extra_used)
    summary = {
        'ok': failed == 0,
        'passed': passed,
        'failed': failed,
        'total': len(results),
        'thresholds': {
            'min_female_sim': min_f,
            'min_male_sim': min_m,
            'min_sim': args.min_sim,
            'min_face_px': args.min_face_px,
            'side_profile': args.side_profile,
        },
        'galleries': all_galleries,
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
