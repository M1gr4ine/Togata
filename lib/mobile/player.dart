import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../player/bt_stats.dart';
import '../player/caption_project.dart' show TranslationMode;
import '../profile.dart' show Frame, HistorySource;
import '../sync/settings.dart' show syncPlayback;
import '../transport.dart';
import '../ui/bt_versions_panel.dart' show btPlaybackNotice;
import '../ui/episode_bt.dart';
import '../ui/subtitle_controls.dart';
import '../ui/theme.dart';
import '../worker.dart';
import 'android_mpv.dart';
import 'downloads.dart';
import 'library.dart';
import 'media.dart';
import 'playback_session.dart';
import 'translation.dart';

part 'player_routes.dart';

Future<void> playMobile(
  BuildContext context,
  MobileLibrary library,
  Film film,
  List<MovieSource> routes, {
  int index = 0,
  List<BtOption> versions = const [],
  int? positionMs,
  int? previousDurationMs,
}) async {
  final source = index >= 0 && index < routes.length ? routes[index] : null;
  final option = source != null && film.isEpisode && source.provider == 'BT'
      ? versions.where((item) => item.magnet == source.url && item.name == source.label).firstOrNull
      : null;
  if (source == null || library.playbackUrl(film, source, option: option) == null) {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('该线路不适合在本机播放。')));
    return;
  }
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => MobilePlayerPage(
        library: library,
        film: film,
        routes: routes,
        index: index,
        versions: versions,
        positionMs: positionMs,
        previousDurationMs: previousDurationMs,
      ),
    ),
  );
}

String mobileTime(int millis) {
  final t = Duration(milliseconds: millis);
  String two(int n) => n.toString().padLeft(2, '0');
  return [if (t.inHours > 0) '${t.inHours}', two(t.inMinutes % 60), two(t.inSeconds % 60)].join(':');
}

class MobilePlayerPage extends StatefulWidget {
  const MobilePlayerPage({
    required this.library,
    required this.film,
    required this.routes,
    this.index = 0,
    this.versions = const [],
    this.positionMs,
    this.previousDurationMs,
    super.key,
  });
  final MobileLibrary library;
  final Film film;
  final List<MovieSource> routes;
  final List<BtOption> versions;
  final int index;

  /// An explicit time (including zero) bypasses the saved history lead-in.
  final int? positionMs, previousDurationMs;
  @override
  State<MobilePlayerPage> createState() => _MobilePlayerPageState();
}

class _MobilePlayerPageState extends State<MobilePlayerPage> with WidgetsBindingObserver {
  static const bridge = MethodChannel('app.togata/player');
  static final android = Platform.isAndroid ? AndroidMpv() : null;
  static final recentBt = MobileRecentBt();
  late final captions = MobileCaptions(
    widget.library,
    widget.film,
    episodeRef: () => choices.versions[index]?.episodeRef,
    notice: _message,
  );
  int captionRevision = 0, delayMs = 0;
  bool initializedCaptions = false, preparingCaptions = false;
  int? lastCaptionRead;
  late final choices = _MobileChoices(widget);
  late int index = widget.index;
  MovieSource get route => choices.routes[index];
  final details = ValueNotifier<String>('');
  Message btInfo = const {};
  bool btVerified = false, foreground = true, paused = false, capturing = false;
  bool hadFrame = false, retriedBt = false;
  final btStall = Stopwatch();
  int seekRevision = 0;
  int? seekingTo;
  final seekAge = Stopwatch();
  MobilePlaybackStart? pendingStart;
  MobileSubtitleTrack? embeddedTrack, restoreTrack;
  bool get embedded => embeddedTrack != null;
  int? texture, fallbackIndex;
  RustRelay? relay;
  MediaTransport? transfer;
  String? stream;
  Timer? ticker, hide, clearHint;
  int epoch = 0, position = 0, duration = 0, buffered = 0, savedAt = 0;
  Future<bool>? progressSave;
  bool savedEnd = false;
  bool controls = true, playing = false, buffering = true, ended = false, started = false;
  bool busy = false, fill = false, menu = false;
  bool landscape = false, forcedLandscape = false, leftSide = false;
  final holding = ValueNotifier(false);
  int? preview;
  double? brightness, volume;
  double drag = 0, speed = 1, aspect = 16 / 9;
  (int, int)? hlsSize;
  String error = '', stats = '', hint = '';
  List<Map> audioTracks = const [], textTracks = const [];
  bool get ready => texture != null && !preparingCaptions && (started || !buffering) && error.isEmpty;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final profile = widget.library.profile;
    final previous = profile.last(widget.film);
    final episodeBt = widget.film.isEpisode && route.provider == 'BT';
    final saved =
        widget.positionMs == null &&
            profile.remember &&
            (!episodeBt ||
                previous?.source?.bt == true &&
                    previous?.source?.fingerprint == choices.versions[index]?.fingerprint)
        ? previous
        : null;
    position = widget.positionMs ?? ((saved?.resume ?? 0) * 1000).round();
    duration = widget.previousDurationMs ?? ((saved?.duration ?? 0) * 1000).round();
    unawaited(_open(index, saved: saved != null));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final wide = MediaQuery.orientationOf(context) == Orientation.landscape;
    if (wide != landscape) {
      landscape = wide;
      _applyBars(landscape);
    }
  }

  void _applyBars(bool immersive) {
    if (Platform.isIOS) {
      unawaited(
        SystemChrome.setEnabledSystemUIMode(
          immersive ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
        ),
      );
      return;
    }
    unawaited(widget.library.channel.invokeMethod<void>('playerFullscreen', immersive));
  }

  void _forceLandscape(bool enabled) {
    setState(() => forcedLandscape = enabled);
    unawaited(
      SystemChrome.setPreferredOrientations(
        enabled ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight] : const [],
      ),
    );
    _show();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasForeground = foreground;
    foreground = state == AppLifecycleState.resumed;
    if (relay case final active? when wasForeground != foreground) {
      RustRelay.prefetch(active, enabled: foreground);
    }
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      _hold(false);
      if (texture != null) unawaited(_call('pause'));
      _save();
    }
    if ((state == AppLifecycleState.paused || state == AppLifecycleState.detached) &&
        route.provider == 'BT') {
      ++epoch;
      ticker?.cancel();
      captions.cancelTranslation();
      final id = texture;
      if (id != null) unawaited(_close(id));
      unawaited(_closeSource());
      setState(() {
        texture = null;
        playing = buffering = false;
        controls = true;
        error = '退到后台已停止 BT，点重试继续播放。';
      });
    }
    if (state == AppLifecycleState.resumed) {
      if (landscape) _applyBars(true);
      unawaited(_poll());
    }
  }

  void _save({bool syncAfterSave = false}) {
    final library = widget.library;
    final profile = library.profile;
    if (!profile.remember) return;
    if (started && (position >= 1000 || ended) && !(ended && savedEnd)) {
      savedAt = position;
      savedEnd = ended;
      late final Future<bool> save;
      save = library
          .remember(
            widget.film,
            position,
            duration,
            finished: ended,
            source: HistorySource.capture(route, option: choices.versions[index]),
          )
          .then<bool>(
            (_) => true,
            onError: (Object _) {
              if (identical(progressSave, save)) savedEnd = false;
              if (mounted) _message('无法保存观看进度。');
              return false;
            },
          );
      progressSave = save;
    }
    // A route change can leave the latest progress save pending while its replacement loads.
    if (progressSave case final save? when syncAfterSave && foreground) {
      unawaited(
        save.then((saved) async {
          if (!saved ||
              !identical(progressSave, save) ||
              WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
            return;
          }
          progressSave = null;
          await syncPlayback(profile);
        }),
      );
    }
  }

  Future<void> _close(int id) async {
    if (android case final player?) return player.close(id);
    try {
      await bridge.invokeMethod<void>('close', {'textureId': id});
    } on PlatformException {
      // A newer session may already own the renderer.
    }
  }

  Future<void> _closeSource({bool normal = false}) {
    relay?.close();
    relay = null;
    final bt = transfer, id = stream;
    // btKeep is irreversible. Commit only at a clean foreground exit, never
    // on a failed decode, a cancelled start, or a background stop.
    final keep = normal && foreground && btVerified && error.isEmpty;
    final fingerprint = keep ? choices.versions[index]?.fingerprint ?? btFingerprint(route.url) : null;
    transfer = null;
    stream = null;
    btVerified = false;
    if (bt == null) return Future.value();
    return recentBt.close(bt, stream: id, fingerprint: fingerprint);
  }

  @override
  void dispose() {
    ++epoch;
    ticker?.cancel();
    hide?.cancel();
    clearHint?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _save(syncAfterSave: true);
    unawaited(_closeSource(normal: true));
    captions.dispose();
    details.dispose();
    holding.dispose();
    final id = texture;
    if (id != null) unawaited(_close(id));
    if (landscape) _applyBars(false);
    if (forcedLandscape) unawaited(SystemChrome.setPreferredOrientations(const []));
    super.dispose();
  }

  void _message(String text) {
    if (mounted)
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            margin: const EdgeInsets.fromLTRB(14, 0, 14, 86),
            content: Text(text, maxLines: 3, overflow: TextOverflow.ellipsis),
          ),
        );
  }

  Future<Uint8List?> _manifest(BtOption version, int revision) async {
    final library = widget.library;
    try {
      final catalog = await library.torrents();
      if (!mounted || epoch != revision) return null;
      return await catalog.manifest(version).timeout(const Duration(seconds: 4));
    } on IOException catch (e) {
      library.paths.log('bt manifest ${e.runtimeType}; using peer metadata');
    } on TimeoutException {
      library.paths.log('bt manifest timeout; using peer metadata');
    }
    return null;
  }

  void _showBtStartup(Message state) {
    btInfo = {...state}..removeWhere((key, _) => key == 'url' || key == 'audioUrl' || key == 'stream');
    details.value = mobileTransferDetails(btInfo, duration, speed);
    setState(() => stats = BtStats.mobileStartup(btInfo));
  }

  Future<void> _open(
    int next, {
    int? seekTo,
    bool saved = false,
    bool restart = false,
    bool automaticRetry = false,
  }) async {
    if (!automaticRetry) {
      hadFrame = false;
      retriedBt = false;
    }
    btStall
      ..stop()
      ..reset();
    final source = choices.routes[next];
    final version = choices.versions[next];
    final url = widget.library.playbackUrl(widget.film, source, option: version);
    if (url == null) {
      if (texture != null) {
        _message('请重新选择可用的播放线路。');
      } else {
        setState(() => error = '请重新选择可用的播放线路。');
      }
      return;
    }
    fallbackIndex = !restart && !ended && next != index && position > 0 ? index : null;
    final revision = ++epoch;
    ticker?.cancel();
    hide?.cancel();
    final old = texture;
    final closing = _closeSource(normal: old != null && !automaticRetry);
    if (old != null) {
      _save();
      unawaited(_close(old));
    }
    if (ended) paused = false;
    final target = MobilePlaybackStart(
      positionMs: seekTo ?? (ended || restart ? 0 : position),
      previousMs: restart ? 0 : duration,
      nextSeconds: source.durationSeconds,
      saved: saved,
    );
    ++captionRevision;
    lastCaptionRead = null;
    if (restart) {
      restoreTrack = null;
      delayMs = captions.delayMs = 0;
      unawaited(captions.select(null));
    } else if (embedded) {
      restoreTrack = embeddedTrack;
      unawaited(captions.select(null));
    } else {
      captions.changeRoute();
    }
    setState(() {
      pendingStart = target.targetMs > 0 && target.previousMs > 0 ? target : null;
      seekingTo = null;
      savedAt = position = target.targetMs;
      duration = target.previousMs;
      index = next;
      texture = null;
      busy = false;
      error = '';
      btInfo = const {};
      details.value = '';
      stats = automaticRetry
          ? '连接中断，正在恢复播放'
          : version?.hasManifest == true
          ? '正在获取 BT 清单'
          : '';
      playing = ended = started = false;
      savedEnd = false;
      hlsSize = null;
      embeddedTrack = null;
      preparingCaptions = false;
      holding.value = false;
      hint = '';
      audioTracks = textTracks = const [];
      buffering = controls = true;
      buffered = 0;
      preview = null;
    });
    captions.update(position, seeking: true);
    try {
      if (old != null) await closing;
      if (!mounted || revision != epoch) return;
      var address = url;
      var torrentBytes = 0;
      if (route.provider == 'BT') {
        final network = widget.library.profile.btNetwork;
        final bt = transfer = widget.library.createBtTransfer();
        bt.events.listen((event) {
          if (!mounted || revision != epoch || transfer != bt || stream != null) return;
          _showBtStartup(event);
        });
        final request = <String, dynamic>{
          ...network.playback(url, version),
          'autoPlayback': network.autoPlayback,
          'folder': widget.library.btCache,
          'directory': version?.fromDirectory ?? false,
        };
        final manifest =
            version != null &&
                version.canFetchManifest &&
                !recentBt.canSkipManifest(version.fingerprint, webSeed: network.webSeed)
            ? version
            : null;
        final Message opened;
        if (manifest != null && bt is RustBt && network.canRaceManifest(manifest, url)) {
          opened = await bt.beginWithMetadata(request, () => _manifest(manifest, revision)).result;
        } else {
          if (manifest != null) {
            final metadata = await _manifest(manifest, revision);
            if (!mounted || epoch != revision) return;
            if (metadata != null) request['metadata'] = base64Encode(metadata);
          }
          opened = await bt.call('btOpen', request);
        }
        if (!mounted || epoch != revision || transfer != bt) return;
        stream = opened['stream'];
        address = opened['url'];
        torrentBytes = opened['bytes'] as int? ?? 0;
        // Rust may return the verified header before its next progress event.
        if (opened['headerReady'] == true) {
          _showBtStartup(opened);
        } else {
          btInfo = {'bytes': torrentBytes};
        }
      } else if ((Platform.isAndroid || Platform.isIOS) && publicWeb(url)?.scheme == 'https') {
        final nextRelay = relay = RustRelay.open(url, hls: route.hls);
        if (foreground) RustRelay.prefetch(nextRelay, enabled: true);
        address = nextRelay.uri.toString();
      }
      preparingCaptions = !initializedCaptions && !paused && foreground && captions.canPreload;
      final startPaused = paused || target.deferred || !foreground || preparingCaptions;
      final options = <String, Object>{
        'url': address,
        if (transfer != null) 'bt': true,
        if (torrentBytes > 0) 'torrentBytes': torrentBytes,
        'positionMs': target.openMs,
        'paused': startPaused,
        'speed': speed,
        if (volume != null) 'volume': volume!,
        if (brightness != null) 'brightness': brightness!,
        'hls': route.hls,
      };
      final id = android == null
          ? await bridge.invokeMethod<int>('open', options)
          : await android!.open(options, transport: transfer, stream: stream, torrentBytes: torrentBytes);
      if (id == null) throw const FormatException();
      if (!mounted || epoch != revision) {
        await _close(id);
        return;
      }
      setState(() => texture = id);
      if (startPaused || !foreground) await _control(id, 'pause');
      if (!mounted || epoch != revision) return;
      if (initializedCaptions && captions.selectedTrack != null) unawaited(captions.resumeTranslation());
      ticker = Timer.periodic(const Duration(milliseconds: 80), (timer) {
        final refresh = timer.tick % 3 == 0;
        if (refresh || playing && (embedded || captions.selectedTrack != null)) {
          unawaited(_poll(refreshStats: refresh));
        }
      });
      await _poll();
    } catch (e) {
      if (!mounted || revision != epoch) return;
      _failPlayback(switch (e) {
        WorkerProblem() => e.message,
        PlatformException() => e.message ?? '播放失败',
        FormatException() when version != null => 'BT 清单格式异常，请换个版本。',
        _ => '无法启动内置播放器。',
      });
    }
  }

  Future<void> _poll({bool refreshStats = true}) async {
    final id = texture;
    if (busy || id == null || !mounted) return;
    busy = true;
    final revision = epoch, seek = seekRevision;
    try {
      final state = android == null
          ? await bridge.invokeMapMethod<String, dynamic>('state', {'textureId': id})
          : android!.state(id);
      if (!mounted || revision != epoch || state == null) return;
      if (transfer case final bt?) {
        if (state['interruptTicket'] case final int ticket) {
          await bt.call('btSeek', {'stream': stream, 'ticket': ticket});
          if (!mounted || revision != epoch) return;
        }
        if (refreshStats) {
          final info = await bt.call('btStats', {'stream': stream});
          if (!mounted || revision != epoch) return;
          btInfo = {'bytes': btInfo['bytes'] ?? 0, ...info};
          if (RustBt.failure(info) case final problem?) {
            details.value = mobileTransferDetails(btInfo, duration, speed);
            throw problem;
          }
          stats = mobileTransferSummary(info);
        }
      }
      if (state['error'] case final String message when message.isNotEmpty) {
        _failPlayback(message, retryable: true);
        return;
      }
      if (seek != seekRevision) return;
      final length = state['durationMs'] as int? ?? 0;
      final endDuration = length > 0 ? length : duration;
      if (started && transfer != null && state['ended'] == true && endDuration > 60000) {
        final rawEndedAt = state.containsKey('actualPositionMs')
            ? state['actualPositionMs'] as int?
            : state['positionMs'] as int?;
        final endedAt = length > 0 && rawEndedAt != null && rawEndedAt > 0 ? rawEndedAt : position;
        if (endedAt <= 0) {
          _failPlayback('无法确认结束时的播放位置，请重试。');
          return;
        }
        if (endedAt < endDuration - 30000) {
          position = endedAt;
          _failPlayback('视频流提前结束。', retryable: true);
          return;
        }
      }
      final target = pendingStart;
      if (target != null && (state['buffering'] == true || state['frameReady'] == false)) {
        _updateDetails(state);
        if (transfer != null) setState(() {});
        return;
      }
      if (target != null) {
        final matches = target.matches(length);
        if (!matches && fallbackIndex != null) {
          await _control(id, 'pause');
          if (!mounted || revision != epoch) return;
          // The decoder is ready. While the user decides, the new cut is
          // paused and the loading indicator must not cover its first frame.
          setState(() => buffering = false);
          final accepted = await _confirmSwitch();
          if (!mounted || revision != epoch) return;
          if (!accepted) {
            await _open(fallbackIndex!);
            return;
          }
          restoreTrack = null;
          delayMs = captions.delayMs = 0;
          await _control(id, 'subtitleDelay', {'seconds': 0.0});
          if (!mounted || revision != epoch) return;
          await captions.select(null);
          if (!mounted || revision != epoch) return;
        } else if (!matches) {
          _message('实测片长与上次不同，已从头播放。');
        }
        pendingStart = null;
        if (!matches || target.deferred) {
          position = matches ? target.targetMs : 0;
          captions.update(position, seeking: true);
          if (position != target.openMs) {
            _expectSeek(position);
            await _control(id, 'seek', {'positionMs': position});
          }
          if (!mounted || revision != epoch) return;
          if ((target.deferred || fallbackIndex != null) && !paused && foreground && !preparingCaptions) {
            await _control(id, 'play');
          }
          return;
        }
      }
      final wasPlaying = playing, wasEnded = ended;
      final isBuffering = state['buffering'] == true;
      setState(() {
        audioTracks = (state['audioTracks'] as List? ?? []).cast<Map>();
        textTracks = (state['textTracks'] as List? ?? []).cast<Map>();
        aspect = (state['aspect'] as num? ?? 16 / 9).toDouble().clamp(.1, 10.0);
        if (route.hls && (state['width'] ?? 0) > 0 && (state['height'] ?? 0) > 0) {
          hlsSize = (state['width'] as int, state['height'] as int);
        }
        playing = state['playing'] == true;
        ended = state['ended'] == true;
        if (wasEnded && !ended) savedEnd = false;
        buffering = isBuffering;
        if (length > 0) duration = length;
        buffered = state['bufferedMs'] ?? 0;
        if (!buffering &&
            (playing || ended || length > 0 || preparingCaptions && state['frameReady'] == true)) {
          started = true;
          hadFrame = true;
          if (foreground && !preparingCaptions) paused = !playing && !ended;
        }
        final actual = state['positionMs'] as int?;
        if (started && actual != null) {
          // A queued BT seek may still report the old clock for several polls.
          // Further jumps must start from the user's latest target.
          if (seekingTo == null ||
              ended ||
              (actual - seekingTo!).abs() <= 1000 ||
              !buffering && seekAge.elapsedMilliseconds >= 2000) {
            seekingTo = null;
            position = actual;
          }
        }
        if (ended || wasPlaying && !playing && !buffering) controls = true;
      });
      if (route.provider == 'BT' && started && isBuffering && !paused && foreground && !ended) {
        if (!btStall.isRunning) btStall.start();
        if (btStall.elapsed >= const Duration(seconds: 90)) {
          _failPlayback('长时间没有新画面。', retryable: true);
          return;
        }
      } else {
        btStall
          ..stop()
          ..reset();
      }
      if (foreground &&
          transfer != null &&
          btInfo['stream'] == stream &&
          mobileBtVerified(route, state, btInfo)) {
        btVerified = true;
        if (!route.measured) {
          // Keep real dimensions locally for switching back during this showing.
          choices.routes[index] = route.copyWith(
            width: state['width'],
            height: state['height'],
            durationSeconds: (length / 1000).round(),
            tier: videoTier(state['width'], state['height']),
            measured: true,
          );
        }
      }
      _updateDetails(state);
      captions.update(position, paused: !playing && !buffering);
      if (!initializedCaptions && started && !buffering && !ended && seekingTo == null) {
        initializedCaptions = true;
        if (preparingCaptions) {
          // Only hold the initial frame. A slow file or API may finish in the background.
          await _initializeCaptions().timeout(const Duration(milliseconds: 2500), onTimeout: () {});
          if (!mounted || revision != epoch) return;
          setState(() => preparingCaptions = false);
          if (foreground && !paused) {
            captions.update(position);
            await _control(id, 'play');
          }
          if (!mounted || revision != epoch) return;
        } else {
          unawaited(_initializeCaptions());
        }
      } else if (restoreTrack != null && started && !buffering && !ended) {
        final track = restoreTrack!.match(textTracks);
        restoreTrack = null;
        if (track == null) {
          await captions.select(null);
          if (mounted && revision == epoch) _message('视频自带的字幕没有唯一匹配项，请重新选择。');
        } else {
          await _selectEmbedded(track);
        }
        if (!mounted || revision != epoch) return;
      } else if (embedded && !embeddedTrack!.image && seekingTo == null) {
        final selected = textTracks.any((t) => t['id'] == embeddedTrack!.id && t['selected'] == true);
        final start = state['subtitleStartMs'] as int? ?? 0;
        final end = state['subtitleEndMs'] as int? ?? 0;
        captions.updateEmbedded(selected ? state['subtitle'] ?? '' : '', start, end);
        if (selected && captions.translating && !ended) unawaited(_readAhead(id));
      }
      if (ended && transfer != null) {
        ticker?.cancel();
        unawaited(_closeSource(normal: true));
      }
      if (playing && !wasPlaying && controls) _show();
      if (ended && !wasEnded) {
        _save(syncAfterSave: true);
      } else if (!playing && wasPlaying || (position - savedAt).abs() > 10000) {
        _save();
      }
    } on WorkerProblem catch (e) {
      if (mounted && epoch == revision) _failPlayback(e.message);
    } on PlatformException catch (e) {
      if (mounted && epoch == revision) _failPlayback(e.message ?? '播放中断，请重试。');
    } finally {
      if (epoch == revision) busy = false;
    }
  }

  void _failPlayback(String message, {bool retryable = false}) {
    if (retryable && foreground && route.provider == 'BT' && started && !ended && !retriedBt) {
      retriedBt = true;
      unawaited(_open(index, seekTo: position, automaticRetry: true));
      return;
    }
    ++epoch;
    ticker?.cancel();
    preparingCaptions = false;
    captions.cancelTranslation();
    if (texture != null) {
      _save();
      unawaited(_close(texture!));
      texture = null;
    }
    unawaited(_closeSource());
    setState(() {
      playing = buffering = false;
      error = message;
      controls = true;
    });
  }

  Future<void> _control(int id, String name, [Map<String, Object> args = const {}]) async {
    if (name == 'seek') {
      if (relay case final active?) RustRelay.prefetch(active, enabled: foreground);
      if (Platform.isIOS && transfer != null) {
        final revision = seekRevision, generation = epoch;
        final arm = await transfer!.call('btSeekArm', {'stream': stream});
        if (!mounted || id != texture || revision != seekRevision || generation != epoch) return;
        if (arm['ticket'] case final int ticket) args = {...args, 'ticket': ticket};
      }
    }
    if (android case final player?) {
      await player.control(id, name, args);
    } else {
      await bridge.invokeMethod<void>(name, {'textureId': id, ...args});
    }
  }

  Future<void> _call(String name, [Map<String, Object> args = const {}]) async {
    final id = texture;
    if (id == null) return;
    try {
      await _control(id, name, args);
      // Speed is local. Let the regular ticker refresh playback and BT stats.
      if (name != 'speed' && mounted && id == texture) await _poll();
    } on WorkerProblem catch (e) {
      if (mounted && id == texture) _failPlayback(e.message);
    } on PlatformException catch (e) {
      if (mounted && id == texture) _message(e.message ?? '播放器操作失败。');
    }
  }

  void _show() {
    if (!mounted) return;
    if (!controls) setState(() => controls = true);
    hide?.cancel();
    hide = Timer(const Duration(seconds: 3), () {
      if (mounted && !menu && playing && preview == null && error.isEmpty) setState(() => controls = false);
    });
  }

  void _expectSeek(int value) {
    ++seekRevision;
    lastCaptionRead = null;
    seekingTo = value;
    seekAge
      ..reset()
      ..start();
  }

  void _seek(int value) {
    if (duration < 1) return;
    if (ended && route.provider == 'BT') {
      unawaited(_open(index, seekTo: value.clamp(0, duration)));
      return;
    }
    setState(() {
      pendingStart = null;
      position = value.clamp(0, duration);
      _expectSeek(position);
      preview = null;
    });
    captions.update(position, seeking: true);
    if (controls) _show();
    unawaited(_call('seek', {'positionMs': position}));
  }

  void _toggle() {
    _show();
    if (ended && route.provider == 'BT') {
      unawaited(_open(index));
      return;
    }
    unawaited(_call(playing ? 'pause' : 'play'));
  }

  void _hold(bool active) {
    if (active == holding.value || active && !playing) return;
    holding.value = active;
    if (speed != 2) unawaited(_call('speed', {'speed': active ? 2.0 : speed}));
  }

  Future<void> _adjustLevel(bool screen, double delta) async {
    final id = texture;
    if (id == null) return;
    try {
      final level = !screen && android != null
          ? await android!.adjustVolume(id, delta)
          : (await bridge.invokeMethod<double>(screen ? 'brightness' : 'volume', {
              'textureId': id,
              'delta': delta,
            }))!;
      if (!mounted || id != texture) return;
      setState(() {
        if (screen) {
          brightness = level;
        } else {
          volume = level;
        }
        hint = '${screen ? '亮度' : '音量'}  ${(level * 100).round()}%';
      });
      clearHint?.cancel();
      clearHint = Timer(const Duration(milliseconds: 650), () => setState(() => hint = ''));
    } on PlatformException catch (e) {
      if (mounted && id == texture) _message(e.message ?? '调节失败。');
    }
  }

  double _sideWidth(Size size) => (size.width * .56).clamp(230, 320);

  Future<T?> _sheet<T>(String title, List<Widget> children, {bool subtitles = false}) async {
    _hold(false);
    hide?.cancel();
    setState(() => menu = true);
    final value = await showGeneralDialog<T>(
      context: context,
      barrierLabel: '关闭',
      barrierDismissible: true,
      barrierColor: const Color(0x44000000),
      transitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (context, animation, _) {
        final size = MediaQuery.sizeOf(context);
        final side = size.width > size.height;
        return Align(
          alignment: side ? Alignment.centerRight : Alignment.bottomCenter,
          child: SlideTransition(
            position: Tween(
              begin: side ? const Offset(.12, 0) : const Offset(0, .12),
              end: Offset.zero,
            ).animate(animation.drive(CurveTween(curve: Curves.easeOutCubic))),
            child: Theme(
              data: magazineTheme(false),
              child: Material(
                color: const Color(0xf2111110),
                borderRadius: subtitles && !side
                    ? const BorderRadius.vertical(top: Radius.circular(22))
                    : null,
                clipBehavior: subtitles ? Clip.antiAlias : Clip.none,
                child: SafeArea(
                  top: side || !subtitles,
                  left: !side,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: side ? _sideWidth(size) : (subtitles ? 560 : size.width),
                      maxHeight: side ? size.height : size.height * (subtitles ? .82 : .68),
                    ),
                    child: Column(
                      mainAxisSize: side ? MainAxisSize.max : MainAxisSize.min,
                      children: [
                        Padding(
                          padding: EdgeInsets.fromLTRB(18, subtitles && !side ? 10 : 5, 6, 4),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  title,
                                  style: headline(19, color: paper),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              _button('关闭', Icons.close_rounded, () => Navigator.pop(context)),
                            ],
                          ),
                        ),
                        Flexible(
                          child: ListView(
                            shrinkWrap: true,
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                            children: children,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    if (!mounted) return null;
    if (landscape) _applyBars(true);
    setState(() => menu = false);
    _show();
    return value;
  }

  Future<void> _rate() async {
    await _sheet<void>('播放速度', [
      StatefulBuilder(
        builder: (context, update) {
          void change(double next) {
            setState(() => speed = next);
            update(() {});
            unawaited(_call('speed', {'speed': speed}));
          }

          return Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _button('减速', Icons.remove, speed > .5 ? () => change(speed - .25) : null),
                  Flexible(
                    child: Text(_speedText(speed), style: headline(21, color: paper)),
                  ),
                  _button('加速', Icons.add, speed < 3 ? () => change(speed + .25) : null),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                alignment: WrapAlignment.center,
                children: [
                  for (final rate in [.5, 1.0, 1.5, 2.0])
                    _label(_speedText(rate), () => change(rate), active: rate == speed),
                ],
              ),
            ],
          );
        },
      ),
    ]);
  }

  Future<void> _picture() async {
    void skip(int delta) {
      Navigator.pop(context);
      _seek(position + delta);
    }

    final selected = await _sheet<bool>('画面', [
      ActionRow('原比例', chosen: !fill, onTap: () => Navigator.pop(context, false)),
      ActionRow('铺满裁切', chosen: fill, onTap: () => Navigator.pop(context, true)),
      if (duration > 0)
        Row(
          children: [
            const SizedBox(width: 14),
            const Expanded(
              child: Text('快速定位', style: TextStyle(color: paper)),
            ),
            _button('后退 10 秒', Icons.replay_10_rounded, () => skip(-10000)),
            _button('前进 10 秒', Icons.forward_10_rounded, () => skip(10000)),
          ],
        ),
    ]);
    if (selected != null) setState(() => fill = selected);
  }

  String _speedText(double rate) => '${rate == rate.toInt() ? rate.toInt() : rate}×';

  Future<void> _downloadCurrent() {
    final source = route;
    final size = hlsSize;
    return startMobileDownload(
      context,
      widget.library,
      widget.film,
      size == null
          ? source
          : source.copyWith(
              width: size.$1,
              height: size.$2,
              measured: true,
              durationSeconds: (duration / 1000).round(),
            ),
      version: choices.versions[index],
    );
  }

  Future<void> _routes() async {
    final revision = epoch;
    final next = await _sheet<int>('画质与线路', [
      _MobileRoutePicker(widget.library, widget.film, choices, index),
    ]);
    if (!mounted || next == null || next == index || revision != epoch) return;
    final source = choices.routes[next];
    final reference = duration > 0 ? (duration / 1000).round() : route.durationSeconds;
    final restart =
        !ended &&
        position > 0 &&
        source.durationSeconds > 0 &&
        (!sameRendition(reference, source.durationSeconds) || position >= source.durationSeconds * 1000);
    if (restart) {
      final accepted = await _confirmSwitch();
      if (!mounted || !accepted || revision != epoch) return;
    }
    await _open(next, restart: restart);
  }

  Future<bool> _confirmSwitch() async =>
      await _sheet<bool>('从头播放新版本？', [
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          child: Text('两个版本的剪辑可能不同，切换后会从头播放。', style: TextStyle(color: paper, height: 1.5)),
        ),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            _label('取消', () => Navigator.pop(context, false)),
            _label('切换版本', () => Navigator.pop(context, true), active: true),
          ],
        ),
      ]) ==
      true;

  void _updateDetails(Message state) {
    final width = state['width'] ?? 0, height = state['height'] ?? 0;
    final recovery = state['recovery'] as num? ?? 0;
    final seconds = ((buffered - position).clamp(0, duration) / 1000).toStringAsFixed(1);
    details.value = [
      route.provider == 'BT'
          ? 'BT'
          : route.local || route.url.startsWith('imports/')
          ? '本地文件'
          : route.hls
          ? 'HLS'
          : 'HTTPS',
      if (width > 0 && height > 0) '实测 $width × $height',
      if (duration > 0) '片长 ${mobileTime(duration)}   ·   ${_speedText(speed)}',
      '已缓冲 $seconds 秒${recovery > 0 ? '   ·   恢复目标 ${recovery.toStringAsFixed(1)} 秒' : ''}',
      if (transfer != null) mobileTransferDetails(btInfo, duration, holding.value ? 2 : speed),
    ].join('\n');
  }

  Future<void> _info() => _sheet<void>('播放信息', [
    Padding(
      padding: const EdgeInsets.all(10),
      child: ValueListenableBuilder(
        valueListenable: details,
        builder: (_, text, _) => Text(
          text.isEmpty ? '等待读数' : text,
          style: const TextStyle(color: paper, fontSize: 14, height: 1.8),
        ),
      ),
    ),
  ]);

  Future<void> _capture() async {
    final id = texture, revision = epoch;
    if (id == null || capturing || ended || buffering || preview != null || seekingTo != null) return;
    final library = widget.library;
    final frame = Frame.capture(widget.film, position / 1000, duration / 1000);
    setState(() => capturing = true);
    try {
      await captureMobileFrame(library.paths, frame, (path) async {
        if (!mounted || revision != epoch || !foreground || buffering || ended) {
          throw const FileSystemException();
        }
        await _control(id, 'capture', {'path': path});
      });
      if (library.profile.remember) {
        library.profile.mark(frame);
        try {
          await library.profile.save();
        } on Exception {
          _message('已保存原画，留影记录保存失败。');
          return;
        }
      }
      _message('原画已保存 · ${frame.name}');
    } on Exception {
      if (mounted && revision == epoch) _message('未能保存留影，请在画面就绪后重试。');
    } finally {
      if (mounted) setState(() => capturing = false);
    }
  }

  Future<void> _audio() async {
    final revision = epoch;
    final id = await _sheet<String>('音轨', [
      for (final track in audioTracks)
        ActionRow(
          track['label'],
          chosen: track['selected'] == true,
          onTap: () => Navigator.pop(context, track['id']),
        ),
    ]);
    if (!mounted || revision != epoch || id == null) return;
    await _call('audio', {'id': id});
  }

  Future<void> _initializeCaptions() async {
    final generation = ++captionRevision, revision = epoch;
    final sid = await captions.initializeWithEmbedded(textTracks);
    if (!mounted || revision != epoch || generation != captionRevision) return;
    if (sid != null) {
      final track = textTracks.where((t) => t['id'] == sid && t['image'] != true).firstOrNull;
      if (track != null) await _selectEmbedded(MobileSubtitleTrack(track), initialized: true);
    }
    if (mounted && revision == epoch && preparingCaptions) await captions.waitForLead();
  }

  Future<void> _readAhead(int id) async {
    final at = position - delayMs;
    if (lastCaptionRead != null && (at - lastCaptionRead!).abs() < 1500) return;
    lastCaptionRead = at;
    final revision = captionRevision, seek = seekRevision;
    final smart = captions.mode == TranslationMode.smart;
    bool current() => mounted && id == texture && revision == captionRevision && seek == seekRevision;
    try {
      final rows = android == null
          ? await bridge.invokeListMethod<Map>('subtitleCues', {
              'textureId': id,
              'positionMs': at,
              'smart': smart,
            })
          : await android!.subtitleCues(id, at, smart);
      if (!current() || rows == null) return;
      captions.prefetchEmbedded([
        for (final row in rows)
          (
            start: ((row['start'] as num) * 1000).round(),
            end: ((row['end'] as num) * 1000).round(),
            text: row['text'] as String,
          ),
      ]);
    } on PlatformException {
      if (current()) _message('无法提前读取视频字幕，将按当前对白翻译。');
    }
  }

  Future<void> _selectEmbedded(MobileSubtitleTrack track, {bool initialized = false}) async {
    final id = texture, revision = epoch;
    if (id == null) return;
    final generation = ++captionRevision;
    bool current() => mounted && revision == epoch && generation == captionRevision;
    setState(() => embeddedTrack = null);
    try {
      captions.delayMs = delayMs;
      if (!initialized) {
        await captions.selectEmbedded(translate: false, image: track.image);
      }
      if (!current()) return;
      await _control(id, 'subtitleDelay', {'seconds': delayMs / 1000});
      if (!current()) return;
      await _control(id, 'subtitle', {'id': track.id});
      if (!current()) return;
      setState(() => embeddedTrack = track);
      lastCaptionRead = null;
      if (captions.translating && !track.image) await _readAhead(id);
      if (!current()) return;
      await _poll();
    } on PlatformException {
      if (!current()) return;
      await captions.select(null);
      if (current()) _message('无法选择该字幕轨。');
    }
  }

  String get _delayText => '${(delayMs / 1000).toStringAsFixed(1)} 秒';

  Future<void> _timing() async {
    final id = texture, revision = epoch;
    if (id == null) return;
    var changing = false;
    await _sheet<void>('字幕延迟', [
      StatefulBuilder(
        builder: (context, update) {
          Future<void> change(int shift) async {
            if (changing || !mounted || revision != epoch) return;
            final ms = shift == 0 ? 0 : (delayMs + shift).clamp(-600000, 600000);
            changing = true;
            try {
              if (embedded) await _control(id, 'subtitleDelay', {'seconds': ms / 1000});
              if (!mounted || revision != epoch) return;
              delayMs = ms;
              captions.delayMs = ms;
              lastCaptionRead = null;
              if (context.mounted) update(() {});
            } on PlatformException {
              if (mounted && revision == epoch) _message('无法调整字幕时间。');
            } finally {
              changing = false;
            }
          }

          return Column(
            children: [
              Text(_delayText, style: headline(20, color: paper)),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                alignment: WrapAlignment.center,
                children: [
                  for (final shift in [-5000, -500, 0, 500, 5000])
                    Pill(
                      shift == 0 ? '归零' : '${shift > 0 ? '+' : ''}${shift / 1000} 秒',
                      shift == 0 && delayMs == 0,
                      () => change(shift),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    ]);
  }

  Future<void> _subtitles() async {
    final revision = epoch;
    final native = textTracks, files = captions.tracks;
    final image = embeddedTrack?.image == true;
    final choice = await _sheet<String>('字幕', [
      ListenableBuilder(
        listenable: captions,
        builder: (context, _) => SubtitleControls(
          tracks: [
            for (final (i, track) in files.indexed)
              (
                label: track.label.isNotEmpty ? track.label : '字幕 ${i + 1}',
                source: track.url.startsWith('memory:') ? '文件导入' : '片源提供',
                selected: track == captions.selectedTrack,
                select: () => Navigator.pop(context, 'file:$i'),
              ),
            for (final track in native)
              (
                label: track['label'] as String,
                source: track['image'] == true ? '图片字幕' : '视频自带',
                selected: embedded && track['id'] == embeddedTrack!.id,
                select: () => Navigator.pop(context, 'native:${track['id']}'),
              ),
          ],
          turnOff: () => Navigator.pop(context, 'off'),
          importFile: () => Navigator.pop(context, 'pick'),
          delay: delayMs / 1000,
          adjustDelay: () => Navigator.pop(context, 'timing'),
          mode: captions.mode,
          chooseMode: (mode) {
            lastCaptionRead = null;
            captions.setMode(mode);
          },
          api: captions.apiName,
          chooseApi: () async {
            await captions.chooseApi(context);
            if (mounted && landscape) _applyBars(true);
          },
          translationEnabled: captions.translationEnabled,
          setTranslationEnabled: (enabled) {
            lastCaptionRead = null;
            unawaited(captions.setTranslationEnabled(enabled));
          },
          status: captions.status,
          image: image,
          export: captions.output == null ? null : () => Navigator.pop(context, 'export'),
        ),
      ),
    ], subtitles: true);
    if (!mounted || choice == null || revision != epoch) return;
    if (choice == 'timing') return _timing();
    if (choice == 'export') return _exportCaptions();
    ++captionRevision;
    if (choice.startsWith('native:')) {
      final track = native.firstWhere((track) => track['id'] == choice.substring(7));
      await _selectEmbedded(MobileSubtitleTrack(track));
      return;
    }
    try {
      if (choice == 'pick') {
        final file = await mobileMedia.invokeMapMethod<String, dynamic>('subtitleFile');
        if (!mounted || revision != epoch || file == null) return;
        final text = utf8.decode(file['data'] as Uint8List);
        await captions.addExternal(file['name'] as String, text);
      } else {
        await captions.select(choice == 'off' ? null : files[int.parse(choice.substring(5))]);
      }
      if (!mounted || revision != epoch || texture == null) return;
      await _control(texture!, 'subtitle', {'id': ''});
      if (!mounted || revision != epoch) return;
      captions.delayMs = delayMs;
      setState(() => embeddedTrack = null);
    } on PlatformException {
      if (mounted && revision == epoch) _message('字幕操作失败，请重新选择。');
    } on FormatException {
      _message('读取字幕失败，请选择 UTF-8 编码的字幕文件。');
    }
  }

  Future<void> _exportCaptions() async {
    final file = captions.output;
    if (file == null) return;
    try {
      final text = await file.readAsString();
      if (!mounted || captions.output != file) return;
      final saved = await widget.library.channel.invokeMethod<bool>('saveSubtitle', {'text': text});
      if (mounted && saved == true) _message('已导出精译字幕。');
    } on FileSystemException {
      _message('无法读取已精译的字幕文件。');
    } on PlatformException {
      _message('字幕导出失败，请重新选择保存位置。');
    }
  }

  Widget _button(String label, IconData icon, VoidCallback? tap, {Color color = paper, double size = 22}) {
    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        enabled: tap != null,
        child: InkWell(
          onTap: tap,
          child: SizedBox.square(
            dimension: 44,
            child: Icon(icon, size: size, color: tap == null ? paper.withValues(alpha: .3) : color),
          ),
        ),
      ),
    );
  }

  Widget _label(String text, VoidCallback tap, {bool active = false}) => InkWell(
    onTap: tap,
    child: ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 44, maxWidth: 60, minHeight: 44),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7),
        child: Center(
          widthFactor: 1,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              text,
              style: TextStyle(color: active ? flame : paper, fontWeight: FontWeight.w600, fontSize: 14),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _header(bool compact) => DecoratedBox(
    decoration: const BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xa6000000), Colors.transparent],
      ),
    ),
    child: SafeArea(
      bottom: false,
      minimum: const EdgeInsets.symmetric(horizontal: 6),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          children: [
            _button('返回', Icons.arrow_back_rounded, () => Navigator.maybePop(context)),
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      widget.film.title,
                      style: headline(17, color: paper),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (route.provider == 'BT') ...[
                    const SizedBox(width: 8),
                    const Text(
                      'BT',
                      style: TextStyle(color: flame, fontSize: 10, fontWeight: FontWeight.w700),
                    ),
                  ],
                ],
              ),
            ),
            if (compact && ready && audioTracks.isNotEmpty) _button('音轨', Icons.graphic_eq_rounded, _audio),
            if (ready && !(widget.film.isEpisode && route.provider == 'BT'))
              ListenableBuilder(
                listenable: widget.library.downloads,
                builder: (_, _) {
                  if (widget.library.downloads.active) {
                    return _button(
                      '下载进度',
                      Icons.downloading_rounded,
                      () => showMobileDownloadStatus(context, widget.library),
                    );
                  }
                  if (isMobileLocalMovie(route)) return _button('已在本机', Icons.download_done_outlined, null);
                  return _button('下载', Icons.download_outlined, _downloadCurrent);
                },
              ),
            if (ready && !ended)
              _button('留影', Icons.photo_camera_outlined, capturing || buffering ? null : _capture),
            if (ready || route.provider == 'BT') _button('播放信息', Icons.info_outline_rounded, _info),
            if (ready) _label('画面', _picture, active: fill),
          ],
        ),
      ),
    ),
  );

  Widget _timeline(int value) => SizedBox(
    height: 32,
    child: SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackShape: const RoundedRectSliderTrackShape(),
        trackHeight: 2.5,
        activeTrackColor: flame,
        inactiveTrackColor: paper.withValues(alpha: .26),
        secondaryActiveTrackColor: paper.withValues(alpha: .5),
        thumbColor: flame,
        thumbShape: const _TimelineThumb(),
        overlayColor: flame.withValues(alpha: .12),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
      ),
      child: Slider(
        value: value.toDouble(),
        max: duration.toDouble(),
        secondaryTrackValue: buffered.clamp(0, duration).toDouble(),
        onChangeStart: (_) => hide?.cancel(),
        onChanged: (v) => setState(() => preview = v.round()),
        onChangeEnd: (v) => _seek(v.round()),
        semanticFormatterCallback: (v) => mobileTime(v.round()),
      ),
    ),
  );

  Widget _bar(bool compact) {
    final value = (preview ?? position).clamp(0, duration);
    const timeStyle = TextStyle(
      color: paper,
      fontSize: 12,
      fontWeight: FontWeight.w600,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.transparent, Color(0xb8000000)],
        ),
      ),
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.symmetric(horizontal: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (ready && duration > 0) _timeline(value),
            Row(
              children: [
                if (ready)
                  _button(
                    ended
                        ? '重新播放'
                        : playing
                        ? '暂停'
                        : '播放',
                    ended
                        ? Icons.replay_rounded
                        : playing
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                    _toggle,
                    size: 28,
                  ),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: ready && duration > 0
                        ? FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text.rich(
                              TextSpan(
                                text: mobileTime(value),
                                style: timeStyle,
                                children: [
                                  TextSpan(
                                    text: ' / ${mobileTime(duration)}',
                                    style: TextStyle(color: paper.withValues(alpha: .72)),
                                  ),
                                ],
                              ),
                            ),
                          )
                        : null,
                  ),
                ),
                if (ready) ...[
                  ListenableBuilder(
                    listenable: captions,
                    builder: (_, _) => _button(
                      '字幕',
                      Icons.closed_caption_outlined,
                      _subtitles,
                      color: captions.selectedTrack != null || embedded ? flame : paper,
                    ),
                  ),
                  if (!compact && audioTracks.isNotEmpty) _button('音轨', Icons.graphic_eq_rounded, _audio),
                ],
                if (error.isEmpty && (ready || choices.routes.length > 1 || route.provider == 'BT'))
                  _label(
                    route.provider == 'BT'
                        ? '版本'
                        : route.quality.isEmpty
                        ? '画质'
                        : route.quality,
                    _routes,
                  ),
                if (ready) _label(_speedText(speed), _rate),
                if (!landscape && !forcedLandscape)
                  _button('全屏', Icons.fullscreen_rounded, () => _forceLandscape(true), size: 25),
              ],
            ),
          ],
        ),
      ),
    );
  }

  bool get _offerBtRetry {
    if (started || stream != null || transfer == null || error.isNotEmpty) return false;
    return BtStats.parse(btInfo).canRetryDiscovery;
  }

  Widget _status(bool offerRetry) {
    final failed = error.isNotEmpty;
    final notice = preview != null ? '${mobileTime(preview!)}  /  ${mobileTime(duration)}' : hint;
    if (notice.isNotEmpty && !failed) {
      return DecoratedBox(
        decoration: BoxDecoration(color: const Color(0xbb111110), borderRadius: BorderRadius.circular(5)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
          child: Text(notice, style: headline(18, color: paper)),
        ),
      );
    }
    if (!failed && !buffering && !preparingCaptions && !ended) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 8),
      child: SingleChildScrollView(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if ((buffering || preparingCaptions) && !failed && !offerRetry) ...[
                const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(color: flame, strokeWidth: 2),
                ),
                const SizedBox(height: 10),
              ],
              Text(
                failed
                    ? hadFrame
                          ? '播放中断'
                          : '这条线路没有打开'
                    : ended
                    ? '放映结束'
                    : preparingCaptions && started
                    ? '正在准备字幕'
                    : started
                    ? '正在缓冲'
                    : offerRetry
                    ? '暂未找到节点'
                    : '准备放映',
                textAlign: TextAlign.center,
                style: headline(19, color: paper),
              ),
              if (failed || stats.isNotEmpty) ...[
                const SizedBox(height: 7),
                Text(
                  failed ? error : stats,
                  style: TextStyle(
                    color: failed ? flame : paper.withValues(alpha: .72),
                    fontSize: 13,
                    height: 1.5,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
              if (failed || offerRetry) ...[
                const SizedBox(height: 15),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 8,
                  children: [
                    FilledButton(
                      onPressed: () => _open(index),
                      style: FilledButton.styleFrom(backgroundColor: paper, foregroundColor: background),
                      child: const Text('重试'),
                    ),
                    if (choices.routes.length > 1 || !widget.film.personal)
                      TextButton(
                        onPressed: _routes,
                        style: TextButton.styleFrom(foregroundColor: paper),
                        child: const Text('切换线路'),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _holdNotice(MediaQueryData media, double letterbox, bool show) {
    const style = TextStyle(fontSize: 14, height: 1.25, fontWeight: FontWeight.w600, color: paper);
    const padding = EdgeInsets.symmetric(horizontal: 12, vertical: 5);
    final height = media.textScaler.scale(style.fontSize!) * style.height! + padding.vertical;
    final toolbarInset = media.padding.top + (show ? 52 : 12);
    final top = max(toolbarInset, landscape ? 0.0 : letterbox - height - 12);
    return IgnorePointer(
      child: Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: EdgeInsets.only(top: top),
          child: const DecoratedBox(
            decoration: ShapeDecoration(color: Color(0xb3111110), shape: StadiumBorder()),
            child: Padding(
              padding: padding,
              child: Text('2×  快进中', style: style),
            ),
          ),
        ),
      ),
    );
  }

  Widget _caption(bool show, double letterbox) {
    final media = MediaQuery.of(context);
    final pictureInset = letterbox - media.padding.bottom + 12;
    final toolbarInset = show ? 80.0 : 16.0;
    return SafeArea(
      top: false,
      minimum: EdgeInsets.symmetric(horizontal: max(media.padding.left, media.padding.right)),
      child: Align(
        alignment: Alignment.bottomCenter,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            0,
            20 + (menu && landscape ? _sideWidth(media.size) : 0),
            pictureInset > toolbarInset ? pictureInset : toolbarInset,
          ),
          child: ListenableBuilder(
            listenable: captions,
            builder: (context, _) {
              if (embeddedTrack?.image == true || restoreTrack != null) return const SizedBox.shrink();
              final line = captions.text;
              if (line.isEmpty || error.isNotEmpty || preview != null || seekingTo != null || !started) {
                return const SizedBox.shrink();
              }
              if (captions.original.isNotEmpty) {
                return TranslatedCaption(text: line, original: captions.original, landscape: landscape);
              }
              return Text(
                line,
                textAlign: TextAlign.center,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: landscape ? 20 : 17,
                  height: 1.36,
                  fontWeight: FontWeight.w600,
                  color: paper,
                  shadows: const [
                    Shadow(color: Colors.black, blurRadius: 5),
                    Shadow(color: Colors.black, blurRadius: 3),
                  ],
                  backgroundColor: Colors.black.withValues(alpha: .38),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _surface(Size size) {
    final canSeek = ready && duration > 0;
    return Listener(
      onPointerCancel: (_) {
        _hold(false);
        if (preview != null) {
          setState(() => preview = null);
          if (controls) _show();
        }
      },
      child: GestureDetector(
        key: const ValueKey('player-surface'),
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        onTap: () {
          if (controls && started) {
            hide?.cancel();
            setState(() => controls = false);
          } else {
            _show();
          }
        },
        onDoubleTap: ready ? _toggle : null,
        onLongPressStart: (_) => _hold(true),
        onLongPressEnd: (_) => _hold(false),
        onHorizontalDragStart: canSeek
            ? (_) {
                hide?.cancel();
                drag = position.toDouble();
              }
            : null,
        onHorizontalDragUpdate: canSeek
            ? (d) {
                drag += d.delta.dx / size.width * duration.clamp(1, 120000);
                setState(() => preview = drag.round().clamp(0, duration));
              }
            : null,
        onHorizontalDragEnd: (_) {
          if (preview != null) _seek(preview!);
        },
        onVerticalDragStart: ready ? (d) => leftSide = d.localPosition.dx < size.width / 2 : null,
        onVerticalDragUpdate: ready ? (d) => _adjustLevel(leftSide, -d.delta.dy / (size.height * .7)) : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final compact = media.size.width - media.padding.horizontal < 370;
    final show = !menu && (controls || !started || error.isNotEmpty);
    final letterbox = fill ? 0.0 : (media.size.height - media.size.width / aspect) / 2;
    // Keep listening for late peers while the user decides whether to retry.
    final offerRetry = _offerBtRetry;
    return PopScope<void>(
      canPop: !forcedLandscape,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && forcedLandscape) _forceLandscape(false);
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle.light,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (texture != null && error.isEmpty)
                FittedBox(
                  fit: fill ? BoxFit.cover : BoxFit.contain,
                  clipBehavior: Clip.hardEdge,
                  child: SizedBox(
                    width: 1000 * aspect,
                    height: 1000,
                    child: RepaintBoundary(child: Texture(textureId: texture!)),
                  ),
                ),
              _surface(media.size),
              IgnorePointer(child: _caption(show, letterbox)),
              Column(
                children: [
                  if (show) _header(compact),
                  Expanded(
                    child: Center(
                      child: IgnorePointer(
                        ignoring: error.isEmpty && !offerRetry,
                        child: _status(offerRetry),
                      ),
                    ),
                  ),
                  if (show) _bar(compact),
                ],
              ),
              if (error.isEmpty && !ended && preview == null)
                ValueListenableBuilder<bool>(
                  valueListenable: holding,
                  builder: (_, active, _) =>
                      active ? _holdNotice(media, letterbox, show) : const SizedBox.shrink(),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class TranslatedCaption extends StatelessWidget {
  const TranslatedCaption({super.key, required this.text, required this.original, required this.landscape});

  final String text, original;
  final bool landscape;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      inherit: false,
      fontSize: landscape ? 17 : 16,
      fontWeight: FontWeight.w600,
      height: 1.2,
      color: const Color(0xfffffaf4),
      shadows: const [
        Shadow(color: Colors.black87, offset: Offset(-.6, -.6), blurRadius: 1),
        Shadow(color: Colors.black87, offset: Offset(.6, -.6), blurRadius: 1),
        Shadow(color: Colors.black87, offset: Offset(-.6, .6), blurRadius: 1),
        Shadow(color: Colors.black87, offset: Offset(.6, .6), blurRadius: 1),
        Shadow(color: Colors.black, offset: Offset(0, 1), blurRadius: 3),
      ],
    );
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 480),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 2,
        children: [
          Flexible(
            child: Text(
              text,
              textAlign: TextAlign.center,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
          Text(
            original,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: style.copyWith(
              fontSize: landscape ? 12 : 11.5,
              fontWeight: FontWeight.w400,
              color: const Color(0xffe0e7ed),
            ),
          ),
        ],
      ),
    );
  }
}

class _TimelineThumb extends SliderComponentShape {
  const _TimelineThumb();

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) => const Size(3, 11);

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    if (enableAnimation.value == 0) return;
    context.canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: center, width: 3, height: 11),
        const Radius.circular(2),
      ),
      Paint()..color = flame,
    );
  }
}
