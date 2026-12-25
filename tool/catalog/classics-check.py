"""Check the classic catalogue and optionally re-probe measured Internet Archive routes."""
import argparse
import hashlib
import json
import os
import re
import subprocess
import time
from pathlib import Path
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[2]
CONTENT = ROOT / "content"
DOWNLOAD = re.compile(r"https://archive\.org/download/([A-Za-z0-9_.-]+)/([^/?#]+)")
PUBLIC = re.compile(r"https?://creativecommons\.org/(?:publicdomain/(?:mark|zero)/1\.0|licenses/publicdomain)/?")


def check(condition, reason):
    if not condition:
        raise ValueError(reason)


def validate(films):
    ids, urls = set(), set()
    for f in films:
        check(f["id"] not in ids and f["title"].strip(), f["id"])
        ids.add(f["id"])
        poster = (CONTENT / f["poster"]).resolve()
        check(poster.is_relative_to((CONTENT / "images").resolve()) and poster.is_file(), poster)
        check(f["sources"] and 0 <= f["stillAtSeconds"] < f["durationSeconds"], f["title"])
        for s in f["sources"]:
            check(s["url"] not in urls, s["url"])
            urls.add(s["url"])
            if s.get("audioCodec") and DOWNLOAD.fullmatch(s["url"]):
                check(s["bytes"] > 0 and min(s["height"], s["width"]) > 0, s["url"])
                check(abs(s["durationSeconds"] - f["durationSeconds"]) <= 3, s["url"])


def read(url, size, start=None):
    import requests

    headers = {"Accept-Encoding": "identity"}
    if start is not None:
        headers["Range"] = f"bytes={start}-{start + 65535}"
    with requests.get(url, stream=True, timeout=25, headers=headers) as response:
        response.raise_for_status()
        if start is not None:
            expected = f"bytes {start}-{start + 65535}/{size}"
            check(response.status_code == 206 and response.headers.get("Content-Range") == expected, expected)
            size = 65536
        data = response.raw.read(size + 1)
        check(0 < len(data) <= size, url)
        if start is not None:
            check(len(data) == size, url)
            if start == 0:
                check(data[4:8] == b"ftyp" or data.startswith(bytes.fromhex("1a45dfa3")), url)
        return data


def file_record(url, cache):
    item, encoded = DOWNLOAD.fullmatch(url).groups()
    if item not in cache:
        result = json.loads(read("https://archive.org/metadata/" + item, 4 * 1024**2))
        meta = result["metadata"]
        check(not result.get("is_dark") and not meta.get("access-restricted-item"), item)
        check(PUBLIC.fullmatch(meta["licenseurl"]), item)
        cache[item] = {f["name"]: f for f in result["files"] if not f.get("private")}
    return cache[item][unquote(encoded)]


def probe(source, record, ffmpeg):
    url, size = source["url"], source["bytes"]
    dims = source["width"], source["height"]
    check(size == int(record["size"]) and dims == (int(record["width"]), int(record["height"])), url)
    duration = source["durationSeconds"]
    check(abs(float(record["length"]) - duration) < 1.5, url)
    for start in (0, size // 2):
        read(url, size, start)
    # Decode a keyframe near the middle without saving media or opening a player window.
    command = [
        ffmpeg, "-nostdin", "-hide_banner", "-rw_timeout", "25000000", "-threads", "2",
        "-noaccurate_seek", "-ss", str(int(duration * 0.423)), "-i", url,
        "-map", "0:v:0", "-frames:v", "1", "-an", "-f", "null", "-",
    ]
    log = subprocess.run(command, timeout=100, capture_output=True, check=True).stderr.decode(errors="replace")
    video = re.search(r"Video: (.+)", log)
    audio = re.search(r"Audio: (.+)", log)
    length = re.search(r"Duration: (\d+):(\d+):([\d.]+)", log)
    check(video and audio and length and re.search(r"frame=\s*1\b", log), "missing audio, video or frame")
    seconds = int(length[1]) * 3600 + int(length[2]) * 60 + float(length[3])
    check(abs(seconds - duration) < 1.5 and f"{dims[0]}x{dims[1]}" in video[1], "duration or dimensions")
    video_name = {"H.264": "h264", "H.265": "hevc", "VP9": "vp9", "AV1": "av1"}[source["codec"]]
    audio_name = {"AAC": "aac", "Opus": "opus", "AC-3": "ac3", "E-AC-3": "eac3", "DTS-HD MA": "dts"}[source["audioCodec"]]
    check(video[1].startswith(video_name) and audio[1].startswith(audio_name), "unexpected codecs")
    print(f"206+206 {dims[0]}x{dims[1]} {seconds:.2f}s {video_name}/{audio_name} {url}", flush=True)


def captions(sub, record, duration):
    check(0 < int(record["size"]) < 2 * 1024**2, "SRT size")
    data = read(sub["url"], int(record["size"]))
    check(len(data) == int(record["size"]) and hashlib.md5(data).hexdigest() == record["md5"], "SRT checksum")
    text = data.decode("utf-8-sig").replace("\r", "")
    stamp = r"(\d\d:\d\d:\d\d,\d{3})"
    cues = re.findall(rf"(?m)^{stamp} --> {stamp}[^\n]*\n([^\n]+)", text)
    check(len(cues) == text.count("-->") > 0 and all(a < b and t.strip() for a, b, t in cues), "invalid cues")
    check(all(a[0] <= b[0] for a, b in zip(cues, cues[1:])), "cue order")
    end = cues[-1][1]
    check(int(end[:2]) * 3600 + int(end[3:5]) * 60 + float(end[6:].replace(",", ".")) <= duration + 1, end)
    print(f"SRT {len(cues)} cues SHA256 {hashlib.sha256(data).hexdigest()} {sub['url']}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--network", action="store_true", help="Check public metadata, ranges, FFmpeg and SRT")
    parser.add_argument("--title", action="append", help="Only probe this exact Chinese title, repeatable")
    parser.add_argument("--ffmpeg", default=os.environ.get("FFMPEG", "ffmpeg"))
    args = parser.parse_args()
    films = json.loads((CONTENT / "classics.json").read_text(encoding="utf-8"))
    validate(films)
    if args.title:
        missing = set(args.title) - {f["title"] for f in films}
        if missing:
            parser.error(f"unknown titles: {missing}")
        films = [f for f in films if f["title"] in args.title]
    measured = [(f, s) for f in films for s in f["sources"] if s.get("audioCodec") and DOWNLOAD.fullmatch(s["url"])]
    subs = [(f, s) for f in films for s in f.get("subtitles", []) if DOWNLOAD.fullmatch(s["url"]) and s["url"].endswith(".srt")]
    print(f"{len(films)} films, {len(measured)} measured Archive sources, {len(subs)} remote SRTs")
    if args.network:
        cache = {}
        for _, source in measured:
            probe(source, file_record(source["url"], cache), args.ffmpeg)
            time.sleep(2)
        for film, sub in subs:
            captions(sub, file_record(sub["url"], cache), film["durationSeconds"])
            time.sleep(2)


if __name__ == "__main__":
    main()
