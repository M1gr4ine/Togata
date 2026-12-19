"""Fetch the pinned, unmodified en → zh files used by the Windows subtitle worker."""
import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import tempfile
from urllib.request import Request, urlopen


ROOT = Path(__file__).resolve().parents[1]
BASE = "https://storage.googleapis.com/moz-fx-translations-data--303e-prod-translations-data/models/en-zh/"
OUT = ROOT / ".tools" / "translation" / "enzh"


def matches(path, info):
    if path.is_symlink() or not path.is_file() or path.stat().st_size != info["size"]:
        return False
    digest = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest() == info["sha256"]


def prepare(item, offline):
    name = item["file"]
    if (Path(name).name != name or not name.endswith((".bin", ".spm"))
            or not 0 < item["size"] < 64 * 1024 * 1024
            or not item["url"].startswith(BASE) or not item["url"].endswith("/" + name + ".gz")):
        raise ValueError("Unexpected translation asset")
    file = OUT / name
    if matches(file, item):
        return
    if offline:
        raise RuntimeError("Missing or invalid " + name + ". Run python -B tools/translation-prepare.py")
    print("Preparing", name, flush=True)
    req = Request(item["url"], headers={"Accept-Encoding": "identity", "User-Agent": "Togata/1.4"})
    tmp = None
    try:
        with tempfile.NamedTemporaryFile(dir=OUT, delete=False) as dest:
            tmp = Path(dest.name)
            with urlopen(req, timeout=60) as response:
                if response.status != 200 or not response.url.startswith(BASE):
                    raise ValueError("Unexpected asset redirect")
                with gzip.GzipFile(fileobj=response) as gz:
                    remaining = item["size"]
                    while data := gz.read(min(1024 * 1024, remaining + 1)):
                        remaining -= len(data)
                        if remaining < 0:
                            raise ValueError("File larger than asset manifest")
                        dest.write(data)
        if not matches(tmp, item):
            raise ValueError("Wrong model checksum: " + name)
        os.replace(tmp, file)
    finally:
        if tmp is not None:
            tmp.unlink(missing_ok=True)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--offline", action="store_true")
    args = cli.parse_args()
    items = json.loads((ROOT / "tools/translation-assets.json").read_text(encoding="utf-8"))
    if len(items) != 4 or len({item["file"] for item in items}) != 4:
        raise ValueError("Translation asset manifest must have four entries")
    OUT.mkdir(parents=True, exist_ok=True)
    for entry in items:
        prepare(entry, args.offline)
    print("Verified four local English to Chinese model files")
