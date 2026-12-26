# 公网 BT 小样本测速

从仓库根目录手动运行，限 Windows x64。每次只打开一个公开样本，使用指定的共享核心 DLL 和项目的 `RustBt`、无窗口静音 `Engine`。运行时其他节点和 Tracker 能看到公网出口，可能交换样本的已校验分片。不要在 CI 中自动运行。

[WebTorrent 测试清单](https://webtorrent.io/free-torrents)提供 Blender Foundation 的两部开放电影。[Big Buck Bunny](https://peach.blender.org/about/) © 2008 Blender Foundation / www.bigbuckbunny.org 和 [Sintel](https://durian.blender.org/about/) © 2010 Blender Foundation 均采用 [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/)。这里只记录统计，仓库不存储或分发视频。脚本限定两个清单的 SHA-256 和磁力标识。清单有变动时会拒绝开始。

## 准备

按[构建说明](../../BUILDING.md)准备项目依赖和 Windows 成品。记录基线及候选版各自的 `media/togata_core.dll` 路径，使用同一份 `libmpv-2.dll` 和同一个 Dart 内核文件。不要替换已安装客户端。以下命令默认使用本地 Flutter SDK，示例仅下载一份清单。

```powershell
$work = '_work/bt-speed/real'
New-Item -ItemType Directory -Path $work -Force | Out-Null
$sample = 'big-buck-bunny'
Invoke-WebRequest -Uri "https://webtorrent.io/torrents/$sample.torrent" -MaximumRedirection 0 -OutFile "$work/$sample.torrent"
$dart = '.tools/flutter/bin/cache/dart-sdk/bin/dart.exe'
& $dart compile kernel "-DTOGATA_BT_BENCH_DIR=$work" bench/bt_public/run.dart -o "$work/check.dill"
$core = 'outputs/Togata/media/togata_core.dll'
$mpv = 'outputs/Togata/libmpv-2.dll'
```

## 执行

以下每行均为**单独一轮公网传输**。选需要的模式，依次运行 A、B，复测时可反转顺序。每轮换新进程，记录输出的一行 JSON。只有同时使用相同清单、入口、播放器、模式和停止条件的结果才能直接对照。使用同一网络，保持 VPN 与代理设置不变。测速既不启用入站端口或映射，也不传入额外节点或镜像。

```powershell
& $dart "$work/check.dill" --public $core $mpv $sample bt seek
& $dart "$work/check.dill" --public $core $mpv $sample bt range
& $dart "$work/check.dill" --public $core $mpv $sample bt sequential
& $dart "$work/check.dill" --public $core $mpv $sample web sequential
& $dart "$work/check.dill" --public $core $mpv $sample probe play
```

- `bt` 为普通纯 BT，`web` 在普通播放中授权使用原始种子列出的 WebSeed。`webSeedBytes` 大于 0 表示镜像返回了供校验的数据，`webSeedVerifiedBytes` 大于 0 表示有通过校验的整片由镜像率先交付。缺失的统计不可视为零，旧 DLL 可能忽略此开关。
- `probe` 为产品的节点流量核验，有 64 MiB 接收硬上限，另有限速，禁止镜像。核验数据不能用于推断普通播放的最大速度。
- `play` 和 `seek` 都会在确认首帧和音视频持续推进后跳到时长一半向下取整的秒数。前者在观察到 24 MiB 时停止，后者给拖动留出更多时间，在观察到 40 MiB 时停止。
- `range` 不启动播放器，按顺序从正片开头和字节中点各读取 1 MiB，要求本机响应为 206、区间及长度完全一致，并对照两版的响应摘要。两段完成或观察到 36 MiB 时停止。
- `sequential` 对正片开头发起一次 16 MiB 连续读取。计时从请求前开始，每收到一块数据就记录进度，收齐并核对摘要后结束，保护阈值为 40 MiB。只在两版都完成时比较固定长度耗时。未完成时比较相同观察时间内实际收到的正片字节数。
- 每轮最多观察 45 秒。上述采样阈值是提前停止条件，以 `max(received, payload) + webSeedBytes` 计。普通播放的统计有更新延迟，实际流量还包括在途分片、DHT、Tracker、协议及上传等，不能把采样阈值当作网卡硬限额。退出会调用 `btClose`，不保留播放缓存。

## 读数

计时从 `btOpen` 开始，包含节点发现、握手和启动等待，清单在计时前读入。使用原始清单加同源磁力标识，走目录已有清单的播放路径。时间来自单调时钟，实际进度通过轮询观察。旧内核的分片统计约每 300 毫秒刷新，`RustBt` 打开阶段约每 240 毫秒轮询一次，片头就绪后工具每 80 毫秒读取一次。小于采样间隔的差异要谨慎解释。

| 字段 | 含义 |
|---|---|
| `payloadBps` | BT 节点载荷字节除以本轮总秒数。除以 1,048,576 得 MiB/s。载荷可能包含尚未校验或重复收到的字节。 |
| `payloadMilestones` | 纯节点载荷首次达到 8、16、24、32、40 MiB 时的实际采样时间 `ms`、累计字节 `bytes` 和前一次采样的时间与字节。未达阈值的记录缺省。 |
| `payload8To32Bps` | 8 和 32 MiB 两个观测点的实际字节差除以时间差。若跨越两点的是同一采样、未到达两点或计数回退，此项留空。 |
| `webSeedBytes`、`webSeedBytesBps` | HTTP 成功交给分片校验的字节和全程均速，可能包含相邻文件的边界字节。与节点载荷分列。 |
| `webSeedVerifiedBytes`、`firstWebSeedVerifiedMs` | 镜像赢得发布且通过校验的整片字节数（可能含填充）、首次观察到此计数大于零的时间。不要与 `webSeedBytes` 重复相加。 |
| `webSeedRoute` | 仅镜像实际交付数据时记录线路类别 `direct`、`tunnel` 或 `systemProxy`，不记录地址或其他字符串。 |
| `webSeedAttempts`、`webSeedLastError` | 新版核心报告的镜像请求尝试数和最近一次失败类别。仅输出固定类别，不包含地址或错误原文。 |
| `videoServedBytes` | 核心交给本机视频响应的数据，可包含回读或尚未被播放器消费的部分。 |
| `firstVerifiedPieceMs`、`headerMs` | 首次观察到任意分片通过校验、首次确认正片开头封装有效的时间。 |
| `firstFrameMs`、`avProgressMs` | libmpv 已启动、有音视频信息且有解码帧元数据，随后播放位置达到 0.35 秒并较启动位置推进至少 0.25 秒。无界面解码无法验证实际屏幕显示。 |
| `seekMs` | 从发出拖动到播放器确认定位、偏差小于 0.5 秒且具备解码帧信息，单位为毫秒。 |
| `headRangeMs`、`middleRangeMs` | 从各次本机请求开始到收齐该段并计算摘要的耗时。中点在第一段完成后才请求。 |
| `stop` | 区分达到采样阈值、观察到期、完成两段读取、产品核验限额以及运行异常。 |
| `sequentialDeliveredBps` | 自打开到结束时的实际连续交付字节数除以秒数，包括未收满的轮次。未发起读取时此字段缺省。 |
| `sequentialRangeBytes`、`sequentialRangeMs` | 顺读实际收到的字节、完整读取并计算摘要的耗时。`sequentialRangeStartMs` 加上后者为从打开到收齐的耗时。 |
| `read1MiBMs`、`read4MiBMs`、`read8MiBMs`、`read16MiBMs` | 读取到对应有效数据量的耗时，不含启动时间。 |
| `read1sBytes`、`read3sBytes`、`read5sBytes` | 发出顺读请求后第 1、3、5 秒已连续收到的字节数，读完时最多为 16 MiB。观测提前停止且未读完时，未到达的时点留空。 |

比较等量节点载荷时，先固定观察点。普通播放和拖动用 32 MiB，16 MiB 顺读用 16 MiB。用打开到该点的首次观测耗时比较启动及下载，另报 8 到 32 MiB 的采样区间速度和全程 `payloadBps`。统计更新存在延迟，跨越阈值时可能超出数 MiB，无需插值。若 `payloadReset` 为真，则计数曾回退，该轮不用于固定载荷比较。按组列出达标次数和未达原因，不把未完成时长或缺失读数当成零。

顺读时，用实际收到的 `sequentialRangeBytes` 除以 `elapsedMs / 1000`，再除以 1,048,576，得到含启动和等待在内的有效 MiB/s。采样期片头未就绪、未发起本机请求时，明确标出未发起，保留已耗时间。已读到部分时保留实际字节数。按轮报告中位数，并单列总交付量除以总时长。其余未完成的指标保留空值或缺省，统计成功率时应保留这些轮次。

对照结果适用于该样本和运行时段，公网节点、链路负载与候选集合均会变化。一次打开不能衡量同进程复用。
