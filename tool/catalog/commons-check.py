"""Validate the bundled Commons catalogue offline. No network or third-party modules."""
import argparse
import hashlib
import importlib.util
import json
import re
import struct
import sys
from collections import Counter, defaultdict
from pathlib import Path
from urllib.parse import quote, unquote, urlencode

CONTENT = Path(__file__).resolve().parents[2] / "content"
SITE = "https://commons.wikimedia.org"
UPLOAD = "https://upload.wikimedia.org/wikipedia/commons/"
CAPTIONS = {"en": "English · CC", "zh": "中文 · CC"}
# Reviewed set. See docs/海外公版.md before changing these two constants.
BASELINE = "5bdd06935984cd866bee47ca46ef3f124134fe8a1770e5fda236b1ef6483e0c4"
EXPECTED = dict(films=150, routes=160, transcodes=7, uhd=6, qhd=9, hd=135, audio=65, en=18, zh=3, stills=15)


def require(ok, message):
    if not ok:
        raise ValueError(message)


def load(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def text(value):
    return isinstance(value, str) and value.strip() == value and value and "\ufffd" not in value


def integer(value, lower=1):
    return type(value) is int and value >= lower


def tier(width, height):
    # Keep the same thresholds as src/Togata.Core/VideoQuality.cs.
    if width >= 7680 or height >= 4320:
        return 4320
    if width >= 3840 or height >= 2160:
        return 2160
    if height >= 1440:
        return 1440
    return 1080 if width >= 1920 or height >= 1072 else 0


def file_name(url):
    encoded = url.rsplit("/", 1)[-1]
    name = unquote(encoded, errors="strict")
    require(re.fullmatch(r"[^/\\#%\x00-\x20\x7f]+\.webm", name), f"invalid WebM filename: {url}")
    # Commons places originals under the first one and two MD5 hex digits of the file key.
    digest = hashlib.md5(name.encode("utf-8"), usedforsecurity=False).hexdigest()
    expected = f"{UPLOAD}{digest[:1]}/{digest[:2]}/{quote(name, safe='')}"
    require(url == expected, f"not a canonical Commons original: {url}")
    return name.replace("_", " ")


def page_url(name):
    return SITE + "/wiki/File:" + quote(name.replace(" ", "_"), safe="(),")


def caption_url(name, lang):
    query = urlencode(dict(action="timedtext", title="File:" + name.replace(" ", "_"),
                           lang=lang, trackformat="vtt", origin="*"))
    return SITE + "/w/api.php?" + query


def jpeg_size(data, path):
    """Read JPEG marker lengths up to the first scan, including progressive JPEGs."""
    require(data[:2] == b"\xff\xd8" and data[-2:] == b"\xff\xd9", f"not a JPEG: {path}")
    pos, dimensions = 2, None
    while pos + 4 < len(data):
        require(data[pos] == 255, f"bad JPEG marker: {path}")
        marker = data[pos + 1]
        if marker == 255:
            pos += 1
            continue
        size = int.from_bytes(data[pos+2:pos+4], "big")
        require(size >= 2 and pos + 2 + size <= len(data), f"bad JPEG length: {path}")
        if marker in (0xC0, 0xC1, 0xC2):
            require(size >= 8, f"bad JPEG frame: {path}")
            height, width = struct.unpack_from(">HH", data, pos + 5)
            dimensions = width, height
        if marker == 0xDA:
            require(dimensions and pos + size + 4 < len(data), f"empty JPEG scan: {path}")
            return dimensions
        pos += size + 2
    raise ValueError(f"no JPEG scan: {path}")


def transcode_url(original):
    relative = original["url"].removeprefix(UPLOAD)
    key = relative.rsplit("/", 1)[-1]
    return f"{UPLOAD}transcoded/{relative}/{key}.1080p.vp9.webm"


def is_transcode(source):
    return source["url"].startswith(UPLOAD + "transcoded/")


def validate_source(source, duration, preferred):
    require(integer(source["width"]) and integer(source["height"]), f'{source["url"]}: dimensions')
    if is_transcode(source):
        # Only direct VP9 WebM derivatives of this release, never a separate DASH track.
        name = file_name(preferred["url"])
        require(source["url"] == transcode_url(preferred) and preferred["height"] >= 1440
                and source["height"] == 1080 and source["codec"] == "VP9"
                and source["audioCodec"] == preferred["audioCodec"] in ("OPUS", "")
                and source["durationSeconds"] == preferred["durationSeconds"]
                and abs(source["width"] - preferred["width"] * 1080 / preferred["height"]) <= 1
                and "官方转码" in source["label"], f"{name}: invalid 1080p derivative")
    else:
        name = file_name(source["url"])
        require("官方转码" not in source["label"], f"{name}: unexpected derivative label")
    w, h = source["width"], source["height"]
    require(tier(w, h) in (1080, 1440, 2160), f"{name}: dimensions")
    require(integer(source["bytes"]) and integer(source["durationSeconds"], 2400)
            and abs(source["durationSeconds"] - duration) <= 1, f"{name}: size or duration")
    require(source["codec"] in ("VP8", "VP9", "AV1") and source["audioCodec"] in ("", "OPUS", "VORBIS"),
            f"{name}: codecs")
    require(text(source["label"]) and ("无声轨" in source["label"]) == (not source["audioCodec"]),
            f"{name}: audio label")
    require(source.get("bitDepth", 8) in (8, 10, 12) and
            ("hdr" not in source or source["hdr"] == "PQ" and source["bitDepth"] >= 10), f"{name}: HDR")
    return name


def validate(films):
    require(type(films) is list and films, "expected a non-empty film list")
    seen = defaultdict(set)
    tiers, routes, codecs, audio, languages = (Counter() for _ in range(5))
    has_audio = with_cc = stills = 0
    snapshot = {}
    for film in films:
        fid = film["id"]
        require(re.fullmatch(r"commons:Q[1-9]\d*", fid, re.ASCII), f"invalid ID: {fid}")
        qid = fid.split(":")[1]
        for key in ("id", "title", "originalTitle", "website", "poster", "credit", "region", "director"):
            v = film[key]
            require(text(v), f"{fid}: blank {key}")
            if key not in ("director", "region"):
                require(v not in seen[key], f"{fid}: duplicate {key}")
                seen[key].add(v)
        genres = film["genres"]
        require(type(genres) is list and genres and all(map(text, genres))
                and len(set(genres)) == len(genres), f"{fid}: genres")
        duration = film["durationSeconds"]
        require(integer(film["year"], 1888) and integer(duration, 2400), f"{fid}: year or duration")
        src = film["sources"]
        require(type(src) is list and src, f"{fid}: no sources")
        names = {}
        require(not is_transcode(src[0]), f"{fid}: primary must be an original")
        for s in src:
            n = validate_source(s, duration, src[0])
            require(s["url"] not in seen["files"], f"{fid}: duplicate video {n}")
            seen["files"].add(s["url"])
            if is_transcode(s):
                seen["transcodes"].add(s["url"])
            else:
                names[n] = s
            routes[tier(s["width"], s["height"])] += 1
            codecs[s["codec"]] += 1
            audio[s["audioCodec"] or "none"] += 1
        tiers[max(tier(s["width"], s["height"]) for s in src)] += 1
        has_audio += any(s["audioCodec"] for s in src)
        # The File page supplies the poster. A preferred SDR or original stream can come first.
        main = next((n for n in names if page_url(n) == film["website"]), None)
        require(main and film["credit"] == f"Wikimedia Commons · {main} · PD 记录 / Wikidata {qid}",
                f"{fid}: File page or credit does not match a source")
        seek = film.get("stillAtSeconds")
        if "stillAtSeconds" in film:
            require(integer(seek) and seek < names[main]["durationSeconds"], f"{fid}: poster time")
            stills += 1
        require(film["poster"] == f"images/commons/{qid}.jpg", f"{fid}: unexpected poster path")
        poster = CONTENT / film["poster"]
        data = poster.read_bytes()
        w, h = jpeg_size(data, poster)
        require(w == 500 and abs(h - w * names[main]["height"] / names[main]["width"]) <= 0.51,
                f"{fid}: poster dimensions {w}x{h}")
        sha = hashlib.sha256(data).hexdigest()
        require(sha not in seen["posters"], f"{fid}: duplicate poster")
        seen["posters"].add(sha)
        subtitles = film["subtitles"]
        require(type(subtitles) is list, f"{fid}: subtitles")
        tracks = {}
        for c in subtitles:
            lang = c["language"]
            require(lang in CAPTIONS and lang not in tracks and c["label"] == CAPTIONS[lang],
                    f"{fid}: CC language or label")
            require(c["url"] == caption_url(next(iter(names)), lang), f"{fid}: CC file mismatch")
            languages[lang] += 1
            tracks[lang] = c["url"]
        with_cc += bool(tracks)
        snapshot[fid] = [film["website"], duration, src, sha, seek, tracks]
    digest = hashlib.sha256(json.dumps(snapshot, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    summary = dict(films=len(films), routes=len(seen["files"]), transcodes=len(seen["transcodes"]),
                   uhd=tiers[2160], qhd=tiers[1440],
                   hd=tiers[1080], audio=has_audio, en=languages["en"], zh=languages["zh"], stills=stills)
    print("Commons:", summary, "CC films:", with_cc)
    print("Routes:", dict(routes), "video:", dict(codecs), "audio:", dict(audio))
    return digest, summary


def samples(root, folder, key):
    rows = {}
    for path in (root / folder).glob("*.json"):
        row = load(path)
        require(row[key] not in rows, f"{path}: duplicate sample")
        rows[row[key]] = row
    return rows


def check_probe(probe, source, count):
    name = probe["name"]
    require(probe["code"] == 206 and probe["n"] == count and probe["size"] == source["bytes"]
            and probe["range"] == f"bytes 0-{count - 1}/{source['bytes']}", f"{name}: HTTP range")
    require((probe["w"], probe["h"]) == (source["width"], source["height"])
            and probe["codec"].upper() == source["codec"]
            and probe.get("audio", "").upper() == source["audioCodec"]
            and probe.get("depth") == source.get("bitDepth") and probe.get("hdr") == source.get("hdr"),
            f"{name}: sampled stream metadata")


def check_commons(info, source):
    url = source["url"]
    name = file_name(url)
    ext = info["extmetadata"]
    require(ext["License"]["value"] == "pd" and ext["Copyrighted"]["value"] == "False",
            f"{name}: Commons PD record")
    require(info["url"].split("?")[0] == url and info["descriptionurl"] == page_url(name)
            and info["mime"] == "video/webm", f"{name}: Commons file location")
    require((info["size"], info["width"], info["height"])
            == (source["bytes"], source["width"], source["height"])
            and abs(info["duration"] - source["durationSeconds"]) <= 0.5, f"{name}: Commons measurements")


def check_thumbnail(root, film, index, info, alternatives):
    seek = film.get("stillAtSeconds")
    name = file_name(info["url"].split("?")[0])
    if seek and seek not in alternatives:
        alternatives[seek] = load(root / f"alt-{seek}.json")
    thumb = alternatives[seek][name] if seek else info
    key = name.replace(" ", "_")
    suffix = f"seek={seek}-" if seek else ""
    path = unquote(thumb["thumburl"].split("?")[0])
    require(path.startswith("https://thumb.wikimedia.org/wikipedia/commons/thumb/")
            and path.endswith(f"/{key}/500px-{suffix}{key}.jpg"), f"{name}: thumbnail URI")
    source = root / "thumbs" / (f"{index}-{seek}.jpg" if seek else f"{index}.jpg")
    data = source.read_bytes()
    require(data == (CONTENT / film["poster"]).read_bytes() and
            jpeg_size(data, source) == (thumb["thumbwidth"], thumb["thumbheight"]),
            f"{name}: thumbnail differs from sampled image")


def check_derivative(film, s, info, candidate, verified):
    primary = film["sources"][0]
    url, name = s["url"], file_name(primary["url"])
    choices = [c for c in candidate["choices"] if c["src"] == primary]
    require(len(choices) == 1, f"{name}: missing or ambiguous original")
    choice = choices[0]
    direct = choice["direct"]
    require(choice["page"] == "File:" + name and choice["description"] == info["descriptionurl"]
            and direct in info["derivatives"] and direct["src"] == url
            and direct["transcodekey"] == "1080p.vp9.webm"
            and (direct["width"], direct["height"]) == (s["width"], s["height"]),
            f"{name}: unlisted derivative")
    require(verified["result"] == "verified" and verified["url"] == url
            and verified["original"] == primary["url"] and verified["page"] == choice["description"]
            and verified["runtime"] == candidate["runtime"] == film["durationSeconds"]
            and verified["cc"] == candidate["cc"] == film["subtitles"]
            and choice["CCmatch"] is True and verified["sameCC"] is True,
            f"{name}: release or CC mismatch")
    proof = verified["evidence"]
    size = s["bytes"]
    require(proof["bytes"] == size and proof["head"] == f"bytes 0-262143/{size}"
            and proof["tail"] == f"bytes {size-131072}-{size-1}/{size}",
            f"{name}: derivative range samples")
    span = proof["duration"]
    delta = span - info["duration"]
    require(verified["sourceDuration"] == choice["recordedDuration"] == info["duration"]
            and abs(delta) <= 0.5 and round(delta, 3) == verified["deltaSeconds"]
            and abs(span - s["durationSeconds"]) <= 0.5, f"{name}: derivative duration")
    last_time, last_pos = proof["lastCue"]
    require(integer(proof["cueCount"]) and 0 <= last_time < span
            and 0 <= last_pos < proof["cueOffset"] < size
            and proof["cueOffset"] >= size - 131072, f"{name}: WebM index")
    # The Commons MIME codec string can list Opus even for a silent file.
    decoded = proof["decoded"]
    require((proof["w"], proof["h"]) == (decoded["width"], decoded["height"])
            == (s["width"], s["height"]) and integer(decoded["frames"])
            and proof["audio"] == verified["origAudio"] == s["audioCodec"]
            and integer(decoded["audioBlocks"], 0)
            and bool(decoded["audioBlocks"]) == bool(s["audioCodec"]),
            f"{name}: derivative stream metadata")


def evidence(films, root):
    wikidata = defaultdict(list)
    for row in load(root / "wd.json"):
        wikidata[row["film"].rsplit("/", 1)[-1]].append(row)
    pages = {}
    for path in (root / "common").glob("*.json"):
        for page in load(path)["query"]["pages"]:
            if page.get("videoinfo") and page["title"].startswith("File:"):
                pages[page["title"][5:]] = page["videoinfo"][0]
    index = load(root / "commons-index.json")
    require(set(index) == {f["id"] for f in films} and len(set(index.values())) == len(films)
            and all(integer(x, 0) for x in index.values()), "invalid thumbnail index")
    small = samples(root, "heads", "name")
    large = samples(root, "ultra", "name")
    captions = samples(root, "captions", "url")
    alternatives = {}
    head_count = larger_count = cue_count = derivatives = 0
    if any(is_transcode(s) for f in films for s in f["sources"]):
        hd = root.parent / "commons-hd"
        choices = {c["id"]: c for c in load(hd / "candidates.json")}
        verified = {v["id"]: v for v in load(hd / "evidence.json")}
    for film in films:
        fid = film["id"]
        qid = fid.split(":")[1]
        # wd.json holds the projected rows of the PD query, not full Wikidata claims.
        rows = [r for r in wikidata[qid] if r["film"] == "http://www.wikidata.org/entity/" + qid
                and r["video"].startswith("http://commons.wikimedia.org/wiki/Special:FilePath/")
                and float(r["runtime"]) >= 40 and r["year"][:4] == str(film["year"])]
        files = {unquote(r["video"].rsplit("/", 1)[-1]).replace("_", " ") for r in rows}
        require(set(film["director"].split(" / ")) <= {r.get("dir") for r in rows},
                f"{fid}: director missing in Wikidata result")
        preferred = file_name(film["sources"][0]["url"])
        for s in film["sources"]:
            if is_transcode(s):
                check_derivative(film, s, pages[preferred], choices[fid], verified[fid])
                derivatives += 1
                continue
            name = file_name(s["url"])
            require(name in files, f"{fid}: {name} missing in Wikidata result")
            check_commons(pages[name], s)
            initial = small[name]
            if initial["code"] == 206:
                check_probe(initial, s, 49152)
                head_count += 1
            if initial["code"] != 206 or tier(s["width"], s["height"]) >= 1440 or name in large:
                require(name in large and large[name]["ok"] is True, f"{name}: no successful large probe")
                check_probe(large[name], s, 786432)
                larger_count += 1
            if film["website"] == page_url(name):
                check_thumbnail(root, film, index[fid], pages[name], alternatives)
        for sub in film["subtitles"]:
            url, lang = sub["url"], sub["language"]
            sample = captions[url]
            require(any(t["src"] == url and t["srclang"] == lang and t["type"] == "text/vtt"
                        for t in pages[preferred]["timedtext"]), f"{fid}: unlisted CC")
            require(sample["code"] == 200 and sample["vtt"] is True and sample["language"] == lang
                    and sample["name"] == preferred and integer(sample["size"]) and integer(sample["cues"])
                    and re.fullmatch(r"[a-f0-9]{64}", sample["sha256"]), f"{fid}: CC sample")
            cue_count += sample["cues"]
    print(f"Evidence: {head_count} small + {larger_count} large HTTP 206 samples, "
          f"{derivatives} derivatives, {cue_count} VTT cues")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence", type=Path, help="Also verify recorded samples, e.g. artifacts/international")
    parser.add_argument("--added-evidence", type=Path, help="Also verify new sampled media and subtitles, e.g. artifacts")
    args = parser.parse_args()
    films = load(CONTENT / "commons.json")
    spec = importlib.util.spec_from_file_location("commons_extra", Path(__file__).with_name("commons-extra-check.py"))
    require(spec is not None and spec.loader is not None, "missing extra validation module")
    extra_check = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(extra_check)
    old = [f for f in films if f["id"] not in extra_check.IDS]
    added = [f for f in films if f["id"] in extra_check.IDS]
    digest, summary = validate(old)
    if args.evidence:
        evidence(old, args.evidence)
    require(summary == EXPECTED and digest == BASELINE,
            f"reviewed set changed, observed EXPECTED={summary}, BASELINE={digest}")
    extra_check.verify(added, old, sys.modules[__name__])
    if args.added_evidence:
        extra_check.evidence(added, args.added_evidence)
    print("Commons checks passed.")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, IndexError, TypeError, ValueError, AttributeError, OSError) as error:
        print(f"Commons check failed: {error}", file=sys.stderr)
        raise SystemExit(1)
