import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/mobile/android_probe.dart';

void main() {
  final library =
      Platform.environment['TOGATA_TEST_MPV_DLL'] ??
      p.absolute('native/win-x64/libmpv-2.dll');
  final skipDecoder = File(library).existsSync()
      ? false
      : '需要本机 libmpv（TOGATA_TEST_MPV_DLL）。';
  final token = 'a' * 48;
  Uri url(HttpServer server) =>
      Uri.parse('http://127.0.0.1:${server.port}/$token/0.mp4');

  test('libmpv 核验从本机中继读取实测视频信息', () async {
    final sample = await File('content/videos/dailydweebs.mp4').readAsBytes();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final address = url(server);
    server.listen((request) async {
      final response = request.response;
      if (request.uri.path != address.path) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      response.headers.contentType = ContentType('video', 'mp4');
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range ?? '');
      final from = match == null ? 0 : int.parse(match[1]!);
      final last = match?[2];
      final to = last == null || last.isEmpty
          ? sample.length - 1
          : min(sample.length - 1, int.parse(last));
      if (match != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $from-$to/${sample.length}',
        );
      }
      response.contentLength = to - from + 1;
      if (request.method != 'HEAD') response.add(sample.sublist(from, to + 1));
      await response.close();
    });

    final probe = AndroidMpvProbe(address, hls: false, library: library);
    expect(await probe.result, (
      width: 1920,
      height: 1080,
      duration: 60,
      codec: 'h264',
    ));
    await probe.stopped;
  }, skip: skipDecoder);

  test('取消卡住的核验后，关闭中继可以回收 libmpv worker', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requestArrived = Completer<HttpRequest>();
    server.listen((request) => requestArrived.complete(request));
    final probe = AndroidMpvProbe(url(server), hls: false, library: library);
    final expected = expectLater(
      probe.result,
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          '已取消视频核验。',
        ),
      ),
    );
    await requestArrived.future.timeout(const Duration(seconds: 5));
    probe.cancel();
    await expected;
    await server.close(force: true);
    await probe.stopped.timeout(const Duration(seconds: 5));
  }, skip: skipDecoder);

  test('核验拒绝公网、无会话标记与带参数的地址', () async {
    for (final input in [
      'https://example.invalid/$token/0.mp4',
      'http://127.0.0.1:37001/0.mp4',
      'http://127.0.0.1:37001/$token/0.mp4?other=1',
    ]) {
      final probe = AndroidMpvProbe(Uri.parse(input), hls: false);
      await expectLater(
        probe.result,
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            '视频未经过应用内的本机中继。',
          ),
        ),
      );
      await probe.stopped;
    }
  });
}
