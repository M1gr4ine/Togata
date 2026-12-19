"""Run isolated offline tests of the delivered APK's resources and the original Java sources."""
from deps import *
from subprocess import run,PIPE,STDOUT
from collections import defaultdict
from runpy import run_path

APP=ROOT/'android'
stage='--stage' in sys.argv
if stage:HERE=ROOT/'artifacts/android-candidate-framework'
APK=HERE/'check-only.apk' if stage else ROOT/'outputs/Togata-Android.apk'
BUILD=HERE/'test-classes'
TMP=CACHE/'tmp'
HOME=CACHE/'home'
for folder in (TMP,HOME,BUILD):folder.mkdir(parents=True,exist_ok=True)
env=dict(os.environ)
for key in ['JAVA_TOOL_OPTIONS','_JAVA_OPTIONS','JDK_JAVA_OPTIONS','CLASSPATH','ANDROID_HOME','ANDROID_SDK_ROOT']:
    env.pop(key,None)
env.update(TEMP=str(TMP),TMP=str(TMP),USERPROFILE=str(HOME),HOME=str(HOME))
def command(*args,log=None):
    proc=run(list(map(str,args)),cwd=ROOT,env=env,stdout=PIPE,stderr=STDOUT,timeout=155)
    out=proc.stdout.decode('utf-8','replace').replace('\r','')
    if log:(HERE/log).write_text(out,encoding='utf-8')
    if proc.returncode:
        print(out[:5200])
        print('\n'.join(l for l in out.splitlines() if 'Caused by:' in l)[:1800])
        raise SystemExit(proc.returncode)
    return out
def short(p):return str(p.relative_to(ROOT))
def digest_app():
    hashes={short(p):digest(p,'sha256') for p in [APK,APP/'AndroidManifest.xml',*sorted((APP/'src').rglob('*.java'))]}
    return hashes
before=digest_app()
framework=[artifact(record) for record in LOCK]
# Use the same verified artifacts as build.py, even when run independently.
platform,tools,verified=run_path(str(APP/'deps.py'))['prepare'](offline=True)
real_jars=[jar for jar in verified if not jar.name.startswith('guava-')]
aapt=tools/'aapt2.exe'
resources=command(short(aapt),'dump','resources',short(APK))
values=defaultdict(dict)
for index,kind,name in re.findall(r'\bresource (0x[0-9a-f]+) (\w+)/(\w+)',resources):
    values[kind][name]=index
assert 'avatar' in values['drawable']
r=HERE/'R.java'
r.write_text('package app.togata;\npublic final class R {\n'+''.join(
    '  public static final class '+kind+' {\n'+''.join(
        '    public static final int '+name+'='+index+';\n' for name,index in values[kind].items())+'  }\n'
    for kind in ['drawable','mipmap','color','style'])+'}\n',encoding='utf-8')
props=BUILD/'com/android/tools/test_config.properties';props.parent.mkdir(parents=True,exist_ok=True)
def esc(p):
    return str(p.as_posix()).encode('unicode-escape').decode()
props.write_text(f'android_merged_manifest={esc(APP/"AndroidManifest.xml")}\nandroid_custom_package=app.togata\nandroid_resource_apk={esc(APK)}\nandroid_merged_assets={esc(ROOT/"content")}\nandroid_merged_resources={esc(APP/"res")}\n',encoding='ascii')
java=['-Djava.awt.headless=true','-Djava.io.tmpdir='+str(TMP),'-Duser.home='+str(HOME),'-Dfile.encoding=UTF-8','-Dstdout.encoding=UTF-8','-Dstderr.encoding=UTF-8','-XX:ActiveProcessorCount=2','-Xmx900m','-XX:+UseSerialGC']
cp=os.pathsep.join(short(p) for p in [BUILD,*sorted(p for p in framework if p.parent==LIB),*real_jars,platform])
sources=sorted((APP/'src').rglob('*.java'))
print('Compiling original app sources',flush=True)
compile=command('javac',*['-J'+v for v in java],'-encoding','UTF-8','-proc:none','-Xlint:-options','--release','8','-cp',cp,'-d',short(BUILD),
        *[short(p) for p in sources],short(r),short(SOURCE/'FrameworkChecks.java'),log='compile.log')
if '--compile' in sys.argv:raise SystemExit(0)
options=['-Drobolectric.offline=true','-Drobolectric.dependency.dir='+str(SDK),'-Drobolectric.usePreinstrumentedJars=true',
         '-Drobolectric.graphicsMode=LEGACY','-Drobolectric.sqliteMode=LEGACY']
for pkg in 'java.lang java.lang.reflect java.util java.io java.net java.nio java.time jdk.internal.access jdk.internal.misc sun.nio.ch'.split():
    options.append('--add-opens=java.base/'+pkg+'=ALL-UNNAMED')
print('Offline JVM framework checks, headless=true',flush=True)
out=command('java',*java,*options,'-cp',cp,'org.junit.runner.JUnitCore','app.togata.FrameworkChecks',log='framework.log')
print(out[-2300:])
assert 'OK (22 tests)' in out
assert before==digest_app()
(HERE/'tested-inputs.json').write_text(json.dumps(before,indent=2),encoding='utf-8')
print('PASS unchanged APK and app sources',before[short(APK)])
