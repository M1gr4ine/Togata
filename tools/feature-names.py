"""Optional Chinese film titles via Wikidata P345. Only public IMDb IDs are submitted."""
from pathlib import Path
import argparse
import json
import re
import time
import urllib.error
import urllib.parse
import urllib.request

SERVICE = "https://query.wikidata.org/sparql"
BATCH = 300


def names(ids):
    query = """SELECT ?id ?name WHERE {
      VALUES ?id { %s }
      ?item wdt:P345 ?id; rdfs:label ?name .
      FILTER(LANG(?name) IN ("zh-cn","zh-hans","zh"))
    }""" % " ".join(json.dumps(i) for i in ids)
    url = SERVICE + "?" + urllib.parse.urlencode({"query": query, "format": "json"})
    request = urllib.request.Request(url, headers={"User-Agent": "TogataFilmIndex/1.9 (https://github.com/M1gr4ine/Togata)"})
    with urllib.request.urlopen(request, timeout=35) as response:
        rows = json.load(response)["results"]["bindings"]
    priority = {"zh-cn": 0, "zh-hans": 1, "zh": 2}
    result = dict.fromkeys(ids, "")
    for row in sorted(rows, key=lambda r: priority.get(r["name"]["xml:lang"], 3)):
        imdb = row["id"]["value"]
        name = row["name"]["value"].strip()
        if imdb in result and not result[imdb] and 1 <= len(name) <= 110 and re.search(r"[\u3400-\u9fff]", name):
            result[imdb] = name
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--batches", type=int, default=1)
    args = parser.parse_args()
    known = json.loads(args.output.read_text(encoding="utf-8")) if args.output.exists() else {}
    for page in range(args.batches):
        source = json.loads(args.source.read_text(encoding="utf-8"))
        ids = [row["imdb"] for row in source if row["imdb"] not in known and
               re.fullmatch(r"tt[0-9]{7,10}", row["imdb"])][:BATCH]
        if not ids:
            break
        start = time.monotonic()
        try:
            result = names(ids)
        except urllib.error.HTTPError as error:
            if error.code != 429:
                raise
            raise SystemExit("Wikidata rate limit reached. Previous batches preserved.") from None
        known.update(result)
        temp = args.output.with_suffix(".tmp")
        temp.write_text(json.dumps(known, ensure_ascii=False), encoding="utf-8")
        temp.replace(args.output)
        print("IDs", len(known), "Chinese", sum(bool(v) for v in known.values()), flush=True)
        if page + 1 < args.batches:
            time.sleep(max(12, 2 * (time.monotonic() - start)))
