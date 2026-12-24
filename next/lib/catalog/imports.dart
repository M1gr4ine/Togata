import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'models.dart';
import 'web.dart' show publicOrigin;

final _control = RegExp(r'[\x00-\x1f\x7f-\x9f]');
const siteLimit = 40;
const _movieExtensions = {
  '.mkv',
  '.mp4',
  '.m4v',
  '.webm',
  '.mov',
  '.avi',
  '.flv',
  '.mpeg',
  '.mpg',
  '.m2ts',
  '.ts',
  '.wmv',
  '.ogv',
  '.vob',
  '.av1',
};
const _providerExtensions = {'.mp4', '.m4v', '.mkv', '.webm', '.mov', '.m3u8', '.mpd', '.avi', '.ogv'};

Uri? publicWeb(String value) {
  final uri = webUri(value);
  return uri != null && publicOrigin(uri) ? uri : null;
}

bool isProviderMedia(String value) {
  final uri = publicWeb(value);
  return uri != null && _providerExtensions.contains(p.posix.extension(uri.path).toLowerCase());
}

String trimLength(String value, int limit) => value.length <= limit
    ? value
    : value.substring(
        0,
        value.codeUnitAt(limit - 1) >= 0xd800 && value.codeUnitAt(limit - 1) <= 0xdbff ? limit - 1 : limit,
      );

final class SourceRule {
  const SourceRule({
    required this.name,
    required this.url,
    this.recommended = false,
    this.directoryOnly = false,
    this.featureOnly = false,
    this.kind = 'vod',
  });

  final String name, url, kind;
  final bool recommended, directoryOnly, featureOnly;

  String get id => stableId(url);
  int get minimumSeconds => featureOnly ? 3600 : 1200;
  bool get isStation => kind == 'station';

  factory SourceRule.fromJson(JsonMap row) {
    final url = jsonText(row['url']).trim();
    return SourceRule(
      name: jsonText(row['name']).trim(),
      url: url.isEmpty ? jsonText(row['api']).trim() : url,
      recommended: row['recommended'] == true,
      directoryOnly: row['directoryOnly'] == true || jsonText(row['indexCategory']).isNotEmpty,
      featureOnly: row['featureOnly'] == true,
      kind: row['kind'] as String? ?? 'vod',
    );
  }

  JsonMap toJson() => {
    'name': name,
    'url': url,
    'recommended': recommended,
    'directoryOnly': directoryOnly,
    'featureOnly': featureOnly,
    'kind': kind,
  };
}

List<SourceRule> importRules(String data) {
  final raw = jsonDecode(data);
  final rows = raw is JsonMap ? raw['sources'] ?? raw['sites'] : raw;
  if (rows is! List) throw const FormatException('应为 JSON 片源数组或包含 sources 的配置。');
  final seen = <String>{};
  return rows
      .take(200)
      .whereType<JsonMap>()
      .where((row) => row['type'] == null || {'0', '1', 'vod', 'api'}.contains('${row['type']}'))
      .map(SourceRule.fromJson)
      .where((rule) {
        final uri = publicWeb(rule.url);
        return rule.name.isNotEmpty &&
            rule.name.length <= 50 &&
            !_control.hasMatch(rule.name) &&
            uri != null &&
            uri.scheme == 'https' &&
            !['.js', '.jar'].contains(p.posix.extension(uri.path).toLowerCase()) &&
            seen.add(rule.id);
      })
      .take(siteLimit)
      .toList();
}

bool isMoviePath(String path) =>
    isLocalPath(path) &&
    !path.startsWith(RegExp(r'[/\\]{2}')) &&
    _movieExtensions.contains(p.extension(path).toLowerCase()) &&
    File(path).existsSync();

Film importMovie(String value, {String? title}) {
  final path = value.trim();
  final remote = webUri(path);
  if (remote == null && !isMoviePath(path)) {
    throw const FormatException('请选择本机电影文件或输入 HTTP(S) 视频直链。');
  }
  final base = remote == null
      ? p.windows.basenameWithoutExtension(path)
      : remote.pathSegments.isEmpty
      ? ''
      : p.posix.basenameWithoutExtension(remote.pathSegments.last);
  final id = 'personal:${stableId(remote == null ? path.toUpperCase() : path)}';
  return Film(
    id: id,
    title: title != null && title.trim().isNotEmpty
        ? title.trim()
        : base.isEmpty
        ? '网络影片'
        : base,
    personal: true,
    origin: 'Personal',
    sources: [MovieSource(label: remote?.host ?? '本地文件', url: path)],
  );
}

List<Film> importPlaylist(String data, {String? basePath}) {
  if (data.length > 4000000) throw const FormatException('片单过大。');
  final result = <String, Film>{};
  void add(String url, String title) {
    if (publicWeb(url) == null) {
      if (basePath == null || webUri(url) != null || url.startsWith(RegExp(r'[/\\]{2}'))) return;
      final path = p.normalize(p.join(basePath, url));
      if (!_movieExtensions.contains(p.extension(path).toLowerCase()) || !File(path).existsSync()) return;
      url = path;
    }
    final film = importMovie(url, title: trimLength(title, 250));
    result[film.id] = film;
  }

  if (data.trimLeft().startsWith('[')) {
    final rows = jsonDecode(data) as List;
    for (final row in rows.take(2000).whereType<JsonMap>()) {
      final url = jsonText(row['url']);
      if (url.isNotEmpty) add(url, jsonText(row['title']));
    }
  } else {
    var title = '';
    for (final item in const LineSplitter().convert(data)) {
      final line = item.trim();
      if (line.isEmpty) continue;
      final type = line.toUpperCase();
      if (type.startsWith('#EXT-X-')) throw const FormatException('这是视频分片清单，请在播放地址中粘贴原始 m3u8 网址。');
      if (type.startsWith('#EXTINF:')) {
        title = line.contains(',') ? line.substring(line.indexOf(',') + 1).trim() : '';
      } else if (!line.startsWith('#')) {
        add(line, title);
        title = '';
      }
      if (result.length >= 2000) break;
    }
  }
  return result.values.toList();
}

List<Caption> adjacentCaptions(String movie) {
  final path = File(movie);
  final name = p.basenameWithoutExtension(movie);
  const choices = {'.srt', '.ass', '.ssa', '.vtt'};
  return path.parent
      .listSync(followLinks: false)
      .whereType<File>()
      .where((file) {
        final base = p.basenameWithoutExtension(file.path);
        return choices.contains(p.extension(file.path).toLowerCase()) &&
            (base.toLowerCase() == name.toLowerCase() ||
                base.toLowerCase().startsWith('${name.toLowerCase()}.'));
      })
      .map((file) {
        final nameWithLanguage = p.basenameWithoutExtension(file.path);
        final language = nameWithLanguage.length > name.length
            ? nameWithLanguage.substring(name.length + 1)
            : '';
        return Caption(
          label:
              '${language.isEmpty ? "同名字幕" : language} · ${p.extension(file.path).substring(1).toUpperCase()}',
          url: file.path,
          language: language,
        );
      })
      .toList()
    ..sort((a, b) => a.label.compareTo(b.label));
}
