"""Script verifikasi langsung model ../assets/ml/best.tflite via webcam atau folder gambar uji (termasuk mode gelap & empty table)."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from pathlib import Path
import sys
import time

import cv2
import numpy as np
import yaml

SRC_DIR = Path(__file__).resolve().parent
BASE_DIR = SRC_DIR.parent
DEFAULT_MODEL_PATH = BASE_DIR.parent / "assets" / "ml" / "best.tflite"
DEFAULT_LABELS_PATH = BASE_DIR.parent / "assets" / "ml" / "labels.txt"
DEFAULT_DATA_YAML = BASE_DIR / "data.yaml"
DEFAULT_SAVE_DIR = BASE_DIR / "outputs" / "tflite_tests"
IMAGE_EXTENSIONS = {".jpg", ".jpeg", ".png", ".bmp", ".webp"}

if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

from preprocessing import (
    apply_gamma,
    enhance_low_light,
    estimate_brightness,
    letterbox_resize,
)


@dataclass
class Detection:
    """Satu objek hasil deteksi TFLite setelah unproject letterbox, filter luas box, dan Class-Aware NMS."""

    class_id: int
    label: str
    confidence: float
    x1: int
    y1: int
    x2: int
    y2: int
    area_ratio: float


def load_labels(labels_path: Path, data_yaml_path: Path) -> list[str]:
    """Memuat daftar kelas dari assets/ml/labels.txt dengan fallback ke cv_pipeline/data.yaml."""
    if labels_path.exists():
        lines = [ln.strip() for ln in labels_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
        if lines:
            return lines
    if data_yaml_path.exists():
        cfg = yaml.safe_load(data_yaml_path.read_text(encoding="utf-8")) or {}
        names = cfg.get("names")
        if isinstance(names, dict):
            return [str(v).strip() for _, v in sorted(names.items(), key=lambda kv: int(kv[0]))]
        if isinstance(names, list):
            return [str(v).strip() for v in names]
    raise FileNotFoundError(f"Label kelas tidak ditemukan di {labels_path} maupun {data_yaml_path}.")


def _compute_iou_xyxy(a: tuple[float, float, float, float], b: tuple[float, float, float, float]) -> float:
    """Menghitung IoU antara dua kotak berformat (x1, y1, x2, y2)."""
    ix1 = max(a[0], b[0])
    iy1 = max(a[1], b[1])
    ix2 = min(a[2], b[2])
    iy2 = min(a[3], b[3])
    iw = max(0.0, ix2 - ix1)
    ih = max(0.0, iy2 - iy1)
    inter = iw * ih
    if inter <= 0.0:
        return 0.0
    area_a = max(0.0, a[2] - a[0]) * max(0.0, a[3] - a[1])
    area_b = max(0.0, b[2] - b[0]) * max(0.0, b[3] - b[1])
    union = area_a + area_b - inter
    return inter / union if union > 0.0 else 0.0


def class_aware_nms(
    candidates: list[Detection],
    iou_thresh: float = 0.45,
    cross_class_iou_thresh: float = 0.85,
) -> list[Detection]:
    """Class-Aware NMS diikuti supresi overlap ekstrem lintas kelas agar tidak muncul label ganda di 1 objek."""
    if not candidates:
        return []

    sorted_cands = sorted(candidates, key=lambda d: d.confidence, reverse=True)
    kept_per_class: list[Detection] = []

    by_class: dict[int, list[Detection]] = {}
    for cand in sorted_cands:
        cls_kept = by_class.setdefault(cand.class_id, [])
        box_a = (float(cand.x1), float(cand.y1), float(cand.x2), float(cand.y2))
        if all(
            _compute_iou_xyxy(box_a, (float(k.x1), float(k.y1), float(k.x2), float(k.y2))) <= iou_thresh
            for k in cls_kept
        ):
            cls_kept.append(cand)
            kept_per_class.append(cand)

    kept_per_class.sort(key=lambda d: d.confidence, reverse=True)
    if cross_class_iou_thresh <= 0.0 or cross_class_iou_thresh >= 1.0:
        return kept_per_class

    final_kept: list[Detection] = []
    for cand in kept_per_class:
        box_a = (float(cand.x1), float(cand.y1), float(cand.x2), float(cand.y2))
        if all(
            _compute_iou_xyxy(box_a, (float(k.x1), float(k.y1), float(k.x2), float(k.y2))) <= cross_class_iou_thresh
            for k in final_kept
        ):
            final_kept.append(cand)
    return final_kept


class TFLiteYoloDetector:
    """Wrapper inferensi langsung model YOLO .tflite menggunakan ai_edge_litert / tflite_runtime / TF / Ultralytics."""

    def __init__(
        self,
        model_path: Path,
        labels: list[str],
        backend: str = "auto",
        num_threads: int = 4,
    ) -> None:
        if not model_path.exists():
            raise FileNotFoundError(f"File model TFLite tidak ditemukan: {model_path}")
        self.model_path = model_path
        self.labels = labels
        self.backend_name = ""
        self.interpreter = None
        self.yolo_model = None
        self.input_size = 640
        self.input_dtype = np.float32
        self.input_quant = (0.0, 0)
        self.output_quant = (0.0, 0)
        self.output_dtype = np.float32
        self._input_index = 0
        self._output_index = 0

        self._init_runtime(backend.strip().lower(), num_threads=num_threads)

    def _init_runtime(self, backend: str, num_threads: int) -> None:
        order = (
            ["litert", "tflite_runtime", "tf", "ultralytics"]
            if backend == "auto"
            else [backend]
        )
        errors: list[str] = []

        for choice in order:
            try:
                if choice == "litert":
                    from ai_edge_litert.interpreter import Interpreter

                    self.interpreter = Interpreter(model_path=str(self.model_path), num_threads=num_threads)
                    self.backend_name = "ai_edge_litert"
                    break
                if choice == "tflite_runtime":
                    from tflite_runtime.interpreter import Interpreter

                    self.interpreter = Interpreter(model_path=str(self.model_path), num_threads=num_threads)
                    self.backend_name = "tflite_runtime"
                    break
                if choice == "tf":
                    import tensorflow as tf

                    self.interpreter = tf.lite.Interpreter(
                        model_path=str(self.model_path),
                        num_threads=num_threads,
                    )
                    self.backend_name = "tensorflow.lite"
                    break
                if choice == "ultralytics":
                    from ultralytics import YOLO

                    self.yolo_model = YOLO(str(self.model_path), task="detect")
                    self.backend_name = "ultralytics"
                    self.input_size = 640
                    return
                raise ValueError(f"Backend tidak dikenal: {choice}")
            except Exception as exc:
                errors.append(f"{choice}: {exc}")

        if self.interpreter is None:
            raise RuntimeError(
                "Gagal memuat model TFLite pada semua backend.\nDetail:\n  - " + "\n  - ".join(errors)
            )

        self.interpreter.allocate_tensors()
        in_det = self.interpreter.get_input_details()[0]
        out_det = self.interpreter.get_output_details()[0]
        self._input_index = int(in_det["index"])
        self._output_index = int(out_det["index"])
        in_shape = list(in_det["shape"])
        self.input_size = int(in_shape[1]) if len(in_shape) >= 3 else 640
        self.input_dtype = np.dtype(in_det["dtype"])
        self.output_dtype = np.dtype(out_det["dtype"])
        self.input_quant = tuple(in_det.get("quantization", (0.0, 0)))
        self.output_quant = tuple(out_det.get("quantization", (0.0, 0)))

        print(
            f"[INFO] Loaded {self.model_path.name} via {self.backend_name} | "
            f"Input={in_shape} ({self.input_dtype}) | Output={list(out_det['shape'])} ({self.output_dtype}) | "
            f"Labels={len(self.labels)}"
        )

    def _prepare_input_tensor(self, rgb_img: np.ndarray) -> np.ndarray:
        if self.input_dtype == np.float32:
            tensor = rgb_img.astype(np.float32) / 255.0
        elif self.input_dtype == np.uint8:
            scale, zp = self.input_quant
            if scale and scale > 0.0:
                tensor = np.clip(np.round((rgb_img.astype(np.float32) / 255.0) / scale + zp), 0, 255).astype(
                    np.uint8
                )
            else:
                tensor = rgb_img.astype(np.uint8)
        elif self.input_dtype == np.int8:
            scale, zp = self.input_quant
            scale = scale if scale and scale > 0.0 else (1.0 / 255.0)
            tensor = np.clip(np.round((rgb_img.astype(np.float32) / 255.0) / scale + zp), -128, 127).astype(
                np.int8
            )
        else:
            tensor = rgb_img.astype(self.input_dtype)
        return np.expand_dims(tensor, axis=0)

    def _decode_output(
        self,
        raw_out: np.ndarray,
        orig_w: int,
        orig_h: int,
        scale: float,
        pad: tuple[int, int],
        conf_thresh: float,
        iou_thresh: float,
        cross_class_iou: float,
        min_box_area: float,
        max_box_area: float,
    ) -> list[Detection]:
        out = raw_out
        if self.output_dtype in (np.uint8, np.int8):
            q_scale, q_zp = self.output_quant
            if q_scale and q_scale > 0.0:
                out = (out.astype(np.float32) - float(q_zp)) * float(q_scale)
            else:
                out = out.astype(np.float32)
        else:
            out = out.astype(np.float32)

        if out.ndim != 3:
            return []

        num_classes = len(self.labels)
        _, d1, d2 = out.shape
        if d1 == 4 + num_classes:
            # Format Ultralytics YOLO11/v8: [1, 4+nc, num_boxes] -> transpose ke [num_boxes, 4+nc]
            preds = out[0].T
            has_obj = False
        elif d2 == 4 + num_classes:
            preds = out[0]
            has_obj = False
        elif d2 == 5 + num_classes:
            preds = out[0]
            has_obj = True
        else:
            # Fallback jika jumlah label berbeda sedikit dengan output model
            preds = out[0].T if d1 < d2 else out[0]
            has_obj = preds.shape[1] == (5 + num_classes)

        if preds.size == 0:
            return []

        if has_obj:
            obj_conf = preds[:, 4]
            cls_scores = preds[:, 5 : 5 + num_classes]
            cls_ids = np.argmax(cls_scores, axis=1)
            scores = obj_conf * cls_scores[np.arange(len(preds)), cls_ids]
        else:
            cls_scores = preds[:, 4 : 4 + num_classes]
            cls_ids = np.argmax(cls_scores, axis=1)
            scores = cls_scores[np.arange(len(preds)), cls_ids]

        valid_mask = np.isfinite(scores) & (scores >= conf_thresh)
        if not np.any(valid_mask):
            return []

        valid_boxes = preds[valid_mask, :4]
        valid_ids = cls_ids[valid_mask]
        valid_scores = scores[valid_mask]

        dst = float(self.input_size)
        pad_x, pad_y = pad
        is_pixel_space = bool(np.max(np.abs(valid_boxes)) > 2.0)

        candidates: list[Detection] = []
        for box_raw, cls_id, conf in zip(valid_boxes, valid_ids, valid_scores):
            xc_raw, yc_raw, w_raw, h_raw = map(float, box_raw)
            if is_pixel_space:
                px_xc, px_yc, px_w, px_h = xc_raw, yc_raw, w_raw, h_raw
            else:
                px_xc = xc_raw * dst
                px_yc = yc_raw * dst
                px_w = w_raw * dst
                px_h = h_raw * dst

            # Unproject koordinat letterbox ke citra asli
            orig_xc = (px_xc - pad_x) / max(scale, 1e-6)
            orig_yc = (px_yc - pad_y) / max(scale, 1e-6)
            orig_bw = px_w / max(scale, 1e-6)
            orig_bh = px_h / max(scale, 1e-6)

            x1 = int(max(0, min(orig_w - 1, round(orig_xc - orig_bw / 2.0))))
            y1 = int(max(0, min(orig_h - 1, round(orig_yc - orig_bh / 2.0))))
            x2 = int(max(0, min(orig_w - 1, round(orig_xc + orig_bw / 2.0))))
            y2 = int(max(0, min(orig_h - 1, round(orig_yc + orig_bh / 2.0))))

            if x2 <= x1 or y2 <= y1:
                continue

            area_ratio = ((x2 - x1) * (y2 - y1)) / float(max(1, orig_w * orig_h))
            if area_ratio < min_box_area or area_ratio > max_box_area:
                continue

            c_idx = int(cls_id)
            label = self.labels[c_idx] if c_idx < len(self.labels) else f"class_{c_idx}"
            candidates.append(
                Detection(
                    class_id=c_idx,
                    label=label,
                    confidence=float(np.clip(conf, 0.0, 1.0)),
                    x1=x1,
                    y1=y1,
                    x2=x2,
                    y2=y2,
                    area_ratio=area_ratio,
                )
            )

        return class_aware_nms(
            candidates,
            iou_thresh=iou_thresh,
            cross_class_iou_thresh=cross_class_iou,
        )

    def predict(
        self,
        frame_bgr: np.ndarray,
        conf_thresh: float = 0.35,
        iou_thresh: float = 0.45,
        cross_class_iou: float = 0.85,
        min_box_area: float = 0.002,
        max_box_area: float = 0.90,
        use_low_light_enhance: bool = True,
    ) -> tuple[list[Detection], dict[str, float]]:
        """Menjalankan preprocessing + inferensi TFLite + filter box + Class-Aware NMS pada 1 frame BGR."""
        orig_h, orig_w = frame_bgr.shape[:2]
        raw_luma = estimate_brightness(frame_bgr)

        t0 = time.perf_counter()
        if use_low_light_enhance:
            proc_bgr, scale, pad = enhance_low_light(
                frame_bgr,
                target_size=self.input_size,
                apply_letterbox=True,
                return_meta=True,
            )
            enh_luma = estimate_brightness(proc_bgr)
        else:
            proc_bgr, scale, pad = letterbox_resize(frame_bgr, target_size=self.input_size)
            enh_luma = raw_luma
        t_prep = time.perf_counter()

        if self.yolo_model is not None:
            results = self.yolo_model.predict(
                proc_bgr,
                imgsz=self.input_size,
                conf=conf_thresh,
                iou=iou_thresh,
                verbose=False,
            )
            t_inf = time.perf_counter()
            dets: list[Detection] = []
            if results and results[0].boxes is not None:
                pad_x, pad_y = pad
                for b in results[0].boxes:
                    bx1, by1, bx2, by2 = map(float, b.xyxy[0].tolist())
                    x1 = int(max(0, min(orig_w - 1, round((bx1 - pad_x) / max(scale, 1e-6)))))
                    y1 = int(max(0, min(orig_h - 1, round((by1 - pad_y) / max(scale, 1e-6)))))
                    x2 = int(max(0, min(orig_w - 1, round((bx2 - pad_x) / max(scale, 1e-6)))))
                    y2 = int(max(0, min(orig_h - 1, round((by2 - pad_y) / max(scale, 1e-6)))))
                    if x2 <= x1 or y2 <= y1:
                        continue
                    area_ratio = ((x2 - x1) * (y2 - y1)) / float(max(1, orig_w * orig_h))
                    if area_ratio < min_box_area or area_ratio > max_box_area:
                        continue
                    cid = int(b.cls[0].item())
                    lbl = self.labels[cid] if cid < len(self.labels) else f"class_{cid}"
                    dets.append(
                        Detection(
                            class_id=cid,
                            label=lbl,
                            confidence=float(b.conf[0].item()),
                            x1=x1,
                            y1=y1,
                            x2=x2,
                            y2=y2,
                            area_ratio=area_ratio,
                        )
                    )
            dets = class_aware_nms(dets, iou_thresh=iou_thresh, cross_class_iou_thresh=cross_class_iou)
        else:
            rgb_img = cv2.cvtColor(proc_bgr, cv2.COLOR_BGR2RGB)
            inp = self._prepare_input_tensor(rgb_img)
            self.interpreter.set_tensor(self._input_index, inp)
            self.interpreter.invoke()
            raw_out = self.interpreter.get_tensor(self._output_index)
            t_inf = time.perf_counter()
            dets = self._decode_output(
                raw_out=raw_out,
                orig_w=orig_w,
                orig_h=orig_h,
                scale=scale,
                pad=pad,
                conf_thresh=conf_thresh,
                iou_thresh=iou_thresh,
                cross_class_iou=cross_class_iou,
                min_box_area=min_box_area,
                max_box_area=max_box_area,
            )

        meta = {
            "raw_luma": raw_luma,
            "enhanced_luma": enh_luma,
            "prep_ms": (t_prep - t0) * 1000.0,
            "infer_ms": (t_inf - t_prep) * 1000.0,
            "total_ms": (t_inf - t0) * 1000.0,
        }
        return dets, meta


def _class_color(class_id: int) -> tuple[int, int, int]:
    """Menghasilkan warna BGR konsisten per ID kelas."""
    palette = [
        (46, 204, 113),
        (52, 152, 219),
        (231, 76, 60),
        (241, 196, 15),
        (155, 89, 182),
        (230, 126, 34),
        (26, 188, 156),
        (233, 30, 99),
    ]
    return palette[class_id % len(palette)]


def draw_detections_overlay(
    frame_bgr: np.ndarray,
    detections: list[Detection],
    meta: dict[str, float],
    fps: float,
    conf_thresh: float,
    backend_name: str,
    enhance_enabled: bool,
) -> np.ndarray:
    """Menggambar bounding box, skor confidence, luas box %, luma, dan FPS pada frame output."""
    canvas = frame_bgr.copy()
    h, w = canvas.shape[:2]

    for det in detections:
        color = _class_color(det.class_id)
        cv2.rectangle(canvas, (det.x1, det.y1), (det.x2, det.y2), color, 2)
        caption = f"{det.label} {det.confidence:.2f} ({det.area_ratio * 100:.0f}%)"
        (tw, th), baseline = cv2.getTextSize(caption, cv2.FONT_HERSHEY_SIMPLEX, 0.55, 2)
        top_y = max(th + 8, det.y1)
        cv2.rectangle(canvas, (det.x1, top_y - th - 8), (min(w - 1, det.x1 + tw + 8), top_y + baseline - 2), color, -1)
        cv2.putText(
            canvas,
            caption,
            (det.x1 + 4, top_y - 4),
            cv2.FONT_HERSHEY_SIMPLEX,
            0.55,
            (0, 0, 0),
            2,
            cv2.LINE_AA,
        )

    # Panel HUD semi-transparan di pojok kiri atas
    overlay = canvas.copy()
    cv2.rectangle(overlay, (8, 8), (min(w - 8, 520), 98), (18, 18, 18), -1)
    cv2.addWeighted(overlay, 0.65, canvas, 0.35, 0.0, canvas)

    raw_luma = meta.get("raw_luma", 0.0)
    enh_luma = meta.get("enhanced_luma", 0.0)
    is_low_light = raw_luma < 105.0
    luma_tag = "LOW-LIGHT" if is_low_light else "NORMAL"
    enh_tag = "ON" if enhance_enabled else "OFF"

    line1 = f"TFLite ({backend_name}) | FPS: {fps:.1f} | Total: {meta.get('total_ms', 0.0):.1f} ms"
    line2 = f"Luma: {raw_luma:.1f} -> {enh_luma:.1f} [{luma_tag}] | Enhance: {enh_tag}"
    line3 = f"Deteksi: {len(detections)} | Conf>={conf_thresh:.2f} | Keys: [E] Enhance [S] Save [+/-] Conf [Q] Quit"

    cv2.putText(canvas, line1, (16, 32), cv2.FONT_HERSHEY_SIMPLEX, 0.55, (80, 255, 140), 2, cv2.LINE_AA)
    cv2.putText(
        canvas,
        line2,
        (16, 58),
        cv2.FONT_HERSHEY_SIMPLEX,
        0.52,
        (0, 215, 255) if is_low_light else (230, 230, 230),
        1,
        cv2.LINE_AA,
    )
    cv2.putText(canvas, line3, (16, 84), cv2.FONT_HERSHEY_SIMPLEX, 0.48, (210, 210, 210), 1, cv2.LINE_AA)
    return canvas


def run_image_or_folder_test(
    detector: TFLiteYoloDetector,
    source_path: Path,
    args: argparse.Namespace,
) -> None:
    """Menguji 1 gambar atau seluruh folder gambar (misal foto ruang gelap / meja kosong)."""
    if source_path.is_file():
        img_paths = [source_path]
    else:
        img_paths = sorted(
            p for p in source_path.rglob("*") if p.is_file() and p.suffix.lower() in IMAGE_EXTENSIONS
        )

    if not img_paths:
        raise FileNotFoundError(f"Tidak ada file gambar ditemukan di: {source_path}")

    save_dir = Path(args.save_dir)
    save_dir.mkdir(parents=True, exist_ok=True)

    fp_frames = 0
    mie_fp_frames = 0
    total_ms_list: list[float] = []

    for img_path in img_paths:
        frame = cv2.imread(str(img_path))
        if frame is None:
            continue
        if args.simulate_dark_gamma and args.simulate_dark_gamma > 0.0:
            frame = apply_gamma(frame, gamma=args.simulate_dark_gamma)

        dets, meta = detector.predict(
            frame,
            conf_thresh=args.conf,
            iou_thresh=args.iou,
            cross_class_iou=args.cross_class_iou,
            min_box_area=args.min_box_area,
            max_box_area=args.max_box_area,
            use_low_light_enhance=not args.no_enhance,
        )
        total_ms = meta["total_ms"]
        total_ms_list.append(total_ms)
        fps = 1000.0 / max(total_ms, 1e-3)

        if dets:
            fp_frames += 1
            if any(d.label == "mie_instan" for d in dets):
                mie_fp_frames += 1

        det_summary = ", ".join(f"{d.label}:{d.confidence:.2f}" for d in dets) if dets else "(kosong)"
        print(
            f"[TEST] {img_path.name} | Luma {meta['raw_luma']:.1f}->{meta['enhanced_luma']:.1f} | "
            f"{total_ms:.1f}ms | {det_summary}"
        )

        vis = draw_detections_overlay(
            frame,
            dets,
            meta,
            fps=fps,
            conf_thresh=args.conf,
            backend_name=detector.backend_name,
            enhance_enabled=not args.no_enhance,
        )
        cv2.imwrite(str(save_dir / f"pred_{img_path.stem}.jpg"), vis)

        if not args.no_show:
            cv2.imshow("PantryKos TFLite Verification", vis)
            key = cv2.waitKey(0) & 0xFF
            if key in (ord("q"), 27):
                break

    if not args.no_show:
        cv2.destroyAllWindows()

    avg_ms = float(np.mean(total_ms_list)) if total_ms_list else 0.0
    print("\n=== Ringkasan Uji Gambar TFLite ===")
    print(f"Total Gambar Uji : {len(total_ms_list)}")
    print(f"Rata-rata Latensi: {avg_ms:.1f} ms ({(1000.0 / max(avg_ms, 1e-3)):.1f} FPS)")
    if args.expect_empty and total_ms_list:
        fp_rate = (fp_frames / len(total_ms_list)) * 100.0
        mie_fp_rate = (mie_fp_frames / len(total_ms_list)) * 100.0
        print(f"False Positive (Empty Table): {fp_frames}/{len(total_ms_list)} ({fp_rate:.1f}%)")
        print(f"False Positive 'mie_instan' : {mie_fp_frames}/{len(total_ms_list)} ({mie_fp_rate:.1f}%)")
    print(f"Hasil visualisasi disimpan ke: {save_dir}")


def run_webcam_loop(
    detector: TFLiteYoloDetector,
    cam_index: int,
    args: argparse.Namespace,
) -> None:
    """Menjalankan pengujian real-time model TFLite via webcam laptop."""
    cap = cv2.VideoCapture(cam_index)
    if not cap.isOpened():
        raise RuntimeError(f"Gagal membuka kamera webcam indeks {cam_index}.")

    save_dir = Path(args.save_dir)
    save_dir.mkdir(parents=True, exist_ok=True)

    enhance_enabled = not args.no_enhance
    conf_thresh = float(args.conf)
    ema_fps = 0.0
    snapshot_idx = 0

    print("[INFO] Webcam aktif. Tekan 'e' toggle enhancement, 's' simpan snapshot, '+/-' ubah conf, 'q' keluar.")
    try:
        while True:
            t_frame_start = time.perf_counter()
            ok, frame = cap.read()
            if not ok or frame is None:
                break

            if args.simulate_dark_gamma and args.simulate_dark_gamma > 0.0:
                frame = apply_gamma(frame, gamma=args.simulate_dark_gamma)

            dets, meta = detector.predict(
                frame,
                conf_thresh=conf_thresh,
                iou_thresh=args.iou,
                cross_class_iou=args.cross_class_iou,
                min_box_area=args.min_box_area,
                max_box_area=args.max_box_area,
                use_low_light_enhance=enhance_enabled,
            )

            dt = max(time.perf_counter() - t_frame_start, 1e-4)
            inst_fps = 1.0 / dt
            ema_fps = inst_fps if ema_fps == 0.0 else (0.85 * ema_fps + 0.15 * inst_fps)

            vis = draw_detections_overlay(
                frame,
                dets,
                meta,
                fps=ema_fps,
                conf_thresh=conf_thresh,
                backend_name=detector.backend_name,
                enhance_enabled=enhance_enabled,
            )

            if not args.no_show:
                cv2.imshow("PantryKos TFLite Real-Time Test", vis)
                key = cv2.waitKey(1) & 0xFF
                if key in (ord("q"), 27):
                    break
                if key == ord("e"):
                    enhance_enabled = not enhance_enabled
                    print(f"[INFO] Low-light enhancement: {'ON' if enhance_enabled else 'OFF'}")
                elif key == ord("s"):
                    snapshot_idx += 1
                    out_file = save_dir / f"webcam_snap_{snapshot_idx:03d}.jpg"
                    cv2.imwrite(str(out_file), vis)
                    print(f"[INFO] Snapshot disimpan: {out_file}")
                elif key in (ord("+"), ord("=")):
                    conf_thresh = min(0.95, conf_thresh + 0.05)
                elif key in (ord("-"), ord("_")):
                    conf_thresh = max(0.05, conf_thresh - 0.05)
            else:
                break
    finally:
        cap.release()
        cv2.destroyAllWindows()


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Uji Real-Time Model TFLite (../assets/ml/best.tflite) via Webcam atau Folder Uji"
    )
    parser.add_argument(
        "--model",
        type=str,
        default=str(DEFAULT_MODEL_PATH),
        help="Path file model .tflite (default: ../assets/ml/best.tflite).",
    )
    parser.add_argument(
        "--labels",
        type=str,
        default=str(DEFAULT_LABELS_PATH),
        help="Path file labels.txt (default: ../assets/ml/labels.txt).",
    )
    parser.add_argument(
        "--source",
        type=str,
        default="0",
        help="Indeks webcam (misal '0'), path file gambar, atau path folder gambar uji.",
    )
    parser.add_argument(
        "--backend",
        choices=["auto", "litert", "tflite_runtime", "tf", "ultralytics"],
        default="auto",
        help="Runtime TFLite yang digunakan (default: auto).",
    )
    parser.add_argument("--conf", type=float, default=0.35, help="Confidence threshold (default: 0.35).")
    parser.add_argument("--iou", type=float, default=0.45, help="IoU threshold Class-Aware NMS (default: 0.45).")
    parser.add_argument(
        "--cross-class-iou",
        type=float,
        default=0.85,
        help="IoU threshold supresi kotak duplikat lintas kelas (default: 0.85).",
    )
    parser.add_argument(
        "--min-box-area",
        type=float,
        default=0.002,
        help="Luas box minimum rasio area frame (default: 0.002).",
    )
    parser.add_argument(
        "--max-box-area",
        type=float,
        default=0.90,
        help="Luas box maksimum rasio area frame untuk memfilter false positive full-frame (default: 0.90).",
    )
    parser.add_argument(
        "--no-enhance",
        action="store_true",
        help="Nonaktifkan preprocessing enhance_low_light() saat inferensi.",
    )
    parser.add_argument(
        "--simulate-dark-gamma",
        type=float,
        default=0.0,
        help="Simulasikan kamera redup dengan gamma > 1.0 (misal 2.4) pada input uji.",
    )
    parser.add_argument(
        "--expect-empty",
        action="store_true",
        help="Mode evaluasi folder meja kosong untuk menghitung persentase false positive.",
    )
    parser.add_argument(
        "--save-dir",
        type=str,
        default=str(DEFAULT_SAVE_DIR),
        help="Folder penyimpanan hasil gambar/snapshot verifikasi.",
    )
    parser.add_argument(
        "--no-show",
        action="store_true",
        help="Mode headless tanpa membuka jendela OpenCV GUI.",
    )
    args = parser.parse_args()

    labels = load_labels(Path(args.labels), DEFAULT_DATA_YAML)
    detector = TFLiteYoloDetector(
        model_path=Path(args.model),
        labels=labels,
        backend=args.backend,
    )

    if args.source.isdigit():
        run_webcam_loop(detector, cam_index=int(args.source), args=args)
    else:
        src_path = Path(args.source)
        if not src_path.exists():
            raise FileNotFoundError(f"Sumber uji tidak ditemukan: {src_path}")
        run_image_or_folder_test(detector, src_path, args)


if __name__ == "__main__":
    main()
