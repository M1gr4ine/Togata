"""python -B android/build.py [--test] [--bt-candidate] [--online] [--stage] [--framework] [--new-key]"""
import hashlib, os, secrets, shutil, subprocess, sys, tempfile, zipfile
from pathlib import Path
from PIL import Image
from deps import build, cache, here, native_libraries, prepare, root

platform,tools,jars=prepare()
classpath=os.pathsep.join(map(str,jars))
def run(*args, **kw):
    # Old Windows Android tools use the active code page for directory walks.
    prefix=str(root)+os.sep
    subprocess.run([str(x).replace(prefix,'') for x in args],cwd=root,check=True,**kw)

def tests():
    cp=classpath+os.pathsep+str(cache/'json-20240303.jar')
    out=build/'tests'
    out.mkdir(exist_ok=True)
    run('javac','-encoding','UTF-8','--release','8','-Xlint:-options','-cp',cp+os.pathsep+str(platform),'-d',out,
        *[here/'src/app/togata'/(n+'.java') for n in ('UpdateRelease','Quality','VideoHeader','SubtitlePolicy','Film','Routes','Design','Scrub','HlsText','Captions','FilmShelves','Library','Net','Stream','Find','BtCatalog','BtVerified')],
        *[here/'src/app/togata'/(n+'.java') for n in ('ApiProvider','TranslationApi','TranslationProfiles')],
        here/'test/Checks.java',here/'test/TranslationApiChecks.java',here/'test/TranslationProfileChecks.java')
    run('java','-Dfile.encoding=UTF-8','-Djava.net.useSystemProxies=true',
        '-cp',str(out)+os.pathsep+cp+os.pathsep+str(platform),'app.togata.Checks',root/'content',str('--online' in sys.argv).lower())

def sign(aligned,output):
    # Local per-project signing identity. Never put secrets into command arguments.
    store=cache/'togata.p12'
    secret=cache/'togata.pass'
    if not store.exists():
        if secret.exists() or output.exists() or '--new-key' not in sys.argv:
            raise RuntimeError('Restore .tools/android/togata.{p12,pass}, or --new-key on first build.')
        secret.write_text(secrets.token_urlsafe(48),encoding='ascii')
        run('keytool','-genkeypair','-alias','togata','-keystore',store,'-keyalg','RSA',
            '-keysize','3072','-validity','10950','-storetype','PKCS12',
            '-storepass:file',secret,'-dname','CN=Togata Android')
    checked=aligned.with_name('release.apk')
    signer=tools/'lib/apksigner.jar'
    run('java','-jar',signer,'sign','--ks',store,'--ks-pass','file:'+str(secret),
        '--v4-signing-enabled','false','--out',checked,aligned)
    run('java','-jar',signer,'verify','--verbose','--print-certs',checked)
    verify(checked)
    if '--framework' in sys.argv:
        # Keep the previous signed release in place if either framework suite fails.
        staging=root/'artifacts/android-candidate-framework'
        staging.mkdir(parents=True,exist_ok=True)
        pending=staging/'check-only.apk'
        fingerprint=hashlib.sha256(checked.read_bytes()).digest()
        checked.replace(pending)
        run(sys.executable,'-B',here/'framework/run.py','--stage')
        assert hashlib.sha256(pending.read_bytes()).digest()==fingerprint
        checked=pending
    output.parent.mkdir(exist_ok=True)
    checked.replace(output)
    print(output.name,output.stat().st_size,'bytes, sha256',hashlib.sha256(output.read_bytes()).hexdigest())

def verify(checked):
    run(tools/'zipalign.exe','-c','4',checked)
    manifest=subprocess.check_output([str(tools/'aapt2.exe'),'dump','badging',str(checked.relative_to(root))],cwd=root)
    assert b"package: name='app.togata' versionCode='23' versionName='1.11.1'" in manifest
    assert b"launchable-activity: name='app.togata.MainActivity'" in manifest
    assert b"minSdkVersion:'26'" in manifest and b"targetSdkVersion:'35'" in manifest
    permissions={line.split(b"'")[1] for line in manifest.splitlines() if line.startswith(b'uses-permission')}
    assert permissions=={b'android.permission.INTERNET',b'android.permission.ACCESS_NETWORK_STATE'},permissions
    print("PASS launcher, min SDK 26, target SDK 35, network-only permissions and APK alignment")
    with zipfile.ZipFile(checked) as f:
        assert not f.testzip()
        for member, data in native_libraries():
            assert data.startswith(b'\x7fELF') and f.read(member)==data
        assert f.getinfo('assets/BT-LICENSES.txt').file_size>1000
        assert f.getinfo('assets/videos/dailydweebs.mp4').compress_type == zipfile.ZIP_STORED
        for name in ('assets/fonts/SmileySans-Oblique.ttf','assets/fonts/OFL.txt','assets/films.json','assets/sources.json','assets/site-index.json','assets/stations/nasa.json','assets/classics.json','classes.dex'):
            assert f.getinfo(name).file_size > 100
        assert hashlib.sha256(f.read('assets/fonts/SmileySans-Oblique.ttf')).hexdigest()=='b447d7e781f08bc95c4c9f23ba71ed2b8ebb639aa7184485c71c4ca5afcd25c4'
        print('PASS embedded Smiley Sans 2.0.1 and OFL')
        for path in (root/'content').rglob('*'):
            if path.is_file():
                assert path.read_bytes()==f.read('assets/'+path.relative_to(root/'content').as_posix()),path
        dex=b''.join(f.read(name) for name in f.namelist() if name.endswith('.dex'))
        # Short BMP strings in DEX have a one-byte UTF-16 length and a NUL terminator.
        # Match complete entries so library identifiers sharing a suffix cannot collide.
        def dex_name(name):
            return bytes([len(name)])+name.encode('utf-8')+b'\0'
        for name in ('电影刊物 · 深色','电影刊物 · 浅色'):
            assert dex_name(name) in dex,name
        for name in ('Material 3','液态玻璃','黑白漫画','diffuseBehind','screenTone','inkFrame'):
            assert dex_name(name) not in dex,name
        print("PASS 1.11.1 versionCode 23, editorial dark and light only")
        for desc in (b'Lapp/togata/BtDataSource;',b'Lorg/libtorrent4j/swig/libtorrent_jni;',b'Lapp/togata/Quality;',b'Lapp/togata/CaptionTranslator;',b'Lapp/togata/DeviceTranslate;',b'Lapp/togata/VideoHeader;',b'Lapp/togata/FrameShot;',b'Lapp/togata/Transport;',b'Lapp/togata/CinemaSeekBar;',b'Lapp/togata/HlsText;',b'Lapp/togata/SubtitleMenu;',b'Lapp/togata/Captions;',b'Lapp/togata/MainActivity;',b'Landroidx/media3/exoplayer/ExoPlayer;',
                b'Landroidx/media3/exoplayer/hls/HlsMediaSource;',b'Lokhttp3/OkHttpClient;'):
            assert desc in dex, desc
        assert not any(name.endswith(('.p12','.pass','.keystore','.jks')) for name in f.namelist())
        print("PASS packaged content, bundled movie, Media3, HTTP and signing key exclusion")

def assemble(work):
    res=work/'res'
    shutil.copytree(here/'res',res)
    draw=res/'drawable-nodpi'
    draw.mkdir()
    with Image.open(root/'src/Togata.App/Assets/Eri.png') as im:
        face=Image.new('RGBA',(432,432))
        face.alpha_composite(im.convert('RGBA').resize((280,280),Image.Resampling.LANCZOS),(76,76))
        face.save(draw/'face.png')
        im.resize((240,240),Image.Resampling.LANCZOS).save(draw/'avatar.png')
    packs=[]
    for jar in jars:
        aar=jar.with_suffix('.aar')
        if aar.exists():
            with zipfile.ZipFile(aar) as z:
                import xml.etree.ElementTree as ET
                packs.append(ET.fromstring(z.read('AndroidManifest.xml')).attrib['package'])
                for f in z.namelist():
                    if not f.startswith('res/') or f.endswith('/'): continue
                    target=work/f
                    if f.startswith('res/values'):
                        target=target.with_name('lib'+str(len(packs))+'.xml')
                    target.parent.mkdir(exist_ok=True,parents=True)
                    target.write_bytes(z.read(f))
    aapt=tools/'aapt2.exe'
    run(aapt,'compile','--dir',res,'-o',work/'res.zip')
    base=work/'base.apk'
    run(aapt,'link','-o',base,'-I',platform,'--manifest',here/'AndroidManifest.xml',
        '--auto-add-overlay','--java',work/'gen','--extra-packages',':'.join(packs),
        '-A',root/'content','-0','mp4',work/'res.zip')
    classes=work/'classes'
    classes.mkdir()
    run('javac','-encoding','UTF-8','--release','8','-Xlint:-options',
        '-cp',str(platform)+os.pathsep+classpath,'-d',classes,
        *sorted((here/'src').rglob('*.java')),*sorted((work/'gen').rglob('*.java')))
    app=work/'app.jar'
    run('jar','cf',app,'-C',classes,'.')
    dex=work/'dex'
    dex.mkdir()
    run('java','-Xmx1800m','-cp',tools/'lib/d8.jar','com.android.tools.r8.D8','--release',
        '--lib',platform,'--min-api','26','--output',dex,app,*jars)
    clean=work/'clean.apk'
    with zipfile.ZipFile(base) as archive, zipfile.ZipFile(clean,'w') as z:
        for entry in archive.infolist():
            z.writestr(entry.filename,archive.read(entry),entry.compress_type)
        for f in sorted(dex.glob('*.dex')): z.write(f,f.name,zipfile.ZIP_DEFLATED)
        with zipfile.ZipFile(cache/'okhttp-4.12.0.jar') as lib:
            name='okhttp3/internal/publicsuffix/publicsuffixes.gz'
            z.writestr(name,lib.read(name))
        for member, data in native_libraries():
            z.writestr(member,data,zipfile.ZIP_DEFLATED)
        z.write(here/'deps.lock.json','assets/deps.lock.json')
        for f in here.glob('*.txt'): z.write(f,'assets/'+f.name)
    aligned=work/'aligned.apk'
    run(tools/'zipalign.exe','-f','4',clean,aligned)
    if '--stage' in sys.argv:
        verify(aligned)
        # Isolated unsigned check package. Never sign, install or replace the release.
        stage=root/'artifacts/android-candidate-framework'
        stage.mkdir(parents=True,exist_ok=True)
        aligned.replace(stage/'check-only.apk')
        print('PASS staged unsigned package for JVM tests')
        return
    sign(aligned,root/'outputs'/('Togata-BT-Android.apk' if '--bt-candidate' in sys.argv else 'Togata-Android.apk'))

if __name__=='__main__':
    tests()
    if '--test' not in sys.argv:
        with tempfile.TemporaryDirectory(dir=build) as tmp: assemble(Path(tmp))
