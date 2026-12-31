import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'imports.dart';
import 'models.dart';
import 'quality.dart';
import 'site_covers.dart';
import 'web.dart' show CatalogConnectionException, CatalogHttpException, publicOrigin;

part 'arrivals.dart';
part 'series.dart';

typedef CatalogFetch = Future<Uint8List> Function(Uri uri, int maxBytes);
typedef MediaProbe = Future<MovieSource> Function(MovieSource source, int targetHeight);

final class OnlineUpdate {
  const OnlineUpdate(this.name, {this.film, this.done = false, this.issue, this.matched = 0, this.valid = 0});

  final String name;
  final Film? film;
  final String? issue;
  final bool done;
  final int matched, valid;
}

final class FeedPage {
  const FeedPage(this.provider, this.genre, this.number, this.pages, this.listed, this.films, {this.issue});

  final String provider, genre;
  final int number, pages, listed;
  final List<Film> films;
  final String? issue;
}

final class SiteRow {
  SiteRow(this.title, this.year, this.ids, this.poster, this.region, this.genres) : key = displayKey(title);
  final String title, poster, region, key;
  final int year;
  final List<int> ids;
  final List<String> genres;
  late final String searchNames = searchTitleKeys([title]);
  String get identity => '$key:$year';
}

final class SiteRows {
  SiteRows(this.rows) : _postings = TitlePostings(rows, (row) => row.searchNames) {
    for (final row in rows) {
      _exact.putIfAbsent(row.key, () => []).add(row);
    }
  }
  final List<SiteRow> rows;
  final TitlePostings<SiteRow> _postings;
  final _exact = <String, List<SiteRow>>{};

  List<SiteRow> matching(
    String title,
    int year, {
    required bool exact,
    required Map<(String, int), String> aliases,
  }) {
    final key = displayKey(title);
    bool inYear(SiteRow row) => year == 0 || year == row.year;
    final direct = [
      ...?_exact[key]?.where(inYear),
      for (final (name, date) in aliases.keys)
        if (name != key && (year == 0 || date == year)) ...?_exact[name]?.where((row) => row.year == date),
    ];
    if (exact || key.runes.length < 2) return direct.take(12).toList();
    final query = TitleQuery(title);
    final more =
        _postings
            .candidates(query)
            .where(
              (row) =>
                  row.key != key &&
                  inYear(row) &&
                  !aliases.containsKey((row.key, row.year)) &&
                  query.matches(row.searchNames),
            )
            .toList()
          ..sort((a, b) => a.key.length - b.key.length);
    return direct.followedBy(query.ranked(more, (row) => query.rank(row.searchNames))).take(12).toList();
  }
}

final _region = RegExp(r'^[\u3400-\u9fff]{1,12}(?:、[\u3400-\u9fff]{1,12}){0,5}$');
final _genre = RegExp(r'^[\u3400-\u9fff]{1,8}$');

bool coversAllowed(String url, List<SourceRule> enabled) {
  final host = webUri(url)?.host;
  return host == null ||
      !siteCoverHosts.containsValue(host) ||
      isSiteCover(url) && enabled.any((rule) => siteCoverHosts[Uri.parse(rule.url).host] == host);
}

Map<String, SiteRows> readSiteRows(List<JsonMap> sites, List<SourceRule> rules) {
  final known = rules.map((rule) => rule.url).toSet();
  final result = <String, SiteRows>{};
  for (final site in sites) {
    final url = jsonText(site['url']);
    final rows = site['films'];
    if (!known.contains(url) || rows is! List || rows.isEmpty || rows.length > 20000) continue;
    final art = siteCoverHosts[Uri.parse(url).host];
    final entries = <SiteRow>[];
    final seen = <int>{};
    for (final row in rows.whereType<JsonMap>()) {
      final title = jsonText(row['title']);
      final year = jsonInt(row['year']);
      final ids = jsonInts(row['ids']);
      if (year < 1880 ||
          year > 2100 ||
          !isSearchTerm(title) ||
          ids.isEmpty ||
          ids.length > 24 ||
          ids.any((id) => id <= 0 || !seen.add(id)))
        break;
      final poster = jsonText(row['poster']), region = jsonText(row['region']);
      entries.add(
        SiteRow(
          title,
          year,
          ids,
          art != null && isSiteCover(poster, expectedHost: art) ? poster : '',
          region.length <= 80 && _region.hasMatch(region) ? region : '',
          jsonStrings(row['genres']).where(_genre.hasMatch).toSet().take(4).toList(),
        ),
      );
    }
    if (entries.length == rows.length) result.putIfAbsent(url, () => SiteRows(entries));
  }
  return result;
}

final _unsupported = RegExp(r'不支持|未知操作|参数错误|unsupported|invalid action', caseSensitive: false);
final _paid = RegExp(
  r'付费|付費|收费|收費|试看|試看|会员|會員|点播券|购片|购买|購買|包月|VIP|paywall|premium|\bpaid\b|限免|成人|伦理|倫理|情色|色情|福利姬|里番|裏番|无码|無碼|三级|三級|十八禁|18\+|AV女优|AV女優|性爱|性愛|写真集|寫真集|\b(?:av|xxx|adult|porn|hentai)\b',
  caseSensitive: false,
);
final _serial = RegExp(
  r'连续剧|連續劇|电视剧|電視劇|剧集|劇集|综艺|綜藝|短剧|短劇|微短剧|韩剧|韓劇|日剧|日劇|美剧|美劇|国产剧|國產劇|台剧|台劇|港剧|港劇|泰剧|泰劇|英剧|英劇|海外剧|欧美剧|日韩剧|動漫劇|动漫剧|番剧|番劇|网剧|網劇|網絡劇|网络剧|漫剧|漫劇|动态漫|動態漫|動漫連載|动漫连载|AI漫|AI短片|有声书|有聲書|广播剧|廣播劇|剧情解读|劇情解讀|影視解說|影视解说|综艺秀|演唱会|真人秀|讲解|講解|速看|混剪|影评|影評|电影剪辑|短视频|连续集|第\s*[一二三四五六七八九十0-9]+\s*[季集话話期]|(?:全|更新至|共)\s*\d+\s*[集期话話]|\bS\d{1,2}E\d+|^E(?:P)?\d+|^(?:上|下)(?:集|部|篇)$|^Part\s*\d+',
  caseSensitive: false,
);
final _preview = RegExp(
  r'预告|預告|片花|花絮|解说|解說|片段|番外|幕后|幕後|\b(?:trailers?|teaser|promo|sample|excerpt|clips?|preview|making of)\b',
  caseSensitive: false,
);
final _early = RegExp(
  r'抢先版|搶先版|枪版|槍版|枪先版|抢鲜版|TC版|CAM版|TS版|(?<![a-z])(?:HD)?(?:TC|CAM)(?![a-z])',
  caseSensitive: false,
);
final _suffix = RegExp(
  r'\s*[\[（(【]?\s*(?:国语版?|國語版?|粤语版?|粵語版?|原声版?|原聲版?|普通话版?|英语版?|日语版?|中字|中文字幕|高清|蓝光|正片|完整版|UHD|HD|BD|1080P|1440P|2160P|2K|4K|(?:19|20)\d\d(?=[\]）)】]))\s*[\]）)】]?\s*$',
  caseSensitive: false,
);
final _claimed = RegExp(
  r'(?<!\d)(?:[248]\s*K|(?:4320|2160|1440|1080|720|576|540|480|360|240)[pi])(?!\d)|超高清|高清|蓝光|(?<![a-z])(?:UHD|FHD|HD|BD)(?![a-z])',
  caseSensitive: false,
);
final _height = RegExp(r'(?<!\d)(2160|1440|1080|720|576|540|480|360|240)[pi](?!\d)', caseSensitive: false);
final _numericId = RegExp(r'^\d{1,18}$');
final _year = RegExp(r'(?<!\d)(18[89]\d|19\d\d|20\d\d)(?!\d)');
final _space = RegExp(r'\s+');
final _html = RegExp(r'<[^>]*>');
final _entity = RegExp(r'&(?:amp|lt|gt|quot|apos|nbsp|#[0-9]+|#x[0-9a-f]+);', caseSensitive: false);

String decodeHtml(String value) => value.replaceAllMapped(_entity, (m) {
  final key = m[0]!.substring(1, m[0]!.length - 1).toLowerCase();
  if (key.startsWith('#')) {
    final numeric = key.startsWith('#x')
        ? int.tryParse(key.substring(2), radix: 16)
        : int.tryParse(key.substring(1));
    return numeric != null && numeric <= 0x10ffff ? String.fromCharCode(numeric) : m[0]!;
  }
  return const {'amp': '&', 'lt': '<', 'gt': '>', 'quot': '"', 'apos': "'", 'nbsp': ' '}[key]!;
});

String plainText(String value, {int limit = 180}) => trimLength(
  decodeHtml(trimLength(value, 16384)).replaceAll(_html, ' ').replaceAll(_space, ' ').trim(),
  limit,
);

String _scalar(Object? value) => switch (value) {
  String text => text.trim(),
  num value => '$value',
  bool value => '$value',
  List values => values.isEmpty ? '' : _scalar(values.first),
  _ => '',
};
String _str(JsonMap item, String key) => _scalar(item[key]);
int _yearOf(String value) => int.tryParse(_year.firstMatch(value)?[0] ?? '') ?? 0;
bool _excluded(String value) =>
    _paid.hasMatch(value) || _serial.hasMatch(value) || _preview.hasMatch(value) || _early.hasMatch(value);

Future<Uint8List> readLimited(
  CatalogFetch fetch,
  Uri uri, {
  int maximum = 2097152,
  Duration timeout = const Duration(seconds: 12),
}) async {
  final bytes = await fetch(uri, maximum).timeout(timeout);
  if (bytes.length > maximum) throw const FormatException('在线源返回超过允许的大小。');
  return bytes;
}

JsonMap _document(Uint8List data) {
  final raw = jsonDecode(utf8.decode(data));
  if (raw is! JsonMap) throw const FormatException('在线源未返回 JSON 对象。');
  return raw;
}

class _MovieParser {
  _MovieParser(this.rule) : endpoint = Uri.parse(rule.url);
  final SourceRule rule;
  final Uri endpoint;

  bool _eligible(JsonMap row, {bool series = false}) {
    final name = _str(row, 'vod_name');
    if (name.isEmpty ||
        name.length > 512 ||
        !_numericId.hasMatch(_str(row, 'vod_id')) ||
        !series && _str(row, 'vod_play_url').length > 131072 ||
        _str(row, 'vod_play_from').length > 4096 ||
        _str(row, 'vod_pwd').isNotEmpty ||
        _str(row, 'vod_status') == '0' ||
        _str(row, 'vod_lock') == '1' ||
        !series && (int.tryParse(_str(row, 'vod_total')) ?? 0) > 1)
      return false;
    if (['vod_points_play', 'vod_points'].any((field) => !const {'', '0'}.contains(_str(row, field))))
      return false;
    const flags = [
      'vod_is_vip',
      'vod_vip',
      'is_vip',
      'vod_pay',
      'vod_is_pay',
      'vod_trysee',
      'vod_pwd_play',
      'vod_group_id',
      'vod_price',
      'is_pay',
      'pay',
    ];
    if (flags.any((flag) => !const {'', '0', 'false', 'no'}.contains(_str(row, flag).toLowerCase())))
      return false;
    final free = row['is_free'];
    if (free is List ||
        free is Map ||
        !const {'', '1', 'true', 'yes', '免费', '免費'}.contains(_scalar(free).toLowerCase()))
      return false;
    const checks = [
      'vod_sub',
      'type_name',
      'vod_class',
      'vod_remarks',
      'vod_tag',
      'vod_version',
      'vod_state',
    ];
    final type = row['type'];
    if (series) {
      // Titles, aliases and genre tags describe the show. Use access fields and release status for availability.
      return seriesCategories.containsKey(_str(row, 'type_name')) &&
          !const [
            'vod_remarks',
            'vod_version',
            'vod_state',
          ].any((field) => _restrictedSeries(_str(row, field)));
    }
    return (const {'爱的成人式', '预告犯'}.contains(name) || !_excluded(name)) &&
        !checks.any((field) => _excluded(_str(row, field))) &&
        (type is! JsonMap || !_excluded(_str(type, 'type_name')));
  }

  Film? _film(JsonMap row, [JsonMap brief = const {}]) {
    String field(List<String> keys) =>
        keys
            .expand((key) => [_str(row, key), _str(brief, key)])
            .where((value) => !const {'', '未知', '暂无', '0', 'null', 'n/a'}.contains(value.toLowerCase()))
            .firstOrNull ??
        '';
    final raw = plainText(field(['vod_name']));
    var title = raw;
    for (var i = 0; i < 3; i++) {
      final trimmed = title.replaceFirst(_suffix, '').trim();
      if (trimmed.length < 2 || trimmed == title) break;
      title = trimmed;
    }
    var year = _yearOf(field(['vod_year', 'vod_pubdate']));
    if (year == 0) year = _yearOf(raw.substring(title.length));
    if (year > 0 &&
        title.endsWith('$year') &&
        title.length > 5 &&
        !RegExp(r'\d').hasMatch(title[title.length - 5])) {
      title = title.substring(0, title.length - 4).trimRight();
    }
    final duration = _runtime(field(['vod_duration']));
    final urls = <String>{};
    final sources = _sources(row, duration).where((route) => urls.add(route.url)).toList()
      ..sort((a, b) => b.height - a.height);
    if (sources.isEmpty || title.isEmpty) return null;
    final image = field(['vod_pic', 'vod_pic_thumb', 'vod_pic_slide']);
    final reference = image.isEmpty ? null : Uri.tryParse(image);
    final poster = reference == null ? null : endpoint.resolveUri(reference);
    final id = _str(row, 'vod_id');
    final douban = doubanIdentifier(field(['vod_douban_id']));
    return Film(
      imdb: imdbIdentifier(field(['vod_imdb_id', 'vod_imdb', 'imdb_id', 'imdb'])),
      doubanId: douban,
      doubanScore: readDoubanScore(douban, field(['vod_douban_score'])),
      id: 'maccms:${rule.id}:$id',
      title: title,
      year: year,
      durationSeconds: duration,
      originalTitle: plainText(field(['vod_sub', 'vod_original_title', 'vod_alias'])),
      director: plainText(field(['vod_director'])),
      region: plainText(field(['vod_area']), limit: 60),
      poster: poster != null && poster.scheme == 'https' && publicOrigin(poster, raw: image)
          ? poster.toString()
          : '',
      genres: plainText(field(['vod_class', 'type_name']))
          .split(RegExp(r'[,，/、]'))
          .map((g) => g.trim())
          .where((g) => g.isNotEmpty)
          .take(5)
          .toList(),
      description: plainText(field(['vod_content', 'vod_blurb']), limit: 1000),
      origin: 'Community',
      sources: sources.take(12).toList(),
    );
  }

  Iterable<MovieSource> _sources(JsonMap row, int duration) sync* {
    final entries = _str(row, 'vod_play_url').split(r'$$$');
    final labels = _str(row, 'vod_play_from').split(r'$$$');
    for (final (i, entry) in entries.take(24).indexed) {
      final fallback = '线路 ${i + 1}';
      final rawName = i < labels.length ? plainText(labels[i], limit: 48) : '';
      if (_excluded(rawName)) continue;
      final name = rawName.isEmpty || _claimed.hasMatch(rawName) || rawName.toLowerCase() == 'm3u8'
          ? fallback
          : rawName;
      final variants = entry
          .split('#')
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty)
          .toList();
      if (variants.length > 16) continue;
      for (final (number, variant) in variants.indexed) {
        if (variant.length > 8704) continue;
        final split = variant.toLowerCase().startsWith(RegExp(r'https?://')) ? -1 : variant.indexOf(r'$');
        final url = variant.substring(split + 1).trim();
        final label = split > 0 ? plainText(variant.substring(0, split), limit: 48) : '';
        if (_excluded(label) ||
            variants.length > 1 && (label.isEmpty || _numericId.hasMatch(label)) ||
            !isProviderMedia(url))
          continue;
        if (_excluded(Uri.parse(url).pathSegments.join('/'))) continue;
        final height = int.tryParse(_height.firstMatch('$rawName $label')?[1] ?? '') ?? 0;
        var edition = label
            .replaceAll(_claimed, '')
            .replaceAll(RegExp(r'^[\s_·()[\]【】（）-]+|[\s_·()[\]【】（）-]+$'), '');
        if (edition.isEmpty && variants.length > 1) edition = '版本 ${number + 1}';
        yield MovieSource(
          label: '${rule.name} · $name${edition.isEmpty || edition == name ? '' : ' · $edition'}',
          url: url,
          provider: rule.id,
          height: height,
          durationSeconds: duration,
        );
      }
    }
  }
}

final class _MacCms extends _MovieParser {
  _MacCms(this.fetch, super.rule);
  final CatalogFetch fetch;

  Uri _address(Map<String, String> params) => endpoint.removeFragment().replace(
    queryParameters: {
      for (final entry in endpoint.queryParameters.entries)
        if (!const {'ac', 'pg', 'wd', 'ids', 't'}.contains(entry.key.toLowerCase())) entry.key: entry.value,
      ...params,
    },
  );

  Future<List<JsonMap>> _rows(Map<String, String> query, {bool details = false}) async {
    final mode = endpoint.queryParameters['ac']?.toLowerCase();
    final modes = [
      if (!details && mode == 'list') 'list',
      if (mode == 'videolist') 'videolist',
      'detail',
      if (mode != 'videolist') 'videolist',
      if (!details && mode != 'list') 'list',
    ];
    for (final (i, action) in modes.indexed) {
      final retry = i + 1 < modes.length;
      final JsonMap body;
      try {
        body = _document(await readLimited(fetch, _address({'ac': action, ...query})));
      } on CatalogHttpException catch (error) {
        if (retry && const {400, 404, 405, 422}.contains(error.statusCode)) continue;
        rethrow;
      }
      if (!const {'1', '200', ''}.contains(_str(body, 'code')) || body['list'] is! List) {
        final error = _str(body, 'msg');
        if (retry && !_paid.hasMatch(error) && _unsupported.hasMatch(error)) continue;
        throw const FormatException('接口未返回 MacCMS V10 的 JSON 影片列表。');
      }
      final rows = (body['list'] as List).take(24).whereType<JsonMap>().toList();
      if (details && retry && rows.every((row) => _str(row, 'vod_play_url').isEmpty)) continue;
      return rows;
    }
    return [];
  }

  Future<List<Film>> search(String title, {Map<String, SiteRow>? wanted}) async {
    if (wanted != null && wanted.isEmpty) return [];
    final rows = await _rows(
      wanted == null ? {'pg': '1', 'wd': title} : {'ids': wanted.keys.join(',')},
      details: wanted != null,
    );
    final result = <Film>[];
    final missing = <String, JsonMap>{};
    for (final row in rows.where(_eligible)) {
      final id = _str(row, 'vod_id');
      if (wanted != null && !wanted.containsKey(id)) continue;
      if (_str(row, 'vod_play_url').isEmpty) {
        if (wanted == null) missing[id] = row;
        continue;
      }
      final film = _film(row);
      final expected = wanted?[id];
      if (film != null && (expected == null || film.titleKey == expected.key && film.year == expected.year))
        result.add(film);
    }
    if (missing.isNotEmpty) {
      try {
        final detail = await _rows({'ids': missing.keys.join(',')}, details: true);
        for (final row in detail.where(_eligible)) {
          final brief = missing[_str(row, 'vod_id')];
          if (brief == null) continue;
          final film = _film(row, brief);
          if (film != null) result.add(film);
        }
      } on Exception {
        if (result.isEmpty) rethrow;
      }
    }
    final seen = <String>{};
    return result.where((film) => seen.add(film.id)).toList();
  }

  Future<Map<String, int>> categories() async {
    const movieTypes = {
      '剧情',
      '动作',
      '科幻',
      '喜剧',
      '悬疑',
      '爱情',
      '恐怖',
      '战争',
      '惊悚',
      '犯罪',
      '动画',
      '纪录',
      '奇幻',
      '历史',
      '家庭',
      '灾难',
      '冒险',
      '西部',
    };
    final root = _document(await readLimited(fetch, _address({'ac': 'list', 'pg': '1'})));
    final classes = root['class'];
    final found = <String, int>{};
    if (classes is! List) return found;
    for (final row in classes.take(300).whereType<JsonMap>()) {
      final name = _str(row, 'type_name');
      final group = switch (name) {
        '动漫电影' || '动画电影' => '动画',
        '记录片' => '纪录',
        _ => name.endsWith('片') ? name.substring(0, name.length - 1) : '',
      };
      final id = int.tryParse(_str(row, 'type_id')) ?? 0;
      if (id > 0 && movieTypes.contains(group)) found.putIfAbsent(group, () => id);
    }
    return found;
  }

  Future<FeedPage> page(int category, String genre, int page, int shownPage, int cycle) async {
    final root = _document(
      await readLimited(fetch, _address({'ac': 'detail', 't': '$category', 'pg': '$page'})),
    );
    final raw = root['list'];
    if (raw is! List || !const {'1', '200', ''}.contains(_str(root, 'code')))
      throw const FormatException('没有返回电影目录。');
    final films = raw
        .take(100)
        .whereType<JsonMap>()
        .where(_eligible)
        .map(_film)
        .whereType<Film>()
        .where(
          (film) =>
              film.year >= 1880 &&
              film.year <= 2100 &&
              (film.durationSeconds == 0 || film.durationSeconds >= rule.minimumSeconds),
        )
        .map(
          (film) => film.copyWith(
            indexed: true,
            genres: {genre, ...film.genres}.take(4).toList(),
            sources: film.sources
                .where((route) => route.url.startsWith('https://'))
                .map((route) => route.copyWith(width: 0, height: 0))
                .toList(),
          ),
        )
        .where((film) => film.sources.isNotEmpty)
        .toList();
    final resultPages = int.tryParse(_str(root, 'pagecount')) ?? 0;
    final pages = resultPages <= 0
        ? 0
        : math.min(100000, (resultPages - 1) * cycle + (shownPage - 1) % cycle + 1);
    return FeedPage(rule.name, genre, shownPage, pages, int.tryParse(_str(root, 'total')) ?? 0, films);
  }
}

int _runtime(String text) {
  final clock = RegExp(r'^(\d{1,2}):([0-5]\d):([0-5]\d)$').firstMatch(text);
  if (clock != null) return int.parse(clock[1]!) * 3600 + int.parse(clock[2]!) * 60 + int.parse(clock[3]!);
  return (int.tryParse(RegExp(r'^\d{1,3}(?=\s*(?:分钟|分|min|$))').firstMatch(text)?[0] ?? '') ?? 0) * 60;
}

final class _Shared<K, V> {
  _Shared(this.age, this.capacity);
  final Duration age;
  final int capacity;
  final _values = <K, (V, DateTime)>{};
  final _running = <K, Future<V>>{};
  int _generation = 0;

  Future<V> get(K key, Future<V> Function() load, {bool Function(V)? keep}) {
    final now = DateTime.now();
    final cached = _values[key];
    if (cached != null && cached.$2.isAfter(now)) return Future.value(cached.$1);
    final generation = _generation;
    return _running.putIfAbsent(
      key,
      () => Future.sync(load)
          .then((value) {
            if (generation == _generation && (keep == null || keep(value))) {
              if (_values.length >= capacity) _values.remove(_values.keys.first);
              _values[key] = (value, DateTime.now().add(age));
            }
            return value;
          })
          .whenComplete(() {
            if (generation == _generation) _running.remove(key);
          }),
    );
  }

  void removeWhere(bool Function(K, V) test) {
    _generation++;
    _running.clear();
    _values.removeWhere((key, value) => test(key, value.$1));
  }
}

final class _Slots {
  _Slots(this.limit);
  final int limit;
  final _waiting = Queue<Completer<void>>();
  int _active = 0;

  Future<T> run<T>(Future<T> Function() action) async {
    if (_active >= limit) {
      final waiter = Completer<void>();
      _waiting.add(waiter);
      await waiter.future;
    } else {
      _active++;
    }
    try {
      return await action();
    } finally {
      if (_waiting.isEmpty) {
        _active--;
      } else {
        _waiting.removeFirst().complete();
      }
    }
  }
}

final class OnlineCatalog {
  OnlineCatalog(
    this._fetch,
    this._probe,
    this._sites,
    this._ensureSites,
    this._arrivals,
    this._series,
    this._aliases,
  );

  final Map<(String, int), String> Function(String, Film?) _aliases;
  final SeriesDirectory Function() _series;
  final CatalogArrivals _arrivals;
  final CatalogFetch? _fetch;
  final MediaProbe? _probe;
  final Map<String, SiteRows> _sites;
  final Future<void> Function() _ensureSites;
  final _searches = _Shared<(String, String, int, bool, int, String), List<Film>>(
    const Duration(minutes: 3),
    64,
  );
  final _checks = _Shared<(String, int), MovieSource>(const Duration(seconds: 55), 256);
  final _categories = _Shared<String, Map<String, int>>(const Duration(minutes: 4), 48);
  final _pages = _Shared<(String, String, int, int), FeedPage>(const Duration(minutes: 4), 72);
  final _lookupSlots = _Slots(5), _probeSlots = _Slots(7);

  void forget(String url) {
    _checks.removeWhere((key, _) => key.$1 == url);
    _searches.removeWhere((_, films) => films.any((film) => film.sources.any((source) => source.url == url)));
  }

  Stream<OnlineUpdate> search(String query, List<SourceRule> rules, {int targetHeight = 0, Film? exact}) {
    if (!isSearchTerm(query)) return const Stream.empty();
    if (exact != null && (exact.isSeries || exact.isEpisode))
      return _resolveEpisode(exact, rules, targetHeight);
    final names = _aliases(query, exact);
    return _combine([
      for (final rule in rules)
        (emit, live) => _searchOne(query, rule, exact, targetHeight, emit, live, names),
    ]);
  }

  Stream<OnlineUpdate> resolve(Film film, List<SourceRule> rules, {int targetHeight = 0}) {
    if (!film.indexed) return const Stream.empty();
    if (film.isSeries || film.isEpisode) return _resolveEpisode(film, rules, targetHeight);
    final names = _aliases(film.title, film);
    Future<void> resolveOne(SourceRule rule, void Function(OnlineUpdate) emit, bool Function() live) async {
      final provider = rule.id;
      final name = rule.name;
      var matched = 0, valid = 0;
      for (final route in film.sources.where((route) => route.provider == provider).take(5)) {
        if (!live()) return;
        matched++;
        try {
          final measured = await _measure(film, route, targetHeight, rule.minimumSeconds);
          if (measured == null || !live() || !sameCut(film.durationSeconds, measured.durationSeconds))
            continue;
          valid++;
          emit(OnlineUpdate(name, film: measured, matched: matched, valid: valid));
        } on Exception {
          // A stale detail-card link does not prevent a fresh lookup at the same source.
        }
      }
      if (!live()) return;
      if (valid == 0)
        await _searchOne(film.title, rule, film, targetHeight, emit, live, names);
      else
        emit(OnlineUpdate(name, done: true, matched: matched, valid: valid));
    }

    return _combine<OnlineUpdate>([for (final rule in rules) (emit, live) => resolveOne(rule, emit, live)])
        .map((event) {
          final found = event.film;
          if (found == null) return event;
          return OnlineUpdate(
            event.name,
            film: film.copyWith(
              indexed: false,
              sources: found.sources,
              imdb: film.imdb.isNotEmpty ? film.imdb : found.imdb,
              originalTitle: film.originalTitle.isNotEmpty ? film.originalTitle : found.originalTitle,
              director: film.director.isNotEmpty ? film.director : found.director,
              durationSeconds: film.durationSeconds > 0 ? film.durationSeconds : found.durationSeconds,
              description: film.description.isNotEmpty ? film.description : found.description,
              poster: film.poster.isNotEmpty ? film.poster : found.poster,
            ),
            matched: event.matched,
            valid: event.valid,
          );
        });
  }

  Future<void> _searchOne(
    String query,
    SourceRule rule,
    Film? exact,
    int targetHeight,
    void Function(OnlineUpdate) emit,
    bool Function() live,
    Map<(String, int), String> aliases,
  ) async {
    final name = rule.name;
    int matched = 0, checked = 0;
    String? issue;
    try {
      final fetch = _fetch;
      if (fetch == null) throw const HttpException('未配置在线连接');
      if (rule.directoryOnly) {
        await _ensureSites();
        if (!live()) return;
      }
      final term = splitTitle(query);
      final year = exact?.year ?? term.year;
      final index = _sites[rule.url];
      final mac = _MacCms(fetch, rule);
      Future<List<Film>> lookup(String title) => _searches.get(
        (rule.id, title, year, exact != null, _arrivals._revision, aliases.keys.join('|')),
        () => _lookupSlots.run(() async {
          final byNumber = index != null || rule.directoryOnly;
          if (!byNumber && exact == null) return mac.search(title);
          final wanted = <String, SiteRow>{};
          for (final row in [
            ...?_arrivals._indices[rule.id]?.matching(title, year, exact: exact != null, aliases: aliases),
            ...?index?.matching(title, year, exact: exact != null, aliases: aliases),
          ]) {
            for (final id in row.ids) {
              if (wanted.length < 12) wanted.putIfAbsent('$id', () => row);
            }
          }
          if (byNumber || wanted.isNotEmpty) {
            final results = await mac.search(title, wanted: wanted);
            if (byNumber || results.isNotEmpty) return results;
          }
          return mac.search(title);
        }),
        keep: (films) => films.isNotEmpty || exact != null,
      );
      final found = await lookup(term.title);
      if (!live()) return;
      final search = TitleQuery(term.title);
      final key = displayKey(term.title);
      bool matches(Film film) {
        if (year != 0 && film.year != year) return false;
        if (exact != null && conflictingImdb(exact, film)) return false;
        if (exact == null && search.matches(film.searchNames)) return true;
        final id = aliases[(film.titleKey, film.year)];
        if (id != null && film.imdb.isNotEmpty && film.imdb != id) return false;
        return exact != null && sameTitle(film, exact) || index != null && id != null;
      }

      var candidates = found.where(matches).toList();
      if (exact == null) candidates = search.ranked(candidates, (film) => search.rank(film.searchNames));
      final original = exact?.originalTitle ?? '';
      if (candidates.isEmpty && exact != null && isSearchTerm(original) && displayKey(original) != key) {
        candidates = (await lookup(original)).where(matches).toList();
      }
      if (!live()) return;
      matched = candidates.length;
      String? probeFailure;
      await Future.wait(
        candidates
            .take(8)
            .expand(
              (film) => film.sources.take(4).map((route) async {
                if (!live()) return;
                try {
                  final verified = await _measure(film, route, targetHeight, rule.minimumSeconds);
                  if (verified == null ||
                      !live() ||
                      exact != null &&
                          exact.durationSeconds > 0 &&
                          (verified.durationSeconds <= 0 ||
                              !sameCut(verified.durationSeconds, exact.durationSeconds)))
                    return;
                  checked++;
                  emit(OnlineUpdate(name, film: verified, matched: matched, valid: checked));
                } on Exception catch (error) {
                  probeFailure ??= _reason(error);
                }
              }),
            ),
      );
      if (matched > 0 && checked == 0) issue = probeFailure ?? '没有通过播放检查的线路';
    } on Exception catch (error) {
      issue = _reason(error);
    }
    emit(OnlineUpdate(name, done: true, issue: issue, matched: matched, valid: checked));
  }

  Future<Film?> _measure(Film film, MovieSource route, int target, int minimum) async {
    if (!isProviderMedia(route.url) || film.durationSeconds > 0 && film.durationSeconds < minimum)
      return null;
    final probe = _probe;
    if (probe == null) throw const FormatException('没有配置媒体核验');
    final measurement = await _checks.get((
      route.url,
      route.hls ? target : 0,
    ), () => _probeSlots.run(() => probe(route, target)));
    final seconds = measurement.durationSeconds > 0 ? measurement.durationSeconds : film.durationSeconds;
    if (route.hls && (film.isEpisode ? measurement.durationSeconds < 1 : seconds < 1200) ||
        seconds > 0 && seconds < minimum ||
        target != 0 && !sourceHasGrade(measurement, target))
      return null;
    final validated = measurement.copyWith(
      url: route.url,
      provider: route.provider,
      label: route.label,
      verified: true,
      targetHeight: route.hls ? target : 0,
      durationSeconds: seconds,
    );
    return film.copyWith(indexed: false, durationSeconds: seconds, sources: [validated]);
  }

  Stream<FeedPage> feed(String genre, int page, List<SourceRule> rules) => feedGenres({genre}, page, rules);

  Stream<FeedPage> feedGenres(Set<String> genres, int page, List<SourceRule> rules) {
    if (page < 1 || page > 100000) throw RangeError.range(page, 1, 100000, 'page');
    const mix = ['科幻', '剧情', '动作', '动画', '喜剧', '爱情', '悬疑', '犯罪', '纪录', '惊悚', '战争', '恐怖', '历史', '灾难'];
    final selected = genres.isEmpty || genres.contains('全部类型') ? const ['综合'] : genres.toList();
    return _combine([
      for (final (index, rule) in rules.where((rule) => !rule.directoryOnly).take(12).indexed)
        (emit, live) async {
          try {
            final fetch = _fetch;
            if (fetch == null) throw const HttpException('未配置在线连接');
            final mac = _MacCms(fetch, rule);
            final categories = await _categories.get(
              rule.id,
              mac.categories,
              keep: (categories) => categories.isNotEmpty,
            );
            final available = mix.where(categories.containsKey).toList();
            // Limit concurrency to one request per site. A cancelled listener
            // must not replace a shared in-flight page with an empty result.
            var reported = false;
            for (final genre in selected) {
              if (!live()) return;
              final mixed = genre == '综合' && available.isNotEmpty;
              final cycle = mixed ? available.length : 1;
              final group = mixed ? available[(index + page - 1) % cycle] : genre;
              final id = categories[group];
              if (id == null) {
                emit(FeedPage(rule.name, genre, page, 0, 0, []));
                continue;
              }
              try {
                final result = await _pages.get((
                  rule.id,
                  genre,
                  page,
                  index,
                ), () => mac.page(id, group, (page - 1) ~/ cycle + 1, page, cycle));
                emit(result);
              } on Exception catch (error) {
                if (!reported) emit(FeedPage(rule.name, genre, page, 0, 0, [], issue: _reason(error)));
                reported = true;
              }
            }
          } on Exception catch (error) {
            emit(FeedPage(rule.name, selected.first, page, 0, 0, [], issue: _reason(error)));
          }
        },
    ]);
  }
}

String _reason(Exception error) => switch (error) {
  TimeoutException() => '查询超时',
  FormatException() => error.message,
  HttpException() => error.message,
  CatalogConnectionException() => error.message,
  TlsException() => 'TLS 安全连接失败',
  SocketException() => '网络连接失败',
  IOException() => '暂时连接不上',
  _ => error.toString(),
};

Stream<T> _combine<T>(List<Future<void> Function(void Function(T), bool Function())> jobs) {
  late final StreamController<T> controller;
  var active = true;
  controller = StreamController<T>(
    onListen: () async {
      void emit(T value) {
        if (active) controller.add(value);
      }

      try {
        await Future.wait(jobs.map((job) => job(emit, () => active)));
      } catch (error, stack) {
        if (active) controller.addError(error, stack);
      } finally {
        await controller.close();
      }
    },
    onCancel: () {
      active = false;
    },
  );
  return controller.stream;
}
