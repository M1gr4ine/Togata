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

## 今晚看什么

| 你手上有 | 可以这样开始 |
| --- | --- |
| 一分钟 | 搜 **迪克西的日常**。原片和两条字幕都在包里，断网也能看。 |
| 一个模糊的片名 | 试试 **小城之春 1948**。先按名字和年份找同一部电影，再按片长区分剪辑，换线时尽量接着看。 |
| 一块好屏幕 | 打开 **充能**，按 <kbd>I</kbd> 查看实际分辨率、硬解、缓冲和丢帧。这部片的宽银幕版本为 3840 × 1608。 |
| 半小时，选不出来 | 在电脑上按 <kbd>Ctrl</kbd> + <kbd>R</kbd>，或在手机首页选最长片长。让 Togata 从看得完的片子里挑一部。 |
| 一部自己的电影 | 在 Windows 上把它拖进来。同目录放一份 `片名.zh-Hans.srt`，也可以在播放途中再拖入字幕。 |

[![电影刊物首页](docs/images/editorial.png)](docs/images/editorial.png) | [![Material 3 首页](docs/images/material.png)](docs/images/material.png)
:--:|:--:
**电影刊物**　·　<kbd>Ctrl</kbd> + <kbd>1</kbd> | **Material 3**　·　<kbd>Ctrl</kbd> + <kbd>2</kbd>

两个快捷键在 Windows 放映时也能用。切换外观保留当前时间、倍速和已选轨道。手机在首页的「外观」切换，两套布局共用想看与历史记录。

## 灯暗下来以后

**拖动有落点。** 预览时间跟着手走，松开后再定位。短时间连跳会优先处理最后一个目标。Windows 点总时长可换成剩余时间，手机双击左右两侧跳转 10 秒，长按临时两倍速，松手恢复。

**对白与场外声。** 从 [11 部随片字幕短片](docs/片内字幕.md)开始，22 条中英轨道保留对白、说话人和不同程度的环境声提示。其他影片根据可用轨道优先匹配中文或 CC，支持内封字幕、HLS WebVTT 和本地导入。

**一起看，也可以安静看。** 弹幕默认关闭。按 <kbd>D</kbd> 尝试匹配公开弹幕，或指定 B 站视频、导入 XML 和弹弹play JSON。字幕与弹幕可以分开校时，滚动弹幕给下方字幕留出空间。内置 [32 条匹配索引](docs/弹幕索引.md)，具体内容由来源实时提供，可能为空。客户端不发言，也不内置第三方账号或密钥。

**只想本地放映也行。** 搜索、浏览或预热时，应用会按设置向提供方请求片名、海报、播放清单或片头。可关闭在线搜索与预热。观看记录和留影保存在本机。

> [精选长片](docs/精选片单.md)有 **1,562** 条影片资料，[典藏](docs/精选片库.md)有 **18** 部开放短片和 **23** 部经典电影。仅《迪克西的日常》随包附完整视频。在线检索使用[可配置的第三方目录](docs/片源实测.md)，会过滤明确标注付费、加密或需密码的条目。可用性、画质、字幕和地区权限随来源而变。请只播放你有权访问的内容。

## 放映机里有什么

| | Windows x64 | Android 8.0+ |
| --- | --- | --- |
| 界面 | [C# · WPF](src/Togata.App/) | [Java · Android Views](android/src/app/togata/) |
| 播放 | [libmpv · FFmpeg · D3D11](src/Togata.Playback/) | [Media3 · ExoPlayer](android/src/app/togata/Playback.java) |
| 片源 | [影片匹配](src/Togata.Core/) · [目录适配](src/Togata.Providers/) · [HLS 点播](src/Togata.Streaming/) | [并行搜索](android/src/app/togata/Find.java) · [线路选择](android/src/app/togata/Routes.java) |
| 留影 | 按 <kbd>S</kbd> 保存原画，在「历史」按留影重看 | 在「更多」保存当前视频表面的 PNG，自选位置 |

### 看一眼秒表

一次 Windows 实测中，《充能》先预热约 3 秒，点击后 **643 ms** 收到播放恢复事件，画面为 3840 × 1608，D3D11VA 硬解。冷启动、其他片源和手机的表现会不同。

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

发布时保留整个 `outputs/Togata/`。只做离线回归可在首次构建完成后使用 `./tools/Build-Windows.ps1 -Offline -OnlyTest`。

**Android**　首次构建时生成自己的签名密钥。

```powershell
python -B android/build.py --new-key
```

之后用 `python -B android/build.py`。把 `outputs/Togata-Android.apk` 装到手机，电脑就可以关机了。请备份自己的签名密钥，后续升级要用它。[框架测试与签名说明](docs/安卓.md)列出了更多命令。

<details>
<summary>复现主页和播放器排版图</summary>

在项目根目录执行下列命令。每次换一个尚未使用的输出名，避免覆盖以前的对照图。

```powershell
dotnet build Togata.slnx -c Release --artifacts-path artifacts/layout
dotnet artifacts/layout/bin/Togata.Layout.Specs/release/Togata.Layout.Specs.dll --output-name home1
dotnet artifacts/layout/bin/Togata.PlayerLayout.Specs/release/Togata.PlayerLayout.Specs.dll --output-name player1
```

PNG 和检查结果写入对应 DLL 旁边的同名子目录。测试使用开放电影素材和离线数据，在内存中排版，不启动播放器，不读取个人片库，也不捕获桌面。

播放器的每张图旁有一份 JSON。查看 `missed` 能找到按钮和滑杆的哪些位置被其他控件挡住，`clipped` 列出意外裁掉的文字。另看 `states.json`，里面记录了切换外观、跨过一小时、用倍速面板加减速的结果。原生弹窗、真实鼠标拖动和手机触控需要另行测试。

</details>

<details>
<summary>在本机打包与核对版本</summary>

在同一份干净的 Git 检出中构建完两个平台后，运行 `python -B tools/package.py`。脚本会检查桌面组件的提交号、两个平台的版本与随包素材，再生成 Windows 便携包、当前提交的源码包及包含 APK 的 SHA-256 清单。文件放在 `outputs/`，不会自动上传。

想同时保留旧版时，Windows 构建可加 `-Folder Togata-1.3.0`，打包时加 `--versioned`。再次生成同名压缩包需显式加 `--replace`。

</details>

## 片尾致谢

- **灵感**　藤本树《炎拳》里爱拍电影的导演トガタ给了这个项目名字。[《再见绘梨》](https://books.shueisha.co.jp/items/contents.html?isbn=978-4-08-883167-1)给了它头像和「留影」的灵感。谢谢 [Kazumi](https://github.com/Predidit/Kazumi)、[KazumiRules](https://github.com/Predidit/KazumiRules) 和 [Kazumi 的弹幕实现](https://github.com/Predidit/Kazumi/blob/main/lib/request/apis/danmaku_api.dart)，让我想试试把搜片、选版和放映放进同一个窗口。
- **检索与弹幕**　[LibreTV](https://github.com/LibreSpark/LibreTV)、[MacCMS V10](https://github.com/magicblack/maccms10)、[LunaTV 配置](https://github.com/hafrey1/LunaTV-config)、[vod-source](https://github.com/cms-player/vod-source) 提供接口与目录参考。[哔哩哔哩](https://www.bilibili.com/)的公开弹幕，以及[弹弹play 开放平台](https://doc.dandanplay.com/open/)的兼容数据格式，让同一幕能有不同的观众。使用兼容服务需自行取得许可。
- **桌面放映**　[.NET](https://dotnet.microsoft.com/)、[WPF](https://github.com/dotnet/wpf)、[mpv](https://github.com/mpv-player/mpv)、[FFmpeg](https://ffmpeg.org/)、[libass](https://github.com/libass/libass) 与 [zhongfly 的 Windows 构建](https://github.com/zhongfly/mpv-winbuild)。[本项目采用的版本与许可](native/win-x64/licenses/libmpv/NOTICE.txt)。
- **移动放映**　[AndroidX](https://github.com/androidx/androidx)、[Media3](https://github.com/androidx/media)、[OkHttp](https://github.com/square/okhttp)、[Okio](https://github.com/square/okio)、[Kotlin](https://github.com/JetBrains/kotlin)、[Guava](https://github.com/google/guava) 和 [Public Suffix List](https://publicsuffix.org/)。[依赖与版本](android/deps.lock.json)。
- **字形与工具**　[得意黑 Smiley Sans](https://github.com/atelier-anchor/smiley-sans) 让片名有了倾斜的笔画。[Pillow](https://github.com/python-pillow/Pillow)、[Requests](https://github.com/psf/requests)、[Robolectric](https://github.com/robolectric/robolectric) 与 [Cua](https://github.com/trycua/cua) 用于素材准备、构建或测试。
- **银幕上的作品**　[Blender Studio](https://studio.blender.org/films/)、[Netflix Open Content](https://opencontent.netflix.com/)、[Internet Archive](https://archive.org/) 和 [Wikimedia Commons](https://commons.wikimedia.org/)。感谢创作者、译者、字幕贡献者和档案维护者。各片出处、许可与修改记录见[作品署名](content/CREDITS.md)。
- **影片资料**　感谢 [Wikidata](https://www.wikidata.org/)、[TMDB](https://www.themoviedb.org/)、[Deng Fuping](https://www.kaggle.com/datasets/dengfuping/douban-movies-dataset)、[asaniczka](https://www.kaggle.com/datasets/asaniczka/tmdb-movies-dataset-2023-930k-movies)、[mechatronixs](https://www.kaggle.com/datasets/mechatronixs/tmdb-movies-dataset-20212025) 和 [alanvourch](https://www.kaggle.com/datasets/alanvourch/tmdb-movies-daily-updates)。完整来源见[数据与图片署名](content/CATALOG-CREDITS.md)。

<img src="content/images/discover/tmdb.png" width="112" alt="TMDB">

<sub>This product uses the TMDB API but is not endorsed or certified by TMDB.</sub>

---

Togata 的原创程序代码以 [MIT](LICENSE) 开源。[绘梨同人图标](docs/图标.md)未经原作方授权。图标、影片、剧照、字幕、数据、[字体](content/fonts/OFL.txt)及第三方组件的权利与许可各自独立。
