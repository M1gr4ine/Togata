"""Offline JNI test: synthetic local bytes and a seeder listening only on loopback."""
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile
import hashlib
import os
import subprocess

root = Path(__file__).resolve().parents[3]
tools = root / '.tools' / 'android'
jar = tools / 'libtorrent4j-2.1.0-39.jar'
native = tools / 'libtorrent4j-windows-2.1.0-39.jar'
android = root / '.tools' / 'next-android' / 'sdk' / 'platforms' / 'android-35' / 'android.jar'
media = [tools / 'media3-common-1.4.1.jar', tools / 'media3-datasource-1.4.1.jar']
sources = root / 'platform' / 'android' / 'src' / 'main' / 'java' / 'app' / 'togata' / 'next'
test = Path(__file__).with_name('BtNativeChecks.java')
data_test = Path(__file__).with_name('BtDataSourceChecks.java')
framework = root / '.tools' / 'android-framework'
framework_jars = sorted((framework / 'jars').glob('*.jar'))
app_jars = sorted(path for path in tools.glob('*.jar')
                  if not path.name.startswith(('libtorrent4j-', 'guava-')))
if not framework_jars or not (framework / 'sdk').is_dir():
    raise FileNotFoundError('Offline Robolectric dependencies are required under .tools/android-framework')
for path in [jar, native, android, *media]:
    if not path.is_file():
        raise FileNotFoundError(path)

with TemporaryDirectory(prefix='bt-fixture-', dir=Path(__file__).parent) as temp:
    folder = Path(temp)
    library = folder / 'libtorrent4j.dll'
    with ZipFile(native) as archive:
        library.write_bytes(archive.read('lib/x86_64/libtorrent4j.dll'))
    files = folder / 'seed' / 'movie'
    files.mkdir(parents=True)
    video = bytes(range(256)) * 32768
    prefix = b'x' * 731
    (files / 'extra.txt').write_bytes(prefix)
    (files / 'film.mp4').write_bytes(video)
    payload = prefix + video
    pieces = b''.join(hashlib.sha1(payload[i:i + 32768]).digest() for i in range(0, len(payload), 32768))
    info = (b'd5:filesld6:lengthi731e4:pathl9:extra.txteed6:lengthi%de4:pathl8:film.mp4eee'
            b'4:name5:movie12:piece lengthi32768e6:pieces%d:' % (len(video), len(pieces))) + pieces + b'e'
    (folder / 'movie.torrent').write_bytes(b'd4:info' + info + b'e')
    cp = os.pathsep.join(map(str, [folder, jar, android, *framework_jars, *app_jars]))
    subprocess.run(['javac', '-encoding', 'UTF-8', '--release', '8', '-proc:none', '-cp', cp, '-d', str(folder),
                    str(sources / 'BtStream.java'), str(sources / 'BtPeerDiscovery.java'),
                    str(sources / 'BtDataSource.java'), str(test),
                    str(data_test), str(sources / 'MobileDns.java'), str(test.with_name('MobileDnsChecks.java'))],
                   check=True)
    subprocess.run(['java', '-Dfile.encoding=UTF-8', '-Dlibtorrent4j.jni.path=' + str(library),
                    '-cp', cp, 'app.togata.next.BtNativeChecks', str(folder)],
                   cwd=folder, check=True, timeout=140)
    subprocess.run(['java', '-Dfile.encoding=UTF-8', '-Dlibtorrent4j.jni.path=' + str(library),
                    '-Drobolectric.offline=true', '-Drobolectric.dependency.dir=' + str(framework / 'sdk'),
                    '-Djava.awt.headless=true', '-Dbt.fixture=' + str(folder), '-cp', cp,
                    'org.junit.runner.JUnitCore', 'app.togata.next.BtDataSourceChecks',
                    'app.togata.next.MobileDnsChecks'],
                   cwd=folder, check=True, timeout=140)
