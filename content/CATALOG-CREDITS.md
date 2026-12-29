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

## IMDb 与豆瓣评分

[普通电影编号对照](stations/movie-ids.json)使用上述 TMDB 资料与 Wikidata 的 [IMDb 编号](https://www.wikidata.org/wiki/Property:P345)、[豆瓣电影编号](https://www.wikidata.org/wiki/Property:P4529)、片名、别名、发行年份和制片地交叉匹配。BT 电影使用目录中的 IMDb 编号，电视剧使用已有的剧目编号。匹配可能有误，无法确定的条目留空。

评分来自 [IMDb 非商业数据集](https://data.imdb.com/non-commercial-datasets/) 的 `title.ratings.tsv.gz`。应用在接收片库上新或手动更新时，将评分压缩表及相关编号、加权平均分缓存到个人资料目录。近期电影编号从 Wikidata 的公开电影数据按年份批量更新。安装包不包含 IMDb 评分。仅供个人非商业使用，须遵守 [IMDb 使用条款](https://www.imdb.com/conditions)。

IMDb 数据版权归 IMDb.com, Inc. 及其关联方所有。

[豆瓣电影编号对照](stations/douban-ids.json)取自 Wikidata 的 P4529 和 P345、公开片源给出的电影编号及片库的片名与年份。[内置豆瓣评分](stations/douban-scores.json)来自上文所列 Deng Fuping 的 CC0 电影资料。站点上新时只读取与豆瓣编号配套的专用评分字段，忽略站内评分。

另在用户设备上下载 [punk2898 整理的豆瓣电影和剧集快照](https://github.com/punk2898/netflix-douban-ratings-extension/blob/main/data/douban-ratings.json)，原始资料为 [qundao/data-douban-movies](https://huggingface.co/datasets/qundao/data-douban-movies)，约 2025 年 8 月，标注 [CC BY-NC-SA 4.0](https://creativecommons.org/licenses/by-nc-sa/4.0/)。本机仅保留匹配的片名、年份、编号和评分，按剧名和年份区分季次。补充快照仅供个人非商业使用，不随软件发行。豆瓣分数可能滞后。

## 可选片源目录

[电视剧 BT 编号对照](stations/bt-series.json)根据站点别名、年份、[IMDb 非商业数据集](https://data.imdb.com/non-commercial-datasets/)与 [Wikidata](https://www.wikidata.org/) 的剧名和编号匹配，保存站内键、IMDb 编号和季号。自动匹配可能有误，可在选集后修正。版本信息按集从 [Torrentio](https://torrentio.strem.fun/configure) 查询，目录不含种子、磁力或视频。IMDb 数据的使用须遵守其非商业使用条款。

[电视剧目录](series.json)按[非凡资源](https://ffzy.tv/help/)和[魔都资源](https://mdzyapi.com/caiji/)的国产剧、欧美剧、日本剧、韩国剧、香港剧、台湾剧六类公开资料整理。保留站内编号、剧名、年份、地区、类型、分集标签和封面网址。同名同年、分类与分集一致的跨站条目合并。封面归相应权利人所有。目录不包含视频或播放地址，选集后从已启用的站点查询并核验线路。

[片源索引](site-index.json)依据[索尼资源](https://suoniapi.com/)、[闪电资源](https://www.shandianzy.com/help/)、[鸭鸭资源](https://yayazy.com/)的公开分类资料整理。记录片名、年份、站内编号及可用的地区、类型和封面网址，省略播放地址、脚本和登录信息。目录包括剧情、动作、喜剧、动画等常规分类以及站内的“4K电影”分类。实际分辨率由播放器核对。海报属于相应权利人，按需从选中的站点或原精选资料来源读取。

[画质记录](stations/quality.json)保存 11 个电影站的实测片名、年份、尺寸和片长。没有存储播放地址。按启用来源和片长筛选，实际播放会重新核对。
