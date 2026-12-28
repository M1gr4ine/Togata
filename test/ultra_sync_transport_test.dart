import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:togata/sync/transport.dart';

class _Headers extends Fake implements HttpHeaders {
  final entries = <String, String>{};
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    entries[name] = value.toString();
  }

  @override
  String? value(String name) => entries[name];
  @override
  ContentType? contentType;
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  _Response(this.statusCode, {this.contentLength = -1, String? etag, this.chunks = const []}) {
    if (etag != null) headers.set(HttpHeaders.etagHeader, etag);
  }
  @override
  final _Headers headers = _Headers();
  @override
  final int statusCode, contentLength;
  final List<List<int>> chunks;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream.fromIterable(chunks)
          .listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.method, this.uri, this.response, this.responseGate);
  @override
  final String method;
  @override
  final Uri uri;
  final _Response response;
  final Future<void>? responseGate;
  @override
  final _Headers headers = _Headers();
  @override
  bool followRedirects = true;
  @override
  int contentLength = -1;
  final bytes = <int>[];
  @override
  void add(List<int> data) => bytes.addAll(data);
  @override
  Future<HttpClientResponse> close() async {
    await responseGate;
    return response;
  }

  bool aborted = false;
  @override
  void abort([Object? exception, StackTrace? stackTrace]) => aborted = true;
}

class _Http extends Fake implements HttpClient {
  @override
  Duration? connectionTimeout;
  @override
  bool autoUncompress = true;
  _Response response = _Response(404);
  final requests = <_Request>[];
  Completer<void>? stall;
  Completer<void>? responseGate;
  bool forced = false;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final req = _Request(method, url, response, responseGate?.future);
    requests.add(req);
    await stall?.future;
    return req;
  }

  @override
  void close({bool force = false}) {
    forced = force;
    final gate = responseGate;
    if (force && gate != null && !gate.isCompleted) gate.completeError(const SocketException('closed'));
  }
}

void main() {
  const url = 'https://sync.invalid/fixture.dat';
  const pairId = '00112233445566778899aabbccddeeff';
  const inviteHeader = 'X-Togata-Invite';
  final invitation = 'togata1.${'A' * 1016}';
  const problem = TypeMatcher<SyncFailure>();
  final target = SyncTarget(url, user: 'fixture', password: 'mock');
  void mockTest(String name, Future<void> Function(_Http http, HttpsSyncFile file) body) {
    test(name, () async {
      final http = _Http();
      await HttpOverrides.runZoned(() => body(http, HttpsSyncFile(target)), createHttpClient: (_) => http);
    });
  }

  test('限定 HTTPS 文件地址，拒绝用户名注入、控制字符与带参数链接', () {
    for (final input in [
      'http://sync.invalid/f',
      'file:///folder/file',
      'https://sync.invalid/',
      'https://name@sync.invalid/f',
      '$url?token=test',
      '$url#part',
      '$url%0d%0a',
      'https://sync.invalid:65536/f',
      '$url\\file',
      '$url\n',
    ]) {
      expect(() => SyncTarget(input), throwsA(problem));
    }
    expect(() => SyncTarget(url, user: 'u:p', password: 'p'), throwsA(problem));
    expect(() => SyncTarget(url, user: 'u', password: 'p\n'), throwsA(problem));
    expect(() => SyncTarget(url, user: 'u'), throwsA(problem));
  });

  mockTest('单地址 GET、条件创建及更新，没有重定向或解压缩', (http, file) async {
    expect(await file.read(), isNull);
    http.response = _Response(201);
    await file.write('sample', matching: null);
    http.response = _Response(200, etag: '"v1"', chunks: [utf8.encode('sample')]);
    expect(await file.read(), (envelope: 'sample', etag: '"v1"'));
    http.response = _Response(204);
    await file.write('next', matching: '"v1"');
    expect(http.requests.map((r) => r.method), ['GET', 'PUT', 'GET', 'PUT']);
    for (final req in http.requests) {
      expect(req.followRedirects, isFalse);
      expect(req.uri, target.endpoint);
      expect(req.headers.value(HttpHeaders.authorizationHeader), startsWith('Basic '));
    }
    expect(http.requests[1].headers.value(HttpHeaders.ifNoneMatchHeader), '*');
    expect(http.requests[3].headers.value(HttpHeaders.ifMatchHeader), '"v1"');
    expect(http.requests[3].bytes, utf8.encode('next'));
    expect(http.autoUncompress, isFalse);
    expect(http.forced, isTrue);
  });

  mockTest('拒绝 3xx、无 ETag、弱 ETag、响应超限、空文件和错误写入状态', (http, file) async {
    for (final response in [
      _Response(301),
      _Response(307),
      _Response(401),
      _Response(403),
      _Response(500),
      _Response(200),
      _Response(200, etag: 'W/"v1"'),
      _Response(200, etag: '"v1"'),
      _Response(200, etag: '"v1"', contentLength: maxEnvelopeBytes + 1),
      _Response(
        200,
        etag: '"v1"',
        chunks: [
          Uint8List(maxEnvelopeBytes),
          [1],
        ],
      ),
    ]) {
      final previous = http.requests.length;
      http.response = response;
      await expectLater(file.read(), throwsA(problem));
      expect(http.requests.length, previous + 1);
    }
    for (final code in [302, 307, 308, 401, 409, 412, 500]) {
      http.response = _Response(code);
      await expectLater(file.write('sample', matching: '"v1"'), throwsA(problem));
      expect(http.requests.last.followRedirects, isFalse);
    }
    final count = http.requests.length;
    await expectLater(file.write('sample', matching: '*'), throwsA(problem));
    expect(http.requests.length, count);
  });

  mockTest('每个扫码步骤只向同源配对端点发送一次带认证的空 POST', (http, file) async {
    http.response = _Response(204);
    for (final step in PairStep.values) {
      expect(await file.pair(pairId, step), isNull);
    }
    expect(http.requests, hasLength(PairStep.values.length));
    for (final (index, request) in http.requests.indexed) {
      expect(request.method, 'POST');
      expect(request.uri, Uri.parse('https://sync.invalid/v1/pair'));
      expect(request.followRedirects, isFalse);
      expect(request.headers.value(HttpHeaders.authorizationHeader), 'Basic Zml4dHVyZTptb2Nr');
      expect(request.headers.value('X-Togata-Pair'), pairId);
      expect(request.headers.value('X-Togata-Step'), PairStep.values[index].name);
      expect(request.headers.value(inviteHeader), isNull);
      expect(request.contentLength, 0);
      expect(request.bytes, isEmpty);
    }
  });

  mockTest('添加电脑使用独立 add 步骤，密文只经 wait 响应头接收', (http, file) async {
    http.response = _Response(204);
    expect(await file.pair(pairId, PairStep.join, invitation: invitation), isNull);
    final sent = http.requests.single;
    expect(sent.headers.value('X-Togata-Step'), 'add');
    expect(sent.headers.value(inviteHeader), invitation);
    expect(sent.bytes, isEmpty);
    expect(sent.contentLength, 0);

    http.response = _Response(204)..headers.set(inviteHeader, invitation);
    expect(await file.pair(pairId, PairStep.wait), invitation);
    expect(http.requests.last.headers.value(inviteHeader), isNull);
  });

  mockTest('拒绝错误步骤、空值、非法格式和超长加密邀请', (http, file) async {
    await expectLater(file.pair(pairId, PairStep.ready, invitation: invitation), throwsA(problem));
    for (final invalid in ['', 'togata1.${'@' * 60}', '${invitation}AA']) {
      await expectLater(file.pair(pairId, PairStep.join, invitation: invalid), throwsA(problem));
    }
    expect(http.requests, isEmpty);

    http.response = _Response(204)..headers.set(inviteHeader, invitation);
    await expectLater(file.pair(pairId, PairStep.join), throwsA(problem));
    for (final invalid in ['', 'togata1.${'@' * 60}', '${invitation}AA']) {
      http.response = _Response(204)..headers.set(inviteHeader, invalid);
      await expectLater(file.pair(pairId, PairStep.wait), throwsA(problem));
    }
  });

  mockTest('扫码配对区分服务不支持、顺序错误和二维码失效', (http, file) async {
    final messages = {
      200: '未完成扫码配对',
      307: '不跟随重定向',
      400: '手动输入',
      401: '拒绝访问',
      404: '手动输入',
      409: '配对步骤不一致',
      410: '二维码已过期或对方已取消',
    };
    for (final entry in messages.entries) {
      http.response = _Response(entry.key);
      await expectLater(
        file.pair(pairId, PairStep.join),
        throwsA(problem.having((e) => e.message, 'message', contains(entry.value))),
      );
    }
    expect(http.requests, hasLength(messages.length));
  });

  mockTest('取消扫码配对会关闭正在等待响应的连接', (http, file) async {
    http.response = _Response(204);
    http.responseGate = Completer<void>();
    final result = expectLater(file.pair(pairId, PairStep.wait), throwsA(same(cancelledSync)));
    await Future<void>.delayed(Duration.zero);
    expect(http.requests.single.headers.value('X-Togata-Step'), 'wait');
    file.cancel();
    await result;
    expect(http.forced, isTrue);
  });

  mockTest('超时与取消会关闭连接，迟到的连接无法补发请求体', (http, _) async {
    final file = HttpsSyncFile(target, timeout: const Duration(milliseconds: 15));
    http.stall = Completer<void>();
    await expectLater(file.write('sample', matching: null), throwsA(problem));
    expect(http.forced, isTrue);
    http.stall!.complete();
    await Future<void>.delayed(Duration.zero);
    expect(http.requests.single.aborted, isTrue);
    expect(http.requests.single.bytes, isEmpty);
    file.cancel();
    await expectLater(file.read(), throwsA(same(cancelledSync)));
    expect(http.requests, hasLength(1));
  });
}
