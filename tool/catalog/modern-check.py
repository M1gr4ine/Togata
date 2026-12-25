"""Offline inventory checks for the contemporary releases and their paired SRT tracks."""
import json
import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

from PIL import Image

CONTENT = Path(__file__).resolve().parents[2] / "content"


def check(condition, item):
    if not condition:
        raise ValueError(f"Invalid modern film data: {item}")


def remote(link):
    url = urlsplit(link)
    roots = {
        "archive.org": "/download/",
        "assets.science.nasa.gov": "/content/dam/science/cds/svs/",
        "svs.gsfc.nasa.gov": "/vis/",
    }
    check(url.scheme == "https" and url.netloc in roots and url.path.startswith(roots[url.netloc])
          and not (url.query or url.fragment) and ".." not in unquote(url.path).split("/")
          and "\\" not in unquote(url.path), link)
    return url.path


def timestamp(value):
    check(re.fullmatch(r"\d\d:[0-5]\d:[0-5]\d,\d{3}", value), value)
    h, m, s, ms = map(int, re.split("[:,]", value))
    return ((h * 60 + m) * 60 + s) * 1000 + ms


def timeline(path, duration):
    text = path.read_text("utf8").strip()
    check("\ufffd" not in text and "\0" not in text, path)
    times = []
    for i, chunk in enumerate(re.split(r"\n{2,}", text), 1):
        index, interval, lines = chunk.split("\n", 2)
        check(index == str(i) and lines.strip() and "-->" not in lines, path)
        a, b = map(timestamp, interval.split(" --> "))
        check(0 <= a < b <= (duration + 1) * 1000 and (not times or a >= times[-1][0]), (path, i))
        times.append((a, b))
    return times


def main():
    films = json.loads((CONTENT / "modern.json").read_text("utf8"))
    labels, urls, stills, tracks = set(), set(), set(), set()
    captions = cues = 0
    for film in films:
        label = film["id"]
        key = label.partition(":")[2]
        check(re.fullmatch("[a-z0-9-]+", key) and key not in labels, label)
        labels.add(key)
        duration = film["durationSeconds"]
        check(film["credit"] and film["website"].startswith("https://") and film["title"], label)
        check(film["poster"] == f"images/modern/{key}.jpg" and 0 < film["stillAtSeconds"] < duration, key)
        still = CONTENT / film["poster"]
        stills.add(still)
        with Image.open(still) as im:
            check(im.format == "JPEG" and im.size == (640, 360), key)
            im.verify()
        sizes, parents = set(), set()
        for src in film["sources"]:
            link = src["url"]
            path = remote(link)
            check(link not in urls and path.endswith((".mp4", ".mkv", ".webm")), link)
            urls.add(link)
            parents.add(link.rpartition("/")[0])
            check(src["bytes"] > 10000 and src["audioCodec"] and src["codec"]
                  and abs(src["durationSeconds"] - duration) <= 1, key)
            sizes.add((src["width"], src["height"]))
        check(any(h == 1080 and w >= 1440 for w, h in sizes), key)
        if any("nasa.gov/" in p for p in parents):
            check(sizes == {(3840, 2160), (1920, 1080)}, key)
        local = {}
        for sub in film.get("subtitles", []):
            url, lang = sub["url"], sub["language"]
            if url.startswith("https://"):
                check(remote(url).endswith((".vtt", ".srt")) and lang == "en"
                      and url.rpartition("/")[0] in parents, url)
                check((sub.get("encoding") or "") == ("windows-1252" if key == "valkaama" else ""), url)
                captions += 1
            else:
                check(lang in ("zh-Hans", "en") and url == f"subtitles/modern/{key}-{lang}.srt", key)
                check(lang not in local, url)
                tracks.add(CONTENT / url)
                local[lang] = timeline(CONTENT / url, duration)
        if local:
            check(list(local) == ["zh-Hans", "en"] and local["zh-Hans"] == local["en"], key)
            cues += len(local["en"])
    check(stills == set((CONTENT / "images/modern").glob("*")), "poster inventory")
    check(tracks == set((CONTENT / "subtitles/modern").glob("*")), "subtitle inventory")
    check(len(labels) >= 10 and len(urls) >= 15 and cues >= 218, "incomplete manifest")
    print(f"{len(labels)} modern films, {len(urls)} routes, {captions} remote and {len(tracks)} local tracks, "
          f"{cues} aligned bilingual cues")


if __name__ == "__main__":
    main()
