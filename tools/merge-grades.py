"""Merge three-point HLS audit observations into the measured station catalog."""
import argparse
from collections import Counter
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / "content"
FILE = ROOT / "stations" / "quality.json"


def data(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def tier(row):
    w, h = row["width"], row["height"]
    if not 0 < w <= 16384 or not 0 < h <= 16384 or w >= 7680 or h >= 4320:
        return 0
    if w >= 3840 or h >= 2160:
        return 2160
    if h >= 1440:
        return 1440
    if w >= 1920 or h >= 1072:
        return 1080
    return 720 if w >= 1280 or h >= 720 else 0


def parse(line):
    entry = json.loads(line)
    if entry.get("status") in {"review_hd", "lower_or_other_tier"}:
        info = entry["sample"]
        sizes = info["sizes"]
        if len(sizes) != 3 or len(set(sizes)) != 1 or not sizes[0]:
            return
        w, h = map(int, sizes[0].split("x"))
        return dict(site=entry["site"], title=entry["Title"], year=entry["Year"],
                    width=w, height=h, seconds=info["seconds"])
    if entry.get("status") == "ok" and entry.get("consistent") is True:
        return dict(site=entry["site"], title=entry["title"], year=entry["Year"],
                    width=entry["width"], height=entry["height"], seconds=entry["seconds"])


def merge(files, write):
    films = {(f["title"], f["year"]): f["durationSeconds"] for f in data(ROOT / "discover.json")}
    sites = {r["name"] for r in data(ROOT / "sources.json")}
    catalog = data(FILE)
    seen = {(r["site"], r["title"], r["year"], tier(r)) for r in catalog}
    original = {(r["title"], r["year"], tier(r)) for r in catalog}
    for path in files:
        for line in path.read_text(encoding="utf-8-sig").splitlines():
            if not line.strip() or not (row := parse(line)):
                continue
            key = row["title"], row["year"]
            actual, expected = row["seconds"], films.get(key, 0)
            if min(actual, expected) < 3600 or abs(actual - expected) > max(60, min(actual, expected) // 20):
                continue
            site = row["site"]
            quality = tier(row)
            if site not in sites or not quality or (site, *key, quality) in seen:
                continue
            seen.add((site, *key, quality))
            catalog.append(row)
    final = {(r["title"], r["year"], tier(r)) for r in catalog}
    print("rows", len(catalog), "films", len({r[:2] for r in final}),
          "new grades", Counter(r[2] for r in final - original), "all grades", Counter(r[2] for r in final))
    if write:
        lines = [json.dumps(r, ensure_ascii=False, separators=(",", ":")) for r in catalog]
        FILE.write_text("[\n  " + ",\n  ".join(lines) + "\n]\n", encoding="utf-8", newline="\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="+")
    parser.add_argument("--write", action="store_true")
    opts = parser.parse_args()
    merge(opts.reports, opts.write)
