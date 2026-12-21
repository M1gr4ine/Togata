"""Translate the local Wikidata BT metadata snapshot into compact Chinese tags.

Default operation is offline. --fetch-labels queries Wikidata for unknown QIDs
and caches their labels, but only explicitly recognized names become tags.
"""
import argparse
from collections import Counter
import json
import re
import time
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / "artifacts" / "film-tags"
SOURCE = CACHE / "wikidata.json"
LABELS = CACHE / "labels.json"
STATIONS = ROOT / "content" / "stations"
OUTPUT = STATIONS / "bt-tags.json"
ENDPOINT = "https://query.wikidata.org/sparql?"
HEADERS = {"User-Agent": "TogataFilmIndex/1.11 (https://github.com/M1gr4ine/Togata)"}

# QIDs and labels were checked against Wikidata. Common names are shortened.
COUNTRY = {
    30:"美国",145:"英国",668:"印度",142:"法国",16:"加拿大",183:"德国",17:"日本",
    408:"澳大利亚",884:"韩国",29:"西班牙",38:"意大利",148:"中国大陆",31:"比利时",
    96:"墨西哥",34:"瑞典",27:"爱尔兰",43:"土耳其",35:"丹麦",252:"印度尼西亚",
    20:"挪威",36:"波兰",8646:"中国香港",55:"荷兰",155:"巴西",664:"新西兰",
    414:"阿根廷",33:"芬兰",159:"俄罗斯",928:"菲律宾",869:"泰国",258:"南非",
    213:"捷克",865:"中华民国",41:"希腊",39:"瑞士",40:"奥地利",1033:"尼日利亚",
    79:"埃及",32:"卢森堡",28:"匈牙利",189:"冰岛",218:"罗马尼亚",298:"智利",
    212:"乌克兰",878:"阿联酋",794:"伊朗",224:"克罗地亚",846:"卡塔尔",
    851:"沙特阿拉伯",403:"塞尔维亚",739:"哥伦比亚",810:"约旦",191:"爱沙尼亚",
    214:"斯洛伐克",334:"新加坡",419:"秘鲁",233:"马耳他",801:"以色列",
    948:"突尼斯",45:"葡萄牙",219:"保加利亚",833:"马来西亚",77:"乌拉圭",
    211:"拉脱维亚",37:"立陶宛",843:"巴基斯坦",1246:"科索沃",229:"塞浦路斯",
    219060:"巴勒斯坦",1028:"摩洛哥",881:"越南",215:"斯洛文尼亚",817:"科威特",
    221:"北马其顿",232:"哈萨克斯坦",717:"委内瑞拉",902:"孟加拉国",
    822:"黎巴嫩",786:"多米尼加",1183:"波多黎各",
}

# A subtype can contribute more than one ordinary-library genre.
GENRE = {
    93204:"纪录",130232:"剧情",188473:"动作",2484376:"惊悚",157443:"喜剧",200092:"恐怖",
    319221:"冒险",471839:"科幻",157394:"奇幻",959790:"犯罪",1054574:"爱情",
    1200678:"悬疑",645928:"传记",1361932:"家庭",859369:"剧情/喜剧",
    118612349:"爱情/喜剧",842256:"歌舞",17013749:"历史",
    369747:"战争",20442589:"同性",2678111:"动作/喜剧",
    3990883:"动作/惊悚",1146335:"青春",19367312:"犯罪/惊悚",2973181:"科幻",
    5778924:"喜剧",43911809:"恐怖",1339864:"运动",
    496523:"犯罪",2421031:"犯罪",2143665:"儿童",11304653:"悬疑",
    109733304:"惊悚",172980:"西部",
    224700:"恐怖/喜剧",846544:"灾难",113485322:"犯罪/剧情",
    2137852:"恐怖",20656232:"科幻/动作",31888058:"恐怖",
    10663882:"科幻/恐怖",2101714:"犯罪",63214877:"剧情",3072049:"恐怖",
    109629396:"恐怖",1033891:"动作",104765957:"科幻",
    108466999:"恐怖/喜剧",860626:"爱情/喜剧",25533274:"悬疑",202866:"动画",
    117536422:"爱情/剧情",116514801:"历史/剧情",590103:"惊悚",1919632:"爱情",
    628165:"公路",4984974:"犯罪",7444356:"犯罪",7168625:"历史",
    5258881:"恐怖",794912:"奇幻",25110269:"动画",542475:"古装",
    109733630:"犯罪",185867:"犯罪",604725:"恐怖",
    1788980:"犯罪/喜剧",102260466:"恐怖",22981906:"冒险",3745429:"动作",
    3327002:"历史",895583:"运动",2439025:"惊悚",
    5769663:"恐怖",192881:"剧情/喜剧",2096633:"冒险",
    138831212:"动画",78461348:"动作/冒险",108084492:"科幻",
    114413232:"恐怖",141819660:"运动",109626272:"恐怖",109733333:"惊悚",
    111278985:"运动",580850:"惊悚",21010853:"剧情",95440291:"奇幻/喜剧",
    643873:"剧情",104902646:"恐怖",127738900:"恐怖",109733358:"音乐",
    1747837:"恐怖/喜剧",1637212:"奇幻/喜剧",15637301:"奇幻/动画",
    12912091:"科幻",116456802:"战争/剧情",7362831:"爱情/惊悚",
    85632254:"动画",40831:"喜剧",1548170:"歌舞/喜剧",
}

# Extra labels received by --fetch-labels are used only on exact match here.
COUNTRY_NAMES = {
    "美国":"美国","英国":"英国","印度":"印度","法国":"法国","加拿大":"加拿大",
    "德国":"德国","日本":"日本","澳大利亚":"澳大利亚","大韩民国":"韩国",
    "中华人民共和国":"中国大陆","香港":"中国香港","中华民国":"中华民国",
}
GENRE_NAMES = {
    "剧情片":"剧情","动作片":"动作","惊悚电影":"惊悚","喜剧电影":"喜剧",
    "恐怖电影":"恐怖","冒险电影":"冒险","科幻电影":"科幻","奇幻电影":"奇幻",
    "犯罪片":"犯罪","爱情片":"爱情","神秘片":"悬疑","传记电影":"传记",
    "家庭电影":"家庭","歌舞片":"歌舞","历史片":"历史","战争片":"战争",
    "动画电影":"动画","suspense film":"悬疑","romantic comedy film":"爱情/喜剧",
}
PRIORITY = ["剧情","喜剧","动作","爱情","科幻","动画","悬疑","犯罪","恐怖",
            "惊悚","战争","纪录","历史","冒险","奇幻","家庭","儿童","传记",
            "音乐","歌舞","运动","灾难","西部","青春","同性","古装","公路"]


def load_json(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def load_labels():
    if not LABELS.exists():
        return {}
    data = load_json(LABELS)
    if not isinstance(data, dict):
        raise ValueError("labels.json must be an object")
    return {int(k): v for k, v in data.items()
            if re.fullmatch(r"[1-9][0-9]{0,9}", str(k)) and isinstance(v, str)}


def collect_labels(ids, labels):
    unknown = sorted(ids - set(COUNTRY) - set(GENRE) - set(labels))
    if not unknown:
        return labels
    CACHE.mkdir(parents=True, exist_ok=True)
    for start in range(0, len(unknown), 180):
        batch = unknown[start:start+180]
        query = ('SELECT ?item ?itemLabel WHERE { VALUES ?item { ' +
                 ' '.join("wd:Q" + str(i) for i in batch) +
                 ' } SERVICE wikibase:label { bd:serviceParam wikibase:language "zh-hans,zh,en". } }')
        url = ENDPOINT + urllib.parse.urlencode({"query": query, "format": "json"})
        request = urllib.request.Request(url, headers=HEADERS)
        with urllib.request.urlopen(request, timeout=60) as response:
            result = json.load(response)["results"]["bindings"]
        wanted = set(batch)
        for row in result:
            match = re.fullmatch(r"https?://www\.wikidata\.org/entity/Q([1-9][0-9]{0,9})",
                                 row.get("item", {}).get("value", ""))
            label = row.get("itemLabel", {}).get("value", "")
            if match and int(match[1]) in wanted and isinstance(label, str):
                labels[int(match[1])] = label
        tmp = LABELS.with_suffix(".tmp")
        tmp.write_text(json.dumps(labels, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        tmp.replace(LABELS)
        print("Label IDs cached", len(labels), flush=True)
        if start + len(batch) < len(unknown):
            time.sleep(1.2)
    return labels


def unique(values):
    return list(dict.fromkeys(values))


def generate(source, allowed, labels):
    if not isinstance(source, dict):
        raise ValueError("wikidata.json must be an object")
    rows = []
    unknown_country, unknown_genre = Counter(), Counter()
    for imdb in allowed:
        pair = source.get(imdb)
        if pair is None:
            continue
        if not isinstance(pair, list) or len(pair) != 2 or not all(isinstance(x, list) for x in pair):
            raise ValueError("Invalid Wikidata fields for " + imdb)
        country, genres = [], []
        for numbers, known, names, out, missing in (
            (pair[0], COUNTRY, COUNTRY_NAMES, country, unknown_country),
            (pair[1], GENRE, GENRE_NAMES, genres, unknown_genre),
        ):
            for number in numbers:
                if not isinstance(number, int) or isinstance(number, bool) or not 0 < number < 10**10:
                    raise ValueError("Invalid Wikidata QID for " + imdb)
                tag = known.get(number) or names.get(labels.get(number, ""))
                if tag:
                    out.extend(tag.split("/"))
                else:
                    missing[number] += 1
        country = unique(country)
        genres = unique(genres)
        genres.sort(key=lambda s: (PRIORITY.index(s) if s in PRIORITY else len(PRIORITY), s))
        if country or genres:
            rows.append([imdb, "/".join(country), "/".join(genres)])
    return rows, unknown_country, unknown_genre


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fetch-labels", action="store_true",
                        help="query Wikidata for uncached QID labels")
    args = parser.parse_args()
    source = load_json(SOURCE)
    allowed = [v[0] for v in load_json(STATIONS / "bt-features.json")]
    if len(allowed) != len(set(allowed)) or not all(re.fullmatch(r"tt[0-9]{7,10}", v) for v in allowed):
        raise ValueError("Invalid or duplicate IMDb ID in bt-features.json")
    labels = load_labels()
    if args.fetch_labels:
        all_ids = set()
        for pair in source.values():
            if not isinstance(pair, list) or len(pair) != 2 or not all(isinstance(x, list) for x in pair):
                raise ValueError("Invalid Wikidata fields")
            for number in pair[0] + pair[1]:
                if isinstance(number, int) and not isinstance(number, bool) and 0 < number < 10**10:
                    all_ids.add(number)
        labels = collect_labels(all_ids, labels)
    rows, missing_country, missing_genre = generate(source, allowed, labels)
    raw = json.dumps(rows, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(raw) >= 4 * 1024 * 1024:
        raise ValueError("BT tags exceed the 4 MiB limit")
    tmp = OUTPUT.with_suffix(".tmp")
    tmp.write_bytes(raw)
    tmp.replace(OUTPUT)
    print("BT tags", len(rows), "bytes", len(raw), "source entries", len(source))
    print("Unmapped country QIDs", missing_country.most_common(12))
    print("Unmapped genre QIDs", missing_genre.most_common(12))


if __name__ == "__main__":
    main()
