![Togata · 电影停在第十二秒第十三帧](docs/images/masthead.svg)

<img src="src/Togata.App/Assets/Eri.png" align="right" width="92" alt="绘梨同人头像">

# Togata

一款支持 Windows 和 Android 的电影播放器。搜一次片名，就能比较不同片源的版本。看到一半遇到卡顿，可以直接在播放器里换线路。

**[下载 Windows x64 便携版](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-Windows-x64.zip)**　·　**[下载 Android 8.0+ 安装包](https://github.com/M1gr4ine/Togata/releases/latest/download/Togata-Android.apk)**　·　[所有版本](https://github.com/M1gr4ine/Togata/releases)

[Windows 使用说明](docs/使用说明.md)　·　[Android 使用说明](docs/安卓.md)　·　[从源码构建](#从源码构建)　·　[路线图](ROADMAP.md)　·　[更新记录](CHANGELOG.md)　·　[片尾致谢](#片尾致谢)

<sub>下载链接指向最新正式版。下文和配图以当前源码为准，部分功能可能尚未发布。</sub>

[![《搏击俱乐部》车厢一幕，泰勒侧身，身旁是爱德华·诺顿饰演的叙述者](docs/images/player-editorial.png)](docs/images/player-editorial.png)

<sub>《搏击俱乐部》（1999） · 导演 大卫·芬奇 · <a href="https://stillslab.com/gallery/fight-club">片帧来源 StillsLab</a>。播放器界面由 Togata 的 WPF 组件离线生成，时间和播放信息为演示数据。影片未随软件分发。</sub>

Windows 解压整个文件夹后运行 `Togata.exe`，Android 直接安装 APK。想离线试播，可以搜《迪克西的日常》，这是唯一随包附带的完整影片。

## 今晚看什么

**知道要看哪一部**　第一次打开时选好[常用片源](docs/片源选择.md)，拿不准就点「推荐」。试着搜 `小城之春 1948`，年份能帮你找到费穆的那一版。输入时先查本地片库，提交后再查勾选的站点，把同一部电影的线路放在一起。

**只剩半小时**　在 Windows 上打开「随机放映」，选「30 分钟」，从「想看」里抽一部。Togata 算的是剩余时间。比如《小城之春》全长约 93 分钟，昨天看到第 70 分钟，今晚也能抽到它。

手机上的「按时长挑片」按整部电影的片长筛选，优先推荐「想看」里还没看过的电影。

**电影已经在硬盘上**　把视频拖进 Windows 窗口就能播。字幕可以和视频放在同一个文件夹里，比如 `小城之春.mkv` 和 `小城之春.zh-Hans.srt`，也可以开播后再拖入。

[![电影刊物深色首页](docs/images/editorial.png)](docs/images/editorial.png) | [![电影刊物浅色首页](docs/images/editorial-light.png)](docs/images/editorial-light.png)
:--:|:--:
**电影刊物 · 深色** | **电影刊物 · 浅色**

两端都可以在「外观」里切换「电影刊物」的深浅配色。

## 同一部电影，选哪个版本

在「片库」顶部切换「普通片库」和「BT 片库」。

**普通片库**默认优先播放 1080p，浏览时仍显示全部画质。选「4K」后，只显示核实过尺寸的 4K 影片。选「自动」可恢复显示全部影片。

**BT 片库**按站点标注的画质筛选。在 Windows 播放器右上角点开「播放信息」，可以查看实际分辨率。

在 Windows 播放器底部点「画质」，可以在直连和 BT 版本之间切换。查找其他版本时，原片继续播放。切到已核验、片长相符的版本能接着看。片长不同，或 BT 版本只有站点标注，都会从头播放。BT 连不上时，可以点「返回原直连」试着回到切换前的位置。

Windows 上，BT 影片和普通影片共用一份「想看」。开启观看记录后，下次续播同一版本会往前倒 5 秒，方便接上上一句对白。

> 浏览海报不会启动 BT 下载。使用 P2P 时，其他节点能看到你的 IP，你也可能上传已收到的分片。请只播放有权访问的内容，使用 P2P 时还需有权分享。

<details>
<summary>BT 核验、网络线路和隐私</summary>

在线搜索、加载海报和预热会按设置向相应服务请求片名、图片或视频片段。部分 BT 海报来自 Metahub，服务能看到 IP 和影片的 IMDb 编号。想看和观看记录保存在本机。

Windows 可以在「片库 → 核验 BT 片源」批量试播，也能打开磁力链接或拖入 `.torrent` 文件。播放器先检查清单，再选取正片，视频分片写入临时文件和解码前都要通过系统防护扫描。扫描无法保证整片安全。临时文件可能占用整部电影的空间，正常退出播放后清理。

Android 在确认页选择「在 Togata 播放」可以边下边播。也可以复制磁力链接，或交给外部 BT 客户端处理。

Windows 在「片源与设置 → 片源 → 网络加速 → 线路规则」中可以按站点或分组设置连接方式。例如，只给海报站开启「自动择优」，其他请求仍跟随系统。「自动择优」和「直连」都可能绕过系统代理，规则不影响 BT 节点连接。

[BT 片库与核验](docs/BT大片.md)　·　[缓冲与换线](docs/使用说明.md#bt-看一会儿就缓冲怎么办)　·　[网络线路](docs/使用说明.md#按片源选择网络线路)

</details>

## 字幕和听译

Windows 播放时按 **C** 或点字幕按钮，直接选择内置、随片或外挂字幕。内置轨会列出编号、语言和片方提供的标题，同一语言的多条轨道可以分别选择。点「关闭字幕」可关掉字幕和听译，右上角「文件与时间」可导入字幕或微调同步。

| 影片情况 | 在字幕菜单里怎么选 |
| --- | --- |
| 已有中文字幕 | 直接选中文轨。开启自动选择后，播放器会优先使用简体中文。 |
| 视频内封了外语文字字幕 | 点「内置字幕预译」，选要翻译的原文轨。译文按原时间轴显示，译文尚未就绪时继续显示原文。再点一次可切回原文。 |
| 有单独的 SRT、WebVTT 或随片文字字幕 | 选中字幕后点「提前预译」。本地视频也可以直接拖入字幕文件。 |
| 没有可用的文字字幕 | 「提前预译」会预读本地文件或已缓存的音频。「实时听译」直接识别正在播放的对白。 |

**本地还是 API？** 用菜单上方的滑块切换。默认在本地英译中，听译自动匹配语种，判断不出时按英语处理，中文原声直接听写。想翻译日语、韩语等外语文字轨，可在「片源与设置 → 放映 → [字幕翻译 API](docs/使用说明.md#可选的字幕翻译-api)」预先保存多套配置。播放时可按供应商和模型切换。支持最多 20 套配置，内置 [OpenAI、DeepSeek 等 17 家供应商的模型选项](docs/使用说明.md#内置接口与模型)。

文字预译只处理当前和接下来 **20 秒内** 的台词，每批最多 **8 条**。暂停后不发起新批次，跳转会跳过中间的内容。使用 API 时只发送当批文字，音视频和整份字幕文件留在本机。服务商可能对已发出的请求计费。

图片字幕（如 PGS）可以选轨显示，压在画面里的字幕无法单独关闭，两者都不能直接做文字预译。本机模型需要支持 AVX2 的处理器，Whisper 听译还需要 Windows 内部版本 20348 或更高，支持 Vulkan 加速和 CPU 回退。识别和翻译都可能出错。[字幕与翻译](docs/画质与翻译.md) · [听译抽检](docs/听译抽检.md)

**Android** 在「放映设置 → 字幕翻译 API」管理多套配置，供应商和模型预设与 Windows 一致。出画后选一条外语文字字幕，点「字幕 → 自动翻译为中文 → API 提前预译」，选择配置并确认发送。带时间轴的随片、导入和 WebVTT 字幕按进度分批翻译。播放器只提供当前句的内封轨可能有延迟。手机也可使用系统翻译和 LibreTranslate。[手机版字幕说明](docs/安卓.md#自动翻译外语字幕)

## Windows 和 Android 功能对照

| | [Windows x64](docs/使用说明.md) | [Android 8.0+](docs/安卓.md) |
| --- | --- | --- |
| 挑片 | 从「想看」里按剩余时间随机抽片 | 按整部电影的片长筛选 |
| 字幕 | 内置字幕选轨、文字预译、Whisper 听译，可选本地或 API 翻译 | 内封选轨、字幕导入、API 文字预译、系统翻译和 LibreTranslate |
| BT | 内置播放，可在「画质」里换源 | 内置播放，也可复制磁力链接或交给外部客户端 |
| 检查更新 | 在「片源与设置 → 关于」检查，下载并校验后点「重启并更新」 | 在「放映设置」检查，用浏览器下载 APK |

## 从源码构建

在 Windows x64 上准备 PowerShell 7、Git 和 Python 3.10 或更高版本。构建桌面版需要 .NET 10 SDK，构建 Android 版需要 JDK 21。首次构建会联网获取依赖。

```powershell
git clone https://github.com/M1gr4ine/Togata.git
Set-Location Togata
python -m pip install pillow requests
```

<details>
<summary><b>Windows</b>　运行测试，生成便携版，可选同步桌面快捷方式</summary>

```powershell
./tools/Build-Windows.ps1 -Test
./outputs/Togata/Togata.exe
```

脚本会准备并校验 libmpv、[英中翻译模型](tools/translation-assets.json)和 [Whisper 模型](tools/whisper-prepare.py)。分发时保留整个 `outputs/Togata/` 目录。首次构建成功后，可用 `./tools/Build-Windows.ps1 -Offline -OnlyTest` 离线跑回归测试。

如需让桌面的 `Togata.lnk` 跟随本机构建，在仓库根目录新建 `Togata.Desktop.local.json`，写入 `{"followWindowsBuilds":true}`。设置仅在本机生效。构建和校验成功后，脚本会同步快捷方式的目标、起始目录和图标，包括用 `-Folder` 指定的目录。临时构建可加 `-SkipDesktopShortcut`。仅测试、构建失败或普通 `dotnet build` 都不会切换入口。

</details>

<details>
<summary><b>Android</b>　构建并签名 APK</summary>

首次构建用 `--new-key` 创建自己的签名密钥。

```powershell
python -B android/build.py --new-key
```

后续构建运行 `python -B android/build.py`。安装包在 `outputs/Togata-Android.apk`。请备份密钥，覆盖安装需要沿用原签名。[依赖、签名与框架测试](docs/安卓.md)

</details>

<details>
<summary>生成首页和播放器测试图</summary>

在项目根目录执行下列命令。每次换一个尚未使用的输出名，避免覆盖以前的对照图。

```powershell
python -B tools/whisper-prepare.py
python -B tools/translation-prepare.py
dotnet build Togata.slnx -c Release --artifacts-path artifacts/layout
dotnet artifacts/layout/bin/Togata.Layout.Specs/release/Togata.Layout.Specs.dll --output-name home1
dotnet artifacts/layout/bin/Togata.PlayerLayout.Specs/release/Togata.PlayerLayout.Specs.dll --output-name player1
```

PNG 和检查结果写入对应 DLL 旁边的同名子目录。测试使用随包的开放电影素材，播放器测试图与上方演示图使用不同片帧。测试在内存中排版，不读取个人片库。播放器图旁的 JSON 用 `missed` 和 `clipped` 标记被挡住的控件和裁切的文字，`states.json` 记录外观和播放状态。原生弹窗、鼠标拖动和手机触控需要另行测试。

</details>

<details>
<summary>在本机打包与核对版本</summary>

在同一份干净的 Git 检出中构建完两个平台后，运行 `python -B tools/package.py`。脚本会检查桌面组件的提交号、两个平台的版本与随包素材，再生成 Windows 便携包、当前提交的源码包及包含 APK 的 SHA-256 清单。文件放在 `outputs/`，不会自动上传。

想同时保留旧版时，Windows 构建可加 `-Folder Togata-X.Y.Z`（将 `X.Y.Z` 换成当前项目版本），打包时加 `--versioned`。再次生成同名压缩包需显式加 `--replace`。

</details>

### 代码和实测记录

- Windows 使用 [C# / WPF](src/Togata.App/)、[libmpv](src/Togata.Playback/) 和 [MonoTorrent](src/Togata.Torrent/)。Android 使用 [Java / Android Views](android/src/app/togata/) 和 [Media3 / ExoPlayer](android/src/app/togata/Playback.java)。
- [影片匹配](src/Togata.Core/) · [片源适配](src/Togata.Providers/) · [HLS 点播](src/Togata.Streaming/) · [字幕翻译](src/Togata.Translation/) · [语音听译](src/Togata.Speech/)
- [播放引擎](docs/播放引擎.md) · [拖动性能](docs/拖动性能.md) · [画质统计](docs/精选片库.md) · [片源实测](docs/片源实测.md) · [封面缓存](docs/封面.md)

## 片尾致谢

Togata 这个名字来自藤本树《炎拳》里爱拍电影的导演トガタ。头像的灵感来自[《再见绘梨》](https://books.shueisha.co.jp/items/contents.html?isbn=978-4-08-883167-1)。

感谢 [Kazumi](https://github.com/Predidit/Kazumi) 和 [KazumiRules](https://github.com/Predidit/KazumiRules) 给了我把搜片、选版和放映放进同一个窗口的灵感。

<details>
<summary>开发工具、开源项目与影片来源</summary>

- **片源检索**　[LibreTV](https://github.com/LibreSpark/LibreTV)、[MacCMS V10](https://github.com/magicblack/maccms10)、[LunaTV 配置](https://github.com/hafrey1/LunaTV-config)、[vod-source](https://github.com/cms-player/vod-source) 提供接口与目录参考。
- **桌面放映**　[.NET](https://dotnet.microsoft.com/)、[WPF](https://github.com/dotnet/wpf)、[mpv](https://github.com/mpv-player/mpv)、[FFmpeg](https://ffmpeg.org/)、[libass](https://github.com/libass/libass) 与 [zhongfly 的 Windows 构建](https://github.com/zhongfly/mpv-winbuild)。[本项目采用的版本与许可](native/win-x64/licenses/libmpv/NOTICE.txt)。
- **BT 与听译**　[MonoTorrent](https://github.com/alanmcgovern/monotorrent)、[Whisper](https://github.com/openai/whisper)、[whisper.cpp](https://github.com/ggml-org/whisper.cpp)、[Whisper.net](https://github.com/sandrohanea/whisper.net) 和 NAudio。[听译组件与许可](native/win-x64/licenses/speech/NOTICE.txt)。
- **字幕翻译**　[Mozilla Translations](https://github.com/mozilla/translations)、[Bergamot](https://github.com/browsermt/bergamot-translator)、[BergamotTranslatorSharp](https://github.com/Freeesia/BergamotTranslatorSharp) 与 [LibreTranslate](https://github.com/LibreTranslate/LibreTranslate)。感谢 [Morevna 字幕协作团队](https://github.com/morevnaproject-org/subtitles-translation)。[本机模型和组件说明](native/win-x64/licenses/translation/NOTICE.txt)。
- **移动放映**　[AndroidX](https://github.com/androidx/androidx)、[Media3](https://github.com/androidx/media)、[OkHttp](https://github.com/square/okhttp)、[Okio](https://github.com/square/okio)、[Kotlin](https://github.com/JetBrains/kotlin)、[Guava](https://github.com/google/guava) 和 [Public Suffix List](https://publicsuffix.org/)。[依赖与版本](android/deps.lock.json)。
- **字形与工具**　[得意黑 Smiley Sans](https://github.com/atelier-anchor/smiley-sans) 让片名有了倾斜的笔画。[Pillow](https://github.com/python-pillow/Pillow)、[Requests](https://github.com/psf/requests)、[Robolectric](https://github.com/robolectric/robolectric) 与 [Cua](https://github.com/trycua/cua) 用于素材准备、构建或测试。
- **银幕上的作品**　[Blender Studio](https://studio.blender.org/films/)、[Netflix Open Content](https://opencontent.netflix.com/)、[Internet Archive](https://archive.org/)、[Wikimedia Commons](https://commons.wikimedia.org/)、[NASA SVS](https://science.nasa.gov/svs/)、[Morevna Project](https://morevnaproject.org/)、[Pepper & Carrot](https://www.peppercarrot.com/)、[Valkaama](https://www.valkaama.com/) 和 [Xiph](https://media.xiph.org/)。感谢创作者、译者、字幕贡献者和档案维护者。各片出处、许可与修改记录见[作品署名](content/CREDITS.md)。
- **影片资料**　感谢 [Wikidata](https://www.wikidata.org/)、[TMDB](https://www.themoviedb.org/)、[Deng Fuping](https://www.kaggle.com/datasets/dengfuping/douban-movies-dataset)、[asaniczka](https://www.kaggle.com/datasets/asaniczka/tmdb-movies-dataset-2023-930k-movies)、[mechatronixs](https://www.kaggle.com/datasets/mechatronixs/tmdb-movies-dataset-20212025) 和 [alanvourch](https://www.kaggle.com/datasets/alanvourch/tmdb-movies-daily-updates)。完整来源见[数据与图片署名](content/CATALOG-CREDITS.md)。

</details>

<img src="content/images/discover/tmdb.png" width="112" alt="TMDB">

<sub>This product uses the TMDB API but is not endorsed or certified by TMDB.</sub>

---

Togata 的原创程序代码以 [MIT](LICENSE) 开源。[绘梨同人图标](docs/图标.md)未经原作方授权。图标、影片、剧照、字幕、数据、[字体](content/fonts/OFL.txt)及第三方组件的权利与许可各自独立。
