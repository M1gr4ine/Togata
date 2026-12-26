import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/mobile/android_probe.dart';
import 'package:togata/mobile/quality.dart';

void main() {
  final token = 'a' * 48;
  final root = 'http://127.0.0.1:45001/$token';
  test('BT 核验只接受本次会话的 Rust 正片地址', () {
    expect(mobileBtProbeUri('$root/video.mkv', token).port, 45001);
    for (final bad in [
      '$root/0.mkv',
      '$root/video.m3u8',
      '$root/video.mp4?x',
      '$root/video.mp4#x',
      '$root/video.mkv\n',
      '$root/other/../video.mp4',
      '$root/%76ideo.mp4',
      '$root/video.mp4/other',
      '$root/video.mov'.replaceFirst('45001', '1023'),
      '$root/video.mov'.replaceFirst('45001', '65536'),
      '$root/video.mov'.replaceFirst('127.0.0.1', 'localhost'),
      '$root/video.mov'.replaceFirst('127.0.0.1', 'name@127.0.0.1'),
      '$root/video.mov'.replaceFirst('127.0.0.1', '127.0.0.2'),
      '$root/video.mov'.replaceFirst(token, 'b' * 48),
    ]) {
      expect(() => mobileBtProbeUri(bad, token), throwsFormatException);
    }
  });

  test('普通预读只向回环请求一次有限 Range，拒绝重定向和 BT 路径', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}/$token';
    final requests = <String?>[];
    server.listen((request) async {
      requests.add(request.headers.value(HttpHeaders.rangeHeader));
      request.response.statusCode = HttpStatus.found;
      request.response.headers.set(HttpHeaders.locationHeader, '$base/redirect');
      await request.response.close();
    });
    final job = MobileWarmRequest();
    addTearDown(job.close);
    await job.readLoopback(Uri.parse('$base/0.mp4'), hls: false);
    for (final path in ['video.mp4', '0.mp4?token', '1.mp4', '0.m3u8']) {
      await expectLater(job.readLoopback(Uri.parse('$base/$path'), hls: false), throwsFormatException);
    }
    expect(requests, ['bytes=0-${MobileWarmRequest.limit - 1}']);
  });

  final lib = Platform.environment['TOGATA_TEST_MPV_DLL'] ?? p.absolute('native/win-x64/libmpv-2.dll');
  final ffmpeg = Platform.environment['TOGATA_TEST_FFMPEG'] ?? p.absolute('.tools/engine/ffmpeg/ffmpeg.exe');
  test('独立 libmpv 用无声输出解码合成画面和音轨，再释放回环连接', () async {
    final clip = await Process.run(ffmpeg, [
      '-nostdin',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'color=c=blue:r=24:s=320x240',
      '-f',
      'lavfi',
      '-i',
      'anullsrc=r=48000:cl=stereo',
      '-t',
      '4',
      '-c:v',
      'libx264',
      '-threads:v',
      '2',
      '-g',
      '24',
      '-c:a',
      'aac',
      '-f',
      'mpegts',
      'pipe:1',
    ], stdoutEncoding: null);
    expect(clip.exitCode, 0);
    final bytes = clip.stdout as List<int>;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final uri = Uri.parse('http://127.0.0.1:${server.port}/$token/video.ts');
    var requests = 0;
    server.listen((request) async {
      requests++;
      final response = request.response;
      if (request.uri.path != uri.path) {
        response.statusCode = HttpStatus.notFound;
      } else {
        response.headers.contentType = ContentType('video', 'mp2t');
        response.contentLength = bytes.length;
        response.add(bytes);
      }
      await response.close();
    });
    final probe = AndroidMpvProbe(uri, hls: false, btStream: token, library: lib);
    addTearDown(probe.cancel);
    final result = await probe.result.timeout(const Duration(seconds: 12));
    expect(result.width, 320);
    expect(result.height, 240);
    expect(result.duration, inInclusiveRange(3, 4));
    expect(result.codec, 'h264');
    await probe.stopped;
    expect(requests, greaterThan(0));
  }, skip: File(lib).existsSync() && File(ffmpeg).existsSync() ? false : '缺少本机 libmpv 或 FFmpeg');
}
