<p align="center">
  <img src="docs/images/masthead.svg" alt="Togata 电影时间线" width="100%">
</p>

<img src="resources/Eri.png" alt="绘梨" width="112" align="right">

### Togata

[![最新版](https://img.shields.io/github/v/release/M1gr4ine/Togata?style=flat-square&label=Release&color=e55635)](https://github.com/M1gr4ine/Togata/releases/latest)
[![Windows x64](https://img.shields.io/badge/Windows-x64-323b47?style=flat-square)](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-Windows-x64.zip)
[![Android 8.0+](https://img.shields.io/badge/Android-8.0%2B-38634a?style=flat-square)](https://github.com/M1gr4ine/Togata/releases/latest)
[![iOS 15+](https://img.shields.io/badge/iOS-15%2B-2467a8?style=flat-square)](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-iOS.ipa)
[![macOS Apple Silicon](https://img.shields.io/badge/macOS-Apple%20Silicon-555b67?style=flat-square)](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-macOS.zip)
[![Rust](https://img.shields.io/badge/Rust-9c4226?style=flat-square&logo=rust&logoColor=white)](stream/)
[![Flutter](https://img.shields.io/badge/Flutter-02569b?style=flat-square&logo=flutter&logoColor=white)](https://flutter.dev/)
[![Dart](https://img.shields.io/badge/Dart-0175c2?style=flat-square&logo=dart&logoColor=white)](lib/)
[![GPL-3.0-only](https://img.shields.io/badge/License-GPL--3.0--only-825442?style=flat-square)](LICENSE)

<br clear="right">

---

一款安静的电影播放器，支持 Windows、Android、iOS 和 macOS。翻开片库，挑好版本，剩下的时间留给银幕。

你可以直接打开电脑里的电影，也可以翻着海报挑片，比较同一部电影的普通片源和 BT 版本。在 Windows 上，一张「留影」还能带你回到片中的那一秒。

**正式版下载**　[Windows x64](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-Windows-x64.zip)　·　[Android](https://github.com/M1gr4ine/Togata/releases/latest)　·　[iOS 未签名 IPA](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-iOS.ipa)　·　[macOS Apple 芯片](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-macOS.zip)

[使用说明](使用说明.md)　·　[版本与校验值](https://github.com/M1gr4ine/Togata/releases/latest)

> **Windows 旧版用户**　从带随附片库的版本升级，请[手动解压到新目录并关联原资料](使用说明.md#首次迁移)，不要覆盖旧程序。

<p align="center">
  <a href="docs/images/home-desktop.webp"><img src="docs/images/home-desktop.webp" width="68.5%" alt="Togata 桌面首页，《星际穿越》推荐和本期片单"></a>&emsp;&ensp;<a href="docs/images/home-mobile.webp"><img src="docs/images/home-mobile.webp" width="21%" alt="Togata 手机发现页，《星际穿越》推荐和三列精选电影海报"></a>
  <br>
  <img src="docs/images/home-labels.svg" width="100%" height="26" alt="左图为电脑端，右图为手机端">
  <br>
  <sub>《星际穿越》（2014） · <a href="content/CATALOG-CREDITS.md">图源 TMDB</a></sub>
</p>

## 开第一场

| 平台 | 怎么开始 |
| --- | --- |
| [Windows x64](使用说明.md#windows-x64) | 把整个 ZIP 解压到可写目录，双击 `Togata.exe`。不用另装播放器、SDK 或翻译模型。 |
| [Android 8.0 及以上](使用说明.md#android) | 按设备架构选择 `Togata-Android-arm64-v8a.apk` 或 `Togata-Android-x86_64.apk`。 |
| [iOS 15 及以上](使用说明.md#ios) | [Togata-iOS.ipa](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-iOS.ipa) 未签名，需要自行签名后安装。 |
| [macOS · Apple 芯片](使用说明.md#macos) | 先用 Homebrew 安装 `mpv`，再解压 [Togata-macOS.zip](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-macOS.zip) 打开应用。 |

第一次打开 Windows 版，可以选「不启用在线片源」。把你自己的《搏击俱乐部》视频文件拖进窗口，电影就开始了。

[![《搏击俱乐部》中泰勒与叙述者站在车厢里的画面](docs/images/player-editorial.png)](docs/images/player-editorial.png)

<sub>《搏击俱乐部》（1999） · 导演 大卫·芬奇 · <a href="https://stillslab.com/gallery/fight-club">片帧来源 StillsLab</a>。播放器界面与进度仅作演示，影片未随软件分发。</sub>

看到上图里泰勒穿着红皮衣站在车厢里的那一幕，按 `S` 留一帧。下次去「历史 → 我的留影」点这张图，就能回到这个镜头。

一次拖进多部电影，或按 `Ctrl+O` 选「添加到片库」，Togata 只记下文件位置，不移动原片。`Ctrl+O` 也能打开链接、种子和 M3U、JSON、TXT 片单。

macOS 用 `⌘O` 打开影片。Android 和 iOS 从「我的 → 打开与导入」选择视频、种子、片单或粘贴网址和磁力链接。手机会把本机视频复制到应用内，移除时保留原文件。播放时点「留影」，可在「我的 → 我的留影」查看原画。详见[手机操作](使用说明.md#手机端操作)。

<details>
<summary>Windows 的资料存在哪儿？旧版怎么迁移？</summary>

片库、设置、截图和缓存默认放在 `Togata.exe` 旁的 `userdata` 目录。用过 `userdata.path` 或内置更新时，先到「片源与设置 → 存储与隐私」看一眼实际位置，清理旧程序时别把资料一起删了。

旧版更新器会检查随附片单或旧组件。从这些版本升级时，退出旧程序，把完整 ZIP 解压到新目录，用新版旁的 `userdata.path` 引用旧资料目录。[迁移与更新说明](使用说明.md#首次迁移)

</details>

## 字幕与 AI 翻译

电脑上按 `C`，手机上点「字幕」。选一条文字字幕，或点「导入字幕」打开 SRT、VTT、ASS、SSA 文件。选好 API，打开 **AI 翻译**，当前字幕就会自动翻译。本次播放中换一条字幕或导入新文件，也不用再开一次。

<p align="center">
  <a href="docs/images/subtitle-controls.png"><img src="docs/images/subtitle-controls.png" width="760" alt="字幕面板的两种状态。左侧可导入字幕，右侧已选中视频自带的英语字幕并开启智能翻译。"></a>
  <br>
  <sub>左图尚未加载字幕，右图已为视频自带的英语字幕开启智能翻译。图中的字幕轨和 API 名称仅作演示。</sub>
</p>

| 模式 | 适合什么时候用 |
| --- | --- |
| **快速翻译**（默认） | 想直接开看时，只翻译播放位置附近的几句对白。 |
| **智能翻译** | 人物多、对白密集时，结合前后文和影片资料，帮助统一人名和称呼。 |
| **精译整片** | 想保存译稿时，导入完整字幕文件。模型先通读，再分段翻译、校对，最后生成 SRT。耗时和费用较高。 |

三种模式都按原字幕时间轴和你设置的延迟显示。播放时不用停下来等翻译，译文没赶上就先显示原文，过时的译文不会补播。

首次使用时，在电脑的「片源与设置 → 放映」或手机的「我的」里配置「字幕翻译 API」。

智能翻译和精译整片会附上片库中可用的片名、年份、IMDb 编号等资料。精译会发送整轨字幕。翻译服务不会收到音视频或播放地址。[查看支持的字幕、发送范围和费用说明](使用说明.md#文字字幕翻译)

## 跨设备接着看

手机上看到一半，回到家就能在电脑上接着看。通过 Cloudflare 扫码配对后，一部手机和多台电脑可以自动同步「想看」、观看历史和播放进度，设备不用同时在线。你也可以用自己的 **HTTPS WebDAV** 存储来同步。

[同步设置与数据范围](使用说明.md#跨设备同步) · [自行部署 Cloudflare 服务](tool/sync-cloudflare/README.md)

## 联网与隐私

在 Windows 的「片源与设置 → 片源」里可以选择或导入在线片源。四端都会在启动后和运行期间向已启用的普通片源检查[最近上新](使用说明.md#找片与续播)，只请求目录。向实时站点搜片时，对方会收到片名。

如果只有海报加载慢，可以单独给海报开「自动择优」，让播放线路继续跟随系统。各站也可以单独设为直连，不会改动系统代理。[网络加速与线路读数](使用说明.md#网络加速)

跨设备同步不包含个人影片、播放链接或翻译密钥。翻译服务配置可从「迁移翻译 API」单独加密导出，密钥默认不迁移。[同步与迁移范围](使用说明.md#跨设备同步与-api-迁移)

> 使用 BT 时，其他节点可能看到你的 IP，你的设备也可能上传已收到的分片。只播放和分享你有权使用的内容。每次核验单个版本，所有节点共用 **64 MiB 接收预算**，另有网络开销。正常播放不受这项核验预算限制。

## 参与开发

欢迎通过 [Issues](https://github.com/M1gr4ine/Togata/issues) 反馈问题、提出建议，也欢迎直接提交 [Pull Request](https://github.com/M1gr4ine/Togata/pulls) 一起完善 Togata。提交改动前，可以先参考[开发约定](AGENTS.md)和[构建与测试](BUILDING.md)。

四个平台共用 Flutter 工程、Dart 片库和 [Rust 传输核心](stream/core/)，处理 V1、V2 和混合种子的磁力链接、本地种子及静音核验。V2 需要支持相应协议的节点，清单和分片验证失败时不会退回 V1。[传输范围和限制](stream/README.md#四端共享-bt-核心与统计契约)

[Rust 中继](stream/README.md)在桌面以独立进程运行，手机通过共享库在应用内调用。四端内置播放器都用 libmpv。Android 播放优先用系统 MediaCodec 硬解，片源核验独立静音运行。

[构建与测试](BUILDING.md)　·　[开发约定](AGENTS.md)　·　[更新记录](CHANGELOG.md)　·　[路线图](ROADMAP.md)

## 片尾致谢

Togata 这个名字来自藤本树《炎拳》里爱拍电影的导演トガタ。头像的灵感来自[《再见绘梨》](https://books.shueisha.co.jp/items/contents.html?isbn=978-4-08-883167-1)。

感谢 [Kazumi](https://github.com/Predidit/Kazumi) 和 [KazumiRules](https://github.com/Predidit/KazumiRules) 给了我把搜片、选版和放映放进同一个窗口的灵感。

<details>
<summary>开发工具、开源项目与影片来源</summary>

- **片源检索**　[LibreTV](https://github.com/LibreSpark/LibreTV)、[MacCMS V10](https://github.com/magicblack/maccms10)、[LunaTV 配置](https://github.com/hafrey1/LunaTV-config)、[vod-source](https://github.com/cms-player/vod-source) 提供接口与目录参考。
- **桌面放映**　[Flutter](https://flutter.dev/)、[Dart](https://dart.dev/)、[Rust](https://www.rust-lang.org/)、[mpv](https://github.com/mpv-player/mpv)、[FFmpeg](https://ffmpeg.org/)、[libass](https://github.com/libass/libass) 与 [zhongfly 的 Windows 构建](https://github.com/zhongfly/mpv-winbuild)。[本项目采用的版本与许可](native/win-x64/licenses/libmpv/NOTICE.txt)。
- **BT 传输**　[librqbit](https://github.com/ikatson/rqbit) 和[本地修改说明](stream/vendor/librqbit-8.1.1/TOGATA.md)。Rust 依赖许可由[构建脚本](tool/rust_notices.py)按目标平台收集。
- **移动放映**　[mpv-android 的原生库](https://github.com/mpv-android/mpv-android)、[AndroidX](https://github.com/androidx/androidx)、[Kotlin](https://github.com/JetBrains/kotlin)。[依赖与版本](android/mpv.lock.json) · [许可](android/src/main/assets/MPV-LICENSES.txt) · [对应源码](android/src/main/assets/MPV-SOURCES.txt) · [组件声明](android/src/main/assets/NOTICES.txt)。
- **字形与工具**　[得意黑 Smiley Sans](https://github.com/atelier-anchor/smiley-sans) 让片名有了倾斜的笔画。[Pillow](https://github.com/python-pillow/Pillow)、[Requests](https://github.com/psf/requests)、[Robolectric](https://github.com/robolectric/robolectric) 与 [Cua](https://github.com/trycua/cua) 用于素材准备、构建或测试。
- **影片资料**　感谢 [Wikidata](https://www.wikidata.org/)、[TMDB](https://www.themoviedb.org/)、[Deng Fuping](https://www.kaggle.com/datasets/dengfuping/douban-movies-dataset)、[asaniczka](https://www.kaggle.com/datasets/asaniczka/tmdb-movies-dataset-2023-930k-movies)、[mechatronixs](https://www.kaggle.com/datasets/mechatronixs/tmdb-movies-dataset-20212025) 和 [alanvourch](https://www.kaggle.com/datasets/alanvourch/tmdb-movies-daily-updates)。完整来源见[数据与图片署名](content/CATALOG-CREDITS.md)。

</details>

<img src="content/images/discover/tmdb.png" width="112" alt="TMDB">

<sub>This product uses the TMDB API but is not endorsed or certified by TMDB.</sub>

---

## 免责声明

Togata 仅作为本地与网络视频播放工具，不制作、不存储、不提供任何影片及广告内容。

在线片源或第三方资源站视频中可能夹带的片头插播、跑马灯、水印等**博彩、赌博、诱导下载或其他第三方广告与推广信息**，均来自对应资源站或视频流本身，**与本项目及作者完全无关**。本项目从未与任何广告方合作，也不从中获取任何收益。请勿轻信、点击或访问视频中的任何广告内容，由此产生的风险与损失由使用者自行承担；如不希望看到此类内容，可切换其他线路、更换自定义片源，或仅播放本机影片。

## 许可证

Copyright © 2026 Togata contributors

Togata 的原创程序代码采用 [GNU GPL 第 3 版（GPL-3.0-only）](LICENSE)。[绘梨同人图标](docs/图标.md)未经原作方授权。图标、影片、剧照、字幕、数据、[字体](content/fonts/OFL.txt)及第三方组件的权利与许可各自独立。
