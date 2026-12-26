import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import '../player/mpv_api.dart';
import 'pcm_pipe.dart';

part 'clip_input.dart';

const speechWindowMs = 8000;
const bytesPerMs = 32; // 16 kHz, signed 16-bit mono
const _decodeError = FormatException('无法解码当前音轨，请检查播放组件和片源。');

// 'relay' is provenance from the active Rust session, never inferred from a URL.
// Reject BT's video.* route even if the caller incorrectly marks it as a relay.
class SpeechSource {
  SpeechSource({
    required this.media,
    required this.audioId,
    required this.relay,
    required this.hls,
    required this.bt,
    bool btReader = false,
  }) {
    if (bt && !(btReader && relay && !hls) || !bt && btReader)
      throw const FormatException('听译会干扰 BT 定位，请换用普通线路或本机影片。');
    if (audioId <= 0 || audioId > 0x7fffffff) throw const FormatException('请先选择影片音轨。');
    if (relay) {
      final match = (bt ? _secondary : _relay).firstMatch(media);
      if (match != null &&
          int.parse(match[1]!) >= 1024 &&
          int.parse(match[1]!) <= 65535 &&
          media.endsWith('.m3u8') == hls)
        return;
    } else if (!hls && _local.hasMatch(media) && _extension.hasMatch(media)) {
      return;
    }
    throw const FormatException('听译只支持本机影片和应用已核验的普通中继。');
  }

  static final _secondary = RegExp(
    r'^http://127\.0\.0\.1:([1-9]\d{3,4})/[a-f0-9]{48}/speech\.[A-Za-z0-9]{1,8}$',
  );
  static final _relay = RegExp(
    r'^http://127\.0\.0\.1:([1-9]\d{3,4})/[a-f0-9]{48}/(?:index\.m3u8|movie\.(?:mp4|webm)|0(?:\.(?:m3u8|mp4|m4v|mov|mkv|webm|avi|ogv|ts))?)$',
  );
  static final _local = Platform.isWindows
      ? RegExp(r'^[A-Za-z]:[\\/][^:\x00-\x1f]+$')
      : RegExp(r'^/(?!/)[^\x00-\x1f]+$');
  static final _extension = RegExp(
    r'\.(?:mp4|m4v|mov|mkv|webm|avi|ogv|ts|m2ts|flv|wmv|mpg|mpeg)$',
    caseSensitive: false,
  );

  final String media;
  final int audioId;
  final bool relay, hls, bt;
}

abstract interface class ClipDecoder {
  Future<Uint8List> decode(SpeechSource source, int startMs, int lengthMs);
  void cancel();
}

class MpvClipDecoder implements ClipDecoder {
  MpvClipDecoder({String? library}) : library = library ?? (Platform.isAndroid ? 'libmpv.so' : null);
  final String? library;
  SendPort? _cancel;
  bool _cancelled = false;

  @override
  void cancel() {
    _cancelled = true;
    _cancel?.send(null);
  }

  @override
  Future<Uint8List> decode(SpeechSource source, int startMs, int lengthMs) async {
    if (_cancelled || startMs < 0 || lengthMs <= 0 || lengthMs > speechWindowMs) throw _decodeError;
    final output = Uint8List(lengthMs * bytesPerMs);
    final pipe = PcmPipe.open();
    final control = ReceivePort();
    control.listen((message) {
      _cancel = message as SendPort;
      if (_cancelled) cancel();
    });
    var count = 0;
    // mpv can block on a full pipe, including while destroying the player.
    // Always drain from another isolate through the very end of teardown.
    final reader = Timer.periodic(const Duration(milliseconds: 4), (_) {
      count = pipe.drain(output, count);
      if (count > output.length + 32768) cancel();
    });
    final deadline = Timer(Duration(seconds: source.bt ? 6 : 14), cancel);
    try {
      await _spawn((source, startMs, lengthMs, library, pipe.path, control.sendPort));
      count = pipe.drain(output, count);
      if (_cancelled || count < bytesPerMs * min(100, lengthMs)) throw _decodeError;
      return Uint8List.sublistView(output, 0, min(count ~/ bytesPerMs * bytesPerMs, output.length));
    } catch (_) {
      output.fillRange(0, output.length, 0);
      throw _decodeError;
    } finally {
      deadline.cancel();
      reader.cancel();
      _cancel = null;
      control.close();
      pipe.close();
    }
  }
}

typedef _Input = (SpeechSource, int, int, String?, String, SendPort);
Future<void> _spawn(_Input input) => Isolate.run(() => _decode(input), debugName: 'speech-mpv');

Future<void> _decode(_Input input) async {
  final (source, startMs, lengthMs, library, pipe, control) = input;
  if (!source.relay &&
      FileSystemEntity.typeSync(source.media, followLinks: false) != FileSystemEntityType.file) {
    throw _decodeError;
  }
  final api = MpvApi(library);
  final inputGuard = source.relay ? _ClipInput(Uri.parse(source.media)) : null;
  final cancel = ReceivePort();
  final done = Completer<void>();
  cancel.listen((_) {
    inputGuard?.close();
    if (!done.isCompleted) done.complete();
  });
  control.send(cancel.sendPort);
  var verified = false, settling = false;
  void poll() {
    if (done.isCompleted) return;
    try {
      while (true) {
        final event = api.nextEvent();
        if (event.id == 0) {
          if (verified && api.flag('eof-reached')) {
            // mpv can mark EOF before its PCM writer flushes a short clip.
            // Drain for one more poll before tearing down the audio output.
            if (!settling) {
              settling = true;
              return;
            }
            if (api.number('current-tracks/audio/id', -1) != source.audioId) throw _decodeError;
            done.complete();
          }
          return;
        }
        if (event.id == 1) throw _decodeError;
        if (event.id == 8) {
          if (api.number('current-tracks/audio/id', -1) != source.audioId ||
              api.flag('current-tracks/audio/external'))
            throw _decodeError;
          verified = true;
        }
        if (event.id == 7) {
          if (!verified || event.data.cast<FileEnd>().ref.reason != 0) throw _decodeError;
          done.complete();
          return;
        }
      }
    } catch (error, stack) {
      done.completeError(error, stack);
    }
  }

  // Only rewritten playlists from the application's current Rust relay can
  // reference secondary resources. File demuxers never get network protocols.
  const formats = 'mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts,mpeg,mpegvideo,avi,flv,asf,ogg';
  final protocols = source.hls ? 'http,tcp,crypto' : (source.relay ? 'http,tcp' : 'file');
  final allowed = 'protocol_whitelist=%${protocols.length}%$protocols';
  try {
    final media = inputGuard == null ? source.media : await inputGuard.open();
    if (done.isCompleted) throw _decodeError;
    api.start(
      {
        for (final name in [
          'config',
          'terminal',
          'input-default-bindings',
          'autoload-files',
          'sub-auto',
          'audio-file-auto',
          'resume-playback',
          'save-position-on-quit',
          'cache-on-disk',
          'load-unsafe-playlists',
          'ordered-chapters',
          'cache',
          'vid',
          'sid',
          'hwdec',
          'ao-pcm-waveheader',
        ])
          name: 'no',
        'access-references': source.hls ? 'yes' : 'no',
        'network-timeout': '5',
        'demuxer': 'lavf',
        'demuxer-lavf-o': source.hls
            ? '$allowed,http_multiple=0'
            : '$allowed,format_whitelist=%${formats.length}%$formats',
        'stream-lavf-o': allowed,
        if (source.hls) 'demuxer-lavf-format': 'hls',
        'demuxer-max-bytes': '4MiB',
        'demuxer-max-back-bytes': '1MiB',
        'demuxer-readahead-secs': '1',
        'idle': 'yes',
        'osd-level': '0',
        'vo': 'null',
        'ao': 'pcm',
        'ao-pcm-file': pipe,
        'audio-samplerate': '16000',
        'audio-format': 's16',
        'audio-channels': 'mono',
        'aid': source.audioId.toString(),
        // Keep track information available through EOF, including short clips.
        'pause': 'no',
        'keep-open': 'yes',
        'audio-buffer': '0.05',
        'gapless-audio': 'no',
        'hr-seek': 'yes',
        'start': (startMs / 1000).toStringAsFixed(3),
        'length': (lengthMs / 1000).toStringAsFixed(3),
      },
      poll,
      disableOptional: const ['load-scripts', 'osc', 'ytdl', 'curl-enabled', 'autocreate-playlist'],
      poll: true,
    );
    api.command(['loadfile', media, 'replace']);
    await done.future;
  } finally {
    cancel.close();
    inputGuard?.close();
    api.dispose();
  }
}
