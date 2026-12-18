"""Modul evaluasi model pada split test: FPS, Confusion Matrix, dan metrik Bab 4 laporan."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shutil
import sys
import time

import cv2
import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
import pandas as pd
from tqdm import tqdm
from ultralytics import YOLO
import yaml

SRC_DIR = Path(__file__).resolve().parent
BASE_DIR = SRC_DIR.parent
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

from preprocessing import preprocess_image

IMAGE_EXTENSIONS = {".jpg", ".jpeg", ".png", ".bmp", ".webp"}


def load_data_yaml(data_yaml_path: Path) -> tuple[Path, list[str]]:
    """Membaca direktori test split dan daftar nama kelas dari file data.yaml."""
    config = yaml.safe_load(data_yaml_path.read_text(encoding="utf-8")) or {}
    dataset_root = Path(config.get("path", data_yaml_path.parent))
    if not dataset_root.is_absolute():
        dataset_root = (data_yaml_path.parent / dataset_root).resolve()

    test_rel = config.get("test", "images/test")
    test_dir = Path(test_rel)
    if not test_dir.is_absolute():
        test_dir = dataset_root / test_dir

    names = config.get("names", {})
    if isinstance(names, dict):
        class_names = [str(v).strip() for _, v in sorted(names.items(), key=lambda kv: int(kv[0]))]
    elif isinstance(names, list):
        class_names = [str(v).strip() for v in names]
    else:
        class_names = []

    return test_dir, class_names


def benchmark_fps(
    model: YOLO,
    test_images: list[Path],
    imgsz: int,
    conf: float,
    device: str = "",
) -> dict[str, float]:
    """Mengukur rata-rata FPS inferensi murni YOLO11n serta Hybrid OpenCV + YOLO11n pada split test."""
    if not test_images:
        return {
            "num_test_images": 0,
            "avg_yolo_fps": 0.0,
            "avg_yolo_ms": 0.0,
            "avg_hybrid_fps": 0.0,
            "avg_hybrid_ms": 0.0,
        }

    # Lakukan 3 kali warmup agar waktu inisialisasi model/GPU tidak memengaruhi rata-rata FPS
    warmup_img = cv2.imread(str(test_images[0]))
    if warmup_img is not None:
        predict_kwargs = {"imgsz": imgsz, "conf": conf, "verbose": False}
        if device:
            predict_kwargs["device"] = device
        for _ in range(min(3, len(test_images))):
            model.predict(warmup_img, **predict_kwargs)

    yolo_times: list[float] = []
    hybrid_times: list[float] = []
    predict_kwargs = {"imgsz": imgsz, "conf": conf, "verbose": False}
    if device:
        predict_kwargs["device"] = device

    for img_path in tqdm(test_images, desc="Benchmark FPS (Test Split)"):
        img = cv2.imread(str(img_path))
        if img is None:
            continue

        # 1. Ukur waktu pipeline Hybrid (OpenCV Preprocessing + YOLO11n)
        t0 = time.perf_counter()
        preprocessed = preprocess_image(img, target_size=imgsz)
        t_prep = time.perf_counter()
        model.predict(preprocessed, **predict_kwargs)
        t_end = time.perf_counter()

        hybrid_times.append(t_end - t0)
        yolo_times.append(t_end - t_prep)

    if not yolo_times:
        return {
            "num_test_images": 0,
            "avg_yolo_fps": 0.0,
            "avg_yolo_ms": 0.0,
            "avg_hybrid_fps": 0.0,
            "avg_hybrid_ms": 0.0,
        }

    mean_yolo_s = float(np.mean(yolo_times))
    mean_hybrid_s = float(np.mean(hybrid_times))
    return {
        "num_test_images": len(yolo_times),
        "avg_yolo_fps": round(1.0 / mean_yolo_s, 2) if mean_yolo_s > 0 else 0.0,
        "avg_yolo_ms": round(mean_yolo_s * 1000.0, 2),
        "avg_hybrid_fps": round(1.0 / mean_hybrid_s, 2) if mean_hybrid_s > 0 else 0.0,
        "avg_hybrid_ms": round(mean_hybrid_s * 1000.0, 2),
    }


def _save_fallback_confusion_matrix(matrix: np.ndarray, class_names: list[str], out_path: Path) -> None:
    """Fallback renderer Confusion Matrix jika file plot bawaan Ultralytics tidak ditemukan."""
    labels = list(class_names) + ["background"]
    if matrix.shape[0] != len(labels):
        labels = [f"C{i}" for i in range(matrix.shape[0])]

    fig, ax = plt.subplots(figsize=(8, 6.5))
    im = ax.imshow(matrix, interpolation="nearest", cmap="Blues")
    fig.colorbar(im, ax=ax)

    ax.set_xticks(np.arange(len(labels)))
    ax.set_yticks(np.arange(len(labels)))
    ax.set_xticklabels(labels, rotation=35, ha="right", fontsize=9)
    ax.set_yticklabels(labels, fontsize=9)
    ax.set_xlabel("True Label", fontsize=11)
    ax.set_ylabel("Predicted Label", fontsize=11)
    ax.set_title("Confusion Matrix (Test Split)", fontsize=13, fontweight="bold")

    thresh = matrix.max() / 2.0 if matrix.size else 0.0
    for i in range(matrix.shape[0]):
        for j in range(matrix.shape[1]):
            val = int(round(matrix[i, j]))
            ax.text(
                j,
                i,
                str(val),
                ha="center",
                va="center",
                color="white" if matrix[i, j] > thresh else "black",
                fontsize=8,
            )

    fig.tight_layout()
    fig.savefig(out_path, dpi=200, bbox_inches="tight")
    plt.close(fig)


def save_metrics_bar_chart(overall_metrics: dict[str, float], out_path: Path) -> None:
    """Menyimpan grafik batang metrik evaluasi utama untuk Bab 4 laporan."""
    metric_keys = ["precision", "recall", "f1_score", "map50", "map50_95"]
    metric_labels = ["Precision", "Recall", "F1-Score", "mAP@50", "mAP@50-95"]
    values = [overall_metrics.get(k, 0.0) for k in metric_keys]

    fig, ax = plt.subplots(figsize=(8.5, 5))
    colors = ["#4C72B0", "#55A868", "#C44E52", "#8172B3", "#CCB974"]
    bars = ax.bar(metric_labels, values, color=colors, edgecolor="#333333", linewidth=0.8)

    for bar, val in zip(bars, values):
        ax.text(
            bar.get_x() + bar.get_width() / 2.0,
            bar.get_height() + 0.02,
            f"{val:.4f}",
            ha="center",
            va="bottom",
            fontsize=10,
            fontweight="bold",
        )

    ax.set_ylim(0.0, 1.12)
    ax.set_ylabel("Skor (0.0 - 1.0)", fontsize=11)
    ax.set_title("Metrik Evaluasi Model YOLO11n pada Split Test", fontsize=13, fontweight="bold")
    ax.grid(axis="y", linestyle="--", alpha=0.4)
    fig.tight_layout()
    fig.savefig(out_path, dpi=200, bbox_inches="tight")
    plt.close(fig)


def main() -> None:
    parser = argparse.ArgumentParser(description="Evaluasi Model YOLO11n pada Test Split & Dokumentasi Bab 4")
    parser.add_argument(
        "--weights",
        type=str,
        default=str(BASE_DIR / "runs" / "detect" / "pantrykos_yolo11n" / "weights" / "best.pt"),
        help="Path bobot model terlatih (.pt).",
    )
    parser.add_argument("--data", type=str, default=str(BASE_DIR / "data.yaml"), help="Path ke file data.yaml.")
    parser.add_argument("--imgsz", type=int, default=640, help="Resolusi evaluasi (default: 640).")
    parser.add_argument("--conf", type=float, default=0.25, help="Confidence threshold evaluasi (default: 0.25).")
    parser.add_argument("--iou", type=float, default=0.5, help="IoU threshold NMS (default: 0.5).")
    parser.add_argument("--device", type=str, default="", help="Device evaluasi ('0' untuk GPU atau 'cpu').")
    parser.add_argument(
        "--workers",
        type=int,
        default=0 if os.name == "nt" else 4,
        help="Jumlah worker DataLoader (default 0 di Windows untuk mencegah WinError 1455 DLL CUDA).",
    )
    parser.add_argument(
        "--out-dir",
        type=str,
        default=str(BASE_DIR / "outputs" / "evaluation"),
        help="Folder output metrik dan Confusion Matrix.",
    )
    args = parser.parse_args()

    weights_path = Path(args.weights)
    data_yaml_path = Path(args.data)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    if not weights_path.exists():
        raise FileNotFoundError(f"File bobot model tidak ditemukan: {weights_path}")
    if not data_yaml_path.exists():
        raise FileNotFoundError(f"File data.yaml tidak ditemukan: {data_yaml_path}")

    test_dir, class_names = load_data_yaml(data_yaml_path)
    model = YOLO(str(weights_path))

    # 1. Jalankan validasi resmi Ultralytics khusus pada split test
    print(f"[INFO] Mengevaluasi {weights_path.name} pada split test ({data_yaml_path})...")
    val_kwargs: dict[str, object] = {
        "data": str(data_yaml_path),
        "split": "test",
        "imgsz": args.imgsz,
        "conf": args.conf,
        "iou": args.iou,
        "workers": args.workers,
        "plots": True,
        "project": str(out_dir),
        "name": "val_run",
        "exist_ok": True,
    }
    if args.device:
        val_kwargs["device"] = args.device

    metrics = model.val(**val_kwargs)

    # Ekstrak metrik global Precision, Recall, F1-Score, mAP@50, dan mAP@50-95
    precision = float(metrics.box.mp)
    recall = float(metrics.box.mr)
    f1_score = (2.0 * precision * recall / (precision + recall)) if (precision + recall) > 0 else 0.0
    map50 = float(metrics.box.map50)
    map50_95 = float(metrics.box.map)

    overall_metrics = {
        "precision": round(precision, 4),
        "recall": round(recall, 4),
        "f1_score": round(f1_score, 4),
        "map50": round(map50, 4),
        "map50_95": round(map50_95, 4),
    }

    # Ekstrak metrik per kelas untuk tabel analisis Bab 4
    per_class_rows: list[dict[str, object]] = []
    p_arr = getattr(metrics.box, "p", [])
    r_arr = getattr(metrics.box, "r", [])
    ap50_arr = getattr(metrics.box, "ap50", [])
    for idx, cls_name in enumerate(class_names):
        p_val = float(p_arr[idx]) if idx < len(p_arr) else 0.0
        r_val = float(r_arr[idx]) if idx < len(r_arr) else 0.0
        ap50_val = float(ap50_arr[idx]) if idx < len(ap50_arr) else 0.0
        per_class_rows.append(
            {
                "class_id": idx,
                "class_name": cls_name,
                "precision": round(p_val, 4),
                "recall": round(r_val, 4),
                "map50": round(ap50_val, 4),
            }
        )

    # 2. Salin Confusion Matrix dari hasil val_run (atau render manual jika belum ada)
    val_run_dir = Path(getattr(metrics, "save_dir", out_dir / "val_run"))
    cm_copied = False
    for cm_name in ("confusion_matrix.png", "confusion_matrix_normalized.png"):
        src_cm = val_run_dir / cm_name
        if src_cm.exists():
            shutil.copy2(src_cm, out_dir / cm_name)
            cm_copied = True

    if not cm_copied and getattr(metrics, "confusion_matrix", None) is not None:
        cm_matrix = getattr(metrics.confusion_matrix, "matrix", None)
        if cm_matrix is not None:
            _save_fallback_confusion_matrix(np.asarray(cm_matrix), class_names, out_dir / "confusion_matrix.png")

    # 3. Benchmark rata-rata FPS pada citra split test
    test_images = (
        sorted(p for p in test_dir.rglob("*") if p.is_file() and p.suffix.lower() in IMAGE_EXTENSIONS)
        if test_dir.exists()
        else []
    )
    fps_stats = benchmark_fps(model, test_images, imgsz=args.imgsz, conf=args.conf, device=args.device)

    # 4. Simpan ringkasan metrik (JSON, CSV, dan grafik batang) ke outputs/evaluation/
    summary_payload = {
        "weights": str(weights_path),
        "overall_metrics": overall_metrics,
        "fps_benchmark": fps_stats,
        "per_class_metrics": per_class_rows,
    }
    (out_dir / "metrics_summary.json").write_text(
        json.dumps(summary_payload, indent=2, ensure_ascii=False),
        encoding="utf-8",
    )

    summary_df = pd.DataFrame(
        [
            {
                "class_id": "ALL",
                "class_name": "OVERALL",
                "precision": overall_metrics["precision"],
                "recall": overall_metrics["recall"],
                "map50": overall_metrics["map50"],
                "map50_95": overall_metrics["map50_95"],
                "avg_yolo_fps": fps_stats["avg_yolo_fps"],
                "avg_hybrid_fps": fps_stats["avg_hybrid_fps"],
            },
            *[
                {
                    **row,
                    "map50_95": "",
                    "avg_yolo_fps": "",
                    "avg_hybrid_fps": "",
                }
                for row in per_class_rows
            ],
        ]
    )
    summary_df.to_csv(out_dir / "metrics_summary.csv", index=False)
    save_metrics_bar_chart(overall_metrics, out_dir / "metrics_bar_chart.png")

    print("\n=== Ringkasan Evaluasi Test Split ===")
    print(f"Precision     : {overall_metrics['precision']:.4f}")
    print(f"Recall        : {overall_metrics['recall']:.4f}")
    print(f"F1-Score      : {overall_metrics['f1_score']:.4f}")
    print(f"mAP@50        : {overall_metrics['map50']:.4f}")
    print(f"mAP@50-95     : {overall_metrics['map50_95']:.4f}")
    print(f"Rata-rata FPS : {fps_stats['avg_yolo_fps']} FPS (YOLO) | {fps_stats['avg_hybrid_fps']} FPS (Hybrid OpenCV+YOLO)")
    print(f"[INFO] Artefak evaluasi Bab 4 disimpan ke: {out_dir}")


if __name__ == "__main__":
    main()
