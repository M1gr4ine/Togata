"""Build the title/year -> provider IDs index. Never persist remote playback addresses."""
import argparse
import json
import re
import time
import unicodedata
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from datetime import date
from pathlib import Path
from urllib.parse import urlsplit

CONTENT = Path(__file__).resolve().parents[2] / "content"
FILE = CONTENT / "site-index.json"
ART_HOST = {
    "suoniapi.com": "snzypic.vip",
    "caiji.shandianzy.vip": "shandianpic.vip",
    "cj.yayazy.net": "pic.yayazy.info",
}
ART_PATH = re.compile(r"/upload/vod/[0-9]{8}-[0-9]{1,3}/[a-f0-9]{32}\.jpg")
REGION = re.compile(r"[\u3400-\u9fff]{1,12}(?:、[\u3400-\u9fff]{1,12}){0,5}")
GENRES = set("剧情 科幻 动作 动画 喜剧 爱情 犯罪 悬疑 战争 奇幻 冒险 恐怖 纪录 惊悚 历史 灾难 传记 武侠 家庭 音乐 歌舞 运动 古装 西部".split())
SUFFIX = re.compile(
    r"\s*(?:国语版?|國語版?|粤语版?|粵語版?|原声版?|原聲版?|普通话版?|英语版?|日语版?|中字|中文字幕|高清|蓝光|正片|完整版|HD|BD|1080P|1440P|2160P|2K|4K)\s*$",
    re.I,
)
BLOCK = re.compile(r"付费|会员|收费|点播券|购买|VIP|试看|成人|伦理|色情|解说|预告片|花絮|混剪|剧集|第.{1,4}季", re.I)
FLAGS = (
    "vod_pwd",
    "vod_pwd_play",
    "vod_points",
    "vod_points_play",
    "vod_is_vip",
    "vod_lock",
    "vod_total_points",
    "vod_pay",
    "vod_price",
    "vod_trysee",
    "vod_is_pay",
    "vod_group_id",
    "is_pay",
)


def require(test, reason):
    if not test:
        raise ValueError(reason)


def title_of(raw):
    title = raw.strip()
    for _ in range(3):
        shorter = SUFFIX.sub("", title).strip()
        if len(shorter) < 2 or shorter == title:
            break
        title = shorter
    return title


def eligible(item):
    if item.get("private") or item.get("direct", 1) == 0 or str(item.get("vod_status")) == "0":
        return False
    if any(str(item.get(k, "")).lower() not in ("", "0", "no", "false") for k in FLAGS):
        return False
    if str(item.get("is_free", "")).lower() not in ("", "1", "yes", "true", "免费", "免費"):
        return False
    if any(BLOCK.search(str(item.get(k, ""))) for k in ("vod_name", "vod_class", "vod_remarks", "vod_tag")):
        return False
    if "vod_play_url" in item and not re.search(
        r"https://[^#\s?]+\.m3u8(?:[?#$]|$)", item["vod_play_url"], re.I
    ):
        return False
    return True


def metadata(station, row):
    result = {}
    host = ART_HOST.get(urlsplit(station["url"]).hostname)
    link = row.get("vod_pic") or ""
    if host and link.startswith(f"https://{host}/") and ART_PATH.fullmatch(link[len(host) + 8 :]):
        result["poster"] = link
    region = re.sub(r"[,，/、\s]+", "、", (row.get("vod_area") or "").strip())
    if REGION.fullmatch(region):
        result["region"] = region
    names = (row.get("vod_class") or "").replace("纪录片", "纪录")
    tags = [g for g in re.split(r"[,，/、\s]+", names) if g in GENRES]
    if tags:
        result["genres"] = list(dict.fromkeys(tags))[:4]
    return result


def indexed(station, rows):
    films = defaultdict(set)
    cards = defaultdict(dict)
    seen = set()
    for row in rows:
        if not eligible(row):
            continue
        require(row["type_name"] == station["indexCategory"], "unexpected category")
        title = title_of(row["vod_name"])
        number, year = int(row["vod_id"]), int(row["vod_year"])
        require(number not in seen and 0 < number < 2**31, "invalid ID or repeated page")
        require(1880 <= year <= 2100 and 0 < len(title) <= 120, "invalid movie metadata")
        seen.add(number)
        films[title, year].add(number)
        for key, value in metadata(station, row).items():
            cards[title, year].setdefault(key, value)
    require(films, "empty catalogue")
    return dict(
        url=station["url"],
        films=[
            dict(title=t, year=y, ids=sorted(ids), **cards[t, y]) for (t, y), ids in sorted(films.items())
        ],
    )


def fetch(session, station):
    def page(**query):
        time.sleep(1.6)
        with session.get(
            station["url"], params=query, timeout=(8, 20), stream=True, allow_redirects=False
        ) as r:
            require(r.status_code == 200, (station["name"], r.status_code))
            body = bytearray()
            for chunk in r.iter_content(65536):
                body.extend(chunk)
                require(len(body) <= 2**21, "oversized metadata")
        data = json.loads(body)
        require(str(data.get("code")) in ("1", "200"), "unexpected response")
        return data

    categories = page(ac="list", pg=1)["class"]
    ids = [int(c["type_id"]) for c in categories if c["type_name"] == station["indexCategory"]]
    require(len(ids) == 1 and ids[0] > 0, "category absent or ambiguous")
    pages, total, rows = 1, None, []
    number = 1
    while number <= pages:
        response = page(ac="detail", t=ids[0], pg=number)
        if number == 1:
            pages, total = int(response["pagecount"]), int(response["total"])
            require(1 <= pages <= 1000 and 1 <= total <= 20000, "unusual category size")
        require(
            int(response["page"]) == number
            and int(response["pagecount"]) == pages
            and int(response["total"]) == total,
            "catalogue changed mid-refresh",
        )
        for row in response["list"]:
            require(int(row["type_id"]) == ids[0], "unexpected category ID")
            rows.append(row)
        number += 1
    require(len(rows) == total, "incomplete pagination")
    return indexed(station, rows)


def validate(sites, index):
    require([s["url"] for s in index] == [s["url"] for s in sites] and len(index) > 0, "site mismatch")
    unique = set()
    for site, record in zip(sites, index):
        require(set(record) == {"url", "films"} and record["films"], "unexpected site fields")
        ids, keys = set(), set()
        for f in record["films"]:
            require(
                {"title", "year", "ids"} <= set(f) <= {"title", "year", "ids", "poster", "region", "genres"},
                "unexpected movie fields",
            )
            info = metadata(
                site,
                dict(
                    vod_pic=f.get("poster"), vod_area=f.get("region"), vod_class=",".join(f.get("genres", []))
                ),
            )
            require(
                info == {k: f[k] for k in ("poster", "region", "genres") if k in f},
                "unexpected poster or label",
            )
            key = f["title"], f["year"]
            require(key not in keys and type(key[1]) is int and 1880 <= key[1] <= 2100, key)
            require(
                isinstance(key[0], str)
                and 1 <= len(key[0]) <= 120
                and title_of(key[0]) == key[0]
                and key[0].isprintable()
                and "://" not in key[0],
                key,
            )
            require(1 <= len(f["ids"]) <= 24, key)
            keys.add(key)
            for i in f["ids"]:
                require(type(i) is int and 0 < i < 2**31 and i not in ids, key)
                ids.add(i)
        unique.update(keys)
        print(site["name"], len(keys), "title/year pairs,", len(ids), "IDs")
    print(len(unique), "distinct title/year pairs across all sites")
    keys = {
        ("".join(c for c in unicodedata.normalize("NFKC", t).lower() if c.isalnum()), y) for t, y in unique
    }
    print(len(keys), "cards after title normalization")


MAX_FILE = 2**21  # SiteIndex.Load silently ignores larger snapshots on Windows.
DEPTH = {
    "剧情片": 90, "动作片": 36, "喜剧片": 38, "恐怖片": 32, "爱情片": 20,
    "科幻片": 16, "动画片": 20, "战争片": 8, "Netflix电影": 8,
}
OFFSET = {"suoniapi.com": 0, "caiji.shandianzy.vip": 0.55, "cj.yayazy.net": 1.33}
EXTRA_SUFFIX = re.compile(
    r"\s*[\[（(【]?\s*(?:国语版?|國語版?|粤语版?|粵語版?|原声版?|原聲版?|普通话版?|英语版?|日语版?|"
    r"中字|中文字幕|高清|蓝光|正片|完整版|UHD|HD|BD|1080P|1440P|2160P|2K|4K|(?:19|20)\d\d(?=[\]）)】]))\s*[\]）)】]?\s*$",
    re.I,
)
EXTRA_BLOCK = re.compile(
    r"抢先版|搶先版|枪版|槍版|枪先版|抢鲜版|TC版|CAM版|TS版|(?<![a-z])(?:HD)?(?:TC|CAM)(?![a-z])|"
    r"付費|會員|收費|購買|购片|包月|試看|限免|premium|paywall|倫理|情色|福利姬|里番|裏番|无码|無碼|三级|三級|"
    r"十八禁|18\+|AV女优|AV女優|性爱|性愛|写真集|(?<![a-z])(?:paid|av|xxx|adult|porn|hentai)(?![a-z])|"
    r"音乐会|[上下]集|特别篇|特辑|专场|单口喜剧|番外|国语[0-9]|粤语[0-9]|中文版|加长版|感恩特别版|"
    r"解說|预告|預告|片段|讲解|講解|剪辑|速看|影评|影評|解读|劇集|短剧|短劇|连续剧|連續劇|电视剧|電視劇|"
    r"综艺|綜藝|[韩韓日美国國台港泰英网網漫番]剧|海外剧|欧美剧|日韩剧|动漫剧|动漫连载|动态漫|AI漫|短片|"
    r"短视频|有声书|广播剧|演唱会|真人秀|trailer|teaser|preview|"
    r"第\s*[一二三四五六七八九十0-9]+\s*[季集话話期]|\d+\s*[集期话話]|S\d{1,2}E\d+|^EP?\d+|^Part\s*\d+", re.I
)
PRIVATE = re.compile(
    r"[/\\@<>]|%[0-9a-f]{2}|\b[a-z]:|(?:^|\s)(?:https?|ftp|file|magnet|mailto|data|javascript):|"
    r"(?:^|\s)[a-z][a-z0-9+.-]{1,20}:(?!\s|[\u3400-\u9fff])|(?:^|\s)(?:localhost\b|\d{1,3}(?:\.\d{1,3}){3}\b)|"
    r"[\w-]+\.(?:[a-z]{2,24}|公司|中国|网络)(?:$|[^a-z])", re.I
)


def extra_title_of(raw, year):
    title = raw.strip()
    for _ in range(3):
        shorter = EXTRA_SUFFIX.sub("", title).strip()
        if shorter == title or len(shorter) < 2:
            break
        title = shorter
    if len(title) > 5 and title.endswith(str(year)) and not title[-5].isdigit():
        title = title[:-4].rstrip()
    return title


def key(film):
    text = unicodedata.normalize("NFKC", film["title"]).lower()
    return "".join(c for c in text if c.isalnum()), film["year"]


def extra_eligible(row):
    if not eligible(row) or int(row.get("vod_total") or 0) > 1:
        return False
    if row.get("vod_pwd") or row.get("vod_pwd_play"):
        return False
    flags = ("vod_points_down", "vod_vip", "is_vip", "pay", "group_id", "vod_copyright")
    if any(str(row.get(k, "")) not in ("", "0") for k in flags):
        return False
    play = row.get("vod_play_url") or ""
    if not play or len(play) > 131072 or len(row.get("vod_play_from") or "") > 4096:
        return False
    return any(re.fullmatch(
        r"(?:HD|BD|正片|高清|中字|原声|国语|粤语|英语|日语|[0-9]+[pP])*[$]?https://[a-zA-Z0-9.-]+/[^\s?#]+\.m3u8(?:\?[^\s#]*)?", v
    ) for v in re.split(r"[$]{3}|#", play))


def candidate(station, row):
    fields = ("vod_name", "vod_class", "vod_remarks", "vod_tag", "vod_sub", "vod_state", "vod_version", "type_name")
    for k in fields:
        text = str(row.get(k, ""))
        if "://" in text or EXTRA_BLOCK.search(text) or BLOCK.search(text):
            return None
    if row["type_name"] not in DEPTH or not re.fullmatch(r"(?:更新)?(?:HD(?!TS)|BD|4K|中字|粤语).*", row["vod_remarks"]):
        return None
    if not re.fullmatch(r"[0-9]{4}", str(row["vod_year"])):
        return None
    year = int(row["vod_year"])
    title = extra_title_of(row["vod_name"], year)
    if not 1880 <= year <= date.today().year or not 0 < len(title) <= 100 or not title.isprintable():
        return None
    if not re.search(r"[\u3400-\u9fff]", title) or PRIVATE.search(unicodedata.normalize("NFKC", title)):
        return None
    # Quarantine questionable years, series labels and broken punctuation.
    if (title, year) in {("寂静的朋友", 2022), ("小丑回魂：德里故事", 2026), ("东极岛", 2026)}:
        return None
    if "?" in title or title_of(title) != title:
        return None
    runtime = (row.get("vod_duration") or "").strip()
    minutes = re.match(r"^(\d{1,3})\s*(?:分钟|分|min|$)", runtime)
    if runtime and (not minutes or not 60 <= int(minutes[1]) <= 360):
        return None
    info = metadata(station, row)
    genre = row["type_name"].removesuffix("片")
    if genre in GENRES:
        info.setdefault("genres", [genre])
    number = int(row["vod_id"])
    if not 0 < number < 2**31 or not info.get("genres") or not info.get("region"):
        return None
    film = dict(title=title, year=year, ids=[number], **info)
    return film, bool(minutes)


def pages(host, category, last):
    # Keep a common recent window, then stagger older pages to reduce overlap.
    depth = DEPTH[category]
    for n in range(1, depth + 1):
        number = n if n <= 4 else n + int(depth * OFFSET[host])
        if number > last:
            break
        yield number


def read(session, station, **query):
    import requests

    for attempt in range(3):
        time.sleep(1.6 * (attempt + 1))
        try:
            with session.get(station["url"], params=query, timeout=(8, 20), stream=True, allow_redirects=False) as r:
                if r.status_code in (502, 503, 504):
                    raise requests.ConnectionError(str(r.status_code))
                require(r.status_code == 200, (station["name"], r.status_code))
                body = bytearray()
                for chunk in r.iter_content(65536):
                    body.extend(chunk)
                    require(len(body) <= MAX_FILE, "oversized metadata")
            data = json.loads(body)
            require(str(data.get("code")) in ("1", "200"), "unexpected response")
            return data
        except (requests.ConnectionError, requests.Timeout):
            if attempt == 2:
                raise


def collect(station):
    import requests

    host = urlsplit(station["url"]).hostname
    extra = []
    count = 0
    with requests.Session() as session:
        base = fetch(session, station)
        categories = read(session, station, ac="list", pg=1)["class"]
        for category in DEPTH:
            ids = [int(c["type_id"]) for c in categories if c["type_name"] == category]
            require(len(ids) == 1 and ids[0] > 0, "category absent or ambiguous")
            last = None
            for n in pages(host, category, 20000):
                if last and n > last:
                    break
                data = read(session, station, ac="detail", t=ids[0], pg=n)
                last = int(data["pagecount"])
                require(int(data["page"]) == n <= last and 0 < len(data["list"]) <= 24, "invalid page")
                for row in data["list"]:
                    require(int(row["type_id"]) == ids[0] and row["type_name"] == category, "category mismatch")
                    if extra_eligible(row) and (film := candidate(station, row)):
                        extra.append(film)
                count += 1
    print(station["name"], count, "pages,", len(extra), "eligible regular movie rows")
    return base, extra


def line(film):
    return "  " + json.dumps(film, ensure_ascii=False, separators=(",", ":"))


def render(index):
    sites = []
    for record in index:
        films = sorted(record["films"], key=lambda f: (f["title"], f["year"]))
        sites.append('  {\n    "url": ' + json.dumps(record["url"]) + ',\n    "films": [\n'
                     + ",\n".join(map(line, films)) + "\n    ]\n  }")
    return ("[\n" + ",\n".join(sites) + "\n]\n").encode("utf8")


def expand(results):
    index = [base for base, _ in results]
    size = len(render(index))
    known = {key(f) for record in index for f in record["films"]}
    candidates = []
    for i, (record, extra) in enumerate(results):
        numbers = {n for f in record["films"] for n in f["ids"]}
        titles = {key(f) for f in record["films"]}
        for film, timed in sorted(extra, key=lambda item: (not item[1], item[0]["ids"])):
            number = film["ids"][0]
            k = key(film)
            if number in numbers or k in titles:
                continue
            numbers.add(number)
            titles.add(k)
            candidates.append((i, film, timed))
    # Give the recommended site first choice of a shared film. Spend any remaining
    # bytes on additional providers for recent releases after covering distinct films.
    candidates.sort(key=lambda v: (-v[1]["year"], v[0], not v[2], "poster" not in v[1], v[1]["title"]))
    duplicate = set()
    for i, film, timed in candidates:
        if key(film) in known:
            duplicate.add((i, key(film)))
        known.add(key(film))
    candidates.sort(key=lambda v: (v[0], key(v[1])) in duplicate)
    lengths = set()
    for i, film, timed in candidates:
        cost = len(line(film).encode("utf8")) + 2
        if size + cost > MAX_FILE - 32768:
            break
        size += cost
        index[i]["films"].append(film)
        if timed:
            lengths.add(key(film))
    require(size == len(render(index)), "incorrect size estimate")
    print(len(lengths), "selected regular titles with reported duration of 60–360 minutes")
    return index


def check_details(station, record):
    import requests

    sample = {}
    for genre in DEPTH:
        for f in sorted(record["films"], key=lambda f: (-f["year"], f["title"])):
            if (genre.removesuffix("片") in f.get("genres", []) and f["year"] >= 2024
                    and f["ids"][0] not in sample):
                sample[f["ids"][0]] = key(f)
                break
    require(len(sample) >= 4, "insufficient sample")
    with requests.Session() as session:
        data = read(session, station, ac="detail", ids=",".join(map(str, sample)))
    for row in data["list"]:
        number = int(row["vod_id"])
        if number in sample and extra_eligible(row):
            year = int(row["vod_year"])
            title = extra_title_of(row["vod_name"], year)
            if key(dict(title=title, year=year)) == sample[number]:
                del sample[number]
                print(station["name"], number, title, year)
    require(not sample, ("missing or changed provider IDs", sample))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--refresh", action="store_true", help="rebuild from the three configured public origins")
    parser.add_argument("--check-details", action="store_true", help="verify a sample by provider ID over HTTPS")
    args = parser.parse_args()
    sites = [s for s in json.loads((CONTENT / "sources.json").read_text("utf8")) if s.get("indexCategory")]
    require([s["url"] for s in sites] == [f"https://{h}/api.php/provide/vod" for h in OFFSET], "review origins")
    if args.refresh:
        with ThreadPoolExecutor(max_workers=3) as pool:
            index = expand(list(pool.map(collect, sites)))
        body = render(index)
    else:
        body = FILE.read_bytes()
        index = json.loads(body)
    require(len(body) <= MAX_FILE, "snapshot exceeds client limit")
    validate(sites, index)
    if args.check_details:
        for station, record in zip(sites, index):
            check_details(station, record)
    if args.refresh:
        temp = FILE.with_suffix(".tmp")
        temp.write_bytes(body)
        temp.replace(FILE)


if __name__ == "__main__":
    main()
