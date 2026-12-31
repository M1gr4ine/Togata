import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/player/caption_project.dart';
import 'package:togata/player/captions.dart';
import 'package:togata/player/screening.dart';
import 'package:togata/player/ticket.dart';
import 'package:togata/player/translation.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/worker.dart';

// Keep the real libmpv event queue, pause, track and decoder paths, but
// disable presentation. The separate window benchmark uses a real HWND.
class _Headless implements Desktop {
  @override
  Uint8List protect(Uint8List bytes, {required bool decrypt}) => Uint8List.fromList(bytes);
  @override
  int get video => 0;
  @override
  int get budget => 256;
  @override
  void keepAwake(bool on) {}
  @override
  void showVideo(Rect pixels, {int top = 0, int bottom = 0, int right = 0}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Deliver verified results in a controlled order and substitute only the
// upstream URL. The actual two encodes and the playback session stay real.
class _Sources extends FilmDesk {
  _Sources(super.paths, super.profile);
  Worker? fixture;
  @override
  Worker get streams => fixture ?? super.streams;
  final arrivals = StreamController<OnlineUpdate>();
  final routesFound = <MovieSource>[];
  final attempts = <String>[];
  late int port;
  @override
  Film current(Film film) => film.personal ? film : film.copyWith(sources: routesFound, indexed: false);
  @override
  Stream<OnlineUpdate> resolve(Film film, int tier) => arrivals.stream;
  @override
  RustRelay openFileRelay(MovieSource source) {
    attempts.add(source.label);
    if (source.label == '离线') throw const WorkerProblem('站点离线');
    final token = (source.width == 1280 ? 'a' : 'b') * 48;
    return RustRelay.open(
      source.url,
      hls: false,
      command: (op, body) {
        if (op == 'relayOpen') return {'url': 'http://127.0.0.1:$port/$token/0.mp4'};
        if (op != 'relayClose') throw StateError(op);
        return {};
      },
    );
  }

  @override
  WorkerCall request(String op, MovieSource source, int tier) {
    if (fixture != null) return super.request(op, source, tier);
    if (op != 'open' || !source.hls) throw StateError(op);
    final token = 'c' * 48;
    return WorkerCall(
      1,
      Future.value({
        'stream': token,
        'url': 'http://127.0.0.1:$port/$token/index.m3u8',
        'seconds': 9,
        'subtitles': [],
      }),
      () async {},
    );
  }
}

void main() {
  final install = p.normalize(
    p.absolute(Platform.environment['TOGATA_TEST_INSTALL'] ?? p.join('outputs', 'Togata')),
  );
  final ffmpeg =
      Platform.environment['TOGATA_TEST_FFMPEG'] ??
      p.absolute('.', '.tools', 'engine', 'ffmpeg', 'ffmpeg.exe');
  late Directory work;
  late _Sources desk;
  late List<MovieSource> sources;
  late List<String> notices;
  late Screening session;
  setUp(() async {
    final root = Directory(p.absolute('.', '_work', 'win3'));
    await root.create(recursive: true);
    work = await root.createTemp('switch-');
    final data = Paths(install, work.path, offlineCovers: true);
    final profile = await Profile.open(data);
    desk = _Sources(data, profile);
    notices = [];
    sources = [];
    for (final size in ['1280x720', '1920x1080']) {
      final path = p.join(work.path, '样片-$size.mp4');
      final result = await Process.run(ffmpeg, [
        '-nostdin',
        '-loglevel',
        'error',
        '-f',
        'lavfi',
        '-i',
        'color=c=blue:r=24:s=$size',
        '-an',
        '-t',
        '9',
        '-threads',
        '3',
        '-g',
        '24',
        '-c:v',
        'libx264',
        '-preset',
        'ultrafast',
        path,
      ]);
      expect(result.exitCode, 0, reason: result.stderr);
      sources.add(importMovie(path).sources.single);
    }
  });
  tearDown(() async {
    await session.finish();
    session.dispose();
    await desk.shutdown();
    await work.delete(recursive: true);
  });

  Future<void> waitFor(bool Function() test, String what) async {
    final elapsed = Stopwatch()..start();
    while (!test()) {
      if (session.error.isNotEmpty || elapsed.elapsed > const Duration(seconds: 6)) {
        final state = session.state;
        fail(
          '$what: ${session.error} $notices pos=${state.position} delay=${state.delay} '
          'sub=${state.selected('sub')?.label} progress=${session.progress}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 35));
    }
  }

  Future<({ApiProfile profile, List<List<String>> inputs})> translationStub({
    Future<void>? release,
    int statusCode = HttpStatus.ok,
    bool enabled = false,
    List<JsonMap>? contexts,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final inputs = <List<String>>[];
    server.listen((request) async {
      expect(request.method, 'POST');
      expect(request.uri.path, '/v1/chat/completions');
      expect(request.headers.value(HttpHeaders.authorizationHeader), 'Bearer test-key');
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>;
      final messages = body['messages'] as List;
      final payload = jsonDecode(messages.last['content'] as String) as Map<String, dynamic>;
      contexts?.add(payload);
      final lines = (payload['lines'] as List?)?.cast<Map<String, dynamic>>();
      if (lines != null) inputs.add(lines.map((line) => line['text'] as String).toList());
      if (release != null) await release;
      if (statusCode != HttpStatus.ok) {
        request.response.statusCode = statusCode;
        await request.response.close();
        return;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'choices': [
            {
              'message': {
                'content': jsonEncode({
                  if (lines == null)
                    'guide': '角色称呼使用小李'
                  else
                    'translations': [
                      for (final line in lines)
                        {'id': line['id'], 'text': line.containsKey('draft') ? '测试定稿' : '测试译文'},
                    ],
                }),
              },
            },
          ],
        }),
      );
      await request.response.close();
    });
    final profile = ApiProfile(
      name: '回环测试',
      endpoint: 'http://127.0.0.1:${server.port}',
      model: 'test',
      key: 'test-key',
      enabled: enabled,
    );
    return (profile: profile, inputs: inputs);
  }

  if (Platform.environment['TOGATA_TEST_STREAM_FIXTURE'] case final fixture?) {
    test('离线 HLS 续播时缺末段，真实中继和解码器保留原断点', () async {
      desk.fixture = Worker(fixture, ['--fixture', work.path]);
      final film = importMovie('https://fixture.example/resume.m3u8');
      session = Screening(desk, _Headless(), Ticket(film, route: film.sources.single), notices.add);
      final result = await Process.run(ffmpeg, [
        '-nostdin',
        '-loglevel',
        'error',
        '-i',
        sources.first.url,
        '-c',
        'copy',
        '-f',
        'hls',
        '-hls_time',
        '2',
        '-hls_playlist_type',
        'vod',
        '-hls_segment_filename',
        '%d.ts',
        'resume.m3u8',
      ], workingDirectory: work.path);
      expect(result.exitCode, 0, reason: result.stderr);
      final playlist = File(p.join(work.path, 'resume.m3u8'));
      final text = await playlist.readAsString();
      expect(text, contains('4.ts'));
      await playlist.writeAsString(text.replaceFirst('4.ts', 'missing.ts'));
      desk.profile.record(film, 6, 9, source: HistorySource.capture(film.sources.single));
      await desk.profile.save();
      await session.start();
      await waitFor(() => session.error.isNotEmpty || session.finished, '等待缺段中断');
      expect(session.error, contains('分片'));
      expect(session.finished, isFalse);
      await desk.profile.settle();
      final saved = Profile.read(desk.paths).last(film)!;
      expect(saved.finished, isFalse);
      expect(saved.resume, greaterThanOrEqualTo(6));
    });
  }

  test('下载的 HLS 保存为本机 TS 后能暂停定位到两个关键帧之间', () async {
    final path = p.join(work.path, '下载.ts');
    final result = await Process.run(ffmpeg, [
      '-nostdin',
      '-loglevel',
      'error',
      '-i',
      sources.first.url,
      '-c',
      'copy',
      path,
    ]);
    expect(result.exitCode, 0, reason: result.stderr);
    session = Screening(desk, _Headless(), Ticket(importMovie(path), paused: true), notices.add);
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    await session.seek(3.6);
    await waitFor(() => !session.seeking && (session.at - 3.6).abs() < .05, '本机 TS 定位');
    expect(session.state.paused, isTrue);
  });

  test('伪装为 MP4 的清单不触发二次请求，核验的 HLS 可正常读取本机分片', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    desk.port = server.port;
    final segment = File(p.join(work.path, 'segment.ts'));
    final encode = await Process.run(ffmpeg, [
      '-nostdin',
      '-loglevel',
      'error',
      '-i',
      sources.first.url,
      '-c',
      'copy',
      segment.path,
    ]);
    expect(encode.exitCode, 0, reason: encode.stderr);
    final requests = <String>[];
    server.listen((req) async {
      requests.add(req.uri.path);
      final out = req.response;
      if (req.uri.path.endsWith('/segment.ts')) {
        out.headers.contentType = ContentType('video', 'mp2t');
        out.add(await segment.readAsBytes());
      } else {
        final hls = req.uri.path.endsWith('/index.m3u8');
        out.headers.contentType = hls
            ? ContentType('application', 'vnd.apple.mpegurl')
            : ContentType('video', 'mp4');
        out.write('#EXTM3U\n#EXT-X-TARGETDURATION:9\n#EXTINF:9,\nsegment.ts\n#EXT-X-ENDLIST\n');
      }
      await out.close();
    });
    final film = importMovie('https://fixture.invalid/file.mp4');
    session = Screening(desk, _Headless(), Ticket(film), notices.add);
    await session.start();
    expect(session.ready, isFalse);
    expect(session.error, isNotEmpty);
    expect(requests, isNotEmpty);
    expect(requests, everyElement(endsWith('/0.mp4')));
    await session.play(Ticket(importMovie('https://fixture.invalid/index.m3u8'), paused: true));
    expect(session.ready, isTrue, reason: session.error);
    expect(requests.last, endsWith('/segment.ts'));
  });

  test('首条源失效后等待后续结果，3 秒内补到同版的首选画质可升级', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    desk.port = server.port;
    server.listen((req) async {
      final source = req.uri.pathSegments.first == 'a' * 48 ? sources.first : sources.last;
      final file = File(source.url);
      req.response.contentLength = await file.length();
      req.response.headers.contentType = ContentType('video', 'mp4');
      await file.openRead().pipe(req.response);
    });
    final movie = Film(id: 'check:1', title: '换线回归', year: 2026, indexed: true, durationSeconds: 9);
    session = Screening(desk, _Headless(), Ticket(movie), notices.add);
    await desk.load();
    desk.profile.selectedSites = desk.catalog.recommended;
    void publish(String name, int width, int height) {
      desk.routesFound.add(
        MovieSource(
          label: name,
          url: 'https://fixture.invalid/$width-$name.mp4',
          width: width,
          height: height,
          measured: true,
          verified: true,
          durationSeconds: 9,
        ),
      );
      desk.arrivals.add(OnlineUpdate(name, film: desk.current(movie), done: true));
    }

    final playing = session.start();
    await waitFor(() => desk.arrivals.hasListener, '查找线路');
    publish('离线', 1280, 720);
    await waitFor(() => desk.attempts.isNotEmpty, '第一次连接');
    publish('待机线路', 1280, 720);
    await playing;
    expect(session.ready, isTrue, reason: session.error);
    expect(session.state.height, 720);
    publish('首选线路', 1920, 1080);
    await waitFor(() => session.ready && session.state.height == 1080, '升级画质');
    await desk.arrivals.close();
    expect(desk.attempts, ['离线', '待机线路', '首选线路']);
  });

  test('HTTPS 单文件经回环中继保留暂停定位，连续快进后从当前播放进度后退', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final movie = p.join(work.path, 'loop.mp4');
    final loop = await Process.run(ffmpeg, [
      '-nostdin',
      '-loglevel',
      'error',
      '-stream_loop',
      '4',
      '-i',
      sources.first.url,
      '-c',
      'copy',
      '-movflags',
      '+faststart',
      movie,
    ]);
    expect(loop.exitCode, 0, reason: loop.stderr);
    final bytes = await File(movie).readAsBytes();
    final encodings = <String?>[];
    server.listen((req) async {
      encodings.add(req.headers.value(HttpHeaders.acceptEncodingHeader));
      final range = req.headers.value(HttpHeaders.rangeHeader);
      final start = int.tryParse(RegExp(r'^bytes=(\d+)-').firstMatch(range ?? '')?[1] ?? '') ?? 0;
      final out = req.response;
      out.headers.contentType = ContentType('video', 'mp4');
      out.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (range != null) {
        out.statusCode = HttpStatus.partialContent;
        out.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-${bytes.length - 1}/${bytes.length}');
      }
      out.contentLength = bytes.length - start;
      out.add(Uint8List.sublistView(bytes, start));
      await out.close();
    });
    desk.port = server.port;
    final film = importMovie('https://fixture.invalid/direct.mp4');
    session = Screening(desk, _Headless(), Ticket(film, paused: true), notices.add);
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    expect(encodings, isNotEmpty);
    expect(encodings, everyElement('identity'));
    await session.seek(5);
    await waitFor(() => !session.seeking && (session.at - 5).abs() < .05, '中继定位');
    expect(session.state.paused, isTrue);
    await Future.wait([session.seekBy(10), session.seekBy(10)]);
    await waitFor(() => !session.seeking && (session.at - 25).abs() < .1, '连续快进累计两次');
    await session.toggle();
    await waitFor(() => session.at > 25.5, '继续放映');
    final from = session.at;
    await session.seekBy(-10);
    await waitFor(() => !session.seeking, '播放中后退');
    expect(session.at, closeTo(from - 10, .35));
    expect(session.playing, isTrue);
    await session.seekBy(10);
    await waitFor(() => !session.seeking, '播放中快进');
    expect(session.at, closeTo(from, .6));
  });

  test('HLS 首选字幕失败后使用下一轨；更换默认服务立即撤下旧自动 API，保留手选服务', () async {
    final film = importMovie(sources.first.url);
    session = Screening(desk, _Headless(), Ticket(film, paused: true), notices.add);
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    final ai = session.captions!;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = Uri.parse('http://127.0.0.1:${server.port}/sample/video.m3u8');
    final requested = <String>[];
    server.listen((req) async {
      requested.add(req.uri.path);
      if (req.uri.path.endsWith('0.vtt')) {
        req.response.statusCode = 404;
      } else {
        req.response.write('WEBVTT\n\n00:00:00.000 --> 00:00:08.400\nFixture captions\n');
      }
      await req.response.close();
    });
    final old = ApiProfile(
      name: 'A',
      endpoint: 'https://one.example.org',
      model: 'sample',
      key: 'fixture-a',
      enabled: true,
    );
    final other = ApiProfile(
      name: 'B',
      endpoint: 'https://two.example.org',
      model: 'sample',
      key: 'fixture-b',
    );
    final profiles = [old, other];
    await ai.vault.save(profiles, old.id);
    await ai.clear();
    await ai.begin(
      session.state,
      [
        Caption(url: base.resolve('0.vtt').toString(), label: '简中', language: 'zh-Hans'),
        Caption(url: base.resolve('1.vtt').toString(), label: 'English', language: 'en'),
      ],
      film: film,
      route: film.id,
      hls: base,
    );
    await waitFor(() => session.state.selected('sub')?.language == 'en', '回落到英语文字字幕');
    expect(requested, ['/sample/0.vtt', '/sample/1.vtt']);
    expect(notices.single, contains('简中'));
    expect(ai.mode, CaptionMode.text);
    expect(ai.api?.id, old.id);
    await ai.manageApi(() => ai.vault.save(profiles, other.id));
    expect(ai.api, isNull);
    await ai.changeApi(old);
    await ai.manageApi(() => ai.vault.save(profiles, other.id));
    expect(ai.api?.id, old.id);
    await ai.manageApi(() => ai.vault.save([other], other.id));
    expect(ai.api, isNull);
  });

  test('真实 libmpv 自动预译开场外挂字幕，开播后按原时间显示译文', () async {
    final caption = File(p.setExtension(sources.first.url, '.en.srt'));
    await caption.writeAsString(
      '1\n00:00:00,000 --> 00:00:04,000\nHello, this is a local test.\n\n'
      '2\n00:00:04,000 --> 00:00:08,400\nThe next sentence.\n',
    );
    final film = importMovie(sources.first.url);
    final (:profile, :inputs) = await translationStub(enabled: true);
    final headless = _Headless();
    await Vault(desk.paths, headless.protect).save([profile], profile.id);
    session = Screening(desk, headless, Ticket(film), notices.add);
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    final ai = session.captions!;
    expect(inputs.first, contains('Hello, this is a local test.'));
    expect(ai.status, startsWith('已预译'));
    await waitFor(() => session.state.selected('sub')?.external == true, '选择外挂英文字幕');
    final engine = await session.engine;
    final cues = await engine.call('cues', 0.0) as List;
    expect(cues.map((cue) => cue['text']), contains('Hello, this is a local test.'));
    final quick = await engine.call('cues', 4.5) as List;
    final smart = await engine.call('contextCues', 4.5) as List;
    expect(quick.map((cue) => cue['text']), ['The next sentence.']);
    expect(smart.map((cue) => cue['text']), ['Hello, this is a local test.', 'The next sentence.']);

    await waitFor(() => session.at > .2, '播放器推进');
    await waitFor(() => ai.mode == CaptionMode.text, '预译模式');
    expect(await engine.call('get', 'sub-visibility'), isFalse);
    await ai.changeApi(null);
    expect(ai.mode, CaptionMode.original);
    expect(await engine.call('get', 'sub-visibility'), isTrue);
    expect(await engine.call('get', 'sid'), session.state.selected('sub')?.id);
    expect(notices.where((notice) => notice.contains('失败')), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('真实 libmpv 暂停时切换到精译，读取完整外挂字幕并校对导出', () async {
    final caption = File(p.join(work.path, 'whole.srt'));
    await caption.writeAsString(
      '1\n00:00:00,000 --> 00:00:03,000\nFirst line.\n\n'
      '2\n00:01:02,000 --> 00:01:04,500\nFinal line.\n',
    );
    final film = importMovie(sources.first.url).copyWith(imdb: 'tt1234567');
    session = Screening(desk, _Headless(), Ticket(film, paused: true), notices.add);
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    final ai = session.captions!;
    await ai.add(caption.path);
    await waitFor(() => session.state.selected('sub')?.title == 'whole.srt', '外挂字幕启用');
    final contexts = <JsonMap>[];
    final stub = await translationStub(contexts: contexts);
    await ai.changeApi(stub.profile);
    await ai.select(session.state.selected('sub'), translate: true);
    await ai.changeTranslationMode(TranslationMode.full);
    await waitFor(() => ai.output != null || ai.mode == CaptionMode.original, '精译结束');
    expect(ai.output, isNotNull, reason: ai.status);
    expect(contexts.first['dialogue'], [
      [0, 'First line.'],
      [1, 'Final line.'],
    ]);
    expect(contexts.first['film'], containsPair('imdb', film.imdb));
    expect(contexts.last['guide'], '角色称呼使用小李');
    final parsed = parseCaptions(await ai.output!.readAsString());
    expect(parsed.last, (start: 62000, end: 64500, text: '测试定稿'));
    expect(session.state.paused, isTrue);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('预译等候到上限仍开播，慢回复、字幕空档和回跳都保持原生字幕隐藏', () async {
    final caption = File(p.setExtension(sources.first.url, '.en.srt'));
    await caption.writeAsString(
      '1\n00:00:00,000 --> 00:00:03,000\nSlow first line.\n\n'
      '2\n00:00:05,000 --> 00:00:08,400\nSecond line.\n',
    );
    final film = importMovie(sources.first.url);
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    final (:profile, :inputs) = await translationStub(release: release.future, enabled: true);
    final headless = _Headless();
    await Vault(desk.paths, headless.protect).save([profile], profile.id);
    session = Screening(desk, headless, Ticket(film), notices.add);
    final loading = session.start();
    await waitFor(() => inputs.isNotEmpty, '等待慢速模拟 API 收到首条字幕');
    expect(inputs.first, contains('Slow first line.'));
    expect(session.ready, isFalse);
    expect(session.state.paused, isTrue);
    final engine = await session.engine;
    expect(await engine.call('get', 'sub-visibility'), isFalse, reason: '开场预译时不提前显示原生字幕');
    await waitFor(() => session.at > .2, '首句原文开始播放');
    await loading;
    final ai = session.captions!;
    expect(ai.status.startsWith('已预译'), isFalse);
    expect(await engine.call('get', 'sub-visibility'), isFalse);
    expect(session.state.subtitle, 'Slow first line.');
    release.complete();
    await waitFor(() => ai.status.startsWith('已预译'), '慢速预译完成');
    expect(await engine.call('get', 'sub-visibility'), isFalse);
    await session.seek(4);
    await waitFor(() => !session.seeking && session.at >= 4, '跳转到字幕空档');
    expect(await engine.call('get', 'sub-visibility'), isFalse);
    expect(await engine.call('get', 'sub-text'), isIn([null, '']));
    await waitFor(() => session.state.subtitle == 'Second line.', '空档后继续解码第二句');
    expect(await engine.call('get', 'sub-visibility'), isFalse);
    await session.seek(1);
    await waitFor(() => !session.seeking && session.at >= 1.2 && session.at < 3, '跳回首条字幕');
    expect(await engine.call('get', 'sub-visibility'), isFalse, reason: '跳转后仍处于预译模式');
    await ai.changeApi(null);
    expect(ai.mode, CaptionMode.original);
    expect(await engine.call('get', 'sub-visibility'), isTrue);
    expect(await engine.call('get', 'sid'), session.state.selected('sub')?.id);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('预译 API 失败后恢复原字幕可见性', () async {
    final caption = File(p.join(work.path, 'failure-en.srt'));
    await caption.writeAsString('1\n00:00:00,000 --> 00:00:08,400\nFailure fixture.\n');
    final film = importMovie(sources.first.url);
    session = Screening(desk, _Headless(), Ticket(film, paused: true), notices.add);
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    final ai = session.captions!;
    await ai.add(caption.path);
    await waitFor(() => session.state.selected('sub')?.title == 'failure-en.srt', '选择失败测试字幕');
    final engine = await session.engine;
    final (:profile, :inputs) = await translationStub(statusCode: HttpStatus.internalServerError);
    await ai.changeApi(profile);
    await ai.select(session.state.selected('sub'), translate: true);
    expect(await engine.call('get', 'sub-visibility'), isFalse);
    await session.toggle();
    await waitFor(() => ai.mode == CaptionMode.original && ai.status.contains('失败'), '预译失败回退');
    expect(inputs.first, contains('Failure fixture.'));
    await waitFor(() => notices.any((notice) => notice.contains('失败')), '失败提示');
    // The failure handler updates mode before its asynchronous native reset completes.
    final elapsed = Stopwatch()..start();
    while (await engine.call('get', 'sub-visibility') != true) {
      if (elapsed.elapsed > const Duration(seconds: 3)) fail('预译失败后原字幕未恢复');
      await Future<void>.delayed(const Duration(milliseconds: 35));
    }
    expect(await engine.call('get', 'sid'), session.state.selected('sub')?.id);
  }, timeout: const Timeout(Duration(minutes: 1)));

  Future<Film> embeddedFilm(String codec, String line) async {
    final caption = File(p.join(work.path, 'embedded-track.srt'));
    await caption.writeAsString('1\n00:00:00,000 --> 00:00:08,400\n$line\n');
    final video = p.join(work.path, 'embedded-video.mkv');
    final result = await Process.run(ffmpeg, [
      '-nostdin',
      '-loglevel',
      'error',
      '-i',
      sources.first.url,
      '-i',
      caption.path,
      '-map',
      '0:v:0',
      '-map',
      '1:0',
      '-c:v',
      'copy',
      '-c:s',
      codec,
      '-metadata:s:s:0',
      'language=eng',
      video,
    ]);
    expect(result.exitCode, 0, reason: result.stderr);
    // The playback test can now read the subtitle only from the container.
    await caption.delete();
    return importMovie(video);
  }

  for (final codec in ['srt', 'ass']) {
    test('真实 libmpv 无中文字幕时自动预译内封英文 $codec 文字轨', () async {
      final film = await embeddedFilm(codec, 'Automatic embedded subtitle.');
      final (:profile, :inputs) = await translationStub(enabled: true);
      final headless = _Headless();
      await Vault(desk.paths, headless.protect).save([profile], profile.id);
      desk.profile.showChineseSubtitles = true;
      desk.profile.translateCaptions = true;
      session = Screening(desk, headless, Ticket(film, paused: true), notices.add);
      await session.start();
      expect(session.ready, isTrue, reason: session.error);
      final ai = session.captions!;
      await waitFor(
        () => session.state.selected('sub') != null && ai.mode == CaptionMode.text,
        '自动选择并预译内封英文字幕',
      );
      final track = session.state.selected('sub')!;
      expect(track.external, isFalse);
      expect(track.language, 'eng');
      expect(track.codec, codec == 'srt' ? 'subrip' : codec);
      expect(ai.api?.id, profile.id);
      expect(ai.mode, CaptionMode.text);
      final engine = await session.engine;
      await waitFor(() => ai.status.startsWith('已预译'), '自动预译内封字幕');
      expect(inputs, isNotEmpty);
      expect(inputs.first, contains('Automatic embedded subtitle.'));
      expect(session.state.paused, isTrue);
      expect(await engine.call('get', 'sub-visibility'), isFalse, reason: '暂停首帧已呈现到达的译文');
      expect(ai.mode, CaptionMode.text);
      expect(notices.where((notice) => notice.contains('失败')), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 1)));
  }

  test('真实 libmpv 手动预译内封英文文字轨并恢复原文', () async {
    final film = await embeddedFilm('srt', 'Embedded subtitle fixture.');
    session = Screening(desk, _Headless(), Ticket(film, paused: true), notices.add);
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    await waitFor(() => session.state.selected('sub') != null, '选择内封文字轨');
    final track = session.state.selected('sub')!;
    expect(track.external, isFalse);
    expect(track.language, 'eng');
    final engine = await session.engine;
    final cues = await engine.call('cues', 0.0) as List;
    expect(cues.map((cue) => cue['text']), contains('Embedded subtitle fixture.'));
    final (:profile, :inputs) = await translationStub();
    final ai = session.captions!;
    await ai.changeApi(profile);
    await ai.select(track, translate: true);
    expect(inputs, isEmpty);
    await session.toggle();
    await waitFor(() => ai.status.startsWith('已预译'), '内封字幕预译');
    expect(inputs.first, contains('Embedded subtitle fixture.'));
    await waitFor(() => session.at > .2, '播放器推进');
    expect(await engine.call('get', 'sub-visibility'), isFalse);
    await ai.changeApi(null);
    expect(ai.mode, CaptionMode.original);
    expect(await engine.call('get', 'sub-visibility'), isTrue);
    expect(await engine.call('get', 'sid'), track.id);
    expect(notices.where((notice) => notice.contains('失败')), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('真实 libmpv 从 BT 历史换到片尾短五秒的普通片源，提前退出不回写回放位置', () async {
    final path = p.join(work.path, 'resume.mp4');
    final loop = await Process.run(ffmpeg, [
      '-nostdin',
      '-loglevel',
      'error',
      '-stream_loop',
      '11',
      '-i',
      sources.first.url,
      '-c',
      'copy',
      path,
    ]);
    expect(loop.exitCode, 0, reason: loop.stderr);
    final route = importMovie(path).sources.single.copyWith(durationSeconds: 108);
    final film = Film(id: 'check:resume', title: '进度测试', year: 2026, indexed: true);
    final bt = MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'a' * 40}');
    await desk.load();
    desk.profile.record(film.copyWith(id: 'bt-film:fixture'), 77, 113, source: HistorySource.capture(bt));
    session = Screening(desk, _Headless(), Ticket(film, route: route, paused: true), notices.add);
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    expect(session.state.paused, isTrue);
    expect(session.at, closeTo(72, .1));
    await session.finish();
    expect(desk.profile.history.single.position, 77);
  });

  test('已知片长的历史续播定位到记录前五秒', () async {
    final route = sources.first.copyWith(durationSeconds: 9);
    final film = importMovie(route.url).copyWith(sources: [route]);
    desk.profile.record(film, 7, 9);
    session = Screening(desk, _Headless(), Ticket(film, paused: true), notices.add);

    await session.start();

    expect(session.ready, isTrue, reason: session.error);
    expect(session.state.paused, isTrue);
    expect(session.at, closeTo(2, .1));
    expect(desk.profile.last(film)?.position, 7);
    await session.finish();
    expect(desk.profile.last(film)?.position, closeTo(2, .1));
  });

  test('同片跨画质保留进度、暂停、倍速和手选字幕；关字幕后换回仍关闭', () async {
    final film = importMovie(sources.first.url).copyWith(sources: sources);
    session = Screening(desk, _Headless(), Ticket(film, paused: true), notices.add);
    Future<void> switchTo(MovieSource route) async {
      await session.play(
        Ticket(
          film,
          route: route,
          position: session.at,
          previousDuration: session.state.duration,
          paused: session.state.paused,
        ),
      );
      expect(session.ready, isTrue, reason: session.error);
      expect(session.state.paused, isTrue);
      expect(session.at, closeTo(3.5, .05));
      expect(session.state.speed, 1.5);
    }

    final caption = File(p.join(work.path, '我的字幕.srt'));
    await caption.writeAsString('1\n00:00:00,000 --> 00:00:08,400\n测试换线\n');
    await File(p.setExtension(sources.first.url, '.zh-Hans.srt')).writeAsString(await caption.readAsString());
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    expect(session.state.height, 720);
    await waitFor(() => session.state.selected('sub')?.title.contains('zh-Hans') == true, '同名简中');
    await session.captions!.add(caption.path);
    await session.captions!.delay(.5);
    await session.rate(1.5);
    await session.seek(3.5);
    await waitFor(() => !session.seeking && session.state.delay == .5, '字幕延迟和定位');
    await switchTo(sources.last);
    expect(session.state.height, 1080);
    await waitFor(
      () => session.state.selected('sub')?.title == '我的字幕.srt' && session.state.delay == .5,
      '换线',
    );
    session.captions!.viewport(1318, 826, 110, 490);
    final backend = await session.engine;
    expect(await backend.call('get', 'sub-align-x'), 'left');
    session.captions!.viewport(1318, 826, 0, 0);
    expect(await backend.call('get', 'sub-align-x'), 'center');
    await session.captions!.select(null);
    await switchTo(sources.first);
    await waitFor(
      () => session.state.delay == .5 && session.state.tracks.where((t) => t.type == 'sub').length == 2,
      '回切',
    );
    expect(session.state.selected('sub'), isNull);
    expect(notices, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));
}
