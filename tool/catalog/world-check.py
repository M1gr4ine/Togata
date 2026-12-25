"""Validate the opt-in Internet Archive movie station. Network probes are explicit and bounded."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import unicodedata
from urllib.parse import quote, unquote, urljoin, urlsplit

ROOT = Path(__file__).resolve().parents[2]
CONTENT = ROOT / "content"
ARCHIVE = "https://archive.org/"
MARK = "https://creativecommons.org/publicdomain/mark/1.0/"
BLOCK = 512 * 1024
CUES = re.compile(r"^(\d\d:\d\d:\d\d,\d{3}) --> (\d\d:\d\d:\d\d,\d{3})[^\n]*\n(\S[^\n]*)", re.M)


def require(ok, context):
    if not ok:
        raise ValueError(context)


def key(text, year):
    norm = unicodedata.normalize("NFKC", text).casefold()
    return "".join(c for c in norm if c.isalnum()), year


def station():
    identities, urls, ids = set(), set(), set()
    for name in ("films", "modern", "commons", "classics"):
        for film in json.loads((CONTENT / (name + ".json")).read_text("utf8")):
            identities.add(key(film["title"], film["year"]))
            identities.add(key(film.get("originalTitle", ""), film["year"]))
            urls.update(s["url"] for s in film["sources"])
    films = json.loads((CONTENT / "stations/world.json").read_text("utf8"))
    require(films, "empty station")
    for f in films:
        label = f["id"]
        require(re.fullmatch(r"world:ia-[a-z0-9-]+", label) and label not in ids, label)
        ids.add(label)
        require(f["region"] and f["language"] and f["genres"] and f["description"]
                and f["director"] and f["originalTitle"] and re.search(r"[\u3400-\u9fff]", f["title"]), label)
        for title in (f["title"], f["originalTitle"]):
            identity = key(title, f["year"])
            require(identity not in identities, identity)
            identities.add(identity)
        item = f["website"].removeprefix(ARCHIVE + "details/")
        require(re.fullmatch("[A-Za-z0-9_.-]+", item) and item not in (".", "..")
                and f["website"] == ARCHIVE + "details/" + item and f["website"] in f["credit"]
                and f["poster"] == ARCHIVE + "services/img/" + item, label)
        video, = f["sources"]
        sub, = f["subtitles"]
        for asset, extensions in ((video, (".mp4", ".mkv")), (sub, (".srt",))):
            url = asset["url"]
            prefix = ARCHIVE + "download/" + item + "/"
            name = unquote(url.removeprefix(prefix))
            require(url == prefix + quote(name) and url not in urls and name.lower().endswith(extensions)
                    and name.isprintable() and "\\" not in name and "%" not in name
                    and len(name.split("/")) <= 3 and not set(name.split("/")) & {"", ".", ".."}, label)
            urls.add(url)
        require(video["durationSeconds"] == f["durationSeconds"] >= 2400 and video["bytes"] > 8 * 1024**2
                and video["width"] >= 1280 and video["height"] >= 720 and 0 < video["fps"] <= 120
                and video["codec"] in ("H.264", "H.265") and video["audioCodec"] in ("AAC", "MP3", "FLAC", "PCM_S24LE")
                and sub["language"] == "en" and sub["label"] == (
                    "English · Intertitles" if f["language"] == "zxx" else "English CC"), label)
    return films


def read(session, url, limit, offset=None, size=None):
    headers = {"Accept-Encoding": "identity"}
    if offset is not None:
        headers["Range"] = f"bytes={offset}-{offset + limit - 1}"
    for _ in range(6):
        u = urlsplit(url)
        require(u.scheme == "https" and not u.username and not u.password and u.port in (443, None)
                and (u.hostname == "archive.org" or u.hostname.endswith(".archive.org")), "unexpected redirect")
        with session.get(url, headers=headers, stream=True, timeout=(10, 25), allow_redirects=False) as r:
            if r.is_redirect:
                url = urljoin(url, r.headers["Location"])
                continue
            require(r.status_code == (206 if offset is not None else 200), (u.hostname, r.status_code))
            data = r.raw.read(limit + 1)
            require(0 < len(data) <= limit, "invalid response size")
            if offset is not None:
                expected = f"bytes {offset}-{offset + limit - 1}/{size}"
                require(r.headers.get("Content-Range") == expected and len(data) == limit, expected)
            return data
    raise ValueError("redirect limit")


def seconds(stamp):
    h, m, s = stamp.replace(",", ".").split(":")
    return int(h) * 3600 + int(m) * 60 + float(s)


def check_subtitles(data, record, duration, silent=False):
    require(hashlib.md5(data).hexdigest() == record["md5"], "Archive file checksum differs")
    text = data.decode("utf-8-sig").replace("\r", "")
    cues = CUES.findall(text)
    # Phantom from Space has two empty timestamp blocks. Like the player,
    # count only timed text, while still rejecting malformed nonempty blocks.
    empty = len(re.findall(r"(?m)^\d\d:\d\d:\d\d,\d{3} --> \d\d:\d\d:\d\d,\d{3}\n(?=\n|$)", text))
    require(len(cues) >= (120 if silent else 200) and len(cues) + empty == text.count("-->"), "not a full SRT track")
    require(all(0 <= seconds(a) < seconds(b) <= duration + 1 for a, b, _ in cues)
            and all(x[0] <= y[0] for x, y in zip(cues, cues[1:])), "bad cue timeline")
    require(seconds(cues[0][0]) < duration * .1 and seconds(cues[-1][1]) > duration * .9, "partial track")
    if not silent:
        require(len(re.findall(r"[\[(][^\]\)\n]{3,80}[\])]", text)) >= 5, "check non-speech cues")
    return len(cues)


def decode(data, video, ffmpeg, seekable=False):
    # Never give FFmpeg a remote URL. Decode one frame from the bounded prefix.
    command = [ffmpeg, "-nostdin", "-hide_banner", "-protocol_whitelist", "pipe", "-threads", "2",
               "-i", "pipe:0", "-map", "0:v:0", "-frames:v", "1", "-an", "-f", "null", "-"]
    if seekable:
        with tempfile.TemporaryDirectory() as folder:
            sample = Path(folder) / "sample.mp4"
            sample.write_bytes(data)
            command[command.index("pipe")] = "file"
            command[command.index("pipe:0")] = str(sample)
            result = subprocess.run(command, timeout=20, capture_output=True, check=True)
    else:
        result = subprocess.run(command, input=data, timeout=20, capture_output=True, check=True)
    log = result.stderr.decode("utf8", errors="replace")
    line = re.search(r"Video: (.+)", log)
    length = re.search(r"Duration: (\d+:\d+:[\d.]+)", log)
    require(line and length and re.search(r"frame=\s*1\b", log), "missing decoded frame")
    fps = re.search(r"([\d.]+) fps", line[1])
    codec = {"H.264": "h264", "H.265": "hevc"}[video["codec"]]
    require(fps and abs(float(fps[1]) - video["fps"]) < .02 and line[1].startswith(codec + " ")
            and f'{video["width"]}x{video["height"]}' in line[1] and "Audio: " + video["audioCodec"].lower() in log
            and abs(seconds(length[1]) - video["durationSeconds"]) < 1, "track mismatch")


def probe(film, session, ffmpeg):
    item = film["website"].split("/")[-1]
    video, = film["sources"]
    sub, = film["subtitles"]
    data = json.loads(read(session, ARCHIVE + "metadata/" + item, 4 * 1024**2))
    meta = data["metadata"]
    expected = MARK.replace("/mark/", "/zero/") if "CC0 1.0" in film["credit"] else MARK
    require(meta["identifier"] == item and meta["licenseurl"].replace("http://", "https://") == expected
            and not data.get("is_dark") and not meta.get("access-restricted-item"), item)
    files = {f["name"]: f for f in data["files"] if not f.get("private")}
    prefix = ARCHIVE + "download/" + item + "/"
    movie = files[unquote(video["url"].removeprefix(prefix))]
    caption = files[unquote(sub["url"].removeprefix(prefix))]
    size = video["bytes"]
    require(size == int(movie["size"]) and video["width"] == int(movie["width"])
            and video["height"] == int(movie["height"]) and abs(float(movie["length"]) - film["durationSeconds"]) < 1, item)
    require(0 < int(caption["size"]) < 2 * 1024**2, "oversized subtitle")
    cues = check_subtitles(read(session, sub["url"], int(caption["size"])), caption,
                           film["durationSeconds"], film["language"] == "zxx")
    require(read(session, film["poster"], 400000).startswith(b"\xff\xd8\xff"), "missing JPEG")
    url = video["url"]
    header = read(session, url, BLOCK, 0, size)
    seekable = False
    if url.endswith(".mp4"):
        box = int.from_bytes(header[:4], "big")
        require(header[4:8] == b"ftyp", "expected MP4")
        if header[box + 4:box + 8] == b"free":
            box += int.from_bytes(header[box:box + 4], "big")
        length = int.from_bytes(header[box:box + 4], "big")
        if header[box + 4:box + 8] == b"mdat":
            # A tail index needs a seekable sample. Retain the original packet
            # offsets in the prefix and shorten only the local mdat container.
            tail = size - box - length
            require(BLOCK < length and 8 <= tail <= 8 * 1024**2, "invalid tail index")
            index = read(session, url, tail, size - tail, size)
            require(index[4:8] == b"moov", "expected tail index")
            header = header[:box] + (BLOCK - box).to_bytes(4, "big") + header[box + 4:] + index
            seekable = True
        else:
            require(header[box + 4:box + 8] == b"moov" and 8 <= length <= 8 * 1024**2, "invalid moov")
            header += read(session, url, length, BLOCK, size)
    else:
        require(header.startswith(bytes.fromhex("1a45dfa3")), "not an EBML header")
    decode(header, video, ffmpeg, seekable)
    read(session, url, 65536, size // 2, size)
    print(f'{item} 206+206 {size} bytes {video["width"]}x{video["height"]} {cues} cues', flush=True)
    return cues


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--network", action="store_true", help="check public metadata and bounded video, art and CC samples")
    parser.add_argument("--ffmpeg", default=os.environ.get("FFMPEG", "ffmpeg"))
    parser.add_argument("--id", help="limit network checks to one station ID")
    args = parser.parse_args()
    films = station()
    hd = sum(f["sources"][0]["height"] >= 1080 for f in films)
    print(f"{len(films)} English-subtitled features, {hd} at least 1080 rows")
    if args.network:
        import requests

        chosen = [f for f in films if not args.id or f["id"] == args.id]
        require(chosen, "unknown station ID")
        count = 0
        with requests.Session() as session:
            for film in chosen:
                time.sleep(.8)
                count += probe(film, session, args.ffmpeg)
        print(f"{count} verified cues")
