import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../catalog/catalog.dart';
import '../catalog/protection.dart';
import '../desk.dart';
import '../desktop.dart';
import '../profile.dart';
import '../transport.dart';
import '../worker.dart';
import 'bt_protection.dart';
import 'bt_stats.dart';
import 'captions.dart';
import 'engine.dart';
import 'ticket.dart';

class Screening extends ChangeNotifier {
  Screening(
    this.desk,
    this.window,
    this.ticket,
    this.message, {
    Future<Engine> Function()? createEngine,
    this.onPlaybackSaved,
  }) : film = ticket.film {
    _relayEvents = desk.streams.events.listen(_relayEvent);
    prefs.activePlayers++;
    if (desk.paths.macOS) window.onVideoFailure = _fail;
    engine = Future.sync(createEngine ?? () => Engine.create(desk.dll, window.video));
  }

  final FilmDesk desk;
  final Desktop window;
  final ValueChanged<String> message;
  final Future<void> Function(Profile)? onPlaybackSaved;
  Profile get prefs => desk.profile;
  late final Future<Engine> engine;
  Engine? _engine;
  CaptionSession? captions;
  Ticket ticket;
  Film film;
  MovieSource? source;
  PlaybackCut cut = const PlaybackCut();
  Ticket? original;
  Ticket? _hlsRetry;
  double _resumeCheckpoint = 0;
  BtOption? torrent;
  PlaybackSnapshot state = const PlaybackSnapshot();
  String progress = '', error = '';
  String? errorCode;
  bool failedDuringPlayback = false;
  bool ready = false, finished = false, seeking = false;
  bool hadFrame = false, _retriedBt = false;
  bool btNetworkChanged = false;
  late int _btNetworkRevision;
  double? destination;
  double speed = 1;
  Message stats = {};
  int _revision = 0, _generation = 0, _jump = 0;
  bool _closed = false, _active = false;
  bool _pausedForTray = false;
  Future<void>? _stopping;
  BtStats? rates;
  final _clock = Stopwatch()..start();
  int _savedAt = 0;
  int _progressRevision = 0, _syncRevision = 0;
  Future<void>? _endSync;
  int _lastUpdate = 0, _longestUpdateGap = 0;
  int? _stallAt;
  int _nextBufferSample = 0;
  bool _sendingBuffer = false;
  int get elapsed => _clock.elapsedMilliseconds;
  String? _relay, _peer;
  RustRelay? _fileRelay;
  WorkerCall? _opening;
  Timer? _timeout, _statTimer;
  StreamSubscription<PlaybackEvent>? _playerEvents;
  StreamSubscription<OnlineUpdate>? _results;
  late final StreamSubscription<Message> _relayEvents;
  StreamSubscription<Message>? _mediaEvents;
  Completer<void>? _resolved;
  Object? _lookupIssue;
  int _lookupDeadline = 0, _clicked = 0;
  bool _announced = false;
  bool choosing = false;
  Completer<PlaybackSnapshot>? _started;
  final _tried = <String>{};
  bool get bt => ticket.torrent;
  bool get offerBtRetry =>
      bt &&
      _opening != null &&
      _peer == null &&
      !ready &&
      !finished &&
      error.isEmpty &&
      BtStats.parse(stats).canRetryDiscovery;
  bool get playing => ready && !state.paused && !finished;
  bool get audible => playing && !state.muted && state.volume > 0;
  bool get canSeek => ready && state.duration > 0;
  int get tier => videoTier(state.width, state.height);
  double get at => destination ?? state.position;
  double get _recordingDuration =>
      source!.hls ? math.max(state.duration, source!.durationSeconds.toDouble()) : state.duration;

  bool switchNeedsRestart(Ticket selection) {
    final route = selection.route ?? selection.edition?.route;
    final seconds = route?.durationSeconds ?? 0;
    return cut.conflicts(PlaybackCut.of(route, option: selection.bt)) ||
        !finished &&
            at > 0 &&
            seconds > 0 &&
            (!samePlaybackTimeline(state.duration.round(), seconds) || at >= seconds);
  }

  Ticket switchTicket(Ticket selection) {
    // A failed BT open has no clock. The saved direct ticket is still valid
    // then, but once BT has played its live position supersedes that snapshot.
    if (!hadFrame || !sameProgressFilm(film, selection.film) || conflictingFilmIds(film, selection.film)) {
      return selection;
    }
    final restart = finished || switchNeedsRestart(selection);
    return Ticket(
      selection.film,
      route: selection.route,
      bt: selection.bt,
      edition: selection.edition,
      listing: selection.listing,
      tier: selection.tier,
      position: restart ? 0 : at,
      previousDuration: state.duration,
      resumeCheckpoint: restart ? 0 : _resumeCheckpoint,
      crossSource: true,
      paused: state.paused,
    );
  }

  Ticket get retryTicket {
    if (_hlsRetry case final retry?) return retry;
    if (!bt || !hadFrame || state.duration <= 0) return ticket;
    return Ticket(
      film,
      edition: ticket.edition,
      bt: torrent ?? ticket.bt,
      listing: ticket.listing,
      position: at,
      resumeCheckpoint: _resumeCheckpoint,
      previousDuration: state.duration,
      paused: state.paused,
    );
  }

  bool _current(int request) => !_closed && _revision == request;

  Message _btStats(Message state) =>
      {...state}..removeWhere((key, _) => key == 'url' || key == 'audioUrl' || key == 'stream');

  Future<void> start({int? networkRevision}) async {
    _btNetworkRevision = networkRevision ?? RustBt.networkRevision;
    try {
      final player = _engine = await engine;
      if (_closed) {
        await player.dispose();
        return;
      }
      _playerEvents = player.events.listen(_event, onError: _fail);
      captions = CaptionSession(
        desk,
        window,
        player,
        message,
        onChanged: () {
          if (!_closed) notifyListeners();
        },
      );
      await _play(ticket);
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> play(Ticket request, {int? networkRevision}) {
    _btNetworkRevision = networkRevision ?? RustBt.networkRevision;
    _pausedForTray = false;
    return _play(request);
  }

  Future<void> pauseForTray() async {
    // A pending open or subtitle preroll can finish after the window is hidden.
    _pausedForTray = true;
    if (_active && !finished) await _engine!.set('pause', true);
    _savePosition();
  }

  Future<void> _play(Ticket request, {bool automaticRetry = false}) async {
    if (_closed) return;
    if (!automaticRetry) {
      hadFrame = false;
      _retriedBt = false;
    }
    final revision = ++_revision;
    final same = sameProgressFilm(film, request.film) && !conflictingFilmIds(film, request.film);
    if (!bt && request.torrent && ready && same) {
      original = Ticket(
        film,
        route: source,
        position: at,
        resumeCheckpoint: _resumeCheckpoint,
        previousDuration: state.duration,
        paused: state.paused,
      );
    } else if (!request.torrent || !same) {
      original = null;
    }
    if (!same) {
      speed = 1;
      cut = const PlaybackCut();
    }
    _savePosition();
    ready = finished = seeking = false;
    _hlsRetry = null;
    btNetworkChanged = false;
    error = '';
    errorCode = null;
    failedDuringPlayback = false;
    progress = automaticRetry
        ? '连接中断，正在恢复播放'
        : request.torrent
        ? '准备 BT 版本'
        : '正在打开';
    window.showVideo(Rect.zero);
    _wake(false);
    ticket = request;
    film = desk.current(request.film);
    source = null;
    stats = {};
    rates = null;
    torrent = null;
    destination = null;
    state = const PlaybackSnapshot();
    _tried.clear();
    _clicked = elapsed;
    _announced = false;
    _lookupIssue = null;
    notifyListeners();
    try {
      await _reset();
      if (!_current(revision)) return;
      if (bt) {
        await desk.cancelWarmup();
        if (!_current(revision)) return;
        await _openBt(revision);
      } else {
        await _direct(revision, request);
      }
    } catch (e) {
      if (_current(revision)) _fail(e);
    }
  }

  Future<void> _reset() => _stopping ??= _release().whenComplete(() {
    _stopping = null;
  });

  Future<void> _release() async {
    _timeout?.cancel();
    _statTimer?.cancel();
    ++_jump;
    final resolve = _resolved;
    _resolved = null;
    if (resolve != null && !resolve.isCompleted) resolve.complete();
    final starter = _started;
    _started = null;
    if (starter != null && !starter.isCompleted)
      starter.completeError(const WorkerProblem('播放已取消。', 'cancelled'));
    final result = _results;
    _results = null;
    final opening = _opening;
    _opening = null;
    final peer = _peer;
    _peer = null;
    final mediaEvents = _mediaEvents;
    _mediaEvents = null;
    await Future.wait([
      if (result != null) result.cancel(),
      if (mediaEvents != null) mediaEvents.cancel(),
      if (opening != null) opening.cancel(),
      if (captions != null) captions!.clear(),
      _dropRoute(),
      if (peer != null && desk.media.active) desk.media.call('btClose', {'stream': peer}),
    ]);
  }

  void _lookup(int revision, int target) {
    int count = 0;
    _lookupDeadline = elapsed + 40000;
    _resolved = Completer<void>();
    _results = desk
        .resolve(film, target)
        .listen(
          (change) {
            if (!_current(revision)) return;
            if (change.done) count++;
            if (change.issue != null) _lookupIssue ??= WorkerProblem('${change.name}：${change.issue}');
            if (change.film != null) {
              film = desk.current(film);
              // A later site can still provide a working route while the first one
              // is opening. Keep the subscription until it finishes or we leave.
              _resolved!.complete();
              _resolved = Completer<void>();
              if (ready) _considerUpgrade();
            }
            if (!ready && source == null) progress = '已核对 $count 站 · ${change.name}';
            notifyListeners();
          },
          onError: (Object error) {
            if (_current(revision)) _lookupIssue = error;
          },
          onDone: () {
            if (!_current(revision)) return;
            _resolved!.complete();
            _resolved = null;
          },
        );
  }

  int _target(Ticket request) {
    if (request.tier != null) return request.tier!;
    final route = request.route;
    if (route == null) return prefs.filterTier;
    if (route.targetHeight > 0) return route.targetHeight;
    return route.knownSize ? route.tier : 0;
  }

  Future<void> _direct(int revision, Ticket request, {Object? cause}) async {
    final requested = _target(request);
    final explicit = request.route != null || request.tier != null;
    final grade = requested > 0 || explicit ? requested : null;
    var first = request.route;
    Object? lastFailure = cause;
    int duration = cause == null ? 0 : request.previousDuration!.round();
    final carry = cause != null || (request.position ?? 0) > 0;
    PlaybackCut? reference;
    if (first == null && request.position == null && prefs.remember) {
      final saved = prefs.last(film);
      if ((saved?.resume ?? 0) > 0) reference = saved?.source?.cut;
    }
    bool compatible(MovieSource route) {
      final candidate = PlaybackCut.of(route);
      return (!carry || !cut.conflicts(candidate)) && reference?.conflicts(candidate) != true;
    }

    while (_current(revision)) {
      final next =
          first ??
          desk
              .routes(film, tier: grade)
              .where(
                (route) =>
                    !_tried.contains(route.url) &&
                    sameRendition(duration, route.durationSeconds) &&
                    compatible(route),
              )
              .firstOrNull;
      first = null;
      if (next == null) {
        if (_results == null) {
          await desk.cancelWarmup();
          if (!_current(revision)) return;
          if (cause == null && request.route == null && !film.personal && desk.enabled.isNotEmpty) {
            _lookup(revision, requested);
          }
        }
        final pending = _resolved;
        if (pending != null) {
          progress = '正在核对片名、年份与片长';
          notifyListeners();
          await pending.future.timeout(
            Duration(milliseconds: _lookupDeadline - elapsed),
            onTimeout: () => throw const WorkerProblem('核对片源超时，请换源重试。'),
          );
          continue;
        }
        throw lastFailure ??
            _lookupIssue ??
            WorkerProblem(requested > 0 ? '没有实测为 ${qualityName(requested)} 的可用正片。' : '没有核实到可用正片，请更换片源。');
      }
      _tried.add(next.url);
      reference ??= PlaybackCut.of(next);
      try {
        await _openSource(revision, next, requested, request);
        if (_current(revision) && ready && _results != null) _considerUpgrade();
        return;
      } catch (e) {
        if (!_current(revision)) return;
        if (e is WorkerProblem && e.code == 'policy-blocked' ||
            next.local ||
            film.personal ||
            request.fromHistory && request.route != null)
          rethrow;
        lastFailure = e;
        if (duration == 0) duration = next.durationSeconds;
        desk.forget(next.url);
        await _dropRoute();
      }
    }
  }

  void _considerUpgrade() {
    if (_announced ||
        ticket.route != null ||
        ticket.tier != null ||
        prefs.locked ||
        source!.local ||
        finished ||
        bt)
      return;
    final best = desk
        .routes(film)
        .where(
          (s) =>
              s.knownSize &&
              !_tried.contains(s.url) &&
              !cut.conflicts(PlaybackCut.of(s)) &&
              sameRendition(state.duration.round(), s.durationSeconds),
        )
        .firstOrNull;
    if (best == null) return;
    final wanted = prefs.tier == 0 ? best.tier > tier : best.tier == prefs.tier && tier != prefs.tier;
    if (!wanted) return;
    _announced = true;
    if (playing &&
        !choosing &&
        !seeking &&
        elapsed - _clicked <= 3000 &&
        matchingTimeline(state.duration.round(), best.durationSeconds)) {
      _tried.remove(source!.url);
      unawaited(_changeRoute(best, const WorkerProblem('新线路未能打开。')));
    } else {
      message('发现 ${best.quality} 同版线路，可在「画质」切换。');
    }
  }

  void _transportFailed(WorkerProblem reason) {
    final loading = _started;
    if (loading != null && !loading.isCompleted) {
      loading.completeError(reason);
      return;
    }
    if (ready && !finished && source!.hls) {
      _hlsRetry = Ticket(
        film,
        route: source,
        tier: _target(ticket),
        position: at,
        resumeCheckpoint: _resumeCheckpoint,
        previousDuration: _recordingDuration,
        paused: state.paused,
      );
    }
    if (ready && !finished && bt && !_retriedBt && torrent != null) {
      _retriedBt = true;
      final retry = Ticket(
        film,
        edition: ticket.edition,
        bt: torrent,
        listing: ticket.listing,
        position: at,
        resumeCheckpoint: _resumeCheckpoint,
        previousDuration: state.duration,
        paused: state.paused,
      );
      unawaited(_play(retry, automaticRetry: true));
      return;
    }
    if (!ready || finished || bt || source!.local || film.personal || reason.code == 'policy-blocked') {
      _fail(reason);
      return;
    }
    desk.forget(source!.url);
    unawaited(_changeRoute(null, reason));
  }

  Future<void> _changeRoute(MovieSource? next, Object reason) async {
    final revision = ++_revision;
    final request = Ticket(
      film,
      route: next,
      tier: _target(ticket),
      position: at,
      resumeCheckpoint: _resumeCheckpoint,
      previousDuration: _recordingDuration,
      paused: state.paused,
      reopened: seeking,
    );
    _savePosition();
    ready = seeking = false;
    destination = null;
    progress = '正在切换同版线路';
    window.showVideo(Rect.zero);
    _wake(false);
    notifyListeners();
    try {
      await _reset();
      if (!_current(revision)) return;
      await _direct(revision, request, cause: reason);
      if (_current(revision) && ready) message('已换到 ${source!.label} · ${source!.quality}');
    } catch (e) {
      if (_current(revision)) _fail(e);
    }
  }

  Future<void> _dropRoute() async {
    final stream = _relay;
    _relay = null;
    final file = _fileRelay;
    _fileRelay = null;
    ++_generation;
    final stop = _active;
    _active = false;
    await Future.wait([
      if (stop) _engine!.stop(),
      if (file != null) Future.sync(file.close),
      if (stream != null && desk.streams.active) desk.streams.call('close', {'stream': stream}),
    ]);
  }

  Future<Message> _wait(WorkerCall task) async {
    _opening = task;
    try {
      return await task.result;
    } finally {
      if (_opening == task) _opening = null;
    }
  }

  Future<void> _openSource(int revision, MovieSource route, int fixed, Ticket request) async {
    final String url;
    final requested = film.personal && !route.hls ? 0 : fixed;
    final target = route.hls && requested != 0 ? requested : route.targetHeight;
    source = route;
    progress = _tried.length > 1 ? '切换线路 · ${route.label}' : '正在准备 · ${route.label}';
    notifyListeners();
    await desk.cancelWarmup(keep: route.hls ? route : null, tier: target);
    if (!_current(revision)) return;
    final external = <Caption>[];
    if (route.local) {
      url = route.url;
    } else if (!route.hls) {
      final relay = _fileRelay = desk.openFileRelay(route);
      url = relay.uri.toString();
    } else {
      try {
        final data = await _wait(desk.request('open', route, target));
        if (!_current(revision)) {
          await desk.streams.call('close', {'stream': data['stream']});
          return;
        }
        _relay = data['stream'];
        _nextBufferSample = 0;
        url = data['url'];
        source = desk.measured(route, data).copyWith(targetHeight: target);
        if (!film.personal &&
            (!sameCut(film.durationSeconds, source!.durationSeconds) ||
                !sameRendition(route.durationSeconds, source!.durationSeconds))) {
          throw const WorkerProblem('这条线路的片长与片库不符。');
        }
        for (final row in (data['subtitles'] as List).cast<JsonMap>()) {
          external.add(Caption.fromJson(row));
        }
      } finally {
        if (_current(revision)) await desk.cancelWarmup();
      }
    }
    if (!_current(revision)) return;
    final preroll = !request.paused && captions!.shouldPreroll(film);
    final played = await _load(url, request, requested, preroll: preroll);
    if (!_current(revision)) return;
    if (route.local) {
      try {
        external.addAll(await compute(adjacentCaptions, url));
      } on FileSystemException catch (e) {
        if (_current(revision)) message('不能浏览影片所在目录，请手动导入字幕：${e.message}');
      }
      if (!_current(revision)) return;
    }
    final changed = source!.width != played.width || source!.height != played.height;
    final updated = source!.copyWith(
      width: played.width,
      height: played.height,
      codec: played.codec,
      measured: true,
      // Keep this relay's verified VOD length even if mpv starts with an incomplete timeline.
      durationSeconds: route.hls
          ? math.max(source!.durationSeconds, played.duration.round())
          : played.duration.round(),
      verified: true,
      audioCodec: played.audio,
      measuredTiers: changed ? const [] : null,
      masterRevision: changed ? '' : null,
    );
    source = updated;
    film = film.copyWith(sources: [updated, ...film.sources.where((s) => s.url != updated.url)]);
    if (!film.personal) {
      desk.index.observe(updated);
      desk.index.remember(film);
    }
    await _accept(played, external, preroll: preroll, hls: route.hls ? Uri.parse(url) : null);
  }

  Future<void> _openBt(int revision) async {
    prefs.requireBtAllowed();
    final networkRevision = _btNetworkRevision;
    RustBt.checkNetwork(networkRevision, allowNetworkChange: prefs.effectiveBtNetwork.allowNetworkChange);
    final version = ticket.edition;
    final option = ticket.bt ?? await desk.option(version!);
    if (!_current(revision)) return;
    if (film.isEpisode && option.episodeFile.isEmpty) {
      throw const WorkerProblem('请选择本集对应的 BT 文件。');
    }
    if (version != null && !version.matches(option)) {
      throw const WorkerProblem('BT 标识与所选版本不符，请重新选择。');
    }
    torrent = option;
    final begin = await desk.prepareBtPlayback(option, networkRevision: networkRevision);
    if (!_current(revision)) return;
    progress = '准备 BT 播放 · ${option.provider}';
    notifyListeners();
    if (!_current(revision)) return;
    final transport = desk.media;
    _mediaEvents = transport.events.listen(_mediaEvent);
    final Message reply;
    try {
      reply = await _wait(begin());
    } on WorkerProblem catch (e) {
      if (e.code == 'bt-head-timeout' && stats.isNotEmpty) {
        throw WorkerProblem(BtStats.headerTimeout(stats), e.code);
      }
      rethrow;
    }
    if (!_current(revision)) {
      await transport.call('btClose', {'stream': reply['stream']});
      return;
    }
    stats = _btStats(reply);
    final peer = _peer = reply['stream'];
    rates = BtStats(reply['bytes']);
    source = version?.route ?? MovieSource(label: option.name, provider: 'BT', bytes: reply['bytes']);
    progress = '片头已就绪，正在解码';
    if (film.id.startsWith('bt-magnet:') && film.title == '磁力影片') {
      film = film.copyWith(title: reply['name']);
    }
    notifyListeners();
    _statTimer = Timer.periodic(const Duration(seconds: 1), (_) => _poll(peer, revision));
    final preroll = !ticket.paused && captions!.shouldPreroll(film);
    final played = await _load(reply['url'], ticket, 0, bytes: reply['bytes'], preroll: preroll);
    if (!_current(revision)) return;
    final listing = version?.listing ?? ticket.listing;
    if (listing != null) {
      final measured = BtMeasurement.observe(
        listing,
        option,
        width: played.width,
        height: played.height,
        seconds: played.duration.toInt(),
      );
      if (measured != null) {
        await transport.call('btKeep', {'stream': peer});
        if (!_current(revision)) return;
        desk.note(measured, option);
        unawaited(prefs.save().catchError((Object e) => message('$e')));
      }
    }
    source = source!.copyWith(
      width: played.width,
      height: played.height,
      codec: played.codec,
      audioCodec: played.audio,
      durationSeconds: played.duration.toInt(),
      bytes: reply['bytes'],
      measured: true,
    );
    await _accept(played, [], preroll: preroll);
  }

  Future<void> _poll(String peer, int revision) async {
    try {
      final latest = await desk.media.call('btStats', {'stream': peer});
      if (!_current(revision) || _peer != peer) return;
      stats = _btStats(latest);
      if (latest['payload'] is int)
        rates!.sample(_clock.elapsedMilliseconds, BtStats.parse(latest).incomingBytes);
      if (RustBt.failure(latest) case final problem?) {
        _fail(problem);
      } else {
        notifyListeners();
      }
    } catch (e) {
      if (_current(revision) && _peer == peer) _fail(e);
    }
  }

  Future<PlaybackSnapshot> _load(
    String url,
    Ticket request,
    int requested, {
    int bytes = 0,
    required bool preroll,
  }) async {
    final view = request.position == null && prefs.remember ? prefs.last(film) : null;
    final saved = view?.resumeFor(PlaybackCut.of(source, option: torrent));
    final crossSource = request.crossSource || saved != null && view!.changesSource(source!, option: torrent);
    final previous = request.previousDuration ?? saved?.duration ?? 0;
    final wanted = resumeAt(
      request.position ?? saved?.position ?? 0,
      previous,
      source!.durationSeconds,
      saved: request.position == null,
      crossSource: crossSource,
    );
    final deferred = wanted > 0 && previous > 0 && source!.durationSeconds == 0;
    final start = deferred ? 0.0 : wanted;
    final generation = ++_generation;
    final signal = _started = Completer<PlaybackSnapshot>();
    final until = signal.future.timeout(
      Duration(seconds: bytes > 0 ? 92 : 26),
      onTimeout: () => throw const WorkerProblem('等待画面超时，请切换线路。', 'transport'),
    );
    _active = true;
    try {
      final loading = _engine!.load(
        url,
        generation: generation,
        start: start,
        pause: _pausedForTray || request.paused || deferred || preroll,
        hls: source!.hls,
        volume: prefs.volume,
        muted: prefs.muted,
        speed: speed,
        transport: bytes > 0 ? desk.media : desk.streams,
        stream: _peer ?? _relay,
        torrentBytes: bytes,
        budgetMiB: window.budget,
      );
      final loaded = await Future.wait<Object?>([loading, until], eagerError: true);
      var decoded = loaded[1] as PlaybackSnapshot;
      if (generation != _generation) throw const WorkerProblem('播放已取消。', 'cancelled');
      if (decoded.width <= 0 || decoded.height <= 0) throw const WorkerProblem('没有可用的视频轨。');
      if (bytes == 0 &&
          film.origin == 'Community' &&
          decoded.duration > 0 &&
          (!film.isEpisode && decoded.duration < 1200 ||
              !sameCut(film.durationSeconds, decoded.duration.round()) ||
              !sameCut(source!.durationSeconds, decoded.duration.round()))) {
        throw const WorkerProblem('实际片长与正片不符，已跳过此线路。');
      }
      if (requested > 0 && videoTier(decoded.width, decoded.height) != requested) {
        throw WorkerProblem('要求 ${qualityName(requested)}，实测 ${decoded.width} × ${decoded.height}，没有降档播放。');
      }
      final compatible = crossSource ? samePlaybackTimeline : sameRendition;
      final mismatch =
          wanted > 0 &&
          previous > 0 &&
          (!compatible(previous.round(), decoded.duration.round()) || wanted >= decoded.duration);
      final checkpoint = request.position == null ? saved?.position ?? 0.0 : request.resumeCheckpoint;
      _resumeCheckpoint = (crossSource || bt || source!.hls) && !mismatch
          ? resumeAt(checkpoint, previous, decoded.duration.round(), crossSource: crossSource)
          : 0;
      if (saved == null && (view?.resume ?? 0) > 0) message('与上次的版本标注不同，已从头播放。');
      if (mismatch) message('版本片长不同，已从头播放。');
      final correct = mismatch ? 0.0 : wanted;
      // A load-time start is only a request to the decoder. Do not accept a
      // first frame at the beginning and overwrite the saved progress if the
      // backend ignored it; confirm the target with the normal seek path.
      if (correct != start ||
          correct > 0 && (!decoded.position.isFinite || (decoded.position - correct).abs() > 1)) {
        final settled = _engine!.events.firstWhere(
          (e) => e.generation == generation && (e.name == 'seeked' || e.name == 'error' || e.name == 'ended'),
        );
        final result = await Future.wait<Object?>([
          _engine!.seek(correct),
          settled,
        ], eagerError: true).timeout(Duration(seconds: bt ? 90 : 15));
        final event = result[1] as PlaybackEvent;
        if (event.name != 'seeked') throw const WorkerProblem('无法定位到上次观看的位置。');
        decoded = event.state;
        if (!decoded.position.isFinite || (decoded.position - correct).abs() > 1) {
          throw const WorkerProblem('无法定位到上次观看的位置。');
        }
      }
      if (deferred && !request.paused && !preroll && !_pausedForTray && generation == _generation) {
        await _engine!.set('pause', false);
      }
      if (request.reopened && (decoded.position - correct).abs() > 1)
        throw const WorkerProblem('重开线路仍未到达目标位置。');
      return decoded;
    } catch (error) {
      if (!signal.isCompleted) signal.completeError(error);
      rethrow;
    } finally {
      if (_started == signal) _started = null;
    }
  }

  Future<void> _accept(
    PlaybackSnapshot decoded,
    List<Caption> subtitles, {
    required bool preroll,
    Uri? hls,
  }) async {
    final revision = _revision, generation = _generation;
    state = decoded;
    final caption = captions!;
    final next = PlaybackCut.of(source, option: torrent);
    final changedCut = cut.conflicts(next);
    cut = next;
    final preparing = caption
        .begin(
          decoded,
          subtitles,
          hls: hls,
          film: film,
          changedCut: changedCut,
          episode: torrent?.episodeRef,
          route: torrent == null ? source!.url : stableId(torrent!.magnet),
        )
        .then((_) async {
          if (_current(revision) && generation == _generation) await caption.prefetch();
        })
        .catchError((Object e) {
          if (_current(revision) && generation == _generation) message('字幕：$e');
        });
    if (preroll) {
      progress = '正在预译播放起点的字幕';
      notifyListeners();
      await preparing.timeout(const Duration(milliseconds: 2500), onTimeout: () {});
      if (!_current(revision) || generation != _generation) return;
    } else {
      unawaited(preparing);
    }
    _stallAt = null;
    ready = true;
    hadFrame = true;
    _hlsRetry = null;
    progress = error = '';
    _savedAt = _clock.elapsedMilliseconds;
    _lastUpdate = _savedAt;
    _longestUpdateGap = 0;
    _wake(!state.paused && !_pausedForTray);
    notifyListeners();
    desk.paths.log('player started ${state.width}x${state.height} ${state.decoder} pos=${state.position}');
    if (preroll && !_pausedForTray) await _engine!.set('pause', false);
  }

  void _mediaEvent(Message event) {
    if (_closed || !bt) return;
    if (event['event'] == 'disconnected') {
      _fail(WorkerProblem(event['error']));
    } else if (event['event'] == 'btProgress' && _opening?.id == event['request']) {
      stats = _btStats(event);
      progress = BtStats.startup(event);
      notifyListeners();
    }
  }

  void _relayEvent(Message event) {
    if (_closed || finished || _relay == null) return;
    if (event['event'] == 'disconnected' || event['event'] == 'fault' && event['stream'] == _relay) {
      final message = event['error'] ?? '流媒体中继中断。';
      _transportFailed(
        WorkerProblem(
          source!.hls && event['event'] == 'fault' ? '$hlsSegmentFailure$message' : message,
          event['code'] == 'policy-blocked' ? 'policy-blocked' : 'transport',
        ),
      );
    }
  }

  Future<void> _reportBuffer(String stream, PlaybackSnapshot next) async {
    _sendingBuffer = true;
    _nextBufferSample = elapsed + 500;
    try {
      await desk.streams.call('buffer', {
        'stream': stream,
        'seconds': math.max(0.0, next.buffer),
        'speed': next.paused ? 0 : next.speed,
      });
    } catch (e) {
      if (_relay == stream && ready && !finished) _fail(e);
    } finally {
      _sendingBuffer = false;
    }
  }

  void _event(PlaybackEvent event) {
    if (_closed || finished || event.generation != _generation) return;
    final next = event.state;
    final signal = _started;
    if (event.name == 'started' && signal != null && !signal.isCompleted) {
      signal.complete(next);
      return;
    }
    // The decoder may report EOF or an error before the next BT stats tick.
    final transport = desk.media;
    if ((event.name == 'ended' || event.name == 'error') && _peer != null && transport is RustBt) {
      if (transport.activeFailure(_peer!) case final problem?) {
        _fail(problem);
        return;
      }
    }
    if (event.name == 'error' || event.name == 'ended' && !ready) {
      final detail = event.message.isEmpty ? '视频流提前结束。' : event.message;
      final hint = _fileRelay == null ? detail : '无法读取视频文件，请检查公网 HTTPS 地址或更换线路。$detail';
      _transportFailed(WorkerProblem(hint, 'transport'));
      return;
    }
    if (!ready) return;
    if (desk.paths.diagnostics) {
      final now = elapsed;
      _longestUpdateGap = math.max(_longestUpdateGap, now - _lastUpdate);
      _lastUpdate = now;
    }
    if (event.name == 'ended') {
      // mpv may clear duration and time-pos before delivering END_FILE.
      // In that case the last playback snapshot is the reliable position.
      final endDuration = next.duration > 0 ? next.duration : state.duration;
      final endPosition = next.duration > 0 && next.position > 0 ? next.position : state.position;
      if (source!.hls && earlyHlsEnd(endPosition, math.max(endDuration, _recordingDuration))) {
        if (next.duration >= state.duration && next.position > 0 && !seeking) state = next;
        _transportFailed(const WorkerProblem(hlsEarlyEnd, 'transport'));
        return;
      }
      if (bt && endDuration > 60 && endPosition <= 0) {
        _fail(const WorkerProblem('无法确认结束时的播放位置，请重试。', 'transport'));
        return;
      }
      if (bt && endDuration > 60 && endPosition >= 0 && endPosition < endDuration - 30) {
        if (next.duration > 0 && next.position > 0) state = next;
        _transportFailed(const WorkerProblem('视频流提前结束。', 'transport'));
        return;
      }
      rates?.observe(elapsed, next, positioning: true);
      _savePosition(end: true);
      finished = true;
      _wake(false);
      unawaited(captions!.playbackEnded());
      notifyListeners();
      return;
    }
    if (event.name == 'seeked') {
      _timeout?.cancel();
      seeking = false;
      destination = null;
      desk.paths.log('seeked pos=${next.position} ms=${event.elapsedMs}');
    }
    if (state.paused != next.paused) _wake(!next.paused);
    if (_relay != null &&
        desk.streams.active &&
        !seeking &&
        !_sendingBuffer &&
        (_nextBufferSample == 0 ||
            state.paused != next.paused ||
            state.buffering != next.buffering ||
            next.speed != state.speed ||
            event.name == 'seeked' ||
            !next.paused && elapsed >= _nextBufferSample)) {
      unawaited(_reportBuffer(_relay!, next));
    }
    state = next;
    if (next.position >= _resumeCheckpoint) _resumeCheckpoint = 0;
    if (next.buffering && !next.paused && !seeking) {
      final since = _stallAt ??= elapsed;
      if (elapsed - since > (bt ? 90000 : 16000)) {
        _transportFailed(const WorkerProblem('长时间没有新画面。', 'transport'));
        return;
      }
    } else {
      _stallAt = null;
    }
    rates?.observe(_clock.elapsedMilliseconds, next, positioning: seeking);
    if (!seeking) {
      captions!.onState(next);
      if (event.name == 'seeked' && next.paused) unawaited(captions!.prefetch());
    }
    if (playing && _clock.elapsedMilliseconds - _savedAt >= 5000) _savePosition();
    notifyListeners();
  }

  void _savePosition({bool end = false}) {
    if (!_recordPosition(end: end)) return;
    final saved = prefs.save();
    final completion = (end ? _syncAfterSave(saved) : saved).catchError((Object e) => message('未能保存进度：$e'));
    if (end) _endSync = completion;
    unawaited(completion);
  }

  bool _recordPosition({bool end = false}) {
    if (!ready || finished || seeking) return false;
    if (!end && state.position < _resumeCheckpoint) return false;
    _savedAt = _clock.elapsedMilliseconds;
    final recorded = prefs.record(
      film,
      state.position,
      _recordingDuration,
      finished: end,
      source: HistorySource.capture(source!, option: bt ? torrent : null),
    );
    if (recorded) _progressRevision++;
    return recorded;
  }

  Future<void> _syncAfterSave(Future<void> saved) async {
    final revision = _progressRevision;
    final pending = _endSync;
    await saved;
    await pending;
    final sync = onPlaybackSaved;
    if (sync == null || revision <= _syncRevision) return;
    _syncRevision = revision;
    await sync(prefs);
  }

  void _fail(Object reason) {
    if (_closed || error.isNotEmpty) return;
    _savePosition();
    final failed = source;
    if (failed != null && !bt && !failed.local) desk.forget(failed.url);
    failedDuringPlayback = ready;
    rates?.observe(elapsed, state, positioning: true);
    ready = seeking = false;
    errorCode = reason is WorkerProblem ? reason.code : null;
    btNetworkChanged = errorCode == BtStats.networkChangedCode;
    if (btNetworkChanged) prefs.recordProtection(ProtectionEvent.networkChanged);
    error = reason.toString();
    progress = '';
    window.showVideo(Rect.zero);
    _wake(false);
    ++_revision;
    unawaited(_reset().catchError((Object e) => message('关闭线路出错：$e')));
    notifyListeners();
  }

  Future<void> toggle() async {
    if (finished) {
      await play(
        Ticket(
          film,
          route: source,
          bt: torrent,
          listing: ticket.listing,
          edition: ticket.edition,
          position: 0,
        ),
      );
    } else if (ready) {
      _pausedForTray = false;
      await _engine!.set('pause', !state.paused);
    }
  }

  // Follow the pending target during keyboard auto-repeat, then the live clock.
  Future<void> seekBy(double delta) => seek(at + delta);

  Future<void> seek(double seconds) async {
    if (!canSeek) return;
    _resumeCheckpoint = 0;
    final jump = ++_jump;
    final revision = _revision;
    final target = seconds.clamp(0.0, math.max(0.0, state.duration - .05)).toDouble();
    destination = target;
    _timeout?.cancel();
    _stallAt = null;
    seeking = true;
    notifyListeners();
    try {
      desk.paths.log('seek request pos=$target');
      rates?.observe(_clock.elapsedMilliseconds, state, positioning: true);
      await _engine!.seek(target, prepare: captions!.reset(cancelFull: false));
      if (jump != _jump || !_current(revision) || !seeking) return;
      _timeout = Timer(Duration(seconds: bt ? 90 : 15), () async {
        if (!seeking || jump != _jump || !_current(revision)) return;
        if (!bt && !source!.local) {
          await _play(
            Ticket(
              film,
              route: source,
              position: target,
              previousDuration: state.duration,
              paused: state.paused,
              reopened: true,
            ),
          );
        } else {
          _fail(const WorkerProblem('定位超时，请切换线路。'));
        }
      });
    } catch (e) {
      if (jump == _jump && _current(revision)) _fail(e);
    }
  }

  Future<void> volume(double value) async {
    prefs.volume = value.clamp(0.0, 100.0);
    await _engine!.set('volume', prefs.volume);
    if (prefs.muted) await mute();
  }

  Future<void> mute() async {
    prefs.muted = !prefs.muted;
    await _engine!.set('mute', prefs.muted);
  }

  Future<void> rate(double value) async {
    speed = value.clamp(.5, 3.0);
    await _engine!.set('speed', speed);
  }

  Future<void> audio(int track) async {
    await captions!.reset(cancelFull: false);
    await _engine!.set('aid', track);
  }

  Future<void> screenshot() async {
    if (!ready || finished || seeking) return;
    final frame = Frame.capture(film, state.position, state.duration);
    await Directory(desk.paths.frames).create(recursive: true);
    final file = frame.file(desk.paths);
    await _engine!.command(['screenshot-to-file', file.path, 'subtitles']);
    if (!await file.exists() || await file.length() < 45) throw const FileSystemException('未生成截图。');
    prefs.mark(frame);
    await prefs.save();
    message('原画已保存 · ${frame.name}');
  }

  bool _awake = false;
  void _wake(bool on) {
    if (_awake == on) return;
    _awake = on;
    window.keepAwake(on);
  }

  Future<void>? _ending;
  Future<void> finish() {
    if (_closed && _ending == null) return prefs.save();
    return _ending ??= _finish().whenComplete(() {
      prefs.activePlayers--;
      _ending = null;
    });
  }

  Future<void> _finish() async {
    if (ready) {
      desk.paths.log(
        'exit playing=$playing finished=$finished pos=${state.position.toStringAsFixed(2)} drop=${state.dropped} '
        'updateAgeMs=${elapsed - _lastUpdate} longestUpdateGapMs=$_longestUpdateGap',
      );
    }
    _closed = true;
    if (desk.paths.macOS) window.onVideoFailure = null;
    _recordPosition();
    _wake(false);
    window.showVideo(Rect.zero);
    try {
      await Future.wait([
        if (_playerEvents != null) _playerEvents!.cancel(),
        _relayEvents.cancel(),
        _reset(),
        _syncAfterSave(prefs.save()),
      ]);
    } finally {
      try {
        await captions?.dispose();
      } finally {
        if (_engine != null) await _engine!.dispose();
      }
    }
  }
}
