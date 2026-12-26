import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/player/translation.dart';
import 'package:togata/speech/decoder.dart';
import 'package:togata/speech/service.dart';

void main() {
  final lib = Platform.environment['TOGATA_TEST_MPV_DLL'] ?? p.absolute('native/win-x64/libmpv-2.dll');
  final ffmpeg = Platform.environment['TOGATA_TEST_FFMPEG'] ?? p.absolute('.tools/engine/ffmpeg/ffmpeg.exe');
  final skip = File(lib).existsSync() && File(ffmpeg).existsSync() ? false : '需要本机 libmpv 和 FFmpeg。';
  late String movie;
  late Directory fixture;
  setUpAll(() async {
    if (skip != false) return;
    final root = await Directory(p.absolute('_work/ultra-speech')).create(recursive: true);
    fixture = await root.createTemp('audio-');
    movie = p.join(fixture.path, 'fixture.mkv');
    final result = await Process.run(ffmpeg, [
      '-nostdin',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'color=c=black:r=24:s=160x90',
      '-f',
      'lavfi',
      '-i',
      'anullsrc=r=48000:cl=stereo',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=400:sample_rate=48000',
      '-map',
      '0:v',
      '-map',
      '1:a',
      '-map',
      '2:a',
      '-t',
      '14',
      '-c:v',
      'libx264',
      '-threads:v',
      '2',
      '-g',
      '24',
      '-c:a',
      'aac',
      '-filter:a:1',
      r'volume=0:enable=gte(t\,11)',
      movie,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
  });
  tearDownAll(() async {
    if (skip != false) return;
    if (await File(movie).exists()) await File(movie).delete();
    await fixture.delete();
  });

  test('独立 libmpv 准确读取指定音轨与片段', () async {
    for (final id in [2, 1]) {
      final source = SpeechSource(media: movie, relay: false, hls: false, bt: false, audioId: id);
      final bytes = await MpvClipDecoder(library: lib).decode(source, 2100, speechWindowMs);
      final samples = Int16List.view(bytes.buffer, bytes.offsetInBytes, bytes.length ~/ 2);
      var crossings = 0;
      for (var i = 1; i < samples.length; i++) {
        if (samples[i - 1] <= 0 && samples[i] > 0) crossings++;
      }
      expect(bytes.length, closeTo(speechWindowMs * bytesPerMs, 50 * bytesPerMs));
      expect(crossings, closeTo(id == 2 ? 400 * speechWindowMs ~/ 1000 : 0, 22));
    }
  }, skip: skip);

  test('解码遵守开始时间并拒绝不存在的轨道、过长片段和伪装清单', () async {
    SpeechSource track(int id, {String? input}) =>
        SpeechSource(media: input ?? movie, relay: false, hls: false, bt: false, audioId: id);
    final silent = await MpvClipDecoder(library: lib).decode(track(2), 11500, 1800);
    expect(silent.length, closeTo(1800 * bytesPerMs, 50 * bytesPerMs));
    expect(Int16List.view(silent.buffer).every((v) => v.abs() < 24), isTrue);
    await expectLater(MpvClipDecoder(library: lib).decode(track(4), 0, 500), throwsFormatException);
    await expectLater(
      MpvClipDecoder(library: lib).decode(track(2), 0, speechWindowMs + 1),
      throwsFormatException,
    );
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => other.close(force: true));
    var hits = 0;
    other.listen((request) {
      hits++;
      request.response.close();
    });
    final fake = File(p.join(fixture.path, 'fake.mp4'));
    await fake.writeAsString(
      '#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nhttp://127.0.0.1:${other.port}/outside.ts\n#EXT-X-ENDLIST\n',
    );
    try {
      await expectLater(
        MpvClipDecoder(library: lib).decode(track(1, input: fake.path), 0, 500),
        throwsFormatException,
      );
      expect(hits, 0);
    } finally {
      await fake.delete();
    }
  }, skip: skip);

  test('真实 PCM 经本机模拟转写和翻译接口返回带影片时间戳的字幕', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final profile = ApiProfile(
      name: '离线服务',
      model: 'mock-chat',
      key: 'mock-only-credential',
      endpoint: 'http://127.0.0.1:${server.port}/compat/v1',
      enabled: true,
    );
    final paths = <String>[];
    server.listen((request) async {
      paths.add(request.uri.path);
      expect(request.method, 'POST');
      expect(request.headers.value(HttpHeaders.authorizationHeader) == 'Bearer ${profile.key}', isTrue);
      final raw = await request.fold(BytesBuilder(copy: false), (b, bytes) => b..add(bytes));
      final bytes = raw.takeBytes();
      expect(latin1.decode(bytes).contains(profile.key), isFalse);
      expect(latin1.decode(bytes).contains('fixture.mkv'), isFalse);
      if (request.uri.path.endsWith('transcriptions')) {
        final boundary = request.headers.contentType!.parameters['boundary']!;
        final parts = <String, Uint8List>{};
        final entries = latin1.decode(bytes).split('--$boundary');
        expect(entries.last, '--\r\n');
        for (final entry in entries.skip(1).take(entries.length - 2)) {
          final index = entry.indexOf('\r\n\r\n');
          final header = entry.substring(0, index);
          final name = RegExp('name="([^"]+)"').firstMatch(header)![1]!;
          if (name == 'file') expect(header, contains('Content-Type: audio/wav'));
          parts[name] = latin1.encode(entry.substring(index + 4, entry.length - 2));
        }
        expect(utf8.decode(parts['model']!), 'whisper-1');
        expect(utf8.decode(parts['response_format']!), 'verbose_json');
        expect(utf8.decode(parts['timestamp_granularities[]']!), 'segment');
        final file = parts['file']!;
        final wav = ByteData.sublistView(file);
        expect(ascii.decode(file.sublist(0, 4)), 'RIFF');
        expect(ascii.decode(file.sublist(8, 12)), 'WAVE');
        expect(wav.getUint32(4, Endian.little), file.length - 8);
        expect(wav.getUint16(22, Endian.little), 1);
        expect(wav.getUint32(24, Endian.little), 16000);
        expect(wav.getUint16(34, Endian.little), 16);
        expect(wav.getUint32(40, Endian.little), file.length - 44);
        expect(file.length - 44, closeTo(3000 * bytesPerMs, 50 * bytesPerMs));
        request.response.write(
          jsonEncode({
            'segments': [
              {'start': 0.25, 'end': 1.5, 'text': 'First'},
              {'start': 1.7, 'end': 2.7, 'text': 'Second'},
            ],
          }),
        );
      } else {
        final payload = jsonDecode(utf8.decode(bytes));
        expect(payload['model'], profile.model);
        expect(jsonDecode(payload['messages'][1]['content'])['lines'], [
          {'id': 0, 'text': 'First'},
          {'id': 1, 'text': 'Second'},
        ]);
        request.response.write(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content': jsonEncode({
                    'translations': [
                      {'id': 1, 'text': '后句'},
                      {'id': 0, 'text': '前句'},
                    ],
                  }),
                },
              },
            ],
          }),
        );
      }
      await request.response.close();
    });
    final source = SpeechSource(media: movie, relay: false, bt: false, hls: false, audioId: 2);
    final pcm = await MpvClipDecoder(library: lib).decode(source, 3500, 3000);
    final result = await SpeechClient(profile, const SpeechOptions()).listen(pcm, 3500);
    expect(result, [(startMs: 3750, endMs: 5000, text: '前句'), (startMs: 5200, endMs: 6200, text: '后句')]);
    expect(paths, ['/compat/v1/audio/transcriptions', '/compat/v1/chat/completions']);
  }, skip: skip);

  test('普通中继和 BT 缓存独立 Range 入口均能无声解码，未访问主端点', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final bytes = await File(movie).readAsBytes();
    final token = 'e' * 48;
    final visited = <String>{};
    server.listen((request) async {
      final name = request.uri.pathSegments.last;
      visited.add(name);
      final response = request.response;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      final range = request.headers.value(HttpHeaders.rangeHeader) ?? '';
      final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
      final from = int.tryParse(match?[1] ?? '') ?? 0;
      final to = min(int.tryParse(match?[2] ?? '') ?? bytes.length - 1, bytes.length - 1);
      if (match != null) {
        response.statusCode = 206;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $from-$to/${bytes.length}');
      }
      response.contentLength = to - from + 1;
      if (request.method != 'HEAD') response.add(bytes.sublist(from, to + 1));
      try {
        await response.close();
      } on SocketException {
        /* mpv moved to the next range */
      }
    });
    for (final bt in [false, true]) {
      final name = bt ? 'speech.mkv' : '0.mkv';
      final media = 'http://127.0.0.1:${server.port}/$token/$name';
      final source = SpeechSource(media: media, relay: true, bt: bt, btReader: bt, hls: false, audioId: 2);
      final data = await MpvClipDecoder(library: lib).decode(source, 1200, 2500);
      expect(data.length, closeTo(2500 * bytesPerMs, 50 * bytesPerMs));
    }
    expect(visited, {'0.mkv', 'speech.mkv'});
  }, skip: skip);

  test('取消卡住的 BT 只读请求，等待 libmpv 退出且不重试', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final arrived = Completer<void>();
    var visits = 0;
    server.listen((request) {
      visits++;
      if (!arrived.isCompleted) arrived.complete();
    });
    final url = 'http://127.0.0.1:${server.port}/${'e' * 48}/speech.mp4';
    final source = SpeechSource(media: url, relay: true, bt: true, btReader: true, hls: false, audioId: 1);
    final decoder = MpvClipDecoder(library: lib);
    final pending = expectLater(decoder.decode(source, 0, 1000), throwsFormatException);
    await arrived.future.timeout(const Duration(seconds: 3));
    decoder.cancel();
    await pending.timeout(const Duration(seconds: 7));
    expect(visits, 1);
  }, skip: skip);

  test('仅从已改写的同会话 HLS 清单读取本机测试分片', () async {
    final segment = File(p.join(fixture.path, 'part.ts'));
    final muxed = await Process.run(ffmpeg, [
      '-nostdin',
      '-loglevel',
      'error',
      '-i',
      movie,
      '-map',
      '0:v',
      '-map',
      '0:a:1',
      '-c',
      'copy',
      '-f',
      'mpegts',
      segment.path,
    ]);
    expect(muxed.exitCode, 0);
    final content = await segment.readAsBytes();
    await segment.delete();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final token = 'e' * 48;
    final paths = <String>{};
    server.listen((request) async {
      final response = request.response;
      final name = request.uri.pathSegments.last;
      paths.add(name);
      if (request.uri.path == '/$token/index.m3u8') {
        response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
        response.write(
          '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-PLAYLIST-TYPE:VOD\n'
          '#EXT-X-TARGETDURATION:14\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:14,\n0.ts\n#EXT-X-ENDLIST\n',
        );
      } else if (request.uri.path == '/$token/0.ts') {
        response.headers.contentType = ContentType('video', 'mp2t');
        response.contentLength = content.length;
        response.add(content);
      } else {
        response.statusCode = 404;
      }
      try {
        await response.close();
      } on SocketException {
        /* mpv stopped */
      }
    });
    final media = 'http://127.0.0.1:${server.port}/$token/index.m3u8';
    final source = SpeechSource(media: media, relay: true, bt: false, hls: true, audioId: 1);
    final data = await MpvClipDecoder(library: lib).decode(source, 1100, 2500);
    expect(data.length, closeTo(2500 * bytesPerMs, 50 * bytesPerMs));
    expect(paths, {'index.m3u8', '0.ts'});
  }, skip: skip);

  test('拒绝将 BT 只读请求重定向到主播放端点，拒绝跨会话 HLS 引用', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final token = 'd' * 48;
    final base = 'http://127.0.0.1:${server.port}/$token';
    var escaped = 0;
    server.listen((request) async {
      final response = request.response;
      switch (request.uri.pathSegments.last) {
        case 'speech.mkv':
          response.statusCode = 302;
          response.headers.set('location', '$base/video.mkv');
        case '0.m3u8':
          response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
          response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\n'
            'http://127.0.0.1:${server.port}/${'f' * 48}/3.ts\n#EXT-X-ENDLIST\n',
          );
        default:
          escaped++;
          response.statusCode = 404;
      }
      await response.close();
    });
    for (final bt in [true, false]) {
      final name = bt ? 'speech.mkv' : '0.m3u8';
      final source = SpeechSource(
        media: '$base/$name',
        relay: true,
        bt: bt,
        btReader: bt,
        hls: !bt,
        audioId: 1,
      );
      await expectLater(MpvClipDecoder(library: lib).decode(source, 0, 1000), throwsFormatException);
    }
    expect(escaped, 0);
  }, skip: skip);

  test(
    '连续打开和销毁短片段不会丢掉尚未排空的 PCM',
    () async {
      final source = SpeechSource(media: movie, relay: false, bt: false, hls: false, audioId: 2);
      final count = Platform.environment['TOGATA_SPEECH_STRESS'] == '1' ? 120 : 8;
      for (var i = 0; i < count; i++) {
        final (start, length) = [(11500, 1800), (2000, 3000), (0, 500), (0, speechWindowMs)][i % 4];
        final pcm = await MpvClipDecoder(library: lib).decode(source, start, length);
        expect(pcm.length, closeTo(length * bytesPerMs, 50 * bytesPerMs), reason: '片段 #$i');
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
