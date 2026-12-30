import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../environment.dart';
import '../profile.dart' show atomicWrite;
import 'subtitle_parser.dart';
import 'translation.dart';

export 'subtitle_parser.dart';

enum TranslationMode {
  quick('快速翻译', '只发送进度附近的短字幕，按需预译。'),
  smart('智能翻译', '发送前后对白、已有译文和影片资料（含可用的 IMDb 编号），可能增加费用。'),
  full('精译整片', '发送整轨字幕和影片资料（含可用的 IMDb 编号），通读分句、翻译并校对。费用较高，完成后生成 SRT。');

  const TranslationMode(this.label, this.detail);
  final String label, detail;
}

String captionTranslationFailure(Object error) => switch (error) {
  TimeoutException() => '翻译请求超时',
  FileSystemException() => '无法读取字幕或保存精译文件，请检查权限和可用空间',
  FormatException(source: null, :final message) => message,
  HttpException(:final message, uri: null) => message,
  IOException() => '无法连接翻译服务，请检查网络和服务地址',
  _ => '字幕翻译失败，请检查模型和 API 配置',
};

Future<T> _requestBatch<T>(Future<T> Function() send, {required bool Function() current}) async {
  try {
    return await send();
  } on CaptionReplyFormatException {
    if (!current()) rethrow;
    return send();
  }
}

String skippedCaptionStatus(CaptionReplyFormatException error, int count) =>
    '${error.message}重试后仍有 $count 条字幕显示原文，后续继续翻译。';

// Normal playback can start before the bundled IMDb index has been opened.
// loadCatalog only indexes local files. It does not resolve playback sources.
Future<({Film film, EpisodeRef? episode})> captionIdentity(
  Film film,
  EpisodeRef? episode,
  Future<BtCatalog> Function() loadCatalog,
) async {
  if (!film.personal && episode == null) {
    if (film.isEpisode) {
      episode = (await loadCatalog()).episodeRef(film);
    } else if (film.imdb.isEmpty && film.year > 0) {
      final match = (await loadCatalog()).match(film);
      if (match != null && match.imdb.isNotEmpty) film = film.copyWith(imdb: match.imdb);
    }
  }
  return (film: film, episode: episode);
}

// Local imports may use a filename or a URL segment as the title.
JsonMap _filmInfo(Film film, EpisodeRef? episode) {
  final imdb = episode?.imdb ?? film.imdb;
  bool usable(String s) => s.trim().isNotEmpty && !RegExp(r'://|magnet:\?|[\\\x00]').hasMatch(s);
  return {
    if (RegExp(r'^tt[0-9]{7,10}$').hasMatch(imdb)) 'imdb': imdb,
    if (episode != null) ...{'season': episode.season, 'episode': episode.episode},
    if (!film.personal) ...{
      if (usable(film.title)) 'title': film.title,
      if (usable(film.originalTitle)) 'originalTitle': film.originalTitle,
      if (film.year > 0) 'year': film.year,
      if (usable(film.director)) 'director': film.director,
      if (usable(film.language)) 'language': film.language,
      if (usable(film.region)) 'region': film.region,
      if (film.genres.isNotEmpty) 'genres': film.genres.where(usable).take(6).toList(),
      if (usable(film.description)) 'synopsis': String.fromCharCodes(film.description.runes.take(500)),
    },
  };
}

JsonMap _context(
  Iterable<TimedCaption> before,
  Iterable<TimedCaption> after,
  Map<TimedCaption, String> translated,
) => {
  'before': [
    for (final cue in before) {'text': cue.text, if (translated[cue] case final zh?) 'translation': zh},
  ],
  'after': [for (final cue in after) cue.text],
};

const smartLookaheadMs = 35000;

final _speaker = RegExp(r'^[-–—]|^[^:：\n]{1,20}[:：]');
final _sentenceEnd = RegExp(r'[.!?。！？…]["”’」』)]*$');

bool _adjacentSpeech(TimedCaption left, TimedCaption right) {
  final gap = right.start - left.end;
  return gap >= 0 && gap <= 800 && !_speaker.hasMatch(right.text);
}

bool _continues(TimedCaption left, TimedCaption right) =>
    _adjacentSpeech(left, right) && !_sentenceEnd.hasMatch(left.text);

// A continuation belongs in the same request as its lead-in. A sentence
// longer than the whole batch still has to respect the request limit.
int _batchEnd(int start, int limit, bool Function(int) continues) {
  var end = limit;
  while (end > start && continues(end)) {
    end--;
  }
  return end == start ? limit : end;
}

JsonMap _timing(List<TimedCaption> cues, bool Function(int) continues) => {
  'durationMs': [for (final cue in cues) cue.end - cue.start],
  'joins': [
    for (var i = 1; i < cues.length; i++)
      if (continues(i)) i,
  ],
};

List<TimedCaption> smartCaptionBatch(
  Iterable<TimedCaption> cues,
  int at,
  Map<TimedCaption, String> translated, {
  Set<TimedCaption> skipped = const {},
}) {
  final pending = {
    for (final cue in cues)
      if (cue.end > at &&
          cue.start <= at + smartLookaheadMs &&
          cue.text.length <= 640 &&
          cue.text.trim().isNotEmpty &&
          !translated.containsKey(cue) &&
          !skipped.contains(cue))
        cue,
  }.toList()..sort((a, b) => a.start.compareTo(b.start));
  // Refill in batches instead of sending a new context for each line entering the window.
  if (pending.isEmpty || pending.first.start > at + 20000) return const [];
  final urgent = pending.first.start <= at + 2500;
  final limit = urgent
      ? pending.take(3).takeWhile((c) => c.start <= at + 8000).length
      : min(8, pending.length);
  final end = _batchEnd(0, limit, (i) => i < pending.length && _continues(pending[i - 1], pending[i]));
  return pending.sublist(0, end);
}

Future<List<String>> smartTranslate(
  CaptionService service, {
  required Film film,
  EpisodeRef? episode,
  required List<TimedCaption> targets,
  required Map<TimedCaption, String> translated,
  required Iterable<TimedCaption> nearby,
  required Map<String, String> terms,
}) {
  final start = targets.first.start, end = targets.last.start;
  // Embedded tracks may expose only the current line. Recover the preceding
  // dialogue by media time, not insertion order (seeking changes that order).
  final around = {
    for (final cue in translated.keys.followedBy(nearby))
      if (cue.text.length <= 640 && cue.start >= start - 90000 && cue.start <= end + 45000) cue,
  }.toList()..sort((a, b) => a.start.compareTo(b.start));
  final before = around.where((c) => c.start < start).toList();
  return service.translateCaptions(
    {
      'film': _filmInfo(film, episode),
      ..._timing(targets, (i) => _continues(targets[i - 1], targets[i])),
      ..._context(
        before.skip(max(0, before.length - 12)),
        around.where((c) => c.start > end).take(6),
        translated,
      ),
    },
    [for (final cue in targets) cue.text],
    terms: terms,
  );
}

Future<List<String>> pretranslateCaptions(
  CaptionService service, {
  required ({Film film, EpisodeRef? episode})? identity,
  required List<TimedCaption> targets,
  required Map<TimedCaption, String> translated,
  required Iterable<TimedCaption> nearby,
  required Map<String, String> terms,
  required bool Function() current,
}) => _requestBatch(
  () => identity == null
      ? service.translate([for (final cue in targets) cue.text])
      : smartTranslate(
          service,
          film: identity.film,
          episode: identity.episode,
          targets: targets,
          translated: translated,
          nearby: nearby,
          terms: terms,
        ),
  current: current,
);

class FullCaptionJob {
  FullCaptionJob({
    required Film film,
    EpisodeRef? episode,
    required this.paths,
    required this.api,
    required this.service,
    required this.cues,
    required this.positionMs,
    required this.onChanged,
  }) : _film = _filmInfo(film, episode);

  final JsonMap _film;
  final Paths paths;
  final ApiProfile api;
  final CaptionService Function(ApiProfile) service;
  final List<TimedCaption> cues;
  final int Function() positionMs;
  final void Function() onChanged;
  final translated = <TimedCaption, String>{};
  final skipped = <TimedCaption>{};
  final _draft = <TimedCaption, String>{};

  // A review pass must not hold up playback. Only reviewed lines enter the cache and SRT.
  String? displayText(TimedCaption cue) => translated[cue] ?? _draft[cue];

  String status = '';
  File? output;
  bool incomplete = false;
  CaptionService? _client;
  bool _cancelled = false;

  void cancel() {
    _cancelled = true;
    _draft.clear();
    _client?.close();
    _client = null;
  }

  void _progress(String message) {
    status = message;
    onChanged();
  }

  Future<void> run() async {
    if (cues.any((cue) => cue.text.length > 640)) {
      throw const FormatException('存在超过 640 字的字幕，请拆分长句后再精译。');
    }
    final id = stableId(
      jsonEncode([
        api.id,
        api.address.toString(),
        api.model,
        _film,
        for (final cue in cues) [cue.start, cue.end, cue.text],
      ]),
    );
    final directory = Directory(p.join(paths.profile, 'subtitles', 'translations'));
    final cache = File(p.join(directory.path, '$id.json'));
    final srt = File(p.join(directory.path, 'Togata-$id.zh-Hans.srt'));
    await directory.create(recursive: true);
    var read = 0;
    var guide = '';
    final joins = <int>{};
    final checked = List<String?>.filled(cues.length, null);
    if (await cache.exists()) {
      final saved = jsonDecode(await cache.readAsString());
      const invalid = FormatException('精译缓存损坏，请清理字幕缓存后重试。');
      if (saved is! JsonMap ||
          saved['read'] is! int ||
          saved['guide'] is! String ||
          saved['checked'] is! List)
        throw invalid;
      read = saved['read'] as int;
      guide = saved['guide'] as String;
      final rows = saved['checked'] as List;
      if (read <= 0 ||
          read > cues.length ||
          guide.isEmpty ||
          guide.length > 4096 ||
          rows.length != cues.length) {
        throw invalid;
      }
      joins.addAll(captionJoins(saved, 1, read));
      for (final (i, text) in rows.indexed) {
        if (text == null) continue;
        if (text is! String || text.isEmpty || text.length > 1280 || text.contains('\x00')) throw invalid;
        checked[i] = translated[cues[i]] = text;
      }
    }
    if (_cancelled) return;
    bool current() => !_cancelled;
    Future<void> save() => atomicWrite(
      cache.path,
      utf8.encode(jsonEncode({'read': read, 'guide': guide, 'joins': joins.toList(), 'checked': checked})),
    );

    // The guide is carried forward between pages. Every line has been read
    // before a batch is translated, even when playback starts mid-film.
    try {
      while (read < cues.length) {
        final start = read;
        final page = <String>[];
        var size = 0;
        while (read < cues.length && page.length < 512 && size + cues[read].text.length <= 24000) {
          final line = cues[read++].text;
          size += line.length + 1;
          page.add(line);
        }
        _progress('正在通读分句 · $read / ${cues.length}');
        if (_cancelled) return;
        final client = _client ??= service(api);
        final context = {
          'film': _film,
          if (guide.isNotEmpty) 'guide': guide,
          if (start > 0) 'previous': cues[start - 1].text,
        };
        final analysis = await _requestBatch(() => client.analyzeCaptions(context, page), current: current);
        if (_cancelled) return;
        guide = analysis.guide;
        for (final id in analysis.joins) {
          final i = start + id;
          if (_adjacentSpeech(cues[i - 1], cues[i])) joins.add(i);
        }
        await save();
        if (_cancelled) return;
      }

      final pending = <({int start, int end, int until})>[];
      for (var i = 0; i < cues.length;) {
        if (checked[i] != null) {
          i++;
          continue;
        }
        final start = i;
        var size = 0;
        while (i < cues.length &&
            checked[i] == null &&
            i < start + 24 &&
            size + cues[i].text.length <= 2400) {
          size += cues[i++].text.length;
        }
        if (i < cues.length && checked[i] == null) i = _batchEnd(start, i, joins.contains);
        final until = cues.getRange(start, i).map((cue) => cue.end).reduce(max);
        pending.add((start: start, end: i, until: until));
      }
      var done = checked.whereType<String>().length;
      while (pending.isNotEmpty) {
        final at = positionMs();
        final next = pending.indexWhere((batch) => batch.until > at);
        final (:start, :end, until: _) = pending.removeAt(next == -1 ? 0 : next);
        final batch = cues.sublist(start, end);
        final context = {
          'film': _film,
          'guide': guide,
          ..._timing(batch, (i) => joins.contains(start + i)),
          ..._context(cues.sublist(max(0, start - 12), start), cues.skip(end).take(6), translated),
        };
        final lines = [for (final cue in batch) cue.text];
        _progress('正在翻译 · 已校对 $done / ${cues.length}');
        if (_cancelled) return;
        final client = _client ??= service(api);
        final List<String> result;
        try {
          final draft = await _requestBatch(() => client.translateCaptions(context, lines), current: current);
          if (_cancelled) return;
          for (final (offset, text) in draft.indexed) {
            _draft[cues[start + offset]] = text;
          }
          _progress('正在校对 · $done / ${cues.length}');
          if (_cancelled) return;
          result = await _requestBatch(
            () => client.translateCaptions(context, lines, draft: draft),
            current: current,
          );
        } on CaptionReplyFormatException {
          if (_cancelled) return;
          skipped.addAll(batch);
          _draft.clear();
          continue;
        }
        if (_cancelled) return;
        for (final (offset, text) in result.indexed) {
          checked[start + offset] = translated[cues[start + offset]] = text;
        }
        done += result.length;
        _draft.clear();
        await save();
        if (_cancelled) return;
      }
      if (skipped.isNotEmpty) {
        incomplete = true;
        _progress('精译未完成 · 回复格式有误，${cues.length - done} 条字幕保留原文。重新开启精译可补译，补齐后生成 SRT。');
        return;
      }
      final buffer = StringBuffer();
      for (final (i, cue) in cues.indexed) {
        final line = checked[i]!.replaceAll(RegExp(r'[\r\n]+'), '\r\n');
        buffer.write('${i + 1}\r\n${_time(cue.start)} --> ${_time(cue.end)}\r\n$line\r\n\r\n');
      }
      final bytes = utf8.encode(buffer.toString());
      if (bytes.length > 16 * 1024 * 1024) throw const FormatException('精译字幕超过 16 MiB，无法导出。');
      await atomicWrite(srt.path, bytes);
      if (_cancelled) return;
      output = srt;
      _progress('精译完成 · ${cues.length} 条，已生成 SRT');
    } finally {
      _draft.clear();
      _client?.close();
      _client = null;
    }
  }
}

String _time(int ms) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(ms ~/ 3600000)}:${two(ms ~/ 60000 % 60)}:${two(ms ~/ 1000 % 60)},${(ms % 1000).toString().padLeft(3, '0')}';
}
