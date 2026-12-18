"""Validate the shared film catalogue. --network only checks sample JPEGs."""
from __future__ import annotations

import argparse
import collections
import datetime
import hashlib
import io
import json
import re
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CATALOG = ROOT / "content" / "discover.json"
OUT = ROOT / "artifacts" / "discover"
REQUIRED = {"id", "title", "originalTitle", "year", "region", "genres", "poster", "director"}
OPTIONAL = {"backdrop", "durationSeconds", "description"}
CDN = "https://image.tmdb.org/t/p/"


def validate(film):
    def check(value, msg):
        if not value:
            raise ValueError(f"{film.get('title', '?')} {msg}")

    check(REQUIRED <= film.keys() <= REQUIRED | OPTIONAL, "invalid field(s)")
    check(re.fullmatch(r"feature:[a-f0-9]{20}", film["id"]), "identifier")
    check(re.search("[一-鿿]", film["title"]), "missing Chinese title")
    check(type(film["year"]) is int and 1888 <= film["year"] <= datetime.date.today().year, "year")
    check(isinstance(film["genres"], list) and film["genres"], "genres")
    if "durationSeconds" in film:
        sec = film["durationSeconds"]
        check(type(sec) is int and 3600 <= sec <= 6 * 3600, "duration")
    for k in ("poster", "backdrop"):
        if k not in film:
            continue
        prefix = CDN + ("w342/" if k == "poster" else "w1280/")
        check(re.fullmatch(re.escape(prefix) + r"[a-zA-Z0-9]{18,40}\.jpg", film[k]), k)
    for s in [film["title"], film["originalTitle"], film["region"], film["director"],
              *film["genres"], film.get("description", "n/a")]:
        check(isinstance(s, str) and s.strip() and not re.search(r"https?://|<[^>]+>|[\x00-\x1f]", s), repr(s))


def inspect(item):
    from PIL import Image
    import requests

    title, field, url = item
    result = {"title": title, "field": field, "url": url}
    try:
        with requests.get(url, timeout=12, stream=True, allow_redirects=False) as r:
            result["status"] = r.status_code
            if r.status_code != 200:
                raise ValueError("status")
            data = bytearray()
            for block in r.iter_content(32768):
                data.extend(block)
                if len(data) > 3 * 1024 * 1024:
                    raise ValueError("size")
        with Image.open(io.BytesIO(data)) as im:
            if im.format != "JPEG" or max(im.size) > 4096:
                raise ValueError("format")
            w, h = im.size
            if not (w > h if field == "backdrop" else w < h):
                raise ValueError("aspect")
            im.load()
            result.update(width=w, height=h, bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
    except Exception as exc:
        result["error"] = str(exc)[:150]
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--network", action="store_true")
    opts = parser.parse_args()
    raw = CATALOG.read_bytes()
    films = json.loads(raw)
    if not isinstance(films, list) or not films:
        raise ValueError("Expected a non-empty array")
    for f in films:
        validate(f)
    for k in ("id", "title", "poster"):
        counts = collections.Counter(f[k] for f in films)
        if len(counts) != len(films):
            raise ValueError(f"Duplicate {k}: {counts.most_common(1)}")
    digest = hashlib.sha256(raw).hexdigest()
    print(len(films), "unique films", digest)
    if not opts.network:
        return
    # Sample the homepage and a few widely spaced entries, never the entire CDN catalogue.
    sample = films[:24] + films[99::180]
    urls = [(f["title"], k, f[k]) for f in sample for k in ("poster", "backdrop") if k in f]
    with ThreadPoolExecutor(max_workers=3) as pool:
        rows = list(pool.map(inspect, urls))
    errors = [i for i in rows if "error" in i]
    report = {"checkedUtc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
              "catalogSha256": digest, "total": len(rows), "failed": len(errors), "results": rows}
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "covers.json").write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf8")
    print(len(rows), "JPEG samples,", len(errors), "failures")
    if errors:
        print(errors)
        raise SystemExit(1)


if __name__ == "__main__":
    main()
