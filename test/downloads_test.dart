import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/downloads.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/worker.dart';

class _Relay implements RustRelay {
  _Relay(this.uri);
  @override
  final Uri uri;
  bool closed = false;
  @override
  void close() => closed = true;
}

class _HlsWorker extends Fake implements MediaTransport {
  _HlsWorker(this.openReply);

  final Message openReply;
  final calls = <(String, Message)>[];

  @override
  WorkerCall begin(String op, [Message body = const {}]) {
    calls.add((op, body));
    return WorkerCall(1, Future.value(openReply), () async {});
  }

  @override
  Future<Message> call(String op, [Message body = const {}]) async {
    calls.add((op, body));
    return {};
  }
}

void main() {
  final token = 'd' * 48;
  final film = Film(id: 'remote', title: '测试:影片/试映', year: 2024);
  final direct = MovieSource(url: 'https://media.example.org/film.mp4');
  final sample = File(p.absolute('test', 'fixtures', 'probe.mp4'));
  final firstPart = List.generate(188 * 3, (index) => index % 188 == 0 ? 0x47 : 0);
  final secondPart = [...firstPart]..last = 42;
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

  MovieDownloads downloads({bool mobile = false, Profile? profile, Future<void> Function(Film)? add}) =>
      MovieDownloads(
        profile?.paths.profile ?? work.path,
        mobile: mobile,
        add: add ?? (movie) async => saved.add(movie),
        desktopDirectory: () => profile?.downloadDirectory,
        openRelay: (url, {required hls, required vodOnly, required mode, policy, onBlocked}) {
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

  const fullHd = '#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080\n3.m3u8\n';
  const masterPlaylist =
      '''#EXTM3U
${fullHd}#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="separate",NAME="外置",URI="4.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=3840x2160,AUDIO="separate"
5.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720
6.m3u8
''';
  final measuredHls = MovieSource(
    url: 'https://media.example.org/film.m3u8',
    width: 1920,
    height: 1080,
    measured: true,
    codec: 'hevc',
    audioCodec: 'aac',
    durationSeconds: 2,
    targetHeight: 1080,
  );

  Future<void> serveHls(HttpRequest request, {String? master}) async {
    final data = switch (request.uri.pathSegments.last) {
      '0.m3u8' when master != null => utf8.encode(master),
      '0.m3u8' ||
      '6.m3u8' => utf8.encode('#EXTM3U\n#EXTINF:1.5,\n1.ts\n#EXTINF:1.5,\n2.ts\n#EXT-X-ENDLIST\n'),
      '3.m3u8' => utf8.encode('#EXTM3U\n#EXTINF:2.0,\n2.ts\n#EXT-X-ENDLIST\n'),
      '1.ts' => firstPart,
      '2.ts' => secondPart,
      _ => throw StateError('未知分片'),
    };
    request.response.contentLength = data.length;
    request.response.add(data);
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

  test('桌面直链保存到自选文件夹，重开保留路径并可恢复默认目录', () async {
    final profileFolder = await Directory(p.join(work.path, '资料')).create();
    final folder = await Directory(p.join(work.path, '自选影片目录')).create();
    final paths = Paths(p.absolute('.'), profileFolder.path, macOS: !Platform.isWindows);
    final defaultDirectory = p.join(profileFolder.path, 'downloads');
    var desk = FilmDesk(paths, Profile.read(paths));
    addTearDown(() => desk.shutdown());
    expect(desk.downloads.directory, defaultDirectory);
    await desk.setDownloadDirectory(folder.path);
    expect(desk.downloads.directory, folder.path);
    await desk.shutdown();

    desk = FilmDesk(paths, Profile.read(paths));
    expect(desk.downloads.directory, folder.path);
    server.listen(serveSample);
    final job = downloads(
      profile: desk.profile,
      add: (movie) async {
        desk.profile.imports.add(movie);
        await desk.profile.save();
      },
    );
    expect(await job.start(film, direct, mode: 'direct'), contains('已下载'));
    final local = Profile.read(paths).imports.single.sources.single;
    expect(p.dirname(local.url), folder.path);
    expect(await File(local.url).readAsBytes(), await sample.readAsBytes());
    expect(await Directory(defaultDirectory).exists(), isFalse);

    await desk.setDownloadDirectory(null);
    expect(desk.downloads.directory, defaultDirectory);
    final reopened = Profile.read(paths);
    expect(reopened.downloadDirectory, isNull);
    expect(reopened.imports.single.sources.single.url, local.url);
    expect(await File(local.url).exists(), isTrue);
  });

  test('HLS 逐片合并为自含 TS，文件名不受路径字符影响', () async {
    server.listen(serveHls);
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
    expect(await File(source.url).readAsBytes(), [...firstPart, ...secondPart]);
    expect(relay.closed, isTrue);
  });

  test('手机 HLS 详情选 720p 后只下载对应子清单和分片，片库不记录旧实测', () async {
    final requests = <String>[];
    server.listen((request) async {
      requests.add(request.uri.pathSegments.last);
      await serveHls(request, master: masterPlaylist);
    });
    final job = downloads(mobile: true);
    final result = await job.start(
      film,
      measuredHls,
      mode: 'direct',
      chooseHls: (variants) async {
        expect(requests, ['0.m3u8']);
        expect(variants, [
          (width: 1920, height: 1080, bandwidth: 2000000),
          (width: 1280, height: 720, bandwidth: 1000000),
        ]);
        return 1;
      },
    );
    expect(result, contains('已下载'));
    expect(requests, ['0.m3u8', '6.m3u8', '1.ts', '2.ts']);
    final local = saved.single.sources.single;
    expect((local.width, local.height, local.measured, local.codec, local.audioCodec), (0, 0, false, '', ''));
    expect(await File(p.join(work.path, local.url)).readAsBytes(), [...firstPart, ...secondPart]);
    expect(relay.closed, isTrue);
  });

  for (final cancelJob in [false, true]) {
    test('手机 HLS 等待选档期间可以${cancelJob ? '取消任务' : '关闭选择'}', () async {
      final requests = <String>[];
      server.listen((request) async {
        requests.add(request.uri.pathSegments.last);
        await serveHls(request, master: masterPlaylist.replaceFirst(fullHd, ''));
      });
      final choosing = Completer<void>();
      final choice = Completer<int?>();
      final job = downloads(mobile: true);
      final finish = job.start(
        film,
        measuredHls,
        mode: 'direct',
        chooseHls: (variants) {
          expect(variants, [(width: 1280, height: 720, bandwidth: 1000000)]);
          choosing.complete();
          return choice.future;
        },
      );
      await choosing.future.timeout(const Duration(seconds: 5));
      if (cancelJob) {
        await job.cancel().timeout(const Duration(seconds: 5));
        choice.complete(0);
      } else {
        choice.complete(null);
      }
      expect(await finish, contains('已取消下载'));
      expect(requests, ['0.m3u8']);
      expect(relay.closed, isTrue);
      expect(job.active, isFalse);
      expect(saved, isEmpty);
      expect(Directory(job.directory).listSync(), isEmpty);
    });
  }

  for (final (label, width, height, measured, accepted) in const [
    ('720p 已实测', 1280, 720, true, true),
    ('退回 1080p', 1920, 1080, true, false),
    ('只有标称 720p', 1280, 720, false, false),
  ]) {
    test('桌面 HLS 下载同一地址选定的 720p · $label', () async {
      final requests = <String>[];
      server.listen((request) async {
        requests.add(request.uri.pathSegments.last);
        await serveHls(request);
      });
      final source = MovieSource(
        url: 'https://media.example.org/film.m3u8',
        width: 1920,
        height: 1080,
        measured: true,
        codec: 'hevc',
        durationSeconds: 2,
        availableTiers: [720, 1080],
        targetHeight: 720,
      );
      final worker = _HlsWorker({
        'stream': token,
        'url': root.resolve('0.m3u8').toString(),
        'width': width,
        'height': height,
        'measured': measured,
        'codec': 'h264',
        'seconds': 3.0,
      });
      final job = downloads();
      final result = await job.start(film, source, mode: 'direct', streams: worker);
      expect(worker.calls.map((call) => call.$1), ['open', 'close']);
      expect(worker.calls.first.$2, {'url': source.url, 'kind': 'hls', 'target': 720, 'mode': 'direct'});
      expect(worker.calls.last.$2, {'stream': token});
      if (accepted) {
        expect(result, contains('已下载'));
        expect(requests, ['0.m3u8', '1.ts', '2.ts']);
        final movie = saved.single;
        final local = movie.sources.single;
        expect(await File(local.url).readAsBytes(), [...firstPart, ...secondPart]);
        expect((local.width, local.height, local.measured, local.codec), (1280, 720, true, 'h264'));
        expect(movie.durationSeconds, 3);
        expect(local.durationSeconds, 3);
      } else {
        expect(result, contains('无法核实所选画质'));
        expect(requests, isEmpty);
        expect(saved, isEmpty);
        expect(Directory(job.directory).listSync(), isEmpty);
      }
    });
  }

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
        if (op == 'btClose') return {};
        expect(op, 'btStats');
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

  test('等待 BT 清单期间换网，默认不再启动节点连接，确认后可重开', () async {
    final started = Completer<void>();
    final manifest = Completer<Message>();
    var opens = 0;
    final size = await sample.length();
    server.listen(serveSample);
    final job = MovieDownloads(
      work.path,
      mobile: true,
      add: (movie) async => saved.add(movie),
      createBt: () => RustBt.forTesting((op, body) {
        if (op == 'btOpen') {
          opens++;
          return {'stream': token};
        }
        if (op == 'btClose') return {};
        return {
          'stream': token,
          'url': root.resolve('video.mp4').toString(),
          'bytes': size,
          'headerReady': true,
        };
      }),
    );
    final source = MovieSource(provider: 'BT');
    final pending = job.start(
      film,
      source,
      mode: 'system',
      torrentRequest: () {
        started.complete();
        return manifest.future;
      },
    );
    await started.future;
    RustBt.networkChanged();
    manifest.complete({});
    expect(await pending, contains('网络已变化'));
    expect(opens, 0);
    expect(saved, isEmpty);
    expect(Directory(job.directory).listSync(), isEmpty);
    expect(await job.start(film, source, mode: 'system', torrentRequest: () async => {}), contains('已下载'));
    expect(opens, 1);
    expect(saved, hasLength(1));
  });

  for (final (truncated, networkChanged, detail) in const [
    (false, false, 'BT 正片大小不符'),
    (true, false, '影片传输中断'),
    (true, true, '网络已变化，BT 下载已停止'),
  ]) {
    test('BT 下载失败会关闭会话并清理临时文件 · $detail', () async {
      final calls = <String>[];
      final size = await sample.length();
      server.listen((request) async {
        if (!truncated) {
          await serveSample(request);
          return;
        }
        request.response.contentLength = size;
        final socket = await request.response.detachSocket();
        await socket.addStream(sample.openRead(0, 512));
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
          expect(op, 'btStats');
          if (networkChanged && calls.length > 2) {
            return {'failureCode': 'bt-network-changed', 'failure': '网络已变化'};
          }
          return {
            'stream': token,
            'url': root.resolve('video.mp4').toString(),
            'bytes': truncated ? size : size + 1,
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
      expect(calls, ['btOpen', 'btStats', 'btStats', 'btClose']);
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
