<p align="center">
  <img src="docs/images/masthead.svg" alt="Togata 电影时间线" width="100%">
</p>

<img src="resources/Eri.png" alt="绘梨" width="112" align="right">

# Togata

[![最新版](https://img.shields.io/github/v/release/M1gr4ine/Togata?style=flat-square&label=Release&color=e55635)](https://github.com/M1gr4ine/Togata/releases/latest)
[![Windows x64](https://img.shields.io/badge/Windows-x64-323b47?style=flat-square)](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-Windows-x64.zip)
[![Android 8.0+](https://img.shields.io/badge/Android-8.0%2B-38634a?style=flat-square)](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-Android.apk)
[![Rust](https://img.shields.io/badge/Rust-9c4226?style=flat-square&logo=rust&logoColor=white)](stream/)
[![Flutter](https://img.shields.io/badge/Flutter-02569b?style=flat-square&logo=flutter&logoColor=white)](https://flutter.dev/)
[![Dart](https://img.shields.io/badge/Dart-0175c2?style=flat-square&logo=dart&logoColor=white)](lib/)
[![GPL-3.0-only](https://img.shields.io/badge/License-GPL--3.0--only-825442?style=flat-square)](LICENSE)

一款安静的电影播放器。翻开片库，挑好片源，拉上窗帘就能入座。

**[下载 Windows 版](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-Windows-x64.zip)**　·　**[下载 Android 版](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-Android.apk)**　·　[使用说明](使用说明.md)　·　[版本与校验值](https://github.com/M1gr4ine/Togata/releases/latest)

<br clear="right">

[![《搏击俱乐部》中泰勒与叙述者站在车厢里的画面](docs/images/player-editorial.png)](docs/images/player-editorial.png)

<sub>《搏击俱乐部》（1999） · 导演 大卫·芬奇 · <a href="https://stillslab.com/gallery/fight-club">片帧来源 StillsLab</a>。播放器界面与进度仅作演示，影片未随软件分发。</sub>

## 放映指南

### 找电影

记得片名，直接搜。想随便逛逛，就按类型、年代或片长慢慢翻。普通片库和 BT 片库分别记住筛选条件和浏览位置。今晚看不完的片子，可以先放进「想看」。

### 在电脑上看

把本地电影拖进窗口就能放映。播放时点「画质」，在普通片源和 BT 片源之间切换，再按 4K、1080p 等档位筛选。列表里标出了哪些是片源标称、哪些已经实测。选中具体线路后才会换源。

按 `C` 切换字幕，按 `S` 留下喜欢的一帧。中途离场，下次打开可以接着看。

### 在手机上看

在「发现」找一部电影，点海报看详情。片库左右滑动可以切换普通片库与 BT 片库。内置播放器能记住进度，也可以打开 SRT 或 WebVTT 字幕。在「我的」里配置翻译 API 后，随片和导入的文字字幕都能提前翻译。[手机操作指南](使用说明.md#android)

### 字幕与网络

Windows 会优先选择完整中文字幕。只有外语文字字幕时，开启「自动选择字幕」和「文字字幕自动翻译」，再启用默认翻译 API，就能按进度提前翻译。服务商会收到播放位置附近的字幕片段，可能计费。

在「片源与设置」里可按站点选择跟随系统、自动择优或直连，不会改变系统代理。

> 使用 BT 时，其他节点可能看到你的 IP，已收到的分片也可能被分享。请只播放和分享你有权使用的内容。

## 参与开发

Flutter 和 Dart 负责界面与片库。Windows 用 libmpv 放映，Rust 负责媒体中继，独立的 .NET 服务负责 BT 传输。Android 使用 Media3 和 libtorrent4j。

[构建与测试](BUILDING.md)　·　[更新记录](CHANGELOG.md)　·　[路线图](ROADMAP.md)

## 片尾致谢

Togata 这个名字来自藤本树《炎拳》里爱拍电影的导演トガタ。头像的灵感来自[《再见绘梨》](https://books.shueisha.co.jp/items/contents.html?isbn=978-4-08-883167-1)。

感谢 [Kazumi](https://github.com/Predidit/Kazumi) 和 [KazumiRules](https://github.com/Predidit/KazumiRules) 给了我把搜片、选版和放映放进同一个窗口的灵感。

<details>
<summary>开发工具、开源项目与影片来源</summary>

- **片源检索**　[LibreTV](https://github.com/LibreSpark/LibreTV)、[MacCMS V10](https://github.com/magicblack/maccms10)、[LunaTV 配置](https://github.com/hafrey1/LunaTV-config)、[vod-source](https://github.com/cms-player/vod-source) 提供接口与目录参考。
- **桌面放映**　[Flutter](https://flutter.dev/)、[Dart](https://dart.dev/)、[Rust](https://www.rust-lang.org/)、[.NET](https://dotnet.microsoft.com/)、[mpv](https://github.com/mpv-player/mpv)、[FFmpeg](https://ffmpeg.org/)、[libass](https://github.com/libass/libass) 与 [zhongfly 的 Windows 构建](https://github.com/zhongfly/mpv-winbuild)。[本项目采用的版本与许可](native/win-x64/licenses/libmpv/NOTICE.txt)。
- **BT 传输**　[MonoTorrent](https://github.com/alanmcgovern/monotorrent)、[libtorrent4j](https://github.com/aldenml/libtorrent4j) 与 [libtorrent](https://www.libtorrent.org/)。[组件许可](platform/android/src/main/assets/BT-LICENSES.txt)
- **字幕**　感谢 [Morevna 字幕协作团队](https://github.com/morevnaproject-org/subtitles-translation)。
- **移动放映**　[AndroidX](https://github.com/androidx/androidx)、[Media3](https://github.com/androidx/media)、[OkHttp](https://github.com/square/okhttp)、[Okio](https://github.com/square/okio)、[Kotlin](https://github.com/JetBrains/kotlin)、[Guava](https://github.com/google/guava) 和 [Public Suffix List](https://publicsuffix.org/)。[依赖与版本](platform/android/media.lock.json) · [组件声明](platform/android/src/main/assets/NOTICES.txt)。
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
