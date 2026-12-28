import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/downloads.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/transport.dart';

class _Relay implements RustRelay {
  _Relay(this.uri);
  @override
  final Uri uri;
  bool closed = false;
  @override
  void close() => closed = true;
}

void main() {
  final token = 'd' * 48;
  final film = Film(id: 'remote', title: '测试:影片/试映', year: 2024);
  final direct = MovieSource(url: 'https://media.example.org/film.mp4');
  final sample = File(p.absolute('test', 'fixtures', 'probe.mp4'));
  late HttpServer server;
  late Uri root;
  late Directory work;
  late List<Film> saved;
  late _Relay relay;

  setUp(() async {
    final parent = await Directory(p.absolute('_work', 'movie-download')).create(recursive: true);
    work = await parent.createTemp('download-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    root = Uri.parse('http://127.0.0.1:${server.port}/$token/');
    saved = [];
  });

  tearDown(() async {
    await server.close(force: true);
    await work.delete(recursive: true);
  });

  MovieDownloads downloads({bool mobile = false, Future<void> Function(Film)? add}) => MovieDownloads(
    work.path,
    mobile: mobile,
    add: add ?? (movie) async => saved.add(movie),
    openRelay: (url, {required hls, required vodOnly, required mode}) {
      expect(mode, 'direct');
      expect(vodOnly, isTrue);
      expect(url, hls ? 'https://media.example.org/film.m3u8' : direct.url);
      return relay = _Relay(root.resolve(hls ? '0.m3u8' : '0.mp4'));
    },
  );

  Future<void> serveSample(HttpRequest request) async {
    request.response.contentLength = await sample.length();
    await request.response.addStream(sample.openRead());
    await request.response.close();
  }

  test('手机直链完整下载后重开个人片库，只保存可解析的本机引用', () async {
    final content = p.absolute('content');
    var library = await MobileLibrary.open(content, work.path);
    addTearDown(() => library.shutdown());
    server.listen(serveSample);
    final job = downloads(
      mobile: true,
      add: (movie) async {
        await library.addMobileImports([movie]);
      },
    );
    expect(await job.start(film, direct, mode: 'direct'), contains('已下载'));
    expect(relay.closed, isTrue);
    expect(job.progress, 1);
    await library.shutdown();
    library = await MobileLibrary.open(content, work.path);
    final movie = library.profile.imports.single;
    final source = movie.sources.single;
    final path = library.internalUrl(movie, source)!;
    expect(source.url, matches(RegExp(r'^imports/[a-f0-9]{32}\.mp4$')));
    expect(await File(path).length(), await sample.length());
    expect(jsonEncode(movie), isNot(contains(direct.url)));
    expect(await job.start(movie, source, mode: 'direct'), contains('已在本机'));
    await library.removeMobileImport(movie);
    expect(await File(path).exists(), isFalse);
  });

  test('HLS 逐片合并为自含 TS，文件名不受路径字符影响', () async {
    final first = List.generate(188 * 3, (index) => index % 188 == 0 ? 0x47 : 0);
    final second = [...first]..last = 42;
    server.listen((request) async {
      final data = switch (request.uri.pathSegments.last) {
        '0.m3u8' => utf8.encode('#EXTM3U\n#EXTINF:1,\n1.ts\n#EXTINF:1,\n2.ts\n#EXT-X-ENDLIST\n'),
        '1.ts' => first,
        '2.ts' => second,
        _ => throw StateError('未知分片'),
      };
      request.response.contentLength = data.length;
      request.response.add(data);
      await request.response.close();
    });
    final job = downloads();
    final result = await job.start(
      film,
      MovieSource(url: 'https://media.example.org/film.m3u8'),
      mode: 'direct',
    );
    expect(result, contains('已下载'));
    final source = saved.single.sources.single;
    expect(source.local, isTrue);
    expect(source.hls, isFalse);
    expect(p.dirname(source.url), p.join(work.path, 'downloads'));
    expect(p.extension(source.url), '.ts');
    expect(await File(source.url).readAsBytes(), [...first, ...second]);
    expect(relay.closed, isTrue);
  });

  test('BT 只读独立会话的正片，释放会话后再登记片库', () async {
    final calls = <String>[];
    final size = await sample.length();
    server.listen(serveSample);
    final job = MovieDownloads(
      work.path,
      mobile: false,
      add: (movie) async {
        expect(calls.last, 'btClose');
        saved.add(movie);
      },
      createBt: () => RustBt.forTesting((op, body) {
        calls.add(op);
        if (op == 'btOpen') return {'stream': token};
        expect(body['stream'], token);
        return {
          'stream': token,
          'url': root.resolve('video.mp4').toString(),
          'bytes': size,
          'headerReady': true,
        };
      }),
    );
    final result = await job.start(
      film,
      MovieSource(provider: 'BT'),
      mode: 'system',
      torrentRequest: () async => {},
    );
    expect(result, contains('已下载'));
    expect(calls, ['btOpen', 'btStats', 'btClose']);
    expect(saved.single.sources.single.bytes, size);
    expect(saved.single.sources.single.provider, isEmpty);
  });

  for (final (code, detail) in const [
    ('bt-scan-unavailable', '无法初始化系统防护扫描（HRESULT 0x80070005）'),
    ('bt-scan-threat', '系统防护发现威胁（AMSI_RESULT 0x00008000）'),
    ('bt-scan-blocked', '系统防护策略阻止了此内容（AMSI_RESULT 0x00004000）'),
  ]) {
    test('BT 下载在打开或接收时保留系统防护错误，清理临时文件 · $code', () async {
      final calls = <String>[];
      final opening = code == 'bt-scan-unavailable';
      final size = await sample.length();
      var interrupted = false;
      server.listen((request) async {
        request.response.contentLength = size;
        final socket = await request.response.detachSocket();
        await socket.addStream(sample.openRead(0, 512));
        interrupted = true;
        await socket.close();
      });
      final job = MovieDownloads(
        work.path,
        mobile: false,
        add: (movie) async => saved.add(movie),
        createBt: () => RustBt.forTesting((op, body) {
          calls.add(op);
          if (op == 'btOpen') return {'stream': token};
          expect(body['stream'], token);
          if (op == 'btClose') return {};
          if (opening || interrupted) return {'failureCode': code, 'failure': detail};
          return {
            'stream': token,
            'url': root.resolve('video.mp4').toString(),
            'bytes': size,
            'headerReady': true,
          };
        }),
      );
      final result = await job.start(
        film,
        MovieSource(provider: 'BT'),
        mode: 'system',
        torrentRequest: () async => {},
      );
      expect(result, contains(detail));
      expect(result, isNot(contains(token)));
      expect(calls, ['btOpen', 'btStats', if (!opening) 'btStats', 'btClose']);
      expect(interrupted, !opening);
      expect(job.active, isFalse);
      expect(saved, isEmpty);
      expect(Directory(p.join(work.path, 'downloads')).listSync(), isEmpty);
    });
  }

  test('取消正在接收的影片不会登记或留下半截文件，同时点击不重开', () async {
    server.listen((request) async {
      request.response.bufferOutput = false;
      request.response.contentLength = 1024 * 1024;
      await request.response.addStream(sample.openRead());
      await request.response.flush();
    });
    final started = Completer<void>();
    final job = downloads();
    job.addListener(() {
      if (job.progress != null && !started.isCompleted) started.complete();
    });
    final finish = job.start(film, direct, mode: 'direct');
    try {
      await started.future.timeout(const Duration(seconds: 5));
      expect(await job.start(film, direct, mode: 'direct'), contains('正在下载'));
    } finally {
      await job.cancel();
    }
    expect(await finish, contains('已取消'));
    expect(relay.closed, isTrue);
    expect(job.active, isFalse);
    expect(saved, isEmpty);
    expect(Directory(p.join(work.path, 'downloads')).listSync(), isEmpty);
  });

  test('拒绝重定向、伪装视频，片库登记失败时也清掉文件', () async {
    var requestCount = 0;
    server.listen((request) async {
      requestCount++;
      if (requestCount == 1) {
        await request.response.redirect(root.resolve('redirect.mp4'));
      } else if (requestCount == 2) {
        const html = '<html>Not a video</html>';
        request.response.contentLength = html.length;
        request.response.write(html);
        await request.response.close();
      } else {
        await serveSample(request);
      }
    });
    final job = downloads(add: (_) async => throw const FileSystemException('写入失败'));
    for (var i = 1; i <= 3; i++) {
      final result = await job.start(film, direct, mode: 'direct');
      expect(result, contains('下载失败'));
      expect(result, isNot(contains(token)));
      expect(requestCount, i);
      expect(relay.closed, isTrue);
      expect(Directory(p.join(work.path, 'downloads')).listSync(), isEmpty);
    }
  });
}
