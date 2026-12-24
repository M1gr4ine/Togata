# Windows 媒体中继

`togata-stream.exe` 核验 HLS、预热分片，给 libmpv 提供只绑定本机的播放地址。远程单文件只有精确命中内置目录，才使用分段读取。视频缓冲都在内存里。用户导入的本地电影由播放器直接打开。

## 构建和测试

在已初始化 MSVC x64 的终端里，从仓库根目录运行：

```powershell
cargo build --release --locked --manifest-path next/stream/Cargo.toml --target-dir artifacts/win3-stream
cargo test --locked --features fixture --manifest-path next/stream/Cargo.toml --target-dir artifacts/win3-stream
```

`--locked` 使用同一份依赖锁。Cargo 缓存已齐时，两条命令都可加 `--offline`。测试需要带 lavfi、libx264、libx265 和 libvpx-vp9 的 FFmpeg，可用环境变量 `TOGATA_TEST_FFMPEG` 指定；默认优先使用 `.tools/engine/ffmpeg/ffmpeg.exe`。集成测试生成无音轨的样片，走实际进程管道和本机 HTTP，不访问公网。

WinHTTP 的 PAC 专项单独运行：`cargo test --offline --locked --manifest-path next/stream/Cargo.toml -- pac::tests --ignored`。该用例只启动本机临时 HTTP 服务，不改 Windows 代理设置；隔离测试宿主须允许 WinHTTP 系统服务访问这个回环端口。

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

当本机只返回 Fake-IP 时，媒体中继仅允许已收录的主机通过系统选出的本机 HTTP 或 HTTPS 代理建立隧道。代理地址必须是 127.0.0.1 或 ::1，CONNECT、TLS 证书核验和请求仍使用原域名。普通片源的域名列表见 `src/net.rs` 的 `bundled_hls_host`，只适用于 HLS。仅承载分片的主机不能用作清单入口。无法通过供应商返回值、重定向或自定义配置扩大此列表。每次跨域均重新检查目标，直连不使用虚拟地址。

- HLS 只接受默认端口的公网 HTTPS 域名，每次重定向重新验证。上游支持自动协商 HTTP/2 或 HTTP/1.1。仅支持有限时长、明文独立 TS 分片点播。拒绝直播、外置音视频、加密、fMP4 和 HLS 清单分片字节区间。TS 头和尺寸检查不等于已核实内容版权。独立 WebVTT 只输出整理过的纯文本时间轴。
- 单文件 `check` 也接受名单外的公网 HTTPS 视频。回传的 `measured` 区分只核验容器头与确认了视频尺寸；MP4 最多读取 4 KiB 片头加三个 16 KiB 的索引范围。`check` 不授予 `warm` / `open` 中继权限。
- 单文件缓存只对内置片库中的指定 Blender 官方 MP4 或 NASA MP4/WebM 开放。Commons WebM 保持直连。Blender 播放从已收到合格范围响应头的预热接手；NASA SVS 或 `images-assets.nasa.gov` 可以冷接手。同地址、同连接方式的 `warm` 保留到 `open` 回包，再取消旧预热；不相干的 `warm` 可立即取消。源站必须支持精确范围、可靠版本和前置索引；中继不接受重定向。常规预读 4 MiB，`images-assets.nasa.gov` 预读 6 MiB。
- 一次单文件播放最多保留最近 8 MiB 的已收字节用来回读，关闭播放后只保留原来的片头缓存。长范围的下一窗口与当前输出重叠；主动关闭旧连接不会改变已验证字节的偏移或版本。
- 回环地址每次生成 192 位随机令牌，仅接受正确 Host、精确路径、GET/HEAD 和一个字节范围。不要把临时地址写进播放历史或共享日志。

## 离线对照

`next/bench/fixtures.ps1` 会生成旧 Seek.Bench 和新中继共用的 1080p H.264 HLS、4K HEVC10 MP4 与长 GOP 样片。用 `--features fixture` 编译到单独的目录，不要将这个构建放进用户安装包。`--fixture <样片目录>` 只读该目录，只接受 `https://fixture.example/`，不会联网。

```powershell
./next/bench/fixtures.ps1
cargo build --release --locked --features fixture --manifest-path next/stream/Cargo.toml --target-dir artifacts/win3-stream-fixture
./next/stream/bench.ps1 -Exe artifacts/win3-stream-fixture/release/togata-stream.exe `
  -Samples _work/win3/seek-samples/artifacts/seek/samples
```

这是中继的检查、首读和远跳耗时，不含 mpv 解码。做完整的旧新版对照时，旧版 Seek.Bench 的工作目录设为 `_work/win3/seek-samples`，新版把其中的 `artifacts/seek/samples` 传给 `--fixture`。使用同一台机器、同一份样片和播放器设置。fixture 默认 TS 整片延时 220 毫秒，MP4 范围延时 135 毫秒，间隔 8 毫秒按 256 KiB 供给；`--fixture-stall-old` 和 `--fixture-trace` 可复现慢旧请求并在 stderr 给出上游请求记录。

只比较两套 MP4 缓存时，用 `--fixture-range http://127.0.0.1:<端口>/range.mp4` 让新版和旧版共用 C# 回环源。`warm` 和 `open` 传启动时登记的同一个字面地址，以及 `kind:"file"`、`target:0`。测试流量走真实 HTTP 和正常的 Range 验证、接管、缓存、读回逻辑，始终绕过代理，不接受查询、重定向或其他路径。生产构建不识别该参数。

这里不允许冷接管：还没有核验过响应头时，`open` 立即返回 `not-applicable`，由调用者取消旧 `warm` 并走直连。响应头已核验就能接手尚未完成的片头。旧模拟源首响应延迟 135 毫秒，0 毫秒会走直连，200 毫秒通常接手中的片头，600/2300 毫秒通常命中已完成的片头；以实际返回为准。
