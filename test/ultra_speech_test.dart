import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:togata/player/translation.dart';
import 'package:togata/speech/controller.dart';
import 'package:togata/speech/decoder.dart';
import 'package:togata/speech/service.dart';

const _key = 'mock-service-only';
const _choice = SpeechOptions(translate: false);
final _token = 'b' * 48;
final _base = 'http://127.0.0.1:34567/$_token';
String _media(String name) => Platform.isWindows ? 'C:\\$name.mkv' : '/$name.mkv';

ApiProfile _api({int port = 34567, bool enabled = true}) => ApiProfile(
  name: '模拟',
  model: 'mock-chat',
  key: _key,
  endpoint: 'http://127.0.0.1:$port/compat/v1/chat/completions',
  enabled: enabled,
);

Uint8List _tone(int length) => Uint8List(length * bytesPerMs)..[1] = 1;

class _Reader implements ClipDecoder {
  final gate = Completer<Uint8List>();
  int cancellations = 0;
  bool get cancelled => cancellations > 0;
  int start = -1, length = 0;
  @override
  void cancel() => cancellations++;
  @override
  Future<Uint8List> decode(SpeechSource source, int startMs, int lengthMs) {
    start = startMs;
    length = lengthMs;
    return gate.future;
  }
}

Future<int> _server(Future<void> Function(HttpRequest request) handle) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(handle);
  return server.port;
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 150 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(condition(), isTrue);
}

void main() {
  test('仅接受确认为当前中继的普通媒体、独立 BT 只读路径或本机影片', () {
    SpeechSource parse(
      String path, {
      bool relay = true,
      bool bt = false,
      bool btReader = false,
      bool hls = false,
    }) => SpeechSource(media: path, relay: relay, bt: bt, btReader: btReader, hls: hls, audioId: 2);
    for (final name in ['movie.mp4', 'movie.webm', '0', '0.mp4']) {
      expect(parse('$_base/$name').relay, isTrue);
    }
    for (final name in ['index.m3u8', '0.m3u8']) {
      expect(parse('$_base/$name', hls: true).hls, isTrue);
    }
    expect(parse(_media('movie'), relay: false).relay, isFalse);
    expect(parse('$_base/speech.mkv', bt: true, btReader: true).bt, isTrue);
    for (final input in [
      'https://example.invalid/movie.mp4',
      'http://127.0.0.1:34567/movie.mp4',
      'http://127.0.0.1:80/$_token/movie.mp4',
      'http://127.0.0.1:65536/$_token/movie.mp4',
      'http://x@127.0.0.1:34567/$_token/movie.mp4',
      '$_base/movie.mp4?x=1',
      '$_base/movie.mp4#frag',
      '$_base/../movie.mp4',
      '$_base/0.m3u8',
      '$_base/video.mp4',
      '$_base/speech.mkv',
      '$_base/0.vtt',
      '$_base/2.ts',
      '$_base/movie.mp4\n',
    ]) {
      expect(() => parse(input), throwsFormatException);
    }
    for (final input in [
      'file:///clip.mkv',
      'clip.mp4',
      '//example.invalid/clip.mp4',
      r'\\server\share\clip.mp4',
      _media('clip').replaceAll('.mkv', '.m3u8'),
      '$_base/0.mp4',
    ]) {
      expect(() => parse(input, relay: false), throwsFormatException);
    }
    expect(() => parse('$_base/movie.mp4', hls: true), throwsFormatException);
    expect(() => parse('$_base/video.mkv', bt: true, btReader: true), throwsFormatException);
    expect(() => parse('$_base/speech.mkv', bt: true), throwsFormatException);
    expect(() => parse('$_base/speech.mkv', bt: true, btReader: true, hls: true), throwsFormatException);
    expect(() => parse('$_base/speech.mkv', bt: true, btReader: true, relay: false), throwsFormatException);
  });

  group('放映授权与时钟', () {
    late SpeechController controller;
    final readers = <_Reader>[];
    final notices = <String>[];
    setUp(() {
      readers.clear();
      notices.clear();
      controller = SpeechController(
        notice: notices.add,
        decoder: () {
          final reader = _Reader();
          readers.add(reader);
          return reader;
        },
      );
      addTearDown(controller.dispose);
    });
    void update(
      int position, {
      bool playing = true,
      bool seeking = false,
      String name = 'one',
      int? track = 1,
      bool bt = false,
    }) => controller.update(
      media: bt ? '$_base/speech.mp4' : _media(name),
      relay: bt,
      bt: bt,
      btReader: bt,
      hls: false,
      audioId: track,
      positionMs: position,
      durationMs: 45000,
      playing: playing,
      seeking: seeking,
    );

    test('关闭时不读媒体，未启用、未同意、错误模型和切源中的确认均不起效', () async {
      update(100);
      update(400);
      expect(controller.active, isFalse);
      expect(await controller.request(() => _api(enabled: false), (_) async => fail('未启用')), isFalse);
      expect(await controller.request(_api, (_) async => null), isFalse);
      expect(await controller.request(_api, (_) async => const SpeechOptions(model: 'a\r\nb')), isFalse);
      expect(
        await controller.request(_api, (_) async {
          update(250, name: 'two');
          return _choice;
        }),
        isFalse,
      );
      update(0, track: null);
      expect(await controller.request(() => fail('不应读取 API'), (_) async => _choice), isFalse);
      expect(readers, isEmpty);
    });

    test('配置和确认失败分别报告，均不采集音频', () async {
      update(100);
      expect(await controller.request(() => throw StateError('private'), (_) async => _choice), isFalse);
      expect(notices.single, contains('读取本机 API 配置'));
      expect(notices.single, isNot(contains('private')));
      notices.clear();
      expect(await controller.request(_api, (_) async => throw StateError('private')), isFalse);
      expect(notices.single, contains('听译确认'));
      expect(notices.single, isNot(contains('private')));
      expect(controller.active, isFalse);
      expect(readers, isEmpty);
    });

    test('暂停期间不采集，恢复和拖动按新时钟读取，切轨撤销授权并清除缓冲', () async {
      update(5000, playing: false);
      expect(await controller.request(_api, (_) async => _choice), isTrue);
      expect(readers, isEmpty);
      update(5200);
      expect(readers.single.start, 5200);
      controller.pause();
      controller.pause();
      expect(readers.single.cancellations, 1);
      final stale = Uint8List(speechWindowMs * bytesPerMs)..fillRange(0, speechWindowMs * bytesPerMs, 1);
      readers.single.gate.complete(stale);
      await Future<void>.delayed(Duration.zero);
      expect(stale, everyElement(0));
      expect(readers, hasLength(1));
      update(5300);
      expect(readers.last.start, 5300);
      update(30000, seeking: true);
      update(30000, seeking: true);
      expect(readers.last.cancellations, 1);
      readers.last.gate.completeError(const FormatException('已取消'));
      await Future<void>.delayed(Duration.zero);
      update(30100);
      expect(readers.last.start, 30100);
      update(30200, track: 2);
      expect(readers.last.cancelled, isTrue);
      readers.last.gate.complete(_tone(8000));
      await Future<void>.delayed(Duration.zero);
      expect(controller.active, isFalse);
      expect(notices, isEmpty);
    });

    test('静音不请求服务，停滞时钟不继续采集，结尾按剩余时长裁切', () async {
      update(35000);
      await controller.request(_api, (_) async => _choice);
      readers.single.gate.complete(Uint8List(8000 * bytesPerMs));
      await Future<void>.delayed(Duration.zero);
      for (var i = 0; i < 30; i++) {
        update(35000);
      }
      expect(readers, hasLength(1));
      update(36500);
      update(38000);
      expect(readers.last.start, 43000);
      expect(readers.last.length, 2000);
      expect(await controller.request(() => fail('停止不读配置'), (_) async => fail('停止不需同意')), isFalse);
      expect(readers.last.cancelled, isTrue);
      readers.last.gate.complete(_tone(2000));
      await Future<void>.delayed(Duration.zero);
      expect(notices, isEmpty);
    });

    test('BT 缓存不足立即停止，不更换端点，不发送残缺片段', () async {
      update(10000, bt: true);
      await controller.request(_api, (_) async => _choice);
      expect(readers.single.length, 5000);
      readers.single.gate.complete(_tone(1500));
      await _until(() => !controller.active);
      expect(notices.single, contains('缓存不足'));
      expect(readers, hasLength(1));
    });

    test('按电影时间显示相对秒数并在 seek 时立即清空', () async {
      final port = await _server((request) async {
        await request.drain<void>();
        request.response.write(
          jsonEncode({
            'segments': [
              {'start': 0.2, 'end': 1.5, 'text': 'First'},
              {'start': 2.0, 'end': 4.2, 'text': 'Next'},
            ],
          }),
        );
        await request.response.close();
      });
      update(11000);
      await controller.request(() => _api(port: port), (_) async => _choice);
      readers.single.gate.complete(_tone(8000));
      await _until(() => !controller.status.contains('正在'));
      expect(controller.text, isEmpty);
      update(11200);
      expect(controller.text, 'First');
      update(12500);
      expect(controller.text, isEmpty);
      update(13000);
      expect(controller.text, 'Next');
      update(5000, seeking: true);
      expect(controller.text, isEmpty);
      expect(notices, isEmpty);
    });

    test('撤销在途识别后不翻译、不显示、不报告取消错误', () async {
      final arrived = Completer<void>(), reply = Completer<void>();
      var hits = 0;
      final port = await _server((request) async {
        hits++;
        await request.drain<void>();
        arrived.complete();
        await reply.future;
        request.response.write(jsonEncode({'text': 'late'}));
        try {
          await request.response.close();
        } on SocketException {
          /* cancelled */
        }
      });
      update(200);
      await controller.request(() => _api(port: port), (_) async => const SpeechOptions());
      final pcm = _tone(8000);
      readers.single.gate.complete(pcm);
      await arrived.future.timeout(const Duration(seconds: 2));
      controller.stop();
      await _until(() => pcm[1] == 0);
      reply.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(hits, 1);
      expect(controller.text, isEmpty);
      expect(notices, isEmpty);
    });
  });

  test('语音和翻译均拒绝重定向，不泄漏到另一个服务', () async {
    var otherHits = 0;
    final other = await _server((request) async {
      otherHits++;
      await request.response.close();
    });
    for (final stage in ['audio/transcriptions', 'chat/completions']) {
      final port = await _server((request) async {
        await request.drain<void>();
        if (request.uri.path.endsWith(stage)) {
          request.response.statusCode = 307;
          request.response.headers.set(HttpHeaders.locationHeader, 'http://127.0.0.1:$other/leak');
        } else {
          request.response.write(jsonEncode({'text': 'test'}));
        }
        await request.response.close();
      });
      final client = SpeechClient(_api(port: port), const SpeechOptions());
      await expectLater(client.listen(_tone(1000), 0), throwsA(isA<SpeechFailure>()));
    }
    expect(otherHits, 0);
  });

  test('限制响应大小、时间戳、回显密钥与格式错误，提示不含服务细节', () async {
    final replies = <Object>[
      {
        'segments': [
          {'start': -1, 'end': 2, 'text': 'bad'},
        ],
      },
      {
        'segments': [
          {'start': 3, 'end': 4, 'text': 'bad'},
        ],
      },
      {'text': _key},
      {'text': 'x' * 135000},
      {'unexpected': true},
    ];
    final port = await _server((request) async {
      await request.drain<void>();
      request.response.write(jsonEncode(replies.removeAt(0)));
      await request.response.close();
    });
    for (var i = 0; i < 5; i++) {
      final client = SpeechClient(_api(port: port), _choice);
      await expectLater(
        client.listen(_tone(1000), 0),
        throwsA(
          isA<SpeechFailure>()
              .having((e) => e.message, '公开提示', isNot(contains(_key)))
              .having((e) => e.message, '公开提示', isNot(contains('127.0.0.1'))),
        ),
      );
    }
  });

  test('只识别模式使用所选模型且只调用一次，纯文本回复限定在当前片段', () async {
    var hits = 0;
    final port = await _server((request) async {
      hits++;
      expect(request.uri.path, '/compat/v1/audio/transcriptions');
      final raw = await latin1.decoder.bind(request).join();
      expect(raw.contains('name="model"\r\n\r\nlocal/recognizer\r\n'), isTrue);
      expect(raw.contains('name="response_format"\r\n\r\njson\r\n'), isTrue);
      expect(raw.contains('timestamp_granularities'), isFalse);
      request.response.write(jsonEncode({'text': 'Speech only'}));
      await request.response.close();
    });
    final client = SpeechClient(
      _api(port: port),
      const SpeechOptions(model: 'local/recognizer', segments: false, translate: false),
    );
    expect(await client.listen(_tone(750), 12000), [(startMs: 12000, endMs: 12750, text: 'Speech only')]);
    expect(hits, 1);
  });

  test('退出时撤销本机解码，不再触发网络或观察者', () async {
    final reader = _Reader();
    final controller = SpeechController(notice: (_) => fail('退出后不可报告通知'), decoder: () => reader);
    controller.update(
      media: _media('local'),
      relay: false,
      bt: false,
      hls: false,
      audioId: 1,
      positionMs: 0,
      durationMs: 20000,
      playing: true,
    );
    await controller.request(_api, (_) async => _choice);
    controller.addListener(() => fail('退出后不可再通知'));
    controller.dispose();
    expect(reader.cancelled, isTrue);
    final pcm = _tone(8000);
    reader.gate.complete(pcm);
    await Future<void>.delayed(Duration.zero);
    expect(pcm[1], 0);
    expect(controller.active, isFalse);
  });
}
