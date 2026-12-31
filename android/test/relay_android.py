"""Offline Android tests for native media input, VPN routes and picture-in-picture."""
from pathlib import Path
from tempfile import TemporaryDirectory
import os
import subprocess

tests = Path(__file__).resolve().parent
root = tests.parents[1]
tools = root / '.tools'
android = tools / 'next-android/sdk/platforms/android-35/android.jar'
flutter = tools / 'flutter/bin/cache/artifacts/engine/android-arm64-release/flutter.jar'
framework = tools / 'android-framework'
jars = sorted((framework / 'jars').glob('*.jar'))
if not jars or not (framework / 'sdk').is_dir():
    raise FileNotFoundError('Offline Robolectric dependencies are required under .tools/android-framework')
if not android.is_file():
    raise FileNotFoundError(android)
if not flutter.is_file():
    raise FileNotFoundError(flutter)

sources = root / 'android/src/main/java/app/togata/next'
work = root / '_work'
work.mkdir(exist_ok=True)
with TemporaryDirectory(prefix='android-relay-', dir=work) as folder:
    cp = os.pathsep.join(map(str, [folder, android, flutter, *jars]))
    subprocess.run(
        ['javac', '-encoding', 'UTF-8', '-proc:none', '-cp', cp, '-d', folder,
         str(sources / 'ImportedMedia.java'), str(sources / 'LoopbackMedia.java'), str(sources / 'MobileDns.java'),
         str(sources / 'MobilePip.java'), str(tests / 'MobilePipChecks.java'),
         str(tests / 'LoopbackMediaChecks.java'), str(tests / 'MobileDnsChecks.java')],
        check=True,
    )
    subprocess.run(
        ['java', '-Dfile.encoding=UTF-8', '-Drobolectric.offline=true',
         '-Drobolectric.dependency.dir=' + str(framework / 'sdk'), '-Djava.awt.headless=true',
         '-cp', cp, 'org.junit.runner.JUnitCore', 'app.togata.next.LoopbackMediaChecks',
         'app.togata.next.MobileDnsChecks', 'app.togata.next.MobilePipChecks'],
        cwd=folder, check=True, timeout=140,
    )
