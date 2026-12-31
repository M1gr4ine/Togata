# 媒体中继与共享传输核心

> 本文描述开发分支的传输核心。四端的 BT 播放和核验都由 [Rust 核心](core/)处理。Windows 从带随附片库的旧版首次升级需[并排安装](../使用说明.md#首次迁移)，请保留原资料目录。

桌面用独立进程（Windows 的 `togata-stream.exe`、macOS 的 `togata-stream`）核验普通 HLS、预热分片，给 libmpv 提供只绑定本机的播放地址。桌面远程单文件和手机网络媒体使用[进程内 Rust 回环中继](src/mobile.rs)。BT 正片另用会话临时缓存。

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

stdin / stdout 均为 UTF-8、每行一个 JSON。stdout 不打印日志。请求 ID 是 64 位整数，命令可同时运行，回复不保证按输入顺序返回。`close`、`seek` 和 `cancel` 按输入顺序处理。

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
- 桌面和手机的自动 HLS 播放按主机单独记录完整分片的字节数、请求等待时间和 `EXTINF` 时长。系统和直连用不同分片采样，分片速度与清单响应头耗时分开。没有新鲜的播放状态时沿用原分片测速选择。记录最长保留 5 分钟，切网清除。计时排除向播放器写入的阻塞，手机预取已缓存的数据会减少等待，读数不代表物理带宽。
- 桌面 `buffer` 携带 `stream`、`seconds` 和 `speed`。进程内中继通过 `relayPlaybackIssue` 同时传入后两项。仅自动模式按剩余媒体时长除以倍速估算还能播放多久，状态 3 秒后过期。结合分片码率和连续供片速度判断是否提前换路，零倍速表示暂停。到 12 秒时停止追加预取，降到 8 秒及以下时再恢复。不会为了测速重复下载同一段。见[离线对照](../docs/播放与防护验证.md)。
- 客户端通过 `protection` 同时传入防护模式、用户规则和当前来源拦截清单。桌面进程的每行 JSON（含换行）上限 64 KiB，媒体地址长度限制不变。示例为 `{"strict":false,"rules":{"*.example.org":"block"},"blocked":["cdn.example.net"],"proxy":"127.0.0.1:7890"}`。示例只展示接口字段，实际客户端始终携带内置底线。
- `blocked` 中的域名一律拦截，支持精确匹配和 `*.` 子域匹配。清单最多 128 条，合计不超过 12 KiB 的 ASCII 域名。用户的 `rules` 另有 128 条额度，按 `block`、`proxy`、`system` 从严匹配。跳转和子资源逐个检查，缓存区分策略。被拦截时返回 `policy-blocked`。如另一个画质仍可用，桌面中继单独发送 `protection` 事件。
- 严格档要求系统 HTTP(S) 代理。自定义档的可选 `proxy` 仅接受本机 IPv4 回环地址和端口，通过指定的 HTTP 代理建立隧道，连接失败时不转直连。若用户同时要求该域名使用系统线路，系统首选必须为相同的 HTTP 代理。固定代理不能和严格档一起传。Dart 在保存过程中阻止使用旧策略创建新媒体会话，固定代理生效后也暂停 BT 与外部交接。更新服务的边界见[来源拦截规则](../tool/sync-cloudflare/README.md#独立更新来源拦截规则)。
- `check`、`warm` 和 `open` 的结果含 `width`、`height`、`seconds`、`codec`、`measured`、`tiers`、`measuredTiers`、`declaredWidth`、`declaredHeight`、`masterRevision`、`resets`、`kbps`、`latencyMs`、`subtitles`。`measured` 区分码流实测与主清单声明。显式画质不一定存在，调用方要核对实测档位后再切换播放源。
- `open` 还返回 `url` 和 `stream`。`subtitles` 的 `label`、`language`、`cc`、`forced`、`default` 在核验后就可用。字幕正文保留按需读取行为；只有 `open` 会填入本机 `url`。清单或字幕来源的远程地址不会回传给解码器。
- 普通回复是 `{"id":1,"result":{...}}` 或 `{"id":1,"code":"...","error":"中文错误"}`。`cancelled` 代表已取消。正式版中，公开 HTTPS 单文件的 `warm` 和 `open` 返回 `not-applicable`，单文件播放走进程内中继。**中继失败不能将远程地址交给 mpv。**
- 当前播放确认失败时，会额外发 `{"event":"fault","stream":"...","code":"...","error":"..."}`。字幕失败、主动断开、播放取消和过期跳转不发故障事件。
- HLS 点播的结束位置若比已知时长早超过 3 秒，客户端按异常中断处理，保留可信进度。位置接近片尾时仍以实际分片故障为准。
- `seek` 给 HLS 中继预取目标分片，播放器仍负责定位。已在播放器缓存中或缓存情况未知时，传 `cached:true`，只撤下旧跳转预取，保留当前读取和普通前读。`close` 撤销该句柄，`shutdown` 和 stdin EOF 停止整个进程。

## 上游约束

当本机只返回 Fake-IP 时，跟随系统或自动择优的请求可在核验实际路由后使用活动 VPN 隧道。另一条受限路径是让系统选出的本机 HTTP(S) 代理为已收录的域名解析地址。默认仅接受 `127.0.0.1` 或 `::1`。Windows、macOS、Android 和 iOS 的内置普通片源查询、BT 目录、海报和 HLS 还支持 Clash 等应用向系统注册的 `127.0.0.0/8` 回环代理，按系统选定的实际地址和端口连接。CONNECT、TLS 证书核验和请求仍使用原域名。普通片源的媒体域名列表见 `src/net.rs` 的 `bundled_hls_host`，只适用于 HLS。仅承载分片的主机不能用作清单入口。供应商返回值、重定向和自定义配置都不能扩大此列表。每次跨域重新检查目标，显式直连不使用虚拟地址。

- HLS 只接受默认端口的公网 HTTPS 域名，每次重定向重新验证。上游支持自动协商 HTTP/2 或 HTTP/1.1。仅支持有限时长、明文独立 TS 分片点播。拒绝直播、外置音视频、加密、fMP4 和 HLS 清单分片字节区间。TS 头和尺寸检查不等于已核实内容版权。独立 WebVTT 只输出整理过的纯文本时间轴。
- 单文件 `check` 接受公网 HTTPS 视频。回传的 `measured` 区分只核验容器头与确认了视频尺寸。MP4 最多读取 4 KiB 片头加三个 16 KiB 的索引范围。
- 回环地址每次生成 192 位随机令牌，仅接受正确 Host、精确路径、GET/HEAD 和一个字节范围。不要把临时地址写进播放历史或共享日志。

## 手机端进程内中继

桌面单文件、Android 和 iOS 通过 [Dart FFI](../lib/transport.dart) 的 `RustRelay.open` 调用 `relayOpen`，由 `mobile::open_with_policy` 取得本机回环地址。播放器只读该会话的编号资源，换线或离开播放时关闭句柄，同时停止监听和正在进行的上游读取。两端均由 libmpv 播放。Android 核验点播 HLS 时传 `vodOnly: true`，媒体清单缺少 `#EXT-X-ENDLIST` 就拒绝，不把直播窗口当成影片时长。

手机播放支持公网 HTTPS 单文件、GET/HEAD 和单个字节范围，以及 HLS 的外置音轨、字幕轨、AES-128、初始化分片和字节范围。每次访问上游和处理重定向都校验目标。清单引用全部改写为同一回环会话的地址，原链接和访问参数留在中继。相同清单的并行读取共享同一次核验，实时清单重新读取。

手机端按清单结构处理点播时间轴。对含断点的独立明文 TS，按分片在清单里的位置校正重置的音视频时钟，保留正常剪辑。若同一组明文短片在正片间和片尾反复出现，中继会再读一次候选清单。只有正片分片、密钥和顺序相同，短片的分片时长及重复次数相同，且插入位置发生变化，才移除这些插入段。对照失败或位置固定时保留原清单。外置音轨和字幕轨的清单不参与这两种处理。

在线 HLS 手动跳转后，手机播放器会在缓冲结束后检查实际落点。若持续偏离目标，按最后选择的位置在同一线路重开一次。仍然落错时提示重试或换线，未确认的位置不写入观看记录。

`relayPlaybackIssue` 以回环 `url` 查询当前 HLS 会话的 `failed` 标志。实际读取媒体分片、初始化段或密钥失败时，后续分片读成功也不能清掉故障。字幕、I 帧专用轨、HEAD、未领取的预取和下游主动断开不触发。`relaySeek` 传同一个 `url`，撤销旧预取并更新故障标记，过期请求不影响新位置。 防护拦截另有 `policyBlocked` 标志，`relayClose` 也会报告该会话曾发生的拦截，便于在没有定期轮询时记录。

基础防护下目录和播放使用 `system`，不会把以前的 `auto` 或 `direct` 偏好传给中继。选择「自定义」后按已保存的规则选线。`system`、`auto` 或 `direct` 从根请求传到同一会话的子资源，代理和 VPN 适用性按目标重新检查。手机端不从环境变量读取代理。Android 根据活动 VPN 的实际路由验证虚拟地址，iOS 通过系统选择的地址与活动隧道匹配。切网后刷新连接池与清单请求。BT 目录的规则只影响目录请求，不改变 BT 节点线路。

手机自动 HLS 点播可通过 `relayPrefetch` 传入当前中继的 `url` 和 `enabled`。仅对同源、无加密、无字节范围的普通 TS 点播提前发起下一段 GET，最多保留一个未领取的响应，8 秒过期。只给相同地址和 Range 的真实请求复用。切网、退后台、定位和退出会撤销预取。核验和下载不启用。

## 四端共享 BT 核心与统计契约

`btOpen.episodeFile` 指定单集视频的完整文件名，不含路径。V1、V2 和混合种子均要求清单中只有一个文件匹配。缺失或重名会报错，客户端也会核对返回的 `name`。未指定分集文件时仍按原有规则选片。

严格档在 Dart 端拒绝 BT 播放、核验和下载，不把普通媒体代理规则套用到点对点连接。V2 和混合种子优先处理播放端当前等候的分片。拖动后按最新目标调度，慢片允许一个备用请求，仍要通过原有校验。`priorityPeers` 统计当前正在为优先分片供片的节点，V1 的读流策略不变。

`btOpen.allowNetworkChange` 默认关闭，核验强制关闭。检测到网络切换时，Dart 阻止此前尚在等待清单的请求开启旧任务，Rust 停止受保护的会话并将 `btStats.failureCode` 设为 `bt-network-changed`，直到 `btClose`。恢复需要用户重新发起。自定义模式可明确允许切网续传。切网清除旧节点和路由，保留可重新校验的清单。Android 同时撤销仍在等待的系统 HTTPS Tracker 请求。仅刷新连接池时使用 `networkChanged` 的 `routesOnly: true`，不触发 BT 停传。

Windows、macOS、iOS 和 Android 都由 [RustBt](../lib/transport.dart) 调用 [stream/core](core/src/lib.rs)。桌面从 [FilmDesk](../lib/desk.dart) 进入，手机从[播放器](../lib/mobile/player.dart)进入。Windows 的 `media/togata_core.dll`、Android 的 `libtogata_core.so` 和苹果两端静态链接的 `libtogata_core.a` 提供同一套 FFI。桌面中继的逐行 JSON 协议只用于普通媒体。

- **输入与选片。** [清单检查](core/src/manifest.rs)接受 V1、V2 和混合磁力，以及本机 `.torrent` 文件。清单最多 8 MiB。拒绝私有种子、危险路径、链接与特殊文件，需要能选出唯一正片。V1 使用[本地维护的 librqbit](vendor/librqbit-8.1.1/TOGATA.md)。
- **V2 范围。** [V2 传输](core/src/v2/)通过共享的 TCP 和 uTP 连接器并发调度最多 6 个 BEP 52 节点。磁力的 V2 标识采用 `btmh:1220` 加完整的十六进制 SHA-256。文件树最多 2,048 个文件，分片长度为 16 KiB 至 64 MiB 之间的 2 的幂。多分片文件的本地种子须带完整分片层，磁力缺少分片层时需要节点提供可验证的哈希证明。混合种子的两套文件布局、顺序与填充必须一致，数据分片还会校验 V1 摘要。缺少证明、数据异常或对端只支持 V1 时不能保证播放，不会因校验失败降级到 V1。
- **发现与调度。** [DHT 租约](core/src/peer_pool.rs)在活跃会话间共享，最后一次关闭后停止任务，路由表只在内存中保留最多 90 秒。收到网络变更通知后清空旧路由与地址。已确认的候选节点按种子身份保留，最多 8 组，每组最多 6 个，最长 10 分钟。V1 补充查找直接向已有传输追加节点。可用 IPv6 路由上会并行执行[双栈发现](core/src/dual_stack.rs)。
- **可选连接。** `btOpen` 的 `listen`、`upnp`、`holepunch`、`webSeed` 均默认关闭，核验强制停用这四项且只走 TCP。前三项仅用于已验证的 V1 普通播放，端口映射还要求开启监听。使用系统默认路由，映射限于确认过的局域网默认网关。入站与映射状态分别见 `inbound`、`portMapping`。
- **文件镜像。** [WebSeed](core/src/webseed.rs)接受原始清单的 `url-list`、磁力中的 `ws` 或 `as`，以及本次传入的 `webSeedUrls`（最多 8 条同文件直链）。只接受标准端口 HTTP(S) 公网域名，拒绝重定向、私网、混合合成地址及不精确的范围响应。V1 的[补片逻辑](core/src/hybrid.rs)按整片校验，包括跨文件的字节。V2 仍需分片层或有效证明，混合种子保留双重校验。
- **镜像路由。** 只有[受信 HTTPS 域名](src/net.rs)的解析结果全部为公网地址或全部为 Fake-IP 时，才查询现有系统路由。只把源站交给代理决策，不传文件名和查询参数。系统首选本机 HTTP(S) 代理时走 CONNECT，系统选择直连时固定已验证的公网地址或确认经过 VPN 的合成地址。不能确认路由就拒绝。其他域名按原规则检查每个解析结果。每个来源的连接池按网络代次隔离，合成地址例外不扩展到 BT 节点。
- **四端代理。** 固定的三个 HTTPS Tracker 在纯 Fake-IP 回退时，以及受信 HTTPS 文件镜像在解析结果全为公网或全为 Fake-IP 时，允许系统选定的 `127.0.0.0/8` 本机 HTTP(S) 代理。仍按原域名验证证书。此规则不适用于任意域名、其他 Tracker 或 BT 节点。
- **Tracker 解析。** 固定 HTTPS Tracker 在选路和连接时共用同一组已核对的地址。四端遇到仅由 `198.18.0.0/15` 和 `fdfe:dcba:9876::/64` 组成的双栈合成结果时，用系统解析器单独查询 IPv4。两次 IPv4 集合一致时，系统直连仅使用已核实经过 VPN 的 IPv4 地址。系统选择本机 HTTP 代理时，所有 IPv4 均须核实经过 VPN，才允许按原域名建立 CONNECT。不会连接或向代理提交其中的 IPv6 本地地址。
- **播放择优。** `btOpen.autoPlayback` 默认关闭，核验强制关闭。开启后，目录 V1 磁力的清单和 HTTPS 节点查找并行。已有清单的 V1 磁力若允许补查且尚未发起，开始读取片头时即可补查。两阶段共用首轮查找。三个固定 HTTPS Tracker 只解析到 Fake-IP 时，首轮优先使用系统选定的本机代理。Android 在确认本机代理后，首轮使用系统 HTTPS，重查使用 Rust。两条路径都验证证书、禁用重定向并将响应限制在 16 KiB。支持紧凑列表和数字 IP 字典列表，均过滤非公网节点。查找失败只上报 `discoveryIssues` 分类，不包含查询参数、原始错误或节点地址。
- **目录清单。** 四端点播 YTS 纯 V1 且未使用 WebSeed 时，择优模式可通过 `btOpen.pendingMetadata` 并行获取目录与节点清单。目录通过原会话的 `btMetadata` 一次性交付。网络失败或超时可继续等节点，目录格式错误则拒绝该结果。先到的清单仍需完成磁力、文件和内容校验。换线或关闭后不再接收旧结果。
- **首批节点供片慢。** 择优播放已核实的公开 V1 正片时，首批候选返回 2 秒后仍未读到片头，会继续处理这一轮尚未完成或尚未发出的固定 Tracker 请求。去重后最多追加 40 个公网候选，`startupPeers` 只统计实际新入队的数量。已收到部分数据不会阻止补充，原有分片和读取任务继续使用。片头就绪、退出或切网时放弃这批剩余结果。普通出站 TCP 在握手首字节前断开时，原有的唯一一次协商重试会先给同地址 uTP 250 毫秒，再与 TCP 竞速。只有胜出的连接发送握手，沿用原截止时间。核验和显式连接代理不使用 uTP。
- **起播重查。** 开启择优后，首轮所有端点均失败可提前使用一次恢复查找，距首轮发起至少 2 秒，沿用常规路由。返回有效空列表不重查。目录磁力可在清单阶段重查，手动磁力需先确认是公开 V1 种子。仅在允许跨网络继续传输时，查找期间切网可在新网络重新解析并使用剩余的一次重查。V1 磁力等清单或片头时可在切网后重新获取 DHT，最多两次，读到片头后结束。重查实际发出后，后续 HTTPS 恢复仍需间隔 10 分钟。
- **播放断流。** [V1 恢复](core/src/recovery.rs)在已有播放数据交付且当前读请求持续停滞时启动，开启播放择优后也覆盖首次前台读取。无活动连接时等 3 秒，有活动连接时等 8 秒。先尝试已供过校验片的节点，按需补充发现，最多 3 轮。V2 和混合路径也只对已验证的供片节点作有界重拨。换读和退出会取消旧任务。恢复时复用原回环地址与缓存，`recovery` 可能为 `reconnecting`、`searching` 或 `waiting`，恢复后移除。核验不参与。
- **播放缓存。** 每次播放使用 1 GiB 滚动分片预算。拖动会更新请求优先级，缺失的数据须重新取回并校验。释放存储槽时同步撤销可读状态。
- **底层测试探测预算。** 客户端正常点播不启用探测模式。`btOpen` 带 `probe: true` 时，单个版本一次核验的全部节点共用 **64 MiB 接收总预算**。按实际读入的节点字节累计，包含握手、协议控制、节点提供的清单、重试、被拒绝的数据及正片载荷。内部重建不重置预算。上传单独计数，DHT、Tracker、代理建连和网络开销不计入。限额触发时 `probeLimit` 为 `true`，`failureCode` 为 `bt-probe-limit`，停止会话。正常点播不使用该预算。
- **成功条件。** 核验要求片头已确认、未到限额、回环会话与本次打开结果一致，还要通过静音解码、画质及片长检查。站点标称画质不能替代实测。成功时可用 `btKeep` 短暂保留匹配的清单与候选节点，结束仍需 `btClose`。

`btStats` 与 `btProgress` 保持既有字段语义：`peers` 为当前活动连接数，`handshakes` 为累计有效 BT 握手事件（不去重），`observedTcp` 与 `observedHandshake` 保持“曾观察到”的布尔语义。Rust 正片阶段（`video` / `decode`）另提供以下可选诊断项：

- 非负整数累计计数：`tcpConnections`、`utpConnections`、`handshakeEof`（未收到首个字节即断开）、`handshakePartial`（不足一帧即 EOF）、`handshakeTimeout`、`handshakeRejected`（协议或身份校验拒绝）、`negotiationAttempts`、`negotiatedHandshakes`（经协议协商且身份校验通过），以及可选的 `handshakeNoData`（完成有效握手后未收到正片数据即断开）。
- `payload` 与 `rate` 只计算节点载荷。`webSeedCount` 是候选源数，`webSeedBytes` 和 `webSeedRate` 统计 HTTP 完整交付的待校验字节和近 3 秒速率。`webSeedAttempts` 计入重试及跨文件请求，`webSeedLastError` 仅保留最近一次失败类别。`webSeedRoute` 记录上次成功响应的路径类型（`direct`、`systemProxy` 或 `tunnel`）。`webSeedVerifiedBytes` 只统计由镜像实际交付并通过校验后发布的分片，整片可能含相邻文件和填充。节点先完成或校验失败时不计入。`videoServedBytes` 统计交给播放器回环响应的已验证数据，包含重复读。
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
