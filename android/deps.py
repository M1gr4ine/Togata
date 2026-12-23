"""Pinned inputs for the small stand-alone SDK build. Requires Python 3.10+."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.request import urlopen
from zipfile import ZipFile
from tempfile import NamedTemporaryFile
import hashlib, json, re, stat, time

here = Path(__file__).resolve().parent
root = here.parent
cache = root / '.tools' / 'android'
build = root / 'artifacts' / 'android'
sdk = 'https://dl.google.com/android/repository/'
google = 'https://dl.google.com/dl/android/maven2/'
central = 'https://repo.maven.apache.org/maven2/'
files = {n: sdk+n for n in ['platform-35_r02.zip', 'build-tools_r35_windows.zip']}
lockfile = here/'deps.lock.json'

def maven(repository, group, modules, version, kind='aar'):
    for module in modules.split():
        name = f'{module}-{version}.{kind}'
        files[name] = repository+group.replace('.','/')+f'/{module}/{version}/{name}'

maven(google, 'androidx.media3', ' '.join('media3-'+s for s in
    'common container extractor datasource decoder database exoplayer exoplayer-hls datasource-okhttp'.split()), '1.4.1')
maven(google, 'androidx.annotation', 'annotation', '1.3.0', 'jar')
maven(google, 'androidx.collection', 'collection', '1.2.0', 'jar')
maven(google, 'androidx.core', 'core', '1.8.0')
maven(google, 'androidx.exifinterface', 'exifinterface', '1.3.6')
maven(google, 'androidx.versionedparcelable', 'versionedparcelable', '1.1.1')
maven(google, 'androidx.customview', 'customview', '1.1.0')
maven(google, 'androidx.lifecycle', 'lifecycle-common', '2.4.1', 'jar')
maven(google, 'androidx.lifecycle', 'lifecycle-runtime', '2.4.1')
maven(google, 'androidx.arch.core', 'core-common', '2.1.0', 'jar')
maven(google, 'androidx.arch.core', 'core-runtime', '2.1.0')
maven(google, 'androidx.concurrent', 'concurrent-futures', '1.1.0', 'jar')
maven(central, 'com.google.guava', 'guava', '33.2.0-android', 'jar')
maven(central, 'com.google.guava', 'failureaccess', '1.0.2', 'jar')
maven(central, 'com.squareup.okhttp3', 'okhttp', '4.12.0', 'jar')
maven(central, 'com.squareup.okio', 'okio-jvm', '3.6.0', 'jar')
maven(central, 'org.jetbrains.kotlin', 'kotlin-stdlib', '1.9.22', 'jar')
maven(central, 'org.json', 'json', '20240303', 'jar')

torrent_version = '2.1.0-39'
torrent_abis = {'arm':'armeabi-v7a','arm64':'arm64-v8a','x86':'x86','x86_64':'x86_64'}
maven(central, 'org.libtorrent4j', 'libtorrent4j', torrent_version, 'jar')
maven(central, 'org.libtorrent4j', ' '.join('libtorrent4j-android-'+arch for arch in torrent_abis), torrent_version, 'jar')

def native_libraries():
    for arch, abi in torrent_abis.items():
        name = 'libtorrent4j-android-'+arch+'-'+torrent_version+'.jar'
        member = 'lib/'+abi+'/libtorrent4j.so'
        with ZipFile(cache/name) as archive:
            yield member, archive.read(member)

def _lock():
    def unique(pairs):
        values = dict(pairs)
        if len(values) != len(pairs):
            raise ValueError('Duplicate Android dependency in deps.lock.json')
        return values

    expected = json.loads(lockfile.read_text(encoding='utf-8'), object_pairs_hook=unique)
    if not isinstance(expected, dict) or expected.keys() != files.keys() or not expected:
        raise ValueError('Android deps.lock.json must list exactly the pinned inputs')
    for name, digest in expected.items():
        if not isinstance(digest, str) or not re.fullmatch('[0-9a-f]{64}', digest):
            raise ValueError(f'Invalid locked SHA-256 for {name}')
    return expected

def _exists(path, directory=False):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return False
    regular = stat.S_ISREG(info.st_mode) and info.st_nlink == 1
    valid = stat.S_ISDIR(info.st_mode) if directory else regular
    if not valid or getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
        raise ValueError(f'Unsafe Android cache entry: {path.name}')
    return True

def _directory(path):
    if not _exists(path, True):
        path.mkdir(exist_ok=True)
        _exists(path, True)

def _hash(stream):
    digest = hashlib.sha256()
    for block in iter(lambda: stream.read(1 << 20), b''):
        digest.update(block)
    return digest.hexdigest()

def _matches(path, expected):
    with path.open('rb') as stream:
        return _hash(stream) == expected

def _write_verified(path, source, expected):
    # Never expose a partial download or an unverified executable as a cache hit.
    tmp = None
    try:
        with NamedTemporaryFile(dir=path.parent, delete=False) as output:
            tmp = Path(output.name)
            for block in iter(lambda: source.read(1 << 20), b''):
                output.write(block)
        if not _matches(tmp, expected):
            raise ValueError(f'Wrong SHA-256 for {path.name}')
        tmp.replace(path)
    finally:
        if tmp is not None:
            tmp.unlink(missing_ok=True)

def _member(archive, info, dest):
    # The reference digest always comes from the verified ZIP or AAR, never a
    # sidecar file or the timestamp of a previous extraction.
    with archive.open(info) as source:
        digest = _hash(source)
    if _exists(dest) and _matches(dest, digest):
        return
    with archive.open(info) as source:
        _write_verified(dest, source, digest)

def _sdk(path):
    folder = path.with_suffix('')
    _directory(folder)
    with ZipFile(path) as archive:
        dirs, members = set(), {}
        for info in archive.infolist():
            name = info.filename.removesuffix('/')
            parts = name.split('/')
            if ('\\' in name or ':' in name or
                    any(not p or p.endswith((' ', '.')) for p in parts)):
                raise ValueError('Unexpected SDK archive path')
            dest = folder.joinpath(*parts)
            dirs.update(folder.joinpath(*parts[:n]) for n in range(1, len(parts)))
            if info.is_dir():
                dirs.add(dest)
            else:
                if dest in members:
                    raise ValueError('Duplicate SDK archive path')
                members[dest] = info
        if not members or dirs.intersection(members):
            raise ValueError('Invalid SDK archive structure')
        # Reject shadow executables and unlisted DLLs in the tool search path.
        # Check each directory before traversing it, including Windows junctions.
        for parent in [folder, *sorted(dirs, key=lambda p: len(p.parts))]:
            _directory(parent)
            for actual in parent.iterdir():
                if actual not in dirs and actual not in members:
                    raise ValueError(f'Unexpected SDK cache entry: {actual.name}')
        for dest, info in members.items():
            _member(archive, info, dest)
    return members

def prepare(*, offline=False):
    expected = _lock()
    for folder in (cache.parent, cache, build.parent, build):
        _directory(folder)
    missing = []
    for name, digest in expected.items():
        path = cache/name
        if not _exists(path):
            missing.append(name)
        elif not _matches(path, digest):
            raise ValueError(f'Wrong SHA-256 for cached {name}')
        # The build discovers sibling AAR resources next to classpath JARs.
        if name.endswith('.jar') and _exists(path.with_suffix('.aar')):
            raise ValueError(f'Unexpected AAR next to {name}')

    if missing and offline:
        raise FileNotFoundError(f'Android input missing in offline mode: {missing[0]}')

    def fetch(name):
        for trial in range(3):
            try:
                print('Get', name, flush=True)
                with urlopen(files[name], timeout=65) as response:
                    _write_verified(cache/name, response, expected[name])
                return
            except OSError:
                if trial == 2:
                    raise
                time.sleep(2)

    with ThreadPoolExecutor(max_workers=6) as pool:
        list(pool.map(fetch, missing))
    jars, sdk_files = [], set()
    for name in files:
        path = cache/name
        if name.endswith('.aar'):
            dest = path.with_suffix('.jar')
            with ZipFile(path) as archive:
                _member(archive, archive.getinfo('classes.jar'), dest)
            jars.append(dest)
        elif name.endswith('.zip'):
            sdk_files.update(_sdk(path))
        elif not name.startswith(('json-', 'libtorrent4j-android-')):
            jars.append(path)
    platform = cache/'platform-35_r02/android-35/android.jar'
    tools = cache/'build-tools_r35_windows/android-15'
    required = {platform, tools/'aapt2.exe', tools/'zipalign.exe', tools/'lib/d8.jar', tools/'lib/apksigner.jar'}
    if not required.issubset(sdk_files):
        raise ValueError('Pinned Android SDK or build tools are incomplete')
    return platform, tools, jars

if __name__ == '__main__':
    print(prepare()[:2])
