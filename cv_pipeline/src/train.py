"""Modul training YOLO11 (n/s) tangguh untuk multi-objek & low-light + auto-export TFLite dan labels.txt."""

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
    """Membaca urutan nama kelas dari data.yaml agar 100% sinkron dengan labels.txt Flutter."""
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
    """Menemukan file .tflite/.litert hasil export Ultralytics (file langsung atau folder saved_model)."""
    candidate = Path(str(exported_result))
    if candidate.is_file() and candidate.suffix.lower() in {".tflite", ".litert"}:
        name_l = candidate.name.lower()
        if prefer_fp16 and "float32" in name_l:
            fp16_sibling = candidate.with_name(candidate.name.replace("float32", "float16"))
            if fp16_sibling.exists():
                return fp16_sibling
        if not prefer_fp16 and "float16" in name_l:
            fp32_sibling = candidate.with_name(candidate.name.replace("float16", "float32"))
            if fp32_sibling.exists():
                return fp32_sibling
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
    """Jalur export TFLite khusus Windows: SavedModel -> TFLite -> ONNX + onnx2tf fallback."""
    print("[INFO] Windows terdeteksi: mengekspor via SavedModel / TFLite / onnx2tf...")

    # Langkah A: export ke TensorFlow SavedModel (menghasilkan *_float16.tflite & *_float32.tflite)
    try:
        saved_model_result = best_model.export(format="saved_model", imgsz=imgsz)
        return resolve_tflite_artifact(saved_model_result, best_pt_path, prefer_fp16=prefer_fp16)
    except Exception as err_sm:
        print(f"[WARN] Export via format='saved_model' belum menghasilkan .tflite langsung ({err_sm}).")

    # Langkah B: coba langsung format='tflite'
    try:
        tflite_result = best_model.export(format="tflite", imgsz=imgsz, half=prefer_fp16)
        return resolve_tflite_artifact(tflite_result, best_pt_path, prefer_fp16=prefer_fp16)
    except Exception as err_tf:
        print(f"[WARN] Export via format='tflite' gagal ({err_tf}), mencoba ONNX -> onnx2tf...")

    # Langkah C: export ONNX lalu konversi manual dengan modul onnx2tf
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
            "Solusi:\n"
            "1) Pastikan dependensi terpasang: pip install onnx onnxslim onnx2tf tensorflow ai-edge-litert\n"
            f"2) Jalankan ulang: python src/train.py --export-only --imgsz {imgsz}"
        ) from err_onnx2tf


def verify_exported_tflite(tflite_path: Path, expected_num_classes: int) -> None:
    """Memverifikasi tensor input/output model .tflite dan kecocokan jumlah kelas dengan data.yaml."""
    interpreter = None
    backend_name = ""
    try:
        from ai_edge_litert.interpreter import Interpreter as LiteRtInterpreter

        interpreter = LiteRtInterpreter(model_path=str(tflite_path))
        backend_name = "ai_edge_litert"
    except Exception:
        try:
            import tensorflow as tf

            interpreter = tf.lite.Interpreter(model_path=str(tflite_path))
            backend_name = "tensorflow.lite"
        except Exception as err:
            print(f"[WARN] Verifikasi tensor TFLite dilewati (runtime tidak tersedia: {err})")
            return

    interpreter.allocate_tensors()
    in_det = interpreter.get_input_details()[0]
    out_det = interpreter.get_output_details()[0]
    size_mb = tflite_path.stat().st_size / (1024.0 * 1024.0)

    print(
        f"[VERIFY] TFLite ({backend_name}) | Size={size_mb:.2f} MB | "
        f"Input={list(in_det['shape'])} ({in_det['dtype'].__name__}) | "
        f"Output={list(out_det['shape'])} ({out_det['dtype'].__name__})"
    )

    out_shape = list(out_det["shape"])
    if len(out_shape) == 3:
        expected_cols = 4 + expected_num_classes
        if expected_cols not in out_shape[1:] and (5 + expected_num_classes) not in out_shape[1:]:
            print(
                f"[WARN] Dimensi output {out_shape} tidak cocok dengan nc={expected_num_classes} "
                f"(diharapkan 4+nc={expected_cols})."
            )
        else:
            print(f"[VERIFY] Jumlah kelas TFLite cocok 100% dengan data.yaml (nc={expected_num_classes}).")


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

    class_names = load_class_names(data_yaml_path)
    labels_dst.write_text("\n".join(class_names) + "\n", encoding="utf-8")
    print(f"[INFO] File labels.txt ({len(class_names)} kelas) disinkronkan ke: {labels_dst}")

    prefer_fp16 = quantize.strip().lower() == "fp16"
    print(f"[INFO] Mengekspor model terbaik ({best_pt_path.name}) ke TFLite (quantize={quantize}, imgsz={imgsz})...")
    best_model = YOLO(str(best_pt_path))

    if os.name == "nt":
        tflite_src = _export_tflite_windows(best_model, best_pt_path, imgsz=imgsz, prefer_fp16=prefer_fp16)
    else:
        quant_val = _map_quantize_arg(quantize)
        if quantize.strip().lower() in {"fp16", "fp32"}:
            export_kwargs: dict[str, object] = {
                "format": "tflite",
                "imgsz": imgsz,
                "half": prefer_fp16,
            }
            exported_result = best_model.export(**export_kwargs)
        else:
            export_kwargs = {"format": "litert", "imgsz": imgsz}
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
    print(f"[INFO] Model TFLite disalin ke: {tflite_dst} (sumber: {tflite_src.name})")
    verify_exported_tflite(tflite_dst, expected_num_classes=len(class_names))
    return tflite_dst, labels_dst


def main() -> None:
    parser = argparse.ArgumentParser(description="Training YOLO11 (n/s) Tangguh & Export TFLite Flutter")
    parser.add_argument(
        "--model",
        type=str,
        default="yolo11n.pt",
        help="Arsitektur / checkpoint awal YOLO11 (default: yolo11n.pt, misal yolo11s.pt).",
    )
    parser.add_argument(
        "--weights",
        type=str,
        default="",
        help="Alias opsional untuk --model (atau path best.pt saat --export-only).",
    )
    parser.add_argument("--epochs", type=int, default=80, help="Jumlah epoch training (default: 80).")
    parser.add_argument("--patience", type=int, default=20, help="Early stopping patience (default: 20).")
    parser.add_argument("--imgsz", type=int, default=640, help="Resolusi citra input training (default: 640).")
    parser.add_argument("--batch", type=int, default=16, help="Ukuran batch training (default: 16).")
    parser.add_argument("--data", type=str, default=str(BASE_DIR / "data.yaml"), help="Path ke file data.yaml.")
    parser.add_argument("--device", type=str, default="", help="Device training, misal '0' untuk GPU atau 'cpu'.")
    parser.add_argument(
        "--optimizer",
        type=str,
        default="AdamW",
        help="Optimizer training (default: AdamW).",
    )
    parser.add_argument(
        "--lr0",
        type=float,
        default=0.001,
        help="Initial learning rate (default: 0.001 yang stabil untuk AdamW).",
    )
    parser.add_argument(
        "--no-cos-lr",
        action="store_true",
        help="Nonaktifkan cosine learning rate scheduler.",
    )
    parser.add_argument(
        "--workers",
        type=int,
        default=0 if os.name == "nt" else 4,
        help="Jumlah worker DataLoader (default 0 di Windows untuk mencegah WinError 1455 DLL CUDA).",
    )
    parser.add_argument("--project", type=str, default=str(BASE_DIR / "runs" / "detect"), help="Folder penyimpanan hasil run.")
    parser.add_argument(
        "--name",
        type=str,
        default="",
        help="Nama eksperimen training (kosong = otomatis dari nama model, misal pantrykos_yolo11n).",
    )
    parser.add_argument(
        "--quantize",
        choices=["fp16", "fp32", "w8a32", "int8"],
        default="fp16",
        help="Mode presisi/kuantisasi export TFLite (default: fp16).",
    )
    parser.add_argument(
        "--float32",
        action="store_true",
        help="Shortcut untuk export TFLite full float32 tanpa degradasi kuantisasi.",
    )
    parser.add_argument(
        "--export-only",
        action="store_true",
        help="Lewati training dan langsung export bobot best.pt yang sudah ada.",
    )
    args = parser.parse_args()

    model_ref = args.weights.strip() if args.weights.strip() else args.model.strip()
    run_name = args.name.strip() if args.name.strip() else f"pantrykos_{Path(model_ref).stem}"
    quantize_mode = "fp32" if args.float32 else args.quantize

    data_yaml_path = Path(args.data)
    if not data_yaml_path.exists():
        raise FileNotFoundError(
            f"File data.yaml tidak ditemukan di {data_yaml_path}. Jalankan prepare_dataset.py terlebih dahulu."
        )

    if args.export_only:
        if args.weights.strip():
            best_pt_path = Path(args.weights.strip())
        elif args.model.strip() != "yolo11n.pt" and Path(args.model.strip()).exists():
            best_pt_path = Path(args.model.strip())
        else:
            save_dir = Path(args.project) / run_name
            best_pt_path = save_dir / "weights" / "best.pt"
            if not best_pt_path.exists():
                best_pt_path = save_dir / "weights" / "last.pt"
        if not best_pt_path.exists():
            raise FileNotFoundError(f"Bobot untuk --export-only tidak ditemukan: {best_pt_path}")
        export_to_flutter_assets(best_pt_path, data_yaml_path, imgsz=args.imgsz, quantize=quantize_mode)
        return

    cos_lr = not args.no_cos_lr
    print(
        f"[INFO] Memulai training {model_ref} | run={run_name} | epochs={args.epochs}, "
        f"patience={args.patience}, imgsz={args.imgsz}, batch={args.batch}, "
        f"optimizer={args.optimizer}, lr0={args.lr0}, cos_lr={cos_lr}, workers={args.workers}"
    )
    model = YOLO(model_ref)

    train_kwargs: dict[str, object] = {
        "data": str(data_yaml_path),
        "epochs": args.epochs,
        "patience": args.patience,
        "imgsz": args.imgsz,
        "batch": args.batch,
        "workers": args.workers,
        "project": args.project,
        "name": run_name,
        "exist_ok": True,
        "cos_lr": cos_lr,
        "optimizer": args.optimizer,
        "lr0": args.lr0,
        "lrf": 0.01,
        "weight_decay": 0.0005,
        "warmup_epochs": 3.0,
        # Augmentasi tangguh multi-objek, objek kecil, & low-light
        "mosaic": 1.0,
        "close_mosaic": 15,
        "mixup": 0.15,
        "copy_paste": 0.1,
        "scale": 0.75,
        "degrees": 15.0,
        "translate": 0.15,
        "perspective": 0.0005,
        "hsv_h": 0.02,
        "hsv_s": 0.7,
        "hsv_v": 0.6,
        "fliplr": 0.5,
        "erasing": 0.2,
        # Loss balancing untuk menekan false positive background & mempertajam box kecil
        "box": 7.5,
        "cls": 0.8,
        "dfl": 1.5,
    }
    if args.device:
        train_kwargs["device"] = args.device

    model.train(**train_kwargs)

    save_dir = Path(model.trainer.save_dir) if getattr(model, "trainer", None) else Path(args.project) / run_name
    best_pt_path = save_dir / "weights" / "best.pt"
    if not best_pt_path.exists():
        fallback_last = save_dir / "weights" / "last.pt"
        if fallback_last.exists():
            best_pt_path = fallback_last
        else:
            raise FileNotFoundError(f"Bobot best.pt maupun last.pt tidak ditemukan di {save_dir / 'weights'}")

    export_to_flutter_assets(best_pt_path, data_yaml_path, imgsz=args.imgsz, quantize=quantize_mode)


if __name__ == "__main__":
    main()
