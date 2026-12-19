"""Build the title/year -> provider IDs index. Never persist remote playback addresses."""
import argparse
import json
import re
import time
import unicodedata
from collections import defaultdict
from pathlib import Path
from urllib.parse import urlsplit

CONTENT = Path(__file__).resolve().parents[1] / "content"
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--refresh", action="store_true", help="Rebuild from the configured public movie categories"
    )
    args = parser.parse_args()
    sites = [s for s in json.loads((CONTENT / "sources.json").read_text("utf8")) if s.get("indexCategory")]
    for s in sites:
        u = urlsplit(s["url"])
        require(
            u.scheme == "https"
            and u.hostname in ART_HOST
            and u.netloc == u.hostname
            and u.path == "/api.php/provide/vod"
            and not u.query
            and not u.fragment,
            "review origin before indexing",
        )
    if args.refresh:
        import requests

        with requests.Session() as session:
            index = [fetch(session, s) for s in sites]
        validate(sites, index)
        temp = FILE.with_suffix(".tmp")
        temp.write_text(render(index), "utf8")
        temp.replace(FILE)
    else:
        validate(sites, json.loads(FILE.read_text("utf8")))


def render(index):
    return (
        "[\n"
        + ",\n".join(
            '  {\n    "url": '
            + json.dumps(s["url"])
            + ',\n    "films": [\n'
            + ",\n".join("      " + json.dumps(f, ensure_ascii=False) for f in s["films"])
            + "\n    ]\n  }"
            for s in index
        )
        + "\n]\n"
    )


if __name__ == "__main__":
    main()
