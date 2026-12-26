"""Collect license notices for a locked native media dependency graph."""
from __future__ import annotations

from hashlib import sha256
import json
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import urlsplit

repo = Path(__file__).resolve().parents[1]
core = len(sys.argv) > 3 and sys.argv[3] == "core"
manifest = repo / ("stream/core" if core else "stream") / "Cargo.toml"
output = Path(sys.argv[1])
target = sys.argv[2] if len(sys.argv) > 2 else "x86_64-pc-windows-msvc"
if "-apple-ios" in target:
    platform = "iOS"
elif target.endswith("-apple-darwin"):
    platform = "macOS"
elif target.endswith("-linux-android"):
    platform = "Android"
else:
    platform = "Windows"
# A universal Android build ships both native dependency graphs.
targets = ["aarch64-linux-android", "x86_64-linux-android"] if platform == "Android" else [target]
packages = {}
vendored = (repo / "stream/vendor").resolve()
for triple in targets:
    command = [
        "cargo", "metadata", "--offline", "--locked",
        "--filter-platform", triple, "--format-version", "1",
        "--manifest-path", str(manifest),
    ]
    data = json.loads(subprocess.check_output(command, cwd=repo))
    nodes = {n["id"]: n for n in data["resolve"]["nodes"]}
    reachable = set()
    pending = [data["resolve"]["root"]]
    while pending:
        current = pending.pop()
        if current in reachable:
            continue
        reachable.add(current)
        for dep in nodes[current]["deps"]:
            if any(kind["kind"] != "dev" for kind in dep["dep_kinds"]):
                pending.append(dep["pkg"])
    packages.update({
        p["id"]: p for p in data["packages"]
        if p["id"] in reachable
        and (p["source"] or Path(p["manifest_path"]).resolve().is_relative_to(vendored))
    })

license_name = re.compile(
    r"^(?:licen[cs]e|unlicense|copying|copyright|notices?)(?:[._-][\w-]+)*$", re.IGNORECASE
)
local_path = re.compile(r"[A-Za-z]:[\\/](?:Users|Documents and Settings)[\\/]", re.IGNORECASE)
licenses = repo / "stream/licenses"
supplements = {}
if core:
    groups = json.loads((licenses / "sources.json").read_text(encoding="utf-8"))
    supplements = {
        crate: (revision, group)
        for group in groups
        for crate, revision in group["releases"].items()
    }
out = [
    f"Togata {platform} {'core' if core else 'stream'} - third-party notices",
    "Source: Cargo.lock and Cargo.toml metadata from the local crates.io cache and stream/vendor.",
    f"Target: {', '.join(targets)}, default features, normal and build dependencies.",
    "Generated from Cargo metadata --offline --locked --filter-platform.",
    "The license expressions below describe the packages; individual source files",
    "may carry additional notices included in the upstream license texts.",
    "",
]
warnings = []
total_files = 0
for package in sorted(packages.values(), key=lambda p: (p["name"], p["version"])):
    name = package["name"]
    version = package["version"]
    if name == "rustls-platform-verifier-android":
        media = json.loads((repo / "android/media.lock.json").read_text(encoding="utf-8"))
        if f"rustls-platform-verifier-{version}.aar" not in media:
            warnings.append(f"Android media.lock.json must include the verifier AAR for {version}")
    root = Path(package["manifest_path"]).parent.resolve()
    matches = set()
    for path in root.rglob("*"):
        if path.is_file() and license_name.fullmatch(path.name):
            real = path.resolve()
            if not real.is_relative_to(root):
                warnings.append(f"{name} {version}: license path leaves package")
                continue
            matches.add(real)
    if package.get("license_file"):
        declared = Path(package["license_file"]).resolve()
        if not declared.is_relative_to(root):
            warnings.append(f"{name} {version}: declared license path leaves package")
        elif not declared.is_file():
            warnings.append(f"{name} {version}: declared license file missing")
        else:
            matches.add(declared)
    if not package.get("license"):
        warnings.append(f"{name} {version}: license expression missing")
    notices = [
        (path, path.relative_to(root).as_posix(), None, None)
        for path in sorted(matches, key=lambda p: p.relative_to(root).as_posix().lower())
    ]
    # Older crates can publish without the license in their upstream workspace root.
    if not notices and (supplement := supplements.get(f"{name} {version}")):
        revision, group = supplement
        vcs = root / ".cargo_vcs_info.json"
        if not vcs.is_file() or json.loads(vcs.read_text(encoding="utf-8"))["git"]["sha1"] != revision:
            warnings.append(f"{name} {version}: upstream notice revision does not match crate")
        elif package["license"] != group["license"]:
            warnings.append(f"{name} {version}: upstream notice license does not match crate")
        else:
            for file in group["files"]:
                path = (licenses / file["name"]).resolve()
                if not path.is_relative_to(licenses.resolve()):
                    warnings.append(f"{name} {version}: upstream notice path leaves licenses directory")
                    continue
                notices.append((path, f"upstream/{file['name']}", file["url"].format(revision=revision), file["sha256"]))
    if not notices:
        warnings.append(f"{name} {version}: no license or notice text found")
    if not package["source"]:
        changes = (root / "TOGATA.md").resolve()
        if changes.is_relative_to(root) and changes.is_file():
            notices.append((changes, "TOGATA.md", None, None))
        else:
            warnings.append(f"{name} {version}: vendored changes notice missing")
    out += [
        "=" * 78,
        f"{name} {version}",
        f"Package: https://crates.io/crates/{name}/{version}",
        f"Declared license: {package.get('license') or '(not specified)'}",
    ]
    repository = package.get("repository")
    if repository:
        parsed = urlsplit(repository)
        if parsed.scheme == "https" and parsed.hostname and not parsed.username and not parsed.password and "\n" not in repository:
            out.append(f"Repository: {repository}")
    out.append("")
    for path, relative, source, digest in notices:
        try:
            text = path.read_text(encoding="utf-8-sig")
        except (UnicodeError, OSError):
            warnings.append(f"{name} {version}: unreadable notice {relative}")
            continue
        if local_path.search(text) or str(repo).lower() in text.lower():
            warnings.append(f"{name} {version}: notice contains local path, omitted {relative}")
            continue
        if digest is not None and sha256(text.encode("utf-8")).hexdigest() != digest:
            warnings.append(f"{name} {version}: upstream notice SHA-256 mismatch {relative}")
            continue
        out.append(f"--- {relative} ---")
        if source is not None:
            out.append(f"Upstream: {source}")
        out.extend([text.rstrip(), ""])
        total_files += 1

output.write_bytes(("\n".join(out) + "\n").encode("utf-8"))
print(f"Packages: {len(packages)}")
print(f"Notice files included: {total_files}")
print(f"Output bytes: {output.stat().st_size}")
print(f"Warnings: {len(warnings)}")
for warning in warnings:
    print(warning)
if warnings:
    sys.exit(2)
