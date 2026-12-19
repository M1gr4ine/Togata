"""Offline checks for the opt-in NASA station. No HTTP requests or personal data."""
import json
import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

CONTENT = Path(__file__).resolve().parents[1] / "content"


def verify(condition, reason):
    if not condition:
        raise ValueError(reason)


def asset(url, project, extensions):
    link = urlsplit(url)
    path = unquote(link.path)
    verify(
        link.scheme == "https"
        and link.netloc == "assets.science.nasa.gov"
        and not (link.query or link.fragment or "\\" in path or ".." in path.split("/"))
        and path.startswith("/content/dam/science/cds/svs/")
        and f"/a{project:06d}/" in path
        and path.lower().endswith(extensions),
        url,
    )


def main():
    rows = json.loads((CONTENT / "stations/nasa.json").read_text("utf8"))
    verify(rows, "missing station")
    seen, urls = set(), set()
    for name in ("films", "modern", "classics", "commons"):
        for item in json.loads((CONTENT / (name + ".json")).read_text("utf8")):
            urls.update(s["url"] for s in item["sources"])
            seen.add((item["title"], item["year"]))
    for film in rows:
        key = film["id"]
        verify(re.fullmatch(r"modern:svs-[0-9]{4,6}", key) and key not in seen, key)
        project = int(key.split("-")[-1])
        name = film["title"], film["year"]
        verify(
            name not in seen
            and 1958 <= film["year"] <= 2100
            and film["originalTitle"]
            and re.search(r"[\u3400-\u9fff]", film["title"])
            and film["description"],
            key,
        )
        seen.update((name, key))
        verify(
            film["website"].startswith(("https://science.nasa.gov/svs/", "https://svs.gsfc.nasa.gov/"))
            and "NASA" in film["credit"]
            and film["durationSeconds"] >= 180,
            key,
        )
        poster = film["poster"]
        if poster.startswith("https://"):
            asset(poster, project, (".jpg", ".png"))
        else:
            verify(
                poster == f"images/stations/{project}.jpg"
                and (CONTENT / poster).read_bytes().startswith(b"\xff\xd8"),
                key,
            )
        sizes = set()
        for line in film["sources"]:
            asset(line["url"], project, (".mp4", ".webm"))
            size = line["width"], line["height"]
            verify(
                line["url"] not in urls
                and size not in sizes
                and size in ((3840, 2160), (4096, 2160), (1920, 1080))
                and abs(line["durationSeconds"] - film["durationSeconds"]) <= 1
                and line["bytes"] > 4 * 1024**2
                and 0 < line["fps"] <= 120
                and line["codec"] in ("H.264", "VP8")
                and line["audioCodec"],
                key,
            )
            urls.add(line["url"])
            sizes.add(size)
        verify(any(h == 2160 for _, h in sizes) and len(film["subtitles"]) == 1, key)
        track = film["subtitles"][0]
        verify(track["language"] == "en" and track["url"] not in urls, key)
        asset(track["url"], project, (".srt", ".vtt"))
        urls.add(track["url"])
    print(f"NASA: {len(rows)} UHD shorts with English CC, {sum(len(f['sources']) for f in rows)} routes")


if __name__ == "__main__":
    main()
