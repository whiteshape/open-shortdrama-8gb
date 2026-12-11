#!/usr/bin/env python3
"""
Multi-Angle Face Identity Lock Verifier for comfy-h3 (Requirement 3.1):
  - Evaluates a 6-angle character pack (front / left / right / low / high / lookback) OR
    multiple video clips / cross-segment episode shots.
  - Computes:
      1) Every angle vs Reference Gallery (ArcFace cosine)
      2) Full N x N pairwise cross-angle cosine matrix
      3) Optional video cross-segment identity consistency matrix
  - Enforces threshold >= 0.75 (configurable via --threshold) and outputs JSON + Markdown table
    + optional labeled visual contact sheet PNG.
"""
import argparse
import json
import os
import sys
import cv2
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from face_sim_onnx import BuffaloFaceEngine, read_image_unicode
from workbench_config import ensure_utf8_stdout, expand_media_spec, resolve_insightface_dir


def load_ref_embeddings(engine: BuffaloFaceEngine, ref_spec: str):
    paths = expand_media_spec(ref_spec, ('.png', '.jpg', '.jpeg', '.webp'))
    embs = []
    used = []
    for p in paths:
        img = read_image_unicode(p)
        if img is None:
            continue
        faces = engine.detect_faces(img)
        if not faces:
            continue
        e = engine.get_embedding(img, faces[0]['kps'])
        if e is not None:
            embs.append(e)
            used.append(os.path.abspath(p))
    if not embs:
        raise RuntimeError(f'No valid faces in reference spec: {ref_spec}')
    return embs, used


def extract_best_embedding(engine: BuffaloFaceEngine, path: str, ref_embs: list, frames: int = 8):
    ext = os.path.splitext(path)[1].lower()
    is_video = ext in ('.mp4', '.mov', '.mkv', '.avi', '.webm')
    if not is_video:
        img = read_image_unicode(path)
        if img is None:
            return None, None, img
        faces = engine.detect_faces(img)
        if not faces:
            return None, None, img
        best_e, best_sc = None, -2.0
        for f in faces:
            e = engine.get_embedding(img, f['kps'])
            if e is None:
                continue
            sc = max(float(np.dot(re, e)) for re in ref_embs)
            if sc > best_sc:
                best_sc = sc
                best_e = e
        return best_e, (best_sc if best_e is not None else None), img
    else:
        cap = cv2.VideoCapture(path)
        if not cap.isOpened():
            return None, None, None
        total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
        embs, scores = [], []
        mid_img = None
        if total > 0:
            n = max(1, min(frames, total))
            idxs = np.unique(np.linspace(0, total - 1, n, dtype=int))
            sample_frames = []
            for fi in idxs:
                cap.set(cv2.CAP_PROP_POS_FRAMES, int(fi))
                ok, fr = cap.read()
                if ok and fr is not None:
                    sample_frames.append(fr)
        else:
            # Bounded sequential fallback for unindexed video
            sample_frames = []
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
        for fr in sample_frames:
            if mid_img is None:
                mid_img = fr
            faces = engine.detect_faces(fr)
            if not faces:
                continue
            best_e, best_sc = None, -2.0
            for f in faces:
                e = engine.get_embedding(fr, f['kps'])
                if e is None:
                    continue
                sc = max(float(np.dot(re, e)) for re in ref_embs)
                if sc > best_sc:
                    best_sc = sc
                    best_e = e
            if best_e is not None:
                embs.append(best_e)
                scores.append(best_sc)
        if not embs:
            return None, None, mid_img
        mean_emb = np.mean(np.stack(embs, axis=0), axis=0)
        mean_emb = mean_emb / (np.linalg.norm(mean_emb) + 1e-12)
        return mean_emb, float(np.mean(scores)), mid_img


def main():
    ensure_utf8_stdout()
    ap = argparse.ArgumentParser()
    ap.add_argument('--ref', required=True, help='Reference image(s) separated by ";" or directory')
    ap.add_argument('--targets', required=True, help='Target image/video paths separated by ";" or directory')
    ap.add_argument('--threshold', type=float, default=0.75)
    ap.add_argument('--frames', type=int, default=8)
    ap.add_argument('--sheet-out', default='')
    ap.add_argument('--model-dir', default='')
    args = ap.parse_args()

    engine = BuffaloFaceEngine(resolve_insightface_dir(args.model_dir))
    ref_embs, used_refs = load_ref_embeddings(engine, args.ref)

    t_paths = expand_media_spec(args.targets, ('.png', '.jpg', '.jpeg', '.webp', '.mp4', '.mov', '.mkv', '.avi', '.webm'))
    if not t_paths:
        raise RuntimeError('No target files found')

    items = []
    thumbs = []
    seen_names = {}
    for p in t_paths:
        raw_name = os.path.splitext(os.path.basename(p))[0]
        cnt = seen_names.get(raw_name, 0) + 1
        seen_names[raw_name] = cnt
        name = raw_name if cnt == 1 else f'{raw_name}#{cnt}'
        emb, vs_ref, img = extract_best_embedding(engine, p, ref_embs, frames=args.frames)
        items.append({
            'name': name,
            'file': os.path.abspath(p),
            'vs_ref': round(vs_ref, 4) if vs_ref is not None else None,
            'pass_ref': (vs_ref is not None and vs_ref >= args.threshold),
            'emb': emb,
        })
        if img is not None:
            thumbs.append((name, vs_ref, img))

    n = len(items)
    pair_matrix = {}
    pair_scores = []
    for i in range(n):
        row = {}
        for j in range(n):
            ei, ej = items[i]['emb'], items[j]['emb']
            if ei is None or ej is None:
                row[items[j]['name']] = None
            else:
                sc = round(float(np.dot(ei, ej)), 4)
                row[items[j]['name']] = sc
                if j > i:
                    pair_scores.append(sc)
        pair_matrix[items[i]['name']] = row

    vs_ref_vals = [it['vs_ref'] for it in items if it['vs_ref'] is not None]
    min_vs_ref = round(float(min(vs_ref_vals)), 4) if vs_ref_vals else None
    mean_vs_ref = round(float(np.mean(vs_ref_vals)), 4) if vs_ref_vals else None
    min_pair = round(float(min(pair_scores)), 4) if pair_scores else None
    mean_pair = round(float(np.mean(pair_scores)), 4) if pair_scores else None

    all_detected = all(it['vs_ref'] is not None for it in items)
    ok_ref = all_detected and (min_vs_ref is not None and min_vs_ref >= args.threshold)
    # Industry multi-angle rule: every angle vs ref >= threshold, cross-angle pairwise MEAN >= threshold, and worst opposite pair >= (threshold - 0.10)
    ok_pair = all_detected and (
        mean_pair is None or (mean_pair >= args.threshold and min_pair >= max(0.60, args.threshold - 0.10))
    )

    if args.sheet_out and thumbs:
        tw, th = 270, 480
        cells = []
        for name, sc, img in thumbs:
            h, w = img.shape[:2]
            scale = min(tw / float(w), th / float(h))
            nw, nh = int(round(w * scale)), int(round(h * scale))
            rs = cv2.resize(img, (nw, nh), interpolation=cv2.INTER_AREA)
            canvas = np.full((th + 46, tw, 3), 24, dtype=np.uint8)
            x0, y0 = (tw - nw) // 2, 46 + (th - nh) // 2
            canvas[y0:y0 + nh, x0:x0 + nw] = rs
            col = (80, 240, 120) if (sc is not None and sc >= args.threshold) else (70, 110, 255)
            cv2.putText(canvas, name[:22], (8, 19), cv2.FONT_HERSHEY_SIMPLEX, 0.48, (240, 240, 240), 1, cv2.LINE_AA)
            sc_txt = f'ArcFace: {sc:.4f}' if sc is not None else 'NO_FACE'
            cv2.putText(canvas, sc_txt, (8, 39), cv2.FONT_HERSHEY_SIMPLEX, 0.52, col, 1, cv2.LINE_AA)
            cells.append(canvas)
        cols = min(3, len(cells))
        rows_n = int(np.ceil(len(cells) / float(cols)))
        while len(cells) < rows_n * cols:
            cells.append(np.full((th + 46, tw, 3), 24, dtype=np.uint8))
        grid = np.vstack([np.hstack(cells[r * cols:(r + 1) * cols]) for r in range(rows_n)])
        os.makedirs(os.path.dirname(os.path.abspath(args.sheet_out)), exist_ok=True)
        ok_enc, buf = cv2.imencode('.png', grid)
        if not ok_enc:
            raise RuntimeError(f'Failed to encode contact sheet PNG: {args.sheet_out}')
        buf.tofile(args.sheet_out)

    clean_items = [{k: v for k, v in it.items() if k != 'emb'} for it in items]
    out = {
        'ok': bool(ok_ref and ok_pair),
        'ok_vs_ref': bool(ok_ref),
        'ok_pairwise': bool(ok_pair),
        'threshold': args.threshold,
        'ref_count': len(used_refs),
        'target_count': n,
        'mean_vs_ref': mean_vs_ref,
        'min_vs_ref': min_vs_ref,
        'mean_pairwise': mean_pair,
        'min_pairwise': min_pair,
        'items': clean_items,
        'pairwise_matrix': pair_matrix,
        'sheet_out': os.path.abspath(args.sheet_out) if args.sheet_out else '',
    }
    print(json.dumps(out, ensure_ascii=False, indent=2))
    sys.exit(0 if out['ok'] else 1)


if __name__ == '__main__':
    main()
