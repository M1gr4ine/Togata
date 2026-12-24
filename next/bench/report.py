"""Validate the two Windows runs before reporting medians; standard library only."""

import argparse
import csv
import json
import math
import re
import statistics
from collections import defaultdict
from pathlib import Path

SIDES = ("old", "new")
SCENES = {"home": "片库", "h264": "1080p H.264", "hevc": "4K HEVC 10-bit"}
METRICS = {
    "visibleMs": ("窗口出现", "ms"),
    "paintMs": ("首屏 / 视频出画", "ms"),
    "cpuAtPaintMs": ("出画前 CPU", "ms"),
    "cpuAfterMs": ("出画后 4 秒 CPU", "ms"),
    "workingMiB": ("工作集", "MiB"),
    "privateMiB": ("私有提交", "MiB"),
    "closeMs": ("关闭", "ms"),
}
SEEK = {
    "4k-paused": "本机 4K · 暂停时跳转",
    "4k-burst": "本机 4K · 连拖",
    "4k-playing": "本机 4K · 播放中跳转",
    "long-gop-paused": "长 GOP · 暂停时跳转",
    "long-gop-burst": "长 GOP · 连拖",
    "long-gop-playing": "长 GOP · 播放中跳转",
    "mp4-jump": "MP4 · 远跳",
    "mp4-burst": "MP4 · 连拖",
    "mp4-warm": "MP4 · 回拖 125 ms",
    "hls-jump": "HLS · 远跳",
    "hls-burst": "HLS · 连拖",
    "hls-warm": "HLS · 同一分片内快进",
}
CONTROL = {
    "jump": "远跳到 25.375 秒",
    "burst": "连拖至 11.25 秒",
    "near": "从 11.25 回拖到 11.125 秒",
    "head-0": "立即点开 · 首 4 MiB",
    "head-200": "悬停 200 ms · 首 4 MiB",
    "head-600": "悬停 600 ms · 首 4 MiB",
    "head-2300": "悬停 2300 ms · 首 4 MiB",
    "read-16m": "片头之后连续读 16 MiB",
}
CATALOG = {
    "search": "精选搜索「电影」",
    "card state": "收藏与进度",
    "watchlist draw": "120 分钟内抽片",
    "BT routes (32 films)": "32 部匹配 BT",
    "BT gallery": "BT 全库列表取用",
    "BT search": "BT 搜索「沙丘」",
}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def read(path):
    return json.loads(path.read_text("utf-8-sig"))


def p95(values):
    return sorted(values)[math.ceil(0.95 * len(values)) - 1]


def checked_rows(rows, keys, count):
    """Reject extra/missing/duplicate warmups and samples, even if counts match."""
    seen = set()
    for entry in rows:
        i = entry["round"]
        item = keys(entry)
        require(isinstance(i, int) and 0 <= i <= count, f"Bad round: {entry}")
        require((item, i) not in seen, f"Duplicate: {item} #{i}")
        seen.add((item, i))
        if i:
            yield entry
    for item, _ in seen:
        require((item, 0) in seen, f"Missing warmup: {item}")


def summarize(path, *, include_windows=True):
    control = read(path / "control.json")
    n = control["rounds"]
    require(n >= 2 and n % 2 == 0, "Expected an even round count")
    pairs = defaultdict(lambda: {s: [] for s in SIDES})
    worst = defaultdict(float)
    hits = defaultdict(int)
    requests = defaultdict(int)
    for row in checked_rows(control["rows"], lambda r: (r["rust"], r["name"]), n):
        side = "new" if row["rust"] else "old"
        key = row["name"]
        require(key in CONTROL, f"Unknown control row: {key}")
        pairs["control", key][side].append(row["ms"])
        requests[key, side] += row["requests"]
        if key.startswith("head-"):
            hits[key, side] += row["hit"]
        if "target" in row:
            delta = abs(row["actual"] - row["target"]) * 1000
            require(delta <= 75 and row["decoder"] == "d3d11va-copy", f"Control: {row}")
            worst["control", side] = max(worst["control", side], delta)

    scenes = SCENES if include_windows else {}
    lines = (path / "window.jsonl").read_text("utf-8-sig").splitlines() if include_windows else []
    playback = defaultdict(list)
    dimensions = {}
    windows = (json.loads(line) for line in lines)
    for row in checked_rows(windows, lambda r: (r["side"], r["scene"]), n):
        scene = row["scene"]
        require(scene in SCENES and row["paintMs"] > 0 and row["frames"] > 0, f"Window: {row}")
        display = (row["width"], row["height"], row["dpi"])
        require(min(display) > 0 and dimensions.setdefault((scene, row["round"]), display) == display,
                f"Different window size or DPI in the same pair: {row}")
        require(row["elapsedMs"] >= row["paintMs"] + 3950, f"Short run: {row}")
        if scene != "home":
            require(math.isfinite(row["position"]) and row["position"] >= 0 and row["dropped"] >= 0, f"Playback: {row}")
            pairs[scene, "maxFrameGapMs"][row["side"]].append(row["maxFrameGapMs"])
            playback[scene, row["side"]].append((row["position"], row["dropped"]))
        row["cpuAfterMs"] = row["cpuMs"] - row["cpuAtPaintMs"]
        for metric in METRICS:
            pairs[scene, metric][row["side"]].append(row[metric])

    formats = {}
    counts = {}
    for run in ("seek", "stall"):
        expected = {name: n // 2 for name in SEEK if run == "seek" or name.startswith(("mp4-", "hls-"))}
        for block in (1, 2):
            for side in SIDES:
                data = read(path / f"{run}-{side}-{block}.json")
                require(not data["errors"] and data["rounds"] == n // 2, f"Incomplete: {run} {side} {block}")
                require(data.get("stallOld", data.get("StallOld")) == (run == "stall"), f"Mode: {run}")
                counts[run, side] = counts.get((run, side), 0) + len(data["rows"])
                occurrences = defaultdict(int)
                for row in data["rows"]:
                    name = row["Name"]
                    delta = abs(row["Actual"] - row["Target"]) * 1000
                    require(name in SEEK and delta <= 75 and row["Hardware"] == "d3d11va-copy", f"Seek: {row}")
                    require(row["Paused"] == (not name.endswith("-playing")), f"Pause: {row}")
                    signature = tuple(row[k] for k in ("Target", "Width", "Height", "Codec"))
                    # Local clips alternate between two target positions on successive rounds.
                    occurrences[name] += 1
                    key = name, occurrences[name]
                    require(signature == formats.setdefault(key, signature), f"Divergent input: {row}")
                    worst[run, side] = max(worst[run, side], delta)
                    pairs[run, name][side].append(row["ReleaseMs"])
                require(occurrences == expected, f"Incomplete block: {run} {side} {block}")

    identity = None
    results = {}
    for i in range(1, n + 1):
        snapshot = read(path / f"catalog-new-{i}.json")
        digest = snapshot["digest"]
        signature = tuple(snapshot[k] for k in ("featured", "progress", "bt", "matches", "digest"))
        if identity is None:
            identity = signature
        require(signature == identity, "Content changed across runs")
        old = (path / f"catalog-old-{i}.txt").read_text("utf-8-sig")
        require(f"catalog={signature[0]} progress={signature[1]} bt={signature[2]} " in old, f"Old input {i}")
        require(f"BT full catalogue: matches={signature[3]} SHA256={digest}" in old, f"Digest {i}")
        for item in snapshot["rows"]:
            name = item["name"]
            count = item["results"]
            require(count == results.setdefault(name, count) and name in CATALOG, f"Count: {name}")
            match = re.search(rf"^{re.escape(name)} results={count} rounds=21 median=([0-9.]+)ms", old, re.M)
            require(match and len(item["ms"]) == 21, f"Catalog: {name} #{i}")
            require(statistics.median(item["ms"]) == item["median"], f"Median: {name} #{i}")
            pairs["catalog", name]["old"].append(float(match.group(1)))
            pairs["catalog", name]["new"].append(item["median"])

    output = [f"# Togata · Windows x64 实验 {path.name}", "",
        f"旧版 2.0.0 对比新版 Next，Release / AOT。每项每侧 {n} 次，表中为中位数、P95。"
        "耗时、CPU 时间和内存越小越好。变化 = (新版 − 旧版) ÷ 旧版；负数表示下降。", ""]
    if include_windows:
        output.extend(["## Windows 真实窗口", "",
            "新建隔离资料，关闭联网片源、预热和在线封面。交替启动两个版本，丢弃第 0 轮；不是清空系统缓存的冷启动。"
            "从创建进程到 Windows Graphics Capture 实测海报区出现纹理，或合成色块视频出画。"
            "窗口出现不算出画。CPU 是主进程所有线程的累计时间，4 秒后读内存，不含子进程、GPU 显存和采集器。", "",
            "检测出画后只读时间戳，停止回读像素。窗口帧间隔来自桌面合成，包含控件刷新和采集调度，"
            "不是视频帧率。4 秒观测结束时进度不足 3.5 秒记为落后，照常计入样本。", ""])
    else:
        output.extend(["**不含窗口测试。** 本报告只汇总缓存、定位和片库，不评估启动、整机内存或播放流畅度。", ""])
    mismatch = path / "display-mismatch.jsonl"
    if include_windows and mismatch.is_file():
        excluded = [json.loads(line) for line in mismatch.read_text("utf-8-sig").splitlines()]
        require(len(excluded) % 2 == 0, "Incomplete unmatched pair")
        for left, right in zip(excluded[::2], excluded[1::2]):
            require(any(left[k] != right[k] for k in ("width", "height", "dpi")), "Excluded matching pair")
        output.extend([f"{len(excluded)//2} 对窗口落在不同尺寸或缩放的屏幕上，已保留在 display-mismatch.jsonl，"
                       "按相同顺序重新配对。", ""])
    csv_rows = []

    def table(group, tasks, unit="ms", places=2):
        output.extend(["| 场景 | 单位 | 旧版 P50 | 新版 P50 | 变化 | 旧版 P95 | 新版 P95 |",
                       "|---|---|---:|---:|---:|---:|---:|"])
        for key, description in tasks.items():
            label, measure = description if isinstance(description, tuple) else (description, unit)
            values = pairs.pop((group, key), None)
            require(values is not None, f"Missing: {group} {key}")
            for side, samples in values.items():
                require(len(samples) == n, f"{group} {key} {side}: {len(samples)}/{n}")
                require(all(math.isfinite(v) and v >= 0 for v in samples), f"Bad value: {key} {side}")
            old, new = (statistics.median(values[s]) for s in SIDES)
            slow_old, slow_new = (p95(values[s]) for s in SIDES)
            change = (new / old - 1) * 100 if old else None
            delta = "—" if change is None or key == "BT gallery" else f"{change:+.1f}%"
            output.append(f"| {label} | {measure} | {old:.{places}f} | {new:.{places}f} | {delta} "
                          f"| {slow_old:.{places}f} | {slow_new:.{places}f} |")
            csv_rows.append([group, key, measure, n, old, new, change, slow_old, slow_new])
        output.append("")

    for scene, label in scenes.items():
        output.extend([f"### {label}", ""])
        geometry = defaultdict(int)
        for i in range(1, n + 1):
            geometry[dimensions[scene, i]] += 1
        sizes = [f"{w}×{h}，{dpi} DPI，{count} 对" for (w, h, dpi), count in geometry.items()]
        output.extend(["每对窗口分辨率与缩放一致：" + "；".join(sizes) + "。", ""])
        metrics = dict(METRICS)
        if scene != "home":
            metrics["maxFrameGapMs"] = ("单轮最长窗口帧间隔", "ms")
        table(scene, metrics)
        if scene != "home":
            for side, title in zip(SIDES, ("旧版", "新版")):
                positions, drops = zip(*playback[scene, side])
                behind = sum(p < 3.5 for p in positions)
                output.append(f"- {title} D3D11VA：退出时播放到 {min(positions):.2f}–{max(positions):.2f} 秒，"
                              f"进度落后 {behind}/{n} 轮，"
                              f"{n} 轮合计丢 {sum(drops)} 帧（单轮 P95 {p95(drops)}，最多 {max(drops)}）。")
            output.append("")

    output.extend(["## 只更换 MP4 缓存", "",
        "两侧使用相同的旧版 C# 播放器、同一份 libmpv、同一台本地 HTTP Range 服务器与相同视频。"
        "只在原 ProgressiveCache 和独立 Rust 进程之间切换。首响应延迟 135 ms，之后每 256 KiB 额外等待 8 ms。"
        "片头从点击开始计时，不计悬停；片头和后续 16 MiB 都逐字节核对。", ""])
    table("control", CONTROL)
    output.extend(["| 读片头前悬停 | 旧版缓存接手 | 新版缓存接手 |", "|---|---:|---:|"])
    for key in CONTROL:
        if key.startswith("head-"):
            output.append(f"| {key[5:]} ms | {hits[key, 'old']}/{n} | {hits[key, 'new']}/{n} |")
    output.extend(["", "源站收到的 Range 请求数，含中止的预读。按拖动开始与完成之间的计数差统计：", "",
        "| 场景 | 旧版总次数 | 新版总次数 |", "|---|---:|---:|"])
    for key in ("jump", "burst", "near", "read-16m"):
        output.append(f"| {CONTROL[key]} | {requests[key, 'old']} | {requests[key, 'new']} |")
    output.extend(["", f"实际落点与目标最大偏差：旧版 {worst['control','old']:.2f} ms，新版 {worst['control','new']:.2f} ms。", ""])

    for name, label in [("seek", "普通定位"), ("stall", "旧目标响应被刻意拖慢")]:
        output.extend([f"## {label}", "",
            "相同样片和 libmpv，D3D11VA-copy、无窗口输出。从最后一次松手到解码恢复通知，包含连拖合并。"
            "新旧采用各自的播放调度与延迟模拟器，不能把差异全归给 Rust。两批按旧新、新旧执行。", ""])
        tasks = SEEK if name == "seek" else {k: v for k, v in SEEK.items() if k.startswith(("mp4-", "hls-"))}
        table(name, tasks)
        output.extend([f"每侧 {counts[name, 'old']} 次，最大定位偏差：旧版 {worst[name,'old']:.2f} ms，"
                       f"新版 {worst[name,'new']:.2f} ms，门槛 75 ms。", ""])

    output.extend(["## 片库逻辑", "",
        f"精选 {identity[0]} 部、观看进度 {identity[1]} 条，BT 目录 {identity[2]} 项。"
        f"每部按原顺序选首个 BT 地址，含未匹配占位。两侧命中数均为 {identity[3]}，SHA-256 一致："
        f" `{digest}`。", "",
        "各进程先预热一次，再取 21 次中位数。表格比较这些中位数，不包含画卡片和解码封面。"
        "BT 全库复用已建索引，单次接近计时精度，不报百分比。", ""])
    table("catalog", {key: f"{label}（{results[key]}）" for key, label in CATALOG.items()}, places=4)
    require(not pairs, f"Unexpected results: {list(pairs)}")
    output.extend(["P50 取统计中位数，P95 取第 ⌈0.95 × n⌉ 个有序样本。没有删除慢样本。"
                   "结果仅覆盖本机、这些合成无声视频与本地模拟网络，不代表公网、BT 实际速度或全部设备。", ""])
    with (path / "measurements.csv").open("w", newline="", encoding="utf-8-sig") as file:
        writer = csv.writer(file)
        writer.writerow(["suite", "metric", "unit", "n", "old_p50", "new_p50", "change_percent", "old_p95", "new_p95"])
        writer.writerows(csv_rows)
    (path / "summary.md").write_text("\n".join(output), encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("run", type=Path)
    parser.add_argument("--no-window", action="store_true", help="Report only the four non-window suites.")
    args = parser.parse_args()
    summarize(args.run, include_windows=not args.no_window)
