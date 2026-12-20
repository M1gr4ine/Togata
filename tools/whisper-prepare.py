"""Prepare the pinned whisper.cpp multilingual small model in the local build cache."""
import hashlib
import os
from pathlib import Path
import sys
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
REVISION = "5359861c739e955e79d9a303bcbc70fb988958b1"
MODEL = "ggml-small-q5_1.bin"
SIZE = 190085487
DIGEST = "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb"
URL = f"https://huggingface.co/ggerganov/whisper.cpp/resolve/{REVISION}/{MODEL}"


def verified(path):
    if not path.is_file() or path.stat().st_size != SIZE:
        return False
    with path.open("rb") as source:
        digest = hashlib.sha256()
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
        return digest.hexdigest() == DIGEST


def main():
    dest = ROOT / ".tools" / "whisper" / MODEL
    if not verified(dest):
        if "--offline" in sys.argv:
            raise SystemExit("Whisper small model missing or invalid. Run tools/whisper-prepare.py first.")
        dest.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=dest.parent) as temp:
            partial = Path(temp) / MODEL
            with urllib.request.urlopen(URL, timeout=60) as src, partial.open("xb") as output:
                while chunk := src.read(1024 * 1024):
                    if output.tell() + len(chunk) > SIZE:
                        raise ValueError("Unexpected model length")
                    output.write(chunk)
            if not verified(partial):
                raise ValueError("Whisper model SHA-256 mismatch")
            os.replace(partial, dest)
    print("Verified multilingual Whisper small Q5_1", DIGEST)


if __name__ == "__main__":
    main()
