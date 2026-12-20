"""Build a compact long-film index from validated, hash-free public directory records."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import unicodedata

ROOT = Path(__file__).resolve().parents[1] / "content"
STATIONS = ROOT / "stations"
BITS = {"2160p": 8, "1440p": 4, "1080p": 2, "720p": 1}


def read(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def key(value):
    return "".join(c for c in unicodedata.normalize("NFKC", value).lower() if c.isalnum())


def tier(source):
    w, h = source.get("width", 0), source.get("height", 0)
    if w >= 3840 or h >= 2160:
        return 2160
    if h >= 1440:
        return 1440
    if w >= 1920 or h >= 1072:
        return 1080
    return 720 if w >= 1280 or h >= 720 else 0


def inventory():
    titles, measured = {}, {}
    for row in read(STATIONS / "quality.json"):
        k = row["title"], row["year"]
        if row["seconds"] >= 3600:
            measured[k] = max(measured.get(k, 0), tier(row))
    for path in [ROOT / (n + ".json") for n in ("discover", "classics", "modern", "commons", "films")] + [
            STATIONS / (n + ".json") for n in ("recent-archive", "recent-world", "recent-docs", "world", "documentaries")]:
        for f in read(path):
            if not f.get("originalTitle") or f.get("durationSeconds", 0) < 3600:
                continue
            titles.setdefault((key(f["originalTitle"]), f["year"]), f)
            k = f["title"], f["year"]
            for s in f.get("sources", []):
                if abs(s.get("durationSeconds", 0) - f["durationSeconds"]) <= max(60, f["durationSeconds"] // 20):
                    measured[k] = max(measured.get(k, 0), tier(s))
    return titles, measured


def build(rows, labels):
    titles, measured = inventory()
    found, names = {}, set()
    rejected = re.compile(r"(?i)\b(?:trailer|teaser|sample|featurette|S\d{1,2}E\d{1,3})\b|://|\\|[\x00-\x1f]")
    for row in rows:
        imdb, original = row["imdb"], row["originalTitle"].strip()
        year, minutes = row["year"], row["runtime"]
        name = key(original), year
        if (not re.fullmatch(r"tt[0-9]{7,10}", imdb) or not 60 <= minutes <= 600
                or not 1888 <= year <= 2026 or not 1 <= len(original) <= 110
                or not name[0] or rejected.search(original) or original.startswith(("/", "www.")) or re.match(r"^[A-Za-z]:", original) or ("?" in original and "=" in original)):
            continue
        mask = sum(BITS[g] for g in set(row["qualities"]) if g in BITS)
        if not mask or imdb in found or name in names:
            continue
        f = titles.get(name)
        if f and abs(f["durationSeconds"] - minutes * 60) > max(180, f["durationSeconds"] // 20):
            f = None
        local = f["title"] if f else labels.get(imdb, "")
        if rejected.search(local) or not key(local) or ("?" in local and "=" in local) or local.startswith("/"):
            local = ""
        old = measured.get((local, year), 0)
        if not ((old == 1080 and mask & 12) or (old == 720 and mask & 14)):
            old = 0
        # Preserve popularity order within each priority group.
        found[imdb] = [imdb, original, local, year, minutes, mask, old]
        names.add(name)
    return sorted(found.values(), key=lambda r: (not r[6], r[3] < 2021, not r[5] & 8, not r[2]))


def verify(data):
    assert len({r[0] for r in data}) == len(data) > 0
    assert len({(key(r[1]), r[3]) for r in data}) == len(data)
    assert all(re.fullmatch(r"tt[0-9]{7,10}", r[0]) and len(r) == 7 and 60 <= r[4] <= 600 and
               0 < r[5] <= 15 and r[6] in (0, 720, 1080) for r in data)
    print(len(data), "features", {g: sum(bool(r[5] & bit) for r in data) for g, bit in BITS.items()})
    print("Upgrades by previous grade", Counter(r[6] for r in data if r[6]))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--from-json", type=Path, help="Validated YTS metadata export")
    parser.add_argument("--names", type=Path, help="Chinese Wikidata labels by IMDb ID")
    parser.add_argument("--out", type=Path, default=STATIONS / "bt-features.json")
    args = parser.parse_args()
    if args.from_json:
        records = build(read(args.from_json), read(args.names) if args.names else {})
        verify(records)
        lines = [json.dumps(r, ensure_ascii=False, separators=(",", ":")) for r in records]
        raw = "[\n" + ",\n".join(lines) + "\n]\n"
        assert len(raw.encode()) < 8 << 20
        args.out.write_text(raw, encoding="utf-8", newline="\n")
    else:
        verify(read(args.out))
