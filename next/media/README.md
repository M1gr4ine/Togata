# Togata.Media

Windows 版按需启动此独立进程处理 BT。普通片源与字幕翻译由播放器和上层服务负责。BT 使用 MonoTorrent，不依赖旧版应用或业务程序集。

## 构建

`next/build.ps1` 将该项目发布为自包含的 Windows x64 程序，并放进发行目录的 `media/`。保留整个目录和随包许可。

单独构建可使用仓库内的 .NET 10 SDK 和 NuGet 缓存。

```powershell
$env:NUGET_PACKAGES = "$PWD/.tools/packages"
$env:DOTNET_CLI_HOME = "$PWD/.tools/dotnet-home"
.tools/dotnet/dotnet.exe publish next/media/Togata.Media.csproj -c Release --artifacts-path artifacts/win3-media --output artifacts/win3-media/publish
```

## 进程协议

stdin 和 stdout 使用 UTF-8 NDJSON，每行一个请求或事件。请求含整数 `id` 和字符串 `op`。响应为 `{id,result}` 或 `{id,error}`，并发响应通过 `id` 匹配。`btProgress` 是事件。日志写入 stderr。`cancel {request}` 取消正在处理的请求。关闭 stdin 停止所有会话。`shutdown` 的响应确认收到请求，进程退出后清理完成。

- `btOpen {input,folder,probe,metadata?,directory?}` 返回 `{stream,url,name,bytes}`。`directory` 用于已授权的目录哈希，`metadata` 为最多 2 MiB 的预取清单 Base64。
- `btStats {stream}` 读取节点、接收速度、分片和等待信息。确认播放或核验通过后调用 `btKeep {stream}`，退出放映时调用 `btClose {stream}`。
- 缓存外跳转前调用 `btSeekArm {stream}`。收到对应的播放器 SEEK 事件后，以返回的非空 `ticket` 调用 `btSeek {stream,ticket}`。缓存命中或范围未知时不发中断。过期票据不会断开已经接管的新读取。

## 离线复测

```powershell
pwsh -File next/media/Test-Offline.ps1 -MediaFolder artifacts/win3-media/publish
```

测试覆盖种子清单和容器检查、Windows AMSI、本机回环 Range、隔离的两个本机 BT 节点、随机跳读、附件不落盘、取消与清理，以及进程协议和退出。测试不会连接公网 BT 节点。只有 Windows 环境运行 AMSI 和本机节点集成检查。
