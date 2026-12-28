"""Check the release version, or advance all platforms with --set X.Y.Z[-beta.N]."""
import argparse
from pathlib import Path
import re


root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--set", metavar="VERSION", dest="target")
parser.add_argument("--after-build", type=int, default=0, help="highest build issued on another branch")
args = parser.parse_args()
if args.after_build and not args.target:
    parser.error("--after-build requires --set")


def order(name):
    match = re.fullmatch(r"(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(?:-beta\.([1-9][0-9]{0,8}))?", name)
    if not match:
        parser.error("Expected X.Y.Z or X.Y.Z-beta.N with a positive beta number")
    major, minor, patch, beta = match.groups()
    return int(major), int(minor), int(patch), beta is None, int(beta or 0)


def read_field(path, pattern):
    values = re.findall(pattern, (root / path).read_text(encoding="utf-8"), re.M)
    if len(values) != 1:
        parser.error(f"Expected a single version field in {path}: {pattern}")
    return values[0]


name, build = read_field("pubspec.yaml", r"^version: ([^+\s]+)\+([0-9]+)$")
current = order(name)
code = int(read_field("android/build.gradle", r"^ +versionCode ([0-9]+)$"))
if args.target:
    if order(args.target) <= current:
        parser.error(f"Next version must be newer than {name}")
    name = args.target
    build = str(max(int(build), code, args.after_build) + 1)

base = name.split("-")[0]
numbers = base.replace(".", ",") + "," + build
if any(int(component) > 65535 for component in numbers.split(",")):
    parser.error("Windows version resource components must fit in 16 bits")

fields = {
    "pubspec.yaml": [(r"^version: .+$", f"version: {name}+{build}")],
    "lib/update.dart": [(r"^const desktopVersion = .+;$", f"const desktopVersion = '{name}';")],
    "android/build.gradle": [
        (r"^ +versionCode .+$", f"        versionCode {build}"),
        (r"^ +versionName .+$", f"        versionName '{name}'"),
    ],
    "windows/app.rc": [
        (rf"^ {key} .+$", f" {key} {numbers}") for key in ("FILEVERSION", "PRODUCTVERSION")
    ] + [
        (rf'^ +VALUE "{key}", .+$', f'    VALUE "{key}", "{name}\\0"') for key in ("FileVersion", "ProductVersion")
    ],
}
pending = {}
for path, replacements in fields.items():
    file = root / path
    original = file.read_text(encoding="utf-8")
    text = original
    for pattern, value in replacements:
        text, count = re.subn(pattern, lambda _: value, text, flags=re.M)
        if count != 1:
            parser.error(f"Expected a single version field in {path}: {pattern}")
    if text != original:
        pending[file] = text

if pending and not args.target:
    parser.error("Version differs from pubspec.yaml in " + ", ".join(file.name for file in pending))
for file, text in pending.items():
    file.write_bytes(text.encode("utf-8"))
print(f"{name}+{build}")
