"""Check the US documentary catalogue. Default is offline. --live checks bounded public ranges."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import quote, unquote
import json
import re
import struct

ROOT = Path(__file__).resolve().parents[2]
OUTPUT = ROOT / "content/stations/documentaries.json"
AUDIT = ROOT / "artifacts/docs-us"
HOST = "images-assets.nasa.gov"
FIELDS = ("width", "height", "durationSeconds", "bytes", "codec", "audioCodec", "fps")


def check(ok, detail):
    if not ok:
        raise ValueError(detail)


def u32(data, at=0):
    return struct.unpack_from(">I", data, at)[0]


def boxes(data):
    p = 0
    while p + 8 <= len(data):
        n, tag = struct.unpack_from(">I4s", data, p)
        header = 8
        if n == 1:
            n = struct.unpack_from(">Q", data, p + 8)[0]
            header = 16
        check(n >= header, "invalid MP4 box")
        yield tag, p, n, data[p + header:p + n]
        p += n


def box(data, tag):
    return next(b for t, _, _, b in boxes(data) if t == tag)


def duration(header):
    offset = 20 if header[0] else 12
    scale, ticks = struct.unpack_from(">IQ" if header[0] else ">II", header, offset)
    return ticks / scale


def metadata(moov):
    result = {"durationSeconds": round(duration(box(moov, b"mvhd")))}
    for tag, _, _, track in boxes(moov):
        if tag != b"trak":
            continue
        media = box(track, b"mdia")
        kind = box(media, b"hdlr")[8:12]
        if kind not in (b"vide", b"soun"):
            continue
        table = box(box(media, b"minf"), b"stbl")
        sample = box(table, b"stsd")[8:]
        fmt = sample[4:8]
        if kind == b"vide":
            width, height = struct.unpack_from(">HH", sample, 32)
            frames = u32(box(table, b"stsz"), 8)
            seconds = duration(box(media, b"mdhd"))
            check(abs(seconds - result["durationSeconds"]) < 2, "video duration mismatch")
            result.update(width=width, height=height, fps=round(frames / seconds, 3),
                          codec={b"avc1":"H.264", b"hvc1":"HEVC", b"hev1":"HEVC"}.get(fmt, fmt.decode()))
        else:
            result["audioCodec"] = "AAC" if fmt == b"mp4a" and b"esds" in sample else fmt.decode()
    return result


def request(url, limit, start=None, validator=None):
    import requests
    headers = {"Accept-Encoding": "identity"}
    if start is not None:
        headers["Range"] = f"bytes={start}-{start + limit - 1}"
    if validator:
        headers["If-Range"] = validator
    with requests.get(url, headers=headers, timeout=(10, 25), allow_redirects=False, stream=True) as r:
        check(r.status_code == (206 if start is not None else 200), f"HTTP {r.status_code}")
        check(r.headers.get("Content-Encoding", "identity") == "identity", "compressed body")
        buf = r.raw.read(limit + 1)
        if start is None:
            check(0 < len(buf) <= limit, "oversized or missing asset")
            return buf
        match = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)", r.headers.get("Content-Range", ""))
        check(match and list(map(int, match.groups()[:2])) == [start, start + limit - 1] and len(buf) == limit,
              "wrong range")
        tag = r.headers.get("ETag", "")
        check(re.fullmatch(r'"[^"]+"', tag) and (validator is None or tag == validator), "missing or changed ETag")
        return buf, int(match[3]), tag


def video(url):
    prefix, size, etag = request(url, 65536, 0)
    check(prefix[4:8] == b"ftyp" and size > 8 * 1024**2, "bad MP4 header")
    start = 0
    for _ in range(5):
        for kind, pos, length, data in boxes(prefix):
            if kind == b"moov":
                check(length < 10 * 1024**2, "oversized index")
                where = start + pos
                if length + pos > len(prefix):
                    raw, _, _ = request(url, length, where, etag)
                    data = box(raw, b"moov")
                result = metadata(data)
                middle, total, _ = request(url, 65536, size // 2, etag)
                check(total == size and len(set(middle)) > 100, "invalid middle")
                return dict(**result, bytes=size, prefixStatus=206, middleStatus=206, etag=etag,
                            moovStart=where, moovEnd=where + length, fits4MiB=where + length <= 4 * 1024**2)
        start += pos + length
        check(start + 8 <= size, "missing index")
        prefix, _, _ = request(url, min(size - start, 65536), start, etag)
    raise ValueError("missing moov")


def cc(url):
    text = request(url, 1024**2).decode("utf-8-sig")
    times = re.findall(r"-->\s*(\d{2}):(\d{2}):(\d{2})[,.]\d{3}", text)
    check(len(times) >= 100 and len(re.findall(r"[A-Za-z]{3,}", text)) >= 500, "missing English captions")
    h, m, s = map(int, times[-1])
    return {"cues":len(times), "lastCue":3600*h + 60*m + s}


def validate(rows):
    seen = set()
    for name in ["modern", "commons", "classics", "films", "stations/nasa"]:
        file = ROOT / "content" / (name + ".json")
        if file.exists():
            for film in json.loads(file.read_text(encoding="utf-8")):
                seen.update([film["id"], (film["title"], film["year"]), film.get("originalTitle", "")])
                seen.update(line["url"] for line in film["sources"])
    check(rows, "empty catalogue")
    for film in rows:
        key = film["id"]
        check(re.fullmatch("doc:[a-z0-9-]+", key), key)
        check(film["durationSeconds"] >= 1200 and film["language"] == "en" and
              film["region"] == "美国" and "纪录片" in film["genres"] and "NASA" in film["credit"], key)
        for value in (key, (film["title"], film["year"]), film["originalTitle"]):
            check(value and value not in seen, f"duplicate {value}")
            seen.add(value)
        item = film["website"].removeprefix("https://images.nasa.gov/details/")
        check(re.fullmatch(r"[-a-zA-Z0-9_ .]+", unquote(item)) and item == quote(unquote(item), safe=""), key)
        base = f"https://{HOST}/video/{item}/{item}"
        check(film["poster"].startswith(base) and re.fullmatch(r"~medium_[1-5]\.jpg", film["poster"][len(base):]), key)
        check(len(film["subtitles"]) == 1 and film["subtitles"][0]["url"] == base + ".srt" and
              film["subtitles"][0]["language"] == "en", key)
        check(any(line["height"] == 1080 for line in film["sources"]), key)
        for line in film["sources"]:
            url = line["url"]
            check(url not in seen and url in (base + "~orig.mp4", base + "~large.mp4"), key)
            check(line["durationSeconds"] == film["durationSeconds"] and line["bytes"] > 8 * 1024**2 and
                  (line["width"], line["height"]) in {(1920, 1080), (3840, 2160)} and
                  0 < line["fps"] <= 120 and line["codec"] == "H.264" and line["audioCodec"] == "AAC", key)
            seen.add(url)


def verify(film):
    key = film["id"]
    image = request(film["poster"], 2 * 1024**2)
    check(image.startswith(b"\xff\xd8\xff") and image.endswith(b"\xff\xd9"), f"{key} JPEG")
    captions = cc(film["subtitles"][0]["url"])
    check(.95 * film["durationSeconds"] < captions["lastCue"] <= film["durationSeconds"] + 2, f"{key} CC")
    routes = []
    for source in film["sources"]:
        report = video(source["url"])
        check(all(report[k] == source[k] for k in FIELDS), f"{key} media changed")
        routes.append(report)
    return dict(id=key, posterBytes=len(image), srt=captions, sources=routes)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", help="check official captions, poster and bounded MP4 ranges")
    args = parser.parse_args()
    rows = json.loads(OUTPUT.read_text(encoding="utf-8"))
    validate(rows)
    print(f"{len(rows)} programmes with English CC, {sum(len(f['sources']) for f in rows)} HD/UHD routes")
    if args.live:
        AUDIT.mkdir(parents=True, exist_ok=True)
        with ThreadPoolExecutor(max_workers=3) as pool:
            results = list(pool.map(verify, rows))
        (AUDIT / "verified.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
        print("Verified captions, posters, MP4 tracks and random access. See artifacts/docs-us/verified.json")


if __name__ == "__main__":
    main()
