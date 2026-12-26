import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../player/translation.dart';
import 'decoder.dart';

class SpeechOptions {
  const SpeechOptions({this.model = 'whisper-1', this.segments = true, this.translate = true});
  final String model;
  final bool segments, translate;

  bool valid(ApiProfile profile) =>
      RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._/@:+-]{0,159}$').hasMatch(model) &&
      !model.contains('://') &&
      model != profile.key &&
      !(profile.key.length >= 8 && model.contains(profile.key));
}

typedef SpeechCue = ({int startMs, int endMs, String text});

class SpeechFailure implements Exception {
  const SpeechFailure(this.message);
  final String message;
}

const _invalid = SpeechFailure('识别服务没有返回可用的字幕，请检查模型和时间戳设置。');

String _clean(Object? input, ApiProfile profile, {bool translated = false}) {
  if (input is! String ||
      input.length > (translated ? 1280 : 640) ||
      input.contains('\x00') ||
      (profile.key.length >= 8 && input.contains(profile.key))) {
    throw _invalid;
  }
  return input.replaceAll(RegExp(r'[\s\x00-\x1f\x7f]+'), ' ').trim();
}

List<SpeechCue> _segments(Map<String, dynamic> response, int startMs, int lengthMs, ApiProfile profile) {
  final rows = response['segments'];
  if (rows == null || rows is List && rows.isEmpty) {
    if (rows == null && !response.containsKey('text')) throw _invalid;
    final text = _clean(response['text'] ?? '', profile);
    return text.isEmpty ? [] : [(startMs: startMs, endMs: startMs + lengthMs, text: text)];
  }
  if (rows is! List || rows.length > 32) throw _invalid;
  final cues = <SpeechCue>[];
  for (final row in rows) {
    if (row is! Map<String, dynamic>) throw _invalid;
    final Object? from = row['start'], to = row['end'];
    if (from is! num ||
        to is! num ||
        !from.isFinite ||
        !to.isFinite ||
        from < 0 ||
        to <= from ||
        from >= lengthMs / 1000 ||
        to > 60) {
      throw _invalid;
    }
    final text = _clean(row['text'], profile);
    if (text.isEmpty) continue;
    final start = startMs + (from * 1000).round();
    final end = startMs + min<int>(lengthMs, (to * 1000).round());
    if (start >= end || cues.isNotEmpty && start < cues.last.startMs) throw _invalid;
    cues.add((startMs: start, endMs: end, text: text));
  }
  return cues;
}

// WAV header only. Stream the PCM separately so no second clip-sized copy or
// filename containing any part of the movie's path enters the request.
Uint8List _wav(int size) {
  final raw = Uint8List(44);
  final view = ByteData.sublistView(raw);
  void u16(int pos, int value) => view.setUint16(pos, value, Endian.little);
  void u32(int pos, int value) => view.setUint32(pos, value, Endian.little);
  raw.setRange(0, 4, 'RIFF'.codeUnits);
  u32(4, 36 + size);
  raw.setRange(8, 16, 'WAVEfmt '.codeUnits);
  u32(16, 16);
  u16(20, 1);
  u16(22, 1);
  u32(24, 16000);
  u32(28, 32000);
  u16(32, 2);
  u16(34, 16);
  raw.setRange(36, 40, 'data'.codeUnits);
  u32(40, size);
  return raw;
}

// One cancellable client for one window. Both destinations are derived from
// the *same* selected profile. Never discover endpoints or follow redirects.
class SpeechClient {
  SpeechClient(this._profile, this._options) {
    if (!_profile.enabled || _profile.key.isEmpty || !_options.valid(_profile)) {
      throw const SpeechFailure('请检查所选 API 和识别模型。');
    }
    if (const {'127.0.0.1', '::1'}.contains(_profile.address.host)) {
      _client.findProxy = (_) => 'DIRECT';
    }
  }

  final ApiProfile _profile;
  final SpeechOptions _options;
  late final _client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
  bool _closed = false;

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
  }

  Future<Map<String, dynamic>> _send(Uri uri, ContentType type, List<List<int>> parts) async {
    if (_closed || uri.origin != _profile.address.origin) throw _invalid;
    final request = await _client.postUrl(uri);
    if (_closed) {
      request.abort();
      throw _invalid;
    }
    request.followRedirects = false;
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${_profile.key}');
    request.headers.contentType = type;
    request.contentLength = parts.fold<int>(0, (n, part) => n + part.length);
    for (final part in parts) {
      request.add(part);
    }
    final response = await request.close();
    if (response.statusCode != 200) {
      throw SpeechFailure(switch (response.statusCode) {
        401 || 403 => '听译服务拒绝访问，请检查所选 API 的权限。',
        429 => '听译服务已限流，请稍后再试。',
        _ => '听译请求失败，请检查服务是否支持所选模型和接口。',
      });
    }
    const limit = 128 * 1024;
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (_closed || bytes.length + chunk.length > limit) throw _invalid;
      bytes.add(chunk);
    }
    final result = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (result is! Map<String, dynamic>) throw _invalid;
    return result;
  }

  Future<List<SpeechCue>> listen(Uint8List pcm, int startMs) async {
    try {
      return await _listen(pcm, startMs).timeout(const Duration(seconds: 18));
    } on SpeechFailure {
      rethrow;
    } on TimeoutException {
      throw const SpeechFailure('听译请求超时，已停止发送。');
    } catch (_) {
      throw const SpeechFailure('听译失败，请检查服务连接和返回格式。');
    } finally {
      close();
    }
  }

  Future<List<SpeechCue>> _listen(Uint8List pcm, int startMs) async {
    if (_closed ||
        startMs < 0 ||
        pcm.isEmpty ||
        pcm.length > speechWindowMs * bytesPerMs ||
        pcm.length % bytesPerMs != 0)
      throw _invalid;
    final samples = ByteData.sublistView(pcm);
    var audible = false;
    for (var i = 0; i < samples.lengthInBytes; i += 2) {
      if (samples.getInt16(i, Endian.little).abs() > 24) {
        audible = true;
        break;
      }
    }
    if (!audible) return [];
    final address = _profile.address;
    const suffix = '/chat/completions';
    if (!address.path.toLowerCase().endsWith(suffix)) throw _invalid;
    final base = address.path.substring(0, address.path.length - suffix.length);
    final asr = address.replace(path: '$base/audio/transcriptions');
    final boundary = 'Togata' + base64UrlEncode(List.generate(18, (_) => _random.nextInt(256)));
    final head = StringBuffer();
    void field(String name, String value) {
      head.write('--$boundary\r\nContent-Disposition: form-data; name="$name"\r\n\r\n$value\r\n');
    }

    field('model', _options.model);
    field('response_format', _options.segments ? 'verbose_json' : 'json');
    if (_options.segments) field('timestamp_granularities[]', 'segment');
    head.write(
      '--$boundary\r\nContent-Disposition: form-data; name="file"; filename="clip.wav"\r\n'
      'Content-Type: audio/wav\r\n\r\n',
    );
    final body = await _send(asr, ContentType('multipart', 'form-data', parameters: {'boundary': boundary}), [
      utf8.encode(head.toString()),
      _wav(pcm.length),
      pcm,
      ascii.encode('\r\n--$boundary--\r\n'),
    ]);
    final cues = _segments(body, startMs, pcm.length ~/ bytesPerMs, _profile);
    if (!_options.translate || cues.isEmpty) return cues;
    final translated = <SpeechCue>[];
    for (var i = 0; i < cues.length; i += 8) {
      final batch = cues.sublist(i, min(i + 8, cues.length));
      final payload = _profile.payload([for (final cue in batch) cue.text]);
      final result = await _send(address, ContentType.json, [utf8.encode(jsonEncode(payload))]);
      final text = CaptionService.translations(result, batch.length);
      for (final (j, cue) in batch.indexed) {
        translated.add((
          startMs: cue.startMs,
          endMs: cue.endMs,
          text: _clean(text[j], _profile, translated: true),
        ));
      }
    }
    return translated;
  }

  static final _random = Random.secure();
}
