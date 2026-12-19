"""Offline verification for additional Commons movie entries."""
import hashlib
import json
import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

CONTENT = Path(__file__).resolve().parents[1] / "content"
IDS = {
    'commons:Q111747895',
    'commons:Q1136736',
    'commons:Q114027884',
    'commons:Q1193228',
    'commons:Q1217998',
    'commons:Q123906935',
    'commons:Q124134963',
    'commons:Q1246289',
    'commons:Q124798459',
    'commons:Q127956011',
    'commons:Q132552916',
    'commons:Q135677310',
    'commons:Q1589265',
    'commons:Q16060673',
    'commons:Q1754638',
    'commons:Q1795989',
    'commons:Q2144481',
    'commons:Q2172512',
    'commons:Q2570819',
    'commons:Q28465045',
    'commons:Q3015890',
    'commons:Q3018707',
    'commons:Q3221471',
    'commons:Q373141',
    'commons:Q4332239',
    'commons:Q6469562',
    'commons:Q65032685',
    'commons:Q679179',
    'commons:Q74568',
    'commons:Q7752084',
    'commons:Q7768532',
    'commons:Q858657',
    'commons:Q918401',
    'commons:Q951786',
    'commons:Q959124',
}
BASELINE = "4a6739b356279d09db111c6a02d32152e494709f74800995810d4a17bc9f8da5"


def check(value, message):
    if not value:
        raise ValueError(message)


def verify(films, old, helpers):
    # Keep this pass independent of Wikimedia availability and of Git.
    check(len(films) == len(IDS) and {f["id"] for f in films} == IDS, "extra film set")
    existing=old[:]
    for name in ("classics.json","films.json","modern.json"):
        existing.extend(json.loads((CONTENT/name).read_text(encoding="utf8")))
    previous_ids = {f["id"] for f in existing}
    previous_titles = {(f.get("originalTitle","").casefold(), f["year"]) for f in existing}
    previous_local_titles = {(f["title"].casefold(), f["year"]) for f in existing}
    previous_urls = {s["url"] for f in existing for s in f["sources"]}
    seen_ids, seen_titles, seen_urls, seen_posters = set(), set(), set(), set()
    snapshot = {}
    for f in films:
        fid = f["id"]
        check(re.fullmatch(r"commons:Q[1-9]\d*", fid, re.ASCII) is not None, f"{fid}: ID")
        qid = fid.split(":")[1]
        check(fid not in seen_ids and fid not in previous_ids, f"{fid}: duplicate ID")
        seen_ids.add(fid)
        for field in ("title", "originalTitle", "region", "director", "credit", "website"):
            check(isinstance(f[field], str) and f[field].strip()==f[field] and f[field] and "\ufffd" not in f[field], f"{fid}: {field}")
        titlekey = f["originalTitle"].casefold(), f["year"]
        check(titlekey not in seen_titles and titlekey not in previous_titles, f"{fid}: duplicate work")
        check((f["title"].casefold(),f["year"]) not in previous_local_titles, f"{fid}: duplicate local title")
        seen_titles.add(titlekey)
        check(type(f["year"]) is int and 1888 <= f["year"] <= 2100, f"{fid}: year")
        duration=f["durationSeconds"]
        check(type(duration) is int and 60 <= duration <= 86400, f"{fid}: duration")
        check(isinstance(f["genres"], list) and len(f["genres"])>0 and len(f["genres"])==len(set(f["genres"])), f"{fid}: genres")
        sources=f["sources"]
        check(isinstance(sources,list) and sources and not helpers.is_transcode(sources[0]), f"{fid}: source")
        originals=[]
        for source in sources:
            url=source["url"]
            check(url not in seen_urls and url not in previous_urls, f"{fid}: duplicate URL")
            seen_urls.add(url)
            check(type(source["durationSeconds"]) is int and abs(source["durationSeconds"]-duration)<=1, f"{fid}: cut")
            check(type(source["bytes"]) is int and source["bytes"]>10000, f"{fid}: length")
            check(source["codec"] in ("VP8","VP9","AV1") and source["audioCodec"] in ("","OPUS","VORBIS"), f"{fid}: codec")
            check(("无声轨" in source["label"]) == (not source["audioCodec"]), f"{fid}: audio label")
            check(helpers.tier(source["width"],source["height"]) in (1080,1440,2160), f"{fid}: dimension")
            if helpers.is_transcode(source):
                check(url==helpers.transcode_url(sources[0]) and source["codec"]=="VP9" and source["audioCodec"]==sources[0]["audioCodec"], f"{fid}: derivative")
            else:
                originals.append(helpers.file_name(url))
        check(f["website"]==helpers.page_url(originals[0]), f"{fid}: original source page")
        lic="Marina Elise / Cameron Strittmatter · CC BY 3.0" if qid=="Q135677310" else ("Kuman Pictures · CC BY 3.0" if qid=="Q123906935" else (
            "Dalano’s Films · CC BY 3.0" if qid=="Q124798459" else (
            "Klay Abele / MrKlay · CC BY-SA 3.0" if qid=="Q132552916" else "PD 记录")))
        check(f["credit"]==f"Wikimedia Commons · {originals[0]} · {lic} / Wikidata {qid}", f"{fid}: credit")
        check(f["poster"]==f"images/commons/{qid}.jpg", f"{fid}: poster path")
        cover=CONTENT/f["poster"]
        raw=cover.read_bytes()
        w,h=helpers.jpeg_size(raw,cover)
        check(w==500 and abs(h-w*sources[0]["height"]/sources[0]["width"])<=1, f"{fid}: poster ratio")
        sha=hashlib.sha256(raw).hexdigest()
        check(sha not in seen_posters, f"{fid}: repeated poster")
        seen_posters.add(sha)
        if "stillAtSeconds" in f:
            check(type(f["stillAtSeconds"]) is int and 0<f["stillAtSeconds"]<duration, f"{fid}: thumbnail time")
        langs=set()
        for sub in f["subtitles"]:
            lang=sub["language"]
            check(lang in ("en","zh","zh-hans") and lang not in langs, f"{fid}: subtitle language")
            langs.add(lang)
            check(sub["label"]==("English · CC" if lang=="en" else "中文 · CC"), f"{fid}: subtitle label")
            check(sub["url"]==helpers.caption_url(originals[0],lang), f"{fid}: subtitle file")
        snapshot[fid]=[f,sha]
    digest=hashlib.sha256(json.dumps(snapshot,ensure_ascii=False,sort_keys=True,separators=(",",":")).encode()).hexdigest()
    check(digest==BASELINE, f"extra metadata changed; digest {digest}")
    print(f"Commons added: {len(films)} films, {len(seen_urls)} routes, captions {sum(len(f['subtitles']) for f in films)}")


def evidence(films, artifacts):
    def read(path):
        return json.loads(path.read_text(encoding="utf8"))

    extra=artifacts/"extra-commons"
    bulk=artifacts/"commons-bulk"
    media=read(extra/"validations.json")
    sampled=read(bulk/"bulk-evidence.json")
    short=read(bulk/"short-evidence.json")
    meta=read(extra/"metadata.json")+read(extra/"qhd-meta.json")+read(bulk/"film-metadata-1440plus.json")["items"]+read(bulk/"subclass-metadata-1440plus.json")["items"]
    by_url={m["url"]:m for m in meta}
    proofs={}
    for record in list(media.values())+list(sampled.values())+list(short.values()):
        for stage in ("start","mid","hd"):
            part=record.get(stage,{})
            if part.get("sha"):
                proofs.setdefault(part["url"],{})[stage]=part
    captions={}
    for row in read(extra/"tracks-verified.json").values():
        for item in row:
            if item.get("http")==200 and item.get("cues",0)>0:
                captions[item["url"]]=item["cues"]
    for row in list(read(bulk/"bulk-captions.json").values())+list(read(bulk/"short-captions.json").values()):
        for item in row:
            if item.get("cues",0)>0:
                captions[item["url"]]=item["cues"]
    original=derivatives=tracks=0
    for film in films:
        for source in film["sources"]:
            u=source["url"]
            got=proofs.get(u,{})
            transcode="/transcoded/" in u
            check(bool(got.get("hd" if transcode else "start",{}).get("sha")),f"{film['id']}: missing sampled start")
            first=got["hd" if transcode else "start"]
            check((first["width"],first["height"],first["bytes"])==
                  (source["width"],source["height"],source["bytes"]),f"{film['id']}: sampled size")
            check(abs(first["duration"]-source["durationSeconds"])<=1,f"{film['id']}: sampled duration")
            codec=first["video"].lower()
            check(codec.startswith(source["codec"].lower()),f"{film['id']}: sampled video")
            audio=first["audio"].upper()
            check(audio.startswith(source["audioCodec"]) if source["audioCodec"] else not audio,
                  f"{film['id']}: sampled audio")
            if transcode:
                derivatives+=1
                continue
            check(u in by_url,f"{film['id']}: missing Commons metadata")
            m=by_url[u]
            check((m["width"],m["height"],m["bytes"])==(source["width"],source["height"],source["bytes"])
                  and abs(m["duration"]-source["durationSeconds"])<=1,
                  f"{film['id']}: Commons metadata mismatch")
            check(bool(got.get("mid",{}).get("sha")),f"{film['id']}: missing decoded middle")
            middle=got["mid"]
            check(0<middle["at"]<source["durationSeconds"] and 0<middle["offset"]<source["bytes"]
                  and (middle["width"],middle["height"])==(source["width"],source["height"]),
                  f"{film['id']}: invalid middle sample")
            original+=1
        for sub in film["subtitles"]:
            check(captions.get(sub["url"],0)>0,f"{film['id']}: missing subtitle sample")
            tracks+=1
    print(f"Added evidence: {original} originals with start and middle frames, {derivatives} derivative starts, {tracks} subtitle tracks")
