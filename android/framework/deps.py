"""Prepare pinned Maven artifacts for the optional, isolated JVM checks."""
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
from urllib.request import urlopen
import hashlib, json, os, re, sys, zipfile

SOURCE=Path(__file__).resolve().parent
ROOT=SOURCE.parents[1]
HERE=ROOT/'artifacts/android-framework'
CACHE=ROOT/'.tools/android-framework'
LIB=CACHE/'jars'
SDK=CACHE/'sdk'
DIST=CACHE/'dist'
CENTRAL='https://repo.maven.apache.org/maven2/'
GOOGLE='https://dl.google.com/dl/android/maven2/'
LOCK=json.loads((SOURCE/'checksums.json').read_text(encoding='utf-8'))

def digest(file,algorithm='sha256'):
    h=hashlib.new(algorithm)
    with file.open('rb') as f:
        for chunk in iter(lambda:f.read(1<<20),b''):h.update(chunk)
    return h.hexdigest()

def artifact(record,online=False):
    url=record['url']
    if not url.startswith((CENTRAL,GOOGLE)):raise ValueError('untrusted repository')
    name=url.rsplit('/',1)[-1]
    if not re.fullmatch(r'[\w.-]+\.(jar|aar)',name):raise ValueError('invalid artifact')
    dest=(SDK if name.startswith('android-all-') else DIST if name.endswith('.aar') else LIB)/name
    if not dest.exists() or digest(dest)!=record['sha256']:
        if not online:raise ValueError('Run android/framework/deps.py to restore '+name)
        partial=dest.with_suffix('.part')
        with urlopen(url,timeout=100) as src,partial.open('wb') as output:
            if not src.geturl().startswith((CENTRAL,GOOGLE)):raise ValueError('repository redirect')
            while True:
                chunk=src.read(1<<20)
                if not chunk:break
                if output.tell()+len(chunk)>record['size']:raise ValueError(name+' size')
                output.write(chunk)
        if digest(partial)!=record['sha256']:raise ValueError(name+' checksum')
        partial.replace(dest)
    if dest.suffix=='.aar':
        jar=LIB/dest.with_suffix('.jar').name
        with zipfile.ZipFile(dest) as z:data=z.read('classes.jar')
        if not jar.exists() or data!=jar.read_bytes():
            if not online:raise ValueError('Run android/framework/deps.py to restore '+name)
            jar.write_bytes(data)
        return jar
    return dest

if __name__=='__main__':
    for folder in (LIB,SDK,DIST):folder.mkdir(parents=True,exist_ok=True)
    with ThreadPoolExecutor(max_workers=3) as pool:
        checked=list(pool.map(lambda rec:artifact(rec,True),LOCK))
    print('PASS',len(checked),'pinned framework dependencies,',sum(rec['size'] for rec in LOCK),'bytes')
