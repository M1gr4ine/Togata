# Togata.Media

Windows 放映端按需启动的独立进程。正常直连只用播放器；进入 BT、翻译或听译才启动这里的依赖。它只引用 NuGet 组件，不加载 2.0 的代码或 DLL。

## 打包

`next/build.ps1` 将此项目发布成自包含的 Windows x64 程序，放到 `media/`。保留完整目录和子目录；Whisper 模型在 `speech/`、英中模型和 `config.txt` 在 `translation/enzh/`，`ffmpeg.exe` 与程序同级。翻译、BT、Whisper、FFmpeg 的随包许可在 `licenses/`。

单独构建使用仓库的 .NET 10 SDK 和 NuGet 缓存：

```powershell
$env:NUGET_PACKAGES = "$PWD/.tools/packages"
$env:DOTNET_CLI_HOME = "$PWD/.tools/dotnet-home"
.tools/dotnet/dotnet.exe publish next/media/Togata.Media.csproj -c Release --artifacts-path artifacts/win3-media --output artifacts/win3-media/publish
Copy-Item .tools/engine/ffmpeg/ffmpeg.exe artifacts/win3-media/publish/
```

## 接口

UTF-8 NDJSON，一行一个请求或事件。请求包含整数 `id` 和字符串 `op`。回应是 `{id,result}` 或 `{id,error}`，并发回应按 `id` 匹配；事件用 `event`，不占请求 `id`。日志只走 stderr。`cancel {request}` 中止正在处理的请求。关闭 stdin 停止所有会话；`shutdown` 的回复确认收到，等待进程退出才算清理结束。

- `btOpen {input,folder,probe,metadata?,directory?}` → `{stream,url,name,bytes}`。`directory` 只用于已授权的目录哈希，`metadata` 是最多 2 MiB 的预取清单 Base64。`btProgress` 报告启动阶段，`btStats {stream}` 读取正在使用的节点、接收速度、分片和等待信息。出画或核验确实通过后调用 `btKeep {stream}` 允许短时间内复用，退出放映调用 `btClose {stream}`。
- BT 缓存外跳转：确认目标不在 mpv 缓存中后，提交定位前先用 `btSeekArm {stream}` 记下当前等片的 `{ticket}`。只在这次定位对应的原生 `SEEK` 事件后发 `btSeek {stream,ticket}`。缓存命中或范围未知不发；`ticket` 为空也不发。旧请求已经读完，或新的区间已接管时，过期票据不会断开新请求。
- `translate {lines}` → `{lines}`。`transcribe {pcm,language}` → `{text,language,pivot,confidence}`，PCM 是 Base64 编码的 16 kHz 单声道 s16le，最长 6 秒。非英中语种可由 Whisper 转成英文，`pivot` 会标出。`listen {pid,language}` 只采集指定的播放进程树；返回后发 `speech` 和 `speechError` 事件，`stopListen` 停止捕获。
- `prepareAudio {file?,start,seconds,audio,language,format?}` → `{job,pipe}`。本机 `file` 必须是盘符绝对路径，`audio` 是 FFmpeg 的绝对流索引。没有 `file` 时，播放器先核对请求跨度已在 demuxer 缓存中、对齐到关键帧 `anchor`，再把 `dump-cache` 输出写到 `pipe`。`format` 为 `mkv`（默认）或 `ts`。
- `readAudio {job,anchor?}` 一次性消费预读任务，返回 `{text,language,pivot,seconds,segments}`，`segments` 使用影片绝对时间。缓存模式必须传 `anchor`；本机模式不用。FFmpeg 只接受已选本机文件或管道中字节，缓存模式不允许打开文件或远端地址。取消预读用 `cancelAudio {job}` 或通用 `cancel`。

## 离线复测

```powershell
pwsh -File next/media/Test-Offline.ps1 -Mpv
pwsh -File next/media/Test-Protocol.ps1
```

两条命令默认使用 `artifacts/win3-media/publish/`，也可用 `-MediaFolder` 指向完整便携包的 `media/`。第一条先跑清单与容器反例、Windows AMSI、回环 Range、隔离的两个本机 BT 节点、跳读、附件不落盘和关停清理；再生成短无声音画，跑独立 FFmpeg 的本机、缓存、失败和取消路径。`-Mpv` 实际调用无窗口 libmpv 的 `dump-cache`，不带它就用本机管道写入离线夹具。当前用户专用管道需要正常 Windows 用户权限。

第二条实际调用本地英中模型、Whisper、WASAPI 进程捕获的启动/停止及 stdin EOF。测试不会打开真实公网种群，不向扬声器输出声音，也不把本机音频发送给任何网络服务。
