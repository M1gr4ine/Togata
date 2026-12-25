"""Validate recent documentaries offline, or add bounded origin checks with --live."""
import argparse
import html
import json
import re
from urllib.parse import urlsplit

from documentaries import ROOT, FIELDS, box, check, metadata, request, verify

CONTENT = ROOT / "content"
CATALOGUE = CONTENT / "stations/recent-docs.json"
AUDIT = ROOT / "artifacts/whisper-docs"
HOME = "https://umbilical.film/"
FILM = "https://player.vimeo.com/progressive_redirect/download/770644720/rendition/"
NASA = "https://images-assets.nasa.gov/video/TheEuropaConceptv2/TheEuropaConceptv2"


def read(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def identities(film):
    return [film["id"], (film["title"], film["year"]), film.get("originalTitle", "").casefold(),
            *(source["url"] for source in film.get("sources", []))]


def validate(rows):
    seen = set()
    for path in [*CONTENT.glob("*.json"), *CATALOGUE.parent.glob("*.json")]:
        if path == CATALOGUE:
            continue
        data = read(path)
        if isinstance(data, list):
            for film in data:
                if isinstance(film, dict) and {"id", "title", "year", "sources"} <= film.keys():
                    seen.update(identities(film))
    check(rows, "empty catalogue")
    for film in rows:
        key = film["id"]
        for identity in identities(film):
            check(identity and identity not in seen, f"duplicate entry in {key}")
            seen.add(identity)
        check(film["year"] >= 2018 and film["durationSeconds"] >= 3600 and "纪录" in film["genres"], key)
        check(film["sources"] and film["website"] in film["credit"], key)
        if key == "recent:docs-europa":
            check(film["website"] == "https://images.nasa.gov/details/TheEuropaConceptv2" and
                  film["poster"] == NASA + "~medium_3.jpg" and
                  [s["url"] for s in film["subtitles"]] == [NASA + ".srt"] and
                  film["subtitles"][0]["language"] == "en", key)
        else:
            check(key == "recent:docs-umbilical-cord" and film["website"] == HOME and
                  film["poster"] == HOME + "images/ubc-social-en.jpg" and not film["subtitles"], key)
        for source in film["sources"]:
            url, height = source["url"], source["height"]
            check((source["width"], height) in {(3840, 2160), (2560, 1440)} and
                  source["durationSeconds"] == film["durationSeconds"] and
                  source["codec"] == "H.264" and source["audioCodec"] == "AAC" and
                  source["bytes"] > 8 * 1024**2 and 0 < source["fps"] <= 120 and
                  source["bitrateBps"] == round(source["bytes"] * 8 / source["durationSeconds"]), key)
            if film["website"] == HOME:
                prefix = (FILM + f"{height}p/umbilical_cord_%282022%29_-_independent_documentary_film_-_"
                          f"english_subtitles%20%28{height}p%29.mp4?loc=external&signature=")
                check(url.startswith(prefix) and re.fullmatch("[a-f0-9]{64}", url[len(prefix):]), key)
            else:
                check(url == NASA + "~orig.mp4", key)


def vimeo_range(url, start, count, size):
    # Only the producer's fixed public link is stored. Each request gets its own temporary CDN URL.
    import requests
    headers = {"Range": f"bytes={start}-{start + count - 1}", "Accept-Encoding": "identity"}
    with requests.get(url, stream=True, headers=headers, timeout=(10, 25), allow_redirects=False) as r:
        target = r.headers.get("Location", "")
        u = urlsplit(target)
        check(r.status_code == 302 and u.scheme == "https" and u.hostname and
              u.hostname.endswith(".vimeocdn.com") and not u.username and u.port in (None, 443), "Vimeo redirect")
    with requests.get(target, stream=True, headers=headers, timeout=(10, 25), allow_redirects=False) as r:
        expected = f"bytes {start}-{start + count - 1}/{size}"
        check(r.status_code == 206 and r.headers.get("Content-Range") == expected, "unexpected CDN range")
        raw = r.raw.read(count + 1)
        check(len(raw) == count and len(set(raw)) > 100, "incomplete CDN range")
        return raw


def live(film):
    if film["website"] != HOME:
        return verify(film)
    page = html.unescape(request(HOME, 2**20).decode("utf-8"))
    poster = request(film["poster"], 2**21)
    check(poster.startswith(b"\xff\xd8\xff") and poster.endswith(b"\xff\xd9"), "bad JPEG")
    routes = []
    for line in film["sources"]:
        url, size = line["url"], line["bytes"]
        check(url in page, "the download link has changed on the producer's website")
        prefix = vimeo_range(url, 0, 3 * 1024**2, size)
        check(prefix[4:8] == b"ftyp", "invalid video file")
        report = dict(**metadata(box(prefix, b"moov")), bytes=size)
        check(all(report[k] == line[k] for k in FIELDS), "video metadata changed")
        vimeo_range(url, size // 2, 65536, size)
        routes.append(dict(**report, prefixStatus=206, middleStatus=206))
    return dict(id=film["id"], posterBytes=len(poster), sources=routes)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true")
    films = read(CATALOGUE)
    validate(films)
    print(f"{len(films)} recent documentaries, {sum(len(f['sources']) for f in films)} UHD/QHD sources")
    if parser.parse_args().live:
        results = [live(f) for f in films]
        AUDIT.mkdir(parents=True, exist_ok=True)
        (AUDIT / "verified.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
        print("Verified images, captions, MP4 metadata and HTTP ranges.")
