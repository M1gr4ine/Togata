"""Build a verified NASA SVS station from the official WP bulk export.

Research only: requires requests and FFmpeg and produces no UI, executable or
personal data. Up to three concurrent HTTPS probes, each reading a range and one
frame. Refuses uncertain media associations and remembers failures for audit.
"""
import argparse
import concurrent.futures
from contextlib import closing
import hashlib
import html
import json
import os
import pathlib
import re
import subprocess
import threading
import time
import urllib.parse
import zlib
from html.parser import HTMLParser
import requests

ROOT = pathlib.Path(__file__).resolve().parents[1]
D = ROOT / "artifacts/docs-bulk"
PROBE = D / "probe"
FFMPEG = pathlib.Path(os.environ.get("FFMPEG", str(ROOT / ".tools/engine/ffmpeg/ffmpeg.exe")))
SITE = "https://science.nasa.gov/wp-json/wp/v2/posts"
FIELDS = "id,link,title,date,acf.visualization_id,acf.legacy_api_json"
BAD = re.compile(
    r"\b(?:trailer|teaser|preview|b[\s_-]?roll|footage|clip|outtakes|interview|press conference|highlights|livestream|live stream|behind[\s_-]the[\s_-]scenes|social|vertical|short version|resource page|clean version|no narration|music only|no audio|raw)\b",
    re.I,
)
ASSET = re.compile(
    r'"url"\s*:\s*"(https?://[^"]+)"\s*,\s*"filename"\s*:\s*"([^"]+)"\s*,\s*"media_type"\s*:\s*"([^"]+)"',
    re.I,
)
DIMW = re.compile(r'"width"\s*:\s*(\d+)')
DIMH = re.compile(r'"height"\s*:\s*(\d+)')
EXCLUDED_IDS = {"14202", "14536"}  # Reviewed: instrumental solar footage with descriptive captions.
WAIT = threading.Lock()
RETRY = False


class Links(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.urls = []

    def handle_starttag(self, tag, attrs):
        if tag == "a":
            u = dict(attrs).get("href", "")
            p = urllib.parse.urlsplit(u)
            if (
                p.scheme == "https"
                and p.netloc == "assets.science.nasa.gov"
                and not (
                    p.query
                    or p.fragment
                    or "\\" in urllib.parse.unquote(p.path)
                    or ".." in urllib.parse.unquote(p.path).split("/")
                )
                and p.path.startswith("/content/dam/science/cds/svs/")
            ):
                self.urls.append(u)


def moviekey(s):
    return re.sub(r"[^a-z0-9]+", "", s.casefold())


def normal(s):
    return re.sub(r"[^a-z0-9]", "", urllib.parse.unquote(s).lower())


def fetch_index():
    session = requests.Session()
    session.headers["User-Agent"] = "Togata catalog metadata (+https://github.com/M1gr4ine/Togata)"

    def get(params):
        for attempt in range(4):
            try:
                r = session.get(SITE, params=params, timeout=(15, 90))
                if r.status_code == 429:
                    time.sleep(min(60, max(2, int(r.headers.get("Retry-After", "3")))))
                    continue
                r.raise_for_status()
                if "json" not in r.headers.get("Content-Type", ""):
                    raise ValueError("NASA endpoint returned non-JSON")
                return r
            except (requests.RequestException, ValueError):
                if attempt == 3:
                    raise
                time.sleep(2**attempt)
        raise RuntimeError("NASA rate limit persisted")

    params = {
        "categories": 26209,
        "science-org": 26025,
        "per_page": 100,
        "_fields": FIELDS,
        "orderby": "date",
        "order": "desc",
    }
    page = 1
    posts = []
    expected = None
    pages = None
    while True:
        response = get({**params, "page": page})
        items = response.json()
        total = int(response.headers["X-WP-Total"])
        last = int(response.headers["X-WP-TotalPages"])
        if expected is None:
            expected, pages = total, last
        if total != expected or last != pages:
            raise ValueError("NASA result set changed during scan")
        (D / f"narrated-page-{page:02}.json").write_text(
            json.dumps(
                {"headers": {"X-WP-Total": str(total), "X-WP-TotalPages": str(last)}, "items": items},
                ensure_ascii=False,
            ),
            encoding="utf8",
        )
        posts.extend(items)
        print("INDEX", page, "/", pages, len(posts), flush=True)
        if page >= pages:
            break
        page += 1
        time.sleep(0.5)
    if len(posts) != expected or len({p["id"] for p in posts}) != expected:
        raise ValueError("NASA snapshot incomplete or duplicate")
    ids = []
    for p in posts:
        raw = ((p.get("acf") or {}).get("legacy_api_json") or "").replace("\\n", "\n")
        if not re.search(r'"page_type"\s*:\s*"Produced Video"', raw) or BAD.search(
            html.unescape(p["title"]["rendered"])
        ):
            continue
        start = raw.find('"media_groups":')
        if start < 0:
            continue
        g = raw[start:].split("\n        },\n        {", 1)[0].split('\n    "credits":', 1)[0]
        matches = list(ASSET.finditer(g))
        for i, m in enumerate(matches):
            tail = g[m.end() : matches[i + 1].start() if i + 1 < len(matches) else len(g)]
            w = DIMW.search(tail)
            h = DIMH.search(tail)
            if (
                m.group(3).lower() == "movie"
                and w
                and h
                and (int(w[1]) >= 3840 or int(w[1]) >= int(h[1]) >= 1440 and int(w[1]) >= 1920)
            ):
                ids.append(str(p["id"]))
                break
    for i in range(0, len(ids), 100):
        response = get(
            {
                "include": ",".join(ids[i : i + 100]),
                "per_page": 100,
                "_fields": "id,content",
                "orderby": "include",
            }
        )
        content = response.json()
        if len(content) != len(ids[i : i + 100]) or {str(p["id"]) for p in content} != set(ids[i : i + 100]):
            raise ValueError("NASA current media detail batch incomplete")
        (D / f"new-content-{i//100+1:02}.json").write_text(
            json.dumps(content, ensure_ascii=False), encoding="utf8"
        )
        print("CONTENT", i + len(content), "/", len(ids), flush=True)
        time.sleep(0.5)


def getposts():
    first = D / "narrated-page-01.json"
    if not first.exists():
        raise ValueError("Missing NASA index. Run --refresh-index first.")
    header = json.loads(first.read_text(encoding="utf8"))["headers"]
    pages = int(header["X-WP-TotalPages"])
    if not 1 <= pages <= 500:
        raise ValueError("Unexpected NASA page count")
    result = []
    for page in range(1, pages + 1):
        data = json.loads((D / f"narrated-page-{page:02}.json").read_text(encoding="utf8"))
        if (
            data["headers"]["X-WP-Total"] != header["X-WP-Total"]
            or data["headers"]["X-WP-TotalPages"] != header["X-WP-TotalPages"]
        ):
            raise ValueError("Mixed NASA snapshots. Run --refresh-index again.")
        result.extend(data["items"])
    return result


def plan():
    posts = getposts()
    if not posts or len({x["id"] for x in posts}) != len(posts):
        raise ValueError("NASA index snapshot missing or duplicate")
    first = json.loads((D / "narrated-page-01.json").read_text(encoding="utf8"))
    if len(posts) != int(first["headers"]["X-WP-Total"]):
        raise ValueError("NASA index snapshot incomplete")
    contents = {
        x["id"]: x["content"]["rendered"]
        for f in sorted(D.glob("new-content-*.json"))
        for x in json.loads(f.read_text(encoding="utf8"))
    }
    known = {
        x["originalTitle"].casefold()
        for x in json.loads((ROOT / "content/modern.json").read_text(encoding="utf8"))
    }
    known.update(
        x.casefold()
        for x in [
            "Changes in the Atmosphere and Ocean During a Transition From La Niña to El Niño",
            "29 Days on the Edge",
            "Hubble: Galaxies Across Space and Time",
            "The Fellowship of the Telescopes",
        ]
    )
    result = []
    missing = []
    for p in posts:
        acf = p.get("acf") or {}
        sid = acf.get("visualization_id")
        title = html.unescape(p["title"]["rendered"]).strip()
        if (
            str(sid) in EXCLUDED_IDS
            or title.casefold() in known
            or any(
                len(moviekey(t)) >= 20 and (moviekey(t) in moviekey(title) or moviekey(title) in moviekey(t))
                for t in known
            )
            or BAD.search(title)
            or re.search(r"\b(?:360\s*(?:degree|video)|fanfare)\b", title, re.I)
            or p["id"] not in contents
        ):
            continue
        raw = (acf.get("legacy_api_json") or "").replace("\\n", "\n").replace("\\t", "\t")
        if not re.search(r'"page_type"\s*:\s*"Produced Video"', raw):
            continue
        start = raw.find('"media_groups":')
        if start < 0:
            missing.append(sid)
            continue
        group = raw[start:]
        # Legacy export formatting separates top-level groups at this indentation.
        group = group.split("\n        },\n        {", 1)[0].split('\n    "credits":', 1)[0]
        head = group[: group.find('"media":') if '"media":' in group else 1500]
        if BAD.search(head[:700]):
            continue
        matches = list(ASSET.finditer(group))
        assets = []
        linkparser = Links()
        linkparser.feed(contents[p["id"]])
        new = list(dict.fromkeys(linkparser.urls))
        byname = {}
        for u in new:
            name = urllib.parse.unquote(urllib.parse.urlsplit(u).path.rsplit("/", 1)[-1])
            byname.setdefault(normal(name), []).append(u)
        for i, m in enumerate(matches):
            tail = group[m.end() : matches[i + 1].start() if i + 1 < len(matches) else len(group)]
            w = DIMW.search(tail)
            h = DIMH.search(tail)
            choices = byname.get(normal(m.group(2)), [])
            if len(choices) != 1:
                continue
            assets.append(
                {
                    "url": choices[0],
                    "name": m.group(2),
                    "type": m.group(3),
                    "width": int(w[1]) if w else 0,
                    "height": int(h[1]) if h else 0,
                }
            )
        videos = [
            x
            for x in assets
            if x["type"].lower() == "movie"
            and x["url"].lower().endswith((".mp4", ".m4v", ".webm"))
            and x["width"] >= x["height"]
            and not BAD.search(x["name"].replace("_", " ").replace("-", " "))
        ]
        high = [x for x in videos if x["width"] >= 3840 or x["width"] >= 1920 and x["height"] >= 1440]
        if not high:
            continue
        imgs = [
            x for x in assets if x["type"].lower() == "image" and x["url"].lower().endswith((".jpg", ".png"))
        ]
        captions = [
            x
            for x in assets
            if x["type"].lower() == "captions"
            and re.search(r"(?:en_US|en-us|english)", x["name"], re.I)
            and x["url"].lower().endswith((".srt", ".vtt"))
        ]
        if not imgs:
            continue
        imgs.sort(
            key=lambda x: (
                not bool(re.search(r"(?:^|_)print[.]", x["name"], re.I)),
                x["width"] < 640,
                abs(x["width"] - 1024),
            )
        )
        dm = re.search(r'"description"\s*:\s*"(.*?)",\s*\n', group, re.S)
        story = html.unescape(re.sub(r"<[^>]+>", " ", dm.group(1))) if dm else ""
        story = re.sub(r"\s+", " ", story).strip()
        credits = raw[raw.find('"credits":') :].split('\n    "related":', 1)[0][:30000]
        people = []
        for role, body in re.findall(
            r'"role"\s*:\s*"([^"\n]+)"\s*,\s*"people"\s*:\s*\[(.*?)\]', credits, re.S
        ):
            names = re.findall(r'"name"\s*:\s*"([^"\n]+)"', body)
            if names:
                people.append(role + ": " + ", ".join(names))
        base = {
            "id": "modern:svs-" + str(sid),
            "title": title,
            "originalTitle": title,
            "year": int(p["date"][:4]),
            "website": p["link"],
            "region": "美国",
            "genres": ["纪录片"],
            "poster": imgs[0]["url"],
            "description": story[:500]
            or "NASA Scientific Visualization Studio documentary. See the official page for details.",
            "credit": "NASA Scientific Visualization Studio · "
            + (" · ".join(people) + " · " if people else "")
            + "音乐及其他素材署名见原片页面 "
            + p["link"],
            "language": "en",
            "_narrator": any(p.startswith(("Narrator:", "Narrators:")) for p in people)
            or bool(re.search(r"\bnarrat(?:ed|ion|or|es)\b|\bvoice[ -]?over\b", story, re.I)),
        }
        high.sort(
            key=lambda x: (
                not x["url"].endswith(".mp4"),
                -x["width"] * x["height"],
                not bool(re.search(r"(best|high.?quality|master)", x["name"], re.I)),
            )
        )
        hd = [x for x in videos if x["width"] >= 1920 and 1072 <= x["height"] < 1440 and x not in high]
        hd.sort(key=lambda x: not x["url"].endswith(".mp4"))
        result.append({"film": base, "high": high[:2], "hd": hd[:1], "captions": captions[:1]})
    (D / "station-plan.json").write_text(
        json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf8"
    )
    print(
        "PLAN",
        len(result),
        "with 1080",
        sum(bool(x["hd"]) for x in result),
        "with CC",
        sum(bool(x["captions"]) for x in result),
        "missing_group",
        len(missing),
        flush=True,
    )
    return result


def retry_get(url):
    for attempt in range(3):
        try:
            with closing(
                requests.get(
                    url,
                    headers={
                        "Range": "bytes=0-65535",
                        "Accept-Encoding": "identity",
                        "User-Agent": "Togata catalog validation",
                    },
                    timeout=(10, 16),
                    stream=True,
                    allow_redirects=False,
                )
            ) as r:
                if r.status_code == 429:
                    delay = min(60, max(2, int(r.headers.get("Retry-After", "3"))))
                    time.sleep(delay)
                    continue
                if r.status_code != 206:
                    return {"error": "HTTP " + str(r.status_code)}
                rng = r.headers.get("Content-Range", "")
                data = r.raw.read(65536)
            if not re.fullmatch(r"bytes 0-65535/\d+", rng) or len(data) != 65536:
                return {"error": "invalid Range"}
            return {"bytes": int(rng.rsplit("/", 1)[-1])}
        except (requests.RequestException, ValueError, OSError) as e:
            if attempt == 2:
                return {"error": type(e).__name__}
            time.sleep(2**attempt)
    return {"error": "rate limited"}


def probe(src):
    key = hashlib.sha256(src["url"].encode()).hexdigest()
    cache = PROBE / (key + ".json")
    if cache.exists():
        cached = json.loads(cache.read_text(encoding="utf8"))
        if not RETRY or not cached.get("error"):
            return cached
    with WAIT:
        time.sleep(0.5)
    r = retry_get(src["url"])
    if "error" not in r:
        try:
            cmd = [
                str(FFMPEG),
                "-nostdin",
                "-v",
                "info",
                "-rw_timeout",
                "12000000",
                "-i",
                src["url"],
                "-frames:v",
                "1",
                "-f",
                "null",
                "-",
            ]
            done = subprocess.run(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                timeout=30,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            s = done.stderr.decode("utf8", errors="replace")
            dur = re.search(r"Duration: (\d+):(\d+):([\d.]+)", s)
            vid = re.search(r"Stream #0:\d+.*Video: ([\w]+).*?,\s*(\d{3,5})x(\d{3,5})\b", s)
            aud = re.search(r"Stream #0:\d+.*Audio: ([\w]+)", s)
            fps = re.search(r"([\d.]+) fps", s[vid.start() : vid.start() + 600]) if vid else None
            if done.returncode or not dur or not vid or not aud:
                r.update(error="decode or tracks", detail=s[-200:])
            else:
                r.update(
                    duration=round(int(dur[1]) * 3600 + int(dur[2]) * 60 + float(dur[3])),
                    codec=vid[1],
                    width=int(vid[2]),
                    height=int(vid[3]),
                    audio=aud[1],
                    fps=float(fps[1]) if fps else None,
                )
        except (subprocess.TimeoutExpired, OSError) as e:
            r["error"] = type(e).__name__
    cache.write_text(json.dumps(r, ensure_ascii=False), encoding="utf8")
    return r


def small(url, caption=False):
    key = hashlib.sha256(("small2:" + url).encode()).hexdigest()
    cache = PROBE / (key + ".json")
    if cache.exists():
        cached = json.loads(cache.read_text(encoding="utf8"))
        if not RETRY or cached.get("ok"):
            return cached
    result = {"ok": False}
    with WAIT:
        time.sleep(0.25)
    for attempt in range(3):
        try:
            with closing(
                requests.get(
                    url,
                    headers={
                        "Range": "bytes=0-8191",
                        "Accept-Encoding": "identity",
                        "User-Agent": "Togata catalog validation",
                    },
                    timeout=(10, 16),
                    stream=True,
                    allow_redirects=False,
                )
            ) as response:
                if response.status_code == 429:
                    delay = min(60, max(2, int(response.headers.get("Retry-After", "3"))))
                    time.sleep(delay)
                    continue
                mime = response.headers.get("content-type", "").lower()
                data = response.raw.read(8192)
                status = response.status_code
                enc = response.headers.get("content-encoding", "")
            if "gzip" in enc.lower():
                data = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(data, 65536)
            text = data.decode("utf8", errors="replace") if caption else ""
            dialogue = re.sub(
                r"(?im)^\s*(?:\d+|[^\n]*-->[^\n]*|\s*\[[^\]]+\]|\s*\([^)]*(?:music|applause|sound)[^)]*\))\s*$",
                " ",
                text,
            )
            ok_caption = text.count("-->") >= 3 and len(re.findall(r"[A-Za-z]{2,}", dialogue)) >= 20
            result = {
                "ok": status in (200, 206)
                and ((caption and ok_caption) or (not caption and mime.startswith("image/"))),
                "status": status,
                "type": mime,
            }
            break
        except (requests.RequestException, OSError, ValueError, zlib.error) as e:
            result = {"ok": False, "error": type(e).__name__}
            if attempt < 2:
                time.sleep(2**attempt)
    cache.write_text(json.dumps(result, ensure_ascii=False), encoding="utf8")
    return result


def work(row):
    film = row["film"]
    for src in row["high"]:
        info = probe(src)
        if (
            "error" in info
            or info["duration"] < 180
            or info["width"] < info["height"]
            or not (info["width"] >= 3840 or info["width"] >= 1920 and info["height"] >= 1440)
        ):
            continue
        if not small(film["poster"])["ok"]:
            continue
        item = {
            **film,
            "durationSeconds": info["duration"],
            "sources": [
                {
                    "url": src["url"],
                    "label": "NASA · " + src["url"].rsplit(".", 1)[-1].upper(),
                    "codec": info["codec"].upper(),
                    "audioCodec": info["audio"].upper(),
                    "width": info["width"],
                    "height": info["height"],
                    "bytes": info["bytes"],
                    "durationSeconds": info["duration"],
                }
            ],
        }
        if info.get("fps"):
            item["sources"][0]["fps"] = info["fps"]
        for sd in row["hd"]:
            low = probe(sd)
            if (
                "error" not in low
                and abs(low["duration"] - info["duration"]) <= 1
                and low["width"] >= 1920
                and 1072 <= low["height"] < 1440
            ):
                item["sources"].append(
                    {
                        "url": sd["url"],
                        "label": "NASA · " + sd["url"].rsplit(".", 1)[-1].upper(),
                        "codec": low["codec"].upper(),
                        "audioCodec": low["audio"].upper(),
                        "width": low["width"],
                        "height": low["height"],
                        "bytes": low["bytes"],
                        "durationSeconds": low["duration"],
                    }
                )
                if low.get("fps"):
                    item["sources"][-1]["fps"] = low["fps"]
        item["subtitles"] = [
            {"label": "English CC", "url": c["url"], "language": "en"}
            for c in row["captions"]
            if small(c["url"], True)["ok"]
        ]
        if not item["subtitles"] and not item.pop("_narrator", False):
            continue
        item.pop("_narrator", None)
        item["language"] = "en" if item["subtitles"] else "und"
        return item
    return None


def save_station(output, rows, out, errors, baseline=None):
    if errors:
        raise RuntimeError(
            "Some candidates failed unexpectedly; previous station remains intact: " + ", ".join(errors[:8])
        )
    if baseline is not None:
        planned = {row["film"]["id"] for row in rows}
        missing = ({item["id"] for item in baseline} & planned) - {item["id"] for item in out}
        if missing:
            raise RuntimeError(
                "Previously verified items are missing; previous station remains intact: "
                + ", ".join(sorted(missing))
            )
    tmp = output.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(out, ensure_ascii=False, indent=2) + "\n", encoding="utf8")
    tmp.replace(output)


def main():
    global RETRY
    parser = argparse.ArgumentParser()
    parser.add_argument("--refresh-index", action="store_true")
    parser.add_argument("--retry-failed", action="store_true")
    parser.add_argument("--probe", action="store_true")
    parser.add_argument("--limit", type=int, default=0)
    args = parser.parse_args()
    RETRY = args.retry_failed
    PROBE.mkdir(parents=True, exist_ok=True)
    if args.refresh_index:
        fetch_index()
    rows = plan()
    if not args.probe:
        return
    if not FFMPEG.is_file():
        raise FileNotFoundError(f"FFmpeg is required: {FFMPEG}")
    if args.limit < 0:
        raise ValueError("Limit must be nonnegative")
    if args.limit:
        rows = rows[: args.limit]
    if not rows:
        raise ValueError("No eligible NASA candidates; existing station was not changed")
    out = []
    errors = []
    output = D / (
        "station-preview.json"
        if args.limit
        else "station-retry.json"
        if args.retry_failed
        else "station.json"
    )
    baseline_path = D / "station.json"
    baseline = (
        json.loads(baseline_path.read_text(encoding="utf8"))
        if args.retry_failed and not args.limit and baseline_path.exists()
        else None
    )
    partial = output.with_suffix(".partial.json")
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        pending = {pool.submit(work, row): row["film"]["id"] for row in rows}
        processed = 0
        for fut in concurrent.futures.as_completed(pending):
            name = pending[fut]
            processed += 1
            try:
                item = fut.result()
                if item:
                    out.append(item)
                print(
                    "PROBED",
                    name,
                    "ok" if item else "not accepted",
                    "accepted",
                    len(out),
                    "remaining",
                    len(rows) - processed,
                    flush=True,
                )
            except Exception as e:
                errors.append(name)
                print("ERROR", name, type(e).__name__, str(e)[:100], flush=True)
            out.sort(key=lambda x: x["id"])
            tmp = partial.with_suffix(".partial.json.tmp")
            tmp.write_text(json.dumps(out, ensure_ascii=False, indent=2) + "\n", encoding="utf8")
            tmp.replace(partial)
    save_station(output, rows, out, errors, baseline)
    print("VERIFIED", len(out), "of", len(rows), flush=True)


if __name__ == "__main__":
    main()
