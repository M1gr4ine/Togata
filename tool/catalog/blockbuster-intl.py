"""Match the bundled movie directory to YTS JSON's 2160p catalogue.

Only public metadata is requested. No torrent, magnet, or video is downloaded.
Run: python -B -X utf8 tool/catalog/blockbuster-intl.py
"""
import json
import os
import re
import time
import sys
import unicodedata
import urllib.parse
import urllib.request
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor

ROOT = Path(__file__).resolve().parents[2]
URL = "https://movies-api.accel.li/api/v2/list_movies.json"
OUT = ROOT / "content/stations/bt-international.json"


def key(text):
    text = unicodedata.normalize("NFKD", text).casefold()
    return "".join(c for c in text if c.isalnum())


def fetch(page):
    query = urllib.parse.urlencode({"quality": "2160p", "sort_by": "like_count",
                                    "order_by": "desc", "limit": 50, "page": page})
    request = urllib.request.Request(URL + "?" + query, headers={"User-Agent": "Togata/1.7.0"})
    with urllib.request.urlopen(request, timeout=20) as response:
        payload = json.load(response)
    if payload.get("status") != "ok" or not isinstance(payload.get("data"), dict):
        raise ValueError("Unexpected movie API response")
    return payload["data"]


def search(film):
    query = urllib.parse.urlencode({"query_term":film["originalTitle"], "limit":10})
    request = urllib.request.Request(URL + "?" + query, headers={"User-Agent":"Togata/1.7.0"})
    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            body = json.load(response)
        if body.get("status") != "ok":
            return film, []
        return film, body.get("data", {}).get("movies") or []
    except (OSError, ValueError):
        return film, []


def main():
    directory = json.loads((ROOT / "content/discover.json").read_text(encoding="utf-8-sig"))
    wanted = {}
    for rank, film in enumerate(directory):
        year = film.get("year", 0)
        title = film.get("originalTitle", "")
        if not (2022 <= year <= 2026 and title and film.get("durationSeconds", 0) >= 3600):
            continue
        wanted.setdefault((key(title), year), (rank, film))
    found = {}
    total = 0
    targeted = "--targeted" in sys.argv
    if targeted and OUT.is_file():
        for item in json.loads(OUT.read_text(encoding="utf-8")):
            pair = wanted.get((key(item["originalTitle"]), item["year"]))
            if pair:
                found[item["imdb"]] = (pair[0], item)
    for page in (() if targeted else range(1, 41)):
        data = fetch(page)
        total = data.get("movie_count", 0)
        movies = data.get("movies") or []
        for item in movies:
            year = item.get("year", 0)
            if not (2022 <= year <= 2026) or item.get("runtime", 0) < 60:
                continue
            imdb = item.get("imdb_code", "")
            if not re.fullmatch(r"tt[0-9]{7,10}", imdb):
                continue
            pair = wanted.get((key(item.get("title_english", "")), year)) or wanted.get((key(item.get("title", "")), year))
            if not pair:
                continue
            rank, film = pair
            runtime = int(item["runtime"])*60
            if abs(runtime-film["durationSeconds"]) > max(180, int(film["durationSeconds"]*.04)):
                continue
            if not any(t.get("quality") == "2160p" for t in item.get("torrents", [])):
                continue
            found[imdb] = (rank, {"title":film["title"], "originalTitle":film["originalTitle"],
                "year":year, "imdb":imdb,
                "url":URL+"?"+urllib.parse.urlencode({"query_term":imdb,"limit":5}),
                "quality":"2160p", "provider":"YTS"})
        print(f"page {page}: {len(movies)} records, {len(found)} matched", flush=True)
        if len(movies) < 50 or page*50 >= total:
            break
        time.sleep(.2)
    # Popular titles that are missing from the first 2,000 ranked results
    # are looked up directly. A maximum of three short requests run at once.
    candidates = [f for _, f in sorted(wanted.values(), key=lambda x:x[0])][:200]
    with ThreadPoolExecutor(max_workers=3) as pool:
        for film, movies in pool.map(search, candidates):
            for item in movies:
                imdb=item.get("imdb_code", "")
                runtime=int(item.get("runtime", 0))*60
                if not re.fullmatch(r"tt[0-9]{7,10}", imdb) or item.get("year") != film["year"]:
                    continue
                if key(film["originalTitle"]) not in (key(item.get("title", "")), key(item.get("title_english", ""))):
                    continue
                if abs(runtime-film["durationSeconds"]) > max(180, int(film["durationSeconds"]*.04)):
                    continue
                if not any(t.get("quality") == "2160p" for t in item.get("torrents", [])):
                    continue
                rank=wanted[(key(film["originalTitle"]),film["year"])][0]
                found[imdb]=(rank, {"title":film["title"],"originalTitle":film["originalTitle"],
                    "year":film["year"],"imdb":imdb,
                    "url":URL+"?"+urllib.parse.urlencode({"query_term":imdb,"limit":5}),
                    "quality":"2160p","provider":"YTS"})
                break
    print(f"Direct queries added matches, total {len(found)}", flush=True)
    result = [item for _, item in sorted(found.values(), key=lambda x:x[0])]
    if not result:
        raise ValueError("No confirmed films; leaving previous catalogue untouched")
    temp = OUT.with_suffix(".tmp")
    temp.write_text(json.dumps(result, ensure_ascii=False, indent=2)+"\n", encoding="utf-8")
    os.replace(temp, OUT)
    if targeted:
        print(f"Verified {len(result)} total matches after direct queries")
    else:
        print(f"Verified {len(result)} matches from {total} 2160p entries")


if __name__ == "__main__":
    main()
