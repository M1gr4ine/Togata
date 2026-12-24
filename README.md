![Togata · 电影停在第十二秒第十三帧](docs/images/masthead.svg)

<img src="next/resources/Eri.png" align="right" width="92" alt="绘梨同人头像">

# Togata

一款电影播放器。输入片名，浏览片库并比较可用版本，给下一场电影留一点时间。

**Togata 3.0.0 已在 Windows x64 发布。** Android 正式版为 2.0.0，3.0 手机客户端仍在开发。[使用说明](next/使用说明.md) · [构建与测试](next/README.md) · [路线图](ROADMAP.md) · [更新记录](CHANGELOG.md)

**[下载 Windows x64 正式版](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-Windows-x64.zip)** · **[下载 Android 2.0.0](https://github.com/M1gr4ine/Togata/releases/download/v2.0.0/Togata-Android.apk)** · [所有正式版本](https://github.com/M1gr4ine/Togata/releases)

**从 Windows 2.0 升级**请手动下载 ZIP，完整解压到新目录并运行 `Togata.exe`。旧版更新器无法安装 3.0。保留原目录，在新版「片源与设置 → 存储与隐私 → 从 Togata 2.0 导入」中选择要迁移的资料。

## Windows 3.0

普通片库的典藏和精选等目录按每页 36 部浏览，页码位于片库顶部，本页至少有 12 部时列表底部也有页码。点击当前页可在居中窗口跳转。本机片单与 BT 片库保持连续滚动。筛选栏显示类别与当前值，展开「画质」可调整画质设置。在线综合目录按各站返回结果逐页汇集，不提供「最后一页」。

输入片名先查看本地结果，提交搜索后查询选中的在线片源。普通片库和 BT 片库分别保留搜索词、筛选和位置。Windows 支持本地文件、字幕、BT 版本、历史和留影。文字字幕可选用 API 提前翻译，无需安装本地模型。[Windows 使用说明](next/使用说明.md)

网络线路可按支持的站点选择跟随系统、自动择优或直连。自动择优根据实际请求采样，系统代理和本机 Fake-IP 只在支持的受限场景下使用。实际速度与网络环境和片源有关。

> 浏览海报不会启动 BT 下载。P2P 节点可能看到你的 IP，已收到的分片也可能被分享。请只访问和分享你有权使用的内容。

[![2.0 电影刊物播放器示意图](docs/images/player-editorial.png)](docs/images/player-editorial.png)

<sub>图为 2.0 的 WPF 播放器示意。《搏击俱乐部》（1999） · 导演大卫·芬奇 · <a href="https://stillslab.com/gallery/fight-club">片帧来源 StillsLab</a>。影片未随软件分发。</sub>

## Android 开发版

3.0 手机前端目前支持浏览、搜索、想看和 BT 目录浏览。随附视频与符合条件的 HTTPS 直链交给设备上的系统播放器打开。BT 播放、HLS 片源核验、API 字幕预译和续播尚未接入。画面与交互仍在开发中。

开发包使用 `app.togata.next` 包名和调试签名，支持 Android 8.0 及以上版本的 arm64-v8a 与 x86_64 设备。APK 在 `outputs/Togata-Next-Android.apk`，可与 2.0 并存。调试签名包用于开发，不能直接作为正式发行包。

## 从源码构建

在 Windows x64 上准备 PowerShell 7、Flutter、Rust MSVC、.NET 10 SDK、Python 3、MSVC x64 和 Windows SDK。首次构建需要准备依赖。Windows 构建与便携包命令如下。

```powershell
./next/build.ps1
./next/package.ps1
```

Windows 客户端位于 `outputs/Togata-Next/Togata.exe`，请保留整个目录。依赖已缓存时可给构建脚本加 `-Offline`。

Android 构建还需要 Java 17 或 21、Android SDK 35 和 Gradle 8.11.1。脚本优先使用仓库里的 `.tools/next-android` 工具和缓存，也支持配置环境中的工具。完整缓存就绪后执行。

```powershell
./next/build-android.ps1 -Offline
```

[详细构建、测试和新旧对照](next/README.md) · [Windows 使用说明](next/使用说明.md) · [3.0 源码](next/) · [2.0 历史源码](https://github.com/M1gr4ine/Togata/tree/b3ca9cb)

2.0 历史记录保留在 Git。若要重跑两代对照，可将 `b3ca9cb` 检出到独立目录，并通过 `-LegacyRoot` 提供给对照脚本。[历史对照方法](next/README.md#新旧对照)

## 片尾致谢

Togata 这个名字来自藤本树《炎拳》里爱拍电影的导演トガタ。头像的灵感来自[《再见绘梨》](https://books.shueisha.co.jp/items/contents.html?isbn=978-4-08-883167-1)。

感谢 [Kazumi](https://github.com/Predidit/Kazumi) 和 [KazumiRules](https://github.com/Predidit/KazumiRules) 给了我把搜片、选版和放映放进同一个窗口的灵感。

<details>
<summary>开发工具、开源项目与影片来源</summary>

- **片源检索**　[LibreTV](https://github.com/LibreSpark/LibreTV)、[MacCMS V10](https://github.com/magicblack/maccms10)、[LunaTV 配置](https://github.com/hafrey1/LunaTV-config)、[vod-source](https://github.com/cms-player/vod-source) 提供接口与目录参考。
- **桌面放映**　[Flutter](https://flutter.dev/)、[Dart](https://dart.dev/)、[Rust](https://www.rust-lang.org/)、[.NET](https://dotnet.microsoft.com/)、[WPF](https://github.com/dotnet/wpf)、[mpv](https://github.com/mpv-player/mpv)、[FFmpeg](https://ffmpeg.org/)、[libass](https://github.com/libass/libass) 与 [zhongfly 的 Windows 构建](https://github.com/zhongfly/mpv-winbuild)。[本项目采用的版本与许可](native/win-x64/licenses/libmpv/NOTICE.txt)。
- **BT 传输**　[MonoTorrent](https://github.com/alanmcgovern/monotorrent)。
- **字幕**　感谢 [Morevna 字幕协作团队](https://github.com/morevnaproject-org/subtitles-translation)。
- **2.0 移动放映**　[AndroidX](https://github.com/androidx/androidx)、[Media3](https://github.com/androidx/media)、[OkHttp](https://github.com/square/okhttp)、[Okio](https://github.com/square/okio)、[Kotlin](https://github.com/JetBrains/kotlin)、[Guava](https://github.com/google/guava) 和 [Public Suffix List](https://publicsuffix.org/)。[2.0 依赖与版本](https://github.com/M1gr4ine/Togata/blob/b3ca9cb/android/deps.lock.json)。
- **字形与工具**　[得意黑 Smiley Sans](https://github.com/atelier-anchor/smiley-sans) 让片名有了倾斜的笔画。[Pillow](https://github.com/python-pillow/Pillow)、[Requests](https://github.com/psf/requests)、[Robolectric](https://github.com/robolectric/robolectric) 与 [Cua](https://github.com/trycua/cua) 用于素材准备、构建或测试。
- **银幕上的作品**　[Blender Studio](https://studio.blender.org/films/)、[Netflix Open Content](https://opencontent.netflix.com/)、[Internet Archive](https://archive.org/)、[Wikimedia Commons](https://commons.wikimedia.org/)、[NASA SVS](https://science.nasa.gov/svs/)、[Morevna Project](https://morevnaproject.org/)、[Pepper & Carrot](https://www.peppercarrot.com/)、[Valkaama](https://www.valkaama.com/) 和 [Xiph](https://media.xiph.org/)。感谢创作者、译者、字幕贡献者和档案维护者。各片出处、许可与修改记录见[作品署名](content/CREDITS.md)。
- **影片资料**　感谢 [Wikidata](https://www.wikidata.org/)、[TMDB](https://www.themoviedb.org/)、[Deng Fuping](https://www.kaggle.com/datasets/dengfuping/douban-movies-dataset)、[asaniczka](https://www.kaggle.com/datasets/asaniczka/tmdb-movies-dataset-2023-930k-movies)、[mechatronixs](https://www.kaggle.com/datasets/mechatronixs/tmdb-movies-dataset-20212025) 和 [alanvourch](https://www.kaggle.com/datasets/alanvourch/tmdb-movies-daily-updates)。完整来源见[数据与图片署名](content/CATALOG-CREDITS.md)。

</details>

<img src="content/images/discover/tmdb.png" width="112" alt="TMDB">

<sub>This product uses the TMDB API but is not endorsed or certified by TMDB.</sub>

---

Togata 的原创程序代码以 [MIT](LICENSE) 开源。[绘梨同人图标](docs/图标.md)未经原作方授权。图标、影片、剧照、字幕、数据、[字体](content/fonts/OFL.txt)及第三方组件的权利与许可各自独立。
