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
    this.episodeRef,
    this.notice,
    MobileTranslationStore? store,
    CaptionService Function(ApiProfile)? service,
  }) : _store = store ?? MobileTranslationStore(library.paths),
       _service = service ?? CaptionService.new;

  final MobileLibrary library;
  final Film film;
  final EpisodeRef? Function()? episodeRef;
  final void Function(String)? notice;
  final MobileTranslationStore _store;
  final CaptionService Function(ApiProfile) _service;
  final List<Caption> _tracks = [];
  final Map<Caption, List<MobileCue>> _external = {};
  final Map<MobileCue, String> _translated = {};
  final _skipped = <MobileCue>{};
  final Map<MobileCue, String> _displayed = {};
  Map<String, String> _terms = {};
  CaptionTimeline _timeline = CaptionTimeline(const []);
  Caption? selectedTrack;
  List<Caption> get tracks => List.unmodifiable(_tracks);
  TranslationMode _mode = TranslationMode.quick;
  TranslationMode get mode => _mode;
  String get apiName => (_api ?? _override)?.name ?? '';
  bool? _translationChoice;
  bool _automaticTranslation = false;
  bool get canPreload =>
      library.profile.showChineseSubtitles &&
      library.profile.translateCaptions &&
      File(_store._file).existsSync();
  bool get translationEnabled =>
      _translationChoice ?? (library.profile.translateCaptions && _automaticTranslation);
  bool translating = false;
  CaptionLines _display = (text: '', original: '');
  String get text => _display.text;
  String get original => _display.original;
  String status = '';
  File? get output => _full?.output;
  bool get refining =>
      translating && mode == TranslationMode.full && output == null && _full?.incomplete != true;

  // A native snapshot already combines simultaneous dialogue. Keep recent
  // snapshots for positive offsets, with the original cue as the cache key.
  final Map<MobileCue, int> _embeddedEnds = {};
  List<MobileCue> _embeddedAhead = const [];
  MobileCue? _latest;
  String _untimed = '';
  bool _embedded = false, _image = false;
  bool _paused = false;
  int _position = 0, _epoch = 0, _requestRevision = 0, _delay = 0;
  bool _disposed = false;
  ApiProfile? _api, _override;
  CaptionService? _client;
  FullCaptionJob? _full;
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
    _requestRevision++;
    _client?.close();
    _client = null;
    _full?.cancel();
    _full = null;
    _pending = const [];
  }

  int _reset({Caption? track, bool embedded = false, bool image = false}) {
    final epoch = ++_epoch;
    _cancel();
    _embedded = embedded;
    _image = image;
    selectedTrack = track;
    _latest = null;
    _untimed = '';
    _embeddedEnds.clear();
    _embeddedAhead = const [];
    _timeline = CaptionTimeline(const []);
    _translated.clear();
    _displayed.clear();
    _api = null;
    translating = false;
    _display = (text: '', original: '');
    status = '';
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

  /// Returns the native sid to activate, or null for file subtitles or off.
  Future<String?> initializeWithEmbedded(Iterable<Map> textTracks) async {
    if (_disposed) return null;
    _tracks
      ..clear()
      ..addAll(film.subtitles)
      ..addAll(_external.keys);
    final epoch = _reset();
    if (!library.profile.showChineseSubtitles) return null;
    final request = _requestRevision;
    final loaded = !(_translationChoice ?? library.profile.translateCaptions) || await _loadStore();
    if (!_current(epoch)) return null;
    final api = loaded && (_translationChoice ?? library.profile.translateCaptions) ? _configured : null;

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
      translate = foreign;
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
      status = '片源提供的字幕加载失败，已切换到视频自带字幕';
    }
    if (!_current(epoch)) return null;
    _automaticTranslation = translate;
    if (_requestRevision == request) {
      _applyConfigured(loaded);
    } else {
      _paint();
      await resumeTranslation();
    }
    return sid;
  }

  Future<List<MobileCue>> _read(Caption track) async {
    final imported = _external[track];
    if (imported != null) return imported;
    final path = await captionSource(track, library.paths, library.net.fetch);
    final file = File(path);
    if (await file.length() > maxCaptionBytes) throw const FormatException('字幕文件过大。');
    return parseMobileCaptions(utf8.decode(await file.readAsBytes()));
  }

  Future<bool> _loadFile(Caption track, int epoch) async {
    try {
      if (!_tracks.contains(track)) throw const FormatException('字幕轨不存在。');
      final cues = await _read(track);
      if (!_current(epoch)) return false;
      _timeline = CaptionTimeline(cues);
      return true;
    } catch (_) {
      if (_current(epoch)) {
        status = '字幕加载失败，请选择其他 $captionFormats 字幕';
        _notify();
      }
      return false;
    }
  }

  void _start(ApiProfile? api) {
    _api = api;
    _terms = {};
    _skipped.clear();
    final needsWholeTrack = mode == TranslationMode.full && _embedded;
    translating = api != null && !needsWholeTrack;
    if (needsWholeTrack && api != null) {
      status = '视频自带字幕只能分段读取，请切换智能翻译或导入完整字幕。';
    } else if (api != null) {
      status = mode == TranslationMode.full
          ? '正在准备精译'
          : _embedded
          ? '等待视频中的文字字幕'
          : '正在准备预译';
      if (mode == TranslationMode.full) unawaited(_refine(api));
    }
    _refresh(_at);
    _notify();
  }

  void setMode(TranslationMode next) {
    if (_disposed || mode == next) return;
    _mode = next;
    final api = _api;
    if (api == null) {
      _notify();
      return;
    }
    _cancel();
    _translated.clear();
    _start(api);
  }

  Future<void> _refine(ApiProfile api) async {
    final request = _requestRevision;
    try {
      final identity = await captionIdentity(film, episodeRef?.call(), library.torrents);
      if (request != _requestRevision) return;
      late final FullCaptionJob job;
      job = _full = FullCaptionJob(
        film: identity.film,
        episode: identity.episode,
        paths: library.paths,
        api: api,
        service: _service,
        cues: _timeline.cues,
        positionMs: () => _at,
        onChanged: () {
          if (request != _requestRevision) return;
          status = job.status;
          if (job.output != null) notice?.call(status);
          _paint();
          _notify();
        },
      );
      await job.run();
    } catch (error) {
      if (request != _requestRevision) return;
      _cancel();
      _failTranslation(error);
    }
  }

  void _applyConfigured(bool loaded) {
    if (!translationEnabled || !_hasTextTrack) {
      _start(null);
      return;
    }
    final api = loaded ? _configured : null;
    if (!loaded) {
      status = '读取翻译配置失败，显示原文';
    } else if (api == null) {
      status = '未配置或未启用翻译 API，显示原文';
    }
    _start(api);
  }

  bool get _hasTextTrack => _embedded && !_image || _timeline.cues.isNotEmpty;

  Future<void> resumeTranslation() async {
    if (_disposed || !translationEnabled || !_hasTextTrack || _api != null) return;
    final request = ++_requestRevision;
    final loaded = await _loadStore();
    if (request == _requestRevision) _applyConfigured(loaded);
  }

  Future<void> setTranslationEnabled(bool enabled) async {
    if (_disposed) return;
    _translationChoice = enabled;
    if (!enabled) {
      _displayed.clear();
      _stopTranslation();
      return;
    }
    if (!_hasTextTrack) {
      status = _image ? '图片字幕不支持文字翻译。' : '选择文字字幕后自动翻译。';
    }
    _notify();
    await resumeTranslation();
  }

  Future<void> select(Caption? track, {bool translate = false}) async {
    if (_disposed) return;
    if (translate) _translationChoice = true;
    final epoch = _reset(track: track);
    if (track == null || !await _loadFile(track, epoch) || !_current(epoch)) return;
    _start(null);
    await resumeTranslation();
  }

  Future<void> selectEmbedded({required bool translate, bool image = false}) async {
    if (_disposed) return;
    if (translate) _translationChoice = true;
    _reset(embedded: true, image: image);
    await resumeTranslation();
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
    _automaticTranslation = _automatic(track);
    _start(null);
    await resumeTranslation();
  }

  void update(int positionMs, {bool seeking = false, bool paused = false}) {
    if (_disposed) return;
    final previous = _at;
    _position = positionMs < 0 ? 0 : positionMs;
    _paused = paused;
    final seek =
        seeking || (_embedded && _untimed.isEmpty ? previous - _at > 3000 : (_at - previous).abs() > 3000);
    if (seek) _displayed.clear();
    if (_embedded && seek) {
      // A backward seek can put the discarded line inside the new lookahead
      // window. Wait for fresh native cues instead of resending old dialogue.
      _untimed = '';
      _embeddedEnds.clear();
      _embeddedAhead = const [];
      _latest = null;
    }
    _refresh(previous, seeking: seek);
  }

  /// Native times are in media milliseconds, before applying delayMs.
  /// Repeated polls, including an unchanged empty line, must be idempotent.
  void updateEmbedded(String text, int startMs, int endMs) {
    if (_disposed || !_embedded || _image) return;
    final value = text.trim();
    final valid = value.isNotEmpty && !value.contains('\x00') && value.length <= 4096;
    final timed = valid && startMs >= 0 && endMs > startMs;
    final next = timed ? (start: startMs, end: endMs, text: value) : null;
    final untimed = valid && !timed ? value : '';
    if (next == _latest && untimed == _untimed) return;
    final previous = _latest;
    if (previous != null &&
        previous.start <= _at &&
        previous.end > _at &&
        (next == null || next.start <= _at)) {
      // An early clear or replacement supersedes mpv's estimated end time.
      // Retain its earlier interval for a delayed display.
      _embeddedEnds[previous] = _at;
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
        _skipped.remove(oldest);
      }
    }
    _refresh(_at);
  }

  /// Lookahead is available for translation only. Native snapshots control visibility.
  void prefetchEmbedded(List<MobileCue> cues) {
    if (_disposed || !_embedded || _image) return;
    _embeddedAhead = [
      for (final cue in cues)
        if (cue != _latest || _embeddedAhead.contains(cue)) cue,
    ];
    unawaited(_work());
  }

  Iterable<MobileCue> _window(int ahead, {bool prefetch = false}) sync* {
    if (_embedded) {
      for (final entry in _embeddedEnds.entries) {
        if (entry.value > _at && entry.value > entry.key.start && entry.key.start <= _at + ahead) {
          yield entry.key;
        }
      }
      if (prefetch) {
        yield* _embeddedAhead.where((cue) => cue.end > _at && cue.start <= _at + ahead);
      }
    } else {
      yield* _timeline.remaining(_at, ahead: ahead);
    }
  }

  String? _translation(MobileCue cue) => _full?.displayText(cue) ?? _translated[cue];
  bool _isSkipped(MobileCue cue) => _full?.skipped.contains(cue) ?? _skipped.contains(cue);

  void _paint() {
    final active = _embedded ? _window(0).toList() : _timeline.active(_at);
    _displayed.removeWhere((cue, _) => !active.contains(cue));
    String line(MobileCue cue) {
      if (_isSkipped(cue)) return cue.text;
      final translated = _translation(cue) ?? cue.text;
      if (_paused || mode == TranslationMode.smart && _displayed[cue] == cue.text) {
        return _displayed[cue] = translated;
      }
      // Without native lookahead the current cue is the first chance to translate it.
      if (_embedded && !_displayed.containsKey(cue) && !_embeddedAhead.contains(cue)) return translated;
      return _displayed.putIfAbsent(cue, () => translated);
    }

    final CaptionLines next;
    if (_embedded) {
      final cue = active.lastOrNull;
      // Unknown native timestamps are display-only. Do not bill on every poll.
      next = cue == null
          ? (text: _untimed, original: '')
          : captionLines([cue], line, translating: translating);
    } else {
      next = captionLines(active, line, translating: translating);
    }
    if (next != _display) {
      _display = next;
      _notify();
    }
  }

  void _refresh(int previous, {bool seeking = false}) {
    if (_pending.isNotEmpty) {
      final expired = !_pending.any((cue) => (_embeddedEnds[cue] ?? cue.end) > _at);
      if (seeking || !_embedded && (_at - previous).abs() > 3000 || expired) _cancel();
    }
    _paint();
    unawaited(_work());
  }

  void cancelTranslation() {
    if (_disposed) return;
    _epoch++;
    _stopTranslation();
  }

  void _stopTranslation() {
    final cancelled = refining;
    _cancel();
    _translated.clear();
    status = cancelled ? '已取消精译，恢复原文。' : '';
    _start(null);
  }

  void changeRoute() {
    _displayed.clear();
    cancelTranslation();
  }

  void changeCut() {
    _delay = 0;
    _tracks.removeWhere(_external.containsKey);
    _external.clear();
    _reset();
  }

  Future<void> waitForLead() async {
    if (!translating) return;
    final at = _at;
    final epoch = _epoch;
    final lead = {
      for (final cue in (_embedded ? _embeddedAhead : _window(8000)))
        if (cue.end > at && cue.start <= at + 8000 && cue.text.length <= 640) cue,
    }.take(3).toList();
    if (lead.isEmpty) return;
    final ready = Completer<void>();
    void onChange() {
      if (!ready.isCompleted &&
          (!_current(epoch) ||
              _at != at ||
              !translating ||
              lead.every((cue) => _translation(cue) != null || _isSkipped(cue)))) {
        ready.complete();
      }
    }

    addListener(onChange);
    try {
      onChange();
      await ready.future.timeout(const Duration(milliseconds: 2500), onTimeout: () {});
    } finally {
      removeListener(onChange);
    }
    if (_current(epoch) && _at == at && translating && _paused) {
      _displayed.clear();
      _paint();
    }
  }

  Future<void> _work() async {
    if (!translating || mode == TranslationMode.full || _pending.isNotEmpty) return;
    final api = _api!;
    final smart = mode == TranslationMode.smart;
    final List<MobileCue> batch;
    if (smart) {
      batch = smartCaptionBatch(
        _window(smartLookaheadMs, prefetch: true),
        _at,
        _translated,
        skipped: _skipped,
      );
    } else {
      final seen = <MobileCue>{};
      batch = _window(20000, prefetch: true)
          .where(
            (cue) =>
                cue.text.length <= 640 &&
                !_translated.containsKey(cue) &&
                !_skipped.contains(cue) &&
                seen.add(cue),
          )
          .take(8)
          .toList();
    }
    if (batch.isEmpty) return;
    final request = _requestRevision;
    bool current() => request == _requestRevision;
    try {
      final service = _client ??= _service(api);
      _pending = batch;
      final identity = smart ? await captionIdentity(film, episodeRef?.call(), library.torrents) : null;
      if (!current()) return;
      final translated = await pretranslateCaptions(
        service,
        identity: identity,
        targets: batch,
        translated: _translated,
        nearby: _embedded ? _embeddedEnds.keys.followedBy(_embeddedAhead) : _timeline.cues,
        terms: _terms,
        current: current,
      );
      if (!current()) return;
      for (var i = 0; i < batch.length; i++) {
        _translated[batch[i]] = translated[i];
        if (_embedded && _translated.length > 1024) _translated.remove(_translated.keys.first);
      }
      status = '已预译 ${_translated.length} 条字幕';
      _paint();
      _notify();
    } on CaptionReplyFormatException catch (error) {
      if (!current()) return;
      _skipped.addAll(batch);
      status = skippedCaptionStatus(error, batch.length);
      _paint();
      _notify();
    } catch (error) {
      if (!current()) return;
      _failTranslation(error);
    } finally {
      if (current()) {
        if (smart && translating) {
          _pending = const [];
        } else {
          _cancel();
        }
        if (translating) unawaited(_work());
      }
    }
  }

  void _failTranslation(Object error) {
    translating = false;
    _api = null;
    _translated.clear();
    status = '${captionTranslationFailure(error)}\n后续显示原文，可重新开启翻译重试。';
    notice?.call(status);
    _paint();
    _notify();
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
            const ListTile(title: Text('本片字幕翻译 API')),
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
    _override = selected.isEmpty ? null : options.firstWhere((entry) => entry.id == selected);
    final next = _configured;
    final old = _api;
    if (translationEnabled &&
        _hasTextTrack &&
        (old == null ||
            old.id != next?.id ||
            old.address != next?.address ||
            old.model != next?.model ||
            old.key != next?.key)) {
      _cancel();
      _translated.clear();
      _applyConfigured(true);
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
