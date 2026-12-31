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
const _providerExtensions = {'.mp4', '.m4v', '.mkv', '.webm', '.mov', '.m3u8', '.avi', '.ogv'};

Uri? publicWeb(String value) {
  final uri = webUri(value);
  return uri != null && publicOrigin(uri, raw: value) ? uri : null;
}

bool isProviderMedia(String value) {
  final uri = publicWeb(value);
  return uri != null &&
      uri.scheme == 'https' &&
      _providerExtensions.contains(p.posix.extension(uri.path).toLowerCase());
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
  });

  final String name, url;
  final bool recommended, directoryOnly, featureOnly;

  String get id => stableId(url);
  int get minimumSeconds => featureOnly ? 3600 : 1200;

  factory SourceRule.fromJson(JsonMap row, {bool bundled = false}) {
    final url = jsonText(row['url']).trim();
    return SourceRule(
      name: jsonText(row['name']).trim(),
      url: url.isEmpty ? jsonText(row['api']).trim() : url,
      recommended: bundled && row['recommended'] == true,
      directoryOnly: row['directoryOnly'] == true || jsonText(row['indexCategory']).isNotEmpty,
      featureOnly: row['featureOnly'] == true,
    );
  }

  JsonMap toJson() => {
    'name': name,
    'url': url,
    'recommended': recommended,
    'directoryOnly': directoryOnly,
    'featureOnly': featureOnly,
  };
}

final _sourceBidi = RegExp(r'[\u202a-\u202e\u2066-\u2069]');
final _scriptPath = RegExp(r'\.(?:[cm]?js|jar)(?:[/;]|$)', caseSensitive: false);
const _secretParameters = {'key', 'apikey', 'token', 'password', 'secret', 'authorization', 'accesstoken'};

List<SourceRule> importRules(
  String data, {
  bool bundled = false,
  bool allowDirectoryOnly = true,
  void Function()? onUnsafe,
}) {
  if (data.length > 4000000) throw const FormatException('片源配置过大。');
  final raw = jsonDecode(data);
  final rows = raw is JsonMap ? raw['sources'] ?? raw['sites'] : raw;
  if (rows is! List) throw const FormatException('应为 JSON 片源数组或包含 sources 的配置。');
  return readSourceRules(rows, bundled: bundled, allowDirectoryOnly: allowDirectoryOnly, onUnsafe: onUnsafe);
}

List<SourceRule> readSourceRules(
  List rows, {
  bool bundled = false,
  bool allowDirectoryOnly = true,
  void Function()? onUnsafe,
}) {
  final seen = <String>{};
  final result = <SourceRule>[];
  for (final row in rows.take(200).whereType<JsonMap>()) {
    if (row['kind'] != null && row['kind'] != 'vod' ||
        row['type'] != null && !const {'0', '1', 'vod', 'api'}.contains('${row['type']}'))
      continue;
    final rule = SourceRule.fromJson(row, bundled: bundled);
    if (!allowDirectoryOnly && rule.directoryOnly ||
        rule.name.isEmpty ||
        rule.name.length > 50 ||
        _control.hasMatch(rule.name) ||
        _sourceBidi.hasMatch(rule.name))
      continue;
    final uri = publicWeb(rule.url);
    if (uri == null || uri.scheme != 'https') {
      onUnsafe?.call();
      continue;
    }
    try {
      if (_scriptPath.hasMatch(uri.pathSegments.join('/')) ||
          uri.queryParameters.keys.any(
            (key) => _secretParameters.contains(key.toLowerCase().replaceAll(RegExp('[-_]'), '')),
          )) {
        onUnsafe?.call();
        continue;
      }
    } on FormatException {
      // A malformed UTF-8 escape in one endpoint must not discard the other sites.
      onUnsafe?.call();
      continue;
    }
    if (seen.add(rule.id)) result.add(rule);
    if (result.length == siteLimit) break;
  }
  return result;
}

bool isLocalImportPath(String path) =>
    p.isAbsolute(path) &&
    !_control.hasMatch(path) &&
    !path.startsWith(RegExp(r'[/\\]{2}')) &&
    (!Platform.isWindows || !path.contains(':', 2));

bool isMoviePath(String path) =>
    isLocalImportPath(path) &&
    _movieExtensions.contains(p.extension(path).toLowerCase()) &&
    File(path).existsSync();

Uri? _movieLink(String value) {
  final uri = publicWeb(value);
  if (uri == null || uri.scheme != 'https') return null;
  // Signed video endpoints can have a path without a file extension.
  final ext = p.posix.extension(uri.path).toLowerCase();
  return ext.isEmpty || ext == '.m3u8' || _movieExtensions.contains(ext) ? uri : null;
}

Film importMovie(String value, {String? title}) {
  final path = value.trim();
  final remote = _movieLink(path);
  if (remote == null && !isMoviePath(path)) {
    throw const FormatException('请选择本机视频文件或输入公网 HTTPS 视频直链。');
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
    if (_movieLink(url) == null) {
      if (basePath == null || !isLocalImportPath(basePath)) return;
      final relative = url.replaceAll('\\', '/');
      if (relative.startsWith('/') ||
          relative.contains(':') ||
          _control.hasMatch(relative) ||
          !_movieExtensions.contains(p.posix.extension(relative).toLowerCase()))
        return;
      // Never follow a link/junction before checking the next component.
      final parts = p.posix.split(relative);
      var path = basePath;
      for (final (index, part) in parts.indexed) {
        if (part == '.') continue;
        if (part.startsWith('.') || part.endsWith('.') || part.endsWith(' ')) return;
        path = p.join(path, part);
        final type = index == parts.length - 1 ? FileSystemEntityType.file : FileSystemEntityType.directory;
        if (FileSystemEntity.typeSync(path, followLinks: false) != type) return;
      }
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
