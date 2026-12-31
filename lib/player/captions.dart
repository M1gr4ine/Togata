import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../desk.dart';
import '../desktop.dart';
import 'caption_project.dart';
import 'engine.dart';
import 'subtitles.dart';
import 'translation.dart';

enum CaptionMode { original, text }

typedef CaptionLines = ({String text, String original});

final _cueBreak = RegExp(r'\s*\n\s*');
final _dialogueDash = RegExp(r'^[-–—](?![-–—\d])');
final _speakerLabel = RegExp(r'^[^:：\n]{1,20}[:：](?!\d)');
final _cjk = RegExp(r'[\u3000-\u30ff\u3400-\u9fff\uff01-\uff60]');
final _finalPeriod = RegExp(r'。$', multiLine: true);

// Reflow a single cue, keeping speaker changes and simultaneous cues separate.
String _reflowCaption(String text) {
  if (!text.contains('\n')) return text;
  final parts = text.split(_cueBreak);
  final labeled = _speakerLabel.hasMatch(parts.first);
  var result = parts.first;
  for (final line in parts.skip(1)) {
    if (_dialogueDash.hasMatch(line) || labeled && _speakerLabel.hasMatch(line)) {
      result += '\n';
    } else if (!_cjk.hasMatch(result[result.length - 1]) && !_cjk.hasMatch(line[0])) {
      result += ' ';
    }
    result += line;
  }
  return result;
}

CaptionLines captionLines(
  Iterable<TimedCaption> cues,
  String Function(TimedCaption) displayed, {
  bool translating = true,
  bool originalBelow = false,
}) {
  if (!translating) return (text: cues.map(displayed).join('\n'), original: '');
  final primary = <String>[], originals = <String>[];
  for (final cue in cues) {
    final line = _reflowCaption(displayed(cue).trim());
    final source = _reflowCaption(cue.text.trim());
    if (line != source) {
      primary.add(line.replaceAll(_finalPeriod, ''));
    } else if (!originalBelow) {
      primary.add(source);
      continue;
    }
    originals.add(source);
  }
  return (text: primary.join('\n'), original: originals.join('\n'));
}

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

List<TimedCaption> captionBatch(Iterable<TimedCaption> lines, int at, Set<TimedCaption> known) {
  final result = <TimedCaption>[];
  int? previous;
  for (final line in lines) {
    if (line.end <= at || line.end <= line.start || line.start > at + 20000 || line.text.trim().isEmpty) {
      continue;
    }
    if (previous != null && line.start - previous > 6000) break;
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
    this.onChanged,
    CaptionService Function(ApiProfile)? service,
  }) : _service = service ?? CaptionService.new {
    vault = Vault(desk.paths, window.protect);
  }

  final FilmDesk desk;
  final Desktop window;
  final Engine engine;
  final void Function(String) notice;
  final void Function()? onChanged;
  final CaptionService Function(ApiProfile) _service;
  late final Vault vault;
  final _clock = Stopwatch()..start();
  final _translated = <TimedCaption, String>{};
  final _skipped = <TimedCaption>{};
  final _displayedCues = <TimedCaption, String?>{};
  List<TimedCaption> _window = const [];
  CaptionTimeline _timeline = CaptionTimeline(const []);
  Completer<void>? _fullPreview;
  Map<String, String> _terms = {};
  CaptionService? _client;
  PlaybackSnapshot _state = const PlaybackSnapshot();
  CaptionMode mode = CaptionMode.original;
  TranslationMode _translationMode = TranslationMode.quick;
  TranslationMode get translationMode => _translationMode;
  FullCaptionJob? _fullJob;
  File? get output => _fullJob?.output;
  late Film _film;
  EpisodeRef? _episode;
  String status = '';
  CaptionLines? _display;
  bool _firstState = true;
  Future<void>? _pendingWindow;
  bool _configuring = false;
  bool? _manualApi;
  bool? _translationRequested;
  bool get translationEnabled => _translationRequested ?? mode == CaptionMode.text;
  ApiProfile? get availableTranslationApi => api ?? (vault.current?.enabled == true ? vault.current : null);
  String _movie = '', _route = '';
  double _offset = 0;
  int _duration = 0;
  final _imported = <String, Caption>{};
  final _attached = <int, String>{};
  ({CaptionMode mode, MediaTrack? track, String route})? _selection;
  bool _resetting = false, _ended = false;
  int _epoch = 0, _fullEpoch = 0, _choice = 0, _next = 0;
  final pending = <Caption>[];
  Uri? _hls;
  MediaTrack? _track;
  ApiProfile? api;
  bool get _idle => _configuring || _state.paused || _state.buffering;
  bool get _continueSelectedTranslation =>
      _track?.text == true &&
      (mode == CaptionMode.text || _translationRequested == true && _selection?.track != null);
  int get _positionMs => ((_state.position - _state.delay) * 1000).round();

  bool shouldPreroll(Film next) {
    final same = !_ended && _movie.isNotEmpty && next.identity == _movie && !conflictingFilmIds(_film, next);
    final preference = same ? _translationRequested : null;
    if (!(preference ?? (desk.profile.showChineseSubtitles && desk.profile.translateCaptions))) return false;
    if (same && _selection != null && _selection?.track?.text != true) return false;
    try {
      vault.load();
    } catch (_) {
      // begin reports the configuration failure without interrupting playback.
      return false;
    }
    if (same && _manualApi == true) return api != null && vault.contains(api!);
    return vault.current?.enabled == true;
  }

  Future<void> begin(
    PlaybackSnapshot state,
    List<Caption> external, {
    required Film film,
    required String route,
    bool changedCut = false,
    EpisodeRef? episode,
    Uri? hls,
  }) async {
    final current = ++_choice;
    final movie = film.identity;
    final newFilm = _movie.isEmpty || movie != _movie || conflictingFilmIds(_film, film);
    final resetTracks = newFilm || changedCut || !sameRendition(_duration, state.duration.round());
    if (_ended || resetTracks) _translationMode = TranslationMode.quick;
    if (newFilm) {
      _translationRequested = null;
      _manualApi = null;
    }
    _ended = false;
    if (resetTracks) {
      _selection = null;
      _imported.clear();
      _offset = 0;
    }
    _movie = movie;
    _film = film;
    _episode = episode;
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
        await _attachPath(sub, sub.url, current);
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
      final requested = _translationRequested ?? choice.mode == CaptionMode.text;
      if (requested && _manualApi == null) api = availableTranslationApi;
      final translate = requested && prior.text && api != null;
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
    final requested = _translationRequested ?? profile.translateCaptions;
    bool autoText(String language, String title) => requested && useApi && automaticText(language, title);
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
      if (translate) api ??= vault.current;
      await select(track, translate: translate, manual: false);
      if (profile.translateCaptions && !useApi && automaticText(caption.language, caption.label)) {
        notice('未启用字幕翻译 API，已保留原字幕。');
      }
      return;
    }
    if (best != null && localRank > 0) {
      final translate = translateTrack(best);
      if (translate) api ??= vault.current;
      await select(best, translate: translate, manual: false);
      if (profile.translateCaptions && !useApi && automaticText(best.language, best.title)) {
        notice('未启用字幕翻译 API，已保留原字幕。');
      }
    } else {
      await select(null, manual: false);
    }
  }

  bool isImported(MediaTrack track) => _imported.containsKey(_attached[track.id] ?? track.externalFilename);

  Future<List<MediaTrack>> _tracks() async {
    final raw = await engine.call('get', 'track-list') as List;
    return raw.map((obj) => MediaTrack(obj)).where((track) => track.type == 'sub').toList();
  }

  Future<void> openCaption(Caption caption, {bool? translate, bool manual = true}) async {
    if (translate == true && availableTranslationApi == null) {
      throw const FormatException('请先选择字幕翻译 API，当前字幕保持原文。');
    }
    final current = ++_choice;
    final track = await _attach(caption, current);
    if (current == _choice && track != null) await select(track, translate: translate, manual: manual);
  }

  Future<MediaTrack?> _attach(Caption caption, int current) async {
    final path = await captionSource(caption, desk.paths, desk.net.fetch, relay: _hls);
    if (current != _choice) return null;
    final track = await _attachPath(caption, path, current);
    if (current != _choice) return null;
    pending.remove(caption);
    return track;
  }

  Future<MediaTrack?> _attachPath(Caption caption, String path, int current) async {
    final previous = (await _tracks()).map((t) => t.id).toSet();
    if (current != _choice) return null;
    await engine.command(['sub-add', path, 'auto', caption.label, caption.language]);
    if (current != _choice) return null;
    final tracks = await _tracks();
    if (current != _choice) return null;
    final external = tracks.where((t) => t.external);
    final track =
        external.where((t) => !previous.contains(t.id)).singleOrNull ??
        external.where((t) => t.externalFilename == path).firstOrNull;
    if (track == null) throw const FormatException('播放器未识别该字幕轨。');
    _attached[track.id] = path;
    return track;
  }

  Future<void> add(String path) async {
    if (!isLocalPath(path) ||
        !{'.srt', '.ass', '.ssa', '.vtt'}.contains(p.extension(path).toLowerCase()) ||
        !await File(path).exists())
      throw const FormatException('请选择本机 SRT、ASS、SSA 或 VTT 文件。');
    final current = ++_choice;
    final caption = Caption(url: path, label: p.basename(path));
    final track = await _attachPath(caption, path, current);
    if (track == null || current != _choice) return;
    _imported[path] = caption;
    await select(track);
  }

  Future<void> changeTranslationMode(TranslationMode selected) async {
    if (selected == _translationMode) return;
    _translationMode = selected;
    status = '';
    if (_continueSelectedTranslation) {
      await select(_track, translate: true, manual: false);
      unawaited(prefetch());
    }
  }

  Future<void> setTranslationEnabled(bool enabled) async {
    if (enabled && availableTranslationApi == null) {
      throw const FormatException('请先选择字幕翻译 API，当前字幕保持原文。');
    }
    _translationRequested = enabled;
    if (enabled) {
      api ??= availableTranslationApi;
      if (_manualApi == false) _manualApi = null;
    }
    final track = _track ?? (_selection == null ? _state.selected('sub') : null);
    if (track != null) await select(track, translate: enabled ? null : false);
  }

  Future<void> select(MediaTrack? track, {bool? translate, bool manual = true}) async {
    if (translate == true && (track == null || !track.text)) {
      throw const FormatException('请选择文字字幕，图片字幕请直接观看。');
    }
    if (manual && track == null && mode == CaptionMode.text) _translationRequested ??= true;
    final requested = translate ?? (manual && translationEnabled && track?.text == true);
    if (requested) api ??= availableTranslationApi;
    final translating = requested && api != null;
    if (requested && !translating) {
      if (translate == true) throw const FormatException('请先选择字幕翻译 API，当前字幕保持原文。');
      notice('未启用字幕翻译 API，已保留原字幕。');
    }
    final current = ++_choice;
    final sameTrack = translating && mode == CaptionMode.text && track!.id == _track?.id;
    await reset(keepPresentation: sameTrack);
    if (current != _choice) return;
    _translated.clear();
    _skipped.clear();
    _terms = {};
    mode = translating ? CaptionMode.text : CaptionMode.original;
    _track = track;
    status = translating
        ? translationMode == TranslationMode.full
              ? '正在读取整轨字幕'
              : '等待可读取的文字字幕'
        : '';
    if (!sameTrack) {
      // mpv can draw the selected track before its first property event reaches
      // us. Keep it hidden for the entire translation session, including gaps.
      await engine.set('sub-visibility', false);
      if (current != _choice) return;
      try {
        await engine.set('sid', track?.id ?? 'no');
      } catch (_) {
        // The requested track may have disappeared since the menu opened.
        if (current == _choice) {
          _track = _state.selected('sub');
          mode = CaptionMode.original;
          status = '';
          await engine.set('sub-visibility', _track != null);
        }
        rethrow;
      }
      if (current != _choice) return;
      if (!translating && track != null) {
        await engine.set('sub-visibility', true);
        if (current != _choice) return;
      }
    }
    if (manual) _selection = (mode: mode, track: track, route: _route);
    if (translating && translationMode == TranslationMode.full) {
      _fullPreview = Completer<void>();
      unawaited(_runFull(_fullEpoch));
    } else if (translating && _translationRequested == true) {
      unawaited(prefetch());
    }
  }

  Future<void> changeApi(ApiProfile? selected, {bool manual = true}) async {
    if (selected != null && selected.key.isEmpty) throw const FormatException('请先填写字幕翻译 API 密钥。');
    api = selected;
    if (manual) _manualApi = selected != null;
    if (manual && selected == null) _translationRequested = false;
    if (_continueSelectedTranslation && selected != null) {
      await select(_track, translate: true, manual: false);
      unawaited(prefetch());
      return;
    }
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
      await reset(cancelFull: false, keepPresentation: true);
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
    if (mode == CaptionMode.text) await reset(cancelFull: false);
    await engine.set('sub-delay', value);
    _offset = value;
  }

  Future<void> playbackEnded() {
    _ended = true;
    if (mode == CaptionMode.text && _translationMode == TranslationMode.full) return reset(cancelFull: false);
    return clear();
  }

  Future<void> clear() async {
    ++_choice;
    pending.clear();
    mode = CaptionMode.original;
    _track = null;
    _attached.clear();
    status = '';
    _translated.clear();
    _skipped.clear();
    await reset();
  }

  Future<void> reset({bool cancelFull = true, bool keepPresentation = false}) async {
    final current = ++_epoch;
    _resetting = true;
    _pendingWindow = null;
    _next = 0;
    if (cancelFull) {
      _fullJob?.cancel();
      _fullJob = null;
      ++_fullEpoch;
      _window = const [];
      _timeline = CaptionTimeline(const []);
      if (_fullPreview case final first? when !first.isCompleted) first.complete();
      _fullPreview = null;
    }
    _client?.close();
    _client = null;
    try {
      if (!keepPresentation) {
        _firstState = true;
        _displayedCues.clear();
        await _show(null);
      }
    } finally {
      if (current == _epoch) {
        _resetting = false;
      }
    }
  }

  void onState(PlaybackSnapshot state) {
    _state = state;
    if (mode == CaptionMode.original || _resetting) return;
    if (state.selected('sub')?.id != _track?.id) {
      if (_display != null) unawaited(_show(null));
      return;
    }
    // Paused seeks deliver a snapshot just before prefetch. Give that read
    // the first chance to fill both lines. A slow reply falls back next tick.
    _paintCurrent(deferOriginal: _firstState && state.paused);
    _firstState = false;
    if (translationMode == TranslationMode.full || _idle) return;
    if (_pendingWindow != null || _clock.elapsedMilliseconds < _next) return;
    unawaited(_translateWindow());
  }

  Future<void> prefetch() async {
    if (mode == CaptionMode.original || _resetting || _configuring) return;
    if (_translationMode == TranslationMode.full) {
      await _fullPreview?.future;
    } else {
      await _translateWindow(prefetch: true);
    }
  }

  void _paintCurrent({bool deferOriginal = false}) {
    final at = _positionMs;
    bool activeAt(TimedCaption cue) => cue.start <= at && at < cue.end;
    final active = _translationMode == TranslationMode.full
        ? _timeline.active(at)
        : _window.where(activeAt).toList();
    if (active.isEmpty) active.addAll(_translated.keys.where(activeAt));
    active.addAll(_displayedCues.keys.where((cue) => activeAt(cue) && !active.contains(cue)));
    _displayedCues.removeWhere((cue, _) => !active.contains(cue));
    String displayed(TimedCaption cue) {
      if (_fullJob?.skipped.contains(cue) ?? _skipped.contains(cue)) return cue.text;
      // Smart replies can replace the original mid-cue, including after a mode switch.
      final shown = _displayedCues[cue];
      if (shown != null && shown.trim() != cue.text.trim()) return shown;
      if (_translationMode != TranslationMode.smart && _displayedCues.containsKey(cue)) return cue.text;
      final translated = _fullJob?.displayText(cue) ?? _translated[cue];
      if (translated != null || _track!.external && !_state.paused) _displayedCues[cue] = translated;
      return translated ?? cue.text;
    }

    final lines = captionLines(active, displayed, originalBelow: true);
    CaptionLines? label;
    if (lines.text.isNotEmpty || !deferOriginal && lines.original.isNotEmpty) {
      label = lines;
    } else if (!deferOriginal && active.isEmpty && _state.subtitle.isNotEmpty) {
      // A slow request can outlive the last readable embedded cue. Use mpv's
      // current text for display only, never as input to the translation API.
      final start = _state.subtitleStartMs, end = _state.subtitleEndMs;
      final text = _state.subtitle.trim();
      if (text.isNotEmpty && start <= at && (end == 0 || at < end)) {
        label = (text: '', original: _reflowCaption(text));
      }
    }
    if (label != _display) unawaited(_show(label));
  }

  static const _baseline = 662;
  int _x = 640, _y = _baseline, _position = 100;
  void viewport(double width, double height, double bottom, double right) {
    final position = (100 - bottom * 100 / height).floor().clamp(0, 100);
    final x = (640 * (1 - right / width)).round();
    final y = math.min(_baseline, (720 * (1 - bottom / height)).floor() - 10);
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
    if (_display != null) unawaited(_show(_display, reposition: true));
  }

  Future<void> _show(CaptionLines? label, {bool reposition = false}) async {
    if (_display == label && !reposition) return;
    _display = label;
    String safe(String text) =>
        String.fromCharCodes(text.runes.take(4096))
            .replaceAll('\\', '＼')
            .replaceAll('{', '｛')
            .replaceAll('}', '｝')
            .replaceAll(RegExp(r'[\x00-\x09\x0b-\x1f]'), ' ')
            .replaceAll('\n', r'\N');
    final font = Platform.isMacOS ? 'PingFang SC' : 'Microsoft YaHei';
    final originalFont = Platform.isMacOS ? 'Helvetica Neue' : 'Segoe UI';
    final line = StringBuffer();
    if (label != null) {
      line.write(
        '{\\an2\\pos($_x,$_y)\\q0'
        r'\blur0.5\3c&H101010&\4a&H60&}',
      );
      if (label.text.isNotEmpty) {
        line.write(
          '{\\fn$font'
          r'\fs32\b600\bord1.6\shad1\1c&HF4FAFF&}'
          '${safe(label.text)}\\N',
        );
      }
      line.write(
        '{\\fn$originalFont'
        r'\fs22\b400\bord1.2\shad0.8\1c&HEDE7E0&}'
        '${safe(label.original)}',
      );
    }
    await engine.command([
      'osd-overlay',
      '73',
      line.isEmpty ? 'none' : 'ass-events',
      line.toString(),
      '1280',
      '720',
      '10',
    ]);
  }

  Future<void> _translateWindow({bool prefetch = false}) {
    final epoch = _epoch;
    return _pendingWindow ??= _work(epoch, prefetch: prefetch).whenComplete(() {
      if (_epoch == epoch) _pendingWindow = null;
    });
  }

  Future<void> _work(int epoch, {required bool prefetch}) async {
    _next = _clock.elapsedMilliseconds + 510;
    try {
      await _text(epoch, prefetch: prefetch);
    } catch (e) {
      if (_epoch == epoch) await _restoreOriginal(e);
    }
  }

  Future<void> _restoreOriginal(Object error) async {
    final epoch = _fullEpoch;
    mode = CaptionMode.original;
    _client?.close();
    _client = null;
    _translated.clear();
    _fullJob?.cancel();
    _fullJob = null;
    if (_selection?.mode == CaptionMode.text) {
      _selection = (mode: CaptionMode.original, track: _selection?.track, route: _route);
    }
    status = '字幕翻译失败，已恢复原文：${captionTranslationFailure(error)}';
    notice(status);
    await _show(null);
    if (_fullEpoch == epoch) await engine.set('sub-visibility', true);
  }

  Future<void> _runFull(int epoch) async {
    final first = _fullPreview!;
    try {
      final source = _attached[_track!.id];
      if (source == null) {
        throw const FormatException('当前字幕轨无法读取整轨，请切换到智能翻译或导入字幕文件。');
      }
      final String text;
      if (source.startsWith('memory://')) {
        text = source.substring('memory://'.length);
      } else {
        if (!isLocalPath(source) ||
            !{'.srt', '.ass', '.ssa', '.vtt'}.contains(p.extension(source).toLowerCase())) {
          throw const FormatException('精译整片需要 $captionFormats 字幕文件。');
        }
        final bytes = await File(source)
            .openRead(0, maxCaptionBytes + 1)
            .fold(BytesBuilder(copy: false), (body, block) => body..add(block));
        if (_fullEpoch != epoch) return;
        if (bytes.length > maxCaptionBytes) throw const FormatException('字幕文件超过 2 MiB。');
        try {
          text = utf8.decode(bytes.takeBytes());
        } on FormatException {
          throw const FormatException('字幕文件需要 UTF-8 编码。');
        }
      }
      final timeline = _timeline = CaptionTimeline(parseCaptions(text));
      final identity = await captionIdentity(_film, _episode, desk.torrents);
      if (_fullEpoch != epoch) return;
      final job = _fullJob = FullCaptionJob(
        film: identity.film,
        episode: identity.episode,
        paths: desk.paths,
        api: api!,
        service: _service,
        cues: timeline.cues,
        positionMs: () => _positionMs,
        onChanged: () {
          if (_fullEpoch != epoch) return;
          status = _fullJob!.status;
          if (!first.isCompleted) {
            final cue = timeline.remaining(_positionMs).firstOrNull;
            if (cue == null || _fullJob!.displayText(cue) != null) first.complete();
          }
          if (!_ended && !_resetting && _state.selected('sub')?.id == _track?.id) _paintCurrent();
          onChanged?.call();
          if (output != null) notice('精译整片已完成，可在字幕选项复制 SRT 路径。');
        },
      );
      await job.run();
    } catch (e) {
      if (_fullEpoch == epoch) await _restoreOriginal(e);
    } finally {
      if (!first.isCompleted) first.complete();
    }
  }

  Future<void> _text(int epoch, {required bool prefetch}) async {
    bool current() =>
        epoch == _epoch && mode == CaptionMode.text && (prefetch || _state.selected('sub')?.id == _track?.id);
    bool canStart() => current() && (prefetch || !_idle);
    final at = _state.position - _state.delay;
    final smart = translationMode == TranslationMode.smart;
    final raw = await engine.call(smart ? 'contextCues' : 'cues', at) as List;
    if (!canStart()) return;
    final lines = raw
        .map<TimedCaption>(
          (item) => (
            start: ((item['start'] as double) * 1000).round(),
            end: ((item['end'] as double) * 1000).round(),
            text: item['text'] as String,
          ),
        )
        .toList();
    _window = lines;
    // During paused preroll let the first reply paint both lines together.
    if (!_state.paused && _state.selected('sub')?.id == _track?.id) _paintCurrent();
    final batch = smart
        ? smartCaptionBatch(lines, _positionMs, _translated, skipped: _skipped)
        : captionBatch(lines, (at * 1000).round(), {..._translated.keys, ..._skipped});
    if (batch.isEmpty) return;
    final selected = api;
    if (selected == null || _manualApi != true && !selected.enabled) {
      throw const FormatException('字幕翻译 API 未启用。');
    }
    final identity = smart ? await captionIdentity(_film, _episode, desk.torrents) : null;
    if (!canStart()) return;
    final service = _client ??= _service(selected);
    final List<String> translated;
    try {
      translated = await pretranslateCaptions(
        service,
        identity: identity,
        targets: batch,
        translated: _translated,
        nearby: lines,
        terms: _terms,
        current: current,
      );
    } on CaptionReplyFormatException catch (error) {
      if (!current()) return;
      _skipped.addAll(batch);
      status = skippedCaptionStatus(error, batch.length);
      if (_state.selected('sub')?.id == _track?.id) _paintCurrent();
      onChanged?.call();
      return;
    }
    if (epoch != _epoch) return;
    if (smart) {
      _next = 0;
    } else {
      service.close();
      _client = null;
    }
    if (!prefetch && _state.selected('sub')?.id != _track?.id) return;
    for (final (i, cue) in batch.indexed) {
      _translated[cue] = translated[i];
    }
    status = '已预译 ${_translated.length} 条文字字幕';
    if (_state.selected('sub')?.id == _track?.id) _paintCurrent();
  }

  Future<void> dispose() async {
    await clear();
  }
}
