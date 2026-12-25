"""Collect publicly indexed film metadata without downloading torrents or video."""
import json
import os
import re
import sys
import time
import unicodedata
import urllib.parse
import requests
from pathlib import Path

BASE = "https://movies-api.accel.li/api/v2/list_movies.json"
ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / 'artifacts' / 'film-sources'
OUT = HERE / "yts-verified.json"


def key(text):
    return "".join(c for c in unicodedata.normalize("NFKD", text).casefold() if c.isalnum())


def save(rows):
    tmp = OUT.with_suffix(".tmp")
    tmp.write_text(json.dumps(rows, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    os.replace(tmp, OUT)


def main():
    HERE.mkdir(exist_ok=True, parents=True)
    discover = json.loads((ROOT / "content/discover.json").read_text(encoding="utf-8-sig"))
    chinese = {(key(m.get("originalTitle", "")), m.get("year")): m.get("title", "")
               for m in discover if m.get("originalTitle")}
    rows, seen = [], {}
    # First enumerate the 4K endpoint. Then keep going until the 1080p
    # candidate target is met, up to a hard cap of 45,000 general records.
    pages=[("2160p",page) for page in range(1,104)]+[("All",page) for page in range(1,901)]
    # Resume from the most recent console checkpoint, for example
    # --resume 2160p 40, after page 40 has been saved.
    if len(sys.argv)==1 and OUT.exists():
        raise SystemExit("A snapshot exists. Resume from its checkpoint or archive it before starting over.")
    if len(sys.argv)==4 and sys.argv[1]=="--resume":
        prior=(sys.argv[2],int(sys.argv[3]))
        if prior not in pages or not OUT.exists():
            raise ValueError("No such saved checkpoint")
        rows=json.loads(OUT.read_text(encoding="utf-8"))
        seen={r["imdb"]:r for r in rows}
        pages=pages[pages.index(prior)+1:]
    elif len(sys.argv)!=1:
        raise ValueError("Use --resume QUALITY SAVED_PAGE")
    session=requests.Session()
    session.headers.update({"User-Agent":"TogataFilmIndex/1.9 (https://github.com/M1gr4ine/Togata)"})
    previous=0.0
    for quality,page in pages:
        query = urllib.parse.urlencode({"quality":quality, "sort_by":"like_count", "order_by":"desc", "limit":50, "page":page})
        try:
            time.sleep(max(0,1-(time.monotonic()-previous)))
            previous=time.monotonic()
            with session.get(BASE+"?"+query, timeout=(5,20),stream=True,allow_redirects=False) as response:
                response.raise_for_status()
                if response.is_redirect:raise ValueError("Unexpected redirect")
                parts=[];size=0
                for part in response.iter_content(16384):
                    size+=len(part)
                    if size>2*1024*1024:raise ValueError("Response too large")
                    parts.append(part)
                data=json.loads(b"".join(parts))
        except (OSError, ValueError, requests.RequestException) as exc:
            print("STOP", quality, page, type(exc).__name__, getattr(getattr(exc,"response",None),"status_code",""), flush=True)
            raise SystemExit("Query stopped. Last completed checkpoint is preserved.")
        if data.get("status") != "ok" or not isinstance(data.get("data"), dict):
            print("STOP bad response", quality, page, flush=True)
            raise SystemExit("No valid data. Last completed checkpoint is preserved.")
        items=data["data"].get("movies") or []
        for m in items:
            imdb=m.get("imdb_code", "")
            if not re.fullmatch(r"tt[0-9]{7,10}", imdb):
                continue
            name=m.get("title_english") or m.get("title") or ""
            year=m.get("year", 0)
            minutes=m.get("runtime", 0)
            genres=m.get("genres") or []
            if not name or not isinstance(year,int) or not 1888<=year<=2026 or not isinstance(minutes,int) or minutes<60:
                continue
            if any(str(g).lower() in ("adult","documentary","short") for g in genres):
                continue
            if re.search(r"(?i)\b(?:season|episode|trailer|teaser|S\d{1,2}E\d{1,3})\b",name):
                continue
            rank={"720p":720,"1080p":1080,"1440p":1440,"2160p":2160}
            torrents=[t for t in (m.get("torrents") or []) if isinstance(t,dict) and
                      re.fullmatch(r"[0-9A-Fa-f]{40}",str(t.get("hash","")))]
            tiers=sorted(set(t.get("quality") for t in torrents if t.get("quality") in rank),key=rank.get)
            if not tiers:continue
            if imdb in seen:
                prior=seen[imdb]
                prior["qualities"]=sorted(set(prior["qualities"]+tiers),key=rank.get)
                prior["quality"]=prior["qualities"][-1]
                continue
            row={"title":chinese.get((key(name),year),name),"originalTitle":name,"year":year,
                "runtime":minutes,"imdb":imdb,"url":BASE+"?"+urllib.parse.urlencode({"query_term":imdb,"limit":5}),
                "quality":tiers[-1],"qualities":tiers,"provider":"YTS",
                "likes":m.get("like_count",0),"rating":m.get("rating",0),
                "maxSeeds":max((t.get("seeds",0) for t in torrents if isinstance(t.get("seeds",0),int)),default=0)}
            rows.append(row)
            seen[imdb]=row
        if page%10==0 or len(items)<50:
            save(rows)
            counts={tier:sum(tier in row["qualities"] for row in rows) for tier in ("2160p","1440p","1080p","720p")}
            print(f"quality={quality} page={page} candidates={len(rows)} counts={counts}",flush=True)
            if quality=="All" and counts["1080p"]>=31800 and counts["720p"]>=4600:
                break
        if len(items)<50:
            if quality=="2160p":continue
            break
    session.close()
    if rows:save(rows)
    print("DONE",len(rows),flush=True)


if __name__=="__main__":main()
