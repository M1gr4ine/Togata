# Togata 开发约定

四个平台共用根目录的 Flutter 工程。原生工程分别放在根目录的 `android/`、`ios/`、`macos/` 和 `windows/`。先看根目录的[使用说明](使用说明.md)了解用户操作，再用[构建与测试](BUILDING.md)核对工具链。`docs/使用说明.md` 是 2.0 的历史文档，[路线图](ROADMAP.md)里的计划不要写成已发布功能。

## 从用户操作找代码

| 要改的地方 | 从这里跟进去 |
|---|---|
| 桌面片库、筛选、想看 | `lib/main.dart` → `lib/ui/studio.dart`。页面和操作分在同目录的 `library.dart`、`actions.dart` 等 `part` 文件里。 |
| 桌面放映、换线、字幕 | `lib/ui/player.dart` 和 `player_panels.dart` → `lib/player/screening.dart` → `engine.dart`、`mpv_api.dart`。Windows 子窗口见 `windows/runner.cpp`，macOS 纹理见 `macos/Runner/Desktop.m`。 |
| 四端网络媒体与 BT | [Rust 中继](stream/README.md)提供桌面进程和手机回环服务。[共享核心](stream/core/)由 [Dart FFI](lib/transport.dart) 调用。V1、V2、混合磁力和本地种子都走 `RustBt`。桌面 BT 选源见 `lib/ui/versions.dart`，手机见 `lib/mobile/widgets.dart`，播放分别进入 `lib/player/screening.dart` 和 `lib/mobile/player.dart`。 |
| 手机片库与放映 | `lib/mobile/bootstrap.dart` → `app.dart`、`player.dart`。导入、画质、网络、字幕和留影分别见同目录的 `imports.dart`、`quality.dart`、`network_settings.dart`、`subtitle_session.dart` 和 `frames.dart`。 |
| Android | `lib/main_android.dart` → `lib/mobile/`。原生通道在 [MainActivity.java](android/src/main/java/app/togata/next/MainActivity.java) 注册。播放从 `android_mpv.dart` 进入 `lib/player/engine.dart`，静音核验在 `android_probe.dart`。`app.togata/player` 只接 `MobilePlayer.java` 的 Surface、音频焦点和系统控制，回环地址校验见 `LoopbackMedia.java`，系统 VPN 路由见 `MobileDns.java`。 |
| iOS 和 macOS | Xcode 工程在 `ios` 和 `macos`，分别从 `lib/main_ios.dart` 和 `lib/main.dart` 启动。共用的 BT 代码在 `stream/core`。 |
| 各端共用的逻辑 | 片库和搜索在 `lib/catalog/`，观看记录在 `lib/profile.dart`。手机端也引用 `lib/ui/theme.dart`、`lib/player/subtitles.dart` 和 `lib/player/translation.dart`，改这些文件前先查桌面和手机两端调用。 |
| 同步、迁移和字幕翻译 | 跨设备同步见 `lib/sync/`，翻译 API 加密迁移见 `lib/portable/`。四端字幕面板在 `lib/ui/subtitle_controls.dart`，通读、预译上下文和精译缓存见 `lib/player/caption_project.dart`。 |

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
| Windows 播放 | 完整构建并备好测试用 FFmpeg 后，运行 `flutter test --no-pub --reporter expanded test tool/screening_test.dart tool/android_playback_test.dart`。`TOGATA_TEST_INSTALL` 指向完整安装目录，默认 `outputs/Togata`。另把 `TOGATA_TEST_MPV_DLL` 指向同目录的 `libmpv-2.dll`。 |
| Windows 构建与更新 | `./test/update_bundle.ps1` 和 `flutter test --no-pub test/update_test.dart`。完整 ZIP 由 `tool/package_check.dart` 调用正式更新解压逻辑验收。 |
| Rust 中继 | `cargo test --locked --manifest-path stream/Cargo.toml --target-dir artifacts/win3-stream`，再加 `--features fixture` 跑离线样片。不要把 fixture 构建打进发行包。 |
| 四端 BT | 配好 `TOGATA_TEST_FFMPEG` 后执行 `cargo test --locked --lib --manifest-path stream/core/Cargo.toml`。V2 和混合种子样本见 `stream/core/src/tests/v2.rs`。 |
| Android 原生播放与导入 | `python android/test/relay_android.py` 和 `./test/ultra_imports_android.ps1`。另需 Robolectric。真实 libmpv 离线测试见[复测](BUILDING.md#复测)。 |

## 版本与分支

- 日常开发、修复和自测在 `dev`，两台电脑都跟踪 `origin/dev`。`main` 保留已验证的稳定版。开工先核对当前分支、远端进度和未提交改动，别在有并行工作的目录里强行切分支。
- **优先延续当前 Beta。** 升版前对照正式版、已发布的 Beta 和 Git 标签。当前 `X.Y.Z` 还没转正时，默认只递增 Beta 序号。例如已发 `3.2.5-beta.2`，再说「发个 Beta」就发 `3.2.5-beta.3`，转正发 `3.2.5`。即使中途新增功能，也只有用户明确要求换版本才另开一轮。
- **新增功能要提醒。** 开发中加入面向用户的新功能时主动告知用户。发版前对照上一发布标签，列出新增项，区分整个产品的新功能、某端补齐已有功能和界面调整，说明建议版本及理由。提醒不增加确认步骤，也不代表用户同意换版本。
- **新一轮才选主、次、修订号。** 上一轮转正后或用户明确要求另开一轮时，按面向用户的最大变化选版本号。重大升级或不兼容改动升主版本（如 `4.0.0`），新增功能升次版本（如 `3.3.0`），仅修复或优化升修订号（如 `3.3.1`）。升高一位时将低位归零。已发布的版本不改号、不复用标签。
- 按[版本与发布](BUILDING.md#版本与发布)统一升版。Android 两个渠道共用应用 ID 和证书，构建号必须高于两个渠道所有已分发的包，包括已撤下的 Beta。紧急补丁从 `main` 开始，发布后同步回 `dev`。

## 发布流程

用户明确说「发个 Beta」或「发正式版」时，视为一次授权完成该渠道的升版、构建、验证、提交、推送、打标签、发布和 Worker 清单同步，按下列步骤执行，不逐项重复确认。只提交本次发布涉及的改动。渠道不明确、需带入未确认的并行改动或部署会夹带无关服务变更时，先确认受影响的部分。

**每次发版都必须同步并验收 Cloudflare Worker。** 正式版和 Beta 公开后立即刷新清单。修改或撤回发布、清理本轮 Beta 后，分别再次刷新。把部署版本 ID、线上清单摘要、同节点缓存命中、稳定与 Beta 两个渠道的选版及下载结果写入[发布自测卡](docs/发布自测.md)。只完成 GitHub 发布、生成本地清单或提交部署命令时，明确报告「GitHub 已发布，应用内更新待验证」，继续跟进到线上核验通过。

1. **日常开发**　在 `dev` 上随改随测，按影响范围验证四端。推送分支不触发发版，本地试用包不上传 GitHub Releases。
2. **公开试用**　按[版本与分支](#版本与分支)确定本轮版本和新增功能提醒。给实测提交打 `vX.Y.Z-beta.N` 标签，新一轮从 `beta.1` 开始，续发时在本轮已用的最大序号上加一。只发 Windows x64 和 Android 双架构，不触发、不等待 Apple 构建。标为 Pre-release，保持原正式版为 Latest。本轮试用期间保留各次 Beta 的发布页和附件。
3. **转正式**　按[发布自测卡](docs/发布自测.md)记录试用结果和未测项。从最后实测的提交升为 `X.Y.Z`，对照差异，有新增功能就继续试用。用同一候选提交构建并验证四端，检查从上一正式版升级，Windows 和 Android 另验从本轮最后一个 Beta 升级。通过后将候选合入 `main`，发布 `vX.Y.Z` 并核对 Latest，再同步回 `dev`。
4. **核对更新**　每次发布都核对标签、包内版本、签名和 `SHA256SUMS.txt`。发布、修订或撤回后按[同步发布清单](tool/sync-cloudflare/README.md#同步发布清单)更新 Worker，核对线上摘要、缓存和下载。稳定渠道只提示正式版，Beta 渠道选择本平台可用的最高版本。部署会更新整个多用户 Worker，先核对同步和配对代码及本次部署授权。
5. **清理本轮 Beta**　正式版上线且下载、升级验证通过后，先留存对应项目源码、播放器组件源码和校验清单。按本次授权逐项核对并只删除同一 `X.Y.Z` 的公开 `vX.Y.Z-beta.N` 预发布页及附件。永久保留所有 Git 标签和正式版发布记录，不动其他版本、草稿或下一轮 Beta。清理后核对标签及其提交未变，重新同步清单并复核两个渠道。

## 构建和交付

- 同一渠道、平台、架构和包型只保留一份最新交付物。用验证过的新产物替换同渠道旧包，不在 `outputs/` 按任务名、日期或版本号累积副本。只有明确需要便携包时才生成 Windows ZIP。
- 下列日常安装和快捷方式替换规则用于稳定版。Beta 默认输出到独立目录，Windows 用 `outputs/Togata-Beta` 和 `outputs/Togata-Beta-Windows-x64`，Android 与 Apple 用 `outputs/Beta`。试用时保留正式版快捷方式和资料，Windows 不传稳定版的 `-Folder`，Android 不直接覆盖日常设备。
- 构建和测速的临时副本放在 `_work/<任务名>/`。验证新版本、快捷方式和资料路径无误后，随即删除已替换的旧程序、过期安装包、配套旧校验文件以及本次临时备份和重复包。清理前逐项核对路径和内容，保留用户资料、源码、签名材料及测试报告。构建或验证失败时保留可用的旧版。测试夹具和测速对照版本不用于替换。
- 桌面版替换前，用户已授权直接关闭待更新的 Togata 窗口，即使正在播放也无需再次确认。优先正常退出，让程序保存观看进度并释放文件。只关闭本次要替换的实例，保留原有资料目录、片库、设置和启动参数。
- Windows 构建前先核对桌面 `Togata.lnk` 的实际目标和 `--profile`，不要假定它指向默认目录。同结构优先更新当前安装目录。旧结构不兼容时在新目录完整构建，切换快捷方式并沿用原资料路径。交付前重新读取快捷方式，核对目标、工作目录、图标和参数，确认其指向本次构建。不得删除仍存放用户资料的旧目录。
- Windows 用 `./build.ps1`，默认入口是 `outputs/Togata/Togata.exe`。旧版目录不可混装，首次迁移用新目录完整构建，例如 `./build.ps1 -Folder Togata-Rust`，需要便携包时用同名参数 `./package.ps1 -Folder Togata-Rust`。已有完整新目录时，`-ClientOnly` 更新客户端，`-SkipClient` 更新 Rust 中继和 `media/togata_core.dll`。
- Android 用 `./build-android.ps1`，生成 `outputs/Togata-Android-arm64-v8a.apk` 和 `outputs/Togata-Android-x86_64.apk`。它会核对 `android/media.lock.json`、`android/mpv.lock.json` 并签名，签名文件留在本机。应用 ID 是 `app.togata`，Java 命名空间是 `app.togata.next`。
- Windows 和 Android 构建脚本支持 `-Offline`，前提是依赖已缓存。不要改 `build/`、`artifacts/` 或 `outputs/` 里的副本来修源码。临时文件放 `_work/<任务名>/`。
- 在 Mac 上用 `bash build-ios.sh simulator`、`bash build-ios.sh device` 或 `bash build-macos.sh`，见 [iOS 和 macOS](BUILDING.md#ios-和-macos)。
- 保留工作区已有改动。交付时用中文说明改了什么、跑了哪些检查。区分离线测试、真机播放和公网验证。发版按[发布流程](#发布流程)授权，其他任务的提交和推送仍需明确授权。

## Git 提交信息

提交标题统一用 `type: 中文摘要` 或 `type(scope): 中文摘要`。类型用小写英文，范围可省略，半角冒号后留一个空格。摘要和正文用中文说明改了什么，代码标识符和专有名词保留原文。

- 按改动选用标准类型，如 `feat`、`fix`、`docs`、`style`、`refactor`、`perf`、`test`、`build`、`ci`、`chore`、`revert`。
- 示例 `docs: 补充放映指南`、`fix(player): 修复换线后进度丢失`。
