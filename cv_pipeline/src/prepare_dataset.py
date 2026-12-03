"""Modul persiapan multi-dataset (Kaggle + lokal): unduh, konversi (YOLO/Polygon/VOC/Auto-BBox OpenCV), merge, split 70/20/10, dan visualisasi Bab 2."""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass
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

from preprocessing import adjust_yolo_bboxes, preprocess_image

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
    """Representasi seragam satu sampel citra beserta daftar bounding box berlabel nama kelas target."""

    dataset_name: str
    img_path: Path
    boxes: list[tuple[str, float, float, float, float]]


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


def _cap_samples_per_class(
    samples: list[SampleRecord],
    max_per_class: int,
    seed: int,
) -> list[SampleRecord]:
    """Membatasi jumlah citra maksimum per kelas target agar distribusi tetap seimbang dan cepat dilatih."""
    if max_per_class <= 0:
        return samples

    grouped: dict[str, list[SampleRecord]] = defaultdict(list)
    for rec in samples:
        if rec.boxes:
            grouped[rec.boxes[0][0]].append(rec)

    rng = random.Random(seed)
    balanced: list[SampleRecord] = []
    for cls_name in sorted(grouped):
        items = list(grouped[cls_name])
        rng.shuffle(items)
        balanced.extend(items[:max_per_class])
    return balanced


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

    # Ganti komponen folder 'images' terakhir menjadi 'labels' (mendukung subfolder bertingkat)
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

    # Format standar YOLO bbox: class_id xc yc w h
    if len(parts) == 5:
        xc, yc, w, h = coords
        if 0.0 <= xc <= 1.0 and 0.0 <= yc <= 1.0 and 0.0 < w <= 1.0 and 0.0 < h <= 1.0:
            return cls_id, xc, yc, w, h
        return None

    # Format poligon segmentasi YOLO: class_id x1 y1 x2 y2 ... -> konversi ke tight bounding box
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

    # Cek langsung pada mapping, atau cocokkan awalan terpanjang dari nama kelas sumber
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
        # Jika dataset menggandakan box ke banyak class ID per gambar, tentukan kelas asli dari nama file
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
            collected.append(SampleRecord(dataset_name=ds_name, img_path=img_path, boxes=mapped_boxes))

    return _cap_samples_per_class(collected, max_per_class=max_per_class, seed=seed)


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
            collected.append(SampleRecord(dataset_name=ds_name, img_path=img_path, boxes=mapped_boxes))

    return _cap_samples_per_class(collected, max_per_class=max_per_class, seed=seed)


def auto_bbox_opencv(
    image: np.ndarray,
    min_area_ratio: float = 0.05,
    max_area_ratio: float = 0.98,
) -> tuple[tuple[float, float, float, float], dict[str, object]]:
    """Segmentasi Auto-BBox OpenCV: GaussianBlur -> Otsu Thresholding -> Kontur Terbesar (+ fallback)."""
    img_h, img_w = image.shape[:2]
    gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)

    # 1. Haluskan noise tekstur latar sebelum thresholding dengan GaussianBlur 5x5
    blurred = cv2.GaussianBlur(gray, (5, 5), 0)

    # 2. Deteksi polaritas latar (tepi gambar) agar Otsu tepat memisahkan objek dari background
    border_pixels = np.concatenate([blurred[0, :], blurred[-1, :], blurred[:, 0], blurred[:, -1]])
    thresh_mode = (
        cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU
        if np.median(border_pixels) > 127
        else cv2.THRESH_BINARY + cv2.THRESH_OTSU
    )
    _, otsu_mask = cv2.threshold(blurred, 0, 255, thresh_mode)

    # Operasi closing ringan untuk menyambungkan bagian objek yang terputus
    kernel = np.ones((5, 5), np.uint8)
    otsu_mask = cv2.morphologyEx(otsu_mask, cv2.MORPH_CLOSE, kernel)

    # 3. Ekstrak kontur eksternal dan pilih kontur dengan luas terbesar sebagai kandidat objek
    contours, _ = cv2.findContours(otsu_mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    largest_contour = max(contours, key=cv2.contourArea) if contours else None

    used_fallback = False
    bbox_norm = (0.5, 0.5, 0.85, 0.85)

    if largest_contour is not None:
        x, y, bw, bh = cv2.boundingRect(largest_contour)
        box_area_ratio = (bw * bh) / float(img_w * img_h)
        contour_area_ratio = cv2.contourArea(largest_contour) / float(img_w * img_h)

        # Jika ukuran kontur wajar, konversi ke koordinat YOLO ternormalisasi; jika tidak, pakai fallback
        if min_area_ratio <= contour_area_ratio and min_area_ratio <= box_area_ratio <= max_area_ratio:
            xc = float(np.clip((x + bw / 2.0) / img_w, 0.0, 1.0))
            yc = float(np.clip((y + bh / 2.0) / img_h, 0.0, 1.0))
            w = float(np.clip(bw / img_w, 0.0, 1.0))
            h = float(np.clip(bh / img_h, 0.0, 1.0))
            bbox_norm = (xc, yc, w, h)
        else:
            used_fallback = True
    else:
        used_fallback = True

    debug_stages = {
        "blurred": blurred,
        "otsu_mask": otsu_mask,
        "contour": largest_contour,
        "used_fallback": used_fallback,
    }
    return bbox_norm, debug_stages


def _save_auto_bbox_process_visual(
    image: np.ndarray,
    target_class: str,
    bbox_norm: tuple[float, float, float, float],
    debug_stages: dict[str, object],
    out_path: Path,
) -> None:
    """Menyimpan 1 gambar visualisasi 4-tahap segmentasi Auto-BBox OpenCV untuk dokumentasi laporan."""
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
    cv2.rectangle(overlay, (x1, y1), (x2, y2), (46, 204, 113), 3)
    status_tag = "FALLBACK [0.5,0.5,0.85,0.85]" if debug_stages["used_fallback"] else "AUTO-BBOX"
    cv2.putText(
        overlay,
        f"{target_class} ({status_tag})",
        (x1, max(22, y1 - 8)),
        cv2.FONT_HERSHEY_SIMPLEX,
        0.65,
        (46, 204, 113),
        2,
        cv2.LINE_AA,
    )

    fig, axes = plt.subplots(1, 4, figsize=(16, 4.2))
    axes[0].imshow(cv2.cvtColor(image, cv2.COLOR_BGR2RGB))
    axes[0].set_title("1. Citra Asli", fontweight="bold")
    axes[1].imshow(debug_stages["blurred"], cmap="gray")
    axes[1].set_title("2. GaussianBlur (Gray)", fontweight="bold")
    axes[2].imshow(debug_stages["otsu_mask"], cmap="gray")
    axes[2].set_title("3. Otsu Thresholding", fontweight="bold")
    axes[3].imshow(cv2.cvtColor(overlay, cv2.COLOR_BGR2RGB))
    axes[3].set_title("4. Kontur Terbesar + BBox", fontweight="bold")

    for ax in axes:
        ax.axis("off")

    fig.suptitle(f"Proses Segmentasi Auto-BBox OpenCV — Kelas: {target_class}", fontsize=12, fontweight="bold")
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
    """Mode Folder Klasifikasi: ambil label dari nama folder dan buat bounding box otomatis via OpenCV."""
    ds_name = ds_cfg.get("name", source_dir.name)
    mapping = _build_normalized_mapping(ds_cfg.get("class_mapping"))

    # Kumpulkan path gambar per kelas target terlebih dahulu sebelum pemrosesan OpenCV agar hemat waktu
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
            paths = paths[:max_per_class]
        selected_pairs.extend((target_name, p) for p in paths)

    viz_out_dir.mkdir(parents=True, exist_ok=True)
    viz_classes_seen: set[str] = set()
    collected: list[SampleRecord] = []

    for target_name, img_path in tqdm(selected_pairs, desc=f"[{ds_name}] Auto-BBox OpenCV"):
        img = cv2.imread(str(img_path))
        if img is None:
            continue

        bbox_norm, debug_stages = auto_bbox_opencv(img)
        collected.append(
            SampleRecord(
                dataset_name=ds_name,
                img_path=img_path,
                boxes=[(target_name, *bbox_norm)],
            )
        )

        # Simpan hingga 3 contoh proses segmentasi auto-bbox (diutamakan kelas berbeda)
        if saved_viz_count < max_viz_examples and (target_name not in viz_classes_seen or len(grouped_paths) == 1):
            saved_viz_count += 1
            viz_classes_seen.add(target_name)
            viz_path = viz_out_dir / f"auto_bbox_process_{saved_viz_count}.png"
            _save_auto_bbox_process_visual(img, target_name, bbox_norm, debug_stages, viz_path)

    return collected, saved_viz_count


def stratified_split_samples(
    all_samples: list[SampleRecord],
    split_ratio: dict[str, float],
    seed: int,
) -> dict[str, list[SampleRecord]]:
    """Membagi dataset gabungan menjadi 70% train, 20% val, 10% test secara terstratifikasi per kelas."""
    r_train = float(split_ratio.get("train", 0.70))
    r_val = float(split_ratio.get("val", 0.20))

    by_primary_class: dict[str, list[SampleRecord]] = defaultdict(list)
    for rec in all_samples:
        primary_cls = rec.boxes[0][0]
        by_primary_class[primary_cls].append(rec)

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
        splits["train"].extend(items[:n_train])
        splits["val"].extend(items[n_train : n_train + n_val])
        splits["test"].extend(items[n_train + n_val :])

    for split_name in splits:
        rng.shuffle(splits[split_name])
    return splits


def write_merged_yolo_dataset(
    splits: dict[str, list[SampleRecord]],
    class_to_id: dict[str, int],
    merged_dir: Path,
    apply_preprocess: bool = False,
    target_size: int = 640,
) -> Counter[int]:
    """Menulis seluruh gambar & label YOLO tergabung ke cv_pipeline/datasets/merged/."""
    if merged_dir.exists():
        shutil.rmtree(merged_dir)

    class_image_counts: Counter[int] = Counter()

    for split_name, records in splits.items():
        img_out_dir = merged_dir / "images" / split_name
        lbl_out_dir = merged_dir / "labels" / split_name
        img_out_dir.mkdir(parents=True, exist_ok=True)
        lbl_out_dir.mkdir(parents=True, exist_ok=True)

        for idx, rec in enumerate(tqdm(records, desc=f"Menulis split {split_name}")):
            stem = f"{rec.dataset_name}_{rec.img_path.stem}_{idx:05d}"
            dst_img = img_out_dir / f"{stem}{rec.img_path.suffix.lower()}"
            dst_lbl = lbl_out_dir / f"{stem}.txt"

            yolo_boxes = [
                (class_to_id[cls_name], xc, yc, w, h)
                for cls_name, xc, yc, w, h in rec.boxes
                if cls_name in class_to_id
            ]

            if apply_preprocess:
                img = cv2.imread(str(rec.img_path))
                if img is None:
                    continue
                orig_h, orig_w = img.shape[:2]
                processed_img, scale, pad = preprocess_image(img, target_size=target_size, return_meta=True)
                yolo_boxes = adjust_yolo_bboxes(yolo_boxes, orig_w, orig_h, target_size, scale, pad)
                cv2.imwrite(str(dst_img), processed_img)
            else:
                shutil.copy2(rec.img_path, dst_img)

            for cls_id in {b[0] for b in yolo_boxes}:
                class_image_counts[cls_id] += 1

            label_lines = [f"{c} {xc:.6f} {yc:.6f} {w:.6f} {h:.6f}" for c, xc, yc, w, h in yolo_boxes]
            dst_lbl.write_text("\n".join(label_lines) + ("\n" if label_lines else ""), encoding="utf-8")

    return class_image_counts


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
    class_image_counts: Counter[int],
    viz_out_dir: Path,
) -> None:
    """Menyimpan grafik distribusi kelas & 6 sampel gambar beranotasi ke outputs/dataset_viz/ untuk Bab 2."""
    viz_out_dir.mkdir(parents=True, exist_ok=True)

    counts = [class_image_counts.get(idx, 0) for idx in range(len(class_names))]
    fig_width = max(10, len(class_names) * 0.65)
    fig, ax = plt.subplots(figsize=(fig_width, 5.5))
    colors = plt.cm.tab20(np.linspace(0, 1, max(1, len(class_names))))
    bars = ax.bar(class_names, counts, color=colors, edgecolor="#333333", linewidth=0.7)

    for bar, count in zip(bars, counts):
        ax.text(
            bar.get_x() + bar.get_width() / 2.0,
            bar.get_height() + max(counts, default=1) * 0.015,
            str(count),
            ha="center",
            va="bottom",
            fontsize=9,
            fontweight="bold",
        )

    ax.set_title("Distribusi Jumlah Citra per Kelas (Dataset Gabungan)", fontsize=13, fontweight="bold")
    ax.set_xlabel("Kelas Bahan Makanan", fontsize=11)
    ax.set_ylabel("Jumlah Citra", fontsize=11)
    ax.tick_params(axis="x", rotation=35)
    ax.grid(axis="y", linestyle="--", alpha=0.4)
    fig.tight_layout()
    fig.savefig(viz_out_dir / "class_distribution.png", dpi=200, bbox_inches="tight")
    plt.close(fig)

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

        if boxes[0][0] not in seen_classes or len(sample_candidates) >= len(class_names):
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

    fig_samples.suptitle("6 Sampel Dataset Gabungan & Anotasi Bounding Box (Train Split)", fontsize=13, fontweight="bold")
    fig_samples.tight_layout()
    fig_samples.savefig(viz_out_dir / "sample_annotations.png", dpi=200, bbox_inches="tight")
    plt.close(fig_samples)
    print(f"[INFO] Visualisasi Bab 2 berhasil disimpan ke: {viz_out_dir}")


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


def _print_merged_summary(
    per_dataset_totals: dict[str, int],
    class_names: list[str],
    class_image_counts: Counter[int],
    splits: dict[str, list[SampleRecord]],
) -> None:
    """Mencetak ringkasan akhir seluruh dataset gabungan di terminal."""
    print("\n=== Ringkasan Akhir Dataset Gabungan ===")
    print("Per Dataset:")
    for ds_name, total in per_dataset_totals.items():
        print(f"  - {ds_name:<20}: {total} citra")
    print(
        f"Split: Train={len(splits['train'])} | Val={len(splits['val'])} | Test={len(splits['test'])}"
    )
    print(f"Per Kelas ({len(class_names)} kelas):")
    for idx, cls_name in enumerate(class_names):
        print(f"  [{idx:02d}] {cls_name:<18}: {class_image_counts.get(idx, 0)} citra")


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Multi-Dataset Preparation (YOLO / VOC XML / Classification Auto-BBox / Local YOLO)"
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
        help="Terapkan Hybrid OpenCV preprocessing (Letterbox + Bilateral + CLAHE) ke dataset merged.",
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

    all_samples: list[SampleRecord] = []
    per_dataset_totals: dict[str, int] = {}
    saved_auto_bbox_viz = 0

    # Iterasi setiap sumber dataset aktif pada datasets_config.yaml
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

    global_max = int(config.get("global_max_images_per_class", default_max))
    if global_max > 0:
        all_samples = _cap_samples_per_class(all_samples, max_per_class=global_max, seed=seed)

    # Susun daftar kelas gabungan terurut dan indeks ID global (0..N-1)
    unique_classes = sorted({box[0] for rec in all_samples for box in rec.boxes})
    class_to_id = {name: idx for idx, name in enumerate(unique_classes)}

    splits = stratified_split_samples(all_samples, split_ratio=split_ratio, seed=seed)
    class_image_counts = write_merged_yolo_dataset(
        splits=splits,
        class_to_id=class_to_id,
        merged_dir=merged_dir,
        apply_preprocess=args.preprocess,
    )
    _print_merged_summary(per_dataset_totals, unique_classes, class_image_counts, splits)
    generate_data_yaml(merged_dir, unique_classes, data_yaml_path)
    save_dataset_visualizations(merged_dir, unique_classes, class_image_counts, viz_out_dir)


if __name__ == "__main__":
    main()
