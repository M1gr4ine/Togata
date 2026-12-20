"""Match cleaned title listings to indexed feature-length editions, without storing magnets."""
import argparse
import json
from pathlib import Path
import re
import unicodedata

STATIONS = Path(__file__).resolve().parents[1] / "content" / "stations"


def key(text):
    return "".join(ch for ch in unicodedata.normalize("NFKD", text.casefold()) if ch.isalnum())


def read(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def combine(folder):
    reference = {}
    for imdb, name, local, year, minutes, mask, prior in read(STATIONS / "bt-features.json"):
        reference[(key(name), year)] = (imdb, name, local, minutes * 60, prior, mask)
    for film in read(STATIONS.parent / "discover.json"):
        if film.get("durationSeconds", 0) >= 3600 and film.get("originalTitle"):
            reference.setdefault((key(film["originalTitle"]), film["year"]),
                                 ("", film["originalTitle"], film["title"], film["durationSeconds"], 0, 0))
    occupied = {(r["provider"], key(r["originalTitle"]), r["year"]) for source in
                ["bt-qhd", "bt-russia"] for r in read(STATIONS / (source + ".json"))}
    output = []
    def include(row):
        identity = key(row["originalTitle"]), row["year"]
        site = row["provider"]
        if (site, *identity) in occupied or row["durationSeconds"] < 3600:
            return
        if site == "Rutor":
            if not re.fullmatch(r"https://rutor\.info/torrent/\d+/[A-Za-z0-9_.*-]+", row["url"]):
                return
        elif site != "NNM-Club" or not re.fullmatch(r"https://nnmclub\.to/forum/viewtopic\.php\?t=\d+", row["url"]):
            return
        if identity in reference:
            imdb, _, local, _, prior, _ = reference[identity]
            row["imdb"] = imdb
            if local:
                row["title"] = local
            if prior:
                row["upgradeFrom"] = prior
        if len(row["originalTitle"]) > 110 or re.match(r"^[A-Za-z]:", row["originalTitle"]):
            return
        if "magnet:" in str(row).lower() or set(row) - {"title", "originalTitle", "year", "durationSeconds", "url",
                "imdb", "provider", "quality", "seedersAtCheck", "sizeGB", "searchUrl", "upgradeFrom"}:
            raise ValueError("Unexpected fields in public information")
        occupied.add((site, *identity))
        output.append(row)

    for filename in ["matches.json", "qhd-extra.json", "nnm4k.json"]:
        path = folder / filename
        if path.exists():
            for item in read(path):
                include(item)

    best = {}
    for entry in read(folder / "rutor-2160-listings.json"):
        title = entry["name"]
        match = re.match(r"^.*?\s/\s(.+?)\s*\(((?:19|20)\d{2})\)", title)
        if not match or entry["seedersAtCheck"] < 1 or not re.search(r"(?i)\b2160p\b", title):
            continue
        if re.search(r"(?i)upscale|\bAI\b|camrip|ts-rip|telesync|trailer|preview|трейлер", title):
            continue
        ids = {(key(s), int(match[2])) for s in re.split(r"\s/\s", match[1])} & reference.keys()
        if len(ids) != 1:
            continue
        ident = ids.pop()
        rank = ("WEB-DL" in title.upper(), entry["seedersAtCheck"], -abs((entry["sizeGB"] or 100) - 20))
        if ident not in best or best[ident][0] < rank:
            best[ident] = (rank, entry)
    for ident, (_, entry) in best.items():
        imdb, name, local, seconds, prior, mask = reference[ident]
        include(dict(title=local or name, originalTitle=name, year=ident[1], imdb=imdb, url=entry["url"],
                     quality="2160p", provider="Rutor", seedersAtCheck=entry["seedersAtCheck"],
                     sizeGB=entry["sizeGB"], durationSeconds=seconds))
    return sorted(output, key=lambda row: (not row.get("upgradeFrom"), -row["year"], row["originalTitle"]))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    args = parser.parse_args()
    rows = combine(args.folder)
    assert rows and len(set(row["url"] for row in rows)) == len(rows)
    print("Russian listings", len(rows), "1440p", sum(row["quality"] == "1440p" for row in rows))
    data = ",\n".join(json.dumps(r, ensure_ascii=False, separators=(",", ":")) for r in rows)
    (STATIONS / "bt-upgrades.json").write_text("[\n" + data + "\n]\n", encoding="utf-8", newline="\n")
