import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../player/translation.dart';
import 'decoder.dart';
import 'service.dart';

typedef SpeechProfile = FutureOr<ApiProfile?> Function();
typedef SpeechApproval = Future<SpeechOptions?> Function(ApiProfile profile);
typedef _Route = ({String media, bool relay, bool hls, bool bt, bool btReader, int audioId});

/// Each confirmation covers one opened source, selected track and API. Playback
/// drives this session; a stalled clock cannot cause an unbounded upload loop.
class SpeechController extends ChangeNotifier {
  SpeechController({String? library, required this.notice, ClipDecoder Function()? decoder})
    : _decoder = decoder ?? (() => MpvClipDecoder(library: library));

  final ValueChanged<String> notice;
  final ClipDecoder Function() _decoder;
  _Route? _route;
  SpeechSource? _source;
  ApiProfile? _profile;
  SpeechOptions? _options;
  ClipDecoder? _reading;
  SpeechClient? _request;
  int _position = 0, _duration = 0, _next = 0, _epoch = 0, _routeRevision = 0;
  bool _playing = false, _disposed = false, _asking = false, _busy = false;
  final _cues = <SpeechCue>[];
  String _text = '', _status = _off;
  static const _off = '仅本次放映 · 需要单独同意发送音频';

  bool get active => _profile != null;
  String get status => _status;
  String get text => _text;

  void update({
    required String? media,
    required bool relay,
    required bool hls,
    required bool bt,
    bool btReader = false,
    required int? audioId,
    required int positionMs,
    required int durationMs,
    required bool playing,
    bool seeking = false,
  }) {
    if (_disposed) return;
    final route = media == null
        ? null
        : (media: media, relay: relay, hls: hls, bt: bt, btReader: btReader, audioId: audioId ?? 0);
    if (_route != route) {
      stop();
      _route = route;
    }
    final jump = positionMs - _position;
    _position = max(0, positionMs);
    _duration = durationMs;
    _playing = playing && !seeking;
    if (!active) return;
    if (_duration <= 0 || _position >= _duration) {
      stop();
      return;
    }
    if (seeking || jump < -350 || jump > 2200) {
      _cancel();
      _cues.clear();
      _next = _position;
    }
    if (!_playing) {
      pause();
      return;
    }
    _tick();
  }

  // Resolve the current local API only after the explicit menu action. The
  // callback must return a positive choice from the per-session consent UI.
  Future<bool> request(SpeechProfile profile, SpeechApproval approve) async {
    if (_disposed || _asking) return false;
    if (active) {
      stop();
      return false;
    }
    final revision = _routeRevision;
    final route = _route;
    if (route == null || _duration <= 0 || _position >= _duration) {
      notice('请先播放有明确时长的影片。');
      return false;
    }
    final SpeechSource source;
    try {
      source = SpeechSource(
        media: route.media,
        relay: route.relay,
        hls: route.hls,
        bt: route.bt,
        btReader: route.btReader,
        audioId: route.audioId,
      );
    } on FormatException catch (error) {
      notice(error.message);
      return false;
    }
    _asking = true;
    try {
      final ApiProfile? api;
      try {
        api = await profile();
      } catch (_) {
        if (!_disposed && revision == _routeRevision) notice('无法读取本机 API 配置，请检查后重试。');
        return false;
      }
      if (_disposed || revision != _routeRevision) return false;
      if (api == null || !api.enabled || api.key.isEmpty) {
        notice('请先在字幕翻译 API 中选择并启用兼容语音识别的配置。');
        return false;
      }
      final SpeechOptions? selection;
      try {
        selection = await approve(api);
      } catch (_) {
        if (!_disposed && revision == _routeRevision) notice('无法打开听译确认，请重试。');
        return false;
      }
      if (_disposed ||
          selection == null ||
          revision != _routeRevision ||
          _duration <= 0 ||
          _position >= _duration)
        return false;
      if (!selection.valid(api)) {
        notice('请填写有效的语音识别模型 ID。');
        return false;
      }
      _source = source;
      _profile = api;
      _options = selection;
      _next = _position;
      if (_playing) {
        _tick();
      } else {
        _render('已同意本次听译 · 继续播放后开始');
      }
      return true;
    } finally {
      _asking = false;
    }
  }

  void _tick() {
    if (_disposed || !active || !_playing) return;
    _cues.removeWhere((cue) => cue.endMs <= _position);
    final from = max(_next, _position);
    final length = min(speechWindowMs, _duration - from);
    // At most the current window plus the next one. A short clip on the
    // cache-only BT reader reduces misses at the leading edge of playback.
    final bt = _source!.bt;
    if (!_busy && from <= _position + (bt ? 2500 : 5000) && length >= 250) {
      _busy = true;
      unawaited(_work(_epoch, from, bt ? min(5000, length) : length));
    }
    _render(_busy ? '正在听译 · 点按停止' : '听译已开启 · 点按停止');
  }

  void _render(String label) {
    final line = _cues
        .where((cue) => cue.startMs <= _position && _position < cue.endMs)
        .map((cue) => cue.text)
        .join('\n');
    if (label == _status && line == _text) return;
    _status = label;
    _text = line;
    if (!_disposed) notifyListeners();
  }

  Future<void> _work(int epoch, int from, int length) async {
    final source = _source!;
    Uint8List? pcm;
    try {
      final reader = _reading = _decoder();
      pcm = await reader.decode(source, from, length);
      if (_disposed || epoch != _epoch) return;
      _reading = null;
      if (pcm.length < (length - 200) * bytesPerMs || pcm.length > length * bytesPerMs) {
        throw const FormatException();
      }
      if (_position >= from + length) {
        _next = _position;
        return;
      }
      final client = _request = SpeechClient(_profile!, _options!);
      final result = await client.listen(pcm, from);
      if (_disposed || epoch != _epoch) return;
      _cues.addAll(result.where((cue) => cue.endMs > _position));
      _next = from + length;
    } catch (error) {
      if (_disposed || epoch != _epoch) return;
      final message = error is SpeechFailure
          ? error.message
          : source.bt
          ? 'BT 已核验缓存不足或无法读取，听译已停止。请等待缓冲后重试。'
          : '听译已停止，无法读取当前影片音轨。';
      stop();
      if (!_disposed) notice(message);
    } finally {
      pcm?.fillRange(0, pcm.length, 0);
      _reading = null;
      _request?.close();
      _request = null;
      _busy = false;
      if (!_disposed && active && _playing) _tick();
    }
  }

  void _cancel() {
    final reader = _reading;
    final request = _request;
    if (reader == null && request == null) return;
    ++_epoch;
    _reading = null;
    _request = null;
    reader?.cancel();
    request?.close();
  }

  void pause() {
    if (_disposed) return;
    _playing = false;
    if (!active) return;
    _cancel();
    _render('听译已暂停 · 暂停期间不发送');
  }

  void stop() {
    if (_disposed) return;
    ++_routeRevision;
    _cancel();
    _source = null;
    _profile = null;
    _options = null;
    _cues.clear();
    _render(_off);
  }

  @override
  void dispose() {
    _disposed = true;
    _cancel();
    _route = null;
    _source = null;
    _profile = null;
    _options = null;
    _cues.clear();
    _text = '';
    super.dispose();
  }
}
