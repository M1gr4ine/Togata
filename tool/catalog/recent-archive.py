"""Check recent Internet Archive features. With --discover only print leads for human review."""
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import time
from urllib.parse import quote, unquote, urlencode

common = runpy.run_path(str(Path(__file__).with_name("world-check.py")))
require, read, key, seconds = (common[k] for k in ("require", "read", "key", "seconds"))
ROOT, HOST = common["ROOT"], common["ARCHIVE"]
CONTENT = ROOT / "content"
FILE = CONTENT / "stations/recent-archive.json"
ITEM = re.compile(r"[a-zA-Z0-9_-][a-zA-Z0-9_.-]*")
VIDEO = (".mp4", ".m4v", ".webm", ".mkv")
CODEC = {"H.264": "h264", "H.265": "hevc", "VP9": "vp9", "AV1": "av1"}
MIB = 1024**2


def tier(w, h):
    if w >= 7680 or h >= 4320:
        return 4320
    if w >= 3840 or h >= 2160:
        return 2160
    return 1440 if h >= 1440 else 0


def location(url):
    prefix = HOST + "download/"
    item, _, path = url.removeprefix(prefix).partition("/")
    name = unquote(path)
    require(ITEM.fullmatch(item) and url == prefix + item + "/" + quote(name)
            and name.isprintable() and not any(c in name for c in "/\\%"), url)
    return item, name


def station():
    ids, urls, identities = set(), set(), set()
    paths = [CONTENT / (name + ".json") for name in ("films", "modern", "commons", "classics")]
    paths += [p for p in FILE.parent.glob("*.json") if p != FILE]
    for path in paths:
        for f in json.loads(path.read_text("utf8")):
            if not isinstance(f, dict) or "year" not in f:
                continue
            ids.add(f.get("id"))
            for field in ("title", "originalTitle"):
                if f.get(field):
                    identities.add(key(f[field], f["year"]))
            urls.update(s["url"] for s in f.get("sources", []))
    films = json.loads(FILE.read_text("utf8"))
    require(films, "empty station")
    for f in films:
        label = f["id"]
        require(re.fullmatch("recent:ia-[a-z0-9-]+", label) and label not in ids, label)
        ids.add(label)
        require(2018 <= f["year"] <= time.gmtime().tm_year and f["durationSeconds"] >= 3600
                and f["director"] and f["genres"] and f["description"] and f["region"]
                and f["language"] and f["originalTitle"] and re.search(r"[\u3400-\u9fff]", f["title"]), label)
        for title in (f["title"], f["originalTitle"]):
            identity = key(title, f["year"])
            require(identity not in identities, identity)
            identities.add(identity)
        main, _ = location(f["sources"][0]["url"])
        require(f["website"] == HOST + "details/" + main and f["poster"] == HOST + "services/img/" + main, label)
        for index, video in enumerate(f["sources"]):
            item, name = location(video["url"])
            width, height = video["width"], video["height"]
            require(name.lower().endswith(VIDEO) and HOST + "details/" + item in f["credit"]
                    and video["url"] not in urls and video["durationSeconds"] == f["durationSeconds"]
                    and video["bytes"] > 8 * MIB and video["codec"] in CODEC
                    and video["audioCodec"] in ("AAC", "Opus") and 0 < video["fps"] <= 120
                    and video["bitrateBps"] == round(8 * video["bytes"] / video["durationSeconds"])
                    and width > 0 and height > 0 and (tier(width, height) in (1440, 2160)
                    or (index and (width, height) == (1920, 1080))), label)
            urls.add(video["url"])
        for sub in f["subtitles"]:
            item, name = location(sub["url"])
            require(item == main and sub["url"] not in urls and name.lower().endswith((".srt", ".vtt"))
                    and sub["label"] and sub["language"] == "en", label)
            urls.add(sub["url"])
    return films


def metadata(session, item):
    require(ITEM.fullmatch(item), item)
    data = json.loads(read(session, HOST + "metadata/" + item, 4 * MIB))
    meta = data["metadata"]
    require(meta["identifier"] == item and not data.get("is_dark") and not meta.get("access-restricted-item"), item)
    files = {v["name"]: v for v in data["files"] if not v.get("private")}
    return meta, files


def sample(session, v):
    """Fetch at most 16 MiB of index and initial packets, plus a 64 KiB range at midpoint."""
    size, url = v["bytes"], v["url"]
    head = read(session, url, MIB, 0, size)
    read(session, url, 65536, size // 2, size)
    if url.endswith((".mkv", ".webm")):
        require(head.startswith(bytes.fromhex("1a45dfa3")), "invalid EBML")
        return head
    require(head[4:8] == b"ftyp", "expected MP4")
    pos = 0
    while head[pos + 4:pos + 8] in (b"ftyp", b"wide", b"free", b"skip"):
        step = int.from_bytes(head[pos:pos + 4], "big")
        require(step >= 8 and pos + step + 16 <= len(head), "unexpected box")
        pos += step
    length = int.from_bytes(head[pos:pos + 4], "big")
    kind = head[pos + 4:pos + 8]
    if length == 1:
        length = int.from_bytes(head[pos + 8:pos + 16], "big")
    if kind == b"mdat":
        # Shorten only the test copy of the data box and append the remote index.
        tail = size - pos - length
        require(8 <= tail <= 15 * MIB, "oversized tail")
        index = read(session, url, tail, size - tail, size)
        require(index[4:8] == b"moov", "invalid tail")
        return head[:pos] + (len(head) - pos).to_bytes(4, "big") + head[pos + 4:] + index
    require(kind == b"moov" and 8 <= length <= 14 * MIB, "invalid index")
    head += read(session, url, length, len(head), size)
    # Some front indexes leave several megabytes of free space before sample 0.
    offsets = [int.from_bytes(head[m.end() + 8:m.end() + 8 + n], "big")
               for marker, n in ((b"co64", 8), (b"stco", 4))
               for m in re.finditer(marker, head[:pos + length])]
    end = max(offsets) + MIB
    require(end <= 16 * MIB, "initial packets beyond probe budget")
    if end > len(head):
        head += read(session, url, end - len(head), len(head), size)
    return head


def decode(data, video, ffmpeg):
    folder = ROOT / "artifacts/whisper-archive"
    folder.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=folder) as tmp:
        path = Path(tmp) / "sample.bin"
        path.write_bytes(data)
        cmd = [ffmpeg, "-nostdin", "-hide_banner", "-protocol_whitelist", "file",
               "-f", "matroska" if video["url"].endswith((".webm", ".mkv")) else "mov",
               "-threads", "2", "-i", str(path), "-map", "0:v:0", "-frames:v", "1", "-an", "-f", "null", "-"]
        result = subprocess.run(cmd, timeout=30, capture_output=True, check=True)
    log = result.stderr.decode("utf8", errors="replace")
    vid = re.search(r"Video: (.+)", log)
    dur = re.search(r"Duration: (\d+:\d+:[\d.]+)", log)
    fps = vid and re.search(r"([\d.]+) fps", vid[1])
    require(dur and fps and re.search(r"frame=\s*1\b", log) and abs(float(fps[1]) - video["fps"]) < .02
            and vid[1].startswith(CODEC[video["codec"]] + " ")
            and f'{video["width"]}x{video["height"]}' in vid[1]
            and (video.get("bitDepth", 8) != 10 or "10le" in vid[1])
            and "Audio: " + video["audioCodec"].lower() in log
            and abs(seconds(dur[1]) - video["durationSeconds"]) < 1, video["url"])
    return re.findall(r"\((\w+)\): Subtitle: (\w+)", log)


def probe(session, film, ffmpeg):
    item, _ = location(film["sources"][0]["url"])
    _, files = metadata(session, item)
    poster = read(session, film["poster"], MIB)
    require(poster.startswith((b"\xff\xd8\xff", b"\x89PNG", b"GIF8", b"RIFF")), "poster " + item)
    for sub in film["subtitles"]:
        _, name = location(sub["url"])
        size = int(files[name]["size"])
        require(0 < size <= MIB, "subtitle size")
        text = read(session, sub["url"], size).decode("utf-8-sig").replace("\r", "")
        # Some cue lines begin with indentation; ignore blank timestamp blocks.
        cues = re.findall(r"(?m)^(\d\d:\d\d:\d\d[.,]\d{3}) --> (\d\d:\d\d:\d\d[.,]\d{3})[^\n]*\n[ \t]*\S", text)
        duration = film["durationSeconds"]
        require(len(cues) >= 200 and seconds(cues[0][0]) < .1 * duration
                and seconds(cues[-1][1]) > .9 * duration
                and all(0 <= seconds(a) < seconds(b) <= duration + 1 for a, b in cues)
                and all(x[0] <= y[0] for x, y in zip(cues, cues[1:])), name)
        print(item, len(cues), "text cues", flush=True)
    for v in film["sources"]:
        source, name = location(v["url"])
        record = (files if item == source else metadata(session, source)[1])[name]
        require(all(int(record[field]) == v[field] for field in ("width", "height"))
                and int(record["size"]) == v["bytes"] and abs(float(record["length"]) - v["durationSeconds"]) < 1, source)
        tracks = decode(sample(session, v), v, ffmpeg)
        if film["id"] == "recent:ia-project-iceberg":
            require(("chi", "ass") in tracks and ("eng", "ass") in tracks, "missing embedded subtitles")
        print(source, "206+206", v["width"], v["height"], v["bitrateBps"], "bps", tracks, flush=True)


def discover(session, query, limit):
    terms = ('mediatype:movies AND collection:opensource_movies AND NOT access-restricted-item:true '
             'AND item_size:[1000000000 TO 100000000000] AND (' + query + ')')
    params = {"q": terms, "rows": limit, "output": "json", "fl[]": ["identifier", "title"], "sort[]": "downloads desc"}
    url = HOST + "advancedsearch.php?" + urlencode(params, doseq=True)
    for hit in json.loads(read(session, url, MIB))["response"]["docs"]:
        if re.search("trailer|teaser|short film|walkthrough|episode|compilation|gameplay", hit["title"], re.I):
            continue
        item = hit["identifier"]
        time.sleep(.8)
        try:
            meta, files = metadata(session, item)
            for name, v in files.items():
                if not name.lower().endswith(VIDEO) or not v.get("height") or not v.get("width"):
                    continue
                grade = tier(int(v["width"]), int(v["height"]))
                length = str(v.get("length", ""))
                if grade in (1440, 2160) and re.fullmatch(r"\d+(?:\.\d+)?", length) and float(length) >= 3600:
                    print("REVIEW", HOST + "details/" + item, meta.get("date"), meta.get("licenseurl"),
                          name, v["width"], v["height"], length, flush=True)
        except (ValueError, KeyError, OSError) as exc:
            print(item, exc)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--network", action="store_true")
    mode.add_argument("--discover", metavar="QUERY", help="IA search expression, metadata only")
    parser.add_argument("--limit", type=int, default=12)
    parser.add_argument("--id", help="probe one catalog id")
    parser.add_argument("--ffmpeg", default=os.environ.get("FFMPEG", "ffmpeg"))
    args = parser.parse_args()
    films = station()
    print(len(films), "films,", sum(len(f["sources"]) for f in films), "sources", flush=True)
    if args.network or args.discover:
        import requests
        with requests.Session() as session:
            if args.discover:
                require(1 <= args.limit <= 100, "limit must be 1..100")
                discover(session, args.discover, args.limit)
            else:
                chosen = [f for f in films if not args.id or f["id"] == args.id]
                require(chosen, "unknown id")
                for film in chosen:
                    probe(session, film, args.ffmpeg)
