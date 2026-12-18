"""Check the curated danmaku index offline. Network access requires explicit IDs."""
import argparse
import json
from pathlib import Path
import re
import sys
import time
import urllib.error
import urllib.request
import zlib


CONTENT = Path(__file__).resolve().parents[1] / "content"
BV = re.compile(r"BV[0-9A-Za-z]{10}")
EP = re.compile(r"ep[1-9][0-9]{0,17}")
SEASON = re.compile(r"ss[1-9][0-9]{0,17}")
KEYS = {"id", "title", "year", "bvid", "page", "cid", "duration", "name"}
LIMIT = 4 * 1024 * 1024


def read(name):
    return json.loads((CONTENT / f"{name}.json").read_text(encoding="utf-8-sig"))


def validate(index):
    if not isinstance(index, list) or not index:
        raise ValueError("Missing index")
    catalogs = {key: read(key) for key in ("films", "classics", "discover")}
    films = {f["id"]: (key, f) for key, items in catalogs.items() for f in items}
    unique = {k: set() for k in ("id", "cid", "page")}
    counts = dict.fromkeys(catalogs, 0)
    for entry in index:
        if not isinstance(entry, dict) or set(entry) != KEYS:
            raise ValueError("Unexpected or missing keys")
        if any(not isinstance(entry[k], str) or not entry[k].strip() for k in ("id", "title", "bvid", "name")):
            raise ValueError("Missing string field")
        key = entry["id"]
        if key not in films:
            raise ValueError(f"{key}: unknown film")
        group, film = films[key]
        if type(entry["year"]) is not int or (entry["title"], entry["year"]) != (film["title"], film["year"]):
            raise ValueError(f"{key}: title/year mismatch")
        ref = entry["bvid"]
        if not (BV.fullmatch(ref) or EP.fullmatch(ref)):
            raise ValueError(f"{key}: invalid source")
        for field in ("page", "duration", "cid"):
            if type(entry[field]) is not int or not 0 < entry[field] < 2**63:
                raise ValueError(f"{key}: invalid {field}")
        if (EP.fullmatch(ref) and entry["page"] != 1) or entry["duration"] >= 86400 or entry["page"] > 10000:
            raise ValueError(f"{key}: invalid page or duration")
        for field in unique:
            value = (entry["bvid"], entry["page"]) if field == "page" else entry[field]
            if value in unique[field]:
                raise ValueError(f"{key}: duplicate {field}")
            unique[field].add(value)
        duration = film["durationSeconds"]
        delta = entry["duration"] - duration
        if abs(delta) > max(5, min(60, duration * 0.01)):
            raise ValueError(f"{key}: {delta:+d}s outside automatic matching tolerance")
        counts[group] += 1
        print(f"OK {key} {entry['bvid']} P{entry['page']} {entry['cid']} {delta:+d}s")
    print("PASS", len(index), " ".join(f"{k}={n}/{len(catalogs[k])}" for k, n in counts.items()))


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def fetch(path):
    # No cookies, credentials, redirects, search endpoints or automatic retries.
    req = urllib.request.Request("https://api.bilibili.com" + path,
                                 headers={"User-Agent": "Togata/1.0", "Accept-Encoding": "identity"})
    with urllib.request.build_opener(NoRedirect).open(req, timeout=12) as response:
        data = response.read(LIMIT + 1)
    if len(data) > LIMIT:
        raise ValueError("Public response exceeds limit")
    return data


def pages(bvid):
    if EP.fullmatch(bvid) or SEASON.fullmatch(bvid):
        episode = bvid.startswith("ep")
        key = "ep_id" if episode else "season_id"
        item = json.loads(fetch(f"/pgc/view/web/season?{key}={bvid[2:]}"))
        if item["code"] != 0:
            raise ValueError(f"{bvid}: API code {item['code']}")
        result = item["result"]
        if not episode and str(result["season_id"]) != bvid[2:]:
            raise ValueError("Season mismatch")
        items = []
        for part in result["episodes"]:
            ep = f"ep{part['id']}"
            if episode and ep != bvid:
                continue
            items.append(dict(page=1, cid=part["cid"], duration=round(part["duration"] / 1000),
                              part=f"{ep} {part.get('title', '')} {part.get('long_title', '')}"))
        if not items or (episode and len(items) != 1):
            raise ValueError("No matching episode")
        return result["title"], items, None
    if not BV.fullmatch(bvid):
        raise ValueError("Invalid BV")
    item = json.loads(fetch("/x/web-interface/view?bvid=" + bvid))
    if item["code"] != 0:
        raise ValueError(f"{bvid}: API code {item['code']}")
    data = item["data"]
    if data["bvid"] != bvid:
        raise ValueError("BV mismatch")
    return data["title"], data["pages"], data.get("stat", {}).get("danmaku")


def pool_size(cid):
    if type(cid) is not int or not 0 < cid < 2**63:
        raise ValueError("Invalid cid")
    raw = fetch(f"/x/v1/dm/list.so?oid={cid}")
    if not raw.lstrip().startswith(b"<"):
        decoder = zlib.decompressobj(-zlib.MAX_WBITS)
        raw = decoder.decompress(raw, LIMIT + 1)
        if not decoder.eof or len(raw) > LIMIT:
            raise ValueError("Truncated or oversized pool")
    if b"<i>" not in raw or b"</i>" not in raw:
        raise ValueError("Unexpected pool response")
    return len(re.findall(rb"<d\s+p=", raw))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--inspect", nargs="+", metavar="BV/ep/ss", help="list public page metadata")
    mode.add_argument("--verify", nargs="+", metavar="BV/ep", help="verify linked pages at source")
    mode.add_argument("--count", nargs="+", metavar="FILM_ID", help="count public comments for indexed films")
    args = parser.parse_args()
    index = read("comments")
    if not args.inspect:
        validate(index)
    requests = list(dict.fromkeys(args.inspect or args.verify or args.count or []))
    if len(requests) > 6:
        parser.error("at most six explicit IDs per invocation")
    for i, key in enumerate(requests):
        if i:
            time.sleep(1.25)
        if args.count:
            entry = next((e for e in index if e["id"] == key), None)
            if not entry:
                raise ValueError("Unknown film")
            print(f"COUNT {key} {pool_size(entry['cid'])}", flush=True)
            continue
        linked = [e for e in index if e["bvid"] == key]
        if args.verify and not linked:
            raise ValueError("Unknown BV")
        title, items, total = pages(key)
        # Aggregate counts on multi-part videos do not identify a particular pool.
        hint = f" (stat.danmaku={total})" if args.inspect and len(items) == 1 and total is not None else ""
        print(key, title + hint, flush=True)
        for page in items:
            if args.inspect or any(e["page"] == page["page"] for e in linked):
                print(page["page"], page["cid"], page["duration"], page["part"], flush=True)
        if args.verify:
            for entry in linked:
                if not any(all(p[k] == entry[k] for k in ("page", "cid", "duration")) for p in items):
                    raise ValueError(f"{entry['id']}: page, cid or duration changed")


if __name__ == "__main__":
    try:
        main()
    except urllib.error.HTTPError as error:
        sys.exit(f"Stopped at HTTP {error.code}")
    except (OSError, ValueError, zlib.error, KeyError) as error:
        sys.exit(f"Stopped: {error}")
