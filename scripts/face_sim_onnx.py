#!/usr/bin/env python3
"""
Standalone ONNX ArcFace similarity evaluator using InsightFace buffalo_l models:
  - det_10g.onnx (SCRFD 10G face detector + 5-point landmarks)
  - 2d106det.onnx (106-point landmark refinement / profile fallback)
  - w600k_r50.onnx (ArcFace ResNet50 512-d L2-normalized embedding)

No insightface Python package required; uses onnxruntime + opencv-python + numpy.
"""
import argparse
import json
import os
import sys
import cv2
import numpy as np
import onnxruntime as ort

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
from workbench_config import (
    ensure_utf8_stdout,
    expand_media_spec,
    read_image_unicode as _cfg_read_image_unicode,
    resolve_insightface_dir,
)

ARCFACE_DST = np.array([
    [38.2946, 51.6963],
    [73.5318, 51.5014],
    [56.0252, 71.7366],
    [41.5493, 92.3655],
    [70.7299, 92.2041],
], dtype=np.float32)

# Canonical 106-point landmark indices corresponding to 5-point ArcFace alignment
# (left eye center avg, right eye center avg, nose tip, left mouth corner, right mouth corner)
LMK106_LEFT_EYE = [35, 39]
LMK106_RIGHT_EYE = [89, 93]
LMK106_NOSE = 86
LMK106_MOUTH_L = 52
LMK106_MOUTH_R = 61


def nms(dets: np.ndarray, thresh: float = 0.4):
    x1, y1, x2, y2, scores = dets[:, 0], dets[:, 1], dets[:, 2], dets[:, 3], dets[:, 4]
    areas = (x2 - x1 + 1.0) * (y2 - y1 + 1.0)
    order = scores.argsort()[::-1]
    keep = []
    while order.size > 0:
        i = order[0]
        keep.append(i)
        xx1 = np.maximum(x1[i], x1[order[1:]])
        yy1 = np.maximum(y1[i], y1[order[1:]])
        xx2 = np.minimum(x2[i], x2[order[1:]])
        yy2 = np.minimum(y2[i], y2[order[1:]])
        w = np.maximum(0.0, xx2 - xx1 + 1.0)
        h = np.maximum(0.0, yy2 - yy1 + 1.0)
        inter = w * h
        ovr = inter / (areas[i] + areas[order[1:]] - inter + 1e-6)
        inds = np.where(ovr <= thresh)[0]
        order = order[inds + 1]
    return keep


class BuffaloFaceEngine:
    def __init__(self, model_dir: str):
        providers = ['CPUExecutionProvider']
        so = ort.SessionOptions()
        so.log_severity_level = 3
        self.det = ort.InferenceSession(os.path.join(model_dir, 'det_10g.onnx'), sess_options=so, providers=providers)
        self.rec = ort.InferenceSession(os.path.join(model_dir, 'w600k_r50.onnx'), sess_options=so, providers=providers)
        lmk_path = os.path.join(model_dir, '2d106det.onnx')
        self.lmk106 = ort.InferenceSession(lmk_path, sess_options=so, providers=providers) if os.path.exists(lmk_path) else None
        self.det_in = self.det.get_inputs()[0].name
        self.rec_in = self.rec.get_inputs()[0].name
        self.lmk_in = self.lmk106.get_inputs()[0].name if self.lmk106 else None
        self.strides = [8, 16, 32]
        self.num_anchors = 2

    def _detect_raw(self, img_bgr: np.ndarray, input_size: int = 640, thresh: float = 0.5):
        h, w = img_bgr.shape[:2]
        im_ratio = float(h) / max(1, w)
        if im_ratio > 1.0:
            new_h = input_size
            new_w = max(1, min(input_size, int(round(new_h / im_ratio))))
            det_scale = float(new_h) / max(1, h)
        else:
            new_w = input_size
            new_h = max(1, min(input_size, int(round(new_w * im_ratio))))
            det_scale = float(new_w) / max(1, w)
        resized = cv2.resize(img_bgr, (new_w, new_h), interpolation=cv2.INTER_LINEAR)
        det_img = np.zeros((input_size, input_size, 3), dtype=np.uint8)
        det_img[:new_h, :new_w, :] = resized

        blob = cv2.dnn.blobFromImage(det_img, 1.0 / 128.0, (input_size, input_size), (127.5, 127.5, 127.5), swapRB=True)
        outs = self.det.run(None, {self.det_in: blob})
        fmc = len(self.strides)

        scores_list, bboxes_list, kpss_list = [], [], []
        for idx, stride in enumerate(self.strides):
            scores = outs[idx].reshape(-1)
            bbox_preds = outs[idx + fmc].reshape(-1, 4) * stride
            kps_preds = outs[idx + fmc * 2].reshape(-1, 10) * stride
            fm_h = input_size // stride
            fm_w = input_size // stride
            anchor_centers = np.stack(np.mgrid[:fm_h, :fm_w][::-1], axis=-1).astype(np.float32)
            anchor_centers = (anchor_centers * stride).reshape((-1, 2))
            anchor_centers = np.stack([anchor_centers] * self.num_anchors, axis=1).reshape((-1, 2))

            pos_inds = np.where(scores >= thresh)[0]
            if pos_inds.size == 0:
                continue
            ac = anchor_centers[pos_inds]
            bp = bbox_preds[pos_inds]
            kp = kps_preds[pos_inds]

            x1 = ac[:, 0] - bp[:, 0]
            y1 = ac[:, 1] - bp[:, 1]
            x2 = ac[:, 0] + bp[:, 2]
            y2 = ac[:, 1] + bp[:, 3]
            bboxes = np.stack([x1, y1, x2, y2], axis=-1)

            kps = np.zeros((pos_inds.size, 5, 2), dtype=np.float32)
            for k in range(5):
                kps[:, k, 0] = ac[:, 0] + kp[:, k * 2]
                kps[:, k, 1] = ac[:, 1] + kp[:, k * 2 + 1]

            scores_list.append(scores[pos_inds])
            bboxes_list.append(bboxes)
            kpss_list.append(kps)

        if not scores_list:
            return []

        scores = np.concatenate(scores_list)
        bboxes = np.concatenate(bboxes_list) / det_scale
        kpss = np.concatenate(kpss_list) / det_scale

        dets = np.hstack((bboxes, scores[:, None])).astype(np.float32)
        keep = nms(dets, thresh=0.4)
        faces = []
        for i in keep:
            x1, y1, x2, y2, sc = dets[i]
            area = max(0.0, x2 - x1) * max(0.0, y2 - y1)
            faces.append({
                'bbox': [float(x1), float(y1), float(x2), float(y2)],
                'score': float(sc),
                'area': float(area),
                'kps': kpss[i].copy(),
                'fallback': False,
            })
        # Sort by descending bounding-box area (index 0 = largest face)
        faces.sort(key=lambda f: f['area'], reverse=True)
        return faces

    def _refine_kps_2d106(self, img_bgr: np.ndarray, bbox):
        if self.lmk106 is None:
            return None
        x1, y1, x2, y2 = bbox
        w, h = x2 - x1, y2 - y1
        if w < 10 or h < 10:
            return None
        cx, cy = (x1 + x2) * 0.5, (y1 + y2) * 0.5
        scale = 192.0 / (max(w, h) * 1.5)
        M = np.array([
            [scale, 0.0, 96.0 - cx * scale],
            [0.0, scale, 96.0 - cy * scale],
        ], dtype=np.float32)
        crop = cv2.warpAffine(img_bgr, M, (192, 192), borderValue=0)
        blob = cv2.dnn.blobFromImage(crop, 1.0, (192, 192), (0.0, 0.0, 0.0), swapRB=True)
        pred = self.lmk106.run(None, {self.lmk_in: blob})[0].reshape(106, 2)
        pred = (pred + 1.0) * 96.0
        inv_M = cv2.invertAffineTransform(M)
        ones = np.ones((106, 1), dtype=np.float32)
        pts = np.hstack([pred, ones]) @ inv_M.T
        kps5 = np.array([
            pts[LMK106_LEFT_EYE].mean(axis=0),
            pts[LMK106_RIGHT_EYE].mean(axis=0),
            pts[LMK106_NOSE],
            pts[LMK106_MOUTH_L],
            pts[LMK106_MOUTH_R],
        ], dtype=np.float32)
        return kps5

    def detect_faces(self, img_bgr: np.ndarray):
        # Pass 1: standard threshold
        faces = self._detect_raw(img_bgr, input_size=640, thresh=0.50)
        if faces:
            return faces
        # Pass 2: profile / low-confidence fallback + 2d106det landmark refinement
        faces = self._detect_raw(img_bgr, input_size=640, thresh=0.22)
        if not faces:
            # Pass 3: padded border fallback for ultra-tight head crops
            h, w = img_bgr.shape[:2]
            pad_y, pad_x = int(h * 0.4), int(w * 0.4)
            padded = cv2.copyMakeBorder(img_bgr, pad_y, pad_y, pad_x, pad_x, cv2.BORDER_CONSTANT, value=(128, 128, 128))
            pfaces = self._detect_raw(padded, input_size=640, thresh=0.25)
            for pf in pfaces:
                pf['bbox'] = [
                    max(0.0, pf['bbox'][0] - pad_x), max(0.0, pf['bbox'][1] - pad_y),
                    min(float(w), pf['bbox'][2] - pad_x), min(float(h), pf['bbox'][3] - pad_y),
                ]
                pf['kps'][:, 0] -= pad_x
                pf['kps'][:, 1] -= pad_y
                pf['area'] = max(0.0, pf['bbox'][2] - pf['bbox'][0]) * max(0.0, pf['bbox'][3] - pf['bbox'][1])
            faces = sorted([pf for pf in pfaces if pf['area'] > 0.0], key=lambda x: x['area'], reverse=True)
        if not faces:
            # Pass 4: higher resolution scan for small faces
            faces = self._detect_raw(img_bgr, input_size=960, thresh=0.22)
        for f in faces:
            f['fallback'] = True
            kps106 = self._refine_kps_2d106(img_bgr, f['bbox'])
            if kps106 is not None:
                f['kps'] = kps106
        return faces

    def get_embedding(self, img_bgr: np.ndarray, kps: np.ndarray):
        kps_f = np.asarray(kps, dtype=np.float32)
        if not np.all(np.isfinite(kps_f)):
            return None
        M, _ = cv2.estimateAffinePartial2D(kps_f, ARCFACE_DST, method=cv2.LMEDS)
        if M is None:
            M, _ = cv2.estimateAffinePartial2D(kps_f, ARCFACE_DST)
        if M is None or M.size == 0:
            return None
        aligned = cv2.warpAffine(img_bgr, M, (112, 112), borderValue=0)
        blob = cv2.dnn.blobFromImage(aligned, 1.0 / 127.5, (112, 112), (127.5, 127.5, 127.5), swapRB=True)
        emb = self.rec.run(None, {self.rec_in: blob})[0].reshape(-1).astype(np.float32)
        norm = np.linalg.norm(emb) + 1e-12
        return emb / norm


def read_image_unicode(path: str):
    return _cfg_read_image_unicode(path)


def verdict_from_score(score: float) -> str:
    if score >= 0.75:
        return 'SAME_PERSON'
    elif score >= 0.55:
        return 'SIMILAR'
    return 'DIFFERENT'


def pick_face_and_score(engine: BuffaloFaceEngine, img_bgr: np.ndarray, ref_embs: list, face_mode: str, face_index: int):
    faces = engine.detect_faces(img_bgr)
    if not faces:
        return None, 0, False

    def score_emb(emb):
        # Against multi-angle gallery: take max cosine across all reference angles of the same person
        return max(float(np.dot(re_vec, emb)) for re_vec in ref_embs)

    if face_mode == 'best_match':
        best_score = None
        best_fb = False
        for f in faces:
            emb = engine.get_embedding(img_bgr, f['kps'])
            if emb is None:
                continue
            sc = score_emb(emb)
            if best_score is None or sc > best_score:
                best_score = sc
                best_fb = bool(f['fallback'])
        return best_score, len(faces), best_fb
    else:
        idx = face_index if (0 <= face_index < len(faces)) else 0
        f = faces[idx]
        emb = engine.get_embedding(img_bgr, f['kps'])
        if emb is None:
            return None, len(faces), bool(f['fallback'])
        sc = score_emb(emb)
        return sc, len(faces), bool(f['fallback'])


def main():
    ensure_utf8_stdout()
    ap = argparse.ArgumentParser()
    ap.add_argument('--ref', required=True, help='Single image path, or semicolon-separated multi-angle gallery paths, or a directory')
    ap.add_argument('--target', required=True)
    ap.add_argument('--frames', type=int, default=10)
    ap.add_argument('--face-mode', choices=['index', 'best_match'], default='index')
    ap.add_argument('--face-index', type=int, default=0)
    ap.add_argument('--model-dir', default='')
    args = ap.parse_args()

    model_dir = resolve_insightface_dir(args.model_dir)
    engine = BuffaloFaceEngine(model_dir)
    ref_paths = expand_media_spec(args.ref)
    if not ref_paths:
        raise RuntimeError(f'No reference images resolved from: {args.ref}')

    ref_embs = []
    used_refs = []
    for rp in ref_paths:
        ref_img = read_image_unicode(rp)
        if ref_img is None:
            continue
        ref_faces = engine.detect_faces(ref_img)
        if not ref_faces:
            continue
        emb = engine.get_embedding(ref_img, ref_faces[0]['kps'])
        if emb is not None:
            ref_embs.append(emb)
            used_refs.append(os.path.abspath(rp))
    if not ref_embs:
        raise RuntimeError(f'No face detected in any ref image: {args.ref}')

    ext = os.path.splitext(args.target)[1].lower()
    is_video = ext in ('.mp4', '.mov', '.mkv', '.avi', '.webm')

    samples = []
    if not is_video:
        tgt_img = read_image_unicode(args.target)
        if tgt_img is None:
            raise RuntimeError(f'Cannot read target image: {args.target}')
        sc, nfaces, fb = pick_face_and_score(engine, tgt_img, ref_embs, args.face_mode, args.face_index)
        samples.append({
            'frame': 0,
            'time_s': 0.0,
            'cosine': round(sc, 4) if sc is not None else None,
            'faces_detected': nfaces,
            'fallback_2d106': fb,
        })
    else:
        cap = cv2.VideoCapture(args.target)
        if not cap.isOpened():
            raise RuntimeError(f'Cannot open video: {args.target}')
        total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
        raw_fps = cap.get(cv2.CAP_PROP_FPS)
        fps = float(raw_fps) if (raw_fps is not None and np.isfinite(raw_fps) and raw_fps > 0) else 24.0
        if total > 0:
            n = max(1, min(args.frames, total))
            idxs = np.unique(np.linspace(0, total - 1, n, dtype=int))
            for fi in idxs:
                cap.set(cv2.CAP_PROP_POS_FRAMES, int(fi))
                ok, frame = cap.read()
                if not ok or frame is None:
                    samples.append({'frame': int(fi), 'time_s': round(fi / fps, 2), 'cosine': None, 'faces_detected': 0, 'fallback_2d106': False})
                    continue
                sc, nfaces, fb = pick_face_and_score(engine, frame, ref_embs, args.face_mode, args.face_index)
                samples.append({
                    'frame': int(fi),
                    'time_s': round(fi / fps, 2),
                    'cosine': round(sc, 4) if sc is not None else None,
                    'faces_detected': nfaces,
                    'fallback_2d106': fb,
                })
        else:
            # Bounded streaming fallback for unindexed containers (prevents multi-GB RAM OOM)
            max_keep = max(1, int(args.frames))
            kept = []
            f_idx = 0
            stride = 1
            while True:
                ok, frame = cap.read()
                if not ok or frame is None:
                    break
                if f_idx % stride == 0:
                    kept.append((f_idx, frame))
                    if len(kept) > max_keep * 2:
                        kept = kept[::2]
                        stride *= 2
                f_idx += 1
            if kept:
                n = max(1, min(max_keep, len(kept)))
                pick = np.unique(np.linspace(0, len(kept) - 1, n, dtype=int))
                for pi in pick:
                    fi, frame = kept[int(pi)]
                    sc, nfaces, fb = pick_face_and_score(engine, frame, ref_embs, args.face_mode, args.face_index)
                    samples.append({
                        'frame': int(fi), 'time_s': round(fi / fps, 2),
                        'cosine': round(sc, 4) if sc is not None else None,
                        'faces_detected': nfaces, 'fallback_2d106': fb,
                    })
        cap.release()

    valid = [s['cosine'] for s in samples if s['cosine'] is not None]
    fail_cnt = sum(1 for s in samples if s['cosine'] is None)
    fb_cnt = sum(1 for s in samples if s['fallback_2d106'])
    fail_rate = round(100.0 * fail_cnt / max(1, len(samples)), 1)

    if valid:
        mean_v = round(float(np.mean(valid)), 4)
        min_v = round(float(np.min(valid)), 4)
        max_v = round(float(np.max(valid)), 4)
        verdict = verdict_from_score(mean_v)
    else:
        mean_v = min_v = max_v = None
        verdict = 'NO_FACE'

    out = {
        'ref': used_refs[0] if len(used_refs) == 1 else ';'.join(used_refs),
        'ref_count': len(used_refs),
        'target': os.path.abspath(args.target),
        'is_video': is_video,
        'face_mode': args.face_mode,
        'face_index': args.face_index,
        'samples_total': len(samples),
        'samples_valid': len(valid),
        'fail_count': fail_cnt,
        'fail_rate_pct': fail_rate,
        'fallback_count': fb_cnt,
        'mean': mean_v,
        'min': min_v,
        'max': max_v,
        'verdict': verdict,
        'warning': ('FAIL_RATE_OVER_20PCT' if fail_rate > 20.0 else ''),
        'frames': samples,
    }
    print(json.dumps(out, ensure_ascii=False))


if __name__ == '__main__':
    main()
