# Togata 3.0.0 · 构建与测试

Windows 入口是 `outputs/Togata-Next/Togata.exe`，可与 2.0 并排运行。下载包要解压整个目录。第一次用、迁移、选片、放映和快捷键见[使用说明](使用说明.md)。Android 开发前端使用单独包名，与 2.0 并存。

## 分工

| 目录 | 运行时负责什么 |
|---|---|
| `lib/ui`、`lib/catalog` | Flutter Windows 界面、搜索与片库、片源、版本选择、设置。片库和 BT 索引分开加载。 |
| `lib/mobile`、`platform/android` | Android 开发前端、目录与系统播放器接口。 |
| `lib/player`、`windows` | Dart 播放会话和 libmpv FFI；Win32 负责窗口、拖放、DPAPI 与 D3D 视频子窗口。视频不经过 Dart 逐帧拷贝。 |
| [stream](stream/README.md) | Rust 进程 `togata-stream.exe`：网络媒体探测、MP4 Range、HLS、字幕及预读。 |
| [media](media/README.md) | 自包含 .NET 10 进程 `media/Togata.Media.exe` 按需启动，负责 MonoTorrent 传输和 AMSI 扫描。 |
| `lib/profile.dart`、`lib/update.dart` | 独立资料目录、按项导入 2.0、更新校验与并排解包。 |
| `bench` | 两代的对照工具。实验基线从独立旧版检出读取播放器和流媒体源码，不进入交付目录。 |

发行包复用影片资料、头像、图标、字体和播放器二进制，不调用 2.0 应用或它的业务程序集。Windows 仅通过用户选择的 API 预译文字字幕。构建和运行均无需本地模型。MP4 中继实验单独衡量网络变化，整机结果还包含 UI、加载时机和调度变化。

## 网络加速

Windows 的「片源与设置 → 片源 → 网络加速」提供内置分组、单站覆盖和独立的「其他 HLS」开关，详见[线路与读数](使用说明.md#网络加速)。Android 开发版在「我的」启用在线海报后可以设置海报线路，系统播放器自行联网。默认不启用额外的直连测试。

- 片库请求按实际代理地址复用连接池，系统返回直连时可共用已有直连连接。Windows 静态配置保留 5 秒，同批 PAC 请求逐个按完整 URL 判断。保存规则会重置片库连接池和读数，保留有效的海报缓存。
- 自动择优使用同站不同请求比较响应头时间。内置站点的直连优选最多同时建两条 TCP 连接，只有胜出的地址进行原域名 TLS 校验。校验成功的地址在后续解析仍包含它时优先使用，最长 5 分钟。仅对这些直连复用全部为公网地址的短期解析结果，最长 30 秒。
- [媒体中继](stream/README.md)独立选线。未列出的 HLS 播放域名默认沿用系统，片源 API 的直连规则不会自动扩展到这些域名。不会改写系统 Hosts、安装证书或修改系统代理。

连接复用参考 [Kazumi 的客户端工厂](https://github.com/Predidit/Kazumi/blob/2378aa6104338b9a68ff518732d08178467eb6ca/lib/request/core/dio_factory.dart)，地址优选参考 [SteamCommunity 302 的 CDN 优选说明](https://www.dogfight360.com/blog/knowledge-base/steamcommunity_302_13_manual/?noamp=mobile)。Togata 仅在应用内使用当前域名自己的解析结果。

## 构建

在仓库根目录打开 PowerShell 7。使用 Windows x64、MSVC x64 和 Windows SDK（含 C++/WinRT）、Flutter Windows、Rust stable MSVC、.NET 10 SDK、Python 3。实测工具链为 Flutter 3.50.4、Dart 3.14.4、.NET SDK 10.0.405。先启用 x64 开发者环境，或把 `TOGATA_VC_SETUP` 指向 x64 环境批处理。脚本优先查找仓库里的 `.tools/flutter`、`.tools/dotnet`，否则用环境里的 SDK。首次运行需可下载依赖并已缓存 Windows Flutter 引擎。

```powershell
# 初次构建会按仓库固定版本准备 libmpv。
./next/build.ps1
# 已有完整依赖缓存时改用 ./next/build.ps1 -Offline
./next/package.ps1
```

`-ClientOnly` 只重建 Dart/Flutter 与 Windows 窗口，`-SkipClient` 只刷新两个服务；都用于已有完整目录。便携包和摘要在 `outputs/Togata-Next-Windows-x64`。打包脚本会用正式更新解包逻辑检查目录、版本与 PE 架构，再逐个文件和构建目录比 SHA-256。打包不会发布版本、安装快捷方式或覆盖 2.0。

完整构建会把 .NET 运行时许可和 Windows 目标的 Rust 依赖声明写入 `licenses`。后者由 `tool/rust_notices.py` 根据已锁定的依赖和本地 Cargo 缓存生成，使用 Python 3.9 或更高版本。

### Android 开发包

准备 Flutter SDK、Java 17 或 21、Android SDK 35（含 Build Tools 35.0.0）与 Gradle 8.11.1。脚本优先使用 `.tools/flutter` 和 `.tools/next-android` 中已准备的工具、SDK 与 Gradle 缓存，也可使用配置好的环境工具。首次运行 `flutter precache --android`，再执行 `./next/build-android.ps1` 拉取依赖。安装 LLVM 或 Rust 工具链后，脚本会用 objcopy 去掉引擎调试符号以减小安装包。缓存齐全后在仓库根目录执行。

```powershell
./next/build-android.ps1 -Offline
```

产物是 `outputs/Togata-Next-Android.apk`，包名 `app.togata.next`，采用调试签名，可与 2.0 共存。支持 Android 8.0 及以上的 arm64-v8a、x86_64。开发包支持片库浏览、搜索、想看和通过系统播放器打开符合条件的 HTTPS 直链或随附视频。BT 目录仅浏览，尚不支持 BT 播放、HLS 核验、API 字幕预译及续播。设备上需要可处理该视频的播放器。

## 复测

先构建完整版，再在同一终端执行。播放测试动态加载 Windows libmpv。用 `./tools/engine-prepare.ps1 -WithFfmpeg` 准备生成测试素材的 FFmpeg，或把 `TOGATA_TEST_FFMPEG` 指向已有的可执行文件。发行包不需要单独的 ffmpeg.exe。字幕测试使用模拟服务和本机回环，无需真实密钥。

```powershell
$env:PUB_CACHE = Join-Path $PWD '.tools/pub-cache'
Push-Location next
try {
    dart analyze lib bench test tool
    flutter test --no-pub --reporter expanded test tool/screening_test.dart
} finally { Pop-Location }
cargo test --locked --manifest-path next/stream/Cargo.toml --target-dir artifacts/win3-stream
cargo test --locked --features fixture --manifest-path next/stream/Cargo.toml --target-dir artifacts/win3-stream
./next/media/Test-Offline.ps1 -MediaFolder outputs/Togata-Next/media
```

## 新旧对照

先将历史提交 `b3ca9cb` 检出到独立目录，并在那里构建 2.0 Release 和旧版基准程序。旧版保留 ReadyToRun。窗口测试要求交互式 Windows 桌面、D3D11VA 硬解和 Windows Graphics Capture。每次使用新的实验名，换版本、引擎或样片后重新测。

```powershell
git clone https://github.com/M1gr4ine/Togata.git ../Togata-2-baseline
git -C ../Togata-2-baseline checkout --detach b3ca9cb
$legacy = (Resolve-Path '../Togata-2-baseline').Path
Push-Location $legacy
try { ./tools/Build-Windows.ps1 -Test -SkipDesktopShortcut -Folder Togata-Baseline }
finally { Pop-Location }
./next/build.ps1
$run = Get-Date -Format 'yyyyMMdd-HHmmss'
./next/bench/compare.ps1 -LegacyRoot $legacy -Generate -Run $run -Rounds 20
python -B next/bench/report.py "outputs/Togata-AB/$run"
```

- `-Generate` 在 `_work/win3/seek-samples` 生成无声测试图、Range 文件和 HLS 分片。两边共用同一份输入，记录 SHA-256。实验专用 Rust 构建放在 `artifacts/win3-measure`，不替换发行包。
- 可分段运行 `-Stage Build,Catalog,Control,Seek,Stall` 和 `-Stage Window`，只在第一次加 `-Generate`。两段使用同一个 `-LegacyRoot`、实验名、偶数轮次和未改动的输入。完整缓存可加 `-Offline`。
- 不方便反复启动窗口时，只跑第一段，用 `python -B next/bench/report.py "outputs/Togata-AB/$run" --no-window` 汇总。这会排除整个窗口组，其他四组仍要跑齐。默认报告仍会拒绝缺少完整窗口数据的实验。
- `Catalog` 核对数量和全集 BT 匹配摘要；`Control` 固定旧播放器与上游服务，单独替换 MP4 中继；`Seek`、`Stall` 用各自的播放控制，验证定位精度和过期请求处理。
- `Window` 交替启动真实应用，给每次启动单独的资料目录。只抓本次进程的窗口，不抓桌面。每对核对像素尺寸、DPI，视频还核对硬解、播放进度和丢帧。测到两次启动落在不同缩放的屏幕时，保留原记录，按同一顺序补齐同尺寸样本。
- 输出为 `outputs/Togata-AB/<实验名>/summary.md`、`measurements.csv`、`inputs.csv` 和原始记录。报告会拒绝缺轮、重复轮、输出不匹配、定位偏差超限或未硬解的数据。实测结果见[本机对照](bench/RESULTS.md)。
