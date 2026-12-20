"""Check public search results for 1440p film records without saving magnet links."""
import concurrent.futures
import html
import json
from pathlib import Path
import re
import subprocess
import sys
import urllib.parse

ROOT="https://nnmclub.to/"
FILMS=[
    ("幽灵鬼屋","Haunted Mansion",2023),
    ("陪伴者","Companion",2025),
    ("米奇17","Mickey 17",2025),
    ("空中悍将","Flight Risk",2025),
    ("电幻国度","The Electric State",2025),
]

def fetch(query):
    url=ROOT+"?"+urllib.parse.urlencode({"q":query,"w":"title"})
    proc=subprocess.run(["curl.exe","-L","-sS","--max-time","20","-A","Mozilla/5.0",url],
        capture_output=True,timeout=23,check=True)
    return url,proc.stdout.decode("cp1251","replace")

def inspect(query):
    url,data=fetch(query)
    chunks=re.split(r'<table width="100%" class="pline">',data,flags=re.I)
    found=[]
    for block in chunks:
        heading=re.search(r'<h2[^>]*>\s*<a\s+[^>]*href="viewtopic\.php\?t=(\d+)"[^>]*>(.*?)</a>',block,re.I|re.S)
        if heading and "1440p" in heading.group(2).lower():
            title=html.unescape(re.sub("<[^>]+>","",heading.group(2)))
            magnet=bool(re.search(r'magnet:\?xt=urn:btih:[a-f0-9]{40}(?:&|")',block,re.I))
            found.append((heading.group(1),title,magnet))
    return query,found

if __name__=="__main__":
    if "--verify" in sys.argv:
        entries=json.loads(Path("content/stations/bt-qhd.json").read_text(encoding="utf-8"))
        for entry in entries:
            expected=ROOT+"?"+urllib.parse.urlencode({"q":entry["originalTitle"]+" "+str(entry["year"]),"w":"title"})
            assert entry["searchUrl"]==expected and entry["provider"]=="NNM-Club"
            number=re.fullmatch(r"https://nnmclub\.to/forum/viewtopic\.php\?t=(\d+)",entry["url"]).group(1)
            _,found=inspect(entry["originalTitle"]+" "+str(entry["year"]))
            matches=[row for row in found if row[0]==number]
            assert len(matches)==1 and matches[0][2] and entry["originalTitle"].casefold() in matches[0][1].casefold()
            assert "("+str(entry["year"])+")" in matches[0][1]
            print("OK",entry["title"],"1440p","public search magnet")
        print("VERIFIED",len(entries))
    elif "--build" in sys.argv:
        entries=[]
        for name,original,year in FILMS:
            query=original+" "+str(year)
            _,found=inspect(query)
            found=[item for item in found if item[2] and
                original.casefold() in item[1].casefold() and "("+str(year)+")" in item[1] and
                not re.search(r"(?i)upscale|handmade\s+AI|AI\s+remaster",item[1])]
            if not found:
                print("NO MATCH",name,flush=True)
                continue
            number=found[0][0]
            entries.append({"title":name,"originalTitle":original,"year":year,"imdb":"",
                "url":"https://nnmclub.to/forum/viewtopic.php?t="+number,
                "searchUrl":ROOT+"?"+urllib.parse.urlencode({"q":query,"w":"title"}),
                "quality":"1440p","provider":"NNM-Club","seedersAtCheck":None,"sizeGB":None})
            print("FOUND",name,flush=True)
        assert len(entries)>=1
        Path("content/stations/bt-qhd.json").write_text(json.dumps(entries,ensure_ascii=False,indent=2)+"\n",encoding="utf-8")
        print("TOTAL",len(entries))
    else:
        queries=["Haunted Mansion 2023","Companion 2025"] + [f"1440p {y}" for y in range(2021,2027)]
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            for query,found in pool.map(inspect,queries):
                print(query,len(found),flush=True)
                for row in found: print(*row,flush=True)
