"""Collect license notices for the locked Windows stream dependency graph."""
from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import urlsplit

repo = Path(__file__).resolve().parents[2]
manifest = repo / "next" / "stream" / "Cargo.toml"
output = Path(sys.argv[1])
command = [
    "cargo", "metadata", "--offline", "--locked",
    "--filter-platform", "x86_64-pc-windows-msvc", "--format-version", "1",
    "--manifest-path", str(manifest),
]
data = json.loads(subprocess.check_output(command, cwd=repo))
packages = {p["id"]: p for p in data["packages"]}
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

license_name = re.compile(
    r"^(?:licen[cs]e|unlicense|copying|copyright|notices?)(?:[._-][\w-]+)*$", re.IGNORECASE
)
local_path = re.compile(r"[A-Za-z]:[\\/](?:Users|Documents and Settings)[\\/]", re.IGNORECASE)
out = [
    "Togata Windows stream - third-party notices",
    "Source: Cargo.lock and Cargo.toml metadata from the local crates.io cache.",
    "Target: x86_64-pc-windows-msvc, default features, normal and build dependencies.",
    "Generated from Cargo metadata --offline --locked --filter-platform.",
    "The license expressions below describe the packages; individual source files",
    "may carry additional notices included in the upstream license texts.",
    "",
]
warnings = []
total_files = 0
for package in sorted((packages[k] for k in reachable if packages[k]["source"]), key=lambda p: (p["name"], p["version"])):
    name = package["name"]
    version = package["version"]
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
    if not matches:
        warnings.append(f"{name} {version}: no license or notice text found")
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
    for path in sorted(matches, key=lambda p: p.relative_to(root).as_posix().lower()):
        relative = path.relative_to(root).as_posix()
        try:
            text = path.read_text(encoding="utf-8-sig")
        except (UnicodeError, OSError):
            warnings.append(f"{name} {version}: unreadable notice {relative}")
            continue
        if local_path.search(text) or str(repo).lower() in text.lower():
            warnings.append(f"{name} {version}: notice contains local path, omitted {relative}")
            continue
        out.extend([f"--- {relative} ---", text.rstrip(), ""])
        total_files += 1

output.write_bytes(("\n".join(out) + "\n").encode("utf-8"))
print(f"Packages: {len(reachable) - 1}")
print(f"Notice files included: {total_files}")
print(f"Output bytes: {output.stat().st_size}")
print(f"Warnings: {len(warnings)}")
for warning in warnings:
    print(warning)
if warnings:
    sys.exit(2)
