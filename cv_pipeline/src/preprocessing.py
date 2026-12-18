"""Modul preprocessing & low-light enhancement OpenCV untuk pipeline deteksi bahan makanan."""

from __future__ import annotations

import argparse
import math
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
        px_xc = xc * orig_w * scale + pad_left
        px_yc = yc * orig_h * scale + pad_top
        px_w = w * orig_w * scale
        px_h = h * orig_h * scale

        new_xc = float(np.clip(px_xc / target_size, 0.0, 1.0))
        new_yc = float(np.clip(px_yc / target_size, 0.0, 1.0))
        new_w = float(np.clip(px_w / target_size, 0.0, 1.0))
        new_h = float(np.clip(px_h / target_size, 0.0, 1.0))

        if new_w > 0.0 and new_h > 0.0:
            adjusted.append((int(cls_id), new_xc, new_yc, new_w, new_h))

    return adjusted


def estimate_brightness(img: np.ndarray, method: str = "ycrcb") -> float:
    """Mengukur rata-rata luminansi perseptual citra BGR pada rentang [0.0, 255.0]."""
    if img is None or img.size == 0:
        raise ValueError("Citra kosong tidak dapat diukur kecerahannya.")
    if img.ndim == 2:
        return float(np.mean(img))

    mode = method.strip().lower()
    if mode == "hsv":
        hsv = cv2.cvtColor(img, cv2.COLOR_BGR2HSV)
        return float(np.mean(hsv[:, :, 2]))
    if mode == "ycrcb":
        ycrcb = cv2.cvtColor(img, cv2.COLOR_BGR2YCrCb)
        return float(np.mean(ycrcb[:, :, 0]))
    raise ValueError(f"Metode estimasi kecerahan tidak didukung: {method}")


def apply_gamma(img: np.ndarray, gamma: float) -> np.ndarray:
    """Menerapkan koreksi gamma cepat berbasis Lookup Table (LUT) 256-entri."""
    if gamma <= 0.0:
        raise ValueError(f"Nilai gamma harus > 0, diterima {gamma}")
    if abs(gamma - 1.0) < 1e-4:
        return img.copy()

    lut = np.clip(((np.arange(256, dtype=np.float32) / 255.0) ** gamma) * 255.0, 0.0, 255.0).astype(
        np.uint8
    )
    return cv2.LUT(img, lut)


def gray_world_white_balance(
    img: np.ndarray,
    clip_gain: tuple[float, float] = (0.65, 1.55),
) -> np.ndarray:
    """Koreksi keseimbangan warna (Gray World) dengan gain clamping agar warna objek tidak terdistorsi."""
    if img is None or img.size == 0:
        raise ValueError("Citra kosong tidak dapat diproses white balance.")
    if img.ndim == 2:
        return img.copy()

    img_f = img.astype(np.float32)
    means = img_f.mean(axis=(0, 1))
    avg_gray = float(np.mean(means))
    if avg_gray < 1e-3:
        return img.copy()

    safe_means = np.maximum(means, 1.0)
    gains = np.clip(avg_gray / safe_means, clip_gain[0], clip_gain[1])
    balanced = np.clip(img_f * gains.reshape(1, 1, 3), 0.0, 255.0).astype(np.uint8)
    return balanced


def adaptive_gamma_correction(
    img: np.ndarray,
    target_brightness: float = 128.0,
    low_light_thresh: float = 105.0,
    min_gamma: float = 0.40,
    max_gamma: float = 1.0,
    return_gamma: bool = False,
) -> np.ndarray | tuple[np.ndarray, float]:
    """Koreksi gamma adaptif berbasis luminansi: mencerahkan ruang gelap tanpa overexposure."""
    luma = estimate_brightness(img, method="ycrcb")
    if luma >= low_light_thresh:
        out = img.copy()
        return (out, 1.0) if return_gamma else out

    safe_luma = max(luma, 8.0)
    raw_gamma = math.log(target_brightness / 255.0) / math.log(safe_luma / 255.0)
    gamma = float(np.clip(raw_gamma, min_gamma, max_gamma))
    corrected = apply_gamma(img, gamma)
    return (corrected, gamma) if return_gamma else corrected


def apply_bilateral_filter(
    image: np.ndarray,
    d: int = 5,
    sigma_color: float = 35.0,
    sigma_space: float = 35.0,
) -> np.ndarray:
    """Reduksi noise sensor ringan dengan Bilateral Filter sambil menjaga ketajaman tepi objek kecil."""
    return cv2.bilateralFilter(image, d=d, sigmaColor=sigma_color, sigmaSpace=sigma_space)


def apply_clahe_lab(
    image: np.ndarray,
    clip_limit: float = 2.0,
    tile_grid_size: tuple[int, int] = (8, 8),
) -> np.ndarray:
    """Meningkatkan kontras pencahayaan dengan CLAHE pada channel L di ruang warna LAB."""
    lab = cv2.cvtColor(image, cv2.COLOR_BGR2LAB)
    l_channel, a_channel, b_channel = cv2.split(lab)

    clahe = cv2.createCLAHE(clipLimit=clip_limit, tileGridSize=tile_grid_size)
    l_clahe = clahe.apply(l_channel)

    merged_lab = cv2.merge((l_clahe, a_channel, b_channel))
    return cv2.cvtColor(merged_lab, cv2.COLOR_LAB2BGR)


def enhance_low_light(
    img: np.ndarray,
    target_size: int = 640,
    apply_letterbox: bool = True,
    low_light_thresh: float = 105.0,
    target_brightness: float = 128.0,
    clahe_clip_limit: float = 2.0,
    denoise_d: int = 5,
    return_meta: bool = False,
) -> np.ndarray | tuple[np.ndarray, float, tuple[int, int]]:
    """Pipeline peningkatan citra redup: Gray World WB -> Adaptive Gamma -> Bilateral -> CLAHE LAB -> Letterbox."""
    raw_luma = estimate_brightness(img, method="ycrcb")
    is_dim = raw_luma < low_light_thresh

    wb = gray_world_white_balance(img)
    gamma_corrected = adaptive_gamma_correction(
        wb,
        target_brightness=target_brightness,
        low_light_thresh=low_light_thresh,
    )
    denoised = apply_bilateral_filter(
        gamma_corrected,
        d=denoise_d,
        sigma_color=35.0,
        sigma_space=35.0,
    )
    clip_limit = clahe_clip_limit * (1.15 if is_dim else 0.85)
    enhanced = apply_clahe_lab(denoised, clip_limit=clip_limit, tile_grid_size=(8, 8))

    if apply_letterbox:
        out, scale, pad = letterbox_resize(enhanced, target_size=target_size)
    else:
        out, scale, pad = enhanced, 1.0, (0, 0)

    if return_meta:
        return out, scale, pad
    return out


def preprocess_image(
    image: np.ndarray,
    target_size: int = 640,
    return_meta: bool = False,
) -> np.ndarray | tuple[np.ndarray, float, tuple[int, int]]:
    """Wrapper kompatibel untuk pipeline low-light enhancement + letterbox 640x640."""
    return enhance_low_light(
        image,
        target_size=target_size,
        apply_letterbox=True,
        return_meta=return_meta,
    )


def generate_report_visuals(
    image_path: str | Path,
    out_dir: str | Path | None = None,
    target_size: int = 640,
    simulate_dark_if_bright: bool = True,
) -> Path:
    """Menyimpan visualisasi 4 tahap low-light enhancement serta histogram Luminansi & RGB Before-After."""
    img_path = Path(image_path)
    if not img_path.exists():
        raise FileNotFoundError(f"File citra tidak ditemukan: {img_path}")

    image = cv2.imread(str(img_path))
    if image is None:
        raise ValueError(f"Gagal membaca citra dari path: {img_path}")

    save_dir = Path(out_dir) if out_dir is not None else DEFAULT_OUT_DIR
    save_dir.mkdir(parents=True, exist_ok=True)

    orig_luma = estimate_brightness(image, method="ycrcb")
    simulated_dark = False
    working_img = image.copy()
    if simulate_dark_if_bright and orig_luma > 105.0:
        # Gelapkan sementara citra terang dengan gamma 2.4 agar demonstrasi low-light terlihat jelas
        working_img = apply_gamma(image, gamma=2.4)
        simulated_dark = True

    stage_raw, _, _ = letterbox_resize(working_img, target_size=target_size)
    wb_raw = gray_world_white_balance(working_img)
    stage_wb, _, _ = letterbox_resize(wb_raw, target_size=target_size)

    gamma_raw, applied_gamma = adaptive_gamma_correction(
        wb_raw,
        target_brightness=128.0,
        low_light_thresh=105.0,
        return_gamma=True,
    )
    stage_gamma, _, _ = letterbox_resize(gamma_raw, target_size=target_size)

    final_raw = enhance_low_light(
        working_img,
        target_size=target_size,
        apply_letterbox=False,
    )
    stage_final, _, _ = letterbox_resize(final_raw, target_size=target_size)

    cv2.imwrite(str(save_dir / "01_original_lowlight.png"), stage_raw)
    cv2.imwrite(str(save_dir / "02_white_balance.png"), stage_wb)
    cv2.imwrite(str(save_dir / "03_adaptive_gamma.png"), stage_gamma)
    cv2.imwrite(str(save_dir / "04_denoised_clahe.png"), stage_final)

    luma_0 = estimate_brightness(working_img)
    luma_1 = estimate_brightness(wb_raw)
    luma_2 = estimate_brightness(gamma_raw)
    luma_3 = estimate_brightness(final_raw)

    stages = [
        (f"1. Input Redup\n(Luma={luma_0:.1f})", stage_raw),
        (f"2. Gray World WB\n(Luma={luma_1:.1f})", stage_wb),
        (f"3. Adaptive Gamma\n(g={applied_gamma:.2f}, Luma={luma_2:.1f})", stage_gamma),
        (f"4. Bilateral + CLAHE\n(Luma={luma_3:.1f})", stage_final),
    ]

    fig, axes = plt.subplots(1, 4, figsize=(18, 4.8))
    for ax, (title, bgr_img) in zip(axes, stages):
        ax.imshow(cv2.cvtColor(bgr_img, cv2.COLOR_BGR2RGB))
        ax.set_title(title, fontsize=10, fontweight="bold")
        ax.axis("off")

    sim_note = " [Simulasi Redup g=2.4]" if simulated_dark else ""
    fig.suptitle(
        f"Pipeline Low-Light Enhancement: {img_path.name}{sim_note}",
        fontsize=13,
        fontweight="bold",
    )
    fig.tight_layout()
    fig.savefig(save_dir / "preprocessing_comparison.png", dpi=200, bbox_inches="tight")
    plt.close(fig)

    # Histogram 2x2: Baris 1 = Luminansi (Y), Baris 2 = RGB Channels (Before vs After)
    y_before = cv2.cvtColor(working_img, cv2.COLOR_BGR2YCrCb)[:, :, 0]
    y_after = cv2.cvtColor(final_raw, cv2.COLOR_BGR2YCrCb)[:, :, 0]
    hist_y_before = cv2.calcHist([y_before], [0], None, [256], [0, 256]).ravel()
    hist_y_after = cv2.calcHist([y_after], [0], None, [256], [0, 256]).ravel()

    fig_hist, hist_axes = plt.subplots(2, 2, figsize=(13, 8.5))
    x_bins = np.arange(256)

    hist_axes[0, 0].fill_between(x_bins, hist_y_before, color="#4C72B0", alpha=0.75)
    hist_axes[0, 0].set_title(
        f"Luminansi Y (Before)\nMean: {y_before.mean():.2f}, Std: {y_before.std():.2f}",
        fontsize=10,
        fontweight="bold",
    )
    hist_axes[0, 0].set_ylabel("Jumlah Piksel")
    hist_axes[0, 0].set_xlim(0, 255)
    hist_axes[0, 0].grid(axis="y", linestyle="--", alpha=0.4)

    hist_axes[0, 1].fill_between(x_bins, hist_y_after, color="#DD8452", alpha=0.75)
    hist_axes[0, 1].set_title(
        f"Luminansi Y (After Low-Light Engine)\nMean: {y_after.mean():.2f}, Std: {y_after.std():.2f}",
        fontsize=10,
        fontweight="bold",
    )
    hist_axes[0, 1].set_xlim(0, 255)
    hist_axes[0, 1].grid(axis="y", linestyle="--", alpha=0.4)

    channel_specs = [(2, "Red", "#E74C3C"), (1, "Green", "#2ECC71"), (0, "Blue", "#3498DB")]
    for col_idx, (title_suffix, img_src) in enumerate([("Before", working_img), ("After", final_raw)]):
        ax = hist_axes[1, col_idx]
        for ch_idx, ch_name, ch_color in channel_specs:
            hist_ch = cv2.calcHist([img_src], [ch_idx], None, [256], [0, 256]).ravel()
            ax.plot(x_bins, hist_ch, color=ch_color, linewidth=1.6, label=ch_name)
        ax.set_title(f"Distribusi Histogram RGB ({title_suffix})", fontsize=10, fontweight="bold")
        ax.set_xlabel("Intensitas Piksel (0-255)")
        if col_idx == 0:
            ax.set_ylabel("Jumlah Piksel")
        ax.set_xlim(0, 255)
        ax.legend(loc="upper right", fontsize=8)
        ax.grid(axis="y", linestyle="--", alpha=0.4)

    fig_hist.suptitle(
        f"Analisis Histogram Luminansi & RGB Before-After Enhancement{sim_note}",
        fontsize=12,
        fontweight="bold",
    )
    fig_hist.tight_layout()
    fig_hist.savefig(save_dir / "histogram_before_after.png", dpi=200, bbox_inches="tight")
    plt.close(fig_hist)

    print(f"[INFO] Visualisasi preprocessing low-light berhasil disimpan ke: {save_dir}")
    return save_dir


def _find_sample_image() -> Path | None:
    """Mencari satu citra sampel otomatis jika argumen --image tidak diberikan."""
    search_roots = [
        BASE_DIR / "datasets" / "merged" / "images" / "train",
        BASE_DIR / "datasets" / "merged" / "images",
        BASE_DIR / "datasets" / "custom_local",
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
    parser = argparse.ArgumentParser(description="Low-Light Enhancement Engine & Visualisasi Preprocessing")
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
    parser.add_argument(
        "--no-simulate-dark",
        action="store_true",
        help="Jangan gelapkan citra terang saat membuat visualisasi perbandingan.",
    )
    args = parser.parse_args()

    target_image = Path(args.image) if args.image else _find_sample_image()
    if target_image is None:
        raise FileNotFoundError(
            "Tidak ada citra ditemukan. Berikan argumen --image <path_gambar> atau jalankan prepare_dataset.py terlebih dahulu."
        )

    generate_report_visuals(
        target_image,
        out_dir=args.out_dir,
        target_size=args.imgsz,
        simulate_dark_if_bright=not args.no_simulate_dark,
    )


if __name__ == "__main__":
    main()
