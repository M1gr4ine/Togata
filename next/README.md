# Togata Next · Windows x64

这版从空客户端开始写，和仓库根目录的 Togata 2.0 并排运行。入口是 `outputs/Togata-Next/Togata.exe`。下载包要解压整个目录。第一次用、迁移、选片、放映和快捷键见[使用说明](使用说明.md)。

## 分工

| 目录 | 运行时负责什么 |
|---|---|
| `lib/ui`、`lib/catalog` | Flutter Windows 界面、搜索与片库、片源、版本选择、设置。片库和 BT 索引分开加载。 |
| `lib/player`、`windows` | Dart 播放会话和 libmpv FFI；Win32 负责窗口、拖放、DPAPI 与 D3D 视频子窗口。视频不经过 Dart 逐帧拷贝。 |
| [stream](stream/README.md) | Rust 进程 `togata-stream.exe`：网络媒体探测、MP4 Range、HLS、字幕及预读。 |
| [media](media/README.md) | 按需启动的自包含 .NET 10 进程 `media/Togata.Media.exe`：MonoTorrent、AMSI、Bergamot、Whisper、WASAPI 与 FFmpeg 音轨预读。 |
| `lib/profile.dart`、`lib/update.dart` | 独立资料目录、按项导入 2.0、更新校验与并排解包。 |
| `bench` | 两代的对照工具。只有实验基线引用旧播放器和流媒体源码，不进入交付目录。 |

发行包复用随仓库提供的影片资料、头像、图标、字体、播放器二进制和模型，不调用 2.0 应用或它的业务程序集。这个实验能单独衡量替换 MP4 中继的收益；整机结果还包含 UI、加载时机和调度变化，不能据此推算一次纯 Rust 改写的收益。

## 构建

在仓库根目录打开 PowerShell 7。使用 Windows x64、MSVC x64 和 Windows SDK（含 C++/WinRT）、Flutter Windows、Rust stable MSVC、.NET 10 SDK、Python 3。实测工具链为 Flutter 3.50.4、Dart 3.14.4、.NET SDK 10.0.405。先启用 x64 开发者环境，或把 `TOGATA_VC_SETUP` 指向 x64 环境批处理。脚本优先查找仓库里的 `.tools/flutter`、`.tools/dotnet`，否则用环境里的 SDK。首次运行需可下载依赖并已缓存 Windows Flutter 引擎。

```powershell
# 初次构建会按仓库固定版本准备 libmpv、FFmpeg 和模型。
./next/build.ps1
# 已有完整依赖缓存时改用 ./next/build.ps1 -Offline
./next/package.ps1
```

`-ClientOnly` 只重建 Dart/Flutter 与 Windows 窗口，`-SkipClient` 只刷新两个服务；都用于已有完整目录。便携包和摘要在 `outputs/Togata-Next-Windows-x64`。打包脚本会用正式更新解包逻辑检查目录、版本与 PE 架构，再逐个文件和构建目录比 SHA-256。打包不会发布版本、安装快捷方式或覆盖 2.0。

## 复测

先构建完整版，再在同一终端执行。Flutter 测试里的播放用例动态加载实际的 Windows libmpv；原生专项只连接本机测试节点或使用本地输入。Windows 音频进程回环、AMSI、Vulkan 和私有管道要在支持这些能力的桌面会话中测试。

```powershell
$env:PUB_CACHE = Join-Path $PWD '.tools/pub-cache'
Push-Location next
try {
    dart analyze lib bench test tool
    flutter test --no-pub --reporter expanded test tool/screening_test.dart
} finally { Pop-Location }
cargo test --locked --manifest-path next/stream/Cargo.toml --target-dir artifacts/win3-stream
cargo test --locked --features fixture --manifest-path next/stream/Cargo.toml --target-dir artifacts/win3-stream
./next/media/Test-Offline.ps1 -MediaFolder outputs/Togata-Next/media -Mpv
./next/media/Test-Protocol.ps1 -MediaFolder outputs/Togata-Next/media
```

## 新旧对照

两边都在仓库根目录构建，旧版保留 ReadyToRun。不要用调试版替代。窗口测试要求交互式 Windows 桌面、D3D11VA 硬解和 Windows Graphics Capture。每次使用新的实验名；换版本、引擎或样片后重新测。

```powershell
./tools/Build-Windows.ps1 -Test -SkipDesktopShortcut -Folder Togata-Baseline
./next/build.ps1
$run = Get-Date -Format 'yyyyMMdd-HHmmss'
./next/bench/compare.ps1 -Generate -Run $run -Rounds 20
python -B next/bench/report.py "outputs/Togata-AB/$run"
```

- `-Generate` 在 `_work/win3/seek-samples` 生成无声测试图、Range 文件和 HLS 分片。两边共用同一份输入，记录 SHA-256。实验专用 Rust 构建放在 `artifacts/win3-measure`，不替换发行包。
- 可分段运行 `-Stage Build,Catalog,Control,Seek,Stall` 和 `-Stage Window`；只在第一次加 `-Generate`。两段用同一个实验名、相同偶数轮次和未改动的输入。完整缓存可加 `-Offline`。
- 不方便反复启动窗口时，只跑第一段，用 `python -B next/bench/report.py "outputs/Togata-AB/$run" --no-window` 汇总。这会排除整个窗口组，其他四组仍要跑齐。默认报告仍会拒绝缺少完整窗口数据的实验。
- `Catalog` 核对数量和全集 BT 匹配摘要；`Control` 固定旧播放器与上游服务，单独替换 MP4 中继；`Seek`、`Stall` 用各自的播放控制，验证定位精度和过期请求处理。
- `Window` 交替启动真实应用，给每次启动单独的资料目录。只抓本次进程的窗口，不抓桌面。每对核对像素尺寸、DPI，视频还核对硬解、播放进度和丢帧。测到两次启动落在不同缩放的屏幕时，保留原记录，按同一顺序补齐同尺寸样本。
- 输出为 `outputs/Togata-AB/<实验名>/summary.md`、`measurements.csv`、`inputs.csv` 和原始记录。报告会拒绝缺轮、重复轮、输出不匹配、定位偏差超限或未硬解的数据。实测结果见[本机对照](bench/RESULTS.md)。
