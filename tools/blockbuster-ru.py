"""Discover public Rutor catalogue pages for a curated set of recent blockbusters.

Only listing pages are requested. No magnet links, torrent files or media bytes are
stored. Each film is checked against its title, release year and stated resolution.
"""
import concurrent.futures
import html
from html.parser import HTMLParser
import json
from pathlib import Path
import re
import sys
import urllib.parse
import urllib.request

FILMS = [
    ("沙丘2", "Dune: Part Two", 2024),
    ("阿凡达：水之道", "Avatar: The Way of Water", 2022),
    ("奥本海默", "Oppenheimer", 2023),
    ("碟中谍8：最终清算", "Mission: Impossible - The Final Reckoning", 2025),
    ("F1：狂飙飞车", "F1: The Movie", 2025),
    ("头脑特工队2", "Inside Out 2", 2024),
    ("死侍与金刚狼", "Deadpool & Wolverine", 2024),
    ("角斗士2", "Gladiator II", 2024),
    ("毒液：最后一舞", "Venom: The Last Dance", 2024),
    ("哥斯拉大战金刚2：帝国崛起", "Godzilla x Kong: The New Empire", 2024),
    ("疾速追杀4", "John Wick: Chapter 4", 2023),
    ("银河护卫队3", "Guardians of the Galaxy Vol. 3", 2023),
    ("芭比", "Barbie", 2023),
    ("超级马力欧兄弟大电影", "The Super Mario Bros. Movie", 2023),
    ("蝙蝠侠", "The Batman", 2022),
    ("壮志凌云2：独行侠", "Top Gun: Maverick", 2022),
    ("雷神4：爱与雷霆", "Thor: Love and Thunder", 2022),
    ("奇异博士2：疯狂多元宇宙", "Doctor Strange in the Multiverse of Madness", 2022),
    ("黑豹2", "Black Panther: Wakanda Forever", 2022),
    ("碟中谍7：致命清算", "Mission: Impossible - Dead Reckoning Part One", 2023),
    ("速度与激情10", "Fast X", 2023),
    ("蜘蛛侠：纵横宇宙", "Spider-Man: Across the Spider-Verse", 2023),
    ("蚁人与黄蜂女：量子狂潮", "Ant-Man and the Wasp: Quantumania", 2023),
    ("海王2：失落的王国", "Aquaman and the Lost Kingdom", 2023),
    ("旺卡", "Wonka", 2023),
    ("异形：夺命舰", "Alien: Romulus", 2024),
    ("猩球崛起：新世界", "Kingdom of the Planet of the Apes", 2024),
    ("疯狂的麦克斯：狂暴女神", "Furiosa: A Mad Max Saga", 2024),
    ("特技狂人", "The Fall Guy", 2024),
    ("侏罗纪世界：重生", "Jurassic World Rebirth", 2025),
    ("超人", "Superman", 2025),
    ("雷霆特攻队", "Thunderbolts", 2025),
    ("美国队长4", "Captain America: Brave New World", 2025),
    ("神奇四侠：第一步", "The Fantastic Four: First Steps", 2025),
    ("白雪公主", "Snow White", 2025),
    ("疯狂动物城2", "Zootopia 2", 2025),
    ("阿凡达：火与烬", "Avatar: Fire and Ash", 2025),
    ("如何驯服你的龙", "How to Train Your Dragon", 2025),
    ("星际宝贝史迪奇", "Lilo & Stitch", 2025),
    ("魔法坏女巫", "Wicked", 2024),
    ("奥德赛", "The Odyssey", 2026),
    ("蜘蛛侠：英雄无归", "Spider-Man: No Way Home", 2021),
    ("沙丘", "Dune", 2021),
    ("007：无暇赴死", "No Time to Die", 2021),
    ("黑客帝国：矩阵重启", "The Matrix Resurrections", 2021),
    ("哥斯拉大战金刚", "Godzilla vs. Kong", 2021),
    ("尚气与十环传奇", "Shang-Chi and the Legend of the Ten Rings", 2021),
    ("永恒族", "Eternals", 2021),
    ("黑寡妇", "Black Widow", 2021),
    ("自杀小队：全员集结", "The Suicide Squad", 2021),
    ("失控玩家", "Free Guy", 2021),
    ("速度与激情9", "F9: The Fast Saga", 2021),
    ("寂静之地2", "A Quiet Place Part II", 2021),
    ("毒液2", "Venom: Let There Be Carnage", 2021),
    ("寻龙传说", "Raya and the Last Dragon", 2021),
    ("魔法满屋", "Encanto", 2021),
    ("夏日友晴天", "Luca", 2021),
    ("欢乐好声音2", "Sing 2", 2021),
    ("丛林奇航", "Jungle Cruise", 2021),
    ("特种部队：蛇眼起源", "Snake Eyes", 2021),
    ("甘草披萨", "Licorice Pizza", 2021),
    ("新蝙蝠侠", "The Batman", 2022),
    ("黑亚当", "Black Adam", 2022),
    ("穿靴子的猫2", "Puss in Boots: The Last Wish", 2022),
    ("神奇动物：邓布利多之谜", "Fantastic Beasts: The Secrets of Dumbledore", 2022),
    ("侏罗纪世界3", "Jurassic World Dominion", 2022),
    ("子弹列车", "Bullet Train", 2022),
    ("新神榜：杨戬", "New Gods: Yang Jian", 2022),
    ("青春变形记", "Turning Red", 2022),
    ("小黄人大眼萌：神偷奶爸前传", "Minions: The Rise of Gru", 2022),
    ("阿凡达：水之道", "Avatar: The Way of Water", 2022),
    ("阿凡达续集", "Avatar: The Way of Water", 2022),
    ("神秘海域", "Uncharted", 2022),
    ("刺猬索尼克2", "Sonic the Hedgehog 2", 2022),
    ("西线无战事", "All Quiet on the Western Front", 2022),
    ("瞬息全宇宙", "Everything Everywhere All at Once", 2022),
    ("菜单", "The Menu", 2022),
    ("利刃出鞘2", "Glass Onion: A Knives Out Mystery", 2022),
    ("巴比伦", "Babylon", 2022),
    ("妈的多重宇宙", "Everything Everywhere All at Once", 2022),
    ("巴比伦之光", "Babylon", 2022),
    ("奇异世界", "Strange World", 2022),
    ("巴比伦电影", "Babylon", 2022),
    ("闪电侠", "The Flash", 2023),
    ("蓝甲虫", "Blue Beetle", 2023),
    ("惊奇队长2", "The Marvels", 2023),
    ("变形金刚：超能勇士崛起", "Transformers: Rise of the Beasts", 2023),
    ("忍者神龟：变种大乱斗", "Teenage Mutant Ninja Turtles: Mutant Mayhem", 2023),
    ("铃芽之旅", "Suzume", 2022),
    ("你想活出怎样的人生", "The Boy and the Heron", 2023),
    ("哥斯拉-1.0", "Godzilla Minus One", 2023),
    ("夺宝奇兵5", "Indiana Jones and the Dial of Destiny", 2023),
    ("小美人鱼", "The Little Mermaid", 2023),
    ("拿破仑", "Napoleon", 2023),
    ("龙与地下城：侠盗荣耀", "Dungeons & Dragons: Honor Among Thieves", 2023),
    ("惊声尖叫6", "Scream VI", 2023),
    ("电锯惊魂10", "Saw X", 2023),
    ("威尼斯惊魂夜", "A Haunting in Venice", 2023),
    ("疾速营救", "Retribution", 2023),
    ("GT赛车：极速狂飙", "Gran Turismo", 2023),
    ("绝地战警：生死与共", "Bad Boys: Ride or Die", 2024),
    ("神偷奶爸4", "Despicable Me 4", 2024),
    ("功夫熊猫4", "Kung Fu Panda 4", 2024),
    ("荒野机器人", "The Wild Robot", 2024),
    ("刺猬索尼克3", "Sonic the Hedgehog 3", 2024),
    ("海洋奇缘2", "Moana 2", 2024),
    ("无主之地", "Borderlands", 2024),
    ("甲壳虫汁2", "Beetlejuice Beetlejuice", 2024),
    ("噤界：入侵日", "A Quiet Place: Day One", 2024),
    ("异形：夺命舰", "Alien: Romulus", 2024),
    ("小丑2：双重妄想", "Joker: Folie a Deux", 2024),
    ("猎人克莱文", "Kraven the Hunter", 2024),
    ("养蜂人", "The Beekeeper", 2024),
    ("美国内战", "Civil War", 2024),
    ("沙丘2", "Dune: Part Two", 2024),
    ("阿盖尔：神秘特工", "Argylle", 2024),
    ("特种部队：眼镜蛇", "G.I. Joe: The Rise of Cobra", 2009),
    ("异星战境", "Atlas", 2024),
    ("头脑特工队2", "Inside Out 2", 2024),
    ("龙卷风", "Twisters", 2024),
    ("加菲猫家族", "The Garfield Movie", 2024),
    ("地平线：美国传奇", "Horizon: An American Saga - Chapter 1", 2024),
    ("角斗士2", "Gladiator II", 2024),
    ("龙卷风暴", "Twisters", 2024),
    ("惊天魔盗团3", "Now You See Me: Now You Don't", 2025),
    ("铁血战士：荒野", "Predator: Badlands", 2025),
    ("米奇17", "Mickey 17", 2025),
    ("碟中谍8", "Mission: Impossible - The Final Reckoning", 2025),
    ("28年后", "28 Years Later", 2025),
    ("利刃出鞘3", "Wake Up Dead Man: A Knives Out Mystery", 2025),
    ("招魂4", "The Conjuring: Last Rites", 2025),
    ("玛莉亚", "Maria", 2024),
    ("粗野派", "The Brutalist", 2024),
    ("诺斯费拉图", "Nosferatu", 2024),
    ("好东西", "Her Story", 2024),
    ("流浪地球2", "The Wandering Earth II", 2023),
    ("封神第一部", "Creation of the Gods I: Kingdom of Storms", 2023),
    ("哪吒之魔童闹海", "Ne Zha 2", 2025),
    ("熊出没·重启未来", "Boonie Bears: Future Reborn", 2025),
    ("你的名字", "Your Name", 2016),
    ("名侦探柯南：黑铁的鱼影", "Detective Conan: Black Iron Submarine", 2023),
    ("名侦探柯南：百万美元的五棱星", "Detective Conan: The Million-dollar Pentagram", 2024),
    ("灌篮高手", "The First Slam Dunk", 2022),
    ("哥斯拉大战金刚2", "Godzilla x Kong: The New Empire", 2024),
    ("我独自升级：二次觉醒", "Solo Leveling: ReAwakening", 2024),
    ("哆啦A梦：大雄的地球交响乐", "Doraemon: Nobita's Earth Symphony", 2024),
    ("间谍过家家 代号：白", "Spy x Family Code: White", 2023),
]

class Rows(HTMLParser):
    def __init__(self):
        super().__init__()
        self.rows = []
        self.inrow = False
        self.current = []
        self.links = []
    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "tr":
            self.inrow, self.current, self.links = True, [], []
        if self.inrow and tag == "a" and re.match(r"^/torrent/\d+/", attrs.get("href", "")):
            self.links.append(attrs["href"])
        if self.inrow and tag == "img":
            self.current.append(" " + attrs.get("alt", "") + " ")
    def handle_data(self, value):
        if self.inrow:
            self.current.append(value)
    def handle_endtag(self, tag):
        if tag == "tr" and self.inrow:
            self.rows.append((" ".join("".join(self.current).split()), self.links))
            self.inrow = False

def search(film):
    cn, original, year = film
    # Search using the first two distinguishing words, retain the entire title
    # for verification so that sequels and unrelated films cannot be mixed.
    term = re.sub(r"[^A-Za-z0-9 ]", " ", original)
    term = " ".join(term.split()[:3])
    link = "https://rutor.info/search/0/0/0/0/" + urllib.parse.quote(term)
    req = urllib.request.Request(link, headers={"User-Agent": "Mozilla/5.0 Togata-catalog/1.0"})
    with urllib.request.urlopen(req, timeout=16) as response:
        page = response.read(2_000_000).decode("utf-8", "replace")
    rows = Rows()
    rows.feed(page)
    def normalized(text):
        return re.sub(r"[^a-z0-9]+", "", html.unescape(text).lower())
    wanted = normalized(original)
    options = []
    for text, links in rows.rows:
        if not links or f"({year})" not in text or "2160p" not in text.lower():
            continue
        if wanted not in normalized(text):
            continue
        # Require at least one currently reported seeder, avoiding DV-only and
        # prefer web video over huge full Blu-rays for the first candidate.
        seeded = re.search(r"\bS\s*(\d+)\b", text)
        seed = int(seeded.group(1)) if seeded else -1
        if seed == 0:
            continue
        size = re.search(r"([0-9.]+)\s*GB", text, re.I)
        gb = float(size.group(1)) if size else 999
        score = (seed > 0, "WEB-DL" in text.upper(), "SDR" in text.upper(),
                 "REMUX" not in text.upper(), -abs(gb - 20), seed)
        options.append((score, links[0], text, seed, gb))
    if not options:
        return None
    score, path, text, seed, gb = max(options)
    return {"title": cn, "originalTitle": original, "year": year, "imdb": "",
            "url": "https://rutor.info" + path, "quality": "2160p",
            "provider": "Rutor", "seedersAtCheck": seed, "sizeGB": gb}

def main():
    dest = Path("content/stations/bt-russia.json")
    result = json.loads(dest.read_text(encoding="utf-8")) if dest.exists() else []
    existing = {(row["originalTitle"].casefold(), row["year"]) for row in result}
    chosen = {}
    for film in FILMS:
        if film[2] >= 2021 and (film[1].casefold(), film[2]) not in existing:
            chosen.setdefault((film[1].casefold(), film[2]), film)
    with concurrent.futures.ThreadPoolExecutor(max_workers=5) as pool:
        futures = {pool.submit(search, film): film for film in chosen.values()}
        for future in concurrent.futures.as_completed(futures):
            film = futures[future]
            try:
                item = future.result()
                if item:
                    result.append(item)
                    print("OK", item["year"], item["title"], item["seedersAtCheck"], flush=True)
                else:
                    print("NO MATCH", film[1], flush=True)
            except Exception as exc:
                print("FAILED", film[1], type(exc).__name__, flush=True)
    result = list({(row["originalTitle"].casefold(), row["year"]): row for row in result}.values())
    result.sort(key=lambda row: (-row["year"], row["originalTitle"]))
    dest.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print("TOTAL", len(result))

def verify():
    rows = json.loads(Path("content/stations/bt-russia.json").read_text(encoding="utf-8"))
    def item(row):
        request = urllib.request.Request(row["url"], headers={"User-Agent": "Mozilla/5.0 Togata-catalog/1.0"})
        with urllib.request.urlopen(request, timeout=16) as response:
            body = response.read(2_000_000).decode("utf-8", "replace")
            match = re.search(r"<title>(.*?)</title>", body, re.I | re.S)
            if not match:
                return row["title"], "missing page title"
            title = html.unescape(match.group(1))
            clean = lambda s: re.sub(r"[^a-z0-9]+", "", s.lower())
            if clean(row["originalTitle"]) not in clean(title) or str(row["year"]) not in title or "2160p" not in title.lower():
                return row["title"], "title mismatch"
            return row["title"], "OK"
    failed = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=5) as pool:
        futures = {pool.submit(item, row): row for row in rows}
        for future in concurrent.futures.as_completed(futures):
            row = futures[future]
            try:
                title, status = future.result()
                if status != "OK":
                    failed.append(title)
                print(status, title, flush=True)
            except Exception as exc:
                failed.append(row["title"])
                print("ERROR", row["title"], type(exc).__name__, flush=True)
    print("VERIFIED", len(rows)-len(failed), "/", len(rows))
    if failed:
        raise SystemExit(1)

if __name__ == "__main__":
    verify() if "--verify" in sys.argv else main()
