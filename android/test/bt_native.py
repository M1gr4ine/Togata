"""Windows JNI integration check. Only 127.0.0.1 and the bundled movie are used."""
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile
import sys, runpy, hashlib, json, os, subprocess, urllib.request

root=Path(__file__).resolve().parents[2]
cache=root/'.tools/android'
jar=cache/'libtorrent4j-2.1.0-39.jar'
dll=cache/'libtorrent4j-windows-2.1.0-39.jar'
lock=json.loads((root/'android/deps.lock.json').read_text())
assert hashlib.sha256(jar.read_bytes()).hexdigest()==lock[jar.name]
if not dll.exists():
    url='https://repo.maven.apache.org/maven2/org/libtorrent4j/libtorrent4j-windows/2.1.0-39/'+dll.name
    data=urllib.request.urlopen(url,timeout=60).read()
else:
    data=dll.read_bytes()
assert hashlib.sha256(data).hexdigest()=='98b94baa899c0a92019bf61f360d1d4ffd9da4f3bc7f6c1076fa8e639a96346e'
if not dll.exists():dll.write_bytes(data)
work=root/'artifacts/android'
work.mkdir(parents=True,exist_ok=True)
with TemporaryDirectory(dir=work) as tmp:
    folder=Path(tmp)
    library=folder/'libtorrent4j.dll'
    library.write_bytes(ZipFile(dll).read('lib/x86_64/libtorrent4j.dll'))
    files=folder/'seed/movie'
    files.mkdir(parents=True)
    video=(root/'content/videos/dailydweebs.mp4').read_bytes()
    prefix=b'x'*731
    (files/'extra.txt').write_bytes(prefix)
    (files/'film.mp4').write_bytes(video)
    payload=prefix+video
    pieces=b''.join(hashlib.sha1(payload[i:i+32768]).digest() for i in range(0,len(payload),32768))
    info=(b'd5:filesld6:lengthi731e4:pathl9:extra.txteed6:lengthi%de4:pathl8:film.mp4eee'
          b'4:name5:movie12:piece lengthi32768e6:pieces%d:'%(len(video),len(pieces)))+pieces+b'e'
    (folder/'movie.torrent').write_bytes(b'd4:info'+info+b'e')
    sources=[root/'android/src/app/togata/BtStream.java',root/'android/test/BtNativeChecks.java']
    java=['java','-Dfile.encoding=UTF-8','-Dlibtorrent4j.jni.path='+str(library)]
    jars=[jar]
    main=['app.togata.BtNativeChecks',folder]
    if '--media3' in sys.argv:
        fw=runpy.run_path(str(root/'android/framework/deps.py'))
        platform,tools,app=runpy.run_path(str(root/'android/deps.py'))['prepare'](offline=True)
        jars=[p for p in map(fw['artifact'],fw['LOCK']) if p.parent==fw['LIB']]
        jars.extend(p for p in app if not p.name.startswith('guava-'))
        jars.append(platform)
        sources.extend([root/'android/src/app/togata/BtDataSource.java',root/'android/test/BtMediaChecks.java'])
        java+=['-Drobolectric.offline=true','-Drobolectric.dependency.dir='+str(fw['SDK']),
               '-Djava.awt.headless=true','-Dbt.fixture='+str(folder)]
        main=['org.junit.runner.JUnitCore','app.togata.BtMediaChecks']
    cp=os.pathsep.join(map(str,[folder,*jars]))
    subprocess.run(['javac','-encoding','UTF-8','--release','8','-Xlint:-options','-proc:none',
                    '-cp',cp,'-d',folder,*sources],check=True)
    subprocess.run([*java,'-cp',cp,*main],cwd=folder,check=True,timeout=140)
