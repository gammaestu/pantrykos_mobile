"""Auto-download dan validasi gambar bahan makanan Indonesia ke datasets/custom_local/ via icrawler."""

from __future__ import annotations

import argparse
import hashlib
import logging
from pathlib import Path
import shutil
import sys

try:
    from icrawler.builtin import BingImageCrawler
except ImportError:
    print(
        "[ERROR] Modul 'icrawler' belum terpasang.\n"
        "Jalankan terlebih dahulu: pip install icrawler",
        file=sys.stderr,
    )
    sys.exit(1)

try:
    import cv2
except ImportError:
    cv2 = None  # type: ignore[assignment]

try:
    from PIL import Image
except ImportError:
    Image = None  # type: ignore[assignment]


SRC_DIR = Path(__file__).resolve().parent
BASE_DIR = SRC_DIR.parent
DEFAULT_OUT_DIR = BASE_DIR / "datasets" / "custom_local"
IMAGE_EXTENSIONS = {".jpg", ".jpeg", ".png", ".bmp", ".webp"}

DEFAULT_CLASS_QUERIES: dict[str, list[str]] = {
    "telur": [
        "telur ayam mentah cangkang",
        "raw brown chicken eggs",
    ],
    "mie_instan": [
        "indomie mie goreng bungkus kemasan",
        "mie sedap instan kemasan bungkus",
    ],
    "sarden_kaleng": [
        "sarden kaleng abc",
        "canned sardines tin",
    ],
    "kornet_kaleng": [
        "kornet sapi kaleng pronas",
        "canned corned beef tin",
    ],
    "tuna_kaleng": [
        "tuna kaleng",
        "canned tuna tin",
    ],
    "tempe": [
        "tempe mentah papan indonesia",
        "raw tempeh block",
    ],
    "tahu": [
        "tahu putih mentah potong",
        "raw white tofu block",
    ],
    "sosis": [
        "sosis ayam sapi mentah kemasan",
        "raw sausage pack",
    ],
    "kangkung": [
        "sayur kangkung segar ikat",
        "fresh water spinach kangkung",
    ],
    "sawi": [
        "sayur sawi hijau segar",
        "fresh choy sum sawi hijau",
    ],
    "kecap_manis": [
        "kecap manis botol bango abc",
        "indonesian sweet soy sauce bottle",
    ],
    "saus_tiram": [
        "saus tiram saori botol",
        "oyster sauce bottle",
    ],
    "saus_sambal": [
        "saus sambal botol abc indofood",
        "chili sauce bottle indonesia",
    ],
}


def _read_image_dimensions(path: Path) -> tuple[int, int] | None:
    """Mengembalikan (width, height) jika gambar valid, atau None jika rusak/tidak terbaca."""
    if cv2 is not None:
        img = cv2.imread(str(path))
        if img is None or img.size == 0:
            return None
        h, w = img.shape[:2]
        return w, h

    if Image is not None:
        try:
            with Image.open(path) as img:
                img.verify()
            with Image.open(path) as img:
                return img.size
        except Exception:
            return None

    return (0, 0) if path.stat().st_size > 0 else None


def _file_md5(path: Path) -> str:
    digest = hashlib.md5()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def clean_class_directory(class_dir: Path, min_size: int) -> tuple[int, int]:
    """Menghapus gambar rusak, terlalu kecil, atau duplikat MD5. Mengembalikan (valid_count, removed_count)."""
    seen_hashes: set[str] = set()
    valid_count = 0
    removed_count = 0

    for item in sorted(class_dir.iterdir()):
        if not item.is_file():
            continue

        if item.suffix.lower() not in IMAGE_EXTENSIONS:
            item.unlink(missing_ok=True)
            removed_count += 1
            continue

        dims = _read_image_dimensions(item)
        if dims is None:
            item.unlink(missing_ok=True)
            removed_count += 1
            continue

        width, height = dims
        if min_size > 0 and (width < min_size or height < min_size):
            item.unlink(missing_ok=True)
            removed_count += 1
            continue

        file_hash = _file_md5(item)
        if file_hash in seen_hashes:
            item.unlink(missing_ok=True)
            removed_count += 1
            continue

        seen_hashes.add(file_hash)
        valid_count += 1

    return valid_count, removed_count


def download_class_images(
    class_name: str,
    queries: list[str],
    out_dir: Path,
    max_per_class: int,
    min_size: int,
    threads: int,
    overwrite: bool,
) -> tuple[int, int]:
    """Mengunduh dan membersihkan gambar untuk satu kelas target."""
    class_dir = out_dir / class_name
    if overwrite and class_dir.exists():
        shutil.rmtree(class_dir)
    class_dir.mkdir(parents=True, exist_ok=True)

    per_query = max(1, (max_per_class + len(queries) - 1) // len(queries))
    remaining_target = max_per_class

    print(f"\n[INFO] Mengunduh kelas '{class_name}' (target ~{max_per_class} gambar)...")
    for query in queries:
        if remaining_target <= 0:
            break
        batch_num = min(per_query, remaining_target)
        print(f"  -> Query: '{query}' (max {batch_num})")
        crawler = BingImageCrawler(
            downloader_threads=threads,
            parser_threads=2,
            feeder_threads=1,
            storage={"root_dir": str(class_dir)},
            log_level=logging.WARNING,
        )
        crawler.crawl(
            keyword=query,
            max_num=batch_num,
            min_size=(min_size, min_size),
            file_idx_offset="auto",
        )
        remaining_target -= batch_num

    valid_count, removed_count = clean_class_directory(class_dir, min_size=min_size)
    print(f"[OK] '{class_name}': {valid_count} gambar valid disimpan ({removed_count} dibersihkan).")
    return valid_count, removed_count


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Auto-download gambar bahan makanan Indonesia ke datasets/custom_local/"
    )
    parser.add_argument(
        "--out-dir",
        type=str,
        default=str(DEFAULT_OUT_DIR),
        help="Direktori tujuan (default: cv_pipeline/datasets/custom_local).",
    )
    parser.add_argument(
        "--max-per-class",
        type=int,
        default=80,
        help="Target jumlah gambar per kelas (default: 80).",
    )
    parser.add_argument(
        "--classes",
        type=str,
        default="",
        help="Daftar kelas dipisah koma (misal: telur,mie_instan,tempe). Kosong = semua kelas.",
    )
    parser.add_argument(
        "--min-size",
        type=int,
        default=150,
        help="Resolusi minimum lebar/tinggi gambar dalam piksel (default: 150).",
    )
    parser.add_argument(
        "--threads",
        type=int,
        default=4,
        help="Jumlah thread downloader per query (default: 4).",
    )
    parser.add_argument(
        "--overwrite",
        action="store_true",
        help="Hapus isi folder kelas sebelum mengunduh ulang.",
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    out_dir = Path(args.out_dir)
    if not out_dir.is_absolute():
        out_dir = (BASE_DIR / out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    if args.classes.strip():
        requested = [c.strip().lower() for c in args.classes.split(",") if c.strip()]
        unknown = [c for c in requested if c not in DEFAULT_CLASS_QUERIES]
        if unknown:
            available = ", ".join(sorted(DEFAULT_CLASS_QUERIES))
            raise ValueError(f"Kelas tidak dikenal: {unknown}. Pilihan tersedia: {available}")
        selected_classes = requested
    else:
        selected_classes = list(DEFAULT_CLASS_QUERIES.keys())

    summary: list[tuple[str, int, int]] = []
    for class_name in selected_classes:
        valid_count, removed_count = download_class_images(
            class_name=class_name,
            queries=DEFAULT_CLASS_QUERIES[class_name],
            out_dir=out_dir,
            max_per_class=args.max_per_class,
            min_size=args.min_size,
            threads=args.threads,
            overwrite=args.overwrite,
        )
        summary.append((class_name, valid_count, removed_count))

    print("\n=== Ringkasan Auto-Download Gambar Lokal ===")
    total_valid = 0
    for cls_name, valid_cnt, removed_cnt in summary:
        total_valid += valid_cnt
        print(f"  - {cls_name:<16}: {valid_cnt:3d} valid (dihapus: {removed_cnt})")
    print(f"Total gambar valid: {total_valid} di {out_dir}")
    print(
        "\nLangkah berikutnya:\n"
        "  1) python src/prepare_dataset.py\n"
        "  2) python src/train.py --epochs 40 --imgsz 320 --batch 16 --device 0"
    )


if __name__ == "__main__":
    main()
