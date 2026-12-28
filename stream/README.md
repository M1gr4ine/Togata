# 媒体中继与共享传输核心

> 本文描述 Togata 3.2.1 的传输核心。四端的 BT 播放和核验都由 [Rust 核心](core/)处理。Windows 从 3.0.0 或 3.1.0 首次升级需[并排安装](../使用说明.md#首次迁移)，不要将两代文件混装。

桌面用独立进程（Windows 的 `togata-stream.exe`、macOS 的 `togata-stream`）核验普通 HLS、预热分片，给 libmpv 提供只绑定本机的播放地址。远程单文件只有精确命中内置目录，才使用分段读取。桌面普通媒体缓冲在内存中，本机视频由播放器直接打开。手机在应用内调用 [Rust 回环中继](src/mobile.rs)。BT 正片另用会话临时缓存。

## 构建和测试

在已初始化 MSVC x64 的终端里，从仓库根目录运行：

```powershell
cargo build --release --locked --manifest-path stream/Cargo.toml --target-dir artifacts/win3-stream
cargo test --locked --manifest-path stream/Cargo.toml --target-dir artifacts/win3-stream
cargo test --locked --features fixture --manifest-path stream/Cargo.toml --target-dir artifacts/win3-stream-fixture
cargo test --locked --lib --manifest-path stream/core/Cargo.toml --target-dir artifacts/bt-check
```

`--locked` 使用各自的依赖锁。Cargo 缓存已齐时可加 `--offline`。测试需要带 lavfi、libx264、libx265 和 libvpx-vp9 的 FFmpeg，可用环境变量 `TOGATA_TEST_FFMPEG` 指定，默认优先使用 `.tools/engine/ffmpeg/ffmpeg.exe`。中继集成测试生成样片，走实际进程管道和本机 HTTP。核心的 [V2 与混合种子测试](core/src/tests/v2.rs)用本机节点验证回环 Range、解码、定位、预算、错误分片拒绝和关闭清理。离线用例不代表公网节点可用性。

WinHTTP 的 PAC 专项单独运行：`cargo test --offline --locked --manifest-path stream/Cargo.toml -- pac::tests --ignored`。该用例只启动本机临时 HTTP 服务，不改 Windows 代理设置；隔离测试宿主须允许 WinHTTP 系统服务访问这个回环端口。

## 进程协议

启动参数 `--catalog <内容目录>` 指向安装包中的 `content`。stdin / stdout 均为 UTF-8、每行一个 JSON。stdout 不打印日志。请求 ID 是 64 位整数，命令可同时运行，回复不保证按输入顺序返回。`close`、`seek` 和 `cancel` 按输入顺序处理。

```json
{"id":1,"op":"check","url":"https://cdn.example/movie.m3u8","target":1080,"kind":"hls","mode":"system"}
{"id":2,"op":"warm","url":"https://cdn.example/movie.m3u8","target":1080,"kind":"hls","mode":"system"}
{"id":3,"op":"open","url":"https://cdn.example/movie.m3u8","target":1080,"kind":"hls","mode":"system"}
{"id":4,"op":"seek","stream":"<open 给出的句柄>","seconds":36.375}
{"id":5,"op":"cancel","request":2}
{"id":6,"op":"close","stream":"<open 给出的句柄>"}
{"id":7,"op":"shutdown"}
```

- `kind` 为 `hls` 或 `file`。`target` 为 `0`（自动）、`720`、`1080`、`1440` 或 `2160`。同一个原始地址、目标档、连接方式共享核验和预热；取消一个等待者不会取消其他等待者。
- `mode` 为 `system`、`direct` 或 `auto`。系统模式优先环境配置，否则跟随 Windows 的静态代理及 PAC/WPAD。支持 HTTP/HTTPS、SOCKS 代理及 PAC 返回的直连顺序，不自动传送代理账号口令。代理建连失败可按 PAC 顺序换下一条，不重放已发出的 HTTP 请求。自动模式比较实际的系统和直连结果。已确认的直连 TCP 建连失败或 Fake-IP 拒绝会尝试通过已配置且通过安全检查的系统代理继续本次请求，TLS 和 HTTP 失败不会触发这次重试。其余结果在后续请求调整偏好。
- `check`、`warm` 和 `open` 的结果含 `width`、`height`、`seconds`、`codec`、`measured`、`tiers`、`measuredTiers`、`declaredWidth`、`declaredHeight`、`masterRevision`、`resets`、`kbps`、`latencyMs`、`subtitles`。`measured` 区分码流实测与主清单声明。显式画质不一定存在，调用方要核对实测档位后再切换播放源。
- `open` 还返回 `url` 和 `stream`。`subtitles` 的 `label`、`language`、`cc`、`forced`、`default` 在核验后就可用。字幕正文保留按需读取行为；只有 `open` 会填入本机 `url`。清单或字幕来源的远程地址不会回传给解码器。
- 普通回复是 `{"id":1,"result":{...}}` 或 `{"id":1,"code":"...","error":"中文错误"}`。`cancelled` 代表已取消。`not-applicable` 用于无法进入单文件缓存的地址、范围、版本或索引；调用方可以改用原直链。**HLS 核验失败不得把远程清单交给 mpv。**
- 当前播放确认失败时，会额外发 `{"event":"fault","stream":"...","code":"...","error":"..."}`；字幕失败、主动断开、播放取消和过期跳转不发故障事件。调用方收到后，按当前源处理换线或单文件直连回退。
- `seek` 给 HLS 中继预取目标分片，不替 mpv 发定位指令。已在播放器缓存中或缓存情况未知时，传 `cached:true`，只撤下旧跳转预取，保留当前读取和普通前读。单文件由 mpv 选择正确的字节区间，中继不靠码率猜偏移。`close` 撤销该句柄，`shutdown` 和 stdin EOF 停止整个进程。

## 上游约束

当本机只返回 Fake-IP 时，跟随系统或自动择优的请求可在核验实际路由后使用活动 VPN 隧道。另一条受限路径是让系统选出的本机 HTTP(S) 代理为已收录的域名解析地址。代理地址必须是 127.0.0.1 或 ::1，CONNECT、TLS 证书核验和请求仍使用原域名。普通片源的域名列表见 `src/net.rs` 的 `bundled_hls_host`，只适用于 HLS。仅承载分片的主机不能用作清单入口。供应商返回值、重定向和自定义配置都不能扩大此列表。每次跨域重新检查目标，显式直连不使用虚拟地址。

- HLS 只接受默认端口的公网 HTTPS 域名，每次重定向重新验证。上游支持自动协商 HTTP/2 或 HTTP/1.1。仅支持有限时长、明文独立 TS 分片点播。拒绝直播、外置音视频、加密、fMP4 和 HLS 清单分片字节区间。TS 头和尺寸检查不等于已核实内容版权。独立 WebVTT 只输出整理过的纯文本时间轴。
- 单文件 `check` 也接受名单外的公网 HTTPS 视频。回传的 `measured` 区分只核验容器头与确认了视频尺寸；MP4 最多读取 4 KiB 片头加三个 16 KiB 的索引范围。`check` 不授予 `warm` / `open` 中继权限。
- 单文件缓存只对内置片库中的指定 Blender 官方 MP4 或 NASA MP4/WebM 开放。Commons WebM 保持直连。Blender 播放从已收到合格范围响应头的预热接手；NASA SVS 或 `images-assets.nasa.gov` 可以冷接手。同地址、同连接方式的 `warm` 保留到 `open` 回包，再取消旧预热；不相干的 `warm` 可立即取消。源站必须支持精确范围、可靠版本和前置索引；中继不接受重定向。常规预读 4 MiB，`images-assets.nasa.gov` 预读 6 MiB。
- 一次单文件播放最多保留最近 8 MiB 的已收字节用来回读，关闭播放后只保留原来的片头缓存。长范围的下一窗口与当前输出重叠；主动关闭旧连接不会改变已验证字节的偏移或版本。
- 回环地址每次生成 192 位随机令牌，仅接受正确 Host、精确路径、GET/HEAD 和一个字节范围。不要把临时地址写进播放历史或共享日志。

## 手机端进程内中继

Android 和 iOS 通过 [Dart FFI](../lib/transport.dart) 的 `RustRelay.open` 调用 `relayOpen`，由 `mobile::open_with_mode` 取得本机回环地址。播放器只读该会话的编号资源，换线或离开播放时关闭句柄，同时停止监听和正在进行的上游读取。两端均由 libmpv 播放。Android 核验点播 HLS 时传 `vodOnly: true`，媒体清单缺少 `#EXT-X-ENDLIST` 就拒绝，不把直播窗口当成影片时长。

手机播放保留公网 HTTPS 单文件、GET/HEAD 和单个字节范围，以及 HLS 的外置音轨、字幕轨、AES-128、初始化分片和字节范围。每次访问上游和处理重定向都校验目标；清单引用全部改写为同一回环会话的地址，不传递原链接和访问参数。相同清单的并行读取共享同一次下载，实时清单重新读取。桌面端原有的 TS 核验和分片、单文件缓存策略不变。

手机默认跟随系统，可在「我的 → 网络加速」保存分组或域名规则。`system`、`auto` 或 `direct` 从根请求传到同一会话的子资源，代理和 VPN 适用性按目标重新检查。手机端不从环境变量读取代理。Android 根据活动 VPN 的实际路由验证虚拟地址，iOS 通过系统选择的地址与活动隧道匹配。切网后刷新连接池与清单请求。BT 目录的规则只影响目录请求，不改变 BT 节点线路。

## 四端共享 BT 核心与统计契约

`btOpen.episodeFile` 指定单集视频的完整文件名，不含路径。V1、V2 和混合种子均要求清单中只有一个文件匹配。缺失或重名会报错，客户端也会核对返回的 `name`。未指定分集文件时仍按原有规则选片。

Windows、macOS、iOS 和 Android 都由 [RustBt](../lib/transport.dart) 调用 [stream/core](core/src/lib.rs)。桌面从 [FilmDesk](../lib/desk.dart) 进入，手机从 [播放器](../lib/mobile/player.dart) 或[静音核验](../lib/mobile/media.dart)进入。Windows 的 `media/togata_core.dll`、Android 的 `libtogata_core.so` 和苹果两端静态链接的 `libtogata_core.a` 提供同一套 FFI。桌面中继的逐行 JSON 协议只用于普通媒体。

- **输入与选片。** [清单检查](core/src/manifest.rs)接受 V1、V2 和混合磁力，以及本机 `.torrent` 文件。清单最多 8 MiB。拒绝私有种子、危险路径、链接与特殊文件，需要能选出唯一正片。Windows 保留 AMSI 检查。V1 使用[本地维护的 librqbit](vendor/librqbit-8.1.1/TOGATA.md)。
- **V2 范围。** [V2 传输](core/src/v2/)通过共享的 TCP 和 uTP 连接器并发调度最多 6 个 BEP 52 节点。磁力的 V2 标识采用 `btmh:1220` 加完整的十六进制 SHA-256。文件树最多 2,048 个文件，分片长度为 16 KiB 至 64 MiB 之间的 2 的幂。多分片文件的本地种子须带完整分片层，磁力缺少分片层时需要节点提供可验证的哈希证明。混合种子的两套文件布局、顺序与填充必须一致，数据分片还会校验 V1 摘要。缺少证明、数据异常或对端只支持 V1 时不能保证播放，不会因校验失败降级到 V1。
- **发现与调度。** [DHT 租约](core/src/peer_pool.rs)在活跃会话间共享，最后一次关闭后停止任务，路由表只在内存中保留最多 90 秒。收到网络变更通知后清空旧路由与地址。已确认的候选节点按种子身份保留，最多 8 组，每组最多 6 个，最长 10 分钟。V1 补充查找直接向已有传输追加节点。可用 IPv6 路由上会并行执行[双栈发现](core/src/dual_stack.rs)。
- **可选连接。** `btOpen` 的 `listen`、`upnp`、`holepunch`、`webSeed` 均默认关闭，核验强制停用这四项且只走 TCP。前三项仅用于已验证的 V1 普通播放，端口映射还要求开启监听。使用系统默认路由，映射限于确认过的局域网默认网关。入站与映射状态分别见 `inbound`、`portMapping`。
- **文件镜像。** [WebSeed](core/src/webseed.rs)接受原始清单的 `url-list`、磁力中的 `ws` 或 `as`，以及本次传入的 `webSeedUrls`（最多 8 条同文件直链）。只接受标准端口 HTTP(S) 公网域名，拒绝重定向、私网、混合合成地址及不精确的范围响应。V1 的[补片逻辑](core/src/hybrid.rs)按整片校验，包括跨文件的字节。V2 仍需分片层或有效证明，混合种子保留双重校验。
- **镜像路由。** 只有[受信 HTTPS 域名](src/net.rs)的解析结果全部为公网地址或全部为 Fake-IP 时，才查询现有系统路由。只把源站交给代理决策，不传文件名和查询参数。系统首选本机 HTTP(S) 代理时走 CONNECT，系统选择直连时固定已验证的公网地址或确认经过 VPN 的合成地址。不能确认路由就拒绝。其他域名按原规则检查每个解析结果。每个来源的连接池按网络代次隔离，合成地址例外不扩展到 BT 节点。
- **播放断流。** [V1 恢复](core/src/recovery.rs)仅在已有播放数据交付且当前读请求持续停滞时启动。无活动连接时等 3 秒，有活动连接时等 8 秒。先尝试已供过校验片的节点，按需补充发现，最多 3 轮。V2 和混合路径也只对已验证的供片节点作有界重拨。换读和退出会取消旧任务。恢复时复用原回环地址与缓存，`recovery` 可能为 `reconnecting`、`searching` 或 `waiting`，恢复后移除。核验不参与。
- **播放缓存。** 每次播放使用 1 GiB 滚动分片预算。拖动会更新请求优先级，缺失的数据须重新取回并校验。释放存储槽时同步撤销可读状态，独立听译不能把已淘汰的分片重新加入下载。
- **核验预算。** `btOpen` 带 `probe: true` 时，单个版本一次核验的全部节点共用 **64 MiB 接收总预算**。按实际读入的节点字节累计，包含握手、协议控制、节点提供的清单、重试、被拒绝的数据及正片载荷。内部重建不重置预算。上传单独计数，DHT、Tracker、代理建连和网络开销不计入。限额触发时 `probeLimit` 为 `true`，`failureCode` 为 `bt-probe-limit`，停止会话。正常点播不使用该预算。
- **成功条件。** 核验要求片头已确认、未到限额、回环会话与本次打开结果一致，还要通过静音解码、画质及片长检查。站点标称画质不能替代实测。成功时可用 `btKeep` 短暂保留匹配的清单与候选节点，结束仍需 `btClose`。
- **独立听译读取。** [听译通道](core/src/cached_speech.rs)只读已验证的 BT 缓存，不发起新分片请求，不改变播放器位置。播放器只有在用户明确同意本次听译后才向识别服务发送短音频，见[数据范围](../使用说明.md#文字预译与语音听译)。

`btStats` 与 `btProgress` 保持既有字段语义：`peers` 为当前活动连接数，`handshakes` 为累计有效 BT 握手事件（不去重），`observedTcp` 与 `observedHandshake` 保持“曾观察到”的布尔语义。Rust 正片阶段（`video` / `decode`）另提供以下可选诊断项：

- 非负整数累计计数：`tcpConnections`、`utpConnections`、`handshakeEof`（未收到首个字节即断开）、`handshakePartial`（不足一帧即 EOF）、`handshakeTimeout`、`handshakeRejected`（协议或身份校验拒绝）、`negotiationAttempts`、`negotiatedHandshakes`（经协议协商且身份校验通过），以及可选的 `handshakeNoData`（完成有效握手后未收到正片数据即断开）。
- `payload` 与 `rate` 只计算节点载荷。`webSeedCount` 是候选源数，`webSeedBytes` 和 `webSeedRate` 统计 HTTP 完整交付的待校验字节和近 3 秒速率。`webSeedAttempts` 计入重试及跨文件请求，`webSeedLastError` 仅保留最近一次失败类别。`webSeedRoute` 记录上次成功响应的路径类型（`direct`、`systemProxy` 或 `tunnel`）。`webSeedVerifiedBytes` 只统计由镜像实际交付并通过校验后发布的分片，整片可能含相邻文件和填充。节点先完成或校验失败时不计入。`videoServedBytes` 统计交给播放器回环响应的已验证数据，包含重复读，排除听译通道。
- `headerReady`：仅在实际读到视频文件开头且容器封装校验匹配后才为 `true`，用来区分“已校验其他分片但仍缺片头”和“真实片头已就绪”。
- 阶段与缺省约束：清单阶段（`metadata`）单独计数，不计入正片握手成功；启动期内部重建保留当次会话已累计的正片计数，失败路径在返回前做最后一次状态刷新。不同协议或阶段可能缺少部分诊断字段，调用方不得把缺省当成 `0` 或 `false`。日志与错误文本不得包含节点地址、握手原文或访问参数。

## 离线中继测试

`bench/fixtures.ps1` 生成 1080p H.264 HLS、4K HEVC10 MP4 与长 GOP 样片。用 `--features fixture` 编译到单独的目录，不要将这个构建放进用户安装包。`--fixture <样片目录>` 只读该目录，只接受 `https://fixture.example/`，不会联网。

```powershell
./bench/fixtures.ps1
cargo build --release --locked --features fixture --manifest-path stream/Cargo.toml --target-dir artifacts/win3-stream-fixture
./stream/bench.ps1 -Exe artifacts/win3-stream-fixture/release/togata-stream.exe `
  -Samples _work/win3/seek-samples/artifacts/seek/samples
```

这是中继的检查、首读和远跳耗时，不含 mpv 解码。比较不同测试时使用同一台机器、同一份样片和播放器设置。fixture 默认 TS 整片延时 220 毫秒，MP4 范围延时 135 毫秒，间隔 8 毫秒按 256 KiB 供给；`--fixture-stall-old` 和 `--fixture-trace` 可复现慢旧请求并在 stderr 给出上游请求记录。
