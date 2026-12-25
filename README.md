<p align="center">
  <img src="docs/images/masthead.svg" alt="Togata 电影时间线" width="100%">
</p>

<img src="resources/Eri.png" alt="绘梨" width="112" align="right">

### Togata

[![最新版](https://img.shields.io/github/v/release/M1gr4ine/Togata?style=flat-square&label=Release&color=e55635)](https://github.com/M1gr4ine/Togata/releases/latest)
[![Windows x64](https://img.shields.io/badge/Windows-x64-323b47?style=flat-square)](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-Windows-x64.zip)
[![Android 8.0+](https://img.shields.io/badge/Android-8.0%2B-38634a?style=flat-square)](https://github.com/M1gr4ine/Togata/releases/download/v3.0.0/Togata-Android.apk)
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

**下载：** [Windows x64](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-Windows-x64.zip)　·　[Android 3.0.0](https://github.com/M1gr4ine/Togata/releases/download/v3.0.0/Togata-Android.apk)　·　[iOS 未签名 IPA](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-iOS.ipa)　·　[macOS Apple 芯片](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-macOS.zip)

[使用说明](使用说明.md)　·　[版本与校验值](https://github.com/M1gr4ine/Togata/releases/latest)

[![《搏击俱乐部》中泰勒与叙述者站在车厢里的画面](docs/images/player-editorial.png)](docs/images/player-editorial.png)

<sub>《搏击俱乐部》（1999） · 导演 大卫·芬奇 · <a href="https://stillslab.com/gallery/fight-club">片帧来源 StillsLab</a>。播放器界面与进度仅作演示，影片未随软件分发。</sub>

## 开第一场

| 平台 | 怎么开始 |
| --- | --- |
| [Windows x64](使用说明.md#windows-x64) | 把整个 ZIP 解压到可写目录，双击 `Togata.exe`。不用另装播放器、SDK 或翻译模型。 |
| [Android 8.0 及以上](使用说明.md#android) | 3.1.0 安装包稍后补发，目前提供原签名的 3.0.0，支持 `arm64-v8a` 和 `x86_64` 设备。 |
| [iOS 15 及以上](使用说明.md#ios) | [Togata-iOS.ipa](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-iOS.ipa) 未签名，需要自行签名后安装。 |
| [macOS · Apple 芯片](使用说明.md#macos) | 先用 Homebrew 安装 `mpv`，再解压 [Togata-macOS.zip](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-macOS.zip) 打开应用。 |

第一次打开 Windows 版，可以选「只用随附片库」。把你自己的《搏击俱乐部》视频文件拖进窗口，电影就开始了。

看到上图里泰勒穿着红皮衣站在车厢里的那一幕，按 `S` 留一帧。只要开着「记住观看进度」，下次去「历史 → 我的留影」点这张图，就能回到这个镜头。

一次拖进多部电影，或按 `Ctrl+O` 选「添加到片库」，Togata 只记下文件位置，不移动原片。`Ctrl+O` 也能打开链接、种子和 M3U、JSON、TXT 片单。随附片库里的远程影片仍需联网。

<details>
<summary>Windows 的资料存在哪儿？从 2.0 怎么升级？</summary>

片库、设置、截图和缓存默认放在 `Togata.exe` 旁的 `userdata` 目录。用过 `userdata.path` 或内置更新时，先到「片源与设置 → 存储与隐私」看一眼实际位置，清理旧程序时别把资料一起删了。

2.0 的更新器无法安装 3.0。请手动下载 Windows 版，解压到新目录，保留旧资料。在「存储与隐私」点「从 Togata 2.0 导入」，片库与历史、放映设置、翻译 API 可以分开选。[迁移与更新说明](使用说明.md#数据与更新)

</details>

## 字幕与预译

**Windows**　按 `C` 选字幕，也可以把 SRT、VTT、ASS 或 SSA 文件拖进窗口。自动选轨会优先找完整中文字幕。想看外语片时，在「片源与设置 → 放映 → 字幕翻译 API」启用默认服务，再打开「自动选择字幕」和「文字字幕自动翻译」。找不到中文时，播放器会按进度预译标明外语的内封、随片或外挂文字字幕。

**Android**　在「我的 → 字幕翻译 API」启用服务并设为当前。播放时点「字幕」，选好随片字幕或导入 UTF-8 编码的 SRT、WebVTT 文件，再点「提前预译」。内封文字轨只能显示原文。

两端都只把当前进度附近的字幕文字发给你选的服务商，服务商可能计费。翻译失败时会恢复原文。3.0 不做语音听译。

## 联网与隐私

在 Windows 的「片源与设置 → 片源」里可以选择或导入在线片源。向实时站点搜片时，对方会收到片名。

如果只有海报加载慢，可以单独给海报开「自动择优」，让播放线路继续跟随系统。各站也可以单独设为直连，不会改动系统代理。[网络加速与线路读数](使用说明.md#网络加速)

> 使用 BT 时，其他节点可能看到你的 IP，你的设备也可能上传已收到的分片。请只播放和分享你有权使用的内容。

## 参与开发

四个平台共用根目录的 Flutter 工程和 Dart 片库代码。Windows 用 libmpv 放映，[Rust 媒体中继](stream/README.md)负责探测和预读，[独立的 .NET 服务](media/README.md)用 MonoTorrent 处理 BT。Android 用 Media3 播放，BT 传输交给 libtorrent4j。iOS 和 macOS 使用 libmpv 和[共用的 Rust BT 传输层](apple/bt/)。

[构建与测试](BUILDING.md)　·　[开发约定](AGENTS.md)　·　[更新记录](CHANGELOG.md)　·　[路线图](ROADMAP.md)

## 片尾致谢

Togata 这个名字来自藤本树《炎拳》里爱拍电影的导演トガタ。头像的灵感来自[《再见绘梨》](https://books.shueisha.co.jp/items/contents.html?isbn=978-4-08-883167-1)。

感谢 [Kazumi](https://github.com/Predidit/Kazumi) 和 [KazumiRules](https://github.com/Predidit/KazumiRules) 给了我把搜片、选版和放映放进同一个窗口的灵感。

<details>
<summary>开发工具、开源项目与影片来源</summary>

- **片源检索**　[LibreTV](https://github.com/LibreSpark/LibreTV)、[MacCMS V10](https://github.com/magicblack/maccms10)、[LunaTV 配置](https://github.com/hafrey1/LunaTV-config)、[vod-source](https://github.com/cms-player/vod-source) 提供接口与目录参考。
- **桌面放映**　[Flutter](https://flutter.dev/)、[Dart](https://dart.dev/)、[Rust](https://www.rust-lang.org/)、[.NET](https://dotnet.microsoft.com/)、[mpv](https://github.com/mpv-player/mpv)、[FFmpeg](https://ffmpeg.org/)、[libass](https://github.com/libass/libass) 与 [zhongfly 的 Windows 构建](https://github.com/zhongfly/mpv-winbuild)。[本项目采用的版本与许可](native/win-x64/licenses/libmpv/NOTICE.txt)。
- **BT 传输**　[MonoTorrent](https://github.com/alanmcgovern/monotorrent)、[libtorrent4j](https://github.com/aldenml/libtorrent4j) 与 [libtorrent](https://www.libtorrent.org/)。[组件许可](android/src/main/assets/BT-LICENSES.txt)
- **字幕**　感谢 [Morevna 字幕协作团队](https://github.com/morevnaproject-org/subtitles-translation)。
- **移动放映**　[AndroidX](https://github.com/androidx/androidx)、[Media3](https://github.com/androidx/media)、[OkHttp](https://github.com/square/okhttp)、[Okio](https://github.com/square/okio)、[Kotlin](https://github.com/JetBrains/kotlin)、[Guava](https://github.com/google/guava) 和 [Public Suffix List](https://publicsuffix.org/)。[依赖与版本](android/media.lock.json) · [组件声明](android/src/main/assets/NOTICES.txt)。
- **字形与工具**　[得意黑 Smiley Sans](https://github.com/atelier-anchor/smiley-sans) 让片名有了倾斜的笔画。[Pillow](https://github.com/python-pillow/Pillow)、[Requests](https://github.com/psf/requests)、[Robolectric](https://github.com/robolectric/robolectric) 与 [Cua](https://github.com/trycua/cua) 用于素材准备、构建或测试。
- **银幕上的作品**　[Blender Studio](https://studio.blender.org/films/)、[Netflix Open Content](https://opencontent.netflix.com/)、[Internet Archive](https://archive.org/)、[Wikimedia Commons](https://commons.wikimedia.org/)、[NASA SVS](https://science.nasa.gov/svs/)、[Morevna Project](https://morevnaproject.org/)、[Pepper & Carrot](https://www.peppercarrot.com/)、[Valkaama](https://www.valkaama.com/) 和 [Xiph](https://media.xiph.org/)。感谢创作者、译者、字幕贡献者和档案维护者。各片出处、许可与修改记录见[作品署名](content/CREDITS.md)。
- **影片资料**　感谢 [Wikidata](https://www.wikidata.org/)、[TMDB](https://www.themoviedb.org/)、[Deng Fuping](https://www.kaggle.com/datasets/dengfuping/douban-movies-dataset)、[asaniczka](https://www.kaggle.com/datasets/asaniczka/tmdb-movies-dataset-2023-930k-movies)、[mechatronixs](https://www.kaggle.com/datasets/mechatronixs/tmdb-movies-dataset-20212025) 和 [alanvourch](https://www.kaggle.com/datasets/alanvourch/tmdb-movies-daily-updates)。完整来源见[数据与图片署名](content/CATALOG-CREDITS.md)。

</details>

<img src="content/images/discover/tmdb.png" width="112" alt="TMDB">

<sub>This product uses the TMDB API but is not endorsed or certified by TMDB.</sub>

---

## 许可证

Copyright © 2026 Togata contributors

Togata 的原创程序代码采用 [GNU GPL 第 3 版（GPL-3.0-only）](LICENSE)。[绘梨同人图标](docs/图标.md)未经原作方授权。图标、影片、剧照、字幕、数据、[字体](content/fonts/OFL.txt)及第三方组件的权利与许可各自独立。
