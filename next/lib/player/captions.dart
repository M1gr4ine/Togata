import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../desk.dart';
import '../desktop.dart';
import '../worker.dart';
import 'engine.dart';
import 'subtitles.dart';
import 'translation.dart';

enum CaptionMode { original, text, buffered, live }

int captionRank(MediaTrack track) =>
    _rank(track.language, track.title, hearingImpaired: track.cc, forced: track.forced);

int _rank(String language, String title, {bool hearingImpaired = false, bool forced = false}) {
  final name = '$language $title'.toLowerCase();
  final terms = name.split(RegExp('[^a-z0-9]+')).toSet();
  bool has(String options) => options.split(' ').any(terms.contains);
  final china =
      has('zh zho chi cmn yue chinese mandarin cantonese cn') ||
      RegExp('中文|华语|華語|国语|國語|粤语|粵語|中英|英中|中字|汉语|漢語').hasMatch(name);
  final simplified =
      has('hans chs zhs zhcn zhhans gb2312 gbk') ||
      china && terms.contains('simplified') ||
      RegExp('简体|簡體|简中|簡中|中简|中簡|简英|簡英|英简|英簡').hasMatch(name) ||
      title.trim() == '简';
  final traditional =
      has('hant cht zht zhtw zhhk zhhant big5') ||
      china && terms.contains('traditional') ||
      RegExp('繁体|繁體|繁中|中繁|繁英|英繁|正體|正体').hasMatch(name) ||
      title.trim() == '繁';
  final cc =
      hearingImpaired ||
      has('cc sdh cc1 cc2 cc3 cc4 eia608 eia708') ||
      RegExp('closed.?caption|eia.?[67]08|hearing.?impaired|听障|聽障|无障碍|無障礙').hasMatch(name);
  final rank = simplified
      ? 400
      : traditional
      ? 300
      : china && has('cn sg')
      ? 400
      : china && (has('tw hk mo yue cantonese taiwan') || RegExp('香港|台灣|台湾|臺灣|粤语|粵語').hasMatch(name))
      ? 300
      : china
      ? 350
      : cc
      ? 200
      : title.startsWith('同名字幕 · ')
      ? 100
      : 0;
  if (rank == 0) return 0;
  final partial = forced || has('forced signs') || RegExp('仅标识|強制|强制|仅特效').hasMatch(name);
  return rank + (cc ? 1 : 0) - (partial ? 175 : 0);
}

bool english(MediaTrack track) => _english(track.language, track.title);
bool _english(String language, String title) {
  if (_rank(language, title) >= 300) return false;
  if (RegExp(
    r'(?:^|[^a-z])(?:en|eng|english)(?:$|[^a-z])|英文|英语|英語',
    caseSensitive: false,
  ).hasMatch('$language $title'))
    return true;
  if (language.isNotEmpty && language != 'und') return false;
  return !_languageNames(title).any((s) => _languageLabel.hasMatch(s) || _foreignLanguage.hasMatch(s));
}

final _nonDialogue = RegExp(
  r'\b(songs?|forced|signs?|commentary|lyrics?)\b|仅特效|僅特效|仅标识|僅標識|强制|強制|歌曲|歌词|歌詞|解说|解說|解説|[中简簡繁][日韩韓法德俄西英]|[日韩韓法德俄西英][中简簡繁]',
  caseSensitive: false,
);
final _foreignLanguage = RegExp(
  r'^(?:en|eng|ja|jp|jpn|ko|kor|fr|fra|fre|de|deu|ger|es|spa|ru|rus|it|ita|pt|por|ar|ara|hi|hin|th|tha|vi|vie|id|ind|nl|nld|dut|pl|pol|tr|tur|uk|ukr)(?:[-_][a-z0-9]{2,8})*$',
  caseSensitive: false,
);
final _languageLabel = RegExp(
  r'^(?:english|japanese|korean|french|français|german|deutsch|spanish|español|russian|русский|italian|italiano|portuguese|português|arabic|hindi|thai|vietnamese|indonesian|dutch|polish|turkish|ukrainian|英文|英语|英語|日文|日语|日語|日本語|韩文|韩语|韓文|韓語|한국어|法文|法语|法語|德文|德语|德語|西班牙文|西班牙语|西班牙語|俄文|俄语|俄語|意大利文|意大利语|葡萄牙文|葡萄牙语|阿拉伯文|阿拉伯语|泰文|泰语|越南文|越南语)$',
  caseSensitive: false,
);
final _trackType = RegExp(
  r'\b(?:closed[ -]?captions?|subtitles?|captions?|subs?|cc|sdh|srt|vtt)\b|字幕|听障|聽障',
  caseSensitive: false,
);

Iterable<String> _languageNames(String label) => label
    .split('·')
    .map(
      (s) => s.replaceAll(_trackType, ' ').replaceAll(RegExp(r'^[\s\[\]()（）:._-]+|[\s\[\]()（）:._-]+$'), ''),
    );

// A filename or an untagged track is not consent to send dialogue to an API.
bool automaticText(String language, String label, {required bool cloud}) {
  if (_rank(language, label) >= 300 || _nonDialogue.hasMatch('$language $label')) return false;
  bool supported(String value) => cloud
      ? _foreignLanguage.hasMatch(value) || _languageLabel.hasMatch(value)
      : RegExp(
          r'^(?:en|eng)(?:[-_][a-z0-9]{2,8})*$|^(?:english|英文|英语|英語)$',
          caseSensitive: false,
        ).hasMatch(value);
  return supported(language) || _languageNames(label).any(supported);
}

MediaTrack? matchingTrack(Iterable<MediaTrack> tracks, MediaTrack previous, {required bool sameRoute}) {
  final unnamed = previous.language.isEmpty && previous.title.isEmpty;
  final candidates = tracks.where(
    (t) =>
        t.external == previous.external &&
        t.language.toLowerCase() == previous.language.toLowerCase() &&
        t.title.toLowerCase() == previous.title.toLowerCase() &&
        (!unnamed || sameRoute && t.id == previous.id),
  );
  return candidates.where((t) => t.id == previous.id).firstOrNull ?? candidates.firstOrNull;
}

typedef Cue = ({double start, double end, String text});

List<Cue> captionBatch(Iterable<Cue> lines, double at, Set<Cue> known) {
  final result = <Cue>[];
  double? previous;
  for (final line in lines) {
    if (line.end <= at || line.end <= line.start || line.start > at + 20) continue;
    if (previous != null && line.start - previous > 6) break;
    previous = line.end;
    if (known.contains(line)) continue;
    result.add(line);
    if (result.length == 8) break;
  }
  return result;
}

class CaptionSession {
  CaptionSession(this.desk, this.window, this.engine, this.notice) {
    _events = desk.media.events.listen(_speechEvent);
    vault = Vault(desk.paths, window.protect);
  }

  final FilmDesk desk;
  final Desktop window;
  final Engine engine;
  final void Function(String) notice;
  late final Vault vault;
  late final StreamSubscription<Message> _events;
  final _clock = Stopwatch()..start();
  final _translated = <Cue, String>{};
  final _services = <CaptionService>{};
  final _jobs = <WorkerCall>{};
  PlaybackSnapshot _state = const PlaybackSnapshot();
  CaptionMode mode = CaptionMode.original;
  String status = '', _language = '', _display = '';
  String? _local;
  bool _busy = false, _fallingBack = false, _configuring = false;
  bool? _manualApi;
  String _movie = '', _route = '';
  double _offset = 0;
  int _duration = 0;
  final _imported = <String, Caption>{};
  ({CaptionMode mode, MediaTrack? track, String route})? _selection;
  bool _resetting = false, _retryBuffered = false;
  bool _dumping = false;
  WorkerCall? _listening;
  Future<void>? _stoppingLive;
  int _epoch = 0, _choice = 0, _next = 0, _misses = 0, _liveId = 0, _sequence = 0, _timeouts = 0;
  final pending = <Caption>[];
  Uri? _hls;
  int? _textId;
  ApiProfile? api;
  double _readAt = 0;
  bool get _speech => mode == CaptionMode.buffered || mode == CaptionMode.live;
  bool get _idle =>
      _configuring || _state.paused || _state.buffering || _speech && (_state.muted || _state.volume == 0);
  String get _tag {
    final audio = _state.selected('audio');
    if (audio != null && audio.language.isNotEmpty && audio.language != 'und') return audio.language;
    return _state.tracks.where((t) => t.type == 'audio').length == 1 && _language.isNotEmpty
        ? _language
        : 'auto';
  }

  Future<void> begin(
    PlaybackSnapshot state,
    List<Caption> external, {
    String? local,
    required String movie,
    required String route,
    String language = '',
    Uri? hls,
  }) async {
    final current = ++_choice;
    if (movie != _movie) {
      _selection = null;
      _manualApi = null;
      _imported.clear();
      _offset = 0;
      _timeouts = 0;
    } else if (!sameRendition(_duration, state.duration.round())) {
      _offset = 0;
      _imported.clear();
      if (_selection?.track?.external == true)
        _selection = (mode: CaptionMode.original, track: null, route: route);
    }
    _movie = movie;
    _route = route;
    _duration = state.duration.round();
    _state = state;
    _language = language;
    _local = local;
    _hls = hls;
    if (_manualApi != true) api = null;
    try {
      vault.load();
    } catch (e) {
      notice('读取翻译配置失败，已使用本地模式。$e');
    }
    if (api != null && !vault.contains(api!)) {
      api = null;
      _manualApi = false;
    }
    if (_offset != 0) await engine.set('sub-delay', _offset);
    final seen = <String>{};
    for (final sub in [...external, ..._imported.values]) {
      if (current != _choice) return;
      if (!seen.add(sub.url)) continue;
      if (webUri(sub.url) != null) {
        pending.add(sub);
        continue;
      }
      try {
        await engine.command(['sub-add', sub.url, 'auto', sub.label, sub.language]);
      } catch (e) {
        if (current == _choice) notice('无法载入 ${sub.label}：$e');
      }
    }
    if (current != _choice) return;
    final subs = await _tracks();
    if (current != _choice) return;
    if (_selection case final choice?) {
      if (choice.mode == CaptionMode.live || choice.mode == CaptionMode.buffered) {
        if (_manualApi == null && vault.current?.speech == true) api = vault.current;
        await listen(buffered: choice.mode == CaptionMode.buffered, manual: false);
        return;
      }
      final prior = choice.track;
      if (prior == null) {
        await engine.set('sid', 'no');
        return;
      }
      if (choice.mode == CaptionMode.text && _manualApi == null && vault.current?.enabled == true)
        api = vault.current;
      final translate = choice.mode == CaptionMode.text && (api != null || english(prior));
      final found = matchingTrack(subs, prior, sameRoute: route == choice.route);
      if (found != null) {
        await select(found, translate: translate, manual: false);
      } else {
        final remote = prior.external
            ? pending.where((c) => c.label == prior.title && c.language == prior.language).firstOrNull
            : null;
        if (remote != null) {
          await openCaption(remote, translate: translate, manual: false);
        } else {
          await engine.set('sid', 'no');
          notice('这条线路没有先前手选的字幕轨。');
        }
      }
      return;
    }
    final profile = desk.profile;
    if (!profile.showChineseSubtitles) {
      await engine.set('sid', 'no');
      return;
    }
    final useApi = _manualApi ?? vault.current?.enabled == true;
    bool autoText(String language, String title) =>
        profile.translateCaptions && automaticText(language, title, cloud: useApi);
    bool translateTrack(MediaTrack t) =>
        t.external &&
        t.text &&
        !t.forced &&
        !{'ass', 'ssa'}.contains(t.codec) &&
        autoText(t.language, t.title);
    int localScore(MediaTrack t) => translateTrack(t) ? 225 : captionRank(t);
    int remoteScore(Caption c) => autoText(c.language, c.label) ? 225 : _rank(c.language, c.label);

    // Prefer Chinese, then translatable external text, then a complete CC track.
    subs.sort((a, b) => localScore(b).compareTo(localScore(a)));
    pending.sort((a, b) => remoteScore(b).compareTo(remoteScore(a)));
    final best = subs.firstOrNull;
    final localRank = best == null ? 0 : localScore(best);
    int hlsFailures = 0, catalogFailures = 0;
    for (final caption in pending.toList()) {
      if (remoteScore(caption) <= localRank) break;
      final fromHls = hls != null && Uri.parse(caption.url).origin == hls.origin;
      if (fromHls ? hlsFailures >= 2 : catalogFailures >= 3) continue;
      final MediaTrack? track;
      try {
        track = await _attach(caption, current);
      } on Exception catch (e) {
        if (current != _choice) return;
        if (fromHls) {
          hlsFailures++;
        } else {
          catalogFailures++;
        }
        notice('无法载入 ${caption.label}：$e');
        continue;
      }
      if (track == null || current != _choice) return;
      final translate = autoText(caption.language, caption.label);
      if (translate && useApi) api ??= vault.current;
      await select(track, translate: translate, manual: false);
      return;
    }
    if (best != null && localRank > 0) {
      final translate = translateTrack(best);
      if (translate && useApi) api ??= vault.current;
      await select(best, translate: translate, manual: false);
    } else if (best == null &&
        pending.length == hlsFailures + catalogFailures &&
        profile.autoSpeech &&
        state.selected('audio') != null) {
      if (_manualApi == null && vault.current?.speech == true) api = vault.current;
      await listen(buffered: true, manual: false);
    } else {
      await select(null, manual: false);
    }
  }

  Caption? get previewSource {
    final options = pending.where((t) => automaticText(t.language, t.label, cloud: api != null));
    return options.where((t) => _english(t.language, t.label)).firstOrNull ?? options.firstOrNull;
  }

  Future<List<MediaTrack>> _tracks() async {
    final raw = await engine.call('get', 'track-list') as List;
    return raw.map((obj) => MediaTrack(obj)).where((track) => track.type == 'sub').toList();
  }

  Future<void> openCaption(Caption caption, {bool translate = false, bool manual = true}) async {
    final current = ++_choice;
    final track = await _attach(caption, current);
    if (current == _choice && track != null) await select(track, translate: translate, manual: manual);
  }

  Future<MediaTrack?> _attach(Caption caption, int current) async {
    final path = await captionSource(caption, desk.paths, desk.net.fetch, relay: _hls);
    if (current != _choice) return null;
    final previous = (await _tracks()).map((t) => t.id).toSet();
    if (current != _choice) return null;
    await engine.command(['sub-add', path, 'auto', caption.label, caption.language]);
    if (current != _choice) return null;
    final track = (await _tracks()).where((t) => !previous.contains(t.id)).firstOrNull;
    if (current != _choice) return null;
    if (track == null) throw const FormatException('播放器未识别该字幕轨。');
    pending.remove(caption);
    return track;
  }

  Future<void> add(String path) async {
    if (!isLocalPath(path) ||
        !{'.srt', '.ass', '.ssa', '.vtt'}.contains(p.extension(path).toLowerCase()) ||
        !await File(path).exists())
      throw const FormatException('请选择本机 SRT、ASS、SSA 或 VTT 文件。');
    final current = ++_choice;
    final label = p.basename(path);
    await engine.command(['sub-add', path, 'select', label]);
    if (current != _choice) return;
    final track = (await _tracks()).where((t) => t.external && t.selected).firstOrNull;
    if (current != _choice) return;
    if (track == null) throw const FormatException('未能启用这条字幕。');
    _imported[path] = Caption(url: path, label: label);
    await select(track);
  }

  Future<void> select(MediaTrack? track, {bool translate = false, bool manual = true}) async {
    if (translate && (track == null || !track.text || !english(track) && api == null)) {
      throw const FormatException('本地仅支持英文文字轨。其他外语可以选择 API，图片字幕请直接观看。');
    }
    final current = ++_choice;
    await reset();
    if (current != _choice) return;
    _translated.clear();
    mode = translate ? CaptionMode.text : CaptionMode.original;
    _textId = track?.id;
    status = translate ? '按当前时间预译文字字幕' : '';
    await engine.set('sid', track?.id ?? 'no');
    if (current == _choice && manual) _selection = (mode: mode, track: track, route: _route);
  }

  Future<void> listen({required bool buffered, bool manual = true}) async {
    if (_state.selected('audio') == null) throw const FormatException('影片没有可听译的音轨。');
    final choice = ++_choice;
    mode = CaptionMode.original;
    _textId = null;
    _translated.clear();
    await reset();
    if (choice != _choice) return;
    await engine.set('sid', 'no');
    if (choice != _choice) return;
    mode = buffered ? CaptionMode.buffered : CaptionMode.live;
    if (manual) _selection = (mode: mode, track: null, route: _route);
    _fallingBack = _retryBuffered = false;
    status = buffered ? '按进度预读当前音轨' : '实时听译 · 仅本播放器';
  }

  Future<void> changeApi(ApiProfile? selected, {bool manual = true}) async {
    api = selected;
    if (manual) _manualApi = selected != null;
    _translated.clear();
    _timeouts = 0;
    await reset();
    final selectedTrack = _state.selected('sub');
    if (mode == CaptionMode.text && selected == null && selectedTrack != null && !english(selectedTrack)) {
      await select(selectedTrack);
    }
  }

  Future<void> _reconcileApi(ApiProfile? before) async {
    if (before == null || !identical(api, before)) return;
    if (_manualApi == true) {
      if (!vault.contains(before)) await changeApi(null);
      return;
    }
    if (before.id == vault.currentId && vault.contains(before)) return;
    final current = vault.current;
    final enabled = _speech ? current?.speech == true : mode == CaptionMode.text && current?.enabled == true;
    await changeApi(enabled ? current : null, manual: false);
  }

  Future<void> manageApi(Future<void> Function() edit) async {
    final before = api;
    _configuring = true;
    try {
      await reset();
      await edit();
    } finally {
      try {
        vault.load();
      } finally {
        _configuring = false;
        await _reconcileApi(before);
      }
    }
  }

  Future<void> delay(double seconds) async {
    final value = seconds.clamp(-600.0, 600.0);
    await engine.set('sub-delay', value);
    _offset = value;
  }

  Future<void> clear() async {
    ++_choice;
    pending.clear();
    mode = CaptionMode.original;
    _textId = null;
    status = '';
    _translated.clear();
    await reset();
  }

  Future<void> reset() async {
    final current = ++_epoch;
    _resetting = true;
    ++_sequence;
    _busy = false;
    _misses = _next = 0;
    _readAt = 0;
    if (_speech) _translated.clear();
    for (final service in _services) {
      service.close();
    }
    _services.clear();
    try {
      await Future.wait([
        _stopLive(),
        _show(''),
        for (final task in _jobs.toList()) task.cancel(),
        if (_dumping) engine.cancelDump(),
      ]);
    } finally {
      if (current == _epoch) {
        _dumping = false;
        _resetting = false;
      }
    }
  }

  void onState(PlaybackSnapshot state) {
    final audioChanged = _state.selected('audio')?.id != state.selected('audio')?.id;
    _state = state;
    if (mode == CaptionMode.original || _resetting || _configuring) return;
    if (_speech && (audioChanged || _retryBuffered && !_idle && state.buffer >= 8)) {
      if (_fallingBack) {
        mode = CaptionMode.buffered;
        _fallingBack = _retryBuffered = false;
        status = '按进度预读当前音轨';
      }
      unawaited(reset());
      return;
    }
    final at = mode == CaptionMode.live ? state.position : state.position - state.delay;
    final silent = _speech && (state.buffering || state.volume == 0 || state.muted);
    final label = silent
        ? ''
        : _translated.entries
              .where((e) => e.key.start <= at && at < e.key.end)
              .map((e) => e.value)
              .join('\n');
    if (label != _display) unawaited(_show(label));
    if (_idle) {
      if (_liveId != 0) unawaited(_stopLive());
      return;
    }
    if (_busy || _clock.elapsedMilliseconds < _next) return;
    if (mode == CaptionMode.text && state.selected('sub')?.id != _textId) return;
    if (mode == CaptionMode.live && (_liveId != 0 || _stoppingLive != null)) return;
    if (mode == CaptionMode.buffered &&
        (_readAt > state.position + 10 || state.duration > 0 && _readAt >= state.duration - .2))
      return;
    unawaited(_work(_epoch));
  }

  int _x = 640, _y = 635, _position = 100;
  void viewport(double width, double height, double bottom, double right) {
    final position = (100 - bottom * 100 / height).floor().clamp(0, 100);
    final x = (640 * (1 - right / width)).round();
    final y = math.min(635, (720 * (1 - bottom / height)).floor() - 10);
    if (position != _position) {
      _position = position;
      unawaited(engine.set('sub-pos', position).catchError((Object e) => notice('字幕位置：$e')));
    }
    if ((x < 640) != (_x < 640)) {
      unawaited(
        engine.set('sub-align-x', x < 640 ? 'left' : 'center').catchError((Object e) => notice('字幕对齐：$e')),
      );
    }
    if (x == _x && y == _y) return;
    _x = x;
    _y = y;
    if (_display.isNotEmpty) unawaited(_show(_display, reposition: true));
  }

  Future<void> _show(String label, {bool reposition = false}) async {
    if (_display == label && !reposition) return;
    _display = label;
    final safe = String.fromCharCodes(label.runes.take(230))
        .replaceAll('\\', '＼')
        .replaceAll('{', '｛')
        .replaceAll('}', '｝')
        .replaceAll(RegExp(r'[\x00-\x1f]'), ' ');
    final line = safe.isEmpty
        ? ''
        : '{\\an2\\pos($_x,$_y)' +
              r'\q0\fnMicrosoft YaHei\fs34\b1\bord2\shad1\1c&HFFFFFF&\3c&H000000&}' +
              safe;
    await engine.command([
      'osd-overlay',
      '73',
      line.isEmpty ? 'none' : 'ass-events',
      line,
      '1280',
      '720',
      '10',
    ]);
    if (label == _display) await engine.set('sub-visibility', label.isEmpty);
  }

  Future<void> _work(int epoch) async {
    _busy = true;
    _next = _clock.elapsedMilliseconds + 510;
    try {
      switch (mode) {
        case CaptionMode.original:
          return;
        case CaptionMode.text:
          await _text(epoch);
        case CaptionMode.buffered:
          await _read(epoch);
        case CaptionMode.live:
          await _startLive(epoch);
      }
      if (_epoch == epoch) _misses = 0;
    } catch (e) {
      if (_epoch != epoch) return;
      _misses++;
      if (mode == CaptionMode.buffered && _misses >= 3) {
        mode = CaptionMode.live;
        _fallingBack = true;
        _retryBuffered = _local == null && _state.buffer < 3;
        status = '预读不可用，已切到本机实时听译';
        notice('$status：$e');
      } else if (mode != CaptionMode.buffered) {
        mode = CaptionMode.original;
        status = '已停止翻译：$e';
        notice(status);
        await _show('');
      }
    } finally {
      if (_epoch == epoch) _busy = false;
    }
  }

  Future<Message> _job(String op, Message body) async {
    final task = desk.media.begin(op, body);
    _jobs.add(task);
    try {
      return await task.result;
    } finally {
      _jobs.remove(task);
    }
  }

  Future<List<String>> _localize(List<String> lines) async {
    final service = await _job('translate', {'lines': lines});
    return (service['lines'] as List).cast<String>();
  }

  Future<List<String>> _remote(List<String> lines, {bool live = false}) async {
    final service = CaptionService(api!);
    _services.add(service);
    try {
      return await service.translate(
        lines,
        limit: live ? const Duration(milliseconds: 500) : const Duration(seconds: 8),
      );
    } finally {
      _services.remove(service);
      service.close();
    }
  }

  Future<void> _text(int epoch) async {
    final at = _state.position - _state.delay;
    final raw = await engine.call('cues', at) as List;
    if (epoch != _epoch || _idle) return;
    final lines = raw.map<Cue>(
      (item) => (start: item['start'] as double, end: item['end'] as double, text: item['text'] as String),
    );
    final batch = captionBatch(lines, at, _translated.keys.toSet());
    if (batch.isEmpty) return;
    final texts = batch.map((c) => c.text).toList();
    List<String>? translated;
    if (api != null && (_manualApi == true || api!.enabled)) {
      try {
        translated = await _remote(texts);
      } catch (e) {
        if (epoch != _epoch) return;
        if (!english(_state.selected('sub')!)) rethrow;
        status = 'API 暂不可用，改用本机英中翻译。';
        notice(status);
        api = null;
        _manualApi = false;
      }
    }
    if (translated == null) {
      if (!english(_state.selected('sub')!)) throw const FormatException('本地仅支持英文文字字幕，已保留原字幕。');
      translated = await _localize(texts);
    }
    if (epoch != _epoch) return;
    for (final (i, cue) in batch.indexed) {
      _translated[cue] = translated[i];
    }
    status = '已预译 ${_translated.length} 条文字字幕';
  }

  Future<void> _read(int epoch) async {
    final audio = _state.selected('audio');
    if (audio == null || audio.external || audio.index < 0) throw const FormatException('选中音轨不支持预读。');
    final start = math.max(_readAt, _state.position);
    var span = _state.duration > 0 ? math.min(6.0, _state.duration - start) : 6.0;
    double? anchor;
    if (_local == null) {
      final cache = await engine.call('get', 'demuxer-cache-state') as JsonMap;
      final ranges = (cache['seekable-ranges'] as List? ?? []).cast<JsonMap>();
      final range = ranges
          .where((r) => (r['start'] as num) <= start && (r['end'] as num) > start)
          .firstOrNull;
      if (range == null) throw const FormatException('当前位置还没有缓存。');
      span = math.min(span, (range['end'] as num).toDouble() - start - .1);
      if (span < .2 || span < 1.5 && start > _state.position + 1) throw const FormatException('缓存不足，等待后续片段。');
      if (_idle || epoch != _epoch) return;
      final window = await engine.cacheSpan(start, span);
      anchor = window.anchor;
      span = window.seconds;
    }
    if (span < .2 || epoch != _epoch || _idle) return;
    final setup = await _job('prepareAudio', {
      if (_local != null) 'file': _local,
      'start': start,
      'seconds': span,
      'audio': audio.index,
      'language': _tag,
      'format': _hls != null ? 'ts' : 'mkv',
    });
    final job = setup['job'];
    if (_idle || epoch != _epoch) {
      await desk.media.call('cancelAudio', {'job': job});
      return;
    }
    final read = _job('readAudio', {'job': job, if (anchor != null) 'anchor': anchor});
    _dumping = anchor != null;
    final List<Object?> results;
    try {
      results = await Future.wait<Object?>([
        read,
        if (anchor != null) engine.dumpAudio(start, start + span, setup['pipe']),
      ]);
    } finally {
      if (epoch == _epoch) _dumping = false;
    }
    if (epoch != _epoch) return;
    final data = results.first as Message;
    _readAt = start + (data['seconds'] as num).toDouble();
    _translated.removeWhere((key, value) => key.end < _state.position - 10);
    final foreign = <Cue>[];
    for (final segment in (data['segments'] as List).cast<Message>()) {
      final cue = (
        start: (segment['start'] as num).toDouble(),
        end: (segment['end'] as num).toDouble(),
        text: segment['text'] as String,
      );
      if (segment['language'] == 'zh' && segment['pivot'] != true) {
        _translated[cue] = cue.text;
      } else {
        foreign.add(cue);
      }
    }
    if (foreign.isEmpty) return;
    final lines = foreign.map((cue) => cue.text).toList();
    final local = await _localize(lines);
    if (epoch != _epoch) return;
    for (final (i, cue) in foreign.indexed) _translated[cue] = local[i];
    if (api == null || _manualApi != true && !api!.speech || _idle) return;
    double captionClock() => _state.position - math.min(0, _state.delay);
    final pending = foreign.where((cue) => cue.start > captionClock()).take(8).toList();
    if (pending.isEmpty) return;
    try {
      final translated = await _remote(pending.map((cue) => cue.text).toList());
      if (epoch != _epoch) return;
      for (final (i, cue) in pending.indexed) {
        if (cue.start > captionClock()) _translated[cue] = translated[i];
      }
    } catch (e) {
      if (epoch == _epoch) {
        api = null;
        _manualApi = false;
        notice('听译 API 不可用，保留本机预译。$e');
      }
    }
  }

  Future<void> _startLive(int epoch) async {
    final request = _listening = desk.media.begin('listen', {'pid': pid, 'language': _tag});
    _liveId = request.id;
    try {
      await request.result;
    } catch (e) {
      if (_epoch != epoch || _liveId != request.id) return;
      _liveId = 0;
      rethrow;
    } finally {
      if (_listening == request) _listening = null;
    }
  }

  Future<void> _stopLive() => _stoppingLive ??= _finishListening().whenComplete(() => _stoppingLive = null);

  Future<void> _finishListening() async {
    if (_liveId == 0) return;
    _liveId = 0;
    ++_sequence;
    await _listening?.cancel();
    if (desk.media.active) await desk.media.call('stopListen');
  }

  Future<void> _speechEvent(Message event) async {
    if (_liveId == 0 || event['request'] != _liveId || _idle) return;
    if (event['event'] == 'speechError') {
      status = '听译停止：${event['error']}';
      notice(status);
      mode = CaptionMode.original;
      await reset();
      return;
    }
    if (event['event'] != 'speech') return;
    final seq = ++_sequence;
    final preview = event['partial'] == true;
    final text = event['text'] as String;
    if (text.isEmpty) return;
    final start = _state.position;
    var translated = text;
    try {
      if (event['language'] != 'zh' || event['pivot'] == true) {
        String? result;
        if (_manualApi == true && !_fallingBack && api != null && !preview && _timeouts < 2) {
          try {
            result = (await _remote([text], live: true)).single;
            if (seq != _sequence) return;
            _timeouts = 0;
          } on TimeoutException {
            if (seq != _sequence) return;
            _timeouts++;
            if (_timeouts == 2) notice('实时听译连续两次超时，本次改用本机翻译。');
          } on Exception catch (e) {
            if (seq != _sequence) return;
            _timeouts = 2;
            notice('实时 API 不可用，改用本机翻译。$e');
          }
        }
        if (seq != _sequence) return;
        translated = result ?? (await _localize([text])).single;
      }
      if (_idle || seq != _sequence) return;
      _translated
        ..clear()
        ..[(start: start, end: _state.position + (preview ? 2.5 : 4), text: text)] = preview
            ? '$translated…'
            : translated;
      status = '实时听译 · ${event['language']} · ${event['backend']}';
    } catch (e) {
      if (seq == _sequence) {
        notice('实时听译停止：$e');
        await select(null);
      }
    }
  }

  Future<void> dispose() async {
    await _events.cancel();
    await clear();
  }
}
