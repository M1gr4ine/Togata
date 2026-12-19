"""Check catalogue files offline, or sample remote MP4, WebM and Matroska files with --network."""
import argparse
import hashlib
import json
import os
import re
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlsplit

import requests
from PIL import Image

root = Path(__file__).resolve().parent.parent
content = root / "content"
ffmpeg = os.environ.get("FFMPEG", "ffmpeg")
results = root / "artifacts/films"


def wikimedia(src):
    return urlsplit(src["url"]).hostname == "upload.wikimedia.org"


def test(src):
    url = src["url"]
    start = time.perf_counter()
    info = dict(url=url)
    matroska = url.lower().endswith((".webm", ".mkv"))
    headers = {"Accept-Encoding": "identity", "User-Agent": "Togata/1.0"}
    try:
        # Commons checks request just the probe, with one outstanding range at a time.
        limited = wikimedia(src)
        end = min(src["bytes"], 2 * 1024**2) - 1 if limited else src["bytes"] - 1
        with requests.get(
            url,
            stream=True,
            headers={**headers, "Range": f"bytes=0-{end}" if limited else "bytes=0-"},
            timeout=14,
        ) as r:
            info["status"] = r.status_code
            info["contentRange"] = r.headers.get("Content-Range", "")
            if (
                r.status_code != 206
                or info["contentRange"] != f"bytes 0-{end}/{src['bytes']}"
            ):
                raise ValueError("Missing or invalid range")
            data = bytearray()
            for chunk in r.iter_content(8192):
                if not data:
                    info["first8kMs"] = round(1000 * (time.perf_counter() - start))
                data.extend(chunk)
                if len(data) >= min(src["bytes"], 2 * 1024**2):
                    break
            info["sampleBytes"] = len(data)
            info["sampleMs"] = round(1000 * (time.perf_counter() - start))
            if matroska:
                cluster = data.find(bytes.fromhex("1f43b675"))
                info["fastStart"] = (
                    data.startswith(bytes.fromhex("1a45dfa3"))
                    and 0 < data.find(bytes.fromhex("1654ae6b")) < cluster
                    and 0 < data.find(bytes.fromhex("1c53bb6b")) < cluster
                )
            else:
                info["fastStart"] = 0 < data.find(b"moov") < data.find(b"mdat")
        out = subprocess.run(
            [
                ffmpeg,
                "-hide_banner",
                "-threads",
                "2",
                "-i",
                "pipe:0",
                "-frames:v",
                "2",
                "-an",
                "-f",
                "null",
                "-",
            ],
            input=data,
            capture_output=True,
            timeout=8,
        )
        log = out.stderr.decode(errors="replace").replace("\r", "\n")
        video = re.search(r"Video: (.+)", log)
        audio = re.search(r"Audio: (.+)", log)
        info.update(video=video[1] if video else None, audio=audio[1] if audio else None)
        if out.returncode or not re.search(r"frame=\s*2\b", log):
            raise ValueError(log[-500:])
        duration = re.search(r"Duration: (\d+):(\d+):([\d.]+)", log)
        if duration:
            info["durationSeconds"] = int(duration[1]) * 3600 + int(duration[2]) * 60 + float(duration[3])
        if matroska:
            expected_video = {"AV1": "av1", "VP9": "vp9", "H.265": "hevc", "VP8": "vp8"}[src["codec"]]
            expected_audio = {"Opus": "opus", "AC-3": "ac3", "AAC": "aac", "Vorbis": "vorbis"}[src["audioCodec"]]
        else:
            expected_video, expected_audio = "h264", "aac"
        if (
            not info["fastStart"]
            or not video
            or not audio
            or not video[1].startswith(expected_video + " ")
            or not re.match(rf"{expected_audio}\b", audio[1])
            or (src.get("hdr") == "PQ" and "smpte2084" not in video[1])
            or (src.get("bitDepth") == 10 and "yuv420p10" not in video[1])
            or f"{src['width']}x{src['height']}" not in video[1]
        ):
            raise ValueError("Unexpected streams")
        offset = src["bytes"] // 2
        if limited:
            time.sleep(8)
        with requests.get(
            url, stream=True, headers={**headers, "Range": f"bytes={offset}-{offset+1023}"}, timeout=14
        ) as r:
            info["seekStatus"] = r.status_code
            info["seekRange"] = r.headers.get("Content-Range", "")
            if (
                r.status_code != 206
                or info["seekRange"] != f"bytes {offset}-{offset+1023}/{src['bytes']}"
                or len(next(r.iter_content(1024))) != 1024
            ):
                raise ValueError("Bad seek range")
        info["ok"] = True
    except Exception as exc:
        info.update(ok=False, error=str(exc))
    print(
        url.split("/")[-1],
        src["height"],
        info.get("first8kMs"),
        info.get("sampleMs"),
        info.get("ok"),
        info.get("error", "")[:120],
        flush=True,
    )
    return info


def validate(sources, filename):
    report = [None] * len(sources)
    with ThreadPoolExecutor(4) as pool:
        jobs = {i: pool.submit(test, src) for i, src in enumerate(sources) if not wikimedia(src)}
        halted = False
        for n, i in enumerate(i for i, src in enumerate(sources) if wikimedia(src)):
            if halted:
                report[i] = dict(url=sources[i]["url"], ok=False, error="Skipped after Wikimedia HTTP 429")
                continue
            if n:
                time.sleep(8)
            info = report[i] = test(sources[i])
            halted = 429 in (info.get("status"), info.get("seekStatus"))
        for i, job in jobs.items():
            report[i] = job.result()
    results.mkdir(parents=True, exist_ok=True)
    (results / filename).write_text(
        json.dumps(
            dict(finishedUtc=datetime.now(timezone.utc).isoformat(), checks=report),
            indent=2,
            ensure_ascii=False,
        ),
        encoding="utf8",
    )
    return report


def local_file(name):
    path = (content / name).resolve()
    if not path.is_relative_to(content) or not path.is_file():
        raise ValueError(f"Invalid catalogue path: {name}")
    return path


def milliseconds(timestamp):
    h, m, s, ms = map(int, re.split(r"[:.]", timestamp))
    if m >= 60 or s >= 60:
        raise ValueError(timestamp)
    return ((h * 60 + m) * 60 + s) * 1000 + ms


def check_captions(path, duration):
    header, *cues = path.read_text(encoding="utf8").strip().split("\n\n")
    if header != "WEBVTT" or not cues:
        raise ValueError(path)
    timeline = []
    last = 0
    for cue in cues:
        interval, text = cue.split("\n", 1)
        stamp = r"[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}"
        if not re.fullmatch(fr"{stamp} --> {stamp}", interval) or re.search(r"[\x00-\x09\x0b-\x1f\ufffd]|-->", text):
            raise ValueError(f"{path}: invalid WebVTT cue {cue!r}")
        start, end = map(milliseconds, interval.split(" --> "))
        if not text.strip() or not last <= start < end <= duration * 1000:
            raise ValueError(f"{path}: {cue}")
        last = end
        timeline.append((start, end))
    return timeline


def check_files(films):
    ids = set()
    remote = []
    cues = 0
    captions = set()
    bilingual = 0
    credits = local_file("CREDITS.md").read_text(encoding="utf8")
    for film in films:
        key = film["id"]
        if key in ids or not re.fullmatch("[a-z0-9-]+", key) or not film["sources"]:
            raise ValueError(key)
        ids.add(key)
        if not film["credit"] or film["credit"] not in credits:
            raise ValueError(key)
        for role in ("poster", "backdrop"):
            path = local_file(film[role])
            with Image.open(path) as im:
                if (
                    im.width < 320
                    or im.height < 480
                    or (im.width < im.height) != (role == "poster")
                ):
                    raise ValueError(path)
                im.verify()
        timelines = {}
        for sub in film["subtitles"]:
            url = sub["url"]
            if url.startswith("https://"):
                continue
            match = re.fullmatch(fr"subtitles/{re.escape(key)}\.(zh|en)\.vtt", url)
            if not match or url in captions or f"({url})" not in credits:
                raise ValueError(f"Unexpected, duplicate or uncredited subtitle: {url}")
            lang = match[1]
            if not sub.get("label") or ("中" in sub["label"]) != (lang == "zh"):
                raise ValueError(f"Incorrect subtitle label: {sub}")
            captions.add(url)
            timelines[lang] = check_captions(local_file(url), film["durationSeconds"])
            cues += len(timelines[lang])
        if "zh" in timelines and "en" in timelines:
            if "中" not in film["subtitles"][0]["label"] or timelines["zh"] != timelines["en"]:
                raise ValueError(f"Check default subtitle order and matching timelines: {key}")
            bilingual += 1
        for src in film["sources"]:
            if src["url"].startswith("https://"):
                remote.append(src)
                continue
            path = local_file(src["url"])
            if (
                path.stat().st_size != src["bytes"]
                or hashlib.sha256(path.read_bytes()).hexdigest() not in credits
            ):
                raise ValueError(path)
            subprocess.run(
                [ffmpeg, "-nostdin", "-v", "error", "-xerror", "-i", str(path), "-f", "null", "-"],
                timeout=60,
                check=True,
            )
    unlisted = {p.relative_to(content).as_posix() for p in (content / "subtitles").glob("*.vtt")} - captions
    if unlisted:
        raise ValueError(f"Unlisted subtitles: {sorted(unlisted)}")
    print(f"{len(films)} films, {len(remote)} remote sources, {bilingual} bilingual films, "
          f"{len(captions)} local tracks, {cues} local cues")
    return remote


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--network",
        action="store_true",
        help="Read up to 2 MiB plus a seek sample per remote source.",
    )
    args = parser.parse_args()
    films = json.loads(local_file("films.json").read_text(encoding="utf8"))
    sources = check_files(films)
    if args.network and not all(x["ok"] for x in validate(sources, "verification.json")):
        raise SystemExit(1)
