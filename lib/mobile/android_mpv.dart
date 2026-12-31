import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../player/engine.dart';
import '../worker.dart';

/// Local files and loopback streams have disjoint protocol sets. Only the
/// playlists rewritten by the Rust relay may reference secondary resources.
Map<String, String> mobileMpvOptions({required bool remote, required bool hls, required bool bt}) {
  const formats = 'mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts,mpeg,mpegvideo,avi,flv,asf,ogg';
  final protocols = hls ? 'http,tcp,crypto' : (remote ? 'http,tcp' : 'file');
  final whitelist = 'protocol_whitelist=%${protocols.length}%$protocols';
  return {
    'config': 'no',
    'terminal': 'no',
    'input-default-bindings': 'no',
    'autoload-files': 'no',
    'sub-auto': 'no',
    'audio-file-auto': 'no',
    'resume-playback': 'no',
    'save-position-on-quit': 'no',
    'cache-on-disk': 'no',
    'load-unsafe-playlists': 'no',
    'access-references': hls ? 'yes' : 'no',
    'network-timeout': bt ? '75' : '12',
    'demuxer': 'lavf',
    'demuxer-lavf-o': hls ? whitelist : '$whitelist,format_whitelist=%${formats.length}%$formats',
    'stream-lavf-o': whitelist,
    if (hls) 'demuxer-lavf-format': 'hls',
    'idle': 'yes',
    'keep-open': 'yes',
    'sid': 'no',
    'sub-visibility': 'no',
    'osd-level': '0',
  };
}

/// The Android channel owns platform resources, not a second player. All mpv
/// calls, including BT seek arbitration, use the desktop playback isolate.
class AndroidMpv {
  AndroidMpv({this.createEngine = _createEngine}) {
    _host.setMethodCallHandler(_systemEvent);
  }

  static const _host = MethodChannel('app.togata/player');
  static Future<Engine> _createEngine(Map<String, String> options) =>
      Engine.create('libmpv.so', 0, mobileOptions: options);

  final Future<Engine> Function(Map<String, String>) createEngine;
  Future<void> _tail = Future.value();
  _Playback? _active;

  // A producer must not be released or replaced before mpv stops rendering to it.
  Future<T> _serial<T>(Future<T> Function() action) async {
    final before = _tail;
    final done = Completer<void>();
    _tail = done.future;
    await before;
    try {
      return await action();
    } on StateError catch (error) {
      throw PlatformException(code: 'mpv', message: error.message);
    } finally {
      done.complete();
    }
  }

  Future<int> open(
    Map<String, Object> args, {
    MediaTransport? transport,
    String? stream,
    int torrentBytes = 0,
  }) => _serial(() async {
    if (_active case final previous?) await _release(previous);
    final surface = (await _host.invokeMapMethod<String, dynamic>('openSurface', args))!;
    final id = surface['textureId'] as int;
    final url = surface['url'] as String;
    final hls = args['hls'] as bool;
    try {
      final engine = await createEngine({
        ...mobileMpvOptions(remote: url.startsWith('http://'), hls: hls, bt: transport != null),
        'wid': surface['wid'].toString(),
        'vo': 'gpu',
        'gpu-api': 'opengl',
        'gpu-context': 'android',
        'opengl-es': 'yes',
        'android-surface-size': '${surface['width']}x${surface['height']}',
        'keepaspect': 'no', // Flutter sizes the final rectangle from the display aspect.
        'hwdec': 'mediacodec,mediacodec-copy',
        'hwdec-codecs': 'h264,hevc,mpeg4,mpeg2video,vp8,vp9,av1',
        'hwdec-software-fallback': 'yes',
        // mpv sizes its queue to at least the device buffer. AudioTrack's large
        // writes leave old-speed audio queued, stalling video on a jump to 2×.
        'ao': 'aaudio,audiotrack,opensles',
        'aaudio-performance-mode': 'low-latency',
        'aaudio-buffer-capacity': '1024',
        'audio-buffer': '0.05',
        'autosync': '30',
        'volume-max': '100',
        'demuxer-max-bytes': '64MiB',
        'demuxer-max-back-bytes': '16MiB',
      });
      final session = _active = _Playback(
        id,
        engine,
        args['volume'] as double? ?? 1,
        surface['filesDir'] as String?,
      );
      session.events = engine.events.listen(
        (event) {
          session.snapshot = event.state;
          if (event.name == 'started') session.started = true;
          if (event.name == 'error') session.error = '无法播放该线路：${event.message}';
          if ((event.state.eof || event.name == 'ended') && !session.ended) {
            session.ended = true;
            unawaited(_systemPause(session));
          } else if (event.name == 'seeked' && !event.state.eof) {
            session.ended = false;
          }
        },
        onError: (Object error) {
          session.error = '播放线程异常退出，请重新打开影片。';
        },
      );
      session.playing =
          args['paused'] != true && surface['foreground'] == true && await _focus(session, true);
      await engine.load(
        url,
        generation: id,
        start: (args['positionMs'] as int) / 1000,
        pause: !session.playing,
        volume: session.volume * 100,
        speed: args['speed'] as double,
        hls: hls,
        torrentBytes: torrentBytes,
        transport: transport,
        stream: stream,
        budgetMiB: 64,
      );
      if (session.playing) await _awake(session, true);
      return id;
    } catch (_) {
      if (_active case final session?) {
        await _release(session);
      } else {
        await _host.invokeMethod<void>('closeSurface', {'textureId': id});
      }
      rethrow;
    }
  });

  Future<void> _release(_Playback session) async {
    _active = null;
    await session.events.cancel();
    await session.engine.dispose();
    await _host.invokeMethod<void>('closeSurface', {'textureId': session.id});
  }

  Future<void> close(int id) => _serial(() async {
    final session = _active;
    if (session != null && session.id == id) await _release(session);
  });

  Future<bool> _focus(_Playback session, bool enabled) async =>
      (await _host.invokeMethod<bool>('focus', {'textureId': session.id, 'enabled': enabled}))!;

  Future<void> _awake(_Playback session, bool enabled) =>
      _host.invokeMethod<void>('awake', {'textureId': session.id, 'enabled': enabled});

  Future<void> _playing(_Playback session, bool enabled, {bool transient = false}) async {
    session.resume = transient && session.playing;
    if (enabled && !await _focus(session, true)) {
      throw PlatformException(code: 'focus', message: '暂时无法获取音频焦点。');
    }
    if (enabled && session.ended) await session.engine.seek(0);
    await session.engine.set('pause', !enabled);
    session.playing = enabled;
    await _awake(session, enabled);
    if (!enabled && !transient) await _focus(session, false);
  }

  Future<void> _systemPause(_Playback session) => _serial(() async {
    if (_active == session && session.ended) await _playing(session, false);
  });

  Future<void> _systemEvent(MethodCall call) => _serial(() async {
    final session = _active;
    if (session == null || call.arguments['textureId'] != session.id) return;
    switch (call.method) {
      case 'pause':
      case 'focusLost':
        await _playing(session, false, transient: call.method == 'focusLost');
      case 'focusGained':
        if (session.resume) await _playing(session, true);
    }
  });

  _Playback _session(int id) {
    final current = _active;
    if (current == null || current.id != id) {
      throw PlatformException(code: 'stale', message: '播放会话已切换。');
    }
    return current;
  }

  Future<void> control(int id, String name, Map<String, Object> args) => _serial(() async {
    final session = _session(id);
    switch (name) {
      case 'play':
      case 'pause':
        await _playing(session, name == 'play');
      case 'seek':
        await session.engine.seek((args['positionMs'] as int) / 1000);
      case 'speed':
        if (args['hold'] == true) {
          await session.engine.call('holdSpeed', args['speed']);
        } else {
          await session.engine.set('speed', args['speed']!);
        }
      case 'capture':
        await session.capture(args['path']);
      case 'subtitleDelay':
        final seconds = args['seconds'];
        if (seconds is! num || !seconds.isFinite) {
          throw PlatformException(code: 'input', message: '字幕时间无效。');
        }
        await session.engine.set('sub-delay', seconds.toDouble().clamp(-600.0, 600.0));
      case 'audio':
      case 'subtitle':
        final audio = name == 'audio';
        final key = args['id'] as String;
        if (!audio && key.isEmpty) {
          await session.engine.set('sub-visibility', false);
          await session.engine.set('sid', 'no');
          await session.engine.setSubtitlePreroll(image: false);
          return;
        }
        final track = session.snapshot.tracks
            .where((t) => t.type == (audio ? 'audio' : 'sub') && t.id.toString() == key)
            .firstOrNull;
        if (track == null) throw PlatformException(code: 'track', message: '该轨道已不可用。');
        // Hide before switching away from a bitmap so the first text cue
        // cannot flash on the Surface underneath Flutter's translated text.
        if (!audio && !track.image) await session.engine.set('sub-visibility', false);
        await session.engine.set(audio ? 'aid' : 'sid', track.id);
        // Bitmap cues need at least a second of preroll for the display set.
        if (!audio) await session.engine.setSubtitlePreroll(image: track.image);
        if (track.image) await session.engine.set('sub-visibility', true);
      default:
        throw ArgumentError.value(name);
    }
  });

  Future<double> adjustVolume(int id, double delta) => _serial(() async {
    final session = _session(id);
    final value = (session.volume + delta).clamp(0.0, 1.0);
    await session.engine.set('volume', value * 100);
    return session.volume = value;
  });

  Future<List<Map>> subtitleCues(int id, int positionMs, bool smart) => _serial(() async {
    final session = _active;
    if (session == null || session.id != id) return <Map>[];
    final rows = await session.engine.call(smart ? 'contextCues' : 'cues', positionMs / 1000) as List;
    return rows.cast<Map>();
  });

  Map<String, dynamic> state(int id, {bool diagnostics = false}) {
    final session = _session(id);
    final current = session.snapshot;
    final buffering = !session.ended && (!session.started || current.buffering);
    List<Map<String, Object>> tracks(bool audio) => [
      for (final track in current.tracks)
        if (track.type == (audio ? 'audio' : 'sub'))
          {
            'id': track.id.toString(),
            'label': track.label,
            'selected': track.selected,
            if (!audio) 'image': track.image,
          },
    ];
    return {
      'playing': session.playing && !session.ended && !buffering && !current.paused,
      'buffering': buffering,
      'ended': session.ended,
      'positionMs': (current.position * 1000).round(),
      'durationMs': (current.duration * 1000).round(),
      'bufferedMs': ((current.position + current.buffer) * 1000).round(),
      'recovery': current.recovery,
      'frameReady': current.frameReady,
      'width': current.width,
      'height': current.height,
      if (diagnostics) ...{
        'codec': current.codec,
        'decoder': current.decoder,
        'fps': current.fps,
        'color': current.color,
        'audio': current.audio,
        if (current.bufferKnown) 'buffer': current.buffer,
        if (current.droppedKnown) 'dropped': current.dropped,
      },
      if (current.displayAspect > 0) 'aspect': current.displayAspect,
      'subtitle': current.subtitle,
      'subtitleStartMs': current.subtitleStartMs,
      'subtitleEndMs': current.subtitleEndMs,
      'audioTracks': tracks(true),
      'textTracks': tracks(false),
      'error': session.error,
    };
  }
}

class _Playback {
  _Playback(this.id, this.engine, this.volume, this.filesDir);
  final int id;
  final Engine engine;
  final String? filesDir;
  late final StreamSubscription<PlaybackEvent> events;
  PlaybackSnapshot snapshot = const PlaybackSnapshot();
  bool started = false, playing = false, resume = false, ended = false;
  String error = '';
  double volume;

  static final _frameName = RegExp(r'^Togata-[0-9]{8}-[0-9]{6}-[0-9]{3}\.png$');

  Future<void> capture(Object? path) async {
    if (!snapshot.frameReady || ended || snapshot.buffering || error.isNotEmpty) {
      throw PlatformException(code: 'capture', message: '请在画面就绪后留影。');
    }
    final root = filesDir;
    final invalid = PlatformException(code: 'capture', message: '留影路径无效。');
    if (root == null || !p.isAbsolute(root) || path is! String) throw invalid;
    final profile = p.join(root, 'profile');
    final folder = p.join(profile, 'screenshots');
    final name = p.basename(path);
    if (!_frameName.hasMatch(name) || path != p.join(folder, name)) throw invalid;
    final file = File(path);
    try {
      for (final dir in [profile, folder]) {
        final type = await FileSystemEntity.type(dir, followLinks: false);
        if (type == FileSystemEntityType.notFound) {
          await Directory(dir).create();
        } else if (type != FileSystemEntityType.directory) {
          throw invalid;
        }
      }
      final canonical = await Directory(root).resolveSymbolicLinks();
      if (await Directory(folder).resolveSymbolicLinks() != p.join(canonical, 'profile', 'screenshots')) {
        throw invalid;
      }
      // mpv overwrites its destination. Reserve this name exclusively first,
      // including against a dangling link or an existing history entry.
      await file.create(exclusive: true);
      try {
        await engine.command(['screenshot-to-file', path, 'subtitles']);
        if (await file.length() < 45) throw const FileSystemException();
      } catch (_) {
        if (await file.exists()) await file.delete();
        rethrow;
      }
    } on FileSystemException {
      throw PlatformException(code: 'capture', message: '无法保存留影，请检查剩余空间或重试。');
    }
  }
}
