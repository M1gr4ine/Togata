part of 'translation.dart';

MediaTrack _metadata(Caption caption) =>
    MediaTrack({'type': 'sub', 'id': 0, 'lang': caption.language, 'title': caption.label});

bool _automatic(Caption caption) => automaticText(caption.language, caption.label);

String _externalLanguage(String label, List<MobileCue> cues) {
  final name = p.basenameWithoutExtension(label);
  if (captionRank(_metadata(Caption(label: name))) >= 300) return '';
  // An explicit language suffix, unlike an arbitrary word in a filename,
  // identifies the track. Preserve conservative English detection for the
  // untagged external files supported by earlier mobile versions.
  final suffix = name.split(RegExp(r'[. \[\]()]')).where((word) => word.isNotEmpty).lastOrNull;
  if (suffix != null && automaticText(suffix, name)) return suffix;
  return _englishExternal(label, cues) ? 'en' : '';
}

bool _englishExternal(String label, List<MobileCue> cues) {
  if (captionRank(_metadata(Caption(label: label))) >= 300 ||
      RegExp(r'歌词|歌詞|歌曲|lyrics?|songs?|forced|commentary', caseSensitive: false).hasMatch(label)) {
    return false;
  }
  if (RegExp(r'(^|[^a-z])(en|eng|english)([^a-z]|$)|英文|英语', caseSensitive: false).hasMatch(label)) {
    return true;
  }
  if (RegExp(
    r'(^|[^a-z])(ja|jpn|ko|kor|fr|fra|de|deu|es|spa|ru|rus)([^a-z]|$)|日文|日语|韩文|韩语|法语|德语|俄语',
    caseSensitive: false,
  ).hasMatch(label)) {
    return false;
  }
  final sample = cues.take(80).map((cue) => cue.text).join(' ').toLowerCase();
  if (RegExp(r'[\u3400-\u9fff\u3040-\u30ff\uac00-\ud7af]').hasMatch(sample)) return false;
  final words = RegExp(r"\b[a-z]+(?:'[a-z]+)?\b").allMatches(sample).map((m) => m.group(0)!).toList();
  if (words.length < 10) return false;
  const common = {
    'the',
    'and',
    'you',
    'your',
    'that',
    'this',
    'have',
    'are',
    'was',
    'what',
    'with',
    'for',
    'not',
    'but',
    'from',
    'they',
    'will',
    'can',
    'about',
    'would',
    'just',
    'there',
    'when',
    'how',
    'where',
    'why',
    'i',
    'we',
    'he',
    'she',
    'it',
    'to',
    'of',
    'is',
    'in',
    'a',
  };
  return words.where(common.contains).length >= 3 && words.where(common.contains).toSet().length >= 2;
}

class MobileCaptions extends ChangeNotifier {
  MobileCaptions(
    this.library,
    this.film, {
    MobileTranslationStore? store,
    CaptionService Function(ApiProfile)? service,
  }) : _store = store ?? MobileTranslationStore(library.paths),
       _service = service ?? CaptionService.new;

  final MobileLibrary library;
  final Film film;
  final MobileTranslationStore _store;
  final CaptionService Function(ApiProfile) _service;
  final List<Caption> _tracks = [];
  final Map<Caption, List<MobileCue>> _external = {};
  final Map<MobileCue, String> _translated = {};
  List<MobileCue> _cues = [];
  List<int> _prefixEnd = [];
  Caption? selectedTrack;
  List<Caption> get tracks => List.unmodifiable(_tracks);
  bool translating = false;
  String text = '', status = '';

  // A native snapshot already combines simultaneous dialogue. Keep recent
  // snapshots for positive offsets, with the original cue as the cache key.
  final Map<MobileCue, int> _embeddedEnds = {};
  MobileCue? _latest;
  String _untimed = '';
  bool _embedded = false;
  int _position = 0, _epoch = 0, _delay = 0;
  bool _disposed = false;
  ApiProfile? _api, _override;
  CaptionService? _active;
  List<MobileCue> _pending = const [];

  int get _at => _position - _delay;
  int get delayMs => _delay;
  set delayMs(int value) {
    final next = value.clamp(-600000, 600000);
    if (_disposed || _delay == next) return;
    final previous = _at;
    _delay = next;
    _refresh(previous);
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  bool _current(int epoch) => !_disposed && epoch == _epoch;

  void _cancel() {
    _active?.close();
    _active = null;
    _pending = const [];
  }

  int _reset({Caption? track, bool embedded = false}) {
    final epoch = ++_epoch;
    _cancel();
    _embedded = embedded;
    selectedTrack = track;
    _latest = null;
    _untimed = '';
    _embeddedEnds.clear();
    _cues = [];
    _prefixEnd = [];
    _translated.clear();
    _api = null;
    translating = false;
    text = status = '';
    _notify();
    return epoch;
  }

  // Never silently substitute another service if this film's chosen profile
  // has been deleted or edited, or the default was disabled.
  ApiProfile? get _configured {
    final override = _override;
    if (override == null) return _store.current?.enabled == true ? _store.current : null;
    return _store.profiles
        .where(
          (entry) =>
              entry.id == override.id &&
              entry.address == override.address &&
              entry.model == override.model &&
              entry.key == override.key &&
              entry.enabled == override.enabled,
        )
        .firstOrNull;
  }

  Future<bool> _loadStore() async {
    try {
      await _store.load();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> initialize() async {
    await initializeWithEmbedded(const []);
  }

  /// Call once the native track list is ready, before translating bundled
  /// captions. Returns the native sid to activate, or null for file/off.
  Future<String?> initializeWithEmbedded(Iterable<Map> textTracks) async {
    if (_disposed) return null;
    _tracks
      ..clear()
      ..addAll(film.subtitles)
      ..addAll(_external.keys);
    final epoch = _reset();
    if (!library.profile.showChineseSubtitles) return null;
    final loaded = await _loadStore();
    if (!_current(epoch)) return null;
    final api = loaded && library.profile.translateCaptions ? _configured : null;

    var best = 0;
    var translate = false;
    Caption? file;
    String? sid;
    void consider(MediaTrack track, {Caption? caption, String? id}) {
      if (!track.text) return;
      final rank = captionRank(track);
      final foreign = !track.forced && automaticText(track.language, track.title);
      final score = foreign && api != null
          ? 225
          : foreign && rank < 150
          ? 150
          : rank;
      if (score <= best) return;
      best = score;
      translate = foreign && api != null;
      file = caption;
      sid = id;
    }

    for (final track in textTracks) {
      final id = track['id']?.toString();
      if (id == null || id.isEmpty || track['text'] == false || track['image'] == true) continue;
      consider(
        MediaTrack({
          'type': 'sub',
          'id': int.tryParse(id) ?? 0,
          'lang': (track['lang'] ?? track['language'] ?? '').toString(),
          'title': (track['title'] ?? track['label'] ?? '').toString().replaceFirst(RegExp(r'\s+#\d+$'), ''),
          'codec': (track['codec'] ?? '').toString(),
          'forced': track['forced'] == true,
          'hearing-impaired': track['cc'] == true || track['hearing-impaired'] == true,
        }),
        id: id,
      );
    }
    final nativeSid = sid, nativeTranslate = translate;
    for (final caption in _tracks) {
      consider(_metadata(caption), caption: caption);
    }
    final chosen = file ?? (sid == null ? _tracks.firstOrNull : null);
    selectedTrack = chosen;
    _embedded = sid != null;
    if (chosen != null && !await _loadFile(chosen, epoch)) {
      if (!_current(epoch) || nativeSid == null) return null;
      selectedTrack = null;
      _embedded = true;
      sid = nativeSid;
      translate = nativeTranslate;
      status = '随片字幕加载失败，已切换到内封字幕';
    }
    if (!_current(epoch)) return null;
    if (!loaded) status = '读取翻译配置失败，显示原文';
    _start(translate ? api : null);
    return sid;
  }

  Future<List<MobileCue>> _read(Caption track) async {
    final imported = _external[track];
    if (imported != null) return imported;
    String path;
    if (webUri(track.url) != null) {
      path = await captionSource(track, library.paths, library.net.fetch);
    } else {
      final root = Directory(library.paths.content).resolveSymbolicLinksSync();
      final raw = p.isAbsolute(track.url) ? p.normalize(track.url) : library.paths.asset(track.url);
      path = await File(raw).resolveSymbolicLinks();
      if (!p.isWithin(root, path)) throw const FormatException('字幕不在随附片库中。');
      if (!_subtitleTypes.contains(p.extension(path).toLowerCase())) {
        throw const FormatException('只支持 $_formats 字幕。');
      }
    }
    final file = File(path);
    if (await file.length() > _maxBytes) throw const FormatException('字幕文件过大。');
    return parseMobileCaptions(utf8.decode(await file.readAsBytes()));
  }

  Future<bool> _loadFile(Caption track, int epoch) async {
    try {
      if (!_tracks.contains(track)) throw const FormatException('字幕轨不存在。');
      final cues = await _read(track);
      if (!_current(epoch)) return false;
      _cues = cues;
      var latest = 0;
      _prefixEnd = [for (final cue in cues) latest = cue.end > latest ? cue.end : latest];
      return true;
    } catch (_) {
      if (_current(epoch)) {
        status = '字幕加载失败，请选择其他 $_formats 字幕';
        _notify();
      }
      return false;
    }
  }

  void _start(ApiProfile? api) {
    _api = api;
    translating = api != null;
    if (translating) status = _embedded ? '等待内封文字字幕' : '正在准备预译';
    _refresh(_at);
    _notify();
  }

  Future<void> _startTranslation(int epoch, {bool automatic = false}) async {
    final loaded = await _loadStore();
    if (!_current(epoch)) return;
    final api = loaded ? _configured : null;
    if (api == null && !automatic) status = '未配置或未启用翻译 API，显示原文';
    if (!loaded) status = '读取翻译配置失败，显示原文';
    _start(api);
  }

  Future<void> select(Caption? track, {bool translate = false}) async {
    if (_disposed) return;
    final epoch = _reset(track: track);
    if (track == null || !await _loadFile(track, epoch) || !_current(epoch)) return;
    if (translate) {
      await _startTranslation(epoch);
    } else {
      _start(null);
    }
  }

  /// A new native selection always starts a fresh timeline, even if the
  /// previous track had identical timestamps. Use prepare() for the same sid.
  Future<void> selectEmbedded({required bool translate}) async {
    if (_disposed) return;
    final epoch = _reset(embedded: true);
    if (translate) await _startTranslation(epoch);
  }

  Future<void> addExternal(String label, String source, {String language = ''}) async {
    if (_disposed) return;
    final cues = parseMobileCaptions(source);
    final inferred = language.isEmpty ? _externalLanguage(label, cues) : language;
    final track = Caption(label: label, language: inferred, url: 'memory:${_external.length}');
    _external[track] = cues;
    _tracks.add(track);
    final epoch = _reset(track: track);
    if (!await _loadFile(track, epoch) || !_current(epoch)) return;
    if (library.profile.translateCaptions && _automatic(track)) {
      await _startTranslation(epoch, automatic: true);
    } else {
      _start(null);
    }
  }

  void update(int positionMs) {
    if (_disposed) return;
    final previous = _at;
    _position = positionMs < 0 ? 0 : positionMs;
    if (_embedded && (_at - previous).abs() > 3000) {
      // A backward seek can put the discarded line inside the new lookahead
      // window. Wait for fresh native cues instead of resending old dialogue.
      _untimed = '';
      _embeddedEnds.removeWhere((cue, end) => cue != _latest || cue.start > _at || end <= _at);
      if (_embeddedEnds.isEmpty) _latest = null;
    }
    _refresh(previous);
  }

  /// Native times are in media milliseconds, before applying delayMs.
  /// Repeated polls, including an unchanged empty line, must be idempotent.
  void updateEmbedded(String text, int startMs, int endMs) {
    if (_disposed || !_embedded) return;
    final value = text.trim();
    final valid = value.isNotEmpty && !value.contains('\x00') && value.length <= 4096;
    final timed = valid && startMs >= 0 && endMs > startMs;
    final next = timed ? (start: startMs, end: endMs, text: value) : null;
    final untimed = valid && !timed ? value : '';
    if (next == _latest && untimed == _untimed) return;
    final previous = _latest;
    if (previous != null &&
        previous.start <= _position &&
        previous.end > _position &&
        (next == null || next.start <= _position)) {
      // An early clear or replacement supersedes mpv's estimated end time.
      // Retain its earlier interval for a delayed display.
      _embeddedEnds[previous] = _position;
    }
    _latest = next;
    _untimed = untimed;
    if (next != null) {
      _embeddedEnds.remove(next);
      _embeddedEnds[next] = next.end;
      if (_embeddedEnds.length > 1024) {
        final oldest = _embeddedEnds.keys.first;
        _embeddedEnds.remove(oldest);
        _translated.remove(oldest);
      }
    }
    _refresh(_at);
  }

  int _firstPotential() {
    var low = 0, high = _prefixEnd.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (_prefixEnd[middle] <= _at) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  Iterable<MobileCue> _window(int ahead) sync* {
    if (_embedded) {
      for (final entry in _embeddedEnds.entries) {
        if (entry.value > _at && entry.value > entry.key.start && entry.key.start <= _at + ahead) {
          yield entry.key;
        }
      }
    } else {
      for (var i = _firstPotential(); i < _cues.length && _cues[i].start <= _at + ahead; i++) {
        final cue = _cues[i];
        if (cue.end > _at) yield cue;
      }
    }
  }

  void _paint() {
    String line(MobileCue cue) => translating && cue.text.length <= 640 ? _translated[cue] ?? '' : cue.text;
    final active = _window(0);
    final String next;
    if (_embedded) {
      final cue = active.lastOrNull;
      // Unknown native timestamps are display-only. Do not bill on every poll.
      next = cue == null ? _untimed : line(cue);
    } else {
      next = active.map(line).where((s) => s.isNotEmpty).join('\n');
    }
    if (next != text) {
      text = next;
      _notify();
    }
  }

  void _refresh(int previous) {
    if (_active != null) {
      final seek = (_at - previous).abs() > 3000;
      final expired =
          _embedded && !_pending.any((cue) => (_embeddedEnds[cue] ?? 0) > _at && cue.start <= _at + 20000);
      if (seek && !_embedded || expired) _cancel();
    }
    _paint();
    if (translating && _active == null) unawaited(_work());
  }

  /// Restore the original immediately without losing the current native cue.
  void stopTranslation() {
    if (_disposed) return;
    _epoch++;
    _cancel();
    _translated.clear();
    status = '';
    _start(null);
  }

  Future<void> prepare() async {
    if (_disposed) return;
    if (!_embedded && selectedTrack == null) {
      status = '请先选择字幕';
      _notify();
      return;
    }
    if (translating) {
      await _work();
      return;
    }
    if (!_embedded && _cues.isEmpty) {
      await select(selectedTrack, translate: true);
      return;
    }
    await _startTranslation(++_epoch);
  }

  Future<void> _work() async {
    final api = _api;
    if (_active != null || _disposed || !translating || api == null) return;
    final seen = <MobileCue>{};
    final batch = _window(20000)
        .where((cue) => cue.text.length <= 640 && !_translated.containsKey(cue) && seen.add(cue))
        .take(8)
        .toList();
    if (batch.isEmpty) return;
    final epoch = _epoch;
    CaptionService? client;
    try {
      client = _active = _service(api);
      _pending = batch;
      final translated = await client.translate(batch.map((cue) => cue.text).toList());
      if (!_current(epoch) || client != _active) return;
      if (translated.length != batch.length ||
          translated.any(
            (s) =>
                s.trim().isEmpty ||
                s.contains('\x00') ||
                s.length > 1280 ||
                s == api.key ||
                api.key.length >= 8 && s.contains(api.key),
          )) {
        throw const FormatException('翻译结果无效。');
      }
      for (var i = 0; i < batch.length; i++) {
        _translated[batch[i]] = translated[i];
        if (_embedded && _translated.length > 1024) _translated.remove(_translated.keys.first);
      }
      status = '已预译 ${_translated.length} 条字幕';
      _paint();
      _notify();
    } catch (_) {
      if (!_current(epoch) || client != _active) return;
      translating = false;
      _api = null;
      _translated.clear();
      status = '字幕预译失败，已显示原文，可手动重试预译';
      _paint();
      _notify();
    } finally {
      if (_current(epoch) && client == _active) {
        _cancel();
        if (translating) unawaited(_work());
      }
    }
  }

  Future<void> chooseApi(BuildContext context) async {
    if (_disposed) return;
    final epoch = _epoch;
    final loaded = await _loadStore();
    if (!_current(epoch) || !context.mounted) return;
    if (!loaded) {
      status = '读取翻译配置失败，已保留当前选择';
      _notify();
      return;
    }
    final options = _store.profiles.where((item) => item.key.isNotEmpty).toList();
    final current = _store.current;
    final selected = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => SafeArea(
        top: false,
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('本片字幕翻译 API'), subtitle: Text('只对本片生效。翻译会发送字幕片段，服务商可能计费。')),
            ListTile(
              title: const Text('跟随默认配置'),
              subtitle: Text(current != null && current.enabled ? current.name : '默认配置未启用，显示原文'),
              selected: _override == null,
              onTap: () => Navigator.pop(context, ''),
            ),
            for (final option in options)
              ListTile(
                title: Text(option.name),
                subtitle: Text('${option.vendor} · ${option.model}'),
                selected: _override?.id == option.id,
                onTap: () => Navigator.pop(context, option.id),
              ),
            if (options.isEmpty) const ListTile(title: Text('请先在「我的」中添加带密钥的字幕翻译 API。')),
          ],
        ),
      ),
    );
    if (!_current(epoch) || selected == null) return;
    _override = options.where((entry) => entry.id == selected).firstOrNull;
    final next = _configured;
    final old = _api;
    final restart =
        translating &&
        (old?.id != next?.id ||
            old?.address != next?.address ||
            old?.model != next?.model ||
            old?.key != next?.key);
    if (restart && next == null) {
      stopTranslation();
    } else if (restart) {
      _epoch++;
      _cancel();
      _translated.clear();
    }
    status = next == null ? '默认配置未启用，显示原文' : '本片字幕翻译使用 ${next.name}';
    if (restart && next != null) {
      _start(next);
    } else {
      _notify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _epoch++;
    _cancel();
    super.dispose();
  }
}
