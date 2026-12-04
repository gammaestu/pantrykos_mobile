"""Pipeline persiapan & seleksi dataset resep masakan Indonesia (Kaggle CSV -> assets/data/recipes.json).

Fitur utama:
1. Multi-CSV Loader fleksibel (auto-detect kolom, delimiter, encoding, dan kategori).
2. Ekstraksi bahan berbasis NLP ringan + kamus sinonim bahasa Indonesia (`SYNONYM_MAP`)
   yang dipetakan secara presisi ke label YOLO pada `assets/ml/labels.txt`.
3. Seleksi & penyeimbangan resep (`--max-recipes`, default 1000) menggunakan strategi
   rarest-first stratified quota + skor popularitas (`Loves`) dan keragaman kombinasi.
4. Laporan statistik di terminal serta visualisasi `recipes_stats.png`.
"""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
import csv
from dataclasses import dataclass, field
import heapq
import json
import math
from pathlib import Path
import random
import re
import sys
import unicodedata

try:
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    HAS_MATPLOTLIB = True
except ImportError:
    plt = None  # type: ignore[assignment]
    HAS_MATPLOTLIB = False

SCRIPT_DIR = Path(__file__).resolve().parent
CV_PIPELINE_DIR = SCRIPT_DIR.parent
PROJECT_ROOT = CV_PIPELINE_DIR.parent

DEFAULT_INPUT_DIR = CV_PIPELINE_DIR / "datasets" / "raw" / "recipes_csv"
DEFAULT_LABELS_PATH = PROJECT_ROOT / "assets" / "ml" / "labels.txt"
DEFAULT_OUTPUT_PATH = PROJECT_ROOT / "assets" / "data" / "recipes.json"
DEFAULT_STATS_IMG_PATH = CV_PIPELINE_DIR / "outputs" / "dataset_viz" / "recipes_stats.png"

COLUMN_ALIASES: dict[str, tuple[str, ...]] = {
    "title": (
        "title",
        "nama_resep",
        "nama",
        "judul",
        "judul_resep",
        "recipe_name",
        "name",
        "menu",
    ),
    "ingredients": (
        "ingredients",
        "bahan",
        "bahan_bahan",
        "daftar_bahan",
        "komposisi",
        "ingredient",
    ),
    "steps": (
        "steps",
        "langkah",
        "langkah_langkah",
        "cara_membuat",
        "cara_masak",
        "instruksi",
        "directions",
        "instructions",
        "step",
    ),
    "loves": (
        "loves",
        "likes",
        "like",
        "love",
        "suka",
        "rating",
        "favorites",
        "favorit",
        "votes",
    ),
    "url": (
        "url",
        "link",
        "source_url",
        "sumber",
    ),
    "category": (
        "category",
        "kategori",
        "jenis",
        "tag",
        "type",
    ),
}

CATEGORY_KEYWORDS: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("ayam", ("ayam", "bebek", "unggas")),
    ("ikan", ("ikan", "lele", "tuna", "tongkol", "teri", "salmon", "patin", "bandeng", "kakap", "gurame", "nila", "sarden")),
    ("udang", ("udang", "cumi", "kerang", "kepiting", "seafood")),
    ("sapi", ("sapi", "daging", "iga", "buntut", "kornet", "bakso", "rendang", "empal", "rawon")),
    ("kambing", ("kambing", "domba", "gulai", "tongseng", "tengkleng")),
    ("telur", ("telur", "telor", "dadar", "ceplok", "orak", "omelet")),
    ("tempe", ("tempe", "mendoan", "orek", "bacem")),
    ("tahu", ("tahu", "sumedang", "tofu", "sapo")),
    ("mie", ("mie", "mi ", "indomie", "bihun", "kwetiau", "bakmi")),
    ("sayur", ("sayur", "tumis", "oseng", "capcay", "sop", "soto", "lodeh", "bayam", "kangkung", "terong", "pare", "kubis", "wortel", "labu")),
    ("nasi", ("nasi", "nasgor", "bubur", "lontong")),
    ("sambal", ("sambal", "sambel", "balado")),
)

# Kamus sinonim lengkap bahasa Indonesia (dan padanan umum) menuju label YOLO standar.
SYNONYM_MAP: dict[str, list[str]] = {
    "bawang_bombai": [
        "bawang bombai",
        "bawang bombay",
        "bombai",
        "bombay",
        "bw bombai",
        "bw bombay",
        "bwg bombai",
        "bwg bombay",
        "onion",
    ],
    "bawang_merah": [
        "bawang merah",
        "bamer",
        "brambang",
        "bw merah",
        "bwg merah",
        "shallot",
    ],
    "bawang_putih": [
        "bawang putih",
        "baput",
        "bw putih",
        "bwg putih",
        "garlic",
    ],
    "bayam": [
        "bayam",
        "bayem",
        "bayam merah",
        "bayam hijau",
        "spinach",
    ],
    "cabai": [
        "cabai",
        "cabe",
        "cabai merah",
        "cabe merah",
        "cabai rawit",
        "cabe rawit",
        "cabai hijau",
        "cabe hijau",
        "cabe ijo",
        "cabai ijo",
        "cabai keriting",
        "cabe keriting",
        "rawit",
        "cengek",
        "lombok",
        "chili",
        "chilli",
    ],
    "cengkeh": [
        "cengkeh",
        "cengkih",
        "clove",
    ],
    "daun_jeruk": [
        "daun jeruk",
        "daun jeruk purut",
        "jeruk purut",
        "kaffir lime leaf",
    ],
    "daun_salam": [
        "daun salam",
        "bay leaf",
    ],
    "jagung": [
        "jagung",
        "jagung manis",
        "jagung pipil",
        "jagung muda",
        "putren",
        "baby corn",
        "sweet corn",
    ],
    "jahe": [
        "jahe",
        "jahe merah",
        "jahe putih",
        "ginger",
    ],
    "kacang_polong": [
        "kacang polong",
        "polong",
        "kacang kapri",
        "kapri",
        "ercis",
        "green peas",
        "peas",
    ],
    "kapulaga": [
        "kapulaga",
        "kapolaga",
        "cardamom",
    ],
    "kayu_manis": [
        "kayu manis",
        "kayumanis",
        "cinnamon",
    ],
    "kembang_kol": [
        "kembang kol",
        "bunga kol",
        "kubis bunga",
        "cauliflower",
    ],
    "kemiri": [
        "kemiri",
        "kemiri sangrai",
        "candlenut",
    ],
    "kencur": [
        "kencur",
        "cikur",
    ],
    "kentang": [
        "kentang",
        "kentang rebus",
        "kentang goreng",
        "potato",
    ],
    "ketumbar": [
        "ketumbar",
        "tumbar",
        "ketumbar bubuk",
        "coriander",
    ],
    "kornet_kaleng": [
        "kornet",
        "kornet sapi",
        "kornet kaleng",
        "corned beef",
        "pronas",
    ],
    "kubis": [
        "kubis",
        "kol",
        "kol putih",
        "kol ungu",
        "cabbage",
    ],
    "kunyit": [
        "kunyit",
        "kunir",
        "kunyit bubuk",
        "turmeric",
    ],
    "labu": [
        "labu",
        "labu kuning",
        "labu siam",
        "labu parang",
        "waluh",
        "jipang",
        "manisa",
        "pumpkin",
    ],
    "labu_air": [
        "labu air",
        "labu putih",
        "bligo",
        "beligo",
        "bottle gourd",
    ],
    "lada": [
        "lada",
        "merica",
        "lada hitam",
        "lada putih",
        "lada bubuk",
        "merica bubuk",
        "pepper",
    ],
    "lengkuas": [
        "lengkuas",
        "laos",
        "laja",
        "galangal",
    ],
    "mie_instan": [
        "mie instan",
        "mi instan",
        "indomie",
        "mie goreng",
        "mi goreng",
        "mie kuah",
        "mi kuah",
        "mie rebus",
        "mi rebus",
        "mie sedap",
        "mie sedaap",
        "mi sedap",
        "mi sedaap",
        "sarimi",
        "supermi",
        "pop mie",
        "lemonilo",
    ],
    "paprika": [
        "paprika",
        "paprika merah",
        "paprika hijau",
        "paprika kuning",
        "bell pepper",
        "capsicum",
    ],
    "pare": [
        "pare",
        "paria",
        "peria",
        "bitter gourd",
    ],
    "sarden_kaleng": [
        "sarden",
        "ikan sarden",
        "sarden kaleng",
        "sardines",
        "sardine",
    ],
    "saus_sambal": [
        "saus sambal",
        "saos sambal",
        "saus sambel",
        "saos sambel",
        "saus cabe",
        "saos cabe",
        "saus cabai",
        "saos cabai",
        "sambal botol",
        "sambal sachet",
        "chili sauce",
    ],
    "serai": [
        "serai",
        "sereh",
        "sere",
        "batang serai",
        "batang sereh",
        "lemongrass",
    ],
    "sosis": [
        "sosis",
        "sosis ayam",
        "sosis sapi",
        "sosis sonice",
        "sausage",
    ],
    "telur": [
        "telur",
        "telor",
        "telur ayam",
        "telur puyuh",
        "telur bebek",
        "telur asin",
        "kuning telur",
        "putih telur",
        "egg",
    ],
    "tempe": [
        "tempe",
        "tempeh",
        "tempe mendoan",
        "tempe gembus",
        "tempe bacem",
    ],
    "terong": [
        "terong",
        "terung",
        "terong ungu",
        "terong hijau",
        "eggplant",
    ],
    "timun": [
        "timun",
        "mentimun",
        "ketimun",
        "cucumber",
    ],
    "tomat": [
        "tomat",
        "tomat merah",
        "tomat hijau",
        "tomat cherry",
        "tomato",
    ],
    "wortel": [
        "wortel",
        "wortel impor",
        "carrot",
    ],
    # Kelas tambahan umum bila suatu saat masuk ke labels.txt
    "kangkung": ["kangkung", "water spinach"],
    "kecap_manis": ["kecap manis", "kecap bango", "kecap sedap"],
    "saus_tiram": ["saus tiram", "saos tiram", "saori", "oyster sauce"],
    "sawi": ["sawi", "sawi hijau", "sawi putih", "pakcoy", "pokcoy", "caisim", "cesim"],
    "tahu": ["tahu", "tahu putih", "tahu kuning", "tahu sutera", "tofu"],
    "tuna_kaleng": ["tuna kaleng", "ikan tuna kaleng", "canned tuna"],
}

# Aturan disambiguasi per label agar kata pendek tidak memicu false positive.
DISAMBIGUATED_PATTERNS: dict[str, list[str]] = {
    "cabai": [
        r"(?<!saus\s)(?<!saos\s)cab(?:ai|e)(?:\s+(?:merah|rawit|hijau|ijo|keriting|besar|kecil|setan))?",
        r"(?<!saus\s)(?<!saos\s)rawit",
        r"cengek",
        r"lombok",
        r"chill?i",
    ],
    "jagung": [
        r"(?<!tepung\s)(?<!minyak\s)(?<!pati\s)jagung(?:\s+(?:manis|pipil|muda))?",
        r"putren",
        r"baby\s+corn",
        r"sweet\s+corn",
    ],
    "kentang": [
        r"(?<!tepung\s)(?<!pati\s)kentang(?:\s+(?:rebus|goreng))?",
        r"potato",
    ],
    "kubis": [
        r"kubis",
        r"(?<!kembang\s)(?<!bunga\s)kol(?!\s+kaling)(?!ang\s+kaling)(?:\s+(?:putih|ungu))?",
        r"cabbage",
    ],
    "labu": [
        r"labu(?!\s+(?:air|putih))(?:\s+(?:kuning|siam|parang))?",
        r"waluh",
        r"jipang",
        r"manisa",
        r"pumpkin",
    ],
    "telur": [
        r"(?<!mie\s)(?<!mi\s)tel[uo]r(?:\s+(?:ayam|puyuh|bebek|asin))?",
        r"(?:kuning|putih)\s+tel[uo]r",
        r"egg",
    ],
    "tomat": [
        r"(?<!saus\s)(?<!saos\s)(?<!pasta\s)tomat(?:\s+(?:merah|hijau|ceri|cherry))?",
        r"(?<!ketchup\s)tomato",
    ],
}

_STEP_PREFIX_RE = re.compile(
    r"^\s*(?:(?:langkah|step|cara)\s*\d*\s*[:.)-]\s*|\d+\s*[.):-]\s*)",
    flags=re.IGNORECASE,
)
_BULLET_PREFIX_RE = re.compile(r"^\s*[-–—*•]+\s*")
_NON_ALNUM_SPACE_RE = re.compile(r"[^a-z0-9\s]+")
_MULTI_SPACE_RE = re.compile(r"\s+")
_LOVES_NUM_RE = re.compile(r"(\d+(?:[.,]\d+)?)\s*([km])?", flags=re.IGNORECASE)


@dataclass
class RawRecipe:
    """Representasi internal satu resep mentah hasil pembacaan dan pembersihan CSV."""

    name: str
    category: str
    raw_ingredients: list[str]
    steps: list[str]
    loves: int
    source_file: str
    url: str = ""
    matched_labels: list[str] = field(default_factory=list)


@dataclass
class LoadStats:
    """Statistik proses pemuatan dan deduplikasi multi-CSV."""

    files_loaded: int = 0
    total_rows: int = 0
    dropped_empty: int = 0
    dropped_duplicates: int = 0
    file_row_counts: dict[str, int] = field(default_factory=dict)


def normalize_label_key(raw: str) -> str:
    """Menormalisasi nama label/kolom ke snake_case huruf kecil."""
    cleaned = unicodedata.normalize("NFKC", raw).strip().lower()
    cleaned = re.sub(r"[\s\-/]+", "_", cleaned)
    cleaned = re.sub(r"[^a-z0-9_]", "", cleaned)
    return re.sub(r"_+", "_", cleaned).strip("_")


def normalize_title_key(title: str) -> str:
    """Menormalisasi judul resep untuk deteksi duplikasi antar CSV."""
    text = unicodedata.normalize("NFKC", title).lower()
    text = _NON_ALNUM_SPACE_RE.sub(" ", text)
    return _MULTI_SPACE_RE.sub(" ", text).strip()


def normalize_match_text(text: str) -> str:
    """Menormalisasi teks bahan/judul sebelum pencocokan regex kata."""
    cleaned = unicodedata.normalize("NFKC", text).lower()
    cleaned = cleaned.replace("&", " dan ").replace("/", " ")
    cleaned = re.sub(r"[^a-z0-9\s]", " ", cleaned)
    return _MULTI_SPACE_RE.sub(" ", cleaned).strip()


def slugify_id(name: str, used_ids: set[str]) -> str:
    """Membuat ID slug unik berbasis judul resep yang aman untuk bookmark/JSON."""
    base = unicodedata.normalize("NFKD", name).encode("ascii", "ignore").decode("ascii")
    base = re.sub(r"[^a-zA-Z0-9]+", "_", base.lower()).strip("_")
    if not base:
        base = "resep"
    base = base[:64].strip("_") or "resep"

    candidate = base
    suffix = 2
    while candidate in used_ids:
        candidate = f"{base}_{suffix}"
        suffix += 1
    used_ids.add(candidate)
    return candidate


def load_yolo_labels(labels_path: Path) -> list[str]:
    """Membaca daftar kelas YOLO dari `assets/ml/labels.txt`."""
    if not labels_path.exists():
        raise FileNotFoundError(f"File labels.txt tidak ditemukan: {labels_path}")

    labels: list[str] = []
    seen: set[str] = set()
    for line in labels_path.read_text(encoding="utf-8-sig").splitlines():
        lbl = normalize_label_key(line)
        if lbl and lbl not in seen:
            seen.add(lbl)
            labels.append(lbl)

    if not labels:
        raise ValueError(f"File labels.txt kosong: {labels_path}")
    return labels


def _detect_csv_format(csv_path: Path) -> tuple[str, str]:
    """Mendeteksi encoding dan delimiter terbaik untuk satu file CSV."""
    encodings = ("utf-8-sig", "utf-8", "cp1252", "latin-1")
    chosen_enc = "utf-8-sig"
    sample = ""

    for enc in encodings:
        try:
            with csv_path.open("r", encoding=enc, errors="strict", newline="") as fh:
                sample = fh.read(8192)
            chosen_enc = enc
            break
        except UnicodeDecodeError:
            continue
    else:
        chosen_enc = "utf-8-sig"
        with csv_path.open("r", encoding=chosen_enc, errors="replace", newline="") as fh:
            sample = fh.read(8192)

    delimiter = ","
    if sample:
        first_line = sample.splitlines()[0] if sample.splitlines() else sample
        try:
            dialect = csv.Sniffer().sniff(sample, delimiters=",;\t|")
            delimiter = dialect.delimiter
        except csv.Error:
            if first_line.count(";") > first_line.count(","):
                delimiter = ";"
            elif first_line.count("\t") > first_line.count(","):
                delimiter = "\t"

    return chosen_enc, delimiter


def _resolve_columns(fieldnames: list[str] | None) -> dict[str, str]:
    """Memetakan nama kolom asli CSV ke field kanonis secara fleksibel."""
    if not fieldnames:
        return {}

    norm_to_orig: dict[str, str] = {}
    for col in fieldnames:
        if col is None:
            continue
        norm = normalize_label_key(col)
        if norm and norm not in norm_to_orig:
            norm_to_orig[norm] = col

    mapping: dict[str, str] = {}
    for canonical, aliases in COLUMN_ALIASES.items():
        for alias in aliases:
            if alias in norm_to_orig:
                mapping[canonical] = norm_to_orig[alias]
                break
        if canonical in mapping:
            continue
        # Pencocokan substring ringan jika header memiliki imbuhan (mis. "recipe_title_id")
        for norm_col, orig_col in norm_to_orig.items():
            if any(alias in norm_col for alias in aliases):
                mapping[canonical] = orig_col
                break
    return mapping


def _parse_loves(raw_value: object) -> int:
    """Mengonversi nilai popularitas (Loves/Likes) menjadi integer >= 0."""
    if raw_value is None:
        return 0
    text = str(raw_value).strip()
    if not text:
        return 0

    # Handle integer bertitik/koma ribuan sederhana seperti "1,250"
    if re.fullmatch(r"\d{1,3}(?:[.,]\d{3})+", text):
        digits = re.sub(r"[.,]", "", text)
        return int(digits)

    match = _LOVES_NUM_RE.search(text)
    if not match:
        return 0

    num_str = match.group(1).replace(",", ".")
    unit = (match.group(2) or "").lower()
    try:
        val = float(num_str)
    except ValueError:
        return 0

    if unit == "k":
        val *= 1_000
    elif unit == "m":
        val *= 1_000_000
    return max(0, int(round(val)))


def _infer_category(raw_category: str, csv_stem: str, title: str) -> str:
    """Menentukan kategori masakan dari kolom CSV, nama file, atau kata kunci judul."""
    cat = normalize_label_key(raw_category)
    if cat and cat not in {"none", "null", "nan", "unknown"}:
        return cat

    stem = csv_stem.lower()
    stem = re.sub(r"^(?:dataset|resep|recipes?|indonesia|indonesian)[_-]+", "", stem)
    stem = re.sub(r"[_-]+(?:dataset|resep|recipes?)$", "", stem)
    stem_clean = normalize_label_key(stem)
    generic_stems = {"recipes", "recipe", "resep", "data", "dataset", "indonesian_food", "food"}
    if stem_clean and stem_clean not in generic_stems:
        return stem_clean

    title_lower = f" {title.lower()} "
    for category_name, keywords in CATEGORY_KEYWORDS:
        if any(kw in title_lower for kw in keywords):
            return category_name
    return "lainnya"


def _split_and_clean_items(raw_text: str, *, is_steps: bool) -> list[str]:
    """Memecah string bahan atau langkah (`--`, newline, atau `;`) menjadi list rapi."""
    text = unicodedata.normalize("NFKC", raw_text).strip()
    if not text:
        return []

    # Normalisasi pemisah `--` (termasuk variasi spasi di sekitarnya) dan newline.
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    normalized = re.sub(r"\s*--+\s*", "\n", normalized)
    chunks = normalized.split("\n")

    # Fallback bila dataset memakai ';' atau '|' sebagai pemisah utama dalam 1 baris.
    if len(chunks) == 1:
        if ";" in normalized:
            chunks = normalized.split(";")
        elif "|" in normalized:
            chunks = normalized.split("|")

    cleaned_items: list[str] = []
    for chunk in chunks:
        item = chunk.strip()
        if not item:
            continue
        item = _BULLET_PREFIX_RE.sub("", item)
        if is_steps:
            item = _STEP_PREFIX_RE.sub("", item)
        item = _MULTI_SPACE_RE.sub(" ", item).strip(" \t-–—")
        # Buang fragmen yang hanya tanda baca atau terlalu pendek tanpa huruf/angka.
        if not item or not re.search(r"[a-zA-Z0-9]", item):
            continue
        cleaned_items.append(item)
    return cleaned_items


def load_recipes_from_csv_dir(input_dir: Path) -> tuple[list[RawRecipe], LoadStats]:
    """Membaca seluruh file `.csv` di `input_dir`, membersihkan, dan mendeduplikasi resep."""
    if not input_dir.exists():
        raise FileNotFoundError(
            f"Direktori dataset CSV tidak ditemukan: {input_dir}\n"
            "Pastikan file .csv sudah diletakkan di folder tersebut."
        )

    csv_files = sorted(input_dir.glob("*.csv"))
    if not csv_files:
        raise FileNotFoundError(f"Tidak ada file .csv di dalam {input_dir}")

    # Aman di Windows 64-bit agar tidak memicu OverflowError pada sys.maxsize.
    csv.field_size_limit(min(sys.maxsize, 2**31 - 1))

    stats = LoadStats(files_loaded=len(csv_files))
    dedup_map: dict[str, RawRecipe] = {}

    for csv_path in csv_files:
        encoding, delimiter = _detect_csv_format(csv_path)
        file_rows = 0

        with csv_path.open("r", encoding=encoding, errors="replace", newline="") as fh:
            reader = csv.DictReader(fh, delimiter=delimiter)
            col_map = _resolve_columns(reader.fieldnames)

            missing_required = [
                req for req in ("title", "ingredients", "steps") if req not in col_map
            ]
            if missing_required:
                print(
                    f"[WARN] Melewati '{csv_path.name}': kolom wajib tidak ditemukan "
                    f"({', '.join(missing_required)}). Header terdeteksi: {reader.fieldnames}"
                )
                continue

            for row in reader:
                file_rows += 1
                stats.total_rows += 1

                title = _MULTI_SPACE_RE.sub(
                    " ",
                    unicodedata.normalize("NFKC", str(row.get(col_map["title"]) or "")),
                ).strip()
                raw_ing_text = str(row.get(col_map["ingredients"]) or "")
                raw_steps_text = str(row.get(col_map["steps"]) or "")

                if not title or not raw_ing_text.strip() or not raw_steps_text.strip():
                    stats.dropped_empty += 1
                    continue

                ingredients_list = _split_and_clean_items(raw_ing_text, is_steps=False)
                steps_list = _split_and_clean_items(raw_steps_text, is_steps=True)
                if not ingredients_list or not steps_list:
                    stats.dropped_empty += 1
                    continue

                loves = _parse_loves(row.get(col_map["loves"])) if "loves" in col_map else 0
                raw_cat = str(row.get(col_map["category"]) or "") if "category" in col_map else ""
                url = str(row.get(col_map["url"]) or "").strip() if "url" in col_map else ""
                category = _infer_category(raw_cat, csv_path.stem, title)

                recipe = RawRecipe(
                    name=title,
                    category=category,
                    raw_ingredients=ingredients_list,
                    steps=steps_list,
                    loves=loves,
                    source_file=csv_path.name,
                    url=url,
                )

                title_key = normalize_title_key(title)
                if not title_key:
                    stats.dropped_empty += 1
                    continue

                existing = dedup_map.get(title_key)
                if existing is None:
                    dedup_map[title_key] = recipe
                else:
                    stats.dropped_duplicates += 1
                    new_score = (recipe.loves, len(recipe.raw_ingredients) + len(recipe.steps))
                    old_score = (existing.loves, len(existing.raw_ingredients) + len(existing.steps))
                    if new_score > old_score:
                        dedup_map[title_key] = recipe

        stats.file_row_counts[csv_path.name] = file_rows

    return list(dedup_map.values()), stats


def _generate_auto_synonyms(label: str) -> list[str]:
    """Membuat sinonim otomatis untuk label baru di labels.txt yang belum ada di SYNONYM_MAP."""
    spaced = label.replace("_", " ").strip()
    candidates = [spaced]
    if "_" in label:
        candidates.append(label.replace("_", "-"))
    for suffix in ("_kaleng", "_bubuk", "_segar", "_kering"):
        if label.endswith(suffix):
            base = label[: -len(suffix)].replace("_", " ").strip()
            if base and len(base) >= 4:
                candidates.append(base)
    return list(dict.fromkeys(c for c in candidates if c))


def build_label_matchers(labels: list[str]) -> dict[str, re.Pattern[str]]:
    """Menyusun pola regex terkompilasi dengan batas kata untuk setiap label YOLO."""
    compiled: dict[str, re.Pattern[str]] = {}

    for label in labels:
        if label in DISAMBIGUATED_PATTERNS:
            fragments = list(DISAMBIGUATED_PATTERNS[label])
            # Tambahkan sinonim tambahan dari SYNONYM_MAP yang belum terwakili secara eksplisit.
            for syn in SYNONYM_MAP.get(label, []):
                norm_syn = normalize_match_text(syn)
                if not norm_syn:
                    continue
                if label == "kubis" and norm_syn == "kol":
                    continue
                if label == "labu" and norm_syn == "labu":
                    continue
                if label in {"cabai", "tomat", "telur", "jagung", "kentang"} and len(norm_syn.split()) == 1:
                    continue
                fragments.append(re.escape(norm_syn))
        else:
            raw_syns = SYNONYM_MAP.get(label) or _generate_auto_synonyms(label)
            fragments = []
            for syn in raw_syns:
                norm_syn = normalize_match_text(syn)
                if norm_syn:
                    fragments.append(re.escape(norm_syn))

        unique_fragments = list(dict.fromkeys(fragments))
        # Gunakan batas huruf ASCII agar tidak mencocokkan potongan kata (mis. 'kol' dalam 'kolak').
        pattern_str = "|".join(f"(?<![a-z]){frag}(?![a-z])" for frag in unique_fragments)
        compiled[label] = re.compile(pattern_str, flags=re.IGNORECASE)

    return compiled


def match_recipe_labels(
    recipes: list[RawRecipe],
    labels: list[str],
    matchers: dict[str, re.Pattern[str]],
) -> tuple[list[RawRecipe], Counter[str]]:
    """Mencocokkan bahan tiap resep terhadap daftar kelas YOLO di `labels.txt`."""
    matched_recipes: list[RawRecipe] = []
    raw_label_counts: Counter[str] = Counter()

    for recipe in recipes:
        # Gabungkan judul + daftar bahan agar bahan utama pada judul tetap tertangkap,
        # sembari menghindari noise catatan opsional di bagian langkah memasak.
        searchable = normalize_match_text(
            f"{recipe.name} " + " ".join(recipe.raw_ingredients)
        )
        hits = [lbl for lbl in labels if matchers[lbl].search(searchable)]
        if not hits:
            continue

        recipe.matched_labels = hits
        matched_recipes.append(recipe)
        for lbl in hits:
            raw_label_counts[lbl] += 1

    return matched_recipes, raw_label_counts


def select_balanced_recipes(
    candidates: list[RawRecipe],
    labels: list[str],
    max_recipes: int,
    min_per_label: int,
    seed: int,
) -> list[RawRecipe]:
    """Memilih hingga `max_recipes` resep dengan keseimbangan antar-label YOLO, keragaman kombinasi, dan Loves tinggi."""
    if max_recipes <= 0 or len(candidates) <= max_recipes:
        return sorted(
            candidates,
            key=lambda r: (-r.loves, -len(r.matched_labels), r.name.lower()),
        )

    rng = random.Random(seed)
    n_candidates = len(candidates)

    # Indeks balik: label -> daftar indeks resep kandidat
    label_to_indices: dict[str, list[int]] = defaultdict(list)
    for idx, recipe in enumerate(candidates):
        for lbl in recipe.matched_labels:
            label_to_indices[lbl].append(idx)

    active_labels = [lbl for lbl in labels if label_to_indices[lbl]]
    # Urutkan dari label paling langka agar kuotanya diamankan lebih dulu.
    labels_by_rarity = sorted(active_labels, key=lambda l: len(label_to_indices[l]))

    # Sesuaikan target minimum agar total kuota awal tidak melebihi max_recipes secara ekstrem.
    effective_min = min_per_label
    if active_labels:
        effective_min = max(1, min(min_per_label, max(1, (max_recipes * 2) // len(active_labels))))

    selected_indices: list[int] = []
    selected_set: set[int] = set()
    label_counts: Counter[str] = Counter()
    category_counts: Counter[str] = Counter()
    combo_counts: Counter[tuple[str, ...]] = Counter()

    # Pra-hitung nilai populer tiap kandidat
    pop_scores = [math.log1p(r.loves) for r in candidates]
    richness_scores = [0.45 * min(len(r.matched_labels), 8) for r in candidates]
    step_bonus = [0.6 if len(r.steps) >= 2 else 0.0 for r in candidates]

    # Fase 1: Penuhi kuota minimum tiap kelas dimulai dari kelas paling langka.
    for target_label in labels_by_rarity:
        if len(selected_indices) >= max_recipes:
            break

        pool = label_to_indices[target_label]
        while label_counts[target_label] < effective_min and len(selected_indices) < max_recipes:
            best_idx = -1
            best_score = -1e18

            for idx in pool:
                if idx in selected_set:
                    continue
                rec = candidates[idx]
                underfilled_hits = sum(
                    1 for l in rec.matched_labels if label_counts[l] < effective_min
                )
                combo_key = tuple(rec.matched_labels)
                score = (
                    2.0 * pop_scores[idx]
                    + 3.0 * underfilled_hits
                    + richness_scores[idx]
                    + step_bonus[idx]
                    + 1.5 / (1.0 + category_counts[rec.category])
                    + 1.2 / (1.0 + combo_counts[combo_key])
                    + rng.random() * 1e-6
                )
                if score > best_score:
                    best_score = score
                    best_idx = idx

            if best_idx == -1:
                break

            selected_set.add(best_idx)
            selected_indices.append(best_idx)
            picked = candidates[best_idx]
            for l in picked.matched_labels:
                label_counts[l] += 1
            category_counts[picked.category] += 1
            combo_counts[tuple(picked.matched_labels)] += 1

    # Fase 2: Isi sisa slot hingga `max_recipes` memakai lazy max-heap untuk skor marginal cepat (O(N log N)).
    if len(selected_indices) < max_recipes:
        def marginal_score(idx: int) -> float:
            rec = candidates[idx]
            rarity_boost = sum(1.0 / (1.0 + label_counts[l]) for l in rec.matched_labels)
            combo_key = tuple(rec.matched_labels)
            return (
                1.8 * pop_scores[idx]
                + 4.0 * rarity_boost
                + richness_scores[idx]
                + step_bonus[idx]
                + 1.5 / (1.0 + category_counts[rec.category])
                + 1.5 / (1.0 + combo_counts[combo_key])
            )

        heap: list[tuple[float, int, int]] = []
        for idx in range(n_candidates):
            if idx not in selected_set:
                heapq.heappush(heap, (-marginal_score(idx), -candidates[idx].loves, idx))

        while len(selected_indices) < max_recipes and heap:
            neg_cached_score, _, idx = heapq.heappop(heap)
            if idx in selected_set:
                continue

            fresh_score = marginal_score(idx)
            # Jika heap masih punya elemen dengan batas atas lebih tinggi, re-push skor terbaru.
            if heap and fresh_score + 1e-9 < -heap[0][0]:
                heapq.heappush(heap, (-fresh_score, -candidates[idx].loves, idx))
                continue

            selected_set.add(idx)
            selected_indices.append(idx)
            picked = candidates[idx]
            for l in picked.matched_labels:
                label_counts[l] += 1
            category_counts[picked.category] += 1
            combo_counts[tuple(picked.matched_labels)] += 1

    selected = [candidates[idx] for idx in selected_indices]
    selected.sort(key=lambda r: (-r.loves, -len(r.matched_labels), r.name.lower()))
    return selected


def build_json_payload(selected: list[RawRecipe]) -> list[dict[str, object]]:
    """Menyusun struktur JSON final yang kompatibel dengan Flutter `RecipeMatcher` & skema baru."""
    used_ids: set[str] = set()
    payload: list[dict[str, object]] = []

    for rec in selected:
        recipe_id = slugify_id(rec.name, used_ids)
        payload.append(
            {
                "id": recipe_id,
                "name": rec.name,
                "category": rec.category,
                # Dipertahankan agar tetap 100% kompatibel dengan `RecipeTemplate.fromJson` di Flutter.
                "ingredients": rec.matched_labels,
                "matched_labels": rec.matched_labels,
                "raw_ingredients": rec.raw_ingredients,
                "steps": rec.steps,
                "loves": rec.loves,
            }
        )
    return payload


def print_statistics(
    *,
    load_stats: LoadStats,
    dedup_count: int,
    matched_pool_count: int,
    selected: list[RawRecipe],
    labels: list[str],
    raw_label_counts: Counter[str],
    output_path: Path,
    json_size_bytes: int,
) -> Counter[str]:
    """Mencetak ringkasan proses dan tabel distribusi label YOLO di terminal."""
    selected_label_counts: Counter[str] = Counter()
    category_counts: Counter[str] = Counter()
    for rec in selected:
        category_counts[rec.category] += 1
        for lbl in rec.matched_labels:
            selected_label_counts[lbl] += 1

    size_kb = json_size_bytes / 1024.0
    print("\n" + "=" * 78)
    print("RINGKASAN PERSIAPAN DATASET RESEP PANTRYKOS")
    print("=" * 78)
    print(f"File CSV terbaca       : {load_stats.files_loaded}")
    print(f"Total baris mentah     : {load_stats.total_rows:,}")
    print(f"Dibuang (kosong/rusak) : {load_stats.dropped_empty:,}")
    print(f"Dibuang (duplikat)     : {load_stats.dropped_duplicates:,}")
    print(f"Resep unik bersih      : {dedup_count:,}")
    print(f"Lolos match labels.txt : {matched_pool_count:,}")
    print(f"Resep terpilih (final) : {len(selected):,}")
    print(f"Output JSON            : {output_path} ({size_kb:.1f} KB)")

    print("\nDistribusi Kategori Terpilih:")
    cat_line = ", ".join(f"{cat}: {cnt}" for cat, cnt in category_counts.most_common())
    print(f"  {cat_line}")

    print("\nDistribusi Jumlah Resep per Label YOLO:")
    print(f"{'Label':<18} | {'Raw Match':>9} | {'Terpilih':>8} | {'% Pool':>7} | Grafik")
    print("-" * 78)

    max_sel = max((selected_label_counts[l] for l in labels), default=1) or 1
    low_labels: list[tuple[str, int]] = []
    for lbl in sorted(labels, key=lambda x: (-selected_label_counts[x], x)):
        raw_cnt = raw_label_counts[lbl]
        sel_cnt = selected_label_counts[lbl]
        pct = (sel_cnt / len(selected) * 100.0) if selected else 0.0
        bar_len = int(round((sel_cnt / max_sel) * 24))
        bar = "#" * bar_len
        print(f"{lbl:<18} | {raw_cnt:>9,} | {sel_cnt:>8,} | {pct:>6.1f}% | {bar}")
        if sel_cnt < 10:
            low_labels.append((lbl, sel_cnt))

    if low_labels:
        summary = ", ".join(f"{lbl} ({cnt})" for lbl, cnt in low_labels)
        print(f"\n[INFO] Label dengan cakupan < 10 resep di dataset CSV: {summary}")
    print("=" * 78)
    return selected_label_counts


def save_stats_chart(
    *,
    stats_img_path: Path,
    labels: list[str],
    selected: list[RawRecipe],
    selected_label_counts: Counter[str],
    raw_label_counts: Counter[str],
) -> None:
    """Menyimpan visualisasi distribusi label, keragaman bahan, dan kategori ke PNG."""
    if not HAS_MATPLOTLIB or plt is None:
        print("[WARN] matplotlib tidak tersedia; melewati pembuatan recipes_stats.png.")
        return

    stats_img_path.parent.mkdir(parents=True, exist_ok=True)

    sorted_labels = sorted(labels, key=lambda l: (selected_label_counts[l], raw_label_counts[l], l))
    counts = [selected_label_counts[l] for l in sorted_labels]
    colors = ["#E07A5F" if c < 15 else "#3D5A80" if c < 50 else "#2A9D8F" for c in counts]

    label_len_dist = Counter(len(r.matched_labels) for r in selected)
    cat_dist = Counter(r.category for r in selected).most_common(10)

    fig = plt.figure(figsize=(15, 10), dpi=150)
    gs = fig.add_gridspec(2, 2, width_ratios=[1.55, 1.0], hspace=0.35, wspace=0.28)

    # Panel kiri: distribusi semua label YOLO
    ax_left = fig.add_subplot(gs[:, 0])
    y_pos = list(range(len(sorted_labels)))
    bars = ax_left.barh(y_pos, counts, color=colors, edgecolor="none", height=0.75)
    ax_left.set_yticks(y_pos)
    ax_left.set_yticklabels(sorted_labels, fontsize=8.5)
    ax_left.set_xlabel("Jumlah Resep Terpilih", fontsize=10)
    ax_left.set_title(
        f"Distribusi Label YOLO pada {len(selected):,} Resep Terpilih",
        fontsize=11.5,
        fontweight="bold",
        pad=10,
    )
    ax_left.grid(axis="x", linestyle="--", alpha=0.35)
    ax_left.set_axisbelow(True)

    mean_cnt = sum(counts) / len(counts) if counts else 0.0
    ax_left.axvline(mean_cnt, color="#264653", linestyle="--", linewidth=1.2, label=f"Rata-rata ({mean_cnt:.1f})")
    ax_left.legend(loc="lower right", fontsize=8.5)

    max_x = max(counts, default=1) or 1
    ax_left.set_xlim(0, max_x * 1.15)
    for bar, cnt in zip(bars, counts):
        ax_left.text(
            cnt + max_x * 0.015,
            bar.get_y() + bar.get_height() / 2,
            f"{cnt}",
            va="center",
            ha="left",
            fontsize=8,
            color="#222222",
        )

    # Panel kanan atas: distribusi jumlah label YOLO per resep
    ax_top = fig.add_subplot(gs[0, 1])
    k_vals = sorted(label_len_dist.keys())
    k_counts = [label_len_dist[k] for k in k_vals]
    ax_top.bar([str(k) for k in k_vals], k_counts, color="#457B9D", width=0.65)
    ax_top.set_xlabel("Jumlah Label YOLO per Resep", fontsize=9.5)
    ax_top.set_ylabel("Jumlah Resep", fontsize=9.5)
    ax_top.set_title("Keragaman Bahan Terdeteksi per Resep", fontsize=11, fontweight="bold", pad=8)
    ax_top.grid(axis="y", linestyle="--", alpha=0.35)
    ax_top.set_axisbelow(True)
    for idx, cnt in enumerate(k_counts):
        ax_top.text(idx, cnt + max(k_counts, default=1) * 0.02, str(cnt), ha="center", va="bottom", fontsize=8)

    # Panel kanan bawah: distribusi kategori masakan
    ax_bot = fig.add_subplot(gs[1, 1])
    cat_names = [c[0] for c in reversed(cat_dist)]
    cat_vals = [c[1] for c in reversed(cat_dist)]
    cat_bars = ax_bot.barh(cat_names, cat_vals, color="#E9C46A", height=0.65)
    ax_bot.set_xlabel("Jumlah Resep", fontsize=9.5)
    ax_bot.set_title("Top Kategori Masakan Terpilih", fontsize=11, fontweight="bold", pad=8)
    ax_bot.grid(axis="x", linestyle="--", alpha=0.35)
    ax_bot.set_axisbelow(True)
    max_cat = max(cat_vals, default=1) or 1
    ax_bot.set_xlim(0, max_cat * 1.18)
    for bar, cnt in zip(cat_bars, cat_vals):
        ax_bot.text(
            cnt + max_cat * 0.02,
            bar.get_y() + bar.get_height() / 2,
            str(cnt),
            va="center",
            ha="left",
            fontsize=8.5,
        )

    fig.suptitle(
        "PantryKos Recipe Dataset Preparation Report",
        fontsize=14,
        fontweight="bold",
        y=0.98,
    )
    fig.savefig(stats_img_path, bbox_inches="tight", dpi=150)
    plt.close(fig)
    print(f"[INFO] Grafik statistik disimpan ke: {stats_img_path}")


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    """Mem-parsing argumen CLI."""
    parser = argparse.ArgumentParser(
        description="Memproses multi-CSV resep Kaggle menjadi assets/data/recipes.json yang terpetakan ke labels.txt YOLO."
    )
    parser.add_argument(
        "--input-dir",
        type=Path,
        default=DEFAULT_INPUT_DIR,
        help=f"Folder sumber file .csv resep (default: {DEFAULT_INPUT_DIR})",
    )
    parser.add_argument(
        "--labels",
        type=Path,
        default=DEFAULT_LABELS_PATH,
        help=f"Path ke labels.txt YOLO (default: {DEFAULT_LABELS_PATH})",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=DEFAULT_OUTPUT_PATH,
        help=f"Path file output recipes.json (default: {DEFAULT_OUTPUT_PATH})",
    )
    parser.add_argument(
        "--stats-img",
        type=Path,
        default=DEFAULT_STATS_IMG_PATH,
        help=f"Path output grafik statistik PNG (default: {DEFAULT_STATS_IMG_PATH})",
    )
    parser.add_argument(
        "--max-recipes",
        type=int,
        default=1000,
        help="Jumlah maksimum resep yang disimpan ke recipes.json (default: 1000)",
    )
    parser.add_argument(
        "--min-per-label",
        type=int,
        default=35,
        help="Target minimum kuota resep per kelas YOLO sebelum pengisian sisa slot (default: 35)",
    )
    parser.add_argument(
        "--pretty",
        action="store_true",
        help="Simpan JSON dengan indentasi rapi (default: format compact untuk ukuran asset minimal)",
    )
    parser.add_argument(
        "--seed",
        type=int,
        default=42,
        help="Random seed untuk tie-breaking deterministik (default: 42)",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)

    labels = load_yolo_labels(args.labels.resolve())
    print(f"[INFO] Memuat {len(labels)} kelas YOLO dari {args.labels.resolve()}")

    raw_recipes, load_stats = load_recipes_from_csv_dir(args.input_dir.resolve())
    print(
        f"[INFO] Terbaca {load_stats.total_rows:,} baris dari {load_stats.files_loaded} file CSV "
        f"-> {len(raw_recipes):,} resep unik valid."
    )

    matchers = build_label_matchers(labels)
    matched_recipes, raw_label_counts = match_recipe_labels(raw_recipes, labels, matchers)
    if not matched_recipes:
        print("[ERROR] Tidak ada satu pun resep yang cocok dengan labels.txt.", file=sys.stderr)
        return 1

    selected = select_balanced_recipes(
        candidates=matched_recipes,
        labels=labels,
        max_recipes=args.max_recipes,
        min_per_label=args.min_per_label,
        seed=args.seed,
    )

    payload = build_json_payload(selected)
    output_path = args.output.resolve()
    output_path.parent.mkdir(parents=True, exist_ok=True)

    if args.pretty:
        json_text = json.dumps(payload, ensure_ascii=False, indent=2)
    else:
        json_text = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))

    output_path.write_text(json_text, encoding="utf-8")
    json_size_bytes = output_path.stat().st_size

    selected_label_counts = print_statistics(
        load_stats=load_stats,
        dedup_count=len(raw_recipes),
        matched_pool_count=len(matched_recipes),
        selected=selected,
        labels=labels,
        raw_label_counts=raw_label_counts,
        output_path=output_path,
        json_size_bytes=json_size_bytes,
    )

    save_stats_chart(
        stats_img_path=args.stats_img.resolve(),
        labels=labels,
        selected=selected,
        selected_label_counts=selected_label_counts,
        raw_label_counts=raw_label_counts,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
