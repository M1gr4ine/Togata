import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show max;

import '../worker.dart';
import 'mpv_api.dart';

typedef Json = Map<String, dynamic>;

bool isDesktopFile(String source, {required bool macOS}) =>
    (macOS ? RegExp(r'^/(?!/)[^\x00-\x1f]+$') : RegExp(r'^[a-zA-Z]:[\\/][^:\x00-\x1f]+$')).hasMatch(source);

final _relayAddress = RegExp(
  r'^http://127\.0\.0\.1:([1-9]\d{3,4})/[a-f0-9]{48}/'
  r'(index\.m3u8|0(?:\.[a-z0-9]{1,8})?|(?:movie|video)\.[a-zA-Z0-9]{1,8})$',
);

class MediaTrack {
  MediaTrack(Json track)
    : id = track['id'],
      type = track['type'],
      index = track['ff-index'] ?? -1,
      language = track['lang'] ?? '',
      title = track['title'] ?? '',
      codec = track['codec'] ?? '',
      selected = track['selected'] == true,
      external = track['external'] == true,
      externalFilename = track['external-filename'],
      cc = track['hearing-impaired'] == true,
      forced = track['forced'] == true;
  final int id, index;
  final String type, language, title, codec;
  final String? externalFilename;
  final bool selected, external, cc, forced;

  bool get image =>
      type == 'sub' &&
      const {
        'hdmv_pgs_subtitle',
        'dvd_subtitle',
        'dvb_subtitle',
        'xsub',
        'pgssub',
        'dvdsub',
        'dvbsub',
      }.contains(codec.toLowerCase());
  bool get text => type == 'sub' && !image;
  String get label => [
    '#$id',
    if (language != title && !title.startsWith('$language · ')) language,
    title,
    if (cc) 'CC',
    if (forced) 'Forced',
    if (title.isEmpty && language.isEmpty) codec,
  ].where((part) => part.isNotEmpty).join(' · ');
}

class PlaybackSnapshot {
  const PlaybackSnapshot({
    this.position = 0,
    this.duration = 0,
    double? buffer,
    this.volume = 50,
    this.speed = 1,
    this.delay = 0,
    this.paused = false,
    this.muted = false,
    this.buffering = false,
    this.eof = false,
    this.subtitle = '',
    this.subtitleStartMs = 0,
    this.subtitleEndMs = 0,
    this.frameReady = false,
    this.displayAspect = 0,
    this.width = 0,
    this.height = 0,
    this.fps = 0,
    int? dropped,
    this.decoder = '',
    this.codec = '',
    this.audio = '',
    this.color = '',
    this.tracks = const [],
    this.recovery = 0,
  }) : buffer = buffer ?? 0,
       dropped = dropped ?? 0,
       bufferKnown = buffer != null,
       droppedKnown = dropped != null;

  final double position, duration, buffer, volume, speed, delay, fps, recovery;
  final bool bufferKnown, droppedKnown;
  final bool paused, muted, buffering, eof, frameReady;
  final String subtitle;
  final int subtitleStartMs, subtitleEndMs;
  final double displayAspect;
  final int width, height, dropped;
  final String decoder, codec, audio, color;
  final List<MediaTrack> tracks;
  MediaTrack? selected(String type) => tracks.where((t) => t.type == type && t.selected).firstOrNull;
}

class PlaybackEvent {
  const PlaybackEvent(
    this.generation,
    this.name,
    this.state, {
    this.message = '',
    this.elapsedMs = 0,
    this.seekId = 0,
  });
  final int generation, seekId;
  final String name, message;
  final double elapsedMs;
  final PlaybackSnapshot state;
}

class Engine {
  final _events = StreamController<PlaybackEvent>.broadcast();
  final _requests = <int, Completer<Object?>>{};
  final _mail = ReceivePort();
  final _ready = Completer<SendPort>();
  final _stopped = Completer<void>();
  final _clock = Stopwatch()..start();
  PlaybackSnapshot _last = const PlaybackSnapshot();
  int _generation = 0, _revision = 0, _wanted = 0, _lastSeekMs = -1000;
  ({int id, double target, int sent})? _pending;
  bool _remoteFile = false, _torrent = false;
  double _seekPreroll = 0;
  MediaTransport? _transport;
  String? _stream;
  int _serial = 0;
  bool _closing = false;
  Stream<PlaybackEvent> get events => _events.stream;

  Engine._();

  static Future<Engine> create(
    String? dll,
    int window, {
    bool headlessGpu = false,
    Map<String, String>? mobileOptions,
  }) async {
    final engine = Engine._();
    engine._mail.listen(engine._message);
    await Isolate.spawn(
      _serve,
      (engine._mail.sendPort, dll, window, headlessGpu, mobileOptions),
      onExit: engine._mail.sendPort,
      onError: engine._mail.sendPort,
      debugName: 'libmpv',
    );
    await engine._ready.future;
    return engine;
  }

  void _message(dynamic value) {
    if (value is SendPort) {
      _ready.complete(value);
    } else if (value is PlaybackEvent) {
      if (value.generation != _generation) return;
      if (value.name == 'seeked') {
        if (_pending?.id == value.seekId) {
          _pending = null;
          _lastSeekMs = _clock.elapsedMilliseconds;
        }
        if (value.seekId != _wanted) return;
      }
      _last = value.state;
      _events.add(value);
    } else if (value is (int, double, int?, bool)) {
      final (id, seconds, ticket, cached) = value;
      if (id == _wanted) unawaited(_prepareSeek(id, seconds, ticket, cached));
    } else if (value is (int, Object?, String?)) {
      final (ticket, result, error) = value;
      final reply = _requests.remove(ticket)!;
      if (error != null) {
        reply.completeError(StateError(error));
      } else {
        reply.complete(result);
      }
    } else {
      final issue = StateError(value is List ? value.first : '播放线程已退出');
      if (!_ready.isCompleted) _ready.completeError(issue);
      for (final request in _requests.values) {
        request.completeError(issue);
      }
      _requests.clear();
      if (!_closing && value != null) _events.addError(issue);
      if (value == null) {
        _mail.close();
        _events.close();
        _stopped.complete();
      }
    }
  }

  Future<void> _prepareSeek(int id, double seconds, int? ticket, bool cached) async {
    try {
      if (ticket != null) {
        await _transport!.call('btSeek', {'stream': _stream, 'ticket': ticket});
      } else {
        await _transport!.call('seek', {'stream': _stream, 'seconds': seconds, 'cached': cached});
      }
    } catch (e) {
      if (id == _wanted) _events.add(PlaybackEvent(_generation, 'error', _last, message: e.toString()));
    }
  }

  Future<Object?> call(String action, [Object? data]) async {
    final out = await _ready.future;
    if (_closing || _stopped.isCompleted) throw StateError('播放线程已关闭');
    final ticket = ++_serial;
    final answer = _requests[ticket] = Completer<Object?>();
    out.send((ticket, action, data));
    return answer.future;
  }

  Future<void> load(
    String source, {
    required int generation,
    double start = 0,
    bool pause = false,
    double volume = 50,
    bool muted = false,
    double speed = 1,
    bool hls = false,
    int torrentBytes = 0,
    int budgetMiB = 256,
    MediaTransport? transport,
    String? stream,
  }) async {
    _cancelSeek();
    _generation = generation;
    _transport = transport;
    _stream = stream;
    _remoteFile = !hls && (source.startsWith('https://') || source.startsWith('http://'));
    // Local TS has no keyframe index. Seeking directly to the timestamp can
    // skip forward to the next keyframe, past the requested video frame.
    _seekPreroll = !hls && !_remoteFile && source.toLowerCase().endsWith('.ts') ? 2 : 0;
    _torrent = torrentBytes > 0;
    _last = const PlaybackSnapshot();
    await call('load', {
      'generation': generation,
      'source': source,
      'seekPreroll': _seekPreroll,
      'start': start,
      'pause': pause,
      'volume': volume,
      'muted': muted,
      'speed': speed,
      'hls': hls,
      'torrentBytes': torrentBytes,
      'budgetMiB': budgetMiB,
      'relay': stream != null && !_torrent,
    });
  }

  Future<void> set(String key, Object value) async => await call('set', (key, value));
  Future<void> setSubtitlePreroll({required bool image}) =>
      set('file-local-options/hr-seek-demuxer-offset', max(_seekPreroll, image ? 1.0 : 0.0));
  Future<void> command(List<String> arguments) async => await call('command', arguments);

  void _cancelSeek() {
    _wanted = ++_revision;
    _pending = null;
    _lastSeekMs = -1000;
  }

  Future<void> seek(double seconds, {Future<void>? prepare}) async {
    final id = ++_revision;
    final now = _clock.elapsedMilliseconds;
    final pending = _pending;
    // A → B → A while waiting for a piece must keep the first A alive.
    if (_torrent && pending != null && pending.target == seconds && now - pending.sent < 1000) {
      _wanted = pending.id;
      await prepare;
      return;
    }
    _wanted = id;
    final distance = seconds - _last.position;
    final distant = distance.abs() > 1 && (distance < 0 || distance > _last.buffer);
    final group = _remoteFile && distant && (pending != null || now - _lastSeekMs <= 400);
    if (prepare != null) await prepare;
    if (group && id == _wanted) {
      final quiet = _torrent && pending != null ? 150 : 64;
      final wait = now + quiet - _clock.elapsedMilliseconds;
      if (wait > 0) await Future<void>.delayed(Duration(milliseconds: wait));
    }
    if (id != _wanted) return;
    int? ticket;
    if (_torrent) {
      final arm = await _transport!.call('btSeekArm', {'stream': _stream});
      if (id != _wanted) return;
      ticket = arm['ticket'];
    }
    _pending = (id: id, target: seconds, sent: _clock.elapsedMilliseconds);
    await call('seek', (id, seconds, ticket));
  }

  Future<void> stop() {
    _cancelSeek();
    return command(['stop']);
  }

  Future<void> dispose() async {
    if (_closing || _stopped.isCompleted) return _stopped.future;
    _cancelSeek();
    _closing = true;
    (await _ready.future).send(null);
    await _stopped.future;
  }

  static void _serve((SendPort, String?, int, bool, Map<String, String>?) config) {
    final (out, dll, window, headlessGpu, mobileOptions) = config;
    final host = _EngineHost(out, MpvApi(dll), mobileOptions);
    try {
      host.open(window, headlessGpu);
    } catch (_) {
      host.close();
      rethrow;
    }
    host.incoming.listen((dynamic input) async {
      if (input == null) {
        host.close();
        return;
      }
      final (id, action, data) = input as (int, String, Object?);
      try {
        final result = host.run(action, data);
        out.send((id, result is Future ? await result : result, null));
      } catch (e) {
        out.send((id, null, e.toString()));
      }
    });
    out.send(host.incoming.sendPort);
  }
}

class _EngineHost {
  _EngineHost(this.out, this.api, this.mobileOptions);
  final Map<String, String>? mobileOptions;
  bool get mobile => mobileOptions != null;
  final MpvApi api;
  final SendPort out;
  final incoming = ReceivePort();
  final watch = Stopwatch()..start();
  Timer? _timer;
  Timer? _speedTimer;
  ({double duration, double change})? _queuedSpeed;
  final _queueClock = Stopwatch();
  int _generation = 0, _expected = 0, _current = 0;
  int _requestTime = 0;
  int _seekId = 0;
  int? _interrupt;
  double _target = 0;
  bool _relay = false;
  bool _loaded = false, _started = false, _seeking = false;
  bool _frameReady = false;
  bool _seekEvent = false, _closed = false;
  bool _dirty = true;
  double _lastPosition = 0;
  int _videoWidth = 0, _videoHeight = 0;
  double _fps = 0, _displayAspect = 0;
  String _videoCodec = '', _audioCodec = '', _decoder = '', _color = '';
  List<MediaTrack> _tracks = [];
  _Recovery? _recovery;

  void open(int window, bool headlessGpu) {
    if (mobileOptions case final options?) {
      api.start(
        options,
        _drain,
        disableOptional: const ['load-scripts', 'osc', 'ytdl', 'curl-enabled'],
        poll: true,
      );
      return;
    }
    final options = {
      for (final key in [
        'config',
        'load-scripts',
        'load-stats-overlay',
        'load-auto-profiles',
        'load-console',
        'load-commands',
        'load-select',
        'load-context-menu',
        'load-positioning',
        'ytdl',
        'osc',
        'terminal',
        'input-default-bindings',
        'input-vo-keyboard',
        'input-media-keys',
        'input-cursor',
        'drag-and-drop',
        'autoload-files',
        'autocreate-playlist',
        'load-unsafe-playlists',
        'access-references',
        'ordered-chapters',
        'resume-playback',
        'save-position-on-quit',
        'cache-on-disk',
        'cache-pause-initial',
        'interpolation',
      ])
        key: 'no',
      'osd-level': '0',
      'idle': 'yes',
      'keep-open': 'no',
      'volume-max': '100',
      'screenshot-format': 'png',
      'tls-verify': 'yes',
      'network-timeout': '12',
      'hr-seek': 'absolute',
      'user-agent': 'Togata/3.0',
      'cache-secs': '20',
      if (Platform.numberOfProcessors > 8) 'vd-lavc-threads': '8',
      'demuxer': 'lavf',
      'stream-lavf-o': 'protocol_whitelist=[http,tcp]',
      'demuxer-lavf-o': 'protocol_whitelist=[http,tcp]',
      'demuxer-max-bytes': '96MiB',
      'demuxer-max-back-bytes': '24MiB',
      'cache-pause-wait': '0.6',
      'hwdec-software-fallback': 'yes',
      'keepaspect': 'yes',
      'scale': 'ewa_lanczossharp',
      'cscale': 'ewa_lanczos',
      'dscale': 'mitchell',
      'scale-antiring': '0.35',
      'cscale-antiring': '0.3',
      'correct-downscaling': 'yes',
      'sigmoid-upscaling': 'yes',
      if (window == 0) ...{
        'vo': 'null',
        'ao': 'null',
        'hwdec': !headlessGpu
            ? 'no'
            : Platform.isMacOS
            ? 'videotoolbox-copy'
            : 'd3d11va-copy',
      } else if (Platform.isMacOS) ...{
        'vo': 'libmpv',
        'hwdec': 'videotoolbox-copy',
      } else ...{
        'wid': '$window',
        'vo': 'gpu-next',
        'gpu-api': 'd3d11',
        'gpu-context': 'd3d11',
        'hwdec': 'd3d11va,d3d11va-copy',
        'target-colorspace-hint': 'auto',
        'tone-mapping': 'auto',
        'd3d11-warp': 'auto',
        'dither-depth': 'auto',
      },
    };
    api.start(options, _drain, watchSubtitleTiming: true);
    if (Platform.isMacOS && window != 0) api.attachTexture();
  }

  void close() {
    _closed = true;
    _loaded = false;
    incoming.close();
    _timer?.cancel();
    _speedTimer?.cancel();
    api.dispose();
  }

  // AAudio preserves the queue across user and cache pauses.
  void _runSpeedSync(bool playing) {
    if (_queueClock.isRunning == playing) return;
    if (playing) {
      _queueClock.start();
      _speedTimer = Timer.periodic(const Duration(milliseconds: 8), (_) => _updateSpeedSync());
    } else {
      _queueClock.stop();
      _speedTimer?.cancel();
      _speedTimer = null;
    }
  }

  void _updateSpeedSync({bool reset = false}) {
    final queued = _queuedSpeed;
    if (queued == null) return;
    final remaining = queued.duration - _queueClock.elapsedMicroseconds / 1e6;
    if (reset || remaining <= 0) {
      _runSpeedSync(false);
      _queuedSpeed = null;
      // Restore smoothing before removing a still-large offset on release.
      api.set('autosync', mobileOptions!['autosync']!);
      api.set('audio-delay', 0);
      return;
    }
    api.set('audio-delay', remaining * queued.change);
  }

  void _holdSpeed(double speed) {
    // A quick release leaves mixed rates in the queue. Applying a second
    // full-queue correction would stall the frames already scheduled.
    if (_queuedSpeed != null) {
      _updateSpeedSync(reset: true);
      return api.set('speed', speed);
    }
    final change = speed - api.number('speed');
    final before = api.number('audio-pts', double.nan);
    api.set('speed', speed);
    final after = api.number('audio-pts', double.nan);
    // mpv subtracts speed × output latency from the written audio PTS. The
    // jump measures how much audio is still playing at the previous speed.
    final queued = (before - after) / change;
    // Leave short outputs alone and exclude missing or discontinuous PTS.
    if (!(queued >= .15 && queued <= .5)) return;
    _queueClock.reset();
    _queuedSpeed = (duration: queued, change: change);
    _updateSpeedSync();
    // Follow the corrected clock while the old samples drain. Normal
    // smoothing would defer the same stall until the end of the transition.
    api.set('autosync', 3);
    _runSpeedSync(!api.flag('pause') && !api.flag('paused-for-cache'));
  }

  Object? run(String action, dynamic data) {
    switch (action) {
      case 'load':
        _load(data as Json);
      case 'seek':
        _drain();
        if (!_loaded) throw StateError('影片还没有加载完成。');
        _updateSpeedSync(reset: true);
        final (id, seconds, ticket) = data as (int, double, int?);
        final outside =
            (_relay || ticket != null) && outsideCache(api.property('demuxer-cache-state'), seconds);
        _requestTime = watch.elapsedMicroseconds;
        _target = seconds;
        _seekId = id;
        _interrupt = outside ? ticket : null;
        _seeking = true;
        _seekEvent = false;
        if (_recovery != null) {
          _recovery!.seek(seconds);
          api.set('file-local-options/cache-pause-wait', _recovery!.seconds);
        }
        api.set('time-pos', seconds);
        if (_relay) out.send((id, seconds, null, !outside));
      case 'holdSpeed':
        _holdSpeed(data as double);
      case 'set':
        if (data.$1 == 'aid' || data.$1 == 'speed') _updateSpeedSync(reset: true);
        api.set(data.$1, data.$2);
        if (data.$1 == 'pause' && _queuedSpeed != null) {
          _runSpeedSync(data.$2 == false && !api.flag('paused-for-cache'));
        }
      case 'command':
        return api.command(data as List<String>);
      case 'get':
        return api.property(data);
      case 'cues':
      case 'contextCues':
        return api.cues(data, context: action == 'contextCues');
      default:
        throw ArgumentError.value(action);
    }
    return null;
  }

  void _load(Json options) {
    final String url = options['source'];
    final isFile = isDesktopFile(url, macOS: Platform.isMacOS || Platform.isAndroid);
    if (!isFile) {
      final match = _relayAddress.firstMatch(url);
      final port = match == null ? 0 : int.parse(match[1]!);
      if (port < 1024 || port > 65535) {
        throw const FormatException('请先通过应用内中继核验播放地址。');
      }
    }
    if (options['hls'] && (isFile || !(url.endsWith('/index.m3u8') || url.endsWith('/0.m3u8')))) {
      throw const FormatException('只允许播放已核验的 HLS 中继。');
    }
    _timer?.cancel();
    _loaded = _started = _seeking = _seekEvent = false;
    _frameReady = false;
    _interrupt = null;
    _relay = options['relay'];
    _lastPosition = 0;
    _current = _expected = 0;
    _dirty = true;
    _generation = options['generation'];
    _recovery = options['torrentBytes'] > 0
        ? _Recovery(options['torrentBytes'], options['budgetMiB'], options['start'])
        : null;
    api.set('pause', options['pause']);
    api.set('volume', options['volume']);
    api.set('mute', options['muted']);
    api.set('speed', options['speed']);
    // mpv may select an English track before CaptionSession chooses the
    // original or translated display. Keep decoding, but defer presentation.
    api.set('sub-visibility', false);
    api.set('sid', mobile ? 'no' : 'auto');
    api.set('aid', 'auto');
    api.set('sub-delay', 0);
    // sub-add inherits the current file's demuxer options.
    const formats =
        'mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts,mpeg,mpegvideo,avi,flv,asf,ogg,av1,obu,srt,ass,webvtt';
    final local = [
      if (options['seekPreroll'] > 0) 'hr-seek-demuxer-offset=' + options['seekPreroll'].toString(),
      // A compressed 200 response to a byte-range request hides the file size
      // and makes libmpv treat an otherwise seekable HTTP video as a live stream.
      if (!isFile && !_relay && !options['hls'] && _recovery == null)
        'http-header-fields-append=Accept-Encoding: identity',
      if (options['hls']) ...[
        'access-references=yes',
        'demuxer-lavf-format=hls',
        'demuxer-lavf-o-add=http_multiple=0',
      ] else if (!mobile)
        'demuxer-lavf-o-add=[format_whitelist=[$formats]]',
      if (_recovery != null) ...[
        'cache=yes',
        'cache-secs=240',
        'cache-pause=yes',
        'cache-pause-wait=0.5',
        'network-timeout=85',
        'demuxer-max-back-bytes=32MiB',
        'demuxer-max-bytes=' + options['budgetMiB'].toString() + 'MiB',
      ],
      if (options['start'] > 0) 'start=' + options['start'].toString(),
    ];
    _requestTime = watch.elapsedMicroseconds;
    final result = api.command([
      'loadfile',
      url,
      'replace',
      if (local.isNotEmpty) ...['-1', local.join(',')],
    ]) as Json;
    _expected = result['playlist_entry_id'];
  }

  bool get current => _expected > 0 && _current == _expected;

  void _drain() {
    if (_closed) return;
    if (api.detached) return close();
    bool refresh = false;
    while (true) {
      final event = api.nextEvent();
      switch (event.id) {
        case 0:
          if (refresh && current && _loaded) _publish('state');
          return;
        case 1: // MPV_EVENT_SHUTDOWN
          return close();
        case 6:
          _current = event.data.cast<Int64>().value;
        case 7:
          final end = event.data.cast<FileEnd>().ref;
          if (end.entry != _expected) continue;
          _timer?.cancel();
          _loaded = false;
          _expected = 0;
          if (end.reason == 0) {
            _publish('ended');
          } else if (end.reason == 4 || end.reason == 5) {
            _failure(end.reason == 5 ? '不支持自动展开播放列表。' : api.error(end.error));
          }
        case 8 when current:
          _loaded = _dirty = true;
          _publish('loaded');
        case 17 || 18:
          _dirty = true;
        case 20 when current:
          _seekEvent = _seeking;
          if (_seekEvent && _interrupt != null) {
            out.send((_seekId, _target, _interrupt, false));
            _interrupt = null;
          }
        case 21 when current && _loaded:
          if (!_started) {
            _started = true;
            _dirty = true;
            _publish('started');
            _timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
              if (current && _loaded) _publish('tick');
            });
          } else if (_seekEvent) {
            // An old restart may already be queued when the last seek is sent.
            final tolerance = _fps > 0 ? (2 / _fps).clamp(.08, .5) : .25;
            // During playback the clock can already be several frames ahead
            // when a restart arrives, especially at higher playback speeds.
            final ahead = api.flag('pause') ? 0.0 : .1 * api.number('speed', 1);
            final offset = api.number('time-pos', -1) - _target;
            if (offset < -tolerance || offset > tolerance + ahead) continue;
            _seeking = _seekEvent = false;
            _publish('seeked');
          }
        case 22:
          if (event.userData == 1) _dirty = true;
          refresh = true;
        case 24:
          _failure('播放事件队列溢出，请重新打开影片。');
      }
    }
  }

  void _failure(String message) {
    out.send(PlaybackEvent(_generation, 'error', const PlaybackSnapshot(), message: message));
  }

  String _text(String key) => api.property(key)?.toString() ?? '';

  void _publish(String name) {
    // mpv can hold its core lock while writing a full pipe. Don't let a
    // speculative property refresh prevent the isolate from receiving abort.
    final now = watch.elapsedMicroseconds;
    if (_dirty && current) {
      _dirty = false;
      _videoWidth = api.number('width').toInt();
      _videoHeight = api.number('height').toInt();
      if (mobile) {
        final width = api.number('video-out-params/dw', _videoWidth.toDouble());
        final height = api.number('video-out-params/dh', _videoHeight.toDouble());
        if (width > 0 && height > 0) {
          final rotate = api.number('video-out-params/rotate').toInt();
          _displayAspect = rotate % 180 == 0 ? width / height : height / width;
        }
      }
      _fps = api.number('container-fps');
      _decoder = _text('hwdec-current');
      _videoCodec = _text('current-tracks/video/codec');
      _audioCodec = _text('current-tracks/audio/codec');
      _color = [
        for (final key in ['pixelformat', 'primaries', 'gamma']) _text('video-params/$key'),
      ].where((s) => s.isNotEmpty).join(' · ');
      final list = api.property('track-list') as List?;
      _tracks = [for (final row in list ?? const []) MediaTrack(row)];
    }
    _lastPosition = api.number('time-pos', _lastPosition);
    final duration = api.number('duration');
    final paused = api.flag('pause');
    final waiting = api.flag('paused-for-cache');
    if (_queuedSpeed != null) _runSpeedSync(!paused && !waiting);
    final policy = _recovery;
    if (policy != null && _started && !_seeking && !paused && current) {
      final old = policy.seconds;
      policy.observe(now ~/ 1000, _lastPosition, duration, waiting);
      if (old != policy.seconds) api.set('file-local-options/cache-pause-wait', policy.seconds);
    }
    // A loaded demuxer, audio restart or advertised resolution isn't proof of
    // a decoded picture. Even progressive frames expose interlaced == false.
    if (mobile && !_frameReady && _started && _videoWidth > 0 && _videoHeight > 0) {
      _frameReady =
          api.property('video-frame-info/interlaced') is bool &&
          !api.flag('current-tracks/video/albumart') &&
          !api.flag('current-tracks/video/image');
    }
    final subtitle = mobile && _tracks.any((track) => track.text && track.selected) ? _text('sub-text') : '';
    int cueTime(String property) {
      if (subtitle.isEmpty) return 0;
      final value = api.number(property);
      return value.isFinite && value > 0 && value <= 1e9 ? (value * 1000).round() : 0;
    }

    final buffer = api.number('demuxer-cache-duration', double.nan);
    final dropped = api.number('frame-drop-count', double.nan);
    final state = PlaybackSnapshot(
      position: _lastPosition,
      duration: duration,
      paused: paused,
      buffering: waiting || mobile && api.flag('seeking'),
      eof: mobile && api.flag('eof-reached'),
      displayAspect: _displayAspect,
      frameReady: _frameReady,
      subtitle: subtitle.length <= 4096 ? subtitle : subtitle.substring(0, 4096),
      subtitleStartMs: cueTime('sub-start'),
      subtitleEndMs: cueTime('sub-end'),
      buffer: buffer.isFinite ? buffer : null,
      dropped: dropped.isFinite ? dropped.toInt() : null,
      speed: api.number('speed', 1),
      volume: api.number('volume'),
      muted: api.flag('mute'),
      delay: api.number('sub-delay'),
      width: _videoWidth,
      height: _videoHeight,
      fps: _fps,
      codec: _videoCodec,
      audio: _audioCodec,
      color: _color,
      decoder: _decoder,
      tracks: _tracks,
      recovery: policy?.seconds ?? 0,
    );
    out.send(
      PlaybackEvent(
        _generation,
        name,
        state,
        elapsedMs: (now - _requestTime) / 1000,
        seekId: name == 'seeked' ? _seekId : 0,
      ),
    );
  }
}

bool outsideCache(Object? state, double seconds) {
  if (state is! Json || state['seekable-ranges'] is! List) return false;
  for (final range in state['seekable-ranges']) {
    if (range case {'start': num start, 'end': num end}) {
      if (start > end || !start.isFinite || !end.isFinite || start <= seconds && seconds <= end) return false;
    } else {
      return false;
    }
  }
  return true;
}

class _Recovery {
  _Recovery(this.bytes, this.budget, this._target);
  final int bytes, budget;
  double? _target, _first;
  int? _stall, _last;
  int _hits = 0;
  double seconds = .5;

  void seek(double target) {
    _target = target;
    _first = null;
    _stall = null;
    seconds = .5;
  }

  void observe(int now, double position, double duration, bool waiting) {
    if (_target != null) {
      if (!waiting && (position - _target!).abs() < 2) _first ??= position;
      if (_first == null || position < _first! + .5) return;
      _target = null;
    }
    if (waiting) {
      if (_stall == null && _hits < 2) _hits++;
      _stall ??= now;
      if (now - _stall! >= 20000 && seconds > 6) seconds = 6;
    } else {
      if (_stall != null) _last = now;
      _stall = null;
      if (_last != null && now - _last! >= 90000) _hits = 0;
      final ceiling = duration > 0 ? (.7 * budget * 1048576 * duration / bytes).floor().clamp(2, 24) : 24;
      seconds = (12 + 6 * _hits).clamp(2, ceiling).toDouble();
    }
  }
}
