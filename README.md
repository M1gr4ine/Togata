![Togata · 电影停在第十二秒第十三帧](docs/images/masthead.svg)

<img src="src/Togata.App/Assets/Eri.png" align="right" width="92" alt="绘梨同人头像">

# 从你记得的那一帧开始

**Togata** 是一款给 Windows 和 Android 的电影播放器。搜片，挑一个版本，按下播放。碰到想留住的镜头，在电脑上按 <kbd>S</kbd>。下次翻开「我的留影」，点那张照片，电影就从那一刻继续。

[Windows 上手](docs/使用说明.md)　·　[Android 上手](docs/安卓.md)　·　[从源码构建](#从源码构建)　·　[更新记录](CHANGELOG.md)　·　[片尾致谢](#片尾致谢)

![电影刊物播放器，播放键居中，声音与字幕在左，线路、倍速和留影在右](docs/images/player-editorial.png)

<sub>《迪克西的日常》10.875 秒 · © Blender Foundation · <a href="https://creativecommons.org/licenses/by/4.0/">CC BY 4.0</a>。<a href="docs/images/danmaku.png">片帧</a>由 libmpv 导出，带随片中文 CC 和四句为演示写的弹幕。界面图由正式 WPF 组件离线排版生成。</sub>

<details>
<summary><b>换个座位看同一幕　/　Material 3</b></summary>

![Material 3 播放器，蜜桃色主键靠左，音轨、字幕、弹幕在右边分组](docs/images/player-material.png)

片库用暖白色，开场后灯光暗下来。播放、快退和快进放在左手边。进度条上，浅色是看过的部分，稍深的色段是已经缓冲的画面。

</details>

## 从近年商业电影里选一部

Windows 在 **片库 → 核验 BT 片源** 批量试播，优先为只有 1080p 或更低画质的长片寻找 4K、2K。匹配到候选的影片详情也能直接试播。核验成功后，影片出现在普通片库、搜索和对应画质片单，同片同档只计一次。筛选栏可按范围、类型、地区、年份、画质和排序展开，点「清除筛选」复位。

在「片库」顶部切换普通片库和 [BT 片库](docs/BT大片.md)。Windows 按 **Ctrl+B** 也能直接进入。Windows 使用海报墙，Android 还可以切换到列表。两端均支持搜索和筛选。Windows 按影片合并后有 32,647 部 BT 候选，Android 按站点来源显示。站点标称与播放器实测分别计数。Android 读取随包核验记录，BT 传输交给外部客户端。

浏览海报不会启动 BT。开启在线功能时，部分 BT 海报会向 Metahub 图片服务请求影片 IMDb 编号，服务可见 IP。图片会按需缓存，加载失败时显示片名。选择版本会查询公开目录。Windows 确认后通过 [MonoTorrent](https://github.com/alanmcgovern/monotorrent) 播放，Android 可交给独立 BT 客户端。使用 P2P 可能公开 IP 并上传分片，请仅播放有权分享的内容。实际分辨率以解码信息为准。

Windows 在请求 BT 视频前先检查清单，只选正片，忽略域名标记和无关附件。视频分片写入临时文件前和送往解码器前都调用系统防护扫描，无法完成扫描时停止。分片扫描无法保证整片安全。Android 的外部客户端自行管理下载和安全检查。

## 先挑片源，搜一次就够

第一次打开，勾选想用的站点。点「推荐」会选中 **非凡、魔都、芒果、索尼、闪电、鸭鸭**。升级后保留旧选择，可点「片源 → 推荐 → 保存选择」换到这六站。搜「星际穿越 2014」，Togata 同时查你勾选的站点，把同名同年的结果合到一张卡里。换一组片源，留在搜索页就能重查。

想逛目录，选 **索尼、闪电、鸭鸭**，打开「片库 → 片源目录」。这三站合并后有 [**10,180 张电影资料卡**](docs/电影目录.md)，点开后联网核对线路。有些站把整栏都叫「4K 电影」，Togata 会读视频样本再分档。想直接挑已核过尺寸的片子，用「画质 → 按画质找片」。

[![电影刊物选源面板](docs/images/sites-editorial.png)](docs/images/sites-editorial.png) | [![Material 3 选源面板](docs/images/sites-material.png)](docs/images/sites-material.png)
:--:|:--:
**电影刊物**　·　推荐、全选或清空 | **Material 3**　·　确认后记住这组站点

<sub>旧版 Windows 离线排版图。当前两端都有 11 个电影站和 4 个可选外网片单。桌面另有互联网档案馆实时检索。详见[选源方法和三站实测](docs/片源选择.md)。</sub>

## 选一档画质，接着看

想看 4K，在 Windows 普通片库的筛选栏或手机主图右下角点 **画质 → 4K**。首页、片库、搜索、想看和历史会一起切到 **只看 4K**。未核实画质的影片暂时隐藏，收藏和进度照常保留。

看一眼封面左上角，就能知道这部电影有哪些版本。《北方的纳努克》有 **4K / 2K / 1080p** 三档，无论从哪一档找到它，另外两档都会留在封面上。高亮的是这次选中的画质。

第一次打开优先播放 1080p，仍然显示全部影片。手动点 **1080p** 才会筛选。点 **自动** 可以看回全部，播放时优先选最高可用画质。

[![电影刊物画质面板](docs/images/quality-editorial.png)](docs/images/quality-editorial.png) | [![Material 3 画质面板](docs/images/quality-material.png)](docs/images/quality-material.png)
:--:|:--:
**电影刊物**　·　同版换档，保留暂停位置 | **Material 3**　·　展开线路，查看尺寸和码率

<sub>两张面板使用同一电影帧和三条示例线路检查排版。实际档位按片源显示。</sub>

默认隐藏已知不足 15 分钟的公共影片。Windows 开启全部片源后，随包记录可匹配 **93 部 4K、29 部 2K、528 部 1080p、125 部 720p**。其中 12 部 4K 是本轮公网 BT 实播通过的长片，核验记录有效期 30 天。同片同档只计一次。后续抽测会更新数字。[画质片单统计](docs/精选片库.md)

想按外网资源站挑片，点「片源 → 加上外网」并保存。按托管站点和字幕筛选，看看[互联网档案馆字幕电影](docs/海外电影源.md)或 [NASA 科学纪录片](docs/海外纪录片.md)。

选「近年高清长片」后，在外网片库里找[近年电影](docs/近年档案馆.md)、[纪录片](docs/新近高清纪录片.md)或[舞台实录](docs/近年外网长片.md)。Windows 播放时按 **C**，可以用 [Whisper 实时听译](docs/使用说明.md#听译无字幕电影)看没有 CC 的片子。需要支持 AVX2 的电脑和 Windows 版本号 20348 以上，模型随包提供。本机听译会延迟几秒，默认手动开启。Android 仍使用已有字幕。

[看首页画质入口和按档找片的操作图](docs/画质与翻译.md#从画质入口找片)

## 今晚看什么

| 你手上有 | 可以这样开始 |
| --- | --- |
| 想看纪录片 | 在「NASA 科学纪录片」里找 **行星防御者**，可选 1080p 或 4K。 |
| 一个模糊的片名 | 试试 **小城之春 1948**。先按名字和年份找同一部电影，再按片长区分剪辑，换线时尽量接着看。 |
| 一块好屏幕 | 选 4K 再打开 **太阳上的 133 天**，按 <kbd>I</kbd> 查看实际分辨率、硬解、缓冲和丢帧。 |
| 想看 2K 长片 | 找 **糊涂观音兵**，原片 2560 × 1440。想中途切档，可以试 **双宿双飞**。 |
| 想试中文翻译 | 启用档案馆字幕电影，找 **太空幽灵**。需要更长的对白样片，试 **恐惧与欲望 · 初映版**。 |
| 半小时，选不出来 | 在 Windows 上按 <kbd>Ctrl</kbd> + <kbd>R</kbd>，按片长从「想看」里随机抽一部。手机可在首页选最长片长。 |
| 一部自己的电影 | 在 Windows 上把它拖进来。同目录放一份 `片名.zh-Hans.srt`，也可以在播放途中再拖入字幕。 |

[![电影刊物首页](docs/images/editorial.png)](docs/images/editorial.png) | [![Material 3 首页](docs/images/material.png)](docs/images/material.png)
:--:|:--:
**电影刊物**　·　<kbd>Ctrl</kbd> + <kbd>1</kbd> | **Material 3**　·　<kbd>Ctrl</kbd> + <kbd>2</kbd>

Windows 还可按 **Ctrl + 3** 切到暮光放映厅、**Ctrl + 4** 切到短片海报展、**Ctrl + 5** 切到周末片单。每套主题下，首页、普通片库和 BT 片库的搜索框位置固定。按 **Ctrl + K** 输入，按回车搜索。五个主题快捷键在放映时也能用。切换外观保留当前时间、倍速和已选轨道。手机在首页的「外观」切换，两套布局共用想看与历史记录。

## 灯暗下来以后

**拖动有落点。** 预览时间跟着手走，松开后再定位。短时间连跳会优先处理最后一个目标。Windows 点总时长可换成剩余时间，手机双击左右两侧跳转 10 秒，长按临时两倍速，松手恢复。

**对白与场外声。** 原始目录中 49 个影片版本附有字幕记录，含 [14 组随包中英字幕](docs/片内字幕.md)和 40 条在线文字轨。先用已有中文。只有英文 SRT 或 WebVTT 时，支持 AVX2 的 Windows 电脑可在本地翻成简体中文。Android 可按轨选择系统翻译，也可明确同意后使用自己的翻译服务。[使用条件与实测](docs/画质与翻译.md)

**一起看，也可以安静看。** 弹幕默认关闭。按 <kbd>D</kbd> 尝试匹配公开弹幕，或指定 B 站视频、导入 XML 和弹弹play JSON。字幕与弹幕可以分开校时，滚动弹幕给下方字幕留出空间。内置 [32 条匹配索引](docs/弹幕索引.md)，具体内容由来源实时提供，可能为空。客户端不发言，也不内置第三方账号或密钥。

**只想本地放映也行。** 搜索、浏览或预热时，应用会按设置向提供方请求片名、海报、播放清单或片头。可关闭在线搜索与预热。观看记录和留影保存在本机。

> [精选长片](docs/精选片单.md)有 **1,562** 条影片资料。典藏包含电影档案、[海外公版作品](docs/海外公版.md)和[现代作品](docs/现代电影.md)。两处片名有重合。仅《迪克西的日常》随包附完整视频。在线检索使用[可配置的第三方目录](docs/片源实测.md)，会过滤明确标注付费、加密或需密码的条目。可用性、画质、字幕和地区权限随来源而变。请只播放你有权访问的内容。

## 放映机里有什么

| | Windows x64 | Android 8.0+ |
| --- | --- | --- |
| 界面 | [C# · WPF](src/Togata.App/) | [Java · Android Views](android/src/app/togata/) |
| 播放 | [libmpv · FFmpeg · D3D11](src/Togata.Playback/) | [Media3 · ExoPlayer](android/src/app/togata/Playback.java) |
| 片源 | [影片匹配](src/Togata.Core/) · [目录适配](src/Togata.Providers/) · [HLS 点播](src/Togata.Streaming/) | [并行搜索](android/src/app/togata/Find.java) · [线路选择](android/src/app/togata/Routes.java) |
| 留影 | 按 <kbd>S</kbd> 保存原画，在「历史」按留影重看 | 在「更多」保存当前视频表面的 PNG，自选位置 |

### 看一眼秒表

用同一个 Windows 播放器暂停并换档，测得《月球之旅》1080p 切到 4K 用 **564 ms**，《双宿双飞》2K 切到 1080p 用 **3,645 ms**。两次都留在原暂停位置。这里测的是静音无窗口解码恢复，网络、片源和设备会影响结果。[逐条数据与复现步骤](docs/画质与翻译.md)。

此前一次 Windows 窗口实测中，《充能》先预热约 3 秒，点击后 **643 ms** 收到播放恢复事件，画面为 3840 × 1608，D3D11VA 硬解。冷启动、其他片源和手机的表现会不同。

另一次独立的 20 轮无窗口测试，测量从最后一次提交跳转到解码管线恢复的时间。下表列出中位数，也保留变慢的一组。

| 场景 | 优化前 | 优化后 |
| --- | ---: | ---: |
| 模拟 HLS，连续四次定位 | 1,003 ms | **254 ms** |
| 本地 4K，连续四次定位 | 76 ms | **54 ms** |
| 模拟 MP4，单次远跳 | 290 ms | 357 ms |

[实测条件与 P95](docs/拖动性能.md)　·　[播放引擎](docs/播放引擎.md)　·　[4K 片源](docs/4K片源.md)　·　[HLS](docs/HLS.md)　·　[封面缓存](docs/封面.md)

## 从源码构建

在 Windows x64 的 PowerShell 7 打开项目。准备 Git、Python 3.10 或以上版本，再按平台安装 .NET 10 SDK 或 JDK 21。首次构建需要联网获取依赖。

```powershell
git clone https://github.com/M1gr4ine/Togata.git
Set-Location Togata
python -m pip install pillow requests
```

**Windows**　运行回归测试，生成自带运行库的便携目录。

```powershell
./tools/Build-Windows.ps1 -Test
./outputs/Togata/Togata.exe
```

脚本会准备 libmpv 并校验 [Mozilla 英中模型的四个文件](tools/translation-assets.json)。模型合计约 48 MiB，翻译过程无需密钥。发布时保留整个 `outputs/Togata/`。只做离线回归可在首次构建完成后使用 `./tools/Build-Windows.ps1 -Offline -OnlyTest`。

**Android**　首次构建时生成自己的签名密钥。

```powershell
python -B android/build.py --new-key
```

之后用 `python -B android/build.py`。把 `outputs/Togata-Android.apk` 装到手机，电脑就可以关机了。请备份自己的签名密钥，后续升级要用它。[框架测试与签名说明](docs/安卓.md)列出了更多命令。

<details>
<summary>复现主页和播放器排版图</summary>

在项目根目录执行下列命令。每次换一个尚未使用的输出名，避免覆盖以前的对照图。

```powershell
python -B tools/translation-prepare.py
dotnet build Togata.slnx -c Release --artifacts-path artifacts/layout
dotnet artifacts/layout/bin/Togata.Layout.Specs/release/Togata.Layout.Specs.dll --output-name home1
dotnet artifacts/layout/bin/Togata.PlayerLayout.Specs/release/Togata.PlayerLayout.Specs.dll --output-name player1
```

PNG 和检查结果写入对应 DLL 旁边的同名子目录。测试使用开放电影素材和离线数据，在内存中排版，不启动播放器，不读取个人片库，也不捕获桌面。

播放器的每张图旁有一份 JSON。查看 `missed` 能找到按钮和滑杆的哪些位置被其他控件挡住，`clipped` 列出意外裁掉的文字。另看 `states.json`，里面记录了切换外观、跨过一小时、选择五档画质和调整倍速的结果。原生弹窗、真实鼠标拖动和手机触控需要另行测试。

</details>

<details>
<summary>在本机打包与核对版本</summary>

在同一份干净的 Git 检出中构建完两个平台后，运行 `python -B tools/package.py`。脚本会检查桌面组件的提交号、两个平台的版本与随包素材，再生成 Windows 便携包、当前提交的源码包及包含 APK 的 SHA-256 清单。文件放在 `outputs/`，不会自动上传。

想同时保留旧版时，Windows 构建可加 `-Folder Togata-1.11.1`，打包时加 `--versioned`。再次生成同名压缩包需显式加 `--replace`。

</details>

## 片尾致谢

- **灵感**　藤本树《炎拳》里爱拍电影的导演トガタ给了这个项目名字。[《再见绘梨》](https://books.shueisha.co.jp/items/contents.html?isbn=978-4-08-883167-1)给了它头像和「留影」的灵感。谢谢 [Kazumi](https://github.com/Predidit/Kazumi)、[KazumiRules](https://github.com/Predidit/KazumiRules) 和 [Kazumi 的弹幕实现](https://github.com/Predidit/Kazumi/blob/main/lib/request/apis/danmaku_api.dart)，让我想试试把搜片、选版和放映放进同一个窗口。
- **检索与弹幕**　[LibreTV](https://github.com/LibreSpark/LibreTV)、[MacCMS V10](https://github.com/magicblack/maccms10)、[LunaTV 配置](https://github.com/hafrey1/LunaTV-config)、[vod-source](https://github.com/cms-player/vod-source) 提供接口与目录参考。[哔哩哔哩](https://www.bilibili.com/)的公开弹幕，以及[弹弹play 开放平台](https://doc.dandanplay.com/open/)的兼容数据格式，让同一幕能有不同的观众。使用兼容服务需自行取得许可。
- **桌面放映**　[.NET](https://dotnet.microsoft.com/)、[WPF](https://github.com/dotnet/wpf)、[mpv](https://github.com/mpv-player/mpv)、[FFmpeg](https://ffmpeg.org/)、[libass](https://github.com/libass/libass) 与 [zhongfly 的 Windows 构建](https://github.com/zhongfly/mpv-winbuild)。[本项目采用的版本与许可](native/win-x64/licenses/libmpv/NOTICE.txt)。
- **字幕翻译**　[Mozilla Translations](https://github.com/mozilla/translations)、[Bergamot](https://github.com/browsermt/bergamot-translator)、[BergamotTranslatorSharp](https://github.com/Freeesia/BergamotTranslatorSharp) 与 [LibreTranslate](https://github.com/LibreTranslate/LibreTranslate)。感谢 [Morevna 字幕协作团队](https://github.com/morevnaproject-org/subtitles-translation)。[本机模型和组件说明](native/win-x64/licenses/translation/NOTICE.txt)。
- **移动放映**　[AndroidX](https://github.com/androidx/androidx)、[Media3](https://github.com/androidx/media)、[OkHttp](https://github.com/square/okhttp)、[Okio](https://github.com/square/okio)、[Kotlin](https://github.com/JetBrains/kotlin)、[Guava](https://github.com/google/guava) 和 [Public Suffix List](https://publicsuffix.org/)。[依赖与版本](android/deps.lock.json)。
- **字形与工具**　[得意黑 Smiley Sans](https://github.com/atelier-anchor/smiley-sans) 让片名有了倾斜的笔画。[Pillow](https://github.com/python-pillow/Pillow)、[Requests](https://github.com/psf/requests)、[Robolectric](https://github.com/robolectric/robolectric) 与 [Cua](https://github.com/trycua/cua) 用于素材准备、构建或测试。
- **银幕上的作品**　[Blender Studio](https://studio.blender.org/films/)、[Netflix Open Content](https://opencontent.netflix.com/)、[Internet Archive](https://archive.org/)、[Wikimedia Commons](https://commons.wikimedia.org/)、[NASA SVS](https://science.nasa.gov/svs/)、[Morevna Project](https://morevnaproject.org/)、[Pepper & Carrot](https://www.peppercarrot.com/)、[Valkaama](https://www.valkaama.com/) 和 [Xiph](https://media.xiph.org/)。感谢创作者、译者、字幕贡献者和档案维护者。各片出处、许可与修改记录见[作品署名](content/CREDITS.md)。
- **影片资料**　感谢 [Wikidata](https://www.wikidata.org/)、[TMDB](https://www.themoviedb.org/)、[Deng Fuping](https://www.kaggle.com/datasets/dengfuping/douban-movies-dataset)、[asaniczka](https://www.kaggle.com/datasets/asaniczka/tmdb-movies-dataset-2023-930k-movies)、[mechatronixs](https://www.kaggle.com/datasets/mechatronixs/tmdb-movies-dataset-20212025) 和 [alanvourch](https://www.kaggle.com/datasets/alanvourch/tmdb-movies-daily-updates)。完整来源见[数据与图片署名](content/CATALOG-CREDITS.md)。

<img src="content/images/discover/tmdb.png" width="112" alt="TMDB">

<sub>This product uses the TMDB API but is not endorsed or certified by TMDB.</sub>

---

Togata 的原创程序代码以 [MIT](LICENSE) 开源。[绘梨同人图标](docs/图标.md)未经原作方授权。图标、影片、剧照、字幕、数据、[字体](content/fonts/OFL.txt)及第三方组件的权利与许可各自独立。
