# BT 回环实测

在同一台机器上比较两份 `stream` 源码。测试把合成 V1 种子交给共享核心的 C ABI，使用真实的 librqbit TCP 下载、分片校验、缓存、HTTP Range 和 FFmpeg 软件解码。Windows 上保留 AMSI 检查。这里只测共享核心在本机的表现，公网节点发现、磁力清单、V2、µTP、播放器渲染和手机真机另测。

[2026-12-27 实测记录](RESULTS.md)列出各工况的读片速度、首帧与快进延时、回退和测试版本。

## 复现

使用[构建文档](../../BUILDING.md#windows-构建)中的 x64 开发者环境、已缓存的 Rust 依赖、Python 3.9+ 和带 lavfi、MPEG-2 编解码器的 FFmpeg。先在仓库根目录准备好只读基线 `_work/bt-boost/before/stream`，包括 `core`、`vendor`、`src` 以及两套 Cargo 清单和锁文件。B 默认取当前 `stream`。仅使用已审查其回环测试开关的源码。

```powershell
$env:TOGATA_TEST_FFMPEG = (Resolve-Path '.tools/engine/ffmpeg/ffmpeg.exe').Path
$env:AWS_LC_SYS_PREBUILT_NASM = '1'
python bench/bt_compare/run.py --side A --rounds 5
python bench/bt_compare/run.py --side B --paired --rounds 5
```

- `--paired` 会重新编译基线，并在同一工况下轮换 A 和 B 的先后顺序。每轮也会轮换工况顺序。正式比较优先使用同一次配对测量，减少其他编译任务和系统负载变化带来的误差。
- 可以用 `--side A --source 路径` 或 `--side B --source 路径` 单独指定对应的 `stream`。两份报告已有时，运行 `python bench/bt_compare/run.py --compare A报告路径 B报告路径`。脚本校对样片、种子、FFmpeg、Rust 编译器及测试代码，输出相对 A 的中位数变化。延时下降和速度上升表示改善。某一工况有失败时只列成功次数，保留逐次记录。
- 所有副本、样片、可执行文件和 `report.json` 都在 `_work/bt-boost/loop`。每次运行输出新目录，配对时的 A 报告位于同次目录的 `baseline` 中。报告保留源码、可执行文件和样本摘要，不含播放令牌或节点地址。
- 只在临时副本的 `tests.rs` 注册测试，在 `lib.rs` 的测试分支追加备用回环节点。构建使用 `cargo test --locked --offline --release --lib --no-run -j 3`。运行时使用现有 `peer` 测试开关关闭 DHT 和补充发现，本地种子无 Tracker，节点不通告扩展。TCP 监听只绑定 IPv4 回环，播放器请求也校验回环地址。整个测试不配置系统网络。

## 工况与计时

FFmpeg 用 `testsrc2` 生成 94 MiB 的 MPEG-TS 文件，分片为 256 KiB。每次尝试都启动新测试进程并使用空 BT 缓存。做种端预先把同一份片源载入内存，系统文件缓存不清空。测试走正常播放模式，保留核心独立的 64 MiB 探测限额。

| 工况 | 供片端限速 | 应答延迟 | 节点行为 |
|---|---:|---:|---|
| stable | 8 MiB/s | 32 ms | 单节点 |
| slow | 1.5 MiB/s | 120 ms | 低带宽单节点 |
| stalled | 8 MiB/s | 32 ms | 首节点只宣告片头，收到请求后不供片。备用节点在该请求后等 100 ms 再宣告片头，发完片头才宣告其余分片，避免提前读完顺读区间。 |
| high_bdp | 24 MiB/s | 140 ms | 高带宽、高延迟单节点 |

延迟作用于握手及每个收到的请求。数据按节点共用的速率上限排队，允许流水线请求和 CANCEL。表中给出的是施加的条件，实际速率由收发的字节和单调时钟测量。

1. 从 FFI `btOpen` 起计，约每 4 ms 读取一次 `btStats`。`ready_ms` 是观测到回环地址就绪的时间，`first_ms` 是经 HTTP 206 取得首个 128 KiB 并比对内容的时间。
2. 从文件开头连续读取 9 MiB。读取 512 KiB 时把这段实收数据送入独立 FFmpeg 进程，验证输出一帧 32×32 RGB。当前阶段起点到该进程成功返回的耗时记为 `frame_ms`，包含启动、解码和退出开销。顺读 `sequential_mib_s` 用第 1 到第 9 MiB 两个完成时刻之间读到的 8 MiB 计算。
3. 确认目标分片从未被请求，调用 `btSeekArm`，有等待票据时调用 `btSeek`。关闭旧响应并从 48 MiB 处另开 Range，连续读取 5 MiB。`seek_ms` 和 `seek_frame_ms` 从此次跳转开始计，口径同上。`after_seek_mib_s` 以跳转后第 1 到第 5 MiB 之间的 4 MiB 计算。
4. 全程比对 14 MiB 有效数据，检查握手、分片可读性、解码和关闭后的缓存清理。单次读片超时 35 秒，进程超时 50 秒，失败也计入总尝试数。`effective_mib_s` 是 14 MiB 除以从打开到两段读取和解码完成的总秒数，包含停顿及跳转。
5. `peer_bytes` 是完成两段读取时做种端已写出的分片载荷，包含预取，不含协议开销。`peer_sequential_mib_s` 和 `peer_after_seek_mib_s` 在对应顺读时间窗内统计 TCP 写出的载荷，方便区分节点供片和缓存读速。短时读速可能受先前缓冲及系统调度影响。所有 MiB 均按 1,048,576 字节计算。
