# Togata 3.1.0 · 构建与测试

四个平台共用根目录下的 Flutter 项目。先看[使用说明](使用说明.md)，再按目标平台准备工具链。Windows 使用 `outputs/Togata/Togata.exe`，Android 输出 `outputs/Togata-Android.apk`。苹果两端的构建入口见 [iOS 和 macOS](#ios-和-macos)。

## 分工

| 目录 | 用途 |
|---|---|
| `lib/ui`、`lib/catalog` | Flutter Windows 界面、搜索与片库、片源、版本选择、设置。片库和 BT 索引分开加载。 |
| [手机端](lib/mobile/)、[Android](android/) | 手机片库、libmpv 播放与静音核验；Android 提供 Surface、MediaCodec、音频焦点和系统网络。 |
| `ios`、`macos` | iOS 从 `lib/main_ios.dart` 进入同一套手机界面；macOS 从 `lib/main.dart` 进入同一套桌面界面。两端用 libmpv 输出 Flutter 纹理。 |
| [共享传输](stream/core/)、[Dart FFI](lib/transport.dart) | 四端共用 V1 磁力传输、清单检查、正片缓存和拖动。Android 和 iOS 还通过它调用 Rust 媒体中继。字节只走本机带随机令牌的 HTTP 地址。 |
| `lib/player`、`windows` | Dart 播放会话和 libmpv FFI；Win32 负责窗口、拖放、DPAPI 与 D3D 视频子窗口。视频不经过 Dart 逐帧拷贝。 |
| [中继](stream/README.md) | 桌面由独立进程处理探测、Range、HLS、字幕及预读；手机复用 Rust 库的地址校验、网络、缓存和回环服务。 |
| [Windows 兼容服务](media/README.md) | 自包含 .NET 10 进程负责本地种子、V2（含混合磁力） 和严格流量核验。两条 Windows BT 路径都必须通过 AMSI 扫描。 |
| `lib/profile.dart`、`lib/update.dart` | 独立资料目录、按项导入 2.0、更新校验与并排解包。 |
| `test` | Flutter 默认测试目录。依赖 Windows 播放组件的测试单独运行，见[复测](#复测)。 |
| `tool` | 构建、打包和播放检查脚本。片库采集与校验脚本放在 `tool/catalog`，从仓库根目录运行。 |
| `bench` | 离线样片、可独立运行的测试工具与历史对照结果，不进入交付目录。 |

构建和运行均无需本地翻译模型。四端原创程序代码采用 [GPL-3.0-only](LICENSE)，依赖和资源按各自的许可随包提供。

## 网络加速

Windows 的「片源与设置 → 片源 → 网络加速」提供内置分组、单站覆盖和独立的「其他 HLS」开关，详见[线路与读数](使用说明.md#网络加速)。Android 在「我的」启用在线海报后可以设置海报线路。默认不启用额外的直连测试。

- 片库请求按实际代理地址复用连接池，系统返回直连时可共用已有直连连接。Windows 静态配置保留 5 秒，同批 PAC 请求逐个按完整 URL 判断。保存规则会重置片库连接池和读数，保留有效的海报缓存。
- 自动择优使用同站不同请求比较响应头时间。内置站点的直连优选最多同时建两条 TCP 连接，只有胜出的地址进行原域名 TLS 校验。校验成功的地址在后续解析仍包含它时优先使用，最长 5 分钟。仅对这些直连复用全部为公网地址的短期解析结果，最长 30 秒。
- [媒体中继](stream/README.md)独立选线。未列出的 HLS 播放域名默认沿用系统，片源 API 的直连规则不会自动扩展到这些域名。不会改写系统 Hosts、安装证书或修改系统代理。

连接复用参考 [Kazumi 的客户端工厂](https://github.com/Predidit/Kazumi/blob/2378aa6104338b9a68ff518732d08178467eb6ca/lib/request/core/dio_factory.dart)，地址优选参考 [SteamCommunity 302 的 CDN 优选说明](https://www.dogfight360.com/blog/knowledge-base/steamcommunity_302_13_manual/?noamp=mobile)。Togata 仅在应用内使用当前域名自己的解析结果。

## Windows 构建

在仓库根目录打开 PowerShell 7。使用 Windows x64、MSVC x64 和 Windows SDK（含 C++/WinRT）、Flutter Windows、Rust stable MSVC、.NET 10 SDK、Python 3。实测工具链为 Flutter 3.50.4、Dart 3.14.4、.NET SDK 10.0.405。先启用 x64 开发者环境，或把 `TOGATA_VC_SETUP` 指向 x64 环境批处理。脚本优先查找仓库里的 `.tools/flutter`、`.tools/dotnet`，否则用环境里的 SDK。首次运行需可下载依赖并已缓存 Windows Flutter 引擎。

```powershell
# 初次构建会按仓库固定版本准备 libmpv。
./build.ps1
# 已有完整依赖缓存时改用 ./build.ps1 -Offline
./package.ps1
```

`-ClientOnly` 只重建 Dart/Flutter 与 Windows 窗口，`-SkipClient` 只刷新中继、共享核心和兼容服务；都用于已有完整目录。便携包和摘要在 `outputs/Togata-Windows-x64`。打包脚本会用正式更新解包逻辑检查目录、版本与 PE 架构，再逐个文件和构建目录比 SHA-256。打包仅生成本地文件。

完整构建会把 .NET 运行时许可和 Windows 目标的 Rust 依赖声明写入 `licenses`。后者由 `tool/rust_notices.py` 根据已锁定的依赖和本地 Cargo 缓存生成，使用 Python 3.9 或更高版本。

## Android 构建

在仓库根目录打开 PowerShell 7，准备 Flutter SDK、Java 17 或 21、Android SDK 35（含 Build Tools 35.0.0）与 Gradle 8.11.1。脚本优先使用 `.tools/flutter` 和 `.tools/next-android` 中已准备的工具、SDK 与 Gradle 缓存，也可使用配置好的环境工具。首次运行 `flutter precache --android`，再执行 `./build-android.ps1` 拉取依赖。Android 播放库与 SHA-256 固定在 [mpv.lock.json](android/mpv.lock.json)，证书校验库在 [media.lock.json](android/media.lock.json)。

传输核心需要 Rust stable MSVC、Python 3.9+ 和 Android NDK r30。设置 `ANDROID_NDK_ROOT` 或把 NDK 解压到 `.tools/android-ndk-r30`。从 x64 开发者环境执行：

```powershell
rustup target add aarch64-linux-android x86_64-linux-android
pwsh -File tool/build-android-core.ps1
pwsh -File tool/prepare-android-mpv.ps1
```

这两步不签名、不生成应用包。第一步编译双 ABI 传输核心，第二步只从锁定的 mpv-android 归档提取原生库，核对归档和各库散列、架构与 16 KiB 对齐。归档缓存到 `.tools/android-mpv`，已有缓存可加 `-Offline`。完整构建会自动执行这两步。JNI 为 FFmpeg 注册 JavaVM 和应用 Context，在播放期间保留 Surface 引用，另负责系统证书、VPN 路由和切网通知。

签名时，脚本从 `.tools/android/togata.p12` 和 `.tools/android/togata.pass` 读取本地 PKCS#12 密钥库和对应的口令文件。独立构建请用自己的签名，签名材料不要提交到仓库。缓存和签名文件就绪后执行以下命令。

```powershell
./build-android.ps1 -Offline
```

安装包使用应用 ID `app.togata`，最低 Android 8.0，支持 arm64-v8a 和 x86_64。脚本通过 apksigner 检查签名，并核对应用 ID、版本、入口和两种 ABI 的本机库。依赖清单和许可证在 APK 的 `assets` 目录内。

要让[手机内更新](使用说明.md#手机内更新)识别新版，发布时用 `v主.次.补丁` 正式标签，APK 的 `versionName` 与去掉 `v` 的标签一致，`versionCode` 比上一版高，并使用同一签名。同步修改 `android/build.gradle` 和 `build-android.ps1` 的版本检查。GitHub Release 里同时上传 `Togata-Android.apk` 和 `SHA256SUMS.txt`。Windows 打包脚本只生成 ZIP 的校验行，发布前把 APK 的 SHA-256 也写进同一份清单，摘要与文件名之间留两个半角空格。

## iOS 和 macOS

在 Mac 上准备完整 Xcode、Flutter 3.50.4、rustup stable、Python 3.9+。两个脚本都会准备资源、检查依赖锁和生成第三方授权。首次构建要联网下载依赖。

| 目标 | 从仓库根目录执行 | 结果 |
|---|---|---|
| iOS 15+ 模拟器 | `bash build-ios.sh simulator` | `build/ios/iphonesimulator/Runner.app`。打开 `ios/Runner.xcworkspace`，选 iPhone 模拟器跑 RunnerTests，检查片库、快捷打开、随包视频核验和播放。 |
| iOS 真机包 | `bash build-ios.sh device` | `outputs/Togata-iOS.ipa`，未签名，不能直接装到 iPhone。 |
| macOS | 先 `brew install mpv ffmpeg`，再 `bash build-macos.sh`，用 `bash macos/smoke.sh` 检查出画 | `outputs/Togata.app`，本机架构、本地签名，运行时也需要匹配的 Homebrew libmpv。FFmpeg 命令只用于复测。 |

[Apple builds](.github/workflows/apple.yml) 只有手动触发入口。选 `ios`、`macos` 或 `both`，通过测试后把未签名 IPA、Mac ZIP 放到本次运行的 Artifacts，不创建 Release。ARM 构建机排队超时时，可以单选 `ios` 并勾选「iOS 改用 Intel Mac 构建机」。这只改变构建机和模拟器架构，真机包仍为 ARM64，macOS 任务不受影响。

两端检查更新都跳到正式版发布页；发布时文件名为 `Togata-iOS.ipa` 和 `Togata-macOS.zip`，摘要沿用同一份 `SHA256SUMS.txt`。

本地验证 BT 用 `TOGATA_TEST_FFMPEG="$(command -v ffmpeg)" cargo test --locked --lib --manifest-path stream/core/Cargo.toml`。测试用随包 MP4 在本机做种，关闭 DHT 和公网 Tracker，检查磁力取清单、跨分片跳读、解码和退出断开。

## 复测

以下命令从 Windows 完整构建的根目录执行。播放测试动态加载 Windows libmpv。用 `./tool/engine-prepare.ps1 -WithFfmpeg` 准备生成测试素材的 FFmpeg，或把 `TOGATA_TEST_FFMPEG` 指向已有的可执行文件。发行包不需要单独的 ffmpeg.exe。字幕测试使用模拟服务和本机回环，无需真实密钥。

```powershell
$env:PUB_CACHE = Join-Path $PWD '.tools/pub-cache'
dart analyze lib bench test tool
$env:TOGATA_TEST_MPV_DLL = (Resolve-Path 'outputs/Togata/libmpv-2.dll').Path
flutter test --no-pub --reporter expanded test tool/screening_test.dart tool/android_playback_test.dart
cargo test --locked --manifest-path stream/Cargo.toml --target-dir artifacts/win3-stream
cargo test --locked --features fixture --manifest-path stream/Cargo.toml --target-dir artifacts/win3-stream
cargo test --locked --lib --manifest-path stream/core/Cargo.toml --target-dir artifacts/bt-check
./media/Test-Offline.ps1 -MediaFolder outputs/Togata/media
```

Android 运行 `python android/test/relay_android.py` 检查本地目录、回环地址和 VPN 路由。需要 Android 35 SDK 和 `.tools/android-framework/{jars,sdk}` 中的 Robolectric。上面的 Flutter 测试使用真实 Windows libmpv 和模拟的 Android 系统通道；Rust 测试覆盖 Range、HLS 和本机做种。真机播放另查首帧、`hwdec-current`、切后台暂停、音频焦点恢复和拖动。核验使用无声无窗口的独立 libmpv，不占用播放的硬解会话。

## 历史对照

[历史测量结果](bench/RESULTS.md)保留了实验环境和两代客户端的对照数据。当前的片库和定位测试位于 `bench`，媒体中继测试步骤见[中继说明](stream/README.md)。
