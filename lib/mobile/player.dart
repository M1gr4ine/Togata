import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../catalog/domain_rules.dart';
import '../catalog/protection.dart';
import '../player/bt_protection.dart';
import '../player/bt_stats.dart';
import '../player/caption_project.dart' show TranslationMode;
import '../player/engine.dart' show PlaybackSnapshot;
import '../player/playback_diagnostics.dart';
import '../profile.dart' show Frame, HistorySource;
import '../sync/settings.dart' show syncPlayback;
import '../transport.dart';
import '../ui/bt_versions_panel.dart' show mobileBtPlaybackNotice;
import '../ui/buffering_label.dart';
import '../ui/cut_change_notice.dart';
import '../ui/episode_bt.dart';
import '../ui/playback_info.dart';
import '../ui/subtitle_controls.dart';
import '../ui/theme.dart';
import '../worker.dart';
import 'android_mpv.dart';
import 'auto_switch.dart';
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
  bool manualRoute = false,
  List<BtOption> versions = const [],
  int? networkRevision,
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
  final startNetwork = networkRevision ?? RustBt.networkRevision;
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => MobilePlayerPage(
        library: library,
        pip: Platform.isAndroid || Platform.isIOS ? const MethodChannel('app.togata/pip') : null,
        film: film,
        routes: routes,
        index: index,
        manualRoute: manualRoute,
        versions: versions,
        networkRevision: startNetwork,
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
    this.pip,
    this.index = 0,
    this.manualRoute = false,
    this.relayCommand,
    this.versions = const [],
    this.networkRevision,
    this.positionMs,
    this.previousDurationMs,
    super.key,
  });
  final MobileLibrary library;
  final MethodChannel? pip;
  final Film film;
  final List<MovieSource> routes;
  final List<BtOption> versions;
  final int? networkRevision;
  final int index;
  final bool manualRoute;
  final Message Function(String, Message)? relayCommand;

  /// An explicit time (including zero) bypasses the saved history lead-in.
  final int? positionMs, previousDurationMs;
  @override
  State<MobilePlayerPage> createState() => _MobilePlayerPageState();
}

class _HlsSeek {
  _HlsSeek(this.targetMs, this.durationMs, {this.reopened = false, this.audioLabel});

  static const toleranceMs = 1000;
  final int targetMs, durationMs;
  final bool reopened;
  final String? audioLabel;
  bool issued = false, audioRestored = false;
  bool? _matching;
  int _since = 0, _lastSample = 0, _firstPosition = 0;
  double _advance = 0;

  void reset() => _matching = null;

  bool? observe(int sample, int position, double rate, {required bool earlyEnd}) {
    const intervalMs = 240;
    if (sample - _lastSample > 2) reset();
    if (_matching == true) _advance += (sample - _lastSample) * intervalMs * rate;
    final offset = position - targetMs;
    final matches = !earlyEnd &&
        offset >= -toleranceMs &&
        offset <= toleranceMs + intervalMs * rate + (_matching == true ? _advance : 0);
    if (matches != _matching) {
      _matching = matches;
      _since = sample;
      _firstPosition = position;
      _advance = 0;
    }
    _lastSample = sample;
    // A ready clock can still revert after the first frame. Observe through several decoder polls.
    if (matches && sample - _since >= 4 && (rate == 0 || position > _firstPosition)) return true;
    if (!matches && sample - _since >= 6) return false;
    return null;
  }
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
  late bool _allowSwitch = !widget.manualRoute;
  String? _interruption;
  Timer? _switchTimeout;
  MovieSource get route => choices.routes[index];
  PlaybackCut _cut(int i) => PlaybackCut.of(choices.routes[i], option: choices.versions[i]);
  final details = ValueNotifier(0);
  bool _infoOpen = false;
  PlaybackSnapshot _sample = const PlaybackSnapshot();
  String? _errorCode, _fallbackError;
  Message btInfo = const {};
  bool btVerified = false, foreground = true, paused = false, capturing = false;
  bool hadFrame = false, retriedBt = false;
  final btStall = Stopwatch();
  int seekRevision = 0;
  int? seekingTo;
  final seekAge = Stopwatch();
  _HlsSeek? _hlsSeek;
  int _hlsDurationMs = 0;
  MobilePlaybackStart? pendingStart;
  MobilePlaybackStart? _resumeBookmark;
  MobileSubtitleTrack? embeddedTrack, restoreTrack;
  bool get embedded => embeddedTrack != null;
  int? texture, fallbackIndex;
  RustRelay? relay;
  MediaTransport? transfer;
  String? stream;
  Timer? ticker, hide, clearHint;
  Timer? _btExpiry;
  DateTime? _btDeadline;
  bool _btSuspended = false;
  bool _btNetworkChanged = false;
  late int _networkRevision;
  bool _locked = false;
  bool _pipAvailable = false, _pipEntering = false, _pipActive = false;
  ({bool auto, double aspect})? _pipConfig;
  bool get _autoPip => widget.library.profile.autoPip && playing && !menu && !ended;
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
    widget.pip?.setMethodCallHandler(_pipEvent);
    final profile = widget.library.profile;
    profile.activePlayers++;
    final previous = profile.last(widget.film);
    final saved = widget.positionMs == null && profile.remember ? previous?.resumeFor(_cut(index)) : null;
    final crossSource = saved != null && previous!.changesSource(route, option: choices.versions[index]);
    if (widget.positionMs == null && profile.remember && (previous?.resume ?? 0) > 0 && saved == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _message('与上次的版本标注不同，已从头播放。'));
    }
    position = widget.positionMs ?? ((saved?.position ?? 0) * 1000).round();
    duration = widget.previousDurationMs ?? ((saved?.duration ?? 0) * 1000).round();
    if (saved != null && position > 0 && (crossSource || route.hls || route.provider == 'BT')) {
      // Keep the original bookmark separate from the decoder clock used for retries.
      _resumeBookmark = MobilePlaybackStart(
        positionMs: position,
        previousMs: duration,
        nextSeconds: route.durationSeconds,
        crossSource: crossSource,
      );
    }
    unawaited(
      _open(index, saved: saved != null, crossSource: crossSource, startNetwork: widget.networkRevision),
    );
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

  Future<void> _syncPip() async {
    final channel = widget.pip, id = texture;
    if (channel == null || id == null || !started || !foreground || _pipActive) return;
    final config = (auto: _autoPip, aspect: aspect);
    final prepare = _pipConfig == null;
    if (!prepare && (!_pipAvailable || config == _pipConfig)) return;
    _pipConfig = config;
    final args = {'textureId': id, 'auto': config.auto, 'aspect': aspect};
    try {
      if (prepare) {
        final available = await channel.invokeMethod<bool>('prepare', args);
        if (!mounted || texture != id || available != true) return;
        setState(() => _pipAvailable = true);
        await _syncPip();
      } else {
        await channel.invokeMethod<void>('update', args);
      }
    } on PlatformException catch (e) {
      if (!mounted || texture != id) return;
      setState(() => _pipAvailable = false);
      _message(e.message ?? '系统小窗暂不可用。');
    }
  }

  Future<void> _enterPip({bool fromBack = false}) async {
    if (_pipEntering || _pipActive) return;
    final id = texture!;
    _hold(false);
    setState(() => _pipEntering = true);
    try {
      final entered = await widget.pip!.invokeMethod<bool>('enter', {'textureId': id, 'aspect': aspect});
      if (entered == true) return;
      if (mounted && id == texture) _message('无法开启小窗，请检查系统画中画权限。');
    } on PlatformException catch (e) {
      if (mounted && id == texture) _message(e.message ?? '无法开启小窗播放。');
    }
    if (!mounted || id != texture) return;
    setState(() => _pipEntering = false);
    if (fromBack) Navigator.pop(context);
  }

  Future<void> _pipEvent(MethodCall call) async {
    if (!mounted || call.arguments['textureId'] != texture) return;
    switch (call.method) {
      case 'started':
        final resume = _pipEntering && paused;
        setState(() {
          _pipEntering = false;
          _pipActive = true;
        });
        _resumeSession();
        if (resume) await _call('play');
      case 'stopped':
        setState(() => _pipEntering = _pipActive = false);
        if (call.arguments['background'] == true) {
          _backgroundSession();
        } else {
          _resumeSession();
          _show();
        }
      default:
        throw MissingPluginException();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (landscape) _applyBars(true);
      _resumeSession();
    } else if (state == AppLifecycleState.detached) {
      _backgroundSession();
      if (transfer != null) _releaseBackgroundBt();
    } else if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused) {
      _hold(false);
      _save();
      // Android sends inactive before PiP starts. iOS can also send paused
      // before AVKit confirms entry, then reports stopped if it was denied.
      if (_pipActive ||
          (_pipEntering || _pipAvailable && _autoPip) &&
              (state == AppLifecycleState.inactive || Platform.isIOS))
        return;
      _pipEntering = false;
      _backgroundSession(inactive: state == AppLifecycleState.inactive);
    }
  }

  void _resumeSession() {
    // A suspended iOS process may resume before its expired timer can run.
    if (_btDeadline case final deadline? when !DateTime.now().isBefore(deadline)) {
      _releaseBackgroundBt();
    }
    _btExpiry?.cancel();
    _btDeadline = null;
    if (!foreground && relay != null) RustRelay.prefetch(relay!, enabled: true);
    foreground = true;
    unawaited(_poll());
  }

  void _backgroundSession({bool inactive = false}) {
    if (foreground) {
      foreground = false;
      if (_interruption != null) _failPlayback('已退出前台，自动换线已停止。');
      _hlsSeek?.reset();
      if (relay != null) RustRelay.prefetch(relay!, enabled: false);
      if (texture != null) unawaited(_call('pause'));
      btStall.stop();
    }
    // Opening the notification shade loses focus without leaving the app.
    if (inactive || transfer == null || _btDeadline != null) return;
    if (texture == null) {
      _releaseBackgroundBt();
      return;
    }
    const limit = Duration(minutes: 2);
    _btDeadline = DateTime.now().add(limit);
    _btExpiry = Timer(limit, _releaseBackgroundBt);
  }

  void _releaseBackgroundBt() {
    ++epoch;
    ticker?.cancel();
    captions.cancelTranslation();
    if (texture case final id?) unawaited(_close(id));
    unawaited(_closeSource());
    setState(() {
      texture = null;
      _pipAvailable = _pipActive = _pipEntering = _locked = false;
      _btSuspended = controls = true;
      playing = buffering = preparingCaptions = false;
      btInfo = const {};
      stats = '';
      _sample = PlaybackSnapshot(
        position: position / 1000,
        duration: duration / 1000,
        paused: true,
        speed: speed,
      );
      details.value++;
    });
  }

  void _save({bool syncAfterSave = false}) {
    final library = widget.library;
    final profile = library.profile;
    if (!profile.remember) return;
    final inLeadIn = position < (_resumeBookmark?.targetMs ?? 0);
    if (_hlsSeek == null && started && (ended ? !savedEnd : position >= 1000 && !inLeadIn)) {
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
    _btExpiry?.cancel();
    _btDeadline = null;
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
    widget.library.profile.activePlayers--;
    ticker?.cancel();
    _switchTimeout?.cancel();
    hide?.cancel();
    clearHint?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.pip?.setMethodCallHandler(null);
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
            margin: EdgeInsets.fromLTRB(14, 0, 14, landscape ? 96 : 92),
            content: Text(text, maxLines: 3, overflow: TextOverflow.ellipsis),
          ),
        );
  }

  Future<Uint8List?> _manifest(BtOption version, int revision) async {
    final library = widget.library;
    try {
      final catalog = await library.torrents();
      if (!mounted || epoch != revision) return null;
      library.profile.requireBtAllowed();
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
    details.value++;
    setState(() => stats = BtStats.mobileStartup(btInfo));
  }

  Future<void> _open(
    int next, {
    int? seekTo,
    bool saved = false,
    bool crossSource = false,
    bool restart = false,
    bool automaticRetry = false,
    String? interruption,
    int? startNetwork,
    _HlsSeek? reopeningSeek,
  }) async {
    if (!automaticRetry && reopeningSeek == null && interruption == null) {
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
      if (reopeningSeek != null) {
        _failPlayback('请重新选择可用的播放线路。');
      } else if (texture != null) {
        _message('请重新选择可用的播放线路。');
      } else {
        setState(() => error = '请重新选择可用的播放线路。');
      }
      return;
    }
    final previous = _interruption == null ? index : fallbackIndex!;
    fallbackIndex = !restart && !ended && next != previous && position > 0 ? previous : null;
    if (!automaticRetry) _networkRevision = startNetwork ?? RustBt.networkRevision;
    final networkRevision = _networkRevision;
    final revision = ++epoch;
    ticker?.cancel();
    hide?.cancel();
    _switchTimeout?.cancel();
    _interruption = interruption;
    if (interruption != null) {
      _allowSwitch = false;
      _switchTimeout = Timer(const Duration(seconds: 20), () => _failPlayback('备用线路打开超时。'));
    }
    final old = texture;
    // Rebuilding a live relay can re-fetch a different ad splice from the same URL.
    final closing = reopeningSeek != null && relay != null
        ? null
        : _closeSource(normal: old != null && !automaticRetry);
    if (old != null) {
      _save();
      unawaited(_close(old));
    }
    if (ended) paused = false;
    final locating = reopeningSeek == null
        ? null
        : _HlsSeek(
            reopeningSeek.targetMs,
            reopeningSeek.durationMs,
            reopened: true,
            audioLabel: reopeningSeek.reopened ? reopeningSeek.audioLabel : _selectedAudioLabel(),
          );
    final target = locating != null
        ? null
        : MobilePlaybackStart(
            positionMs: seekTo ?? (ended || restart ? 0 : position),
            previousMs: restart ? 0 : duration,
            nextSeconds: source.durationSeconds,
            saved: saved,
            crossSource: crossSource,
          );
    final openMs = locating?.targetMs ?? target!.openMs;
    ++captionRevision;
    lastCaptionRead = null;
    if (restart) {
      _resumeBookmark = null;
      restoreTrack = null;
      delayMs = 0;
      captions.changeCut();
    } else if (embedded) {
      restoreTrack = embeddedTrack;
      unawaited(captions.select(null));
    } else {
      captions.changeRoute();
    }
    setState(() {
      _pipAvailable = _pipActive = _pipEntering = _btSuspended = false;
      _btNetworkChanged = false;
      _pipConfig = null;
      _hlsSeek = locating;
      pendingStart = target != null && target.targetMs > 0 && target.previousMs > 0 ? target : null;
      seekingTo = locating?.targetMs;
      position = target?.targetMs ?? openMs;
      if (target != null) {
        savedAt = position;
        duration = target.previousMs;
      }
      if (source.hls) {
        // Keep the old cut's duration for cancelling a switch, never for checking this EOF.
        _hlsDurationMs = locating?.durationMs ??
            (source.measured || source.verified ? source.durationSeconds * 1000 : 0);
      }
      index = next;
      texture = null;
      busy = false;
      error = '';
      btInfo = const {};
      _sample = PlaybackSnapshot(speed: speed);
      _errorCode = _fallbackError = null;
      details.value++;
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
      if (old != null && closing != null) await closing;
      if (!mounted || revision != epoch) return;
      var address = url;
      var torrentBytes = 0;
      if (route.provider == 'BT') {
        widget.library.profile.requireBtAllowed();
        final network = widget.library.profile.effectiveBtNetwork;
        RustBt.checkNetwork(networkRevision, allowNetworkChange: network.allowNetworkChange);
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
            widget.library.profile.requireBtAllowed();
            RustBt.checkNetwork(networkRevision, allowNetworkChange: network.allowNetworkChange);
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
      } else if ((Platform.isAndroid || Platform.isIOS || widget.relayCommand != null) &&
          publicWeb(url)?.scheme == 'https') {
        final command = widget.relayCommand;
        final nextRelay = relay ??= command == null
            ? RustRelay.open(url, hls: route.hls)
            : RustRelay.open(url, hls: route.hls, command: command);
        if (locating != null) RustRelay.seek(nextRelay);
        if (foreground) RustRelay.prefetch(nextRelay, enabled: true);
        address = nextRelay.uri.toString();
      }
      preparingCaptions = !initializedCaptions && !paused && foreground && captions.canPreload;
      final startPaused =
          paused || interruption != null || target?.deferred == true || !foreground || preparingCaptions;
      final options = <String, Object>{
        'url': address,
        if (transfer != null) 'bt': true,
        if (torrentBytes > 0) 'torrentBytes': torrentBytes,
        'positionMs': openMs,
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
      if (locating != null) locating.issued = true;
      if (initializedCaptions && captions.selectedTrack != null) unawaited(captions.resumeTranslation());
      ticker = Timer.periodic(const Duration(milliseconds: 80), (timer) {
        final refresh = timer.tick % 3 == 0;
        if (refresh || playing && (embedded || captions.selectedTrack != null)) {
          unawaited(_poll(refreshStats: refresh, seekSample: refresh ? timer.tick ~/ 3 : null));
        }
      });
      await _poll();
    } catch (e) {
      if (!mounted || revision != epoch) return;
      _failPlayback(
        switch (e) {
          WorkerProblem() => e.message,
          PlatformException() => e.message ?? '播放失败',
          FormatException() when version != null => 'BT 清单格式异常，请换个版本。',
          _ => '无法启动内置播放器。',
        },
        code: e is WorkerProblem ? e.code : null,
      );
    }
  }

  Future<void> _poll({bool refreshStats = true, int? seekSample}) async {
    final id = texture;
    if (busy || id == null || !mounted || !foreground) return;
    busy = true;
    final revision = epoch;
    var seek = seekRevision;
    final locating = _hlsSeek;
    final issued = locating?.issued == true;
    bool current() => mounted && revision == epoch && seek == seekRevision;
    try {
      final refreshDetails = refreshStats && (seekSample == null || seekSample.isOdd);
      final diagnose = _infoOpen && refreshDetails;
      final state = android == null
          ? await bridge.invokeMapMethod<String, dynamic>('state', {
              'textureId': id,
              if (diagnose) 'diagnostics': true,
            })
          : android!.state(id, diagnostics: diagnose);
      if (!mounted || revision != epoch || state == null || !foreground) return;
      if (transfer case final bt?) {
        if (state['interruptTicket'] case final int ticket) {
          await bt.call('btSeek', {'stream': stream, 'ticket': ticket});
          if (!current()) return;
        }
        if (refreshStats || state['ended'] == true || (state['error'] as String?)?.isNotEmpty == true) {
          final info = await bt.call('btStats', {'stream': stream});
          if (!current()) return;
          btInfo = {'bytes': btInfo['bytes'] ?? 0, ...info};
          if (RustBt.failure(info) case final problem?) throw problem;
          stats = mobileTransferSummary(info);
        }
      }
      if (!current() || locating != null && !issued) return;
      // Poll after sampling the decoder and before accepting its clock or EOF.
      // mpv may skip a failed segment and continue with the next one.
      if (route.hls &&
          !ended &&
          relay != null &&
          RustRelay.playbackFailed(
            relay!,
            state: state,
            speed: holding.value ? 2.0 : speed,
            active:
                started &&
                !paused &&
                locating == null &&
                pendingStart == null &&
                seekingTo == null &&
                !preparingCaptions,
          )) {
        if (RustRelay.policyBlocked(relay!)) {
          _failPlayback('分片请求已被网络防护拦截。', code: 'policy-blocked');
        } else {
          _interruptHls(hlsSegmentFailure);
        }
        return;
      }
      if (state['error'] case final String message when message.isNotEmpty) {
        _failPlayback(message, retryable: true);
        return;
      }
      final length = state['durationMs'] as int? ?? 0;
      // The decoder can shorten duration before the last state sample or clear it at EOF.
      if (route.hls) _hlsDurationMs = max(_hlsDurationMs, length);
      final endDuration = route.hls ? _hlsDurationMs : (length > 0 ? length : duration);
      final isEnded = state['ended'] == true;
      final checkHls = route.hls && !route.local && locating == null && !ended;
      if (isEnded && (checkHls || started && transfer != null && endDuration > 60000)) {
        final rawEndedAt = state.containsKey('actualPositionMs')
            ? state['actualPositionMs'] as int?
            : state['positionMs'] as int?;
        final endedAt = length > 0 && rawEndedAt != null && rawEndedAt > 0 ? rawEndedAt : position;
        if (checkHls &&
            (!started && (rawEndedAt ?? 0) <= 0 || earlyHlsEnd(endedAt / 1000, endDuration / 1000))) {
          if (started) position = endedAt;
          _interruptHls(hlsEarlyEnd);
          return;
        }
        if (!checkHls && endedAt <= 0) {
          _failPlayback('无法确认结束时的播放位置，请重试。');
          return;
        }
        if (!checkHls && endedAt < endDuration - 30000) {
          position = endedAt;
          _failPlayback('视频流提前结束。', retryable: true);
          return;
        }
      }
      final target = pendingStart;
      if (_interruption != null) {
        if (isEnded) {
          _failPlayback('备用线路在续播前已结束。');
          return;
        }
        if (!_switchPermitted(choices.routes[fallbackIndex!], route)) {
          _failPlayback('网络或线路设置已更改，请手动选择线路。');
          return;
        }
        if (menu || state['buffering'] == true || state['frameReady'] != true) return;
        // Inspect the paused frame before playing a previously measured URL.
        if (target != null) {
          final clock = state.containsKey('actualPositionMs')
              ? state['actualPositionMs']
              : state['positionMs'];
          final tier = videoTier(state['width'] ?? 0, state['height'] ?? 0);
          if (length <= target.targetMs ||
              !matchingTimeline((target.previousMs / 1000).round(), (length / 1000).round()) ||
              tier != route.tier) {
            _failPlayback('备用线路的实测片长或画质不符，请手动选择线路。');
          } else if (clock is! int || (clock - target.targetMs).abs() > _HlsSeek.toleranceMs) {
            _failPlayback('无法确认备用线路的续播位置。');
          } else {
            await _control(id, 'play');
            if (current()) pendingStart = null;
          }
          return;
        }
        if (state['playing'] != true) return;
        _switchTimeout?.cancel();
        _interruption = null;
        _message('已自动换线，从 ${mobileTime(position)} 继续播放。');
      }
      if (target != null && (state['buffering'] == true || state['frameReady'] == false)) {
        if (refreshDetails) _updateDetails(state);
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
          final accepted = await _confirmSwitch(
            fallbackIndex!,
            index,
            (target.previousMs / 1000).round(),
            (length / 1000).round(),
          );
          if (!mounted || revision != epoch) return;
          if (!accepted) {
            await _open(fallbackIndex!);
            return;
          }
          restoreTrack = null;
          delayMs = 0;
          captions.changeCut();
          await _control(id, 'subtitleDelay', {'seconds': 0.0});
          if (!mounted || revision != epoch) return;
        } else if (!matches) {
          _message('实测片长与上次不同，已从头播放。');
        }
        pendingStart = null;
        if (!matches || target.deferred) {
          if (!matches && length > 0) _resumeBookmark = null;
          position = matches ? target.targetMs : 0;
          captions.update(position, seeking: true);
          if (position != target.openMs) {
            _expectSeek(position);
            seek = seekRevision;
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
      final frameReady = state['frameReady'] == true;
      int? verifiedEnd = checkHls && isEnded && endDuration > 0 ? endDuration : null;
      if (locating != null) {
        final clockKey = state.containsKey('actualPositionMs') ? 'actualPositionMs' : 'positionMs';
        final actual = state[clockKey] as int?;
        if (isBuffering || !isEnded && (!frameReady || actual == null || length <= 0)) {
          locating.reset();
        } else if (locating.reopened &&
            length > 0 &&
            !sameRendition((locating.durationMs / 1000).round(), (length / 1000).round())) {
          _failPlayback('重开后实测片长发生变化，无法跳转到 ${mobileTime(locating.targetMs)}。');
          return;
        } else if (seekSample != null) {
          // iOS may clear the frame and time-pos at EOF. A missing clock can
          // only confirm EOF when the user actually chose the end of the film.
          final earlyEnd = isEnded &&
              (locating.targetMs < endDuration - _HlsSeek.toleranceMs ||
                  (actual ?? endDuration) < endDuration - _HlsSeek.toleranceMs);
          final rate = state['playing'] == true ? (holding.value ? 2.0 : speed) : 0.0;
          final matched = locating.observe(seekSample, actual ?? endDuration, rate, earlyEnd: earlyEnd);
          if (matched == false && !menu && preview == null) {
            if (locating.reopened) {
              _failPlayback('无法跳转到 ${mobileTime(locating.targetMs)}，请重试或切换线路。');
            } else {
              await _open(index, reopeningSeek: locating);
            }
            return;
          }
          if (matched == true) {
            _hlsSeek = null;
            seekingTo = null;
            if (isEnded) verifiedEnd = endDuration;
          }
        }
      }
      setState(() {
        audioTracks = (state['audioTracks'] as List? ?? []).cast<Map>();
        textTracks = (state['textTracks'] as List? ?? []).cast<Map>();
        aspect = (state['aspect'] as num? ?? 16 / 9).toDouble().clamp(.1, 10.0);
        if (route.hls && (state['width'] ?? 0) > 0 && (state['height'] ?? 0) > 0) {
          hlsSize = (state['width'] as int, state['height'] as int);
        }
        playing = state['playing'] == true;
        ended = _hlsSeek == null && isEnded;
        if (wasEnded && !ended) savedEnd = false;
        buffering = isBuffering;
        duration = endDuration;
        buffered = state['bufferedMs'] ?? 0;
        if (!buffering &&
            (_hlsSeek == null || frameReady) &&
            (playing || ended || length > 0 || preparingCaptions && frameReady)) {
          started = true;
          hadFrame = true;
          if (foreground && !preparingCaptions && (_hlsSeek == null || !isEnded)) {
            paused = !playing && !isEnded;
          }
        }
        final reported = state['positionMs'] as int?;
        final actual = verifiedEnd ?? (wasEnded && ended && route.hls && reported == 0 ? position : reported);
        if (_hlsSeek == null && started && actual != null) {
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
        if (_resumeBookmark case final bookmark?) {
          if (ended || position >= bookmark.targetMs || endDuration > 0 && !bookmark.matches(endDuration)) {
            _resumeBookmark = null;
          }
        }
        if (ended || wasPlaying && !playing && !buffering) controls = true;
      });
      if (locating != null &&
          locating.audioLabel != null &&
          !locating.audioRestored &&
          !isBuffering && !isEnded && frameReady && audioTracks.isNotEmpty) {
        locating.audioRestored = true;
        final matches = audioTracks.where((track) => _audioLabel(track) == locating.audioLabel);
        if (matches.length == 1) {
          final track = matches.single;
          if (track['selected'] != true) unawaited(_call('audio', {'id': track['id']}));
        } else {
          _message('无法确认重开前的音轨，请重新选择。');
        }
      }
      unawaited(_syncPip());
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
      if (refreshDetails || ended != wasEnded) _updateDetails(state);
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
      if (current()) _failPlayback(e.message, code: e.code);
    } on PlatformException catch (e) {
      if (current()) _failPlayback(e.message ?? '播放中断，请重试。');
    } finally {
      if (epoch == revision) busy = false;
    }
  }

  bool _switchPermitted(MovieSource original, MovieSource backup) {
    final library = widget.library;
    if (!library.profile.autoSwitchMobile ||
        _networkRevision != RustBt.networkRevision ||
        library.playbackUrl(widget.film, original) == null ||
        library.playbackUrl(widget.film, backup) == null) {
      return false;
    }
    final policy = library.profile.networkPolicy;
    final from = policy.action(Uri.parse(original.url).host);
    final to = policy.action(Uri.parse(backup.url).host);
    if (from == DomainAction.block || to == DomainAction.block) return false;
    if (from == DomainAction.proxy) return to == DomainAction.proxy;
    // Both automatic and direct routing can connect outside the system proxy.
    return library.net.mediaMode(original) != 'system' || library.net.mediaMode(backup) == 'system';
  }

  void _interruptHls(String message) {
    final size = hlsSize;
    if (_allowSwitch &&
        !widget.film.personal &&
        route.verified &&
        route.provider != 'BT' &&
        !route.local &&
        size != null &&
        position > 0 &&
        started &&
        !paused &&
        !menu &&
        !preparingCaptions &&
        preview == null &&
        seekingTo == null &&
        pendingStart == null &&
        !_pipActive &&
        !_pipEntering &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      final tier = videoTier(size.$1, size.$2);
      final seconds = (duration / 1000).round();
      final current = _cut(index);
      for (final (i, backup) in choices.routes.indexed) {
        if (backup.url != route.url &&
            backup.hls &&
            backup.provider != 'BT' &&
            !backup.local &&
            backup.verified &&
            backup.knownSize &&
            backup.tier == tier &&
            matchingTimeline(seconds, backup.durationSeconds) &&
            !current.conflicts(_cut(i)) &&
            position < backup.durationSeconds * 1000 &&
            _switchPermitted(route, backup)) {
          unawaited(_open(i, interruption: message));
          return;
        }
      }
    }
    _failPlayback(message);
  }

  void _failPlayback(String message, {bool retryable = false, String? code}) {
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
    if (code == BtStats.networkChangedCode) {
      widget.library.profile.recordProtection(ProtectionEvent.networkChanged);
    }
    setState(() {
      if (_interruption case final failure?) {
        _switchTimeout?.cancel();
        index = fallbackIndex!;
        _fallbackError = message;
        message = '$failure 自动换线失败。$message';
        _interruption = null;
      }
      _pipAvailable = _pipActive = _pipEntering = _locked = false;
      playing = buffering = false;
      _btNetworkChanged = code == BtStats.networkChangedCode;
      _errorCode = code;
      error = message;
      controls = true;
      details.value++;
    });
  }

  Future<void> _control(int id, String name, [Map<String, Object> args = const {}]) async {
    if (name == 'seek') {
      if (route.hls && relay != null) RustRelay.seek(relay!);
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
    // On resume the first poll can report a segment failure before a paused frame.
    if (name == 'pause') paused = true;
    final revision = epoch, seek = name == 'seek' ? seekRevision : null;
    final locating = seek != null ? _hlsSeek : null;
    bool current() => mounted && revision == epoch && (seek == null || seek == seekRevision);
    try {
      await _control(id, name, args);
      if (!current()) return;
      if (locating != null) locating.issued = true;
      // Speed is local. Let the regular ticker refresh playback and BT stats.
      if (name != 'speed') await _poll();
    } on WorkerProblem catch (e) {
      if (current()) _failPlayback(e.message, code: e.code);
    } on PlatformException catch (e) {
      if (!current()) return;
      if (locating == null) {
        _message(e.message ?? '播放器操作失败。');
      } else {
        _failPlayback(e.message ?? '无法跳转到 ${mobileTime(locating.targetMs)}，请重试。');
      }
    }
  }

  void _show() {
    if (!mounted) return;
    if (!controls) setState(() => controls = true);
    hide?.cancel();
    hide = Timer(const Duration(seconds: 3), () {
      if (mounted && !menu && (playing || _locked) && preview == null && error.isEmpty)
        setState(() => controls = false);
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
    final verifyHls = route.hls && !route.local && route.provider != 'BT';
    if (verifyHls) _save();
    setState(() {
      _resumeBookmark = null;
      pendingStart = null;
      position = value.clamp(0, duration);
      _expectSeek(position);
      if (verifyHls) _hlsSeek = _HlsSeek(position, duration);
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
    if (speed != 2) unawaited(_call('speed', {'speed': active ? 2.0 : speed, 'hold': true}));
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
    unawaited(_syncPip());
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
                borderRadius: !side ? const BorderRadius.vertical(top: Radius.circular(18)) : null,
                clipBehavior: Clip.antiAlias,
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
                        if (!side)
                          Container(
                            margin: const EdgeInsets.only(top: 8),
                            width: 32,
                            height: 3.5,
                            decoration: BoxDecoration(
                              color: paper.withValues(alpha: .22),
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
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
    unawaited(_syncPip());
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

  Future<void> _more({required bool wide, required bool compact}) async {
    final revision = epoch;
    final profile = widget.library.profile;
    var saving = false;
    String? failure;
    final optionStyle = TextStyle(fontSize: 13, color: paper.withValues(alpha: .72));
    final action = await _sheet<VoidCallback>(compact && route.provider == 'BT' ? '播放设置 · BT' : '播放设置', [
      if (ready && (!wide || compact))
        Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: Row(
            spacing: 6,
            children: [
              if (!wide) ...[
                if (_canDownload) _downloadTool(tile: true),
                if (audioTracks.isNotEmpty) _tool('音轨', Icons.graphic_eq_rounded, _audio, tile: true),
              ],
              if (compact) _tool(_speedText(speed), Icons.speed_rounded, _rate, tile: true),
            ],
          ),
        ),
      if (ready) ...[
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
            SizedBox(width: 68, child: Text('画面比例', style: optionStyle)),
            for (final crop in [false, true])
              Pill(
                crop ? '铺满裁切' : '原比例',
                fill == crop,
                () => Navigator.pop(context, () => setState(() => fill = crop)),
              ),
          ],
        ),
        const SizedBox(height: 12),
        StatefulBuilder(
          builder: (ctx, update) {
            Future<void> change(Future<void> Function() write) async {
              if (saving) return;
              update(() {
                saving = true;
                failure = null;
              });
              try {
                await write();
              } catch (e) {
                failure = '无法保存播放设置：${errorText(e)}';
                if (!ctx.mounted && mounted) _message(failure!);
              } finally {
                if (ctx.mounted) update(() => saving = false);
                if (mounted) setState(() {});
              }
            }

            void autoPip(bool value) => change(() => widget.library.setAutoPip(value));

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  children: [
                    SizedBox(width: 68, child: Text('侧边按键', style: optionStyle)),
                    for (final right in [false, true])
                      Pill(right ? '右侧' : '左侧', profile.railRight == right, () {
                        if (right != profile.railRight) change(() => profile.setRailRight(right));
                      }),
                  ],
                ),
                if (_pipAvailable) ...[
                  const SizedBox(height: 14),
                  Divider(height: 1, color: paper.withValues(alpha: .08)),
                  const SizedBox(height: 10),
                  MergeSemantics(
                    child: InkWell(
                      onTap: saving ? null : () => autoPip(!profile.autoPip),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 48),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text(
                                    '自动小窗播放',
                                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                                  ),
                                  Text(
                                    '播放中返回或切屏时继续播放',
                                    style: TextStyle(fontSize: 12, color: paper.withValues(alpha: .6)),
                                  ),
                                ],
                              ),
                            ),
                            Switch(value: profile.autoPip, onChanged: saving ? null : autoPip),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
                if (failure != null) Hint(failure!, warning: true),
              ],
            );
          },
        ),
        const SizedBox(height: 16),
      ],
      ActionRow(
        '播放信息',
        icon: Icons.info_outline_rounded,
        detail: playbackSource(route, route.provider == 'BT'),
        onTap: () => Navigator.pop(context, _info),
      ),
    ]);
    if (mounted && revision == epoch) action?.call();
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
    if (!mounted || next == null || revision != epoch && error.isEmpty) return;
    if (next == index && _interruption == null && error.isEmpty) {
      _allowSwitch = false;
      return;
    }
    final source = choices.routes[next];
    final reference = duration > 0 ? (duration / 1000).round() : route.durationSeconds;
    final crossSource = next != index;
    final compatible = crossSource ? samePlaybackTimeline : sameRendition;
    final restart =
        _cut(index).conflicts(_cut(next)) ||
        !ended &&
            position > 0 &&
            source.durationSeconds > 0 &&
            (!compatible(reference, source.durationSeconds) || position >= source.durationSeconds * 1000);
    if (restart) {
      final accepted = await _confirmSwitch(index, next, reference, source.durationSeconds);
      if (!mounted || !accepted || revision != epoch && error.isEmpty) return;
    }
    _allowSwitch = false;
    await _open(next, restart: restart, crossSource: crossSource);
  }

  Future<bool> _confirmSwitch(int from, int to, int currentSeconds, int nextSeconds) async =>
      await _sheet<bool>('从头播放新版本？', [
        CutChangeNotice(
          current: _cut(from),
          next: _cut(to),
          currentSeconds: currentSeconds,
          nextSeconds: nextSeconds,
        ),
        Wrap(
          alignment: WrapAlignment.end,
          children: [
            _label('取消', () => Navigator.pop(context, false)),
            _label('切换版本', () => Navigator.pop(context, true), active: true),
          ],
        ),
      ]) ==
      true;

  void _updateDetails(Message state) {
    _sample = PlaybackSnapshot(
      position: position / 1000,
      duration: (started ? duration : state['durationMs'] as int? ?? 0) / 1000,
      paused: paused,
      buffering: buffering,
      speed: holding.value ? 2 : speed,
      buffer: (state['buffer'] as num?)?.toDouble(),
      recovery: (state['recovery'] as num?)?.toDouble() ?? 0,
      width: state['width'] ?? 0,
      height: state['height'] ?? 0,
      dropped: state['dropped'],
      codec: state['codec'] ?? '',
      decoder: state['decoder'] ?? '',
      fps: (state['fps'] as num?)?.toDouble() ?? 0,
      audio: state['audio'] ?? '',
      color: state['color'] ?? '',
    );
    details.value++;
  }

  PlaybackDiagnostics _diagnostics() {
    final bt = route.provider == 'BT';
    final sample = _sample;
    final audio = audioTracks.where((track) => track['selected'] == true).firstOrNull;
    return PlaybackDiagnostics(
      source: route,
      state: sample,
      ready: ready,
      ended: ended,
      suspended: _btSuspended,
      seekTo: seekingTo == null || _btSuspended ? null : seekingTo! / 1000,
      error: error,
      errorCode: _errorCode,
      fallbackError: _fallbackError,
      policy: widget.library.profile.networkPolicy,
      mode: !bt && webUri(route.url) != null ? widget.library.net.mediaMode(route) : null,
      bt: bt,
      peers: btInfo,
      declaredTier: choices.versions[index]?.tier ?? (!route.measured ? route.tier : 0),
      edition: _cut(index).edition?.label,
      audio: audio?['label'] ?? '',
      subtitle: embeddedTrack?.name ?? captions.selectedTrack?.label ?? '',
      captions: captions.status,
      btDetails: ended || btInfo.isEmpty
          ? ''
          : mobileTransferDetails(btInfo, started ? duration : 0, sample.speed),
    );
  }

  Future<void> _info() async {
    _infoOpen = true;
    try {
      await _sheet<void>('播放信息', [PlaybackInfo(changes: details, read: _diagnostics)]);
    } finally {
      _infoOpen = false;
    }
  }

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

  String _audioLabel(Map track) => (track['label'] as String)
      .replaceFirst(RegExp(r'^#\d+(?: · |$)| #\d+$'), '')
      .trim();

  String? _selectedAudioLabel() {
    final selected = audioTracks.where((track) => track['selected'] == true).firstOrNull;
    if (selected == null) return null;
    final label = _audioLabel(selected);
    return label.isNotEmpty && label != '音轨' && audioTracks.where((track) => _audioLabel(track) == label).length == 1
        ? label
        : null;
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

  Widget _button(String label, IconData icon, VoidCallback? tap, {Color color = paper, double size = 20}) {
    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        enabled: tap != null,
        child: InkWell(
          onTap: tap,
          borderRadius: BorderRadius.circular(8),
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

  bool get _canDownload => !(widget.film.isEpisode && route.provider == 'BT');

  Widget _tool(String label, IconData icon, VoidCallback? action, {required bool tile}) {
    if (!tile) return _button(label, icon, action);
    return Expanded(
      child: Tooltip(
        message: label,
        child: Material(
          color: paper.withValues(alpha: .06),
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: action == null ? null : () => Navigator.pop(context, action),
            child: SizedBox(
              height: 60,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 4,
                children: [
                  Icon(icon, color: action == null ? Colors.white38 : paper, size: 20),
                  FittedBox(
                    child: Text(label, style: const TextStyle(color: paper, fontSize: 12)),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _downloadTool({required bool tile}) => ListenableBuilder(
    listenable: widget.library.downloads,
    builder: (_, _) {
      if (widget.library.downloads.active) {
        return _tool(
          '下载进度',
          Icons.downloading_rounded,
          () => showMobileDownloadStatus(context, widget.library),
          tile: tile,
        );
      }
      if (isMobileLocalMovie(route)) return _tool('已在本机', Icons.download_done_outlined, null, tile: tile);
      return _tool('下载', Icons.download_outlined, _downloadCurrent, tile: tile);
    },
  );

  Widget _header({required bool wide, required bool compact}) => DecoratedBox(
    decoration: const BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xb8111110), Color(0x4d111110), Colors.transparent],
        stops: [0, .65, 1],
      ),
    ),
    child: SafeArea(
      bottom: false,
      minimum: EdgeInsets.fromLTRB(wide ? 20 : 12, wide ? 10 : 6, wide ? 20 : 12, 0),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Row(
          children: [
            _button('返回', Icons.arrow_back_rounded, () => Navigator.maybePop(context), size: 22),
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      widget.film.title,
                      style: headline(wide ? 19 : 17, color: paper),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (!compact && route.provider == 'BT') ...[
                    const SizedBox(width: 8),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: paper.withValues(alpha: .12),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                        child: Text(
                          'BT',
                          style: TextStyle(
                            color: Color(0xc7f6f3eb),
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (wide && ready && _canDownload) _downloadTool(tile: false),
            _button(
              '小窗播放',
              Icons.picture_in_picture_alt_rounded,
              ready && !ended && _pipAvailable && !_pipEntering ? _enterPip : null,
            ),
            _button(
              '更多操作',
              Icons.settings_outlined,
              ready || error.isNotEmpty || route.provider == 'BT'
                  ? () => _more(wide: wide, compact: compact)
                  : null,
              color: fill ? flame : paper,
              size: 21,
            ),
          ],
        ),
      ),
    ),
  );

  Widget _timeline(int value) => SizedBox(
    height: 28,
    child: SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackShape: const RoundedRectSliderTrackShape(),
        trackHeight: 3,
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

  Widget _bar({required bool wide, required bool compact}) {
    final value = (preview ?? position).clamp(0, duration);
    Widget textButton(String label, VoidCallback action, {bool active = false}) => InkWell(
      onTap: action,
      borderRadius: BorderRadius.circular(8),
      highlightColor: paper.withValues(alpha: .12),
      child: Container(
        height: 44,
        constraints: BoxConstraints(
          minWidth: 44,
          maxWidth: wide
              ? 112
              : compact
              ? 68
              : 76,
        ),
        padding: EdgeInsets.symmetric(horizontal: wide ? 10 : 8),
        child: Center(
          widthFactor: 1,
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: active ? flame : paper.withValues(alpha: .92),
              fontSize: wide ? 14 : 13,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
              shadows: const [Shadow(blurRadius: 4, color: Color(0x80000000))],
            ),
          ),
        ),
      ),
    );

    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.transparent, Color(0xcc111110)],
        ),
      ),
      child: SafeArea(
        top: false,
        minimum: EdgeInsets.fromLTRB(wide ? 20 : 12, 0, wide ? 20 : 12, wide ? 12 : 10),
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
                    size: 26,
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
                                style: TextStyle(
                                  color: paper,
                                  fontSize: wide ? 14 : 12,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                                children: [
                                  TextSpan(
                                    text: '${compact ? "/" : " / "}${mobileTime(duration)}',
                                    style: TextStyle(color: paper.withValues(alpha: .67)),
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
                    builder: (context, _) => _button(
                      '字幕',
                      Icons.closed_caption_outlined,
                      _subtitles,
                      color: captions.selectedTrack != null || embedded ? flame : paper,
                    ),
                  ),
                  if (wide && audioTracks.isNotEmpty) _button('音轨', Icons.graphic_eq_rounded, _audio),
                ],
                if (error.isEmpty && (ready || choices.routes.length > 1 || route.provider == 'BT'))
                  textButton(
                    route.provider == 'BT'
                        ? '版本'
                        : route.quality.isEmpty
                        ? '画质'
                        : route.quality,
                    _routes,
                  ),
                if (ready && !compact) ...[
                  if (wide) const SizedBox(width: 4),
                  textButton(_speedText(speed), _rate, active: speed != 1),
                ],
                if (forcedLandscape)
                  _button('退出全屏', Icons.fullscreen_exit_rounded, () => _forceLandscape(false), size: 24)
                else if (!landscape)
                  _button('全屏', Icons.fullscreen_rounded, () => _forceLandscape(true), size: 24),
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
    if (_btSuspended) {
      return FilledButton.icon(
        onPressed: () {
          paused = false;
          unawaited(_open(index, seekTo: position));
        },
        icon: const Icon(Icons.play_arrow_rounded),
        label: Text('从 ${mobileTime(position)} 继续播放'),
      );
    }
    final failed = error.isNotEmpty;
    final resume = failed && route.hls && hadFrame && _hlsSeek == null && position > 0;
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
              if (_interruption != null)
                AutoSwitchNotice(time: mobileTime(position))
              else if (route.hls &&
                  !route.local &&
                  started &&
                  buffering &&
                  !failed &&
                  !ended &&
                  !preparingCaptions &&
                  seekingTo == null &&
                  _hlsSeek == null)
                BufferingLabel(
                  seconds: (buffered - position) / 1000 / (holding.value ? 2.0 : speed),
                  style: headline(19, color: paper),
                  textAlign: TextAlign.center,
                )
              else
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
                  resume ? '$error 点「重试」将从 ${mobileTime(position)} 继续。' : failed ? error : stats,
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
                      onPressed: () => _open(index, reopeningSeek: _hlsSeek),
                      style: FilledButton.styleFrom(backgroundColor: paper, foregroundColor: background),
                      child: Text(_btNetworkChanged ? '确认网络并重连' : '重试'),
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
    final toolbarInset = media.padding.top + (show ? (landscape ? 62 : 56) : 12);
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
    final toolbarInset = show ? (landscape ? 94.0 : 92.0) : (landscape ? 18.0 : 16.0);
    return SafeArea(
      top: false,
      minimum: EdgeInsets.symmetric(horizontal: max(media.padding.left, media.padding.right)),
      child: Align(
        alignment: Alignment.bottomCenter,
        child: AnimatedPadding(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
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

  Widget _sideRail(bool wide) {
    final right = widget.library.profile.railRight;
    Widget key(String label, IconData symbol, VoidCallback? tap, {bool active = false}) => Tooltip(
      message: label,
      child: Material(
        color: const Color(0x66111110),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: active ? flame : paper.withValues(alpha: .18)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: tap,
          child: SizedBox.square(
            dimension: 40,
            child: Icon(
              symbol,
              size: 20,
              color: tap == null
                  ? Colors.white38
                  : active
                  ? flame
                  : paper,
            ),
          ),
        ),
      ),
    );
    return SafeArea(
      left: !right,
      right: right,
      top: false,
      bottom: false,
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: wide ? 20 : 12),
        child: Align(
          alignment: right ? Alignment.centerRight : Alignment.centerLeft,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox.square(
                dimension: 40,
                child: !_locked && !ended
                    ? key('留影', Icons.photo_camera_outlined, capturing || buffering ? null : _capture)
                    : null,
              ),
              const SizedBox(height: 12),
              key(_locked ? '解锁' : '锁定', _locked ? Icons.lock_outline_rounded : Icons.lock_open_outlined, () {
                _hold(false);
                setState(() {
                  preview = null;
                  _locked = !_locked;
                });
                _show();
              }, active: _locked),
            ],
          ),
        ),
      ),
    );
  }

  Widget _surface(Size size) {
    if (_locked) {
      return GestureDetector(
        key: const ValueKey('locked-surface'),
        behavior: HitTestBehavior.opaque,
        onTap: _show,
      );
    }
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
    final usableWidth = media.size.width - media.padding.horizontal;
    final compact = usableWidth < 360, wide = landscape && usableWidth >= 540;
    final small = _pipActive && !Platform.isIOS;
    final show = !small && !menu && !_locked && (controls || !started || error.isNotEmpty);
    final pipOnBack = _pipAvailable && _autoPip && !_pipActive;
    final letterbox = fill ? 0.0 : (media.size.height - media.size.width / aspect) / 2;
    // Keep listening for late peers while the user decides whether to retry.
    final offerRetry = _offerBtRetry;
    return PopScope<void>(
      canPop: !_locked && !forcedLandscape && !pipOnBack,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_locked) {
          _show();
        } else if (forcedLandscape) {
          _forceLandscape(false);
        } else if (pipOnBack) {
          unawaited(_enterPip(fromBack: true));
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle.light,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (texture != null && error.isEmpty && _interruption == null)
                FittedBox(
                  fit: fill ? BoxFit.cover : BoxFit.contain,
                  clipBehavior: Clip.hardEdge,
                  child: SizedBox(
                    width: 1000 * aspect,
                    height: 1000,
                    child: RepaintBoundary(child: Texture(textureId: texture!)),
                  ),
                ),
              if (!small) _surface(media.size),
              if (small)
                Align(
                  alignment: Alignment.bottomCenter,
                  child: FittedBox(child: SizedBox(width: 600, height: 200, child: _caption(false, 0))),
                )
              else
                IgnorePointer(child: _caption(show, letterbox)),
              if (!small) ...[
                Positioned.fill(
                  top: 58 + media.padding.top,
                  bottom: 72 + media.padding.bottom,
                  child: Center(
                    child: IgnorePointer(
                      ignoring: _locked || error.isEmpty && !offerRetry && !_btSuspended,
                      child: _status(offerRetry),
                    ),
                  ),
                ),
                for (final top in [true, false])
                  Positioned(
                    left: 0,
                    right: 0,
                    top: top ? 0 : null,
                    bottom: top ? null : 0,
                    child: IgnorePointer(
                      ignoring: !show,
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 200),
                        switchInCurve: Curves.easeOutCubic,
                        child: !show
                            ? null
                            : top
                            ? _header(wide: wide, compact: compact)
                            : _bar(wide: wide, compact: compact),
                      ),
                    ),
                  ),
              ],
              if (!small && !menu && error.isEmpty && (_locked ? controls : show && ready)) _sideRail(wide),
              if (!small && !_locked && error.isEmpty && !ended && preview == null)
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
        Rect.fromCenter(
          center: center,
          width: 3.5 + activationAnimation.value,
          height: 11 + 4 * activationAnimation.value,
        ),
        const Radius.circular(2),
      ),
      Paint()..color = flame,
    );
  }
}
