# Togata · 构建与测试

> 本文对应 Togata 3.2.2 的源码与构建流程。Windows 旧版安装目录不能用于验证新包结构，首次升级请按[手动迁移](使用说明.md#首次迁移)操作。

四个平台共用根目录下的 Flutter 项目。先看[使用说明](使用说明.md)，再按目标平台准备工具链。Windows 默认输出 `outputs/Togata/Togata.exe`，Android 输出 `outputs/Togata-Android-arm64-v8a.apk` 和 `outputs/Togata-Android-x86_64.apk`。苹果两端的构建入口见 [iOS 和 macOS](#ios-和-macos)。

## 分工

| 目录 | 用途 |
|---|---|
| [桌面入口](lib/main.dart)、[片库与放映](lib/ui/) | Windows 和 macOS 共用桌面界面。`lib/desk.dart` 管理中继进程和 BT 传输，`lib/player/` 负责播放、换线和字幕。Windows 在 `windows/runner.cpp` 管理 D3D 子窗口，macOS 在 `macos/Runner/Desktop.m` 使用 Flutter 纹理。 |
| [手机端](lib/mobile/) | [Android](lib/main_android.dart) 与 [iOS](lib/main_ios.dart) 都通过 `mobile/bootstrap.dart` 启动。导入、画质、网络、留影和字幕分别见 `imports.dart`、`quality.dart`、`network_settings.dart`、`frames.dart` 和 `subtitle_session.dart`。 |
| [Android 原生通道](android/src/main/java/app/togata/next/)、[iOS 原生通道](ios/Runner/) | Android 从 `android_mpv.dart` 调用 libmpv，`android_probe.dart` 负责静音核验。iOS 由 `MobilePlayer.swift` 和 `MediaProbe.swift` 处理播放及核验。 |
| [共享传输](stream/core/)、[Dart FFI](lib/transport.dart) | 四端的 V1、V2 和混合磁力、本地种子、BT 核验与按需读取都走 Rust。Windows 加载 `media/togata_core.dll`，Android 加载 `libtogata_core.so`，苹果两端静态链接 `libtogata_core.a`。Windows 的种子与媒体数据仍需经过 AMSI 检查。 |
| [中继](stream/README.md) | 桌面运行随包的 `togata-stream.exe` 或 `togata-stream`，处理普通媒体探测、Range、HLS、字幕与预读。手机在共享库中调用进程内中继，播放器读取带会话令牌的回环地址。 |
| [片库](lib/catalog/)、[迁移](lib/portable/)、[同步](lib/sync/)、[听译](lib/speech/) | 四端共用片库和搜索。迁移翻译配置与同步观看资料分开。字幕翻译只发文字，听译默认关闭，每次开启需先确认音频发送范围。 |
| `lib/profile.dart`、`lib/update.dart` | 独立资料目录、观看记录、更新校验与并排解包。 |
| `test` | Flutter 默认测试目录。依赖 Windows 播放组件的测试单独运行，见[复测](#复测)。 |
| `tool` | 构建、打包和播放检查脚本。片库采集与校验脚本放在 `tool/catalog`，从仓库根目录运行。 |
| `bench` | 离线样片、可独立运行的测试工具与历史对照结果，不进入交付目录。 |

构建和运行均无需本地翻译模型。四端原创程序代码采用 [GPL-3.0-only](LICENSE)，依赖和资源按各自的许可随包提供。

## 网络加速

桌面从「片源与设置 → 片源 → 网络加速」进入，手机从「我的 → 网络加速」进入。两端都能按分组、域名或「其他 HLS」选线，详见[线路与读数](使用说明.md#网络加速)。直连测试由用户手动触发。

- 片库请求按实际代理地址复用连接池，系统返回直连时可共用已有直连连接。Windows 静态配置保留 5 秒，同批 PAC 请求逐个按完整 URL 判断。保存规则会重置片库连接池和读数，保留有效的海报缓存。
- 自动择优使用同站不同请求比较响应头时间。内置站点的直连优选最多同时建两条 TCP 连接，只有胜出的地址进行原域名 TLS 校验。校验成功的地址在后续解析仍包含它时优先使用，最长 5 分钟。仅对这些直连复用全部为公网地址的短期解析结果，最长 30 秒。
- [媒体中继](stream/README.md)独立选线。未列出的 HLS 播放域名默认沿用系统，片源 API 的直连规则不会自动扩展到这些域名。不会改写系统 Hosts、安装证书或修改系统代理。

连接复用参考 [Kazumi 的客户端工厂](https://github.com/Predidit/Kazumi/blob/2378aa6104338b9a68ff518732d08178467eb6ca/lib/request/core/dio_factory.dart)，地址优选参考 [SteamCommunity 302 的 CDN 优选说明](https://www.dogfight360.com/blog/knowledge-base/steamcommunity_302_13_manual/?noamp=mobile)。Togata 仅在应用内使用当前域名自己的解析结果。

## Cloudflare 同步服务地址

构建四端客户端时，可用 `TOGATA_SYNC_ORIGIN` 预填已部署的 HTTPS `workers.dev` 服务地址。把示例替换成自己的 Worker 地址，再运行对应平台的构建脚本。

```powershell
$env:TOGATA_SYNC_ORIGIN = 'https://togata-sync.example.workers.dev'
```

```bash
export TOGATA_SYNC_ORIGIN='https://togata-sync.example.workers.dev'
```

设置地址后，桌面首次选择「跨设备同步 → Cloudflare」会自动生成独立空间的配对配置、配对码和二维码。未设置时，可在桌面手动填写已部署的服务地址并创建空间。手机扫码会读取二维码内的服务地址和配对码，也可手动输入两项配置。

通过 [Apple builds](.github/workflows/apple.yml) 构建时，可用同名的 GitHub 仓库变量预填地址。

## Windows 构建

在仓库根目录打开 PowerShell 7。使用 Windows x64、MSVC x64 和 Windows SDK（含 C++/WinRT）、Flutter Windows、Rust stable MSVC 和 Python 3.9+。本地工具链为 Flutter 3.50.4、Dart 3.14.4 和 Rust 1.95。先启用 x64 开发者环境，或把 `TOGATA_VC_SETUP` 指向 x64 环境批处理。脚本优先使用 `.tools/flutter`，否则读取 `FLUTTER_ROOT` 或 PATH。确保 `cargo`、`rustc` 和 `python` 在 PATH 中，保留 [librqbit 本地修改](stream/vendor/librqbit-8.1.1/TOGATA.md)。首次构建需能下载依赖并准备好 Windows Flutter 引擎。

若 `outputs/Togata` 已经是旧版，**另选一个全新目录**。以下示例用 `Togata-Rust`，构建、测试和打包使用同一目录。全新仓库也可同时省略两处 `-Folder` 使用默认目录。

```powershell
# 初次构建会按仓库固定版本准备 libmpv。已有完整缓存时可加 -Offline。
./build.ps1 -Folder Togata-Rust
./package.ps1 -Folder Togata-Rust
```

- `-ClientOnly` 只重建 Dart/Flutter 与窗口，`-SkipClient` 只刷新 Rust 中继、核心及对应许可。两者都要求已有完整的新结构目录，首次迁移请完整构建。[共用预检](windows/bundle.ps1)会拒绝旧组件、异常链接或混入的个人资料，不会清理旧目录。程序旁的 `userdata` 与 `userdata.path` 不进入 ZIP。
- Windows 和 Android 通过 [stage-content.ps1](tool/stage-content.ps1) 复制片库索引、标识与许可。正式包不带演示视频。播放测试使用独立的 [3 秒彩条样片](test/fixtures/probe.mp4) 或由 FFmpeg 临时生成的视频。
- `media/` 只放供 FFI 加载的 `togata_core.dll`。随包保留 GPL、Flutter、libmpv 和 FFmpeg 许可及 Flutter 的 `NOTICES.Z`。[许可脚本](tool/rust_notices.py)按锁定依赖、本地 Cargo 缓存及 `stream/vendor/` 中的源码分别生成 `licenses/Rust-THIRD-PARTY-NOTICES.txt` 和 `licenses/Core-NOTICES.txt`。
- ZIP 和摘要写入 `outputs/Togata-Windows-x64`。[整包检查](tool/package_check.dart)调用[正式更新器](lib/update.dart)解压到新目录，检查路径、文件清单、许可、产品版本和 PE x64 架构，再与构建目录逐个文件核对名称及 SHA-256。打包不发布。
- 旧版 Windows 更新器会拒绝缺少旧组件或随附片单的 ZIP。首次切换按[手动迁移](使用说明.md#首次迁移)操作，不得用占位文件拼出旧格式。以后发布时，确保 `windows/app.rc` 的产品版本与 `lib/update.dart` 的 `desktopVersion` 及正式标签一致。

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

两个安装包使用相同签名和应用 ID `app.togata`，最低 Android 8.0。每个 APK 仅包含文件名对应架构的原生库。脚本通过 apksigner 检查签名，并核对应用 ID、版本、入口和各包的本机库。依赖清单和许可证在 APK 的 `assets` 目录内。

要让[手机内更新](使用说明.md#手机内更新)识别新版，发布时用 `v主.次.补丁` 正式标签，APK 的 `versionName` 与去掉 `v` 的标签一致，`versionCode` 比上一版高，并使用同一签名。同步修改 `android/build.gradle` 和 `build-android.ps1` 的版本检查。GitHub Release 同时上传两个 APK，并将各自的 SHA-256 写入同一份 `SHA256SUMS.txt`。摘要与文件名之间留两个半角空格。

## iOS 和 macOS

在 Mac 上准备完整 Xcode、Flutter 3.50.4、rustup stable、Python 3.9+。两个脚本都会准备资源、检查依赖锁和生成第三方授权。首次构建要联网下载依赖。

| 目标 | 从仓库根目录执行 | 结果 |
|---|---|---|
| iOS 15+ 模拟器 | `bash build-ios.sh simulator` | `build/ios/iphonesimulator/Runner.app`。打开 `ios/Runner.xcworkspace`，选 iPhone 模拟器跑 RunnerTests，检查片库、快捷打开、测试专用样片的核验和播放。 |
| iOS 真机包 | `bash build-ios.sh device` | `outputs/Togata-iOS.ipa`，未签名，不能直接装到 iPhone。 |
| macOS | 先 `brew install mpv ffmpeg`，再 `bash build-macos.sh`，用 `bash macos/smoke.sh` 检查出画 | `outputs/Togata.app`，本机架构、本地签名，运行时也需要匹配的 Homebrew libmpv。FFmpeg 命令只用于复测。 |

[Apple builds](.github/workflows/apple.yml) 只有手动触发入口。选 `ios`、`macos` 或 `both`，通过测试后把未签名 IPA、Mac ZIP 放到本次运行的 Artifacts，不创建 Release。ARM 构建机排队超时时，可以单选 `ios` 并勾选「iOS 改用 Intel Mac 构建机」。这只改变构建机和模拟器架构，真机包仍为 ARM64，macOS 任务不受影响。

若 macOS 任务因没有分配到构建机而取消，可单选 `macos`，把「macOS 版的 Apple 芯片构建机」从 `macos-26` 切到 `macos-15` 后重新运行。两种环境都生成 Apple 芯片版，运行相同的构建和播放检查。

两端检查更新都跳到正式版发布页；发布时文件名为 `Togata-iOS.ipa` 和 `Togata-macOS.zip`，摘要沿用同一份 `SHA256SUMS.txt`。

本地验证 BT 用 `TOGATA_TEST_FFMPEG="$(command -v ffmpeg)" cargo test --locked --lib --manifest-path stream/core/Cargo.toml`。测试通过本机节点检查磁力取清单、本地种子、跨分片读取、解码和退出断开，不依赖公网做种。

## 复测

以下命令从 Windows 完整构建的仓库根目录执行。`TOGATA_TEST_INSTALL` 选择本次完整构建，省略时 `tool/screening_test.dart` 使用 `outputs/Togata`。用 `./tool/engine-prepare.ps1 -WithFfmpeg` 准备生成测试素材的 FFmpeg，或将 `TOGATA_TEST_FFMPEG` 指向已有的可执行文件。发行包不需要独立的 ffmpeg.exe。字幕、听译和同步测试使用合成数据、模拟服务或本机回环，无需真实密钥。

```powershell
$env:PUB_CACHE = Join-Path $PWD '.tools/pub-cache'
dart analyze lib bench test tool
$env:TOGATA_TEST_INSTALL = (Resolve-Path 'outputs/Togata-Rust').Path
$env:TOGATA_TEST_MPV_DLL = Join-Path $env:TOGATA_TEST_INSTALL 'libmpv-2.dll'
./test/update_bundle.ps1
flutter test --no-pub --reporter expanded test tool/screening_test.dart tool/android_playback_test.dart tool/speech_test.dart
cargo test --locked --manifest-path stream/Cargo.toml --target-dir artifacts/win3-stream
cargo test --locked --features fixture --manifest-path stream/Cargo.toml --target-dir artifacts/win3-stream-fixture
cargo test --locked --lib --manifest-path stream/core/Cargo.toml --target-dir artifacts/bt-check
```

- 只改 Windows 打包或更新时，可先运行 `./test/update_bundle.ps1` 和 `flutter test --no-pub test/update_test.dart`。它们覆盖旧组件残留、资料保留、异常 ZIP 和逐文件比对。正式交付仍要对完整构建运行 `package.ps1`。
- BT 核验按单次、单版本共用 64 MiB 节点接收预算，参见[统计与测试范围](stream/README.md#四端共享-bt-核心与统计契约)。核心测试覆盖 V1、V2、混合种子的本机回环读取和拒绝异常数据，公网供片情况需另测。
- Android 运行 `python android/test/relay_android.py` 检查本地目录、回环地址和 VPN 路由，运行 `./test/ultra_imports_android.ps1` 验证文件选择和导入。需要 Android 35 SDK、缓存的 Flutter Android 引擎和 `.tools/android-framework/{jars,sdk}` 中的 Robolectric。
- 上面的 Flutter 测试使用 Windows libmpv 和模拟原生通道。Android 与 iOS 真机另查首帧、硬解、退后台、音频焦点、拖动、字幕、留影和文件选择。听译用合成音轨与模拟服务，核对未同意、暂停、换线后均不继续发送。

## 历史对照

[历史测量结果](bench/RESULTS.md)保留了实验环境和两代客户端的对照数据。当前的片库和定位测试位于 `bench`，媒体中继测试步骤见[中继说明](stream/README.md)。
