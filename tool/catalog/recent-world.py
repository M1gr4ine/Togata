"""Verify recent Commons and producer-published films. Network reads require --live."""
import argparse
import html
import json
from pathlib import Path
import re
import struct
from urllib.parse import parse_qs, quote, unquote, urlsplit
from urllib.request import Request, build_opener, HTTPRedirectHandler

STATION = Path(__file__).resolve().parents[2] / "content/stations/recent-world.json"
CUES = 0x1C53BB6B
DROPBOX = ("https://www.dropbox.com/scl/fi/arwfs8qf1z4gw3m1e51k2/"
           "DOMINION-20mbps-25fps-4K-original.mp4")
OFFICIAL = "https://dominionmovement.com"


class MediaRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        # Never save the temporary CDN address. Only this share needs a redirect.
        dest = urlsplit(newurl)
        if (req.full_url.startswith(DROPBOX + "?") and dest.scheme == "https"
                and dest.netloc.endswith(".dl.dropboxusercontent.com") and not dest.username):
            return super().redirect_request(req, fp, code, msg, headers, newurl)
        return None


def require(ok, context):
    if not ok:
        raise ValueError(context)


def fetch(url, mime, limit, start=None, size=None):
    headers = {"User-Agent": "Togata/1.7.0 (https://github.com/M1gr4ine/Togata)",
               "Accept-Encoding": "identity"}
    if start is not None:
        end = min(start + limit, size) - 1
        require(0 <= start <= end, "range")
        headers["Range"] = f"bytes={start}-{end}"
    with build_opener(MediaRedirect).open(Request(url, headers=headers), timeout=15) as r:
        require(r.headers.get_content_type() == mime, "MIME")
        if start is None:
            require(r.status == 200, "poster / captions")
        else:
            require(r.status == 206 and r.headers.get("Content-Range") == f"bytes {start}-{end}/{size}",
                    "server did not honor the exact range")
        data = r.read(limit + 1)
        require(0 < len(data) <= limit and (start is None or len(data) == end - start + 1), "length")
        return data


def uint(data):
    return int.from_bytes(data, "big")


def fields(data):
    """Read EBML siblings. A range may end inside the Segment or first Cluster."""
    pos = 0
    while pos < len(data):
        n = 9 - data[pos].bit_length()
        require(n <= 4 and pos + n < len(data), "element ID")
        tag = uint(data[pos:pos+n])
        pos += n
        n = 9 - data[pos].bit_length()
        require(n <= 8 and pos + n <= len(data), "element size")
        size = uint(data[pos:pos+n]) ^ (1 << (7*n))
        pos += n
        yield tag, data[pos:pos+size], pos
        pos += size


def probe(source):
    url, size = source["url"], source["bytes"]
    head = fetch(url, "video/webm", 131072, 0, size)
    segment, start = next((v, pos) for t, v, pos in fields(head) if t == 0x18538067)
    top = {t: v for t, v, _ in fields(segment)}
    info = {t: v for t, v, _ in fields(top[0x1549A966])}
    duration = struct.unpack(">d", info[0x4489])[0] * uint(info[0x2AD7B1]) / 1e9
    tracks = [dict((t, v) for t, v, _ in fields(entry))
              for tag, entry, _ in fields(top[0x1654AE6B]) if tag == 0xAE]
    video = next(track for track in tracks if uint(track[0x83]) == 1)
    audio = next(track for track in tracks if uint(track[0x83]) == 2)
    dims = {t: v for t, v, _ in fields(video[0xE0])}
    sound = {t: v for t, v, _ in fields(audio[0xE1])}
    require(video[0x86] == b"V_AV1" and audio[0x86] == b"A_OPUS" and uint(sound[0x9F]) == 2,
            "expected AV1 and stereo Opus")
    require((uint(dims[0xB0]), uint(dims[0xBA]), round(duration), round(1e9 / uint(video[0x23E383]), 3))
            == (source["width"], source["height"], source["durationSeconds"], source["fps"]), "WebM metadata")
    index = [dict((t, v) for t, v, _ in fields(entry))
             for tag, entry, _ in fields(top[0x114D9B74]) if tag == 0x4DBB]
    offset = start + next(uint(row[0x53AC]) for row in index if uint(row[0x53AB]) == CUES)
    require(uint(fetch(url, "video/webm", 8192, offset, size)[:4]) == CUES, "missing Cues")
    for pos in (size // 2, size * 9 // 10, size - 8192):
        fetch(url, "video/webm", 8192, pos, size)
    print(f"  HTTP 206, stereo Opus, WebM Cues @{offset}, 50%, 90%, tail")


def dominion(f, live):
    source, = f["sources"]
    url, size = source["url"], source["bytes"]
    require(f["year"] == 2018 and "纪录" in f["genres"] and "慎看" in f["title"]
            and f["website"] == OFFICIAL + "/download" and f["website"] in f["credit"]
            and f["poster"] == OFFICIAL + "/images/Poster-6-web-small.jpg", "Dominion attribution")
    require(re.fullmatch(re.escape(DROPBOX) + r"\?rlkey=[a-zA-Z0-9]{25}&raw=1", url)
            and (source["width"], source["height"], source["fps"]) == (3840, 2160, 25)
            and (source["codec"], source["audioCodec"]) == ("H.264", "AAC")
            and source["durationSeconds"] == f["durationSeconds"] == 7200, "Dominion source")
    tracks = {"zh-Hans": "Chinese", "zh-Hant": "Chinese_traditional", "en": "English"}
    require({track["language"]: track["url"] for track in f["subtitles"]} ==
            {k: f"{OFFICIAL}/downloads/subtitles/Dominion.{v}.srt" for k, v in tracks.items()},
            "Dominion captions")
    if not live:
        return
    page = html.unescape(fetch(f["website"], "text/html", 512*1024).decode("utf8"))
    require(DROPBOX + "?rlkey=" + parse_qs(urlsplit(url).query)["rlkey"][0] in page, "official public share")
    require(fetch(f["poster"], "image/jpeg", 512*1024).startswith(b"\xff\xd8"), "JPEG")
    for track in f["subtitles"]:
        body = fetch(track["url"], "application/x-subrip", 512*1024).decode("utf-8-sig")
        require(body.count("-->") >= 1000, "SRT")
        print("  SRT", track["language"], body.count("-->"), "cues")
    # This specific fast-start MP4 uses version-0 headers. Skip the first sample
    # table using its enclosing track size, without fetching the whole index.
    head = fetch(url, "video/mp4", 65536, 0, size)
    mvhd, mdhd, stts = (head.index(tag) for tag in (b"mvhd", b"mdhd", b"stts"))
    timescale, ticks = struct.unpack_from(">II", head, mvhd+16)
    require(round(ticks / timescale) == source["durationSeconds"], "MP4 duration")
    require(struct.unpack_from(">HH", head, head.index(b"avc1")+28) == (3840, 2160)
            and uint(head[mdhd+16:mdhd+20]) / uint(head[stts+16:stts+20]) == 25, "AVC dimensions / rate")
    first = head.index(b"trak") - 4
    sound = fetch(url, "video/mp4", 8192, first + uint(head[first:first+4]), size)
    require(b"soun" in sound and b"mp4a" in sound and b"\x04\x11\x40\x15" in sound
            and uint(sound[sound.index(b"mp4a")+20:sound.index(b"mp4a")+22]) == 2, "stereo AAC")
    for pos in (size // 2, size * 9 // 10, size - 4096):
        fetch(url, "video/mp4", 4096, pos, size)
    print("  HTTP 206, AVC 3840x2160, 25 fps, stereo AAC, 50%, 90%, tail")


def check(live):
    films = json.loads(STATION.read_text(encoding="utf8"))
    seen = set()
    require(films, "empty station")
    for f in films:
        key = f["id"]
        require(key.startswith("recent:world-") and key not in seen, key)
        seen.add(key)
        require(f["year"] >= 2018 and f["durationSeconds"] >= 3600 and f["genres"], key)
        if key == "recent:world-dominion":
            print(key, f["year"], f["durationSeconds"])
            dominion(f, live)
            continue
        source, = f["sources"]
        require(source["codec"] == "AV1" and source["audioCodec"] == "Opus" and source["bytes"] > 131072
                and source["durationSeconds"] == f["durationSeconds"]
                and (source["height"] >= 1440 or source["width"] >= 3840), key)
        match = re.fullmatch(r"https://upload\.wikimedia\.org/wikipedia/commons/([a-f0-9]/[a-f0-9]{2})/([\w%.-]+\.webm)",
                             source["url"])
        require(match, key)
        folder, file = match.groups()
        title = "File:" + unquote(file)
        require(f["website"] == "https://commons.wikimedia.org/wiki/" + quote(title, safe=":()")
                and f["website"] in f["credit"] and "https://creativecommons.org/licenses/" in f["credit"], key)
        require(f["poster"] == f"https://thumb.wikimedia.org/wikipedia/commons/thumb/{folder}/{file}/500px-{file}.jpg", key)
        print(key, f["year"], source["width"], source["height"], f["durationSeconds"])
        if live:
            probe(source)
            require(fetch(f["poster"], "image/jpeg", 512*1024).startswith(b"\xff\xd8"), "JPEG")
        for track in f["subtitles"]:
            require(track["language"] == "en" and track["url"] ==
                    "https://commons.wikimedia.org/w/api.php?action=timedtext&title=" + quote(title) +
                    "&lang=en&trackformat=vtt&origin=%2A", "same-file TimedText")
            if live:
                body = fetch(track["url"], "text/vtt", 512*1024)
                require(body.startswith(b"WEBVTT") and b"-->" in body, "TimedText")
                print("  English WebVTT", body.count(b"-->"), "cues")
    print("PASS", len(films), "recent-world entries", "online" if live else "offline")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true")
    check(parser.parse_args().live)
