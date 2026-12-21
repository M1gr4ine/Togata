# 精选电影 · 数据与图片来源

扩展长片索引使用影片原名和 IMDb 编号去重，部分中文名称按 [Wikidata 的 IMDb 编号](https://www.wikidata.org/wiki/Property:P345)匹配，结构化数据按 [CC0](https://www.wikidata.org/wiki/Wikidata:Licensing) 提供。没有中文对照的影片保留来源原名。BT 影片的制片地和类型也按 IMDb 编号关联 Wikidata 的 P495 与 P136，使用 CC0 结构化数据。未知、缺失或无法归一的标签不作推断。

「BT 大片」收录 Rutor、NNM-Club 和 YTS 兼容接口的公开索引资料。目录仅保存片名、版本信息和查询入口。站点标注的分辨率和做种情况可能变化。用户选中条目后才会向相应站点请求磁力信息。连接 P2P 网络可能向其他节点公开 IP 和上传分片，请确认拥有播放与分享权限。

海报和剧照由 [The Movie Database (TMDB)](https://www.themoviedb.org) 提供。影片图片及标识归各自权利人所有。Togata 仅列出对应的图片网址，浏览时按需加载。

This product uses the TMDB API but is not endorsed or certified by TMDB.

## 影片资料

- 中文片名、主创、制片地区及类型参考 Deng Fuping 的 [Douban Movies Dataset](https://www.kaggle.com/datasets/dengfuping/douban-movies-dataset) 和 [Wikidata](https://www.wikidata.org/wiki/Wikidata:Licensing) 的结构化数据，均标注 [CC0](https://creativecommons.org/publicdomain/zero/1.0/)。
- 本片单使用 asaniczka 的 [Full TMDB Movies Dataset](https://www.kaggle.com/datasets/asaniczka/tmdb-movies-dataset-2023-930k-movies) 中的部分数据，原数据库采用 [Open Data Commons Attribution License 1.0](https://opendatacommons.org/licenses/by/1-0/)。
- 新片资料另参考 mechatronixs 的 [TMDB Movies Dataset (2021–2025)](https://www.kaggle.com/datasets/mechatronixs/tmdb-movies-dataset-20212025) 和 alanvourch 的 [TMDB Movies Daily Updates](https://www.kaggle.com/datasets/alanvourch/tmdb-movies-daily-updates)，原数据集均标注 [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0)，随包保留[许可全文](licenses/Apache-2.0.txt)。

Togata 对影片资料做了筛选、校对和排序，并为部分影片撰写中文梗概。合拍片列出一个主要制片地区，导演栏可能只列主要导演。年份和片长可能因发行地区或剪辑版本而异。

片单只提供检索线索，不含电影文件或播放链接。数据集的许可不授予影片或图片的发行权。

## 可选片源目录

[片源索引](site-index.json)依据[索尼资源](https://suoniapi.com/)、[闪电资源](https://www.shandianzy.com/help/)、[鸭鸭资源](https://yayazy.com/)的公开分类资料整理。记录片名、年份、站内编号及可用的地区、类型和封面网址，省略播放地址、脚本和登录信息。目录包括剧情、动作、喜剧、动画等常规分类以及站内的“4K电影”分类。实际分辨率由播放器核对。海报属于相应权利人，按需从选中的站点或原精选资料来源读取。

[画质记录](stations/quality.json)保存 11 个电影站的实测片名、年份、尺寸和片长。没有存储播放地址。按启用来源和片长筛选，实际播放会重新核对。

[档案馆字幕电影](stations/world.json)的视频和文字轨来自 [Internet Archive](https://archive.org/)，[科学纪录片](stations/documentaries.json)来自 [NASA 影像库](https://images.nasa.gov/)。条目包含原始详情页、作者或出品方及署名信息。影片、海报和字幕按需从网站读取。上传者提供的许可标记不能替代对具体版本和所在地区权利的核实。

[近年独立电影](stations/recent-archive.json)、[科学与自然纪录片](stations/recent-docs.json)和[其他长片](stations/recent-world.json)按条目标注原始页面、制作者和版本。引用站点包括 Internet Archive、Wikimedia Commons、NASA 和片方指定的 Vimeo 与 Dropbox 公开链接。《脐带》限无广告的个人观看，公映与广播请联系[片方](https://umbilical.film/)。[《统治》](https://dominionmovement.com/download)含真实动物伤害画面。新片单随包保存影片资料和链接，播放时才读取远程正片。

[选择来源与编目实测](https://github.com/M1gr4ine/Togata/blob/v1.5.0/docs/片源选择.md) · [可选 NASA 影像馆](stations/nasa.json)
