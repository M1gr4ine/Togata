"""Fetch optional CC0 production country & genre facts for the bundled film IDs."""
import argparse
import json
import re
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
STATIONS = ROOT / "content/stations"
CACHE = ROOT / "artifacts/film-tags"
ENDPOINT = "https://query.wikidata.org/sparql?"
HEADERS = {"User-Agent":"TogataFilmIndex/1.11 (https://github.com/M1gr4ine/Togata)"}


def fetch(ids):
    query = ('SELECT ?id (group_concat(distinct substr(str(?p),33);separator=",") as ?region) '
             '(group_concat(distinct substr(str(?g),33);separator=",") as ?genres) '
             'WHERE {VALUES ?id { %s } ?m wdt:P345 ?id . OPTIONAL {?m wdt:P495 ?p} '
             'OPTIONAL {?m wdt:P136 ?g} } GROUP BY ?id') % " ".join(map(json.dumps,ids))
    request = urllib.request.Request(ENDPOINT+urllib.parse.urlencode({"query":query,"format":"json"}),headers=HEADERS)
    with urllib.request.urlopen(request,timeout=40) as resp:
        rows=json.load(resp)["results"]["bindings"]
    out = dict.fromkeys(ids, [[],[]])
    for row in rows:
        key = row["id"]["value"]
        if key in out:
            out[key] = [sorted(int(s) for s in row.get(f,{}).get("value","").split(",") if re.fullmatch("[0-9]{1,10}",s))
                        for f in ("region","genres")]
    return out


def read_ids():
    ids = [x[0] for x in json.loads((STATIONS/"bt-features.json").read_text(encoding="utf-8"))]
    assert all(re.fullmatch("tt[0-9]{7,10}",s) for s in ids)
    return ids


def collect():
    CACHE.mkdir(parents=True,exist_ok=True)
    file = CACHE/"wikidata.json"
    known = json.loads(file.read_text(encoding="utf-8")) if file.exists() else {}
    ids = [i for i in read_ids() if i not in known]
    for i in range(0,len(ids),350):
        start = time.monotonic()
        batch=ids[i:i+350]
        for attempt in range(4):
            try:
                known.update(fetch(batch))
                break
            except (TimeoutError, urllib.error.URLError) as err:
                if getattr(err,"code",503) not in (500,502,503,504) or attempt==3:
                    raise
                time.sleep(3*(attempt+1))
                if attempt==1:
                    batch.reverse()
        temp = file.with_suffix(".tmp")
        temp.write_text(json.dumps(known,separators=(",",":")),encoding="utf-8")
        temp.replace(file)
        print("Processed",len(known),flush=True)
        if i+350 < len(ids):
            time.sleep(max(1.1,0.7*(time.monotonic()-start)))


if __name__=="__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fetch",action="store_true")
    if parser.parse_args().fetch:
        collect()
