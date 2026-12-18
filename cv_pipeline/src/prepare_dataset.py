"""Modul persiapan multi-dataset (Kaggle + lokal): Auto-BBox presisi, audit anti-false positive, hard negative, low-light augmentation, dan balancing ketat."""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass
import hashlib
import json
import math
import os
from pathlib import Path
import random
import re
import shutil
import sys
import xml.etree.ElementTree as ET

# Arahkan cache kagglehub ke drive D (cv_pipeline/datasets/kaggle_cache) sebelum import kagglehub
_DEFAULT_KAGGLE_CACHE = (Path(__file__).resolve().parent.parent / "datasets" / "kaggle_cache").resolve()
os.environ.setdefault("KAGGLEHUB_CACHE", str(_DEFAULT_KAGGLE_CACHE))

import cv2
import kagglehub
import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
from tqdm import tqdm
import yaml

SRC_DIR = Path(__file__).resolve().parent
BASE_DIR = SRC_DIR.parent
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

from preprocessing import adjust_yolo_bboxes, apply_gamma, preprocess_image

IMAGE_EXTENSIONS = {".jpg", ".jpeg", ".png", ".bmp", ".webp"}
WRAPPER_FOLDER_NAMES = {
    "train",
    "val",
    "valid",
    "validation",
    "test",
    "images",
    "image",
    "dataset",
    "data",
    "raw",
}


@dataclass
class SampleRecord:
    """Representasi seragam satu sampel citra beserta bounding box dan metadata audit."""

    dataset_name: str
    img_path: Path
    boxes: list[tuple[str, float, float, float, float]]
    is_classification: bool = False
    is_background: bool = False
    auto_bbox_method: str = "gt"
    auto_bbox_quality_ok: bool = True
    aug_copy_idx: int = 0


def normalize_class_key(name: str) -> str:
    """Menormalisasi nama kelas: case-insensitive, hapus spasi berlebih, seragamkan pemisah ke underscore."""
    cleaned = re.sub(r"\s+", " ", name.strip().lower())
    cleaned = re.sub(r"[\s\-_]+", "_", cleaned)
    return cleaned.strip("_")


def load_datasets_config(config_path: Path) -> dict:
    """Membaca file konfigurasi terpusat datasets_config.yaml."""
    if not config_path.exists():
        raise FileNotFoundError(f"File konfigurasi tidak ditemukan: {config_path}")
    config = yaml.safe_load(config_path.read_text(encoding="utf-8")) or {}
    if "datasets" not in config or not isinstance(config["datasets"], list):
        raise ValueError(f"Format 'datasets' pada {config_path} tidak valid.")
    return config


def download_kaggle_dataset(slug: str, local_dir: str | None = None) -> Path | None:
    """Mengunduh dataset dari Kaggle via kagglehub atau memakai folder lokal jika disetel."""
    if local_dir:
        local_path = Path(local_dir)
        if not local_path.is_absolute():
            local_path = (BASE_DIR / local_path).resolve()
        if local_path.exists() and any(local_path.iterdir()):
            print(f"[INFO] Menggunakan folder lokal: {local_path}")
            return local_path

    if not slug or slug.startswith("[") or slug.endswith("]"):
        print(f"[WARN] Slug Kaggle masih placeholder ({slug}), dataset ini dilewati.")
        return None

    print(f"[INFO] Cache Kaggle aktif di: {os.environ.get('KAGGLEHUB_CACHE', '')}")
    print(f"[INFO] Mengunduh dataset Kaggle: {slug} ...")
    downloaded = Path(kagglehub.dataset_download(slug))
    print(f"[INFO] Dataset {slug} siap di cache: {downloaded}")
    return downloaded


def resolve_local_dataset_dir(ds_cfg: dict) -> Path | None:
    """Memuat direktori dataset lokal untuk format lokal tanpa memanggil Kaggle."""
    raw_local = ds_cfg.get("local_dir") or ds_cfg.get("path") or ""
    ds_name = ds_cfg.get("name", "local_dataset")
    if not str(raw_local).strip():
        print(f"[INFO] '{ds_name}' memiliki 'local_dir' kosong, dilewati.")
        return None

    local_path = Path(str(raw_local))
    if not local_path.is_absolute():
        local_path = (BASE_DIR / local_path).resolve()

    if not local_path.exists():
        print(f"[INFO] Folder lokal '{local_path}' belum ada, dilewati.")
        return None

    has_images = any(
        p.is_file() and p.suffix.lower() in IMAGE_EXTENSIONS for p in local_path.rglob("*")
    )
    if not has_images:
        print(f"[INFO] Folder lokal '{local_path}' belum berisi file foto, dilewati.")
        return None

    print(f"[INFO] Memuat dataset lokal ({ds_name}) dari: {local_path}")
    return local_path


def _build_normalized_mapping(raw_mapping: dict | None) -> dict[str, str]:
    """Menyusun kamus mapping nama kelas sumber (ternormalisasi) ke nama kelas target standar."""
    if not raw_mapping:
        return {}
    return {
        normalize_class_key(str(k)): normalize_class_key(str(v))
        for k, v in raw_mapping.items()
        if str(k).strip() and str(v).strip()
    }


def _map_class_name(raw_name: str, mapping: dict[str, str]) -> str | None:
    """Memetakan nama kelas asli ke nama kelas target; mengembalikan None jika tidak termasuk mapping."""
    norm = normalize_class_key(raw_name)
    if not norm:
        return None
    if mapping:
        return mapping.get(norm)
    return norm


def _count_instances_per_class(samples: list[SampleRecord]) -> Counter[str]:
    """Menghitung total instance bounding box per kelas pada daftar SampleRecord."""
    counts: Counter[str] = Counter()
    for rec in samples:
        if rec.is_background:
            continue
        for cls_name, *_ in rec.boxes:
            counts[cls_name] += 1
    return counts


def _cap_samples_by_instances(
    samples: list[SampleRecord],
    max_instances_per_class: int,
    seed: int,
) -> list[SampleRecord]:
    """Membatasi jumlah instance maksimum per kelas agar dataset multi-objek tidak mendominasi."""
    if max_instances_per_class <= 0:
        return samples

    rng = random.Random(seed)
    shuffled = list(samples)
    rng.shuffle(shuffled)

    kept: list[SampleRecord] = []
    inst_counts: Counter[str] = Counter()

    for rec in shuffled:
        if rec.is_background or not rec.boxes:
            continue
        cls_in_rec = Counter(b[0] for b in rec.boxes)
        # Terima record jika kelas utamanya belum melebihi batas (atau masih di bawah setengah kuota)
        can_add = all(inst_counts[c] + n <= max_instances_per_class for c, n in cls_in_rec.items())
        if not can_add:
            # Tetap izinkan jika ada kelas langka dalam multi-object frame yang masih < 50% kuota
            has_underrepresented = any(inst_counts[c] < max_instances_per_class * 0.5 for c in cls_in_rec)
            if not has_underrepresented:
                continue

        kept.append(rec)
        for c, n in cls_in_rec.items():
            inst_counts[c] += n

    return kept


def _discover_yolo_source_classes(source_dir: Path, ds_cfg: dict) -> list[str]:
    """Mencari urutan nama kelas asli dari source_classes, data.yaml/.yml, atau classes.txt di subfolder."""
    if isinstance(ds_cfg.get("source_classes"), list) and ds_cfg["source_classes"]:
        return [str(c).strip() for c in ds_cfg["source_classes"]]

    yaml_candidates = sorted(
        list(source_dir.rglob("*.yaml")) + list(source_dir.rglob("*.yml"))
    )
    for yaml_file in yaml_candidates:
        try:
            data = yaml.safe_load(yaml_file.read_text(encoding="utf-8", errors="ignore")) or {}
        except Exception:
            continue
        if not isinstance(data, dict):
            continue
        names = data.get("names")
        if isinstance(names, list) and names:
            return [str(n).strip() for n in names]
        if isinstance(names, dict) and names:
            return [str(v).strip() for _, v in sorted(names.items(), key=lambda kv: int(kv[0]))]

    class_file_names = {"classes.txt", "obj.names", "labels.txt"}
    for txt_path in sorted(source_dir.rglob("*")):
        if txt_path.is_file() and txt_path.name.lower() in class_file_names:
            lines = [
                ln.strip()
                for ln in txt_path.read_text(encoding="utf-8", errors="ignore").splitlines()
                if ln.strip()
            ]
            if lines:
                return lines

    return []


def _find_yolo_label_for_image(
    img_path: Path,
    label_by_stem: dict[str, list[Path]],
) -> Path | None:
    """Mencocokkan file gambar dengan anotasi .txt YOLO meski berada di subfolder bertingkat."""
    direct_txt = img_path.with_suffix(".txt")
    if direct_txt.exists():
        return direct_txt

    parts = list(img_path.parts)
    for idx in range(len(parts) - 1, -1, -1):
        if parts[idx].lower() in {"images", "image"}:
            candidate = Path(*parts[:idx], "labels", *parts[idx + 1 :]).with_suffix(".txt")
            if candidate.exists():
                return candidate

    sibling_label = img_path.parent.parent / "labels" / f"{img_path.stem}.txt"
    if sibling_label.exists():
        return sibling_label

    candidates = label_by_stem.get(img_path.stem, [])
    if len(candidates) == 1:
        return candidates[0]
    if candidates:
        parent_hint = img_path.parent.parent.name.lower()
        for cand in candidates:
            if parent_hint in {p.lower() for p in cand.parts}:
                return cand
        return candidates[0]
    return None


def _parse_yolo_line(parts: list[str]) -> tuple[int, float, float, float, float] | None:
    """Mem-parse satu baris label YOLO baik format deteksi (5 kolom) maupun poligon segmentasi."""
    if len(parts) < 5:
        return None
    try:
        cls_id = int(float(parts[0]))
        coords = [float(v) for v in parts[1:]]
    except ValueError:
        return None

    if cls_id < 0:
        return None

    if len(parts) == 5:
        xc, yc, w, h = coords
        if 0.0 <= xc <= 1.0 and 0.0 <= yc <= 1.0 and 0.0 < w <= 1.0 and 0.0 < h <= 1.0:
            return cls_id, xc, yc, w, h
        return None

    if len(coords) >= 6 and len(coords) % 2 == 0:
        xs = np.clip(coords[0::2], 0.0, 1.0)
        ys = np.clip(coords[1::2], 0.0, 1.0)
        min_x, max_x = float(np.min(xs)), float(np.max(xs))
        min_y, max_y = float(np.min(ys)), float(np.max(ys))
        w = max_x - min_x
        h = max_y - min_y
        if w > 0.0 and h > 0.0:
            xc = (min_x + max_x) / 2.0
            yc = (min_y + max_y) / 2.0
            return cls_id, xc, yc, w, h

    return None


def _box_iou(
    b1: tuple[float, float, float, float],
    b2: tuple[float, float, float, float],
) -> float:
    """Menghitung IoU antara dua bounding box YOLO ternormalisasi (xc, yc, w, h)."""
    x1_min, x1_max = b1[0] - b1[2] / 2.0, b1[0] + b1[2] / 2.0
    y1_min, y1_max = b1[1] - b1[3] / 2.0, b1[1] + b1[3] / 2.0
    x2_min, x2_max = b2[0] - b2[2] / 2.0, b2[0] + b2[2] / 2.0
    y2_min, y2_max = b2[1] - b2[3] / 2.0, b2[1] + b2[3] / 2.0

    inter_w = max(0.0, min(x1_max, x2_max) - max(x1_min, x2_min))
    inter_h = max(0.0, min(y1_max, y2_max) - max(y1_min, y2_min))
    inter_area = inter_w * inter_h
    if inter_area <= 0.0:
        return 0.0

    union_area = (b1[2] * b1[3]) + (b2[2] * b2[3]) - inter_area
    return inter_area / union_area if union_area > 0.0 else 0.0


def _deduplicate_boxes(
    boxes: list[tuple[float, float, float, float]],
    iou_thresh: float = 0.85,
) -> list[tuple[float, float, float, float]]:
    """Menghilangkan duplikasi bounding box yang bertumpuk hampir identik pada satu objek."""
    unique: list[tuple[float, float, float, float]] = []
    for box in boxes:
        if all(_box_iou(box, kept) < iou_thresh for kept in unique):
            unique.append(box)
    return unique


def _resolve_filename_class(
    stem: str,
    source_classes: list[str],
    mapping: dict[str, str],
) -> str | None:
    """Mengekstrak nama kelas asli dari awalan nama file (misal 'Carrot_05000' -> 'carrot')."""
    base = stem.split(".rf.")[0]
    cleaned = re.sub(r"([_\-\s]+\d+)+$", "", base)
    norm_prefix = normalize_class_key(cleaned)
    if not norm_prefix:
        return None

    direct = _map_class_name(norm_prefix, mapping)
    if direct:
        return direct

    for src_cls in sorted(source_classes, key=len, reverse=True):
        norm_src = normalize_class_key(src_cls)
        if norm_src and norm_prefix.startswith(norm_src):
            return _map_class_name(norm_src, mapping)
    return None


def collect_yolo_samples(
    source_dir: Path,
    ds_cfg: dict,
    max_per_class: int,
    seed: int,
) -> list[SampleRecord]:
    """Mode YOLO / local_yolo: baca .txt (bbox atau poligon), validasi, dan remap ke kelas target."""
    ds_name = ds_cfg.get("name", source_dir.name)
    mapping = _build_normalized_mapping(ds_cfg.get("class_mapping"))
    source_classes = _discover_yolo_source_classes(source_dir, ds_cfg)
    filter_by_filename = bool(ds_cfg.get("filter_by_filename_class", False))

    label_by_stem: dict[str, list[Path]] = defaultdict(list)
    skip_txt_names = {"classes.txt", "obj.names", "labels.txt", "readme.txt"}
    for txt_path in source_dir.rglob("*.txt"):
        if txt_path.name.lower() in skip_txt_names:
            continue
        label_by_stem[txt_path.stem].append(txt_path)

    all_images = sorted(
        p for p in source_dir.rglob("*") if p.is_file() and p.suffix.lower() in IMAGE_EXTENSIONS
    )
    collected: list[SampleRecord] = []

    for img_path in tqdm(all_images, desc=f"[{ds_name}] Parse YOLO"):
        lbl_path = _find_yolo_label_for_image(img_path, label_by_stem)
        if not lbl_path or not lbl_path.exists():
            continue

        parsed_boxes: list[tuple[int, float, float, float, float]] = []
        for raw_line in lbl_path.read_text(encoding="utf-8", errors="ignore").splitlines():
            parts = raw_line.strip().split()
            parsed = _parse_yolo_line(parts)
            if parsed is not None:
                parsed_boxes.append(parsed)

        if not parsed_boxes:
            continue

        distinct_ids = {b[0] for b in parsed_boxes}
        has_multi_class_dup = len(distinct_ids) >= 3 and any(
            _box_iou(parsed_boxes[0][1:], b[1:]) > 0.90 for b in parsed_boxes[1:]
        )

        mapped_boxes: list[tuple[str, float, float, float, float]] = []
        if filter_by_filename or has_multi_class_dup:
            true_target = _resolve_filename_class(img_path.stem, source_classes, mapping)
            if not true_target:
                continue
            unique_coords = _deduplicate_boxes([b[1:] for b in parsed_boxes], iou_thresh=0.85)
            mapped_boxes = [(true_target, *coords) for coords in unique_coords]
        else:
            for orig_id, xc, yc, w, h in parsed_boxes:
                orig_name = source_classes[orig_id] if orig_id < len(source_classes) else f"class_{orig_id}"
                target_name = _map_class_name(orig_name, mapping)
                if target_name:
                    mapped_boxes.append((target_name, xc, yc, w, h))

        if mapped_boxes:
            collected.append(
                SampleRecord(
                    dataset_name=ds_name,
                    img_path=img_path,
                    boxes=mapped_boxes,
                    is_classification=False,
                    auto_bbox_method="gt",
                )
            )

    return _cap_samples_by_instances(collected, max_instances_per_class=max_per_class, seed=seed)


def collect_voc_xml_samples(
    source_dir: Path,
    ds_cfg: dict,
    max_per_class: int,
    seed: int,
) -> list[SampleRecord]:
    """Mode Pascal VOC XML: parsing elemen <object>/<bndbox> menjadi format normalisasi YOLO."""
    ds_name = ds_cfg.get("name", source_dir.name)
    mapping = _build_normalized_mapping(ds_cfg.get("class_mapping"))

    image_by_stem: dict[str, Path] = {}
    for p in source_dir.rglob("*"):
        if p.is_file() and p.suffix.lower() in IMAGE_EXTENSIONS:
            image_by_stem[p.stem] = p

    xml_files = sorted(source_dir.rglob("*.xml"))
    collected: list[SampleRecord] = []

    for xml_path in tqdm(xml_files, desc=f"[{ds_name}] Parse VOC XML"):
        try:
            root = ET.parse(xml_path).getroot()
        except ET.ParseError:
            continue

        img_path: Path | None = None
        filename_tag = (root.findtext("filename") or "").strip()
        if filename_tag:
            direct_candidate = xml_path.parent / filename_tag
            if direct_candidate.exists():
                img_path = direct_candidate
            else:
                img_path = image_by_stem.get(Path(filename_tag).stem)
        if img_path is None:
            img_path = image_by_stem.get(xml_path.stem)
        if img_path is None or not img_path.exists():
            continue

        size_node = root.find("size")
        img_w = float(size_node.findtext("width", default="0")) if size_node is not None else 0.0
        img_h = float(size_node.findtext("height", default="0")) if size_node is not None else 0.0
        if img_w <= 0 or img_h <= 0:
            img = cv2.imread(str(img_path))
            if img is None:
                continue
            img_h, img_w = map(float, img.shape[:2])

        mapped_boxes: list[tuple[str, float, float, float, float]] = []
        for obj in root.findall("object"):
            raw_name = (obj.findtext("name") or "").strip()
            target_name = _map_class_name(raw_name, mapping)
            if not target_name:
                continue

            bndbox = obj.find("bndbox")
            if bndbox is None:
                continue

            xmin = float(bndbox.findtext("xmin", default="0"))
            ymin = float(bndbox.findtext("ymin", default="0"))
            xmax = float(bndbox.findtext("xmax", default="0"))
            ymax = float(bndbox.findtext("ymax", default="0"))

            xc = float(np.clip(((xmin + xmax) / 2.0) / img_w, 0.0, 1.0))
            yc = float(np.clip(((ymin + ymax) / 2.0) / img_h, 0.0, 1.0))
            w = float(np.clip((xmax - xmin) / img_w, 0.0, 1.0))
            h = float(np.clip((ymax - ymin) / img_h, 0.0, 1.0))

            if w > 0.0 and h > 0.0:
                mapped_boxes.append((target_name, xc, yc, w, h))

        if mapped_boxes:
            collected.append(
                SampleRecord(
                    dataset_name=ds_name,
                    img_path=img_path,
                    boxes=mapped_boxes,
                    is_classification=False,
                    auto_bbox_method="gt",
                )
            )

    return _cap_samples_by_instances(collected, max_instances_per_class=max_per_class, seed=seed)


def _auto_canny(channel: np.ndarray, sigma: float = 0.33) -> np.ndarray:
    """Menghitung deteksi tepi Canny adaptif berbasis median intensitas citra."""
    med = float(np.median(channel))
    lower = int(max(12, (1.0 - sigma) * med))
    upper = int(min(255, max(lower + 25, (1.0 + sigma) * med)))
    return cv2.Canny(channel, lower, upper)


def _select_best_foreground_contour(
    contours: list[np.ndarray],
    img_w: int,
    img_h: int,
    min_area_ratio: float,
    max_area_ratio: float,
) -> tuple[np.ndarray | None, tuple[float, float, float, float] | None]:
    """Memilih kontur objek paling representatif sambil menolak artefak penuh-frame."""
    img_area = float(img_w * img_h)
    best_score = -1.0
    best_contour = None
    best_box = None

    for cnt in contours:
        cnt_area_ratio = cv2.contourArea(cnt) / img_area
        if cnt_area_ratio < min_area_ratio * 0.4:
            continue

        x, y, bw, bh = cv2.boundingRect(cnt)
        box_area_ratio = (bw * bh) / img_area
        if not (min_area_ratio <= box_area_ratio <= max_area_ratio):
            continue

        # Penalti kontur yang menempel di keempat tepi gambar (biasanya bingkai latar)
        touches_edges = (
            (x <= 2)
            + (y <= 2)
            + (x + bw >= img_w - 2)
            + (y + bh >= img_h - 2)
        )
        if touches_edges == 4 and box_area_ratio > 0.80:
            continue

        xc = (x + bw / 2.0) / img_w
        yc = (y + bh / 2.0) / img_h
        center_dist = math.hypot(xc - 0.5, yc - 0.5)
        centrality = max(0.15, 1.0 - center_dist)
        edge_penalty = 0.55 if touches_edges >= 3 else 1.0
        solidity = min(1.0, cnt_area_ratio / max(box_area_ratio, 1e-6))
        score = box_area_ratio * centrality * edge_penalty * (0.4 + 0.6 * solidity)

        if score > best_score:
            best_score = score
            best_contour = cnt
            # Beri margin ketat 2% agar tepi kemasan/sayur tidak terpotong
            pad_x = bw * 0.02
            pad_y = bh * 0.02
            x1 = max(0.0, x - pad_x)
            y1 = max(0.0, y - pad_y)
            x2 = min(float(img_w), x + bw + pad_x)
            y2 = min(float(img_h), y + bh + pad_y)
            best_box = (
                float(np.clip(((x1 + x2) / 2.0) / img_w, 0.0, 1.0)),
                float(np.clip(((y1 + y2) / 2.0) / img_h, 0.0, 1.0)),
                float(np.clip((x2 - x1) / img_w, 0.0, 1.0)),
                float(np.clip((y2 - y1) / img_h, 0.0, 1.0)),
            )

    return best_contour, best_box


def _run_grabcut_foreground(
    image: np.ndarray,
    inset_ratio: float = 0.08,
    iters: int = 3,
    min_area_ratio: float = 0.04,
    max_area_ratio: float = 0.88,
) -> tuple[np.ndarray, np.ndarray | None, tuple[float, float, float, float] | None]:
    """Segmentasi GrabCut pada citra downscaled agar cepat namun akurat memisahkan objek dari latar."""
    orig_h, orig_w = image.shape[:2]
    max_side = 320.0
    scale = min(1.0, max_side / max(orig_w, orig_h))
    sw = max(48, int(round(orig_w * scale)))
    sh = max(48, int(round(orig_h * scale)))
    small = cv2.resize(image, (sw, sh), interpolation=cv2.INTER_AREA) if scale < 1.0 else image.copy()

    rx = max(2, int(round(sw * inset_ratio)))
    ry = max(2, int(round(sh * inset_ratio)))
    rw = max(12, sw - 2 * rx)
    rh = max(12, sh - 2 * ry)

    mask = np.zeros((sh, sw), np.uint8)
    bgd_model = np.zeros((1, 65), np.float64)
    fgd_model = np.zeros((1, 65), np.float64)

    try:
        cv2.grabCut(small, mask, (rx, ry, rw, rh), bgd_model, fgd_model, iters, cv2.GC_INIT_WITH_RECT)
    except cv2.error:
        empty_mask = np.zeros((orig_h, orig_w), np.uint8)
        return empty_mask, None, None

    fg_small = np.where((mask == cv2.GC_FGD) | (mask == cv2.GC_PR_FGD), 255, 0).astype(np.uint8)
    kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (5, 5))
    fg_small = cv2.morphologyEx(fg_small, cv2.MORPH_OPEN, kernel)
    fg_small = cv2.morphologyEx(fg_small, cv2.MORPH_CLOSE, kernel)

    fg_mask = (
        cv2.resize(fg_small, (orig_w, orig_h), interpolation=cv2.INTER_NEAREST)
        if scale < 1.0
        else fg_small
    )
    contours, _ = cv2.findContours(fg_mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    best_cnt, best_box = _select_best_foreground_contour(
        contours,
        orig_w,
        orig_h,
        min_area_ratio=min_area_ratio,
        max_area_ratio=max_area_ratio,
    )
    return fg_mask, best_cnt, best_box


def auto_bbox_opencv(
    image: np.ndarray,
    min_area_ratio: float = 0.04,
    max_area_ratio: float = 0.88,
) -> tuple[tuple[float, float, float, float], dict[str, object]]:
    """Auto-BBox presisi: CLAHE LAB -> Bilateral Filter -> Multi-channel Canny + Morph Closing -> GrabCut fallback."""
    orig_h, orig_w = image.shape[:2]
    work_scale = min(1.0, 480.0 / max(1, orig_w, orig_h))
    if work_scale < 1.0:
        img_w = max(32, int(round(orig_w * work_scale)))
        img_h = max(32, int(round(orig_h * work_scale)))
        work_img = cv2.resize(image, (img_w, img_h), interpolation=cv2.INTER_AREA)
    else:
        img_w, img_h = orig_w, orig_h
        work_img = image

    # 1. CLAHE pada channel L ruang warna LAB agar kontras objek vs latar meningkat
    lab = cv2.cvtColor(work_img, cv2.COLOR_BGR2LAB)
    l_ch, a_ch, b_ch = cv2.split(lab)
    clahe = cv2.createCLAHE(clipLimit=2.0, tileGridSize=(8, 8))
    l_clahe = clahe.apply(l_ch)
    clahe_bgr = cv2.cvtColor(cv2.merge((l_clahe, a_ch, b_ch)), cv2.COLOR_LAB2BGR)

    # 2. Bilateral Filter untuk meredam tekstur meja/latar tanpa memudarkan tepi objek
    bilateral = cv2.bilateralFilter(clahe_bgr, d=7, sigmaColor=50.0, sigmaSpace=50.0)
    b_lab = cv2.cvtColor(bilateral, cv2.COLOR_BGR2LAB)
    bl_l, bl_a, bl_b = cv2.split(b_lab)

    # 3. Multi-channel Auto-Canny + Morphological Closing untuk menyambungkan batas objek
    edges = cv2.bitwise_or(_auto_canny(bl_l), cv2.bitwise_or(_auto_canny(bl_a), _auto_canny(bl_b)))

    k_size = max(5, int(round(min(img_w, img_h) * 0.025)) | 1)
    k_size = min(k_size, 17)
    close_kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (k_size, k_size))
    open_kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (3, 3))

    closed_edges = cv2.morphologyEx(edges, cv2.MORPH_CLOSE, close_kernel, iterations=2)
    fg_fill = np.zeros_like(closed_edges)
    ext_contours, _ = cv2.findContours(closed_edges, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    if ext_contours:
        cv2.drawContours(fg_fill, ext_contours, -1, 255, thickness=cv2.FILLED)
    fg_fill = cv2.morphologyEx(fg_fill, cv2.MORPH_OPEN, open_kernel)

    final_contours, _ = cv2.findContours(fg_fill, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    best_contour, best_box = _select_best_foreground_contour(
        final_contours,
        img_w,
        img_h,
        min_area_ratio=min_area_ratio,
        max_area_ratio=max_area_ratio,
    )

    method = "canny_morph"
    fg_mask = fg_fill
    quality_ok = best_box is not None

    # 4. GrabCut fallback jika Canny+Morphology gagal atau kotak terlalu besar/kecil
    if not quality_ok:
        gc_mask, gc_cnt, gc_box = _run_grabcut_foreground(
            bilateral,
            inset_ratio=0.08,
            iters=3,
            min_area_ratio=min_area_ratio,
            max_area_ratio=max_area_ratio,
        )
        if gc_box is not None:
            best_contour = gc_cnt
            best_box = gc_box
            fg_mask = gc_mask
            method = "grabcut"
            quality_ok = True
        else:
            method = "failed"
            quality_ok = False
            best_box = (0.5, 0.5, 0.96, 0.96)

    if best_contour is not None and work_scale < 1.0:
        best_contour = np.round(best_contour.astype(np.float32) / work_scale).astype(np.int32)

    debug_stages = {
        "clahe_bilateral": bilateral,
        "canny_morph": closed_edges,
        "fg_mask": fg_mask,
        "contour": best_contour,
        "method": method,
        "quality_ok": quality_ok,
        "used_fallback": method != "canny_morph",
    }
    return best_box, debug_stages


def _save_auto_bbox_process_visual(
    image: np.ndarray,
    target_class: str,
    bbox_norm: tuple[float, float, float, float],
    debug_stages: dict[str, object],
    out_path: Path,
) -> None:
    """Menyimpan visualisasi 5-tahap segmentasi Auto-BBox OpenCV untuk dokumentasi laporan."""
    img_h, img_w = image.shape[:2]
    xc, yc, w, h = bbox_norm
    x1 = max(0, int((xc - w / 2.0) * img_w))
    y1 = max(0, int((yc - h / 2.0) * img_h))
    x2 = min(img_w - 1, int((xc + w / 2.0) * img_w))
    y2 = min(img_h - 1, int((yc + h / 2.0) * img_h))

    overlay = image.copy()
    contour = debug_stages["contour"]
    if contour is not None:
        cv2.drawContours(overlay, [contour], -1, (255, 200, 0), 2)
    box_color = (46, 204, 113) if debug_stages["quality_ok"] else (0, 0, 255)
    cv2.rectangle(overlay, (x1, y1), (x2, y2), box_color, 3)

    area_pct = (w * h) * 100.0
    status_tag = f"{str(debug_stages['method']).upper()} ({area_pct:.1f}%)"
    cv2.putText(
        overlay,
        f"{target_class}: {status_tag}",
        (x1, max(22, y1 - 8)),
        cv2.FONT_HERSHEY_SIMPLEX,
        0.58,
        box_color,
        2,
        cv2.LINE_AA,
    )

    fig, axes = plt.subplots(1, 5, figsize=(20, 4.2))
    axes[0].imshow(cv2.cvtColor(image, cv2.COLOR_BGR2RGB))
    axes[0].set_title("1. Citra Asli", fontweight="bold", fontsize=10)
    axes[1].imshow(cv2.cvtColor(debug_stages["clahe_bilateral"], cv2.COLOR_BGR2RGB))
    axes[1].set_title("2. CLAHE + Bilateral", fontweight="bold", fontsize=10)
    axes[2].imshow(debug_stages["canny_morph"], cmap="gray")
    axes[2].set_title("3. Canny + Morph Closing", fontweight="bold", fontsize=10)
    axes[3].imshow(debug_stages["fg_mask"], cmap="gray")
    axes[3].set_title("4. Foreground Mask", fontweight="bold", fontsize=10)
    axes[4].imshow(cv2.cvtColor(overlay, cv2.COLOR_BGR2RGB))
    axes[4].set_title("5. Tight BBox Overlay", fontweight="bold", fontsize=10)

    for ax in axes:
        ax.axis("off")

    fig.suptitle(
        f"Proses Segmentasi Auto-BBox Presisi — Kelas: {target_class} ({status_tag})",
        fontsize=12,
        fontweight="bold",
    )
    fig.tight_layout()
    fig.savefig(out_path, dpi=180, bbox_inches="tight")
    plt.close(fig)


def collect_classification_folder_samples(
    source_dir: Path,
    ds_cfg: dict,
    max_per_class: int,
    seed: int,
    viz_out_dir: Path,
    saved_viz_count: int,
    max_viz_examples: int = 3,
) -> tuple[list[SampleRecord], int]:
    """Mode Folder Klasifikasi: ambil label dari nama folder dan buat bounding box presisi via OpenCV."""
    ds_name = ds_cfg.get("name", source_dir.name)
    mapping = _build_normalized_mapping(ds_cfg.get("class_mapping"))

    grouped_paths: dict[str, list[Path]] = defaultdict(list)
    for img_path in sorted(source_dir.rglob("*")):
        if not img_path.is_file() or img_path.suffix.lower() not in IMAGE_EXTENSIONS:
            continue

        raw_folder_class = None
        for parent in img_path.parents:
            if parent == source_dir:
                break
            if parent.name.lower() not in WRAPPER_FOLDER_NAMES:
                raw_folder_class = parent.name
                break
        if not raw_folder_class:
            continue

        target_name = _map_class_name(raw_folder_class, mapping)
        if target_name:
            grouped_paths[target_name].append(img_path)

    rng = random.Random(seed)
    selected_pairs: list[tuple[str, Path]] = []
    for target_name in sorted(grouped_paths):
        paths = list(grouped_paths[target_name])
        rng.shuffle(paths)
        if max_per_class > 0:
            # Ambil sedikit buffer (+25%) agar setelah audit full-frame tetap mencukupi
            paths = paths[: int(math.ceil(max_per_class * 1.25))]
        selected_pairs.extend((target_name, p) for p in paths)

    viz_out_dir.mkdir(parents=True, exist_ok=True)
    priority_viz_classes = {"mie_instan", "telur", "bawang_putih", "bawang_merah", "saus_sambal"}
    viz_classes_seen: set[str] = set()
    collected: list[SampleRecord] = []

    for target_name, img_path in tqdm(selected_pairs, desc=f"[{ds_name}] Auto-BBox Presisi"):
        img = cv2.imread(str(img_path))
        if img is None:
            continue

        bbox_norm, debug_stages = auto_bbox_opencv(img)
        collected.append(
            SampleRecord(
                dataset_name=ds_name,
                img_path=img_path,
                boxes=[(target_name, *bbox_norm)],
                is_classification=True,
                auto_bbox_method=str(debug_stages["method"]),
                auto_bbox_quality_ok=bool(debug_stages["quality_ok"]),
            )
        )

        should_save_viz = (
            saved_viz_count < max_viz_examples
            and bool(debug_stages["quality_ok"])
            and target_name not in viz_classes_seen
            and (target_name in priority_viz_classes or len(grouped_paths) <= 3 or saved_viz_count == 0)
        )
        if should_save_viz:
            saved_viz_count += 1
            viz_classes_seen.add(target_name)
            viz_path = viz_out_dir / f"auto_bbox_process_{saved_viz_count}.png"
            _save_auto_bbox_process_visual(img, target_name, bbox_norm, debug_stages, viz_path)

    return collected, saved_viz_count


def validate_and_audit_annotations(
    samples: list[SampleRecord],
    max_box_area: float = 0.92,
    min_box_area: float = 0.002,
    min_box_side: float = 0.015,
    min_class_keep: int = 8,
) -> tuple[list[SampleRecord], dict[str, object]]:
    """Mengaudit anotasi dan membuang bounding box penuh-frame (>92% area) atau cacat pemicu false positive."""
    method_counts: Counter[str] = Counter()
    filtered_by_class: Counter[str] = Counter()
    refined_by_class: Counter[str] = Counter()

    valid_per_class: Counter[str] = Counter()
    tentative_kept: list[SampleRecord] = []
    rejected_cls_records: list[SampleRecord] = []

    total_boxes_raw = 0
    total_boxes_dropped_full = 0
    total_boxes_dropped_tiny = 0

    for rec in samples:
        if rec.is_background:
            tentative_kept.append(rec)
            continue

        if rec.is_classification:
            method_counts[rec.auto_bbox_method] += 1

        clean_boxes: list[tuple[str, float, float, float, float]] = []
        for cls_name, xc, yc, w, h in rec.boxes:
            total_boxes_raw += 1
            vals = (xc, yc, w, h)
            if not all(math.isfinite(v) for v in vals):
                total_boxes_dropped_tiny += 1
                filtered_by_class[cls_name] += 1
                continue

            area = w * h
            if area < min_box_area or w < min_box_side or h < min_box_side:
                total_boxes_dropped_tiny += 1
                filtered_by_class[cls_name] += 1
                continue

            if area > max_box_area or (rec.is_classification and not rec.auto_bbox_quality_ok):
                total_boxes_dropped_full += 1
                filtered_by_class[cls_name] += 1
                continue

            clean_boxes.append((cls_name, xc, yc, w, h))

        if clean_boxes:
            for cls_name, *_ in clean_boxes:
                valid_per_class[cls_name] += 1
            tentative_kept.append(
                SampleRecord(
                    dataset_name=rec.dataset_name,
                    img_path=rec.img_path,
                    boxes=clean_boxes,
                    is_classification=rec.is_classification,
                    is_background=False,
                    auto_bbox_method=rec.auto_bbox_method,
                    auto_bbox_quality_ok=True,
                )
            )
        elif rec.is_classification and rec.boxes:
            rejected_cls_records.append(rec)

    # Safeguard untuk kelas sangat langka (< min_class_keep): coba GrabCut tengah yang lebih ketat
    for rec in rejected_cls_records:
        cls_name = rec.boxes[0][0]
        if valid_per_class[cls_name] >= min_class_keep:
            continue

        img = cv2.imread(str(rec.img_path))
        if img is None:
            continue
        _, _, tight_box = _run_grabcut_foreground(
            img,
            inset_ratio=0.12,
            iters=4,
            min_area_ratio=0.04,
            max_area_ratio=0.86,
        )
        if tight_box is None:
            if valid_per_class[cls_name] == 0:
                tight_box = (0.5, 0.5, 0.78, 0.78)
            else:
                continue

        valid_per_class[cls_name] += 1
        refined_by_class[cls_name] += 1
        tentative_kept.append(
            SampleRecord(
                dataset_name=rec.dataset_name,
                img_path=rec.img_path,
                boxes=[(cls_name, *tight_box)],
                is_classification=True,
                auto_bbox_method="grabcut_rescue",
                auto_bbox_quality_ok=True,
            )
        )

    audit_stats = {
        "max_box_area_threshold": max_box_area,
        "total_boxes_raw": total_boxes_raw,
        "total_boxes_dropped_full_frame": total_boxes_dropped_full,
        "total_boxes_dropped_degenerate": total_boxes_dropped_tiny,
        "auto_bbox_methods": dict(method_counts),
        "filtered_per_class": dict(filtered_by_class),
        "rescued_per_class": dict(refined_by_class),
        "records_before_audit": len(samples),
        "records_after_audit": len(tentative_kept),
    }

    print("\n=== Audit Anotasi & Anti Full-Frame Bias ===")
    print(
        f"  Total bbox raw            : {total_boxes_raw}\n"
        f"  Dibuang (area > {max_box_area:.0%} / gagal): {total_boxes_dropped_full}\n"
        f"  Dibuang (terlalu kecil)   : {total_boxes_dropped_tiny}\n"
        f"  Metode Auto-BBox          : {dict(method_counts)}\n"
        f"  Sampel lolos audit        : {len(tentative_kept)} / {len(samples)}"
    )
    return tentative_kept, audit_stats


def stratified_split_samples(
    all_samples: list[SampleRecord],
    split_ratio: dict[str, float],
    seed: int,
) -> dict[str, list[SampleRecord]]:
    """Membagi dataset gabungan menjadi train/val/test secara terstratifikasi per kelas (zero leakage)."""
    r_train = float(split_ratio.get("train", 0.70))
    r_val = float(split_ratio.get("val", 0.20))

    by_primary_class: dict[str, list[SampleRecord]] = defaultdict(list)
    for rec in all_samples:
        if rec.boxes:
            by_primary_class[rec.boxes[0][0]].append(rec)

    rng = random.Random(seed)
    splits: dict[str, list[SampleRecord]] = {"train": [], "val": [], "test": []}

    for cls_name in sorted(by_primary_class):
        items = list(by_primary_class[cls_name])
        rng.shuffle(items)
        total = len(items)
        n_train = int(total * r_train)
        n_val = int(total * r_val)

        if total >= 3 and n_train == 0:
            n_train = 1
        if total >= 3 and n_val == 0:
            n_val = 1
        if n_train + n_val >= total and total >= 3:
            n_train = max(1, total - 2)
            n_val = 1

        splits["train"].extend(items[:n_train])
        splits["val"].extend(items[n_train : n_train + n_val])
        splits["test"].extend(items[n_train + n_val :])

    for split_name in splits:
        rng.shuffle(splits[split_name])
    return splits


def balance_train_split_instances(
    train_records: list[SampleRecord],
    target_instances: int,
    max_oversample_factor: int,
    seed: int,
) -> tuple[list[SampleRecord], list[str]]:
    """Menyeimbangkan jumlah instance kelas di split train secara ketat via oversampling terkontrol."""
    if target_instances <= 0:
        return list(train_records), []

    rng = random.Random(seed)
    by_class: dict[str, list[SampleRecord]] = defaultdict(list)
    for rec in train_records:
        if rec.boxes and not rec.is_background:
            by_class[rec.boxes[0][0]].append(rec)

    balanced = list(train_records)
    inst_counts = _count_instances_per_class(balanced)
    low_source_warnings: list[str] = []

    for cls_name in sorted(by_class):
        cls_recs = by_class[cls_name]
        raw_img_count = len(cls_recs)
        if raw_img_count < 20:
            low_source_warnings.append(f"{cls_name} ({raw_img_count} citra train)")

        current_inst = inst_counts[cls_name]
        if current_inst >= target_instances or raw_img_count == 0:
            continue

        avg_boxes_per_img = max(1.0, sum(sum(1 for b in r.boxes if b[0] == cls_name) for r in cls_recs) / raw_img_count)
        needed_inst = target_instances - current_inst
        needed_copies = int(math.ceil(needed_inst / avg_boxes_per_img))
        max_extra = raw_img_count * max(0, max_oversample_factor - 1)
        copies_to_add = min(needed_copies, max_extra)

        for copy_i in range(copies_to_add):
            src_rec = cls_recs[copy_i % raw_img_count]
            if copy_i % raw_img_count == 0:
                rng.shuffle(cls_recs)
            balanced.append(
                SampleRecord(
                    dataset_name=src_rec.dataset_name,
                    img_path=src_rec.img_path,
                    boxes=list(src_rec.boxes),
                    is_classification=src_rec.is_classification,
                    is_background=False,
                    auto_bbox_method=src_rec.auto_bbox_method,
                    auto_bbox_quality_ok=src_rec.auto_bbox_quality_ok,
                    aug_copy_idx=copy_i + 1,
                )
            )

    rng.shuffle(balanced)
    return balanced, low_source_warnings


def augment_oversampled_record(
    image: np.ndarray,
    yolo_boxes: list[tuple[int, float, float, float, float]],
    rng: np.random.Generator,
) -> tuple[np.ndarray, list[tuple[int, float, float, float, float]]]:
    """Augmentasi ringan bbox-aman pada salinan oversampling agar tidak menjadi duplikat identik."""
    out = image.copy()
    boxes = list(yolo_boxes)

    # 1. Random horizontal flip
    if rng.random() < 0.5:
        out = cv2.flip(out, 1)
        boxes = [(c, 1.0 - xc, yc, w, h) for c, xc, yc, w, h in boxes]

    # 2. Random scale-out dengan padding warna median tepi (simulasi jarak kamera bervariasi)
    scale = float(rng.uniform(0.80, 0.98))
    h, w = out.shape[:2]
    nw = max(16, int(round(w * scale)))
    nh = max(16, int(round(h * scale)))
    resized = cv2.resize(out, (nw, nh), interpolation=cv2.INTER_AREA)

    pad_x_total = w - nw
    pad_y_total = h - nh
    pad_left = int(rng.integers(0, max(1, pad_x_total + 1)))
    pad_top = int(rng.integers(0, max(1, pad_y_total + 1)))
    pad_right = pad_x_total - pad_left
    pad_bottom = pad_y_total - pad_top

    border_color = tuple(int(v) for v in np.median(out.reshape(-1, 3), axis=0))
    out = cv2.copyMakeBorder(
        resized,
        pad_top,
        pad_bottom,
        pad_left,
        pad_right,
        borderType=cv2.BORDER_CONSTANT,
        value=border_color,
    )

    new_boxes: list[tuple[int, float, float, float, float]] = []
    for c, xc, yc, bw, bh in boxes:
        n_xc = float(np.clip((xc * nw + pad_left) / w, 0.0, 1.0))
        n_yc = float(np.clip((yc * nh + pad_top) / h, 0.0, 1.0))
        n_bw = float(np.clip((bw * nw) / w, 0.0, 1.0))
        n_bh = float(np.clip((bh * nh) / h, 0.0, 1.0))
        if n_bw > 0.01 and n_bh > 0.01:
            new_boxes.append((c, n_xc, n_yc, n_bw, n_bh))

    # 3. Mild brightness & saturation jitter
    hsv = cv2.cvtColor(out, cv2.COLOR_BGR2HSV).astype(np.float32)
    hsv[:, :, 1] = np.clip(hsv[:, :, 1] * rng.uniform(0.88, 1.12), 0.0, 255.0)
    hsv[:, :, 2] = np.clip(hsv[:, :, 2] * rng.uniform(0.88, 1.12), 0.0, 255.0)
    out = cv2.cvtColor(hsv.astype(np.uint8), cv2.COLOR_HSV2BGR)

    return out, new_boxes


def synthesize_low_light_image(
    image: np.ndarray,
    rng: np.random.Generator,
) -> tuple[np.ndarray, dict[str, float]]:
    """Mensimulasikan kondisi kamera HP di ruangan redup (Gamma Darkening + Cast Shadow + ISO Noise + Motion Blur)."""
    h, w = image.shape[:2]

    # 1. Random Gamma Darkening (gamma in [1.8, 3.2])
    gamma = float(rng.uniform(1.8, 3.2))
    dark = apply_gamma(image, gamma=gamma).astype(np.float32)

    # 2. Pergeseran suhu warna lampu ruangan ringan (kuning hangat atau redup dingin)
    if rng.random() < 0.7:
        tint = np.array(
            [rng.uniform(0.85, 1.05), rng.uniform(0.92, 1.04), rng.uniform(0.96, 1.15)],
            dtype=np.float32,
        )
        dark *= tint.reshape(1, 1, 3)

    # 3. Random Cast Shadow (poligon semi-transparan dengan tepi halus)
    shadow_alpha = float(rng.uniform(0.35, 0.70))
    n_verts = int(rng.integers(3, 6))
    cx = float(rng.uniform(0.15, 0.85)) * w
    cy = float(rng.uniform(0.15, 0.85)) * h
    rad_x = float(rng.uniform(0.28, 0.65)) * w
    rad_y = float(rng.uniform(0.28, 0.65)) * h
    angles = np.sort(rng.uniform(0.0, 2.0 * np.pi, size=n_verts))
    pts = np.stack(
        [
            np.clip(cx + rad_x * np.cos(angles) * rng.uniform(0.7, 1.2, size=n_verts), 0, w - 1),
            np.clip(cy + rad_y * np.sin(angles) * rng.uniform(0.7, 1.2, size=n_verts), 0, h - 1),
        ],
        axis=1,
    ).astype(np.int32)

    shadow_mask = np.ones((h, w), dtype=np.float32)
    cv2.fillPoly(shadow_mask, [pts], shadow_alpha)
    blur_k = int(rng.choice([31, 41, 51, 61]))
    shadow_mask = cv2.GaussianBlur(shadow_mask, (blur_k, blur_k), 0)
    dark *= shadow_mask[:, :, None]

    # 4. Gaussian Sensor Noise (ISO tinggi saat gelap)
    noise_sigma = float(rng.uniform(6.0, 18.0))
    noise = rng.normal(0.0, noise_sigma, size=dark.shape).astype(np.float32)
    dark = np.clip(dark + noise, 0.0, 255.0).astype(np.uint8)

    # 5. Sedikit Motion Blur (probabilitas 50%)
    motion_k = 0
    if rng.random() < 0.50:
        motion_k = int(rng.choice([3, 5]))
        kernel = np.zeros((motion_k, motion_k), dtype=np.float32)
        kernel[motion_k // 2, :] = 1.0
        angle = float(rng.uniform(0.0, 180.0))
        rot_mat = cv2.getRotationMatrix2D((motion_k / 2.0 - 0.5, motion_k / 2.0 - 0.5), angle, 1.0)
        kernel = cv2.warpAffine(kernel, rot_mat, (motion_k, motion_k))
        s = float(kernel.sum())
        if s > 1e-6:
            kernel /= s
            dark = cv2.filter2D(dark, -1, kernel)

    return dark, {"gamma": gamma, "shadow_alpha": shadow_alpha, "noise_sigma": noise_sigma, "motion_k": float(motion_k)}


def generate_synthetic_background(
    width: int = 640,
    height: int = 640,
    rng: np.random.Generator | None = None,
) -> np.ndarray:
    """Menghasilkan citra hard negative / latar belakang kosong realistis (meja, keramik, gelap, bokeh, kain)."""
    if rng is None:
        rng = np.random.default_rng()

    style = int(rng.integers(0, 5))
    yy, xx = np.mgrid[0:height, 0:width].astype(np.float32)
    xn = xx / max(1, width - 1)
    yn = yy / max(1, height - 1)

    if style == 0:
        # Tekstur meja kayu / laminasi matte dengan gradasi pencahayaan
        base_bgr = np.array([rng.uniform(45, 110), rng.uniform(75, 145), rng.uniform(100, 185)], dtype=np.float32)
        grain_freq = rng.uniform(14.0, 40.0)
        grain = np.sin(yn * grain_freq + rng.normal(0.0, 0.25, size=(height, width))) * rng.uniform(6.0, 16.0)
        grad = (0.78 + 0.35 * (xn * rng.uniform(0.3, 1.0) + yn * rng.uniform(0.0, 0.6))).astype(np.float32)
        img = np.clip(base_bgr.reshape(1, 1, 3) * grad[:, :, None] + grain[:, :, None], 0.0, 255.0).astype(np.uint8)
        img = cv2.GaussianBlur(img, (7, 7), 0)
    elif style == 1:
        # Permukaan meja keramik / dapur dengan garis nat halus
        base_val = rng.uniform(130, 220)
        base_bgr = np.array([base_val + rng.uniform(-10, 10), base_val + rng.uniform(-8, 8), base_val + rng.uniform(-10, 10)], dtype=np.float32)
        img = np.tile(base_bgr.reshape(1, 1, 3), (height, width, 1))
        step = int(rng.integers(90, 180))
        img[::step, :, :] *= 0.82
        img[:, ::step, :] *= 0.82
        shade = 0.80 + 0.25 * (1.0 - xn * 0.5 - yn * 0.5)
        img = np.clip(img * shade[:, :, None], 0.0, 255.0).astype(np.uint8)
        img = cv2.GaussianBlur(img, (5, 5), 0)
    elif style == 2:
        # Bokeh / background ruangan buram (out-of-focus)
        low_res = rng.uniform(25, 210, size=(12, 12, 3)).astype(np.float32)
        img = cv2.resize(low_res, (width, height), interpolation=cv2.INTER_CUBIC)
        img = cv2.GaussianBlur(np.clip(img, 0, 255).astype(np.uint8), (35, 35), 0)
    elif style == 3:
        # Permukaan gelap low-light + vignet + bayangan kuat + ISO noise
        base_bgr = np.array([rng.uniform(20, 65), rng.uniform(25, 75), rng.uniform(30, 85)], dtype=np.float32)
        vignette = 1.0 - 0.55 * (((xn - 0.5) ** 2 + (yn - 0.5) ** 2) * 2.0)
        img = np.clip(base_bgr.reshape(1, 1, 3) * np.clip(vignette, 0.25, 1.0)[:, :, None], 0.0, 255.0).astype(np.uint8)
        img, _ = synthesize_low_light_image(img, rng)
    else:
        # Kain / dinding / warna kulit netral dengan bayangan lembut (anti false positive tangan/meja)
        base_bgr = np.array([rng.uniform(70, 145), rng.uniform(95, 175), rng.uniform(125, 205)], dtype=np.float32)
        diag = 0.75 + 0.35 * (0.6 * xn + 0.4 * yn)
        img = np.clip(base_bgr.reshape(1, 1, 3) * diag[:, :, None], 0.0, 255.0).astype(np.uint8)
        img = cv2.GaussianBlur(img, (15, 15), 0)

    # Tambahkan noise sensor ringan pada semua varian agar tekstur tidak terlalu halus buatan
    sensor_noise = rng.normal(0.0, rng.uniform(2.5, 7.5), size=img.shape).astype(np.float32)
    return np.clip(img.astype(np.float32) + sensor_noise, 0.0, 255.0).astype(np.uint8)


def _discover_background_images(backgrounds_dir: Path | None) -> list[Path]:
    """Mencari foto background kosong dari folder raw/backgrounds atau datasets/backgrounds."""
    candidates: list[Path] = []
    search_dirs: list[Path] = []
    if backgrounds_dir is not None:
        search_dirs.append(backgrounds_dir)
    for default_rel in (Path("datasets/raw/backgrounds"), Path("datasets/backgrounds")):
        p = (BASE_DIR / default_rel).resolve()
        if p not in search_dirs:
            search_dirs.append(p)

    for root in search_dirs:
        if root.exists():
            for p in sorted(root.rglob("*")):
                if p.is_file() and p.suffix.lower() in IMAGE_EXTENSIONS:
                    candidates.append(p)
            if candidates:
                break
    return candidates


def _build_safe_stem(
    dataset_name: str,
    orig_stem: str,
    idx: int,
    copy_suffix: str = "",
) -> str:
    """Membuat nama file pendek + hash deterministik agar aman dari batas Windows MAX_PATH (260 karakter)."""
    ds_part = re.sub(r"[^a-zA-Z0-9_-]+", "_", dataset_name).strip("_")[:16] or "ds"
    orig_part = re.sub(r"[^a-zA-Z0-9_-]+", "_", orig_stem).strip("_")[:28] or "img"
    short_hash = hashlib.md5(f"{dataset_name}/{orig_stem}".encode("utf-8")).hexdigest()[:8]
    return f"{ds_part}_{orig_part}_{short_hash}_{idx:05d}{copy_suffix}"


def write_merged_yolo_dataset(
    splits: dict[str, list[SampleRecord]],
    class_to_id: dict[str, int],
    merged_dir: Path,
    apply_preprocess: bool = False,
    target_size: int = 640,
    low_light_copies: int = 1,
    bg_ratio: float = 0.125,
    backgrounds_dir: Path | None = None,
    seed: int = 42,
) -> tuple[dict[str, Counter[int]], dict[str, dict[str, int]]]:
    """Menulis dataset YOLO tergabung + low-light augmentation (train) + hard negative backgrounds (train & val)."""
    if merged_dir.exists():
        shutil.rmtree(merged_dir)

    rng = np.random.default_rng(seed)
    real_bg_paths = _discover_background_images(backgrounds_dir)
    if real_bg_paths:
        perm = rng.permutation(len(real_bg_paths))
        real_bg_paths = [real_bg_paths[i] for i in perm]
        n_bg_train_pool = int(round(len(real_bg_paths) * 0.78))
        real_bg_split = {
            "train": real_bg_paths[:n_bg_train_pool],
            "val": real_bg_paths[n_bg_train_pool:],
        }
        print(f"[INFO] Ditemukan {len(real_bg_paths)} foto background asli (train={len(real_bg_split['train'])}, val={len(real_bg_split['val'])}).")
    else:
        real_bg_split = {"train": [], "val": []}
        print("[INFO] Folder datasets/raw/backgrounds/ kosong/belum ada -> memakai generator background sintetis.")

    split_instance_counts: dict[str, Counter[int]] = {s: Counter() for s in splits}
    split_summary_counts: dict[str, dict[str, int]] = {}
    low_light_preview_pairs: list[tuple[np.ndarray, np.ndarray, str]] = []
    hard_negative_previews: list[tuple[np.ndarray, str]] = []

    for split_name, records in splits.items():
        img_out_dir = merged_dir / "images" / split_name
        lbl_out_dir = merged_dir / "labels" / split_name
        img_out_dir.mkdir(parents=True, exist_ok=True)
        lbl_out_dir.mkdir(parents=True, exist_ok=True)

        positive_written = 0
        for idx, rec in enumerate(tqdm(records, desc=f"Menulis split {split_name}")):
            img = cv2.imread(str(rec.img_path))
            if img is None:
                continue

            yolo_boxes = [
                (class_to_id[cls_name], xc, yc, w, h)
                for cls_name, xc, yc, w, h in rec.boxes
                if cls_name in class_to_id
            ]
            if not yolo_boxes:
                continue

            if split_name == "train" and rec.aug_copy_idx > 0:
                img, yolo_boxes = augment_oversampled_record(img, yolo_boxes, rng)
                if not yolo_boxes:
                    continue

            copy_suffix = f"_bal{rec.aug_copy_idx:03d}" if rec.aug_copy_idx > 0 else ""
            stem = _build_safe_stem(rec.dataset_name, rec.img_path.stem, idx, copy_suffix=copy_suffix)
            ext = ".jpg"

            if apply_preprocess:
                orig_h, orig_w = img.shape[:2]
                out_img, scale, pad = preprocess_image(img, target_size=target_size, return_meta=True)
                out_boxes = adjust_yolo_bboxes(yolo_boxes, orig_w, orig_h, target_size, scale, pad)
            else:
                out_img = img
                out_boxes = yolo_boxes

            if not out_boxes:
                continue

            dst_img = img_out_dir / f"{stem}{ext}"
            dst_lbl = lbl_out_dir / f"{stem}.txt"
            if not cv2.imwrite(str(dst_img), out_img):
                continue
            label_lines = [f"{c} {xc:.6f} {yc:.6f} {w:.6f} {h:.6f}" for c, xc, yc, w, h in out_boxes]
            dst_lbl.write_text("\n".join(label_lines) + "\n", encoding="utf-8")
            positive_written += 1

            for b in out_boxes:
                split_instance_counts[split_name][b[0]] += 1

            # Offline Low-Light Synthetic Augmentation KHUSUS split train
            if split_name == "train" and low_light_copies > 0:
                for ll_idx in range(low_light_copies):
                    dark_raw, _ = synthesize_low_light_image(img, rng)
                    if apply_preprocess:
                        orig_h, orig_w = dark_raw.shape[:2]
                        dark_out, scale, pad = preprocess_image(dark_raw, target_size=target_size, return_meta=True)
                        dark_boxes = adjust_yolo_bboxes(yolo_boxes, orig_w, orig_h, target_size, scale, pad)
                    else:
                        dark_out = dark_raw
                        dark_boxes = out_boxes

                    if not dark_boxes:
                        continue

                    ll_stem = f"{stem}_lowlight{ll_idx + 1}"
                    if not cv2.imwrite(str(img_out_dir / f"{ll_stem}{ext}"), dark_out):
                        continue
                    ll_lines = [f"{c} {xc:.6f} {yc:.6f} {w:.6f} {h:.6f}" for c, xc, yc, w, h in dark_boxes]
                    (lbl_out_dir / f"{ll_stem}.txt").write_text("\n".join(ll_lines) + "\n", encoding="utf-8")
                    positive_written += 1

                    for b in dark_boxes:
                        split_instance_counts[split_name][b[0]] += 1

                    if len(low_light_preview_pairs) < 4 and rec.aug_copy_idx == 0:
                        low_light_preview_pairs.append((img, dark_raw, rec.boxes[0][0]))

        # Injeksi 10-15% Hard Negative / Background Samples ke train & val
        bg_written = 0
        if split_name in {"train", "val"} and bg_ratio > 0.0 and positive_written > 0:
            n_bg = max(1, int(round(positive_written * bg_ratio / max(1e-6, 1.0 - bg_ratio))))
            real_pool = real_bg_split.get(split_name, [])

            for bg_i in range(n_bg):
                bg_src_tag = "synth"
                if bg_i < len(real_pool):
                    bg_img = cv2.imread(str(real_pool[bg_i]))
                    bg_src_tag = "real"
                    if bg_img is None:
                        bg_img = generate_synthetic_background(target_size, target_size, rng=rng)
                        bg_src_tag = "synth"
                else:
                    bg_img = generate_synthetic_background(target_size, target_size, rng=rng)

                if apply_preprocess:
                    bg_img = preprocess_image(bg_img, target_size=target_size, return_meta=False)

                bg_stem = f"hard_negative_{split_name}_{bg_src_tag}_{bg_i:05d}"
                cv2.imwrite(str(img_out_dir / f"{bg_stem}.jpg"), bg_img)
                (lbl_out_dir / f"{bg_stem}.txt").write_text("", encoding="utf-8")
                bg_written += 1

                if split_name == "train" and len(hard_negative_previews) < 6:
                    hard_negative_previews.append((bg_img, f"BG ({bg_src_tag}) #{bg_i + 1}"))

        total_split_imgs = positive_written + bg_written
        split_summary_counts[split_name] = {
            "positive_images": positive_written,
            "background_images": bg_written,
            "total_images": total_split_imgs,
            "total_instances": sum(split_instance_counts[split_name].values()),
        }

    # Simpan preview visual low-light & hard negative untuk laporan
    viz_out_dir = BASE_DIR / "outputs" / "dataset_viz"
    viz_out_dir.mkdir(parents=True, exist_ok=True)
    if low_light_preview_pairs:
        _save_low_light_aug_visual(low_light_preview_pairs, viz_out_dir / "low_light_augmentation_samples.png")
    if hard_negative_previews:
        _save_hard_negative_visual(hard_negative_previews, viz_out_dir / "hard_negative_samples.png")

    return split_instance_counts, split_summary_counts


def _save_low_light_aug_visual(
    pairs: list[tuple[np.ndarray, np.ndarray, str]],
    out_path: Path,
) -> None:
    """Menyimpan perbandingan citra normal vs hasil augmentasi sintetis low-light."""
    n = len(pairs)
    fig, axes = plt.subplots(n, 2, figsize=(10, 3.6 * n))
    if n == 1:
        axes = np.array([axes])
    for row_idx, (orig_img, dark_img, cls_name) in enumerate(pairs):
        axes[row_idx, 0].imshow(cv2.cvtColor(orig_img, cv2.COLOR_BGR2RGB))
        axes[row_idx, 0].set_title(f"Original ({cls_name})", fontweight="bold", fontsize=10)
        axes[row_idx, 0].axis("off")

        axes[row_idx, 1].imshow(cv2.cvtColor(dark_img, cv2.COLOR_BGR2RGB))
        axes[row_idx, 1].set_title(f"Low-Light Aug ({cls_name})", fontweight="bold", fontsize=10)
        axes[row_idx, 1].axis("off")

    fig.suptitle("Contoh Offline Low-Light Augmentation (Split Train)", fontsize=12, fontweight="bold")
    fig.tight_layout()
    fig.savefig(out_path, dpi=180, bbox_inches="tight")
    plt.close(fig)


def _save_hard_negative_visual(
    previews: list[tuple[np.ndarray, str]],
    out_path: Path,
) -> None:
    """Menyimpan grid contoh hard negative / background samples (label kosong)."""
    fig, axes = plt.subplots(2, 3, figsize=(13, 8))
    for idx, ax in enumerate(axes.ravel()):
        if idx >= len(previews):
            ax.axis("off")
            continue
        img, title = previews[idx]
        ax.imshow(cv2.cvtColor(img, cv2.COLOR_BGR2RGB))
        ax.set_title(title, fontsize=10, fontweight="bold")
        ax.axis("off")

    fig.suptitle("Contoh Hard Negative / Background Samples (Label .txt Kosong)", fontsize=12, fontweight="bold")
    fig.tight_layout()
    fig.savefig(out_path, dpi=180, bbox_inches="tight")
    plt.close(fig)


def generate_data_yaml(merged_dir: Path, class_names: list[str], yaml_out_path: Path) -> Path:
    """Membuat file cv_pipeline/data.yaml otomatis sesuai standar Ultralytics YOLO."""
    data_config = {
        "path": merged_dir.resolve().as_posix(),
        "train": "images/train",
        "val": "images/val",
        "test": "images/test",
        "nc": len(class_names),
        "names": {idx: name for idx, name in enumerate(class_names)},
    }
    yaml_out_path.write_text(yaml.safe_dump(data_config, sort_keys=False, allow_unicode=True), encoding="utf-8")
    print(f"[INFO] File data.yaml berhasil dibuat di: {yaml_out_path}")
    return yaml_out_path


def save_dataset_visualizations(
    merged_dir: Path,
    class_names: list[str],
    raw_instance_counts: Counter[str],
    split_instance_counts: dict[str, Counter[int]],
    viz_out_dir: Path,
) -> None:
    """Menyimpan grafik distribusi Before-After balancing dan sampel gambar beranotasi untuk laporan."""
    viz_out_dir.mkdir(parents=True, exist_ok=True)

    before_vals = [raw_instance_counts.get(name, 0) for name in class_names]
    train_after_vals = [split_instance_counts["train"].get(idx, 0) for idx in range(len(class_names))]

    fig_width = max(12, len(class_names) * 0.65)
    x = np.arange(len(class_names))
    bar_w = 0.38

    fig_ba, ax_ba = plt.subplots(figsize=(fig_width, 6.0))
    ax_ba.bar(x - bar_w / 2, before_vals, width=bar_w, color="#C44E52", alpha=0.85, label="Before (Raw Instances)")
    ax_ba.bar(x + bar_w / 2, train_after_vals, width=bar_w, color="#4C72B0", alpha=0.90, label="After (Train Balanced + Low-Light)")
    ax_ba.set_xticks(x)
    ax_ba.set_xticklabels(class_names, rotation=40, ha="right", fontsize=9)
    ax_ba.set_ylabel("Jumlah Instance Bounding Box", fontsize=11)
    ax_ba.set_title("Perbandingan Distribusi Instance per Kelas: Sebelum vs Sesudah Balancing", fontsize=13, fontweight="bold")
    ax_ba.legend()
    ax_ba.grid(axis="y", linestyle="--", alpha=0.4)
    fig_ba.tight_layout()
    fig_ba.savefig(viz_out_dir / "class_distribution_before_after.png", dpi=200, bbox_inches="tight")
    plt.close(fig_ba)

    # Grafik distribusi final split train
    fig, ax = plt.subplots(figsize=(fig_width, 5.5))
    colors = plt.cm.tab20(np.linspace(0, 1, max(1, len(class_names))))
    bars = ax.bar(class_names, train_after_vals, color=colors, edgecolor="#333333", linewidth=0.7)
    max_val = max(train_after_vals, default=1)
    for bar, count in zip(bars, train_after_vals):
        ax.text(
            bar.get_x() + bar.get_width() / 2.0,
            bar.get_height() + max_val * 0.015,
            str(count),
            ha="center",
            va="bottom",
            fontsize=8,
            fontweight="bold",
        )
    ax.set_title("Distribusi Jumlah Instance per Kelas (Train Split Setelah Balancing)", fontsize=13, fontweight="bold")
    ax.set_xlabel("Kelas Bahan Makanan", fontsize=11)
    ax.set_ylabel("Jumlah Instance", fontsize=11)
    ax.tick_params(axis="x", rotation=40)
    ax.grid(axis="y", linestyle="--", alpha=0.4)
    fig.tight_layout()
    fig.savefig(viz_out_dir / "class_distribution.png", dpi=200, bbox_inches="tight")
    plt.close(fig)

    # 6 sampel gambar beranotasi dari split train
    train_img_dir = merged_dir / "images" / "train"
    train_lbl_dir = merged_dir / "labels" / "train"
    sample_candidates: list[tuple[Path, list[tuple[int, float, float, float, float]]]] = []
    seen_classes: set[int] = set()

    for img_path in sorted(train_img_dir.glob("*")):
        lbl_path = train_lbl_dir / f"{img_path.stem}.txt"
        if not lbl_path.exists():
            continue
        boxes: list[tuple[int, float, float, float, float]] = []
        for line in lbl_path.read_text(encoding="utf-8", errors="ignore").splitlines():
            parts = line.strip().split()
            if len(parts) == 5:
                boxes.append((int(parts[0]), *(float(v) for v in parts[1:])))
        if not boxes:
            continue

        if boxes[0][0] not in seen_classes:
            seen_classes.add(boxes[0][0])
            sample_candidates.append((img_path, boxes))
        if len(sample_candidates) >= 6:
            break

    if not sample_candidates:
        print("[WARN] Tidak ada sampel gambar train untuk visualisasi anotasi.")
        return

    palette = [
        (46, 204, 113),
        (52, 152, 219),
        (231, 76, 60),
        (241, 196, 15),
        (155, 89, 182),
        (230, 126, 34),
    ]

    fig_samples, axes = plt.subplots(2, 3, figsize=(15, 10))
    for idx, ax in enumerate(axes.ravel()):
        if idx >= len(sample_candidates):
            ax.axis("off")
            continue

        img_path, boxes = sample_candidates[idx]
        img = cv2.imread(str(img_path))
        if img is None:
            ax.axis("off")
            continue

        img_h, img_w = img.shape[:2]
        for cls_id, xc, yc, w, h in boxes:
            x1 = max(0, int((xc - w / 2.0) * img_w))
            y1 = max(0, int((yc - h / 2.0) * img_h))
            x2 = min(img_w - 1, int((xc + w / 2.0) * img_w))
            y2 = min(img_h - 1, int((yc + h / 2.0) * img_h))

            color = palette[cls_id % len(palette)]
            label_text = class_names[cls_id] if cls_id < len(class_names) else f"kelas_{cls_id}"
            cv2.rectangle(img, (x1, y1), (x2, y2), color, 2)
            cv2.putText(
                img,
                label_text,
                (x1, max(18, y1 - 6)),
                cv2.FONT_HERSHEY_SIMPLEX,
                0.6,
                color,
                2,
                cv2.LINE_AA,
            )

        ax.imshow(cv2.cvtColor(img, cv2.COLOR_BGR2RGB))
        ax.set_title(f"Sampel {idx + 1}: {img_path.name}", fontsize=9)
        ax.axis("off")

    fig_samples.suptitle("6 Sampel Dataset Gabungan & Anotasi Tight Bounding Box", fontsize=13, fontweight="bold")
    fig_samples.tight_layout()
    fig_samples.savefig(viz_out_dir / "sample_annotations.png", dpi=200, bbox_inches="tight")
    plt.close(fig_samples)
    print(f"[INFO] Visualisasi dataset berhasil disimpan ke: {viz_out_dir}")


def _print_dataset_collection_summary(ds_name: str, fmt: str, ds_samples: list[SampleRecord]) -> None:
    """Mencetak ringkasan jumlah gambar yang berhasil masuk per dataset dan per kelas."""
    cls_counts: Counter[str] = Counter()
    for rec in ds_samples:
        for cls_name in {b[0] for b in rec.boxes}:
            cls_counts[cls_name] += 1

    print(f"[RINGKASAN] Dataset '{ds_name}' (format: {fmt}) -> {len(ds_samples)} citra, {len(cls_counts)} kelas:")
    if not cls_counts:
        print("  - (0 citra cocok dengan class_mapping)")
        return
    for cls_name, cnt in sorted(cls_counts.items()):
        print(f"  - {cls_name:<18}: {cnt} citra")


def _print_balance_comparison_table(
    class_names: list[str],
    raw_img_counts: Counter[str],
    raw_inst_counts: Counter[str],
    audit_stats: dict[str, object],
    split_instance_counts: dict[str, Counter[int]],
    split_summary_counts: dict[str, dict[str, int]],
    low_source_warnings: list[str],
) -> None:
    """Mencetak tabel lengkap Before vs After balancing, termasuk rasio imbalance & persentase background."""
    filtered_per_cls: dict[str, int] = audit_stats.get("filtered_per_class", {})  # type: ignore[assignment]

    print("\n=== Tabel Statistik Kelas: Sebelum vs Sesudah Audit & Balancing ===")
    header = (
        f"{'ID':>3}  {'Kelas':<18} | {'RawImg':>6} {'RawInst':>7} {'DropFF':>6} | "
        f"{'TrainInst':>9} {'ValInst':>7} {'TestInst':>8}"
    )
    print(header)
    print("-" * len(header))

    before_list: list[int] = []
    after_list: list[int] = []
    for idx, cls_name in enumerate(class_names):
        r_img = raw_img_counts.get(cls_name, 0)
        r_inst = raw_inst_counts.get(cls_name, 0)
        drop_ff = int(filtered_per_cls.get(cls_name, 0))
        tr_inst = split_instance_counts["train"].get(idx, 0)
        va_inst = split_instance_counts["val"].get(idx, 0)
        te_inst = split_instance_counts["test"].get(idx, 0)
        before_list.append(r_inst)
        after_list.append(tr_inst)
        print(
            f"{idx:03d}  {cls_name:<18} | {r_img:6d} {r_inst:7d} {drop_ff:6d} | "
            f"{tr_inst:9d} {va_inst:7d} {te_inst:8d}"
        )

    before_min = max(1, min((v for v in before_list if v > 0), default=1))
    after_min = max(1, min((v for v in after_list if v > 0), default=1))
    before_ratio = max(before_list, default=0) / before_min
    after_ratio = max(after_list, default=0) / after_min

    print("-" * len(header))
    print(f"Imbalance Ratio (Max/Min Instances): Before = {before_ratio:.2f}x  -->  After (Train) = {after_ratio:.2f}x")
    print("\nRingkasan Split & Hard Negative (Background) Injection:")
    for split_name in ("train", "val", "test"):
        st = split_summary_counts.get(split_name, {})
        tot_img = max(1, st.get("total_images", 0))
        bg_img = st.get("background_images", 0)
        bg_pct = (bg_img / tot_img) * 100.0
        print(
            f"  - {split_name:<5}: total={st.get('total_images', 0):5d} citra "
            f"(positif={st.get('positive_images', 0):5d}, background={bg_img:4d} [{bg_pct:.1f}%]), "
            f"instances={st.get('total_instances', 0):5d}"
        )

    if low_source_warnings:
        print("\n[WARN] Kelas berikut memiliki < 20 citra train asli (disarankan tambah foto nyata):")
        for item in low_source_warnings:
            print(f"  - {item}")


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Multi-Dataset Preparation (Auto-BBox Presisi, Audit Anti-FP, Hard Negatives, Low-Light Aug, Balancing)"
    )
    parser.add_argument(
        "--config",
        type=str,
        default=str(BASE_DIR / "datasets_config.yaml"),
        help="Path ke file konfigurasi datasets_config.yaml.",
    )
    parser.add_argument(
        "--preprocess",
        action="store_true",
        help="Terapkan pipeline low-light enhancement + letterbox ke gambar merged.",
    )
    parser.add_argument(
        "--backgrounds-dir",
        type=str,
        default=str(BASE_DIR / "datasets" / "raw" / "backgrounds"),
        help="Folder foto background kosong untuk hard negative samples.",
    )
    parser.add_argument(
        "--bg-ratio",
        type=float,
        default=0.125,
        help="Target proporsi hard negative background di split train & val (default: 0.125 = 12.5%%).",
    )
    parser.add_argument(
        "--low-light-copies",
        type=int,
        default=1,
        help="Jumlah variasi low-light offline per citra positif di split train (default: 1).",
    )
    parser.add_argument(
        "--max-box-area",
        type=float,
        default=0.92,
        help="Batas maksimal luas BBox (rasio area gambar) sebelum dianggap full-frame bias (default: 0.92).",
    )
    parser.add_argument(
        "--target-train-instances",
        type=int,
        default=0,
        help="Target instance per kelas di split train setelah balancing (0 = otomatis dari global_max * r_train).",
    )
    parser.add_argument(
        "--max-oversample-factor",
        type=int,
        default=16,
        help="Batas maksimal pengali oversampling kelas minoritas di train (default: 16).",
    )
    args = parser.parse_args()

    config = load_datasets_config(Path(args.config))
    seed = int(config.get("seed", 42))
    split_ratio = config.get("split_ratio", {"train": 0.70, "val": 0.20, "test": 0.10})
    default_max = int(config.get("default_max_images_per_class", 150))

    out_rel = Path(config.get("output_dir", "datasets/merged"))
    merged_dir = out_rel if out_rel.is_absolute() else (BASE_DIR / out_rel)
    viz_out_dir = BASE_DIR / "outputs" / "dataset_viz"
    data_yaml_path = BASE_DIR / "data.yaml"
    bg_dir = Path(args.backgrounds_dir)
    if not bg_dir.is_absolute():
        bg_dir = (BASE_DIR / bg_dir).resolve()

    all_samples: list[SampleRecord] = []
    per_dataset_totals: dict[str, int] = {}
    saved_auto_bbox_viz = 0

    for ds_cfg in config["datasets"]:
        ds_name = str(ds_cfg.get("name", "-"))
        if not ds_cfg.get("enabled", True):
            print(f"[INFO] Dataset '{ds_name}' nonaktif (enabled: false), dilewati.")
            continue

        fmt = str(ds_cfg.get("format", "yolo")).strip().lower()
        max_per_class = int(ds_cfg.get("max_images_per_class", default_max))

        if fmt in {"local_yolo", "local_classification_folder"}:
            source_dir = resolve_local_dataset_dir(ds_cfg)
        else:
            source_dir = download_kaggle_dataset(ds_cfg.get("slug", ""), ds_cfg.get("local_dir"))

        if source_dir is None:
            continue

        if fmt in {"yolo", "local_yolo"}:
            ds_samples = collect_yolo_samples(source_dir, ds_cfg, max_per_class=max_per_class, seed=seed)
        elif fmt == "voc_xml":
            ds_samples = collect_voc_xml_samples(source_dir, ds_cfg, max_per_class=max_per_class, seed=seed)
        elif fmt in {"classification_folder", "local_classification_folder"}:
            ds_samples, saved_auto_bbox_viz = collect_classification_folder_samples(
                source_dir=source_dir,
                ds_cfg=ds_cfg,
                max_per_class=max_per_class,
                seed=seed,
                viz_out_dir=viz_out_dir,
                saved_viz_count=saved_auto_bbox_viz,
            )
        else:
            raise ValueError(
                f"Format dataset tidak dikenal: '{fmt}' "
                "(harus yolo | voc_xml | classification_folder | local_yolo | local_classification_folder)"
            )

        _print_dataset_collection_summary(ds_name, fmt, ds_samples)
        per_dataset_totals[ds_name] = len(ds_samples)
        all_samples.extend(ds_samples)

    if not all_samples:
        raise RuntimeError(
            "Tidak ada sampel citra yang berhasil dikumpulkan dari dataset aktif. "
            "Periksa slug, local_dir, dan class_mapping pada datasets_config.yaml."
        )

    # Catat distribusi RAW (Before) sebelum audit & balancing
    raw_img_counts: Counter[str] = Counter()
    for rec in all_samples:
        for c in {b[0] for b in rec.boxes}:
            raw_img_counts[c] += 1
    raw_inst_counts = _count_instances_per_class(all_samples)

    # 1. Audit anotasi & eliminasi full-frame bias (>92% area)
    audited_samples, audit_stats = validate_and_audit_annotations(
        all_samples,
        max_box_area=args.max_box_area,
    )

    # 2. Batasi instance per kelas sebelum split
    global_max = int(config.get("global_max_images_per_class", default_max))
    if global_max > 0:
        audited_samples = _cap_samples_by_instances(
            audited_samples,
            max_instances_per_class=global_max,
            seed=seed,
        )

    unique_classes = sorted({box[0] for rec in audited_samples for box in rec.boxes})
    class_to_id = {name: idx for idx, name in enumerate(unique_classes)}

    # 3. Stratified split terlebih dahulu agar val & test bebas data leakage
    splits = stratified_split_samples(audited_samples, split_ratio=split_ratio, seed=seed)

    # 4. Penyeimbangan ketat khusus split train (sebelum low-light copy)
    r_train = float(split_ratio.get("train", 0.70))
    target_train = (
        args.target_train_instances
        if args.target_train_instances > 0
        else max(30, int(round((global_max if global_max > 0 else default_max) * r_train)))
    )
    splits["train"], low_source_warnings = balance_train_split_instances(
        splits["train"],
        target_instances=target_train,
        max_oversample_factor=args.max_oversample_factor,
        seed=seed,
    )

    # 5. Tulis dataset + Low-Light Augmentation (train) + Hard Negatives (train & val)
    split_instance_counts, split_summary_counts = write_merged_yolo_dataset(
        splits=splits,
        class_to_id=class_to_id,
        merged_dir=merged_dir,
        apply_preprocess=args.preprocess,
        low_light_copies=max(0, args.low_light_copies),
        bg_ratio=max(0.0, min(0.40, args.bg_ratio)),
        backgrounds_dir=bg_dir,
        seed=seed,
    )

    _print_balance_comparison_table(
        class_names=unique_classes,
        raw_img_counts=raw_img_counts,
        raw_inst_counts=raw_inst_counts,
        audit_stats=audit_stats,
        split_instance_counts=split_instance_counts,
        split_summary_counts=split_summary_counts,
        low_source_warnings=low_source_warnings,
    )

    generate_data_yaml(merged_dir, unique_classes, data_yaml_path)
    save_dataset_visualizations(
        merged_dir=merged_dir,
        class_names=unique_classes,
        raw_instance_counts=raw_inst_counts,
        split_instance_counts=split_instance_counts,
        viz_out_dir=viz_out_dir,
    )

    report_payload = {
        "per_dataset_totals": per_dataset_totals,
        "audit_stats": audit_stats,
        "split_summary_counts": split_summary_counts,
        "target_train_instances_before_lowlight": target_train,
        "low_light_copies_per_train_image": args.low_light_copies,
        "bg_ratio_target": args.bg_ratio,
        "low_source_warnings": low_source_warnings,
    }
    (viz_out_dir / "dataset_audit_report.json").write_text(
        json.dumps(report_payload, indent=2, ensure_ascii=False),
        encoding="utf-8",
    )


if __name__ == "__main__":
    main()
