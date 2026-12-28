part of 'bt.dart';

typedef EpisodeRef = ({String imdb, int season, int episode});

final _numberedEpisode = RegExp(r' · 第([1-9]\d{0,3})集$');
final _seasonEpisode = RegExp(
  r'(?:^|[^a-z0-9])(?:s(\d{1,3})[ ._-]*e(\d{1,4})|(\d{1,3})x(\d{1,4}))(?=$|[^0-9])',
  caseSensitive: false,
);
final _extraEpisode = RegExp(r'^(?:[ ._-]*e\d|[ ._]*[-+&][ ._]*\d{1,3}(?:\D|$))', caseSensitive: false);
final _videoFile = RegExp(r'\.(?:mp4|m4v|mov|mkv|webm|avi|ts|m2ts|flv)$', caseSensitive: false);
final _unsafeFile = RegExp(r'[\x00-\x1f\x7f-\x9f<>:"/\\|?*]');
final _episodeQuality = RegExp(r'\b(4k|2k|2160p|1440p|1080p|720p|480p)\b', caseSensitive: false);
final _seedCount = RegExp(r'👤\s*(\d+)');
final _episodeSize = RegExp(r'💾\s*(\d+(?:\.\d+)?\s*[GMT]i?B)', caseSensitive: false);

extension EpisodeBtDirectory on BtCatalog {
  bool hasSeriesRef(Film show) => show.isSeries && _series.containsKey(show.id.substring('series:'.length));

  EpisodeRef? episodeRef(Film film) {
    if (!film.isEpisode) return null;
    final key = film.id.substring('episode:'.length).split('.').first;
    final show = _series[key];
    final number = _numberedEpisode.firstMatch(film.title);
    if (show == null || number == null) return null;
    return (imdb: show.$1, season: show.$2, episode: int.parse(number[1]!));
  }

  Future<List<BtOption>> episodeVersions(Film film, {EpisodeRef? reference}) async {
    final ref = reference ?? episodeRef(film);
    if (ref == null) return const [];
    if (!film.isEpisode ||
        !_imdb.hasMatch(ref.imdb) ||
        ref.season < 1 ||
        ref.season > 999 ||
        ref.episode < 1 ||
        ref.episode > 9999) {
      throw const FormatException('请输入电视剧的 IMDb 编号、季号和集号。');
    }
    final address = 'https://torrentio.strem.fun/stream/series/${ref.imdb}:${ref.season}:${ref.episode}.json';
    final data = jsonDecode(utf8.decode(await _read(address)));
    if (data is! JsonMap || data['streams'] is! List) throw const FormatException('BT 目录未返回剧集列表。');
    final versions = <BtOption>[];
    final seen = <(String, String)>{};
    for (final row in (data['streams'] as List).whereType<JsonMap>()) {
      if (row case {'infoHash': String hash, 'behaviorHints': {'filename': String file}}) {
        if (file.length > 240 || _unsafeFile.hasMatch(file) || !_videoFile.hasMatch(file)) continue;
        final marker = _seasonEpisode.allMatches(file).singleOrNull;
        if (marker == null ||
            int.parse(marker[1] ?? marker[3]!) != ref.season ||
            int.parse(marker[2] ?? marker[4]!) != ref.episode ||
            _extraEpisode.hasMatch(file.substring(marker.end)))
          continue;
        final magnet = cleanMagnet('magnet:?xt=urn:btih:$hash');
        if (magnet == null || hash.length != 40 || !seen.add((magnet, file))) continue;
        final title = jsonText(row['title']);
        final quality = _episodeQuality.firstMatch(jsonText(row['name']))?[1]?.toLowerCase() ?? '';
        final seeds = _seedCount.firstMatch(title)?[1];
        versions.add(
          BtOption(
            name: file,
            episodeFile: file,
            episodeRef: ref,
            provider: 'Torrentio',
            quality: quality,
            magnet: magnet,
            seeds: seeds == null ? null : int.parse(seeds),
            size: _episodeSize.firstMatch(title)?[1],
          ),
        );
      }
    }
    return versions..sort(compareBtOptions);
  }
}
