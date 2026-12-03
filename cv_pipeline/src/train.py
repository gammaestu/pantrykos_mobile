"""Modul training YOLO11n dan export otomatis ke TFLite/LiteRT + labels.txt untuk Flutter."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys

from ultralytics import YOLO
import yaml

SRC_DIR = Path(__file__).resolve().parent
BASE_DIR = SRC_DIR.parent
FLUTTER_ML_DIR = BASE_DIR.parent / "assets" / "ml"


def load_class_names(data_yaml_path: Path) -> list[str]:
    """Membaca urutan nama kelas dari data.yaml agar sinkron dengan labels.txt Flutter."""
    config = yaml.safe_load(data_yaml_path.read_text(encoding="utf-8")) or {}
    names = config.get("names")
    if isinstance(names, dict):
        return [str(v).strip() for _, v in sorted(names.items(), key=lambda kv: int(kv[0]))]
    if isinstance(names, list):
        return [str(v).strip() for v in names]
    raise ValueError(f"Field 'names' pada {data_yaml_path} tidak valid atau kosong.")


def resolve_tflite_artifact(
    exported_result: object,
    best_pt_path: Path,
    prefer_fp16: bool = True,
) -> Path:
    """Menemukan file .tflite/.litert hasil export Ultralytics (baik file langsung maupun folder saved_model)."""
    candidate = Path(str(exported_result))
    if candidate.is_file() and candidate.suffix.lower() in {".tflite", ".litert"}:
        return candidate

    search_dirs: list[Path] = []
    if candidate.is_dir():
        search_dirs.append(candidate)
    for suffix in ("_saved_model", "_litert"):
        alt_dir = best_pt_path.parent / f"{best_pt_path.stem}{suffix}"
        if alt_dir.exists():
            search_dirs.append(alt_dir)
    search_dirs.append(best_pt_path.parent)

    patterns = (
        ["*float16*.tflite", "*.tflite", "*.litert"]
        if prefer_fp16
        else ["*float32*.tflite", "*.tflite", "*.litert"]
    )
    for pattern in patterns:
        for folder in search_dirs:
            found = sorted(folder.rglob(pattern))
            if found:
                return found[0]

    raise FileNotFoundError(
        f"File TFLite/LiteRT hasil export tidak ditemukan dari output: {exported_result}"
    )


def _map_quantize_arg(quantize: str) -> object | None:
    """Memetakan opsi kuantisasi CLI ke parameter Ultralytics LiteRT (Linux/macOS)."""
    key = quantize.strip().lower()
    if key in {"fp16", "fp32", "none", "32"}:
        if key == "fp16":
            print("[INFO] Catatan: LiteRT (Linux/macOS) tidak mendukung FP16, otomatis memakai FP32.")
        return None
    if key == "w8a32":
        return "w8a32"
    if key in {"int8", "8"}:
        return 8
    raise ValueError(f"Mode kuantisasi tidak didukung untuk LiteRT/TFLite: {quantize}")


def _export_tflite_windows(
    best_model: YOLO,
    best_pt_path: Path,
    imgsz: int,
    prefer_fp16: bool,
) -> Path:
    """Fallback export TFLite khusus Windows via SavedModel atau ONNX -> onnx2tf."""
    print("[INFO] Windows terdeteksi: memakai jalur export SavedModel / ONNX -> onnx2tf ke .tflite...")

    # Langkah A: export ke TensorFlow SavedModel (sering menghasilkan *_float16.tflite & *_float32.tflite)
    saved_model_result: object | None = None
    try:
        saved_model_result = best_model.export(format="saved_model", imgsz=imgsz)
        return resolve_tflite_artifact(saved_model_result, best_pt_path, prefer_fp16=prefer_fp16)
    except Exception as err_sm:
        print(f"[WARN] Export via format='saved_model' belum menghasilkan .tflite langsung ({err_sm}).")

    # Langkah B: export ONNX lalu konversi manual dengan modul onnx2tf
    saved_model_dir = best_pt_path.parent / f"{best_pt_path.stem}_saved_model"
    try:
        onnx_result = best_model.export(format="onnx", imgsz=imgsz, simplify=True)
        onnx_path = Path(str(onnx_result))
        if not onnx_path.exists():
            onnx_path = best_pt_path.with_suffix(".onnx")

        saved_model_dir.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            [sys.executable, "-m", "onnx2tf", "-i", str(onnx_path), "-o", str(saved_model_dir), "-osd"],
            check=True,
        )
        return resolve_tflite_artifact(saved_model_dir, best_pt_path, prefer_fp16=prefer_fp16)
    except Exception as err_onnx2tf:
        raise RuntimeError(
            "Export TFLite di Windows gagal karena dependensi konversi belum lengkap "
            f"({err_onnx2tf}).\n"
            "Pilih salah satu solusi berikut:\n"
            "1) Install dependensi di Windows lalu jalankan ulang:\n"
            "   pip install onnx onnxslim onnx2tf tensorflow\n"
            "   python src/train.py --export-only --imgsz 416\n"
            "2) Export best.pt di Google Colab / WSL Linux:\n"
            "   from ultralytics import YOLO; YOLO('best.pt').export(format='litert', imgsz=416)\n"
            "   Lalu salin hasilnya ke assets/ml/best.tflite (labels.txt sudah disiapkan otomatis)."
        ) from err_onnx2tf


def export_to_flutter_assets(
    best_pt_path: Path,
    data_yaml_path: Path,
    imgsz: int,
    quantize: str = "fp16",
) -> tuple[Path, Path]:
    """Mengekspor model terbaik ke TFLite/LiteRT lalu menyinkronkannya ke ../assets/ml/."""
    FLUTTER_ML_DIR.mkdir(parents=True, exist_ok=True)
    tflite_dst = FLUTTER_ML_DIR / "best.tflite"
    labels_dst = FLUTTER_ML_DIR / "labels.txt"

    # Tulis labels.txt terlebih dahulu agar langsung sinkron dengan Flutter walau export TFLite tertunda
    class_names = load_class_names(data_yaml_path)
    labels_dst.write_text("\n".join(class_names) + "\n", encoding="utf-8")
    print(f"[INFO] File labels.txt ({len(class_names)} kelas) dibuat di: {labels_dst}")

    prefer_fp16 = quantize.strip().lower() == "fp16"
    print(f"[INFO] Mengekspor model terbaik ({best_pt_path.name}) ke TFLite (quantize={quantize})...")
    best_model = YOLO(str(best_pt_path))

    if os.name == "nt":
        # Ultralytics 8.4+ memblokir format='litert' di Windows, gunakan jalur SavedModel / onnx2tf
        tflite_src = _export_tflite_windows(best_model, best_pt_path, imgsz=imgsz, prefer_fp16=prefer_fp16)
    else:
        quant_val = _map_quantize_arg(quantize)
        export_kwargs: dict[str, object] = {"format": "litert", "imgsz": imgsz}
        if quant_val is not None:
            export_kwargs["quantize"] = quant_val
        if quant_val == 8:
            export_kwargs["data"] = str(data_yaml_path)

        try:
            exported_result = best_model.export(**export_kwargs)
        except Exception as exc:
            if "litert" in str(exc).lower():
                fallback_kwargs: dict[str, object] = {"format": "tflite", "imgsz": imgsz}
                if quant_val == 8:
                    fallback_kwargs["int8"] = True
                    fallback_kwargs["data"] = str(data_yaml_path)
                exported_result = best_model.export(**fallback_kwargs)
            else:
                raise
        tflite_src = resolve_tflite_artifact(exported_result, best_pt_path, prefer_fp16=prefer_fp16)

    shutil.copy2(tflite_src, tflite_dst)
    print(f"[INFO] Model TFLite disalin ke: {tflite_dst}")
    return tflite_dst, labels_dst


def main() -> None:
    parser = argparse.ArgumentParser(description="Training YOLO11n + Auto Export TFLite/LiteRT")
    parser.add_argument("--epochs", type=int, default=50, help="Jumlah epoch training (default: 50).")
    parser.add_argument("--imgsz", type=int, default=416, help="Resolusi citra input training (default: 416).")
    parser.add_argument("--batch", type=int, default=16, help="Ukuran batch training (default: 16).")
    parser.add_argument("--data", type=str, default=str(BASE_DIR / "data.yaml"), help="Path ke file data.yaml.")
    parser.add_argument("--weights", type=str, default="yolo11n.pt", help="Bobot awal model (default: yolo11n.pt).")
    parser.add_argument("--device", type=str, default="", help="Device training, misal '0' untuk GPU atau 'cpu'.")
    parser.add_argument(
        "--workers",
        type=int,
        default=0 if os.name == "nt" else 4,
        help="Jumlah worker DataLoader (default 0 di Windows untuk mencegah WinError 1455 DLL CUDA).",
    )
    parser.add_argument("--project", type=str, default=str(BASE_DIR / "runs" / "detect"), help="Folder penyimpanan hasil run.")
    parser.add_argument("--name", type=str, default="pantrykos_yolo11n", help="Nama eksperimen training.")
    parser.add_argument(
        "--quantize",
        choices=["fp16", "fp32", "w8a32", "int8"],
        default="fp16",
        help="Mode kuantisasi export TFLite (default: fp16 pada jalur Windows onnx2tf).",
    )
    parser.add_argument(
        "--export-only",
        action="store_true",
        help="Lewati training dan langsung export bobot best.pt yang sudah ada.",
    )
    args = parser.parse_args()

    data_yaml_path = Path(args.data)
    if not data_yaml_path.exists():
        raise FileNotFoundError(
            f"File data.yaml tidak ditemukan di {data_yaml_path}. Jalankan prepare_dataset.py terlebih dahulu."
        )

    if args.export_only:
        if args.weights != "yolo11n.pt":
            best_pt_path = Path(args.weights)
        else:
            save_dir = Path(args.project) / args.name
            best_pt_path = save_dir / "weights" / "best.pt"
            if not best_pt_path.exists():
                best_pt_path = save_dir / "weights" / "last.pt"
        if not best_pt_path.exists():
            raise FileNotFoundError(f"Bobot untuk --export-only tidak ditemukan: {best_pt_path}")
        export_to_flutter_assets(best_pt_path, data_yaml_path, imgsz=args.imgsz, quantize=args.quantize)
        return

    print(
        f"[INFO] Memulai training {args.weights} | epochs={args.epochs}, "
        f"imgsz={args.imgsz}, batch={args.batch}, workers={args.workers}"
    )
    model = YOLO(args.weights)

    train_kwargs: dict[str, object] = {
        "data": str(data_yaml_path),
        "epochs": args.epochs,
        "imgsz": args.imgsz,
        "batch": args.batch,
        "workers": args.workers,
        "project": args.project,
        "name": args.name,
        "exist_ok": True,
        "scale": 0.65,
        "mosaic": 1.0,
        "close_mosaic": 5,
        "mixup": 0.1,
    }
    if args.device:
        train_kwargs["device"] = args.device

    # Jalankan fine-tuning arsitektur YOLO11n pada dataset bahan makanan
    model.train(**train_kwargs)

    # Ambil bobot terbaik (best.pt) dari direktori output trainer
    save_dir = Path(model.trainer.save_dir) if getattr(model, "trainer", None) else Path(args.project) / args.name
    best_pt_path = save_dir / "weights" / "best.pt"
    if not best_pt_path.exists():
        fallback_last = save_dir / "weights" / "last.pt"
        if fallback_last.exists():
            best_pt_path = fallback_last
        else:
            raise FileNotFoundError(f"Bobot best.pt maupun last.pt tidak ditemukan di {save_dir / 'weights'}")

    export_to_flutter_assets(best_pt_path, data_yaml_path, imgsz=args.imgsz, quantize=args.quantize)


if __name__ == "__main__":
    main()
