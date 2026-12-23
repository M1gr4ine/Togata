"""Verify built Togata packages, then create the release ZIPs and SHA256SUMS.txt.

Run from a release checkout with Python 3.10+ and Git. Never builds, signs or uploads.
"""
import argparse
import hashlib
import io
import json
import os
import re
import stat
import subprocess
import tempfile
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZIP_STORED, BadZipFile, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[1]
WINDOWS, SOURCE, ANDROID = "Togata-Windows-x64.zip", "Togata-Source.zip", "Togata-Android.apk"
SUMS = "SHA256SUMS.txt"
BLOCKED = re.compile(
    r"(?i)(?:^|/)(?:\.git|\.tools|\.env(?:\..*)?|\.vs|\.idea|bin|obj|__pycache__|artifacts|outputs|"
    r"logs?|cache|posters-v1|profiles?|screenshots?|captures?|留影|library\.json|id_(?:rsa|ed25519)|\.ssh)(?:/|$)"
    r"|\.(?:p12|pfx|pass|pem|key|jks|keystore|pk8|kdbx|secret|log|bak|tmp|pyc|dmp|local\.json|user)(?:$|\.)"
)


def check(ok, message):
    if not ok:
        raise ValueError(message)


def names(paths):
    seen = set()
    for name in paths:
        parts = name.split("/")
        check(not BLOCKED.search(name), "Rejected a private or generated path")
        check(not re.search(r'[\x00-\x1f\\:*?"<>|]', name) and
              all(p and not p.endswith((" ", ".")) for p in parts), "Unsafe archive path")
        check(name.casefold() not in seen, "Duplicate archive path")
        seen.add(name.casefold())


def plain(path, directory=False):
    info = path.lstat()
    check((stat.S_ISDIR if directory else stat.S_ISREG)(info.st_mode)
          and not getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT,
          "Unexpected link or file type")


def files(folder):
    plain(folder, True)
    result = {}

    def fail(error):
        raise error

    for base, dirs, entries in os.walk(folder, onerror=fail):
        for item in dirs + entries:
            path = Path(base) / item
            plain(path, item in dirs)
            if item in entries:
                result[path.relative_to(folder).as_posix()] = path
    names(result)
    return result


def git(*args, data=None):
    return subprocess.check_output(["git", "--no-replace-objects", *args], cwd=ROOT, input=data,
                                   env={**os.environ, "GIT_NO_LAZY_FETCH": "1", "GIT_OPTIONAL_LOCKS": "0"})


def snapshot(head):
    # Validate every path before asking Git for any file contents. Read raw objects,
    # never the index, worktree, or an export-subst / smudge filter.
    rows = {}
    for row in git("ls-tree", "-rz", head).split(b"\0")[:-1]:
        meta, name = row.split(b"\t", 1)
        mode, kind, oid = meta.split()
        check(kind == b"blob" and mode in (b"100644", b"100755"), "Unexpected symlink or submodule")
        rows[name.decode("utf-8")] = (mode, oid)
    names(rows)
    for name in rows:
        check(not name.lower().endswith((".dll", ".exe", ".apk", ".zip", ".aab")), "Unexpected binary in HEAD")
        if name.lower().endswith((".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".svg")):
            check(name.startswith("content/images/") or name == "src/Togata.App/Assets/Eri.png" or
                  name in ("docs/images/editorial-light.png", "docs/images/player-editorial-light.png") or
                  re.fullmatch(r"docs/images/(((player|quality|picker|sites|grade)-)?(editorial|material)\.png|masthead\.svg)", name),
                  "Unreviewed image in HEAD")
    batch = io.BytesIO(git("cat-file", "--batch", data=b"".join(oid + b"\n" for _, oid in rows.values())))
    source = {}
    for name, (_, oid) in rows.items():
        actual, kind, size = batch.readline().split()
        check((actual, kind) == (oid, b"blob"), "Unexpected Git object")
        source[name] = batch.read(int(size))
        check(batch.read(1) == b"\n", "Truncated Git object")
    return source, rows


def same(data, blob, name):
    # Only these text assets have legacy CRLF checkouts under * text=auto eol=lf.
    if data != blob and name.endswith((".json", ".txt", ".md", ".vtt", ".srt")):
        data = data.replace(b"\r\n", b"\n")
    check(data == blob, f"Different from HEAD: {name}")


# SHA-256 of the extracted libtorrent4j 2.1.0-39 payloads. Release checks
# can run without the SDK cache or network access.
ANDROID_NATIVE = {
    "lib/armeabi-v7a/libtorrent4j.so": "f8fbe9f7ba3703092d05bbd8ea39b75227cbd3b84c43aeefa5798464e018863c",
    "lib/arm64-v8a/libtorrent4j.so": "6428158f8e012f048f85eb790317e55cf8557ba4018d53e543e86dd9c25cef2f",
    "lib/x86/libtorrent4j.so": "de5d10d1e43882e56b4795b4e49071ea62d435444410a37c517fa60247ad0276",
    "lib/x86_64/libtorrent4j.so": "5c48c09033912792451ebe8d0c495b9655ce44c921bed8c78b2e08a7c1d6a399",
}


def verify_android_native(z):
    check({n for n in z.namelist() if n.startswith("lib/")} == ANDROID_NATIVE.keys(),
          "Android native library list mismatch")
    for name, digest in ANDROID_NATIVE.items():
        check(hashlib.sha256(z.read(name)).hexdigest() == digest, f"Wrong Android library: {name}")


def verify_builds(out, source, *, versioned=False, head=None):
    assets = files(ROOT / "content")
    expected = {n[8:] for n in source if n.startswith("content/")}
    check(set(assets) == expected, "Unexpected or missing worktree content")
    for key in ("CREDITS.md", "CATALOG-CREDITS.md", "fonts/OFL.txt", "licenses/Apache-2.0.txt"):
        check(source["content/" + key], "Missing content credits or license")

    tag = re.search(rb"<Version>([^<]+)</Version>", source["src/Togata.App/Togata.App.csproj"])
    check(tag and re.fullmatch(rb"[0-9]+\.[0-9]+\.[0-9]+", tag[1]), "Project version missing in HEAD")
    version = tag[1].decode()
    win = files(out / (f"Togata-{version}" if versioned else "Togata"))
    check({n[8:] for n in win if n.startswith("content/")} == expected, "Windows content list mismatch")
    apk = out / ANDROID
    plain(apk)
    extras = {n[8:]: n for n in source if re.fullmatch(r"android/(?:deps\.lock\.json|[^/]+\.txt)", n)}
    check({"LICENSE.txt", "NOTICES.txt", "BT-LICENSES.txt", "deps.lock.json"} <= extras.keys(), "Android notices missing")
    with ZipFile(apk) as z:
        names(z.namelist())
        verify_android_native(z)
        for name in z.namelist():
            check(name in ANDROID_NATIVE or name.startswith("assets/") or re.fullmatch(
                r"AndroidManifest\.xml|resources\.arsc|classes\d*\.dex|okhttp3/internal/publicsuffix/publicsuffixes\.gz|"
                r"META-INF/(MANIFEST\.MF|[\w-]+\.(SF|RSA|EC|DSA))|"
                r"res/[\w-]+/([\w.]+\.xml|(avatar|face|notify_panel_notification_icon_bg|notification_[\w.]+)\.png)", name),
                "Unexpected Android package file")
        check({n[7:] for n in z.namelist() if n.startswith("assets/")} == expected | extras.keys(),
              "Android assets list mismatch")
        for key in expected:
            data = assets[key].read_bytes()
            same(data, source["content/" + key], key)
            check(win["content/" + key].read_bytes() == data == z.read("assets/" + key), f"Asset mismatch: {key}")
        for key, path in extras.items():
            same(z.read("assets/" + key), source[path], path)
        check(z.getinfo("assets/videos/dailydweebs.mp4").compress_type == ZIP_STORED,
              "Bundled movie must be uncompressed in APK")
        check(z.getinfo("classes.dex").file_size and z.getinfo("resources.arsc").file_size and z.testzip() is None,
              "Incomplete or corrupt Android package")
        manifest = z.read("AndroidManifest.xml")

    deps = json.loads(win["Togata.deps.json"].read_bytes())
    target = deps["runtimeTarget"]["name"]
    check(target.endswith("/win-x64"), "Wrong Windows runtime")
    modules = deps["targets"][target]
    check("Togata/" + version in modules and f'versionName="{version}"'.encode() in source["android/AndroidManifest.xml"]
          and all(any((s + "\0").encode(enc) in manifest for enc in ("utf-8", "utf-16le"))
                  for s in ("app.togata", version)), "Build versions do not match HEAD")

    runtime = {Path(n).name for m in modules.values() for kind in ("native", "runtime") for n in m.get(kind, {})}
    required = runtime | {"Togata.exe", "Togata.deps.json", "Togata.runtimeconfig.json", "libmpv-2.dll"}
    check(required <= win.keys() and {"Togata.dll", "Togata.Playback.dll", "Togata.Streaming.dll"} <= runtime,
          "Incomplete Windows runtime")
    if head:
        # MSBuild embeds InformationalVersion as a UTF-16 Win32 version
        # resource in both the app host and each managed project assembly.
        for name in ("Togata.exe", *sorted(n for n in runtime if n.startswith("Togata") and n.endswith(".dll"))):
            check(("+" + head + "\0").encode("utf-16le") in win[name].read_bytes(),
                  f"Rebuild {name} from the current Git revision")
    terms = {"licenses/Togata-MIT.txt": "LICENSE"}
    terms.update({n[15:]: n for n in source if n.startswith("native/win-x64/licenses/libmpv/") and n.endswith(".txt")})
    terms.update({n[15:]: n for n in source if n.startswith("native/win-x64/licenses/translation/") and n.endswith(".txt")})
    speech = {n[15:]: n for n in source if n.startswith("native/win-x64/licenses/speech/") and n.endswith(".txt")}
    check(len(speech) == 6 and "Whisper.net/1.9.6" in modules and "NAudio.Wasapi/3.4.0" in modules,
          "Whisper or WASAPI notices or runtime missing")
    terms.update(speech)
    audio = {
        "speech/ggml-small-q5_1.bin": "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb",
        "runtimes/win-x64/ggml-base-whisper.dll": "B98E1F869D020146A5135265133E82CFCF12C651E414349A72B95496CB3A1E78",
        "runtimes/win-x64/ggml-cpu-whisper.dll": "ED7D9DB2D2759BAF364E7727D29B0900786665F7EB2F290DFB4BC85FA2944616",
        "runtimes/win-x64/ggml-whisper.dll": "036C54A30F328AE56E8101D407E505616E4F4EDEB27B908601BD04F8A28D6A99",
        "runtimes/win-x64/whisper.dll": "0058BC8ADAEDFE007AB91BC9900AB62630B5C3B6ED278331EE80E02396A2B388",
        "runtimes/vulkan/win-x64/ggml-base-whisper.dll": "C93203D665CC1DFF6D8A30887780F714DBAD488DFF35E77BB69D7580C6507BC3",
        "runtimes/vulkan/win-x64/ggml-cpu-whisper.dll": "06FC010EA462F92024DC15E60D83566BE7B9349033009D26E0B5764934DF25B6",
        "runtimes/vulkan/win-x64/ggml-vulkan-whisper.dll": "C580E2310B6BD5B5E76B07830ABF2347014CDA6008F6D51EE74CA20119955239",
        "runtimes/vulkan/win-x64/ggml-whisper.dll": "33BA7C112CC450DCC8A10678BC155F8ACC8988938522C43986EF27F20FDAD34E",
        "runtimes/vulkan/win-x64/whisper.dll": "8292F1E4134E2983D341D3D4A5CC666807793BC8E1136EEE0756FFD23AC54006",
    }
    for name, expected_hash in audio.items():
        check(name in win and sha256(win[name]).lower() == expected_hash.lower(), f"Incorrect speech file {name}")
        required.add(name)
    torrent = {f"licenses/torrent/{Path(n).name}": n for n in source if re.fullmatch(r"src/Togata\.Torrent/LICENSE\.[^/]+\.txt", n)}
    check(len(torrent) == 3 and "MonoTorrent/3.0.2" in modules, "Missing MonoTorrent notices or runtime")
    terms.update(torrent)
    terms["licenses/translation/translation-assets.json"] = "tools/translation-assets.json"
    terms["translation/enzh/config.txt"] = "tools/translation-config.txt"
    terms["translation/enzh/speech.txt"] = "tools/speech-translation-config.txt"
    models = json.loads(source["tools/translation-assets.json"])
    check(len(models) == 4 and "BergamotTranslatorSharp/0.7.0" in modules, "Unexpected translation package")
    check(sha256(win["bergamot.dll"]).upper() == "3AF596A8ACD9FA2A73CABC1FCECD552182C0B9E84FB79941DC7B8810FD36A40C",
          "Unexpected native translation library")
    for item in models:
        filename = "translation/enzh/" + item["file"]
        check(win[filename].stat().st_size == item["size"] and sha256(win[filename]).lower() == item["sha256"],
              "Incorrect model bytes")
        required.add(filename)
    for path, key in terms.items():
        same(win[path].read_bytes(), source[key], path)
    digest = sha256(win["libmpv-2.dll"])
    check(("libmpv-2.dll\nSHA-256 " + digest).encode() in source[terms["licenses/libmpv/NOTICE.txt"]]
          and digest.encode() in source["tools/engine-prepare.ps1"], "Unexpected libmpv hash")
    dotnet = {n.lower() for n in win if re.fullmatch(
        r"licenses/Microsoft\.(NETCore|WindowsDesktop)\.App/(LICENSE|THIRD-PARTY-NOTICES)\.txt", n, re.I)}
    check({"licenses/microsoft.netcore.app/license.txt", "licenses/microsoft.netcore.app/third-party-notices.txt",
           "licenses/microsoft.windowsdesktop.app/license.txt"} <= dotnet, "Missing .NET licenses")
    for path in win:
        check(path in required or path in terms or path.lower() in dotnet or path.startswith("content/")
              or path == "使用说明.md" or re.fullmatch(r"(zh-Hans|en)/[\w.]+\.resources\.dll", path),
              f"Unexpected Windows file {path}")
        check(win[path].stat().st_size > 0, "Empty Windows file")
    return win


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def archive(dest, entries, rows=None):
    def read(name):
        return entries[name] if rows else entries[name].read_bytes()

    # Fixed timestamps, stable ordering, and no machine-specific ZIP extra fields.
    with ZipFile(dest, "x") as z:
        for name in sorted(entries):
            item = ZipInfo("Togata/" + name)
            item.create_system = 3
            item.external_attr = (int(rows[name][0], 8) if rows else 0o100644) << 16
            z.writestr(item, read(name), ZIP_DEFLATED, compresslevel=6)
    with ZipFile(dest) as z:
        check(z.namelist() == ["Togata/" + p for p in sorted(entries)], "Incorrect ZIP inventory")
        for name in entries:
            data = z.read("Togata/" + name)
            check(data == read(name), f"ZIP verification failed: {name}")
            if rows:
                oid = rows[name][1]
                blob = f"blob {len(data)}\0".encode() + data
                actual = hashlib.new("sha1" if len(oid) == 40 else "sha256", blob).hexdigest().encode()
                check(actual == oid, f"Git blob mismatch: {name}")


def package(out, replace=False, *, versioned=False):
    plain(out, True)
    targets = (WINDOWS, SOURCE, SUMS)
    for name in targets:
        if os.path.lexists(out / name):
            plain(out / name)
            check(replace, f"{name} already exists. Use --replace to update the release.")
    head = git("rev-parse", "--verify", "HEAD").strip().decode()
    source, rows = snapshot(head)
    win = verify_builds(out, source, versioned=versioned, head=head)
    apk_hash = sha256(out / ANDROID)
    with tempfile.TemporaryDirectory(dir=out, prefix=".togata-package-") as tmp:
        stage = Path(tmp)
        archive(stage / SOURCE, source, rows)
        archive(stage / WINDOWS, win)
        hashes = {WINDOWS: sha256(stage / WINDOWS), SOURCE: sha256(stage / SOURCE), ANDROID: apk_hash}
        (stage / SUMS).write_bytes("".join(f"{h}  {n}\n" for n, h in hashes.items()).encode("ascii"))
        check(git("rev-parse", "HEAD").strip().decode() == head and sha256(out / ANDROID) == apk_hash,
              "HEAD or APK changed during packaging")

        # Keep backups until all three staged files are in place. Never rewrite the APK.
        changed = []
        try:
            for name in targets:
                dest = out / name
                old = stage / (name + ".old")
                if os.path.lexists(dest):
                    plain(dest)
                    check(replace, "Output appeared during packaging")
                    dest.replace(old)
                changed.append((dest, old))
                (stage / name).replace(dest)
        except BaseException:
            for dest, old in reversed(changed):
                if old.exists():
                    old.replace(dest)
                else:
                    dest.unlink(missing_ok=True)
            raise
    print(f"Verified {len(source)} Git blobs at {head}, {len(win)} Windows files and Android assets.")
    print((out / SUMS).read_text("ascii"), end="")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--replace", action="store_true", help="replace existing ZIPs and checksums after verification")
    parser.add_argument("--versioned", action="store_true", help="read outputs/Togata-<version> instead of outputs/Togata")
    args = parser.parse_args()
    try:
        package(ROOT / "outputs", args.replace, versioned=args.versioned)
    except (ValueError, KeyError, OSError, BadZipFile, subprocess.CalledProcessError) as exc:
        raise SystemExit(f"Packaging stopped: {exc}")
