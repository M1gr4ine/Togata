import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../desk.dart';
import '../desktop.dart';
import 'engine.dart';
import 'subtitles.dart';
import 'translation.dart';

enum CaptionMode { original, text }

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
bool automaticText(String language, String label) {
  if (_rank(language, label) >= 300 || _nonDialogue.hasMatch('$language $label')) return false;
  bool supported(String value) => _foreignLanguage.hasMatch(value) || _languageLabel.hasMatch(value);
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
    if (line.end <= at || line.end <= line.start || line.start > at + 20 || line.text.trim().isEmpty) {
      continue;
    }
    if (previous != null && line.start - previous > 6) break;
    previous = line.end;
    if (known.contains(line)) continue;
    result.add(line);
    if (result.length == 8) break;
  }
  return result;
}

class CaptionSession {
  CaptionSession(
    this.desk,
    this.window,
    this.engine,
    this.notice, {
    CaptionService Function(ApiProfile)? service,
  }) : _service = service ?? CaptionService.new {
    vault = Vault(desk.paths, window.protect);
  }

  final FilmDesk desk;
  final Desktop window;
  final Engine engine;
  final void Function(String) notice;
  final CaptionService Function(ApiProfile) _service;
  late final Vault vault;
  final _clock = Stopwatch()..start();
  final _translated = <Cue, String>{};
  final _services = <CaptionService>{};
  PlaybackSnapshot _state = const PlaybackSnapshot();
  CaptionMode mode = CaptionMode.original;
  String status = '', _display = '';
  bool _busy = false, _configuring = false;
  bool? _manualApi;
  String _movie = '', _route = '';
  double _offset = 0;
  int _duration = 0;
  final _imported = <String, Caption>{};
  ({CaptionMode mode, MediaTrack? track, String route})? _selection;
  bool _resetting = false;
  int _epoch = 0, _choice = 0, _next = 0;
  final pending = <Caption>[];
  Uri? _hls;
  int? _textId;
  ApiProfile? api;
  bool get _idle => _configuring || _state.paused || _state.buffering;

  Future<void> begin(
    PlaybackSnapshot state,
    List<Caption> external, {
    required String movie,
    required String route,
    Uri? hls,
  }) async {
    final current = ++_choice;
    if (movie != _movie) {
      _selection = null;
      _manualApi = null;
      _imported.clear();
      _offset = 0;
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
    _hls = hls;
    if (_manualApi != true) api = null;
    try {
      vault.load();
    } catch (e) {
      notice('读取翻译配置失败，已保留原字幕。$e');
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
      final prior = choice.track;
      if (prior == null) {
        await engine.set('sid', 'no');
        return;
      }
      if (choice.mode == CaptionMode.text && _manualApi == null && vault.current?.enabled == true)
        api = vault.current;
      final translate = choice.mode == CaptionMode.text && api != null;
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
    await _chooseAutomatic(subs, current);
  }

  Future<void> _chooseAutomatic(List<MediaTrack> subs, int current) async {
    final profile = desk.profile;
    final hls = _hls;
    final useApi = _manualApi == true ? api != null : _manualApi != false && vault.current?.enabled == true;
    bool autoText(String language, String title) =>
        profile.translateCaptions && useApi && automaticText(language, title);
    // Embedded and external dialogue use the same decoded mpv text cues.
    bool translateTrack(MediaTrack t) => t.text && !t.forced && autoText(t.language, t.title);
    int localScore(MediaTrack t) => translateTrack(t)
        ? 225
        : math.max(captionRank(t), t.text && automaticText(t.language, t.title) ? 150 : 0);
    int remoteScore(Caption c) => autoText(c.language, c.label)
        ? 225
        : math.max(_rank(c.language, c.label), automaticText(c.language, c.label) ? 150 : 0);

    // Prefer full Chinese subtitles, then translatable text, then a complete CC track.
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
      if (!translate &&
          profile.translateCaptions &&
          !useApi &&
          automaticText(caption.language, caption.label)) {
        notice('未启用字幕翻译 API，已保留原字幕。');
      }
      return;
    }
    if (best != null && localRank > 0) {
      final translate = translateTrack(best);
      if (translate && useApi) api ??= vault.current;
      await select(best, translate: translate, manual: false);
      if (!translate && profile.translateCaptions && !useApi && automaticText(best.language, best.title)) {
        notice('未启用字幕翻译 API，已保留原字幕。');
      }
    } else {
      await select(null, manual: false);
    }
  }

  Caption? get previewSource {
    final options = pending.where((t) => automaticText(t.language, t.label));
    return options.where((t) => _english(t.language, t.label)).firstOrNull ?? options.firstOrNull;
  }

  Future<List<MediaTrack>> _tracks() async {
    final raw = await engine.call('get', 'track-list') as List;
    return raw.map((obj) => MediaTrack(obj)).where((track) => track.type == 'sub').toList();
  }

  Future<void> openCaption(Caption caption, {bool translate = false, bool manual = true}) async {
    if (translate && api == null) throw const FormatException('请先选择字幕翻译 API，当前字幕保持原文。');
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
    if (translate && api == null) throw const FormatException('请先选择字幕翻译 API，当前字幕保持原文。');
    if (translate && (track == null || !track.text)) throw const FormatException('请选择文字字幕，图片字幕请直接观看。');
    final current = ++_choice;
    await reset();
    if (current != _choice) return;
    _translated.clear();
    mode = translate ? CaptionMode.text : CaptionMode.original;
    _textId = track?.id;
    status = translate ? '等待可读取的文字字幕' : '';
    // Visibility belongs to the selected mode, never to an individual cue.
    // Hide before selecting a translated track, restore after switching away.
    if (translate) {
      await engine.set('sub-visibility', false);
      if (current != _choice) return;
    }
    await engine.set('sid', track?.id ?? 'no');
    if (!translate && current == _choice) await engine.set('sub-visibility', true);
    if (current == _choice && manual) _selection = (mode: mode, track: track, route: _route);
  }

  Future<void> changeApi(ApiProfile? selected, {bool manual = true}) async {
    if (selected != null && selected.key.isEmpty) throw const FormatException('请先填写字幕翻译 API 密钥。');
    api = selected;
    if (manual) _manualApi = selected != null;
    _translated.clear();
    await reset();
    if (mode == CaptionMode.text && selected == null) {
      mode = CaptionMode.original;
      status = '字幕翻译已关闭，显示原文';
      if (_selection?.mode == CaptionMode.text) {
        _selection = (mode: CaptionMode.original, track: _selection?.track, route: _route);
      }
      await engine.set('sub-visibility', true);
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
    final enabled = mode == CaptionMode.text && current?.enabled == true;
    await changeApi(enabled ? current : null, manual: false);
  }

  Future<void> manageApi(Future<void> Function() edit) async {
    final before = api;
    final previousDefault = vault.current;
    final choice = _choice;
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
    // Enabling a default while watching should take effect on this film too.
    // A manual track, provider, or off selection always wins.
    final selected = vault.current;
    if (before == null &&
        selected != null &&
        selected.enabled &&
        (previousDefault?.id != selected.id || previousDefault?.enabled != true) &&
        _manualApi == null &&
        _selection == null &&
        _movie.isNotEmpty &&
        desk.profile.showChineseSubtitles &&
        desk.profile.translateCaptions &&
        choice == _choice) {
      final tracks = await _tracks();
      if (choice == _choice) await _chooseAutomatic(tracks, choice);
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
    _busy = false;
    _next = 0;
    for (final service in _services) {
      service.close();
    }
    _services.clear();
    try {
      await _show('');
    } finally {
      if (current == _epoch) {
        _resetting = false;
      }
    }
  }

  void onState(PlaybackSnapshot state) {
    _state = state;
    if (mode == CaptionMode.original || _resetting || _configuring) return;
    if (state.selected('sub')?.id != _textId) {
      if (_display.isNotEmpty) unawaited(_show(''));
      return;
    }
    _paintCurrent();
    if (_idle) return;
    if (_busy || _clock.elapsedMilliseconds < _next) return;
    unawaited(_work(_epoch));
  }

  void _paintCurrent() {
    final at = _state.position - _state.delay;
    final label = _translated.entries
        .where((e) => e.key.start <= at && at < e.key.end)
        .map((e) => e.value)
        .join('\n');
    if (label != _display) unawaited(_show(label));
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

  // Route speech through the existing escaped mpv overlay so that the
  // Windows child video window cannot obscure it. Never replace a text track.
  Future<void> showSpeech(String label) async {
    if (mode == CaptionMode.original && !_resetting) await _show(label);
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
  }

  Future<void> _work(int epoch) async {
    _busy = true;
    _next = _clock.elapsedMilliseconds + 510;
    try {
      if (mode == CaptionMode.text) await _text(epoch);
    } catch (e) {
      if (_epoch != epoch) return;
      mode = CaptionMode.original;
      _translated.clear();
      if (_selection?.mode == CaptionMode.text) {
        _selection = (mode: CaptionMode.original, track: _selection?.track, route: _route);
      }
      status = '字幕翻译失败，已恢复原文：$e';
      notice(status);
      await _show('');
      if (_epoch == epoch) await engine.set('sub-visibility', true);
    } finally {
      if (_epoch == epoch) _busy = false;
    }
  }

  Future<List<String>> _remote(List<String> lines) async {
    final selected = api;
    if (selected == null) throw const FormatException('请先选择字幕翻译 API。');
    final service = _service(selected);
    _services.add(service);
    try {
      return await service.translate(lines);
    } finally {
      _services.remove(service);
      service.close();
    }
  }

  Future<void> _text(int epoch) async {
    final at = _state.position - _state.delay;
    final raw = await engine.call('cues', at) as List;
    if (epoch != _epoch || _idle || mode != CaptionMode.text || _state.selected('sub')?.id != _textId) return;
    final lines = raw.map<Cue>(
      (item) => (start: item['start'] as double, end: item['end'] as double, text: item['text'] as String),
    );
    final batch = captionBatch(lines, at, _translated.keys.toSet());
    if (batch.isEmpty) return;
    final texts = batch.map((c) => c.text).toList();
    if (api == null || _manualApi != true && !api!.enabled) {
      throw const FormatException('字幕翻译 API 未启用。');
    }
    final translated = await _remote(texts);
    if (epoch != _epoch || _state.selected('sub')?.id != _textId) return;
    for (final (i, cue) in batch.indexed) {
      _translated[cue] = translated[i];
    }
    status = '已预译 ${_translated.length} 条文字字幕';
    _paintCurrent();
  }

  Future<void> dispose() async {
    await clear();
  }
}
