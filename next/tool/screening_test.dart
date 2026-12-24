import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata_next/catalog/catalog.dart';
import 'package:togata_next/desk.dart';
import 'package:togata_next/desktop.dart';
import 'package:togata_next/environment.dart';
import 'package:togata_next/player/captions.dart';
import 'package:togata_next/player/screening.dart';
import 'package:togata_next/player/ticket.dart';
import 'package:togata_next/player/translation.dart';
import 'package:togata_next/profile.dart';
import 'package:togata_next/worker.dart';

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
  final arrivals = StreamController<OnlineUpdate>();
  final routesFound = <MovieSource>[];
  final attempts = <String>[];
  @override
  Film current(Film film) => film.personal ? film : film.copyWith(sources: routesFound, indexed: false);
  @override
  Stream<OnlineUpdate> resolve(Film film, int tier) => arrivals.stream;
  @override
  WorkerCall request(String op, MovieSource source, int tier) {
    attempts.add(source.label);
    final result = source.label == '离线'
        ? Future<Message>.error(const WorkerProblem('站点离线'))
        : Future<Message>.value({
            'stream': source.label,
            'url': p.join(paths.profile, '样片-${source.width}x${source.height}.mp4'),
            'measured': true,
            'seconds': 9,
            'codec': 'h264',
            'width': source.width,
            'height': source.height,
            'latencyMs': 3,
            'resets': 0,
            'kbps': 0,
            'tiers': [],
            'measuredTiers': [],
            'masterRevision': '',
            'subtitles': [],
          });
    return WorkerCall(attempts.length, result, () async {});
  }
}

void main() {
  final install = p.normalize(p.absolute('..', 'outputs', 'Togata-Next'));
  late Directory work;
  late _Sources desk;
  late List<MovieSource> sources;
  late List<String> notices;
  late Screening session;
  setUp(() async {
    final root = Directory(p.absolute('..', '_work', 'win3'));
    await root.create(recursive: true);
    work = await root.createTemp('switch-');
    final data = Paths(install, work.path, offlineCovers: true);
    final profile = await Profile.open(data);
    desk = _Sources(data, profile);
    notices = [];
    sources = [];
    for (final size in ['1280x720', '1920x1080']) {
      final path = p.join(work.path, '样片-$size.mp4');
      final result = await Process.run(data.exe('media/ffmpeg.exe'), [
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

  test('首条源失效后等待后续结果，3 秒内补到同版的首选画质可升级', () async {
    final movie = Film(id: 'check:1', title: '换线回归', year: 2026, indexed: true, durationSeconds: 9);
    session = Screening(desk, _Headless(), Ticket(movie), notices.add);
    desk.profile.selectedSites = {'fixture'};
    await desk.load();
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
      movie: film.identity,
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
