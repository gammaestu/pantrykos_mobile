"""Modul preprocessing citra Hybrid OpenCV untuk pipeline deteksi bahan makanan."""

from __future__ import annotations

import argparse
from pathlib import Path

import cv2
import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

BASE_DIR = Path(__file__).resolve().parent.parent
DEFAULT_OUT_DIR = BASE_DIR / "outputs" / "visualizations"
IMAGE_EXTENSIONS = {".jpg", ".jpeg", ".png", ".bmp", ".webp"}


def letterbox_resize(
    image: np.ndarray,
    target_size: int = 640,
    color: tuple[int, int, int] = (114, 114, 114),
) -> tuple[np.ndarray, float, tuple[int, int]]:
    """Resize citra dengan menjaga rasio aspek (letterbox) ke ukuran target_size x target_size."""
    orig_h, orig_w = image.shape[:2]
    if orig_h == 0 or orig_w == 0:
        raise ValueError("Dimensi citra tidak valid (lebar atau tinggi bernilai nol).")

    # Hitung skala terkecil agar seluruh citra muat tanpa distorsi rasio aspek
    scale = min(target_size / orig_h, target_size / orig_w)
    new_w = max(1, int(round(orig_w * scale)))
    new_h = max(1, int(round(orig_h * scale)))

    # Gunakan INTER_AREA saat mengecilkan citra dan INTER_LINEAR saat memperbesar
    interp = cv2.INTER_AREA if scale < 1.0 else cv2.INTER_LINEAR
    resized = cv2.resize(image, (new_w, new_h), interpolation=interp)

    # Hitung padding simetris di keempat sisi agar dimensi tepat target_size x target_size
    pad_w = target_size - new_w
    pad_h = target_size - new_h
    pad_left = pad_w // 2
    pad_right = pad_w - pad_left
    pad_top = pad_h // 2
    pad_bottom = pad_h - pad_top

    padded_img = cv2.copyMakeBorder(
        resized,
        pad_top,
        pad_bottom,
        pad_left,
        pad_right,
        borderType=cv2.BORDER_CONSTANT,
        value=color,
    )
    return padded_img, scale, (pad_left, pad_top)


def adjust_yolo_bboxes(
    bboxes: list[tuple[int, float, float, float, float]],
    orig_w: int,
    orig_h: int,
    target_size: int,
    scale: float,
    pad: tuple[int, int],
) -> list[tuple[int, float, float, float, float]]:
    """Menyesuaikan koordinat bounding box YOLO ternormalisasi setelah transformasi letterbox."""
    pad_left, pad_top = pad
    adjusted: list[tuple[int, float, float, float, float]] = []

    for cls_id, xc, yc, w, h in bboxes:
        # Konversi koordinat ternormalisasi ke piksel citra asli, lalu terapkan skala dan padding
        px_xc = xc * orig_w * scale + pad_left
        px_yc = yc * orig_h * scale + pad_top
        px_w = w * orig_w * scale
        px_h = h * orig_h * scale

        # Normalisasi ulang terhadap ukuran kanvas target dan batasi di rentang [0.0, 1.0]
        new_xc = float(np.clip(px_xc / target_size, 0.0, 1.0))
        new_yc = float(np.clip(px_yc / target_size, 0.0, 1.0))
        new_w = float(np.clip(px_w / target_size, 0.0, 1.0))
        new_h = float(np.clip(px_h / target_size, 0.0, 1.0))

        if new_w > 0.0 and new_h > 0.0:
            adjusted.append((int(cls_id), new_xc, new_yc, new_w, new_h))

    return adjusted


def apply_bilateral_filter(
    image: np.ndarray,
    d: int = 9,
    sigma_color: float = 75.0,
    sigma_space: float = 75.0,
) -> np.ndarray:
    """Reduksi noise dengan Bilateral Filter sambil mempertahankan ketajaman tepi objek."""
    # Bilateral filter menghaluskan area homogen (seperti permukaan kemasan/sayuran) tanpa mengaburkan tepi
    return cv2.bilateralFilter(image, d=d, sigmaColor=sigma_color, sigmaSpace=sigma_space)


def apply_clahe_lab(
    image: np.ndarray,
    clip_limit: float = 2.0,
    tile_grid_size: tuple[int, int] = (8, 8),
) -> np.ndarray:
    """Meningkatkan kontras pencahayaan dengan CLAHE pada channel L di ruang warna LAB."""
    # Konversi BGR ke LAB agar peningkatan kontras hanya menyentuh luminansi (L) tanpa menggeser warna (A, B)
    lab = cv2.cvtColor(image, cv2.COLOR_BGR2LAB)
    l_channel, a_channel, b_channel = cv2.split(lab)

    # Terapkan Contrast Limited Adaptive Histogram Equalization (CLAHE) pada channel L
    clahe = cv2.createCLAHE(clipLimit=clip_limit, tileGridSize=tile_grid_size)
    l_clahe = clahe.apply(l_channel)

    # Gabungkan kembali channel L hasil CLAHE dengan A dan B asli, lalu kembalikan ke BGR
    merged_lab = cv2.merge((l_clahe, a_channel, b_channel))
    return cv2.cvtColor(merged_lab, cv2.COLOR_LAB2BGR)


def preprocess_image(
    image: np.ndarray,
    target_size: int = 640,
    return_meta: bool = False,
) -> np.ndarray | tuple[np.ndarray, float, tuple[int, int]]:
    """Pipeline lengkap preprocessing OpenCV: Letterbox Resize -> Bilateral Filter -> CLAHE LAB."""
    letterboxed, scale, pad = letterbox_resize(image, target_size=target_size)
    denoised = apply_bilateral_filter(letterboxed)
    enhanced = apply_clahe_lab(denoised)

    if return_meta:
        return enhanced, scale, pad
    return enhanced


def generate_report_visuals(
    image_path: str | Path,
    out_dir: str | Path | None = None,
    target_size: int = 640,
) -> Path:
    """Menyimpan visualisasi tiap tahap preprocessing dan histogram Before-After untuk Bab 3 laporan."""
    img_path = Path(image_path)
    if not img_path.exists():
        raise FileNotFoundError(f"File citra tidak ditemukan: {img_path}")

    image = cv2.imread(str(img_path))
    if image is None:
        raise ValueError(f"Gagal membaca citra dari path: {img_path}")

    save_dir = Path(out_dir) if out_dir is not None else DEFAULT_OUT_DIR
    save_dir.mkdir(parents=True, exist_ok=True)

    # Jalankan ketiga tahap secara berturutan untuk dokumentasi perbandingan
    stage_original, _, _ = letterbox_resize(image, target_size=target_size)
    stage_denoised = apply_bilateral_filter(stage_original)
    stage_clahe = apply_clahe_lab(stage_denoised)

    # Simpan citra individual tiap tahap
    cv2.imwrite(str(save_dir / "01_original_letterbox.png"), stage_original)
    cv2.imwrite(str(save_dir / "02_denoised_bilateral.png"), stage_denoised)
    cv2.imwrite(str(save_dir / "03_enhanced_clahe.png"), stage_clahe)

    # Buat perbandingan 1x3 (Original, Denoised, CLAHE)
    fig, axes = plt.subplots(1, 3, figsize=(15, 5))
    stages = [
        ("1. Original (Letterbox 640x640)", stage_original),
        ("2. Denoised (Bilateral Filter)", stage_denoised),
        ("3. Enhanced (CLAHE Channel L)", stage_clahe),
    ]
    for ax, (title, bgr_img) in zip(axes, stages):
        rgb_img = cv2.cvtColor(bgr_img, cv2.COLOR_BGR2RGB)
        ax.imshow(rgb_img)
        ax.set_title(title, fontsize=11, fontweight="bold")
        ax.axis("off")

    fig.suptitle(f"Perbandingan Tahap Preprocessing: {img_path.name}", fontsize=13, fontweight="bold")
    fig.tight_layout()
    fig.savefig(save_dir / "preprocessing_comparison.png", dpi=200, bbox_inches="tight")
    plt.close(fig)

    # Hitung histogram channel L (luminansi) sebelum dan sesudah CLAHE
    l_before = cv2.cvtColor(stage_denoised, cv2.COLOR_BGR2LAB)[:, :, 0]
    l_after = cv2.cvtColor(stage_clahe, cv2.COLOR_BGR2LAB)[:, :, 0]
    hist_before = cv2.calcHist([l_before], [0], None, [256], [0, 256]).ravel()
    hist_after = cv2.calcHist([l_after], [0], None, [256], [0, 256]).ravel()

    fig_hist, hist_axes = plt.subplots(1, 2, figsize=(12, 4.5), sharey=True)
    x_bins = np.arange(256)

    hist_axes[0].fill_between(x_bins, hist_before, color="#4C72B0", alpha=0.75)
    hist_axes[0].set_title(
        f"Histogram Channel L (Before CLAHE)\nMean: {l_before.mean():.2f}, Std: {l_before.std():.2f}",
        fontsize=10,
        fontweight="bold",
    )
    hist_axes[0].set_xlabel("Intensitas Luminansi (0-255)")
    hist_axes[0].set_ylabel("Jumlah Piksel")
    hist_axes[0].set_xlim(0, 255)
    hist_axes[0].grid(axis="y", linestyle="--", alpha=0.4)

    hist_axes[1].fill_between(x_bins, hist_after, color="#DD8452", alpha=0.75)
    hist_axes[1].set_title(
        f"Histogram Channel L (After CLAHE)\nMean: {l_after.mean():.2f}, Std: {l_after.std():.2f}",
        fontsize=10,
        fontweight="bold",
    )
    hist_axes[1].set_xlabel("Intensitas Luminansi (0-255)")
    hist_axes[1].set_xlim(0, 255)
    hist_axes[1].grid(axis="y", linestyle="--", alpha=0.4)

    fig_hist.suptitle("Distribusi Luminansi Channel L Sebelum vs Sesudah CLAHE", fontsize=12, fontweight="bold")
    fig_hist.tight_layout()
    fig_hist.savefig(save_dir / "histogram_before_after.png", dpi=200, bbox_inches="tight")
    plt.close(fig_hist)

    print(f"[INFO] Visualisasi Bab 3 berhasil disimpan ke: {save_dir}")
    return save_dir


def _find_sample_image() -> Path | None:
    """Mencari satu citra sampel otomatis jika argumen --image tidak diberikan."""
    search_roots = [
        BASE_DIR / "datasets" / "merged" / "images" / "train",
        BASE_DIR / "datasets" / "merged" / "images",
        BASE_DIR / "datasets" / "processed" / "images" / "train",
        BASE_DIR / "datasets" / "raw",
    ]
    for root in search_roots:
        if not root.exists():
            continue
        for file_path in sorted(root.rglob("*")):
            if file_path.is_file() and file_path.suffix.lower() in IMAGE_EXTENSIONS:
                return file_path
    return None


def main() -> None:
    parser = argparse.ArgumentParser(description="Hybrid OpenCV Preprocessing & Visualisasi Bab 3")
    parser.add_argument(
        "--image",
        type=str,
        default=None,
        help="Path citra sampel. Jika kosong, otomatis mengambil citra pertama di datasets/.",
    )
    parser.add_argument(
        "--out-dir",
        type=str,
        default=str(DEFAULT_OUT_DIR),
        help="Folder output visualisasi preprocessing.",
    )
    parser.add_argument(
        "--imgsz",
        type=int,
        default=640,
        help="Ukuran target letterbox (default: 640).",
    )
    args = parser.parse_args()

    target_image = Path(args.image) if args.image else _find_sample_image()
    if target_image is None:
        raise FileNotFoundError(
            "Tidak ada citra ditemukan. Berikan argumen --image <path_gambar> atau jalankan prepare_dataset.py terlebih dahulu."
        )

    generate_report_visuals(target_image, out_dir=args.out_dir, target_size=args.imgsz)


if __name__ == "__main__":
    main()
