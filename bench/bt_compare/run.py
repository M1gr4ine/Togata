"""Build and measure the real shared BT core, without touching its source tree."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
WORK = ROOT / "_work/bt-boost/loop"
SCENARIOS = ("stable", "slow", "stalled", "high_bdp")
TEST = "tests::bt_compare::cold_playback"
METRICS = (
    "ready_ms", "first_ms", "frame_ms", "sequential_mib_s", "seek_ms",
    "seek_frame_ms", "after_seek_mib_s", "effective_mib_s", "peer_bytes",
    "total_ms", "peer_sequential_mib_s", "peer_after_seek_mib_s",
)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fixture(directory, ffmpeg):
    # 376 whole BT pieces and an exact number of MPEG transport packets.
    size, piece = 94 << 20, 256 << 10
    movie = directory / "movie.ts"
    subprocess.run([
        ffmpeg, "-nostdin", "-v", "error", "-f", "lavfi", "-i",
        "testsrc2=size=320x180:rate=24", "-t", "101", "-an", "-c:v",
        "mpeg2video", "-threads", "1", "-flags", "+bitexact", "-g", "4",
        "-bf", "0", "-q:v", "3", "-muxrate", "8000000", "-f", "mpegts", movie,
    ], check=True)
    if movie.stat().st_size < size:
        raise RuntimeError("FFmpeg produced too little data")
    with movie.open("r+b") as f:
        f.truncate(size)
        hashes = b"".join(hashlib.sha1(block).digest() for block in iter(lambda: f.read(piece), b""))
    info = (f"d6:lengthi{size}e4:name8:movie.ts12:piece lengthi{piece}e6:pieces{len(hashes)}:".encode()
            + hashes + b"e")
    movie.with_suffix(".torrent").write_bytes(b"d4:info" + info + b"e")
    return movie


def build(source, directory):
    # Fresh paths and mtimes prevent Cargo from accidentally reusing the
    # previous side's local librqbit even if a checkout preserves old times.
    stage = directory / "stream"
    for name in ("src", "core/src", "vendor"):
        shutil.copytree(source / name, stage / name, copy_function=shutil.copy,
                        ignore=shutil.ignore_patterns(".git", "target"))
    for name in ("Cargo.toml", "Cargo.lock", "core/Cargo.toml", "core/Cargo.lock",
                 "build.rs", "core/build.rs"):
        if (source / name).is_file():
            shutil.copy(source / name, stage / name)
    tree = hashlib.sha256()
    for file in sorted(p for p in stage.rglob("*") if p.is_file()):
        tree.update(file.relative_to(stage).as_posix().encode() + b"\0" + bytes.fromhex(digest(file)))
    src = stage / "core/src"
    lib = src / "lib.rs"
    text = lib.read_text(encoding="utf-8")
    marker = "let initial_peers = peer.into_iter().collect::<Vec<_>>();"
    if text.count(marker) != 1 or "disable_dht: peer.is_some()" not in text:
        raise RuntimeError("Review loopback injection and DHT controls before benchmarking this revision")
    lib.write_text(text.replace(marker, marker + """
        #[cfg(test)]
        let initial_peers = tests::bt_compare::with_backup(initial_peers);"""), encoding="utf-8")
    with (src / "tests.rs").open("a", encoding="utf-8") as tests:
        tests.write("\npub(crate) mod bt_compare;\n")
    shutil.copy(HERE / "bt_compare.rs", src / "tests/bt_compare.rs")
    result = subprocess.run([
        "cargo", "test", "--offline", "--release", "--locked", "--lib", "-j", "3",
        "--manifest-path", stage / "core/Cargo.toml", "--target-dir", WORK / "target",
        "--no-run", "--message-format=json-render-diagnostics",
    ], check=True, stdout=subprocess.PIPE, encoding="utf-8")
    binary, = [obj["executable"] for obj in map(json.loads, result.stdout.splitlines())
               if obj.get("executable") and obj["target"]["name"] == "togata_core"]
    # Keep the precise executable for paired reruns even when Cargo relinks.
    return Path(shutil.copy(binary, directory)), tree.hexdigest()


def attempt(executable, scenario, round_no):
    record = dict(scenario=scenario, round=round_no, success=False)
    try:
        proc = subprocess.run(
            [executable, "--exact", TEST, "--nocapture", "--test-threads=1"],
            capture_output=True, timeout=50, encoding="utf-8", errors="replace",
            env={**os.environ, "BT_SCENARIO": scenario},
        )
    except subprocess.TimeoutExpired:
        record["error"] = "process_timeout"
        return record
    if proc.returncode or "BT_ROW " not in proc.stdout:
        # Never persist arbitrary native diagnostics, stream tokens or endpoints.
        record["error"] = next((msg for msg in (
            "transfer timed out", "test peer stopped prematurely", "open failed",
            "seek target already requested", "misdirected media bytes",
        ) if msg in proc.stderr), "test_failed")
        return record
    data = json.loads(proc.stdout.partition("BT_ROW ")[2].splitlines()[0])
    if data["scenario"] != scenario or data["read_bytes"] != 14 << 20:
        raise RuntimeError("unexpected measurement")
    record.update(data, success=True)
    return record


def summarize(rows):
    summary = {}
    for scenario in SCENARIOS:
        group = [r for r in rows if r["scenario"] == scenario]
        passed = [r for r in group if r["success"]]
        entry = dict(attempts=len(group), successes=len(passed))
        if passed:
            entry.update({key: statistics.median(r[key] for r in passed) for key in METRICS})
        summary[scenario] = entry
    return summary

def measure(args):
    WORK.mkdir(exist_ok=True, parents=True)
    directory = Path(tempfile.mkdtemp(prefix=args.side + "-", dir=WORK))
    print(f"Run directory {directory}", flush=True)
    for key in ("TEMP", "TMP", "TMPDIR"):
        os.environ[key] = str(directory)
    ffmpeg = os.environ.get("TOGATA_TEST_FFMPEG") or shutil.which("ffmpeg")
    if not ffmpeg:
        raise RuntimeError("Set TOGATA_TEST_FFMPEG")
    os.environ["TOGATA_TEST_FFMPEG"] = ffmpeg
    source = args.source.resolve() if args.source else (
        ROOT / "_work/bt-boost/before/stream" if args.side == "A" else ROOT / "stream")
    executable, tree = build(source, directory)
    movie = fixture(directory, ffmpeg)
    os.environ["BT_FIXTURE"] = str(movie)
    identity = {
        "sample": digest(movie), "torrent": digest(movie.with_suffix(".torrent")),
        "ffmpeg": digest(Path(ffmpeg)), "test": digest(HERE / "bt_compare.rs"),
        "runner": digest(Path(__file__)),
        "rustc": subprocess.check_output(["rustc", "--version"], text=True).strip(),
    }
    report = dict(side=args.side, source_sha256=tree, binary_sha256=digest(executable),
                  controls=identity, rounds=args.rounds, rows=[])
    dest = directory / "report.json"
    runs = [(executable, report, dest)]
    if args.paired:
        if args.side != "B":
            raise ValueError("Use --paired with --side B")
        # Rebuild A from the immutable snapshot and alternate A/B order so
        # load drift during a long build is not mistaken for a speedup.
        old_dir = directory / "baseline"
        old_dir.mkdir()
        old_exe, old_tree = build(ROOT / "_work/bt-boost/before/stream", old_dir)
        old = dict(report, side="A", rows=[], source_sha256=old_tree,
                   binary_sha256=digest(old_exe))
        runs.insert(0, (old_exe, old, old_dir / "report.json"))
    for i in range(args.rounds):
        offset = i % len(SCENARIOS)
        for k, scenario in enumerate(SCENARIOS[offset:] + SCENARIOS[:offset]):
            scenario_index = (offset + k) % len(SCENARIOS)
            for exe, data, path in (runs if (i + scenario_index) % 2 == 0 else runs[::-1]):
                row = attempt(exe, scenario, i + 1)
                data["rows"].append(row)
                data["summary"] = summarize(data["rows"])
                path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
                print(data["side"], json.dumps(row), flush=True)
                time.sleep(0.25)
    paths = [path for _, _, path in runs]
    print(*paths, sep="\n")
    if args.paired:
        compare(paths)
    return any(not r["success"] for _, data, _ in runs for r in data["rows"])


def compare(paths):
    a, b = [json.loads(p.read_text(encoding="utf-8")) for p in paths]
    if (a["side"], b["side"]) != ("A", "B") or a["controls"] != b["controls"]:
        raise ValueError("Need A and B with identical fixture, harness, compiler and FFmpeg")
    if a["rounds"] != b["rounds"] or any(
        len(r["rows"]) != len(SCENARIOS) * r["rounds"] for r in (a, b)
    ):
        raise ValueError("Incomplete or unbalanced runs")
    for scenario in SCENARIOS:
        old, new = (summarize(r["rows"])[scenario] for r in (a, b))
        print(f"{scenario}  A {old['successes']}/{old['attempts']}  B {new['successes']}/{new['attempts']}")
        if min(old["successes"], new["successes"]) < a["rounds"]:
            print("  Incomplete success, see individual rows")
            continue
        for key in METRICS:
            delta = f"{(new[key] / old[key] - 1) * 100:+.2f}%" if old[key] else "n/a (zero baseline)"
            print(f"  {key:22} {old[key]:12.3f} -> {new[key]:12.3f}   {delta}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--side", choices=["A", "B"])
    action.add_argument("--compare", nargs=2, type=Path, metavar=("A_JSON", "B_JSON"))
    parser.add_argument("--paired", action="store_true", help="Rebuild A too and alternate both with --side B")
    parser.add_argument("--source", type=Path, help="Path to an offline stream source snapshot")
    parser.add_argument("--rounds", type=int, choices=range(1, 31), default=5, metavar="1..30")
    options = parser.parse_args()
    sys.exit(compare(options.compare) if options.compare else measure(options))
