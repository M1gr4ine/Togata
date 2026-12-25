# Togata 开发约定

四个平台共用根目录的 Flutter 工程。原生工程分别放在根目录的 `android/`、`ios/`、`macos/` 和 `windows/`。先看根目录的[使用说明](使用说明.md)了解用户操作，再用[构建与测试](BUILDING.md)核对工具链。`docs/使用说明.md` 是 2.0 的历史文档，[路线图](ROADMAP.md)里的计划不要写成已发布功能。

## 从用户操作找代码

| 要改的地方 | 从这里跟进去 |
|---|---|
| Windows 片库、筛选、想看 | `lib/main.dart` → `lib/ui/studio.dart`。页面和操作分在同目录的 `library.dart`、`actions.dart` 等 `part` 文件里。 |
| Windows 放映、换线、字幕 | `lib/ui/player.dart` 和 `player_panels.dart` → `lib/player/screening.dart` → `engine.dart`、`mpv_api.dart`。窗口、拖放和视频子窗口在 `windows/runner.cpp`。 |
| 四端网络媒体与 BT | [Rust 中继](stream/README.md)提供桌面进程和手机回环服务。[共享核心](stream/core/)由 [Dart FFI](lib/transport.dart) 调用。Windows 在 `FilmDesk.btTransport` 中为严格核验、V2（含混合磁力） 和本地种子选择[兼容服务](media/README.md)，不对失败请求重试另一套传输。 |
| Android | `lib/main_android.dart` → `lib/mobile/`。原生通道在 [MainActivity.java](android/src/main/java/app/togata/next/MainActivity.java) 注册。播放从 `android_mpv.dart` 进入 `lib/player/engine.dart`，静音核验在 `android_probe.dart`。`app.togata/player` 只接 `MobilePlayer.java` 的 Surface、音频焦点和系统控制，回环地址校验见 `LoopbackMedia.java`，系统 VPN 路由见 `MobileDns.java`。 |
| iOS 和 macOS | Xcode 工程在 `ios` 和 `macos`，分别从 `lib/main_ios.dart` 和 `lib/main.dart` 启动。共用的 BT 代码在 `stream/core`。 |
| 各端共用的逻辑 | 片库和搜索在 `lib/catalog/`，观看记录在 `lib/profile.dart`。手机端也引用 `lib/ui/theme.dart`、`lib/player/subtitles.dart` 和 `lib/player/translation.dart`，改这些文件前先查桌面和手机两端调用。 |

## 改动时留意

- 区分片源标称画质和实测结果。检查换线时，先切分类、筛档位，确认原片还在播，再选具体线路。分别检查同剪辑续播和不同剪辑的确认提示。
- 改 Windows 服务协议时，同时核对 Dart 和对应进程。标准输出只写逐行 JSON，日志走标准错误。按 `id` 匹配响应，事件单独处理。HLS 核验失败不能把远程清单直接交给 mpv。
- Windows 资料目录按 `--profile` 绝对路径、程序旁的 `userdata.path`、默认 `userdata` 的顺序选择。手测用独立目录，不拿真实片库试导入、清空或升级。
- 不把带访问参数的播放地址、翻译密钥、签名材料或用户资料写进日志、样例和提交。字幕测试用模拟服务，BT 测试优先用本机节点。
- 头像和字体的原件在 `resources/Eri.png` 和 `content/fonts/`。`prepare.ps1` 会覆盖 `assets/` 里的副本。增换片源、图片和依赖时核对[作品署名](content/CREDITS.md)、[资料来源](content/CATALOG-CREDITS.md)和随包许可。
- README 的剧照和放映示例统一用《搏击俱乐部》。引用[现有演示图](docs/images/player-editorial.png)时保留片帧来源，写清进度仅作演示、影片不随软件分发。

## 按改动选验证

在 Windows 上用 PowerShell 7 进入仓库根目录。首次单跑 Dart 或 Flutter 测试时，先让对应 SDK 在 PATH 里可用，再准备资源和依赖。各平台的构建脚本已包含这一步。

```powershell
$env:PUB_CACHE = Join-Path $PWD '.tools/pub-cache'
./prepare.ps1
flutter pub get --enforce-lockfile
```

| 改动 | 检查 |
|---|---|
| 文档 | 核对相对链接、锚点、图片和命令，执行 `git diff --check`。不用为纯文档改动打包。 |
| Dart / Flutter | `dart analyze lib bench test tool`，再选对应的测试，如 `flutter test --no-pub test/profile_test.dart`。改共用逻辑时也跑相关的 `test/mobile_*_test.dart`。 |
| Windows 播放 | 完整构建并备好测试用 FFmpeg 后，运行 `flutter test --no-pub --reporter expanded test tool/screening_test.dart`。该测试从 `outputs/Togata` 加载播放组件。 |
| Rust 中继 | `cargo test --locked --manifest-path stream/Cargo.toml --target-dir artifacts/win3-stream`，再加 `--features fixture` 跑离线样片。不要把 fixture 构建打进发行包。 |
| 四端 BT | 配好 `TOGATA_TEST_FFMPEG` 后执行 `cargo test --locked --lib --manifest-path stream/core/Cargo.toml`。Windows 兼容服务另跑 `./media/Test-Offline.ps1 -MediaFolder outputs/Togata/media`。 |
| Android 原生播放 | `python android/test/relay_android.py`。另需 Robolectric。真实 libmpv 离线测试见[复测](BUILDING.md#复测)。 |

## 构建和交付

- Windows 用 `./build.ps1`，默认入口是 `outputs/Togata/Togata.exe`。已有完整目录时，`-ClientOnly` 更新客户端，`-SkipClient` 更新中继、传输核心和兼容服务。需要便携包时再运行 `./package.ps1`。
- Android 用 `./build-android.ps1`，生成 `outputs/Togata-Android.apk`。它会核对 `android/media.lock.json`、`android/mpv.lock.json` 并签名，签名文件留在本机。应用 ID 是 `app.togata`，Java 命名空间是 `app.togata.next`。
- Windows 和 Android 构建脚本支持 `-Offline`，前提是依赖已缓存。不要改 `build/`、`artifacts/` 或 `outputs/` 里的副本来修源码。临时文件放 `_work/<任务名>/`。
- 在 Mac 上用 `bash build-ios.sh simulator`、`bash build-ios.sh device` 或 `bash build-macos.sh`，见 [iOS 和 macOS](BUILDING.md#ios-和-macos)。
- 保留工作区已有改动。交付时用中文说明改了什么、跑了哪些检查。区分离线测试、真机播放和公网验证。提交、推送、发布各自需要用户明确授权。

## Git 提交信息

提交标题统一用 `type: 中文摘要` 或 `type(scope): 中文摘要`。类型用小写英文，范围可省略，半角冒号后留一个空格。摘要和正文用中文说明改了什么，代码标识符和专有名词保留原文。

- 按改动选用标准类型，如 `feat`、`fix`、`docs`、`style`、`refactor`、`perf`、`test`、`build`、`ci`、`chore`、`revert`。
- 示例 `docs: 补充放映指南`、`fix(player): 修复换线后进度丢失`。
