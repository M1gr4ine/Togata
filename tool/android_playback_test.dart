import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/mobile/android_mpv.dart';
import 'package:togata/mobile/android_probe.dart';
import 'package:togata/player/engine.dart';

import '../test/support/android_mpv.dart';

const _bridge = MethodChannel('app.togata/player');

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  final lib = Platform.environment['TOGATA_TEST_MPV_DLL'] ?? p.absolute('native/win-x64/libmpv-2.dll');
  final ffmpeg = Platform.environment['TOGATA_TEST_FFMPEG'] ?? p.absolute('.tools/engine/ffmpeg/ffmpeg.exe');
  final skip = File(lib).existsSync() && File(ffmpeg).existsSync()
      ? false
      : '需要本机 libmpv 和 FFmpeg（TOGATA_TEST_MPV_DLL、TOGATA_TEST_FFMPEG）。';
  late String movie;
  late AndroidMpv player;
  late Engine engine;
  late List<(String, int, bool?)> hostCalls;
  Directory? work;
  Uri? playlist;
  int? surface;
  double? deviceBuffer;
  var serial = 0;

  setUpAll(() async {
    final root = await Directory(p.absolute('_work/android-mpv')).create(recursive: true);
    final fixture = work = await root.createTemp('playback-');
    final subtitles = File(p.join(fixture.path, 'caption.srt'));
    movie = p.join(fixture.path, 'test.mkv');
    await subtitles.writeAsString('1\n00:00:00,000 --> 00:00:05,500\nSynthetic caption\n');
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
      '-i',
      subtitles.path,
      '-map',
      '0:v',
      '-map',
      '1:a',
      '-map',
      '1:a',
      '-map',
      '2:s',
      '-metadata:s:a:0',
      'title=First',
      '-metadata:s:a:1',
      'title=Second',
      '-t',
      '6',
      '-c:v',
      'libx264',
      '-threads:v',
      '2',
      '-g',
      '24',
      '-c:a',
      'aac',
      '-c:s',
      'srt',
      movie,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    movie = File(movie).resolveSymbolicLinksSync();
  });

  tearDownAll(() async {
    if (work case final fixture?) {
      for (final name in ['test.mkv', 'caption.srt']) {
        final file = File(p.join(fixture.path, name));
        if (await file.exists()) await file.delete();
      }
      await fixture.delete();
    }
  });

  setUp(() {
    hostCalls = [];
    surface = null;
    playlist = null;
    deviceBuffer = null;
    messenger.setMockMethodCallHandler(_bridge, (call) async {
      final args = call.arguments as Map;
      switch (call.method) {
        case 'openSurface':
          expect(args['url'], playlist?.toString() ?? movie);
          expect(args['hls'], playlist != null);
          expect(surface, isNull, reason: 'mpv 结束渲染后才可以重建 Surface');
          final id = surface = ++serial;
          hostCalls.add(('openSurface', id, null));
          return {
            'textureId': id,
            'wid': 0,
            'width': 160,
            'height': 90,
            'foreground': true,
            'url': args['url'],
          };
        case 'focus':
        case 'awake':
        case 'closeSurface':
          final id = args['textureId'] as int;
          expect(id, surface);
          hostCalls.add((call.method, id, args['enabled'] as bool?));
          if (call.method == 'closeSurface') surface = null;
          return call.method == 'focus' ? true : null;
        default:
          throw MissingPluginException(call.method);
      }
    });
    player = AndroidMpv(
      createEngine: (options) async {
        expect(options['hwdec'], 'mediacodec,mediacodec-copy');
        expect(options['gpu-context'], 'android');
        return engine = await headlessAndroidEngine(lib, options, deviceBuffer: deviceBuffer);
      },
    );
  });

  tearDown(() async {
    try {
      if (surface case final id?) await player.close(id);
    } finally {
      _bridge.setMethodCallHandler(null);
      messenger.setMockMethodCallHandler(_bridge, null);
    }
  });

  Future<int> open() => player.open({
    'url': playlist?.toString() ?? movie,
    'positionMs': 0,
    'speed': 1.0,
    'hls': playlist != null,
  });

  Future<Map<String, dynamic>> waitFor(
    int id,
    String check,
    bool Function(Map<String, dynamic>) ready,
  ) async {
    final clock = Stopwatch()..start();
    while (true) {
      final state = player.state(id);
      if (state['error'] != '' || clock.elapsed >= const Duration(seconds: 6)) {
        fail('$check：$state；宿主调用 $hostCalls');
      }
      if (ready(state)) return state;
      await Future<void>.delayed(const Duration(milliseconds: 35));
    }
  }

  Future<void> hostEvent(String event, int id) async {
    final data = _bridge.codec.encodeMethodCall(MethodCall(event, {'textureId': id}));
    final response = await messenger.handlePlatformMessage(_bridge.name, data, null);
    _bridge.codec.decodeEnvelope(response!);
  }

  test('真实 libmpv 播放、暂停、切音轨和字幕、拖动，播完能重播', () async {
    final id = await open();
    final started = await waitFor(
      id,
      '样片开始播放',
      (state) => state['playing'] == true && (state['positionMs'] as int) > 200,
    );
    expect(started['durationMs'], closeTo(6000, 120));
    expect(started['aspect'], closeTo(16 / 9, .01));
    expect(hostCalls, containsAllInOrder([('focus', id, true), ('awake', id, true)]));

    await player.control(id, 'pause', {});
    final paused = await waitFor(id, '暂停', (state) => state['playing'] == false);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(player.state(id)['positionMs'], closeTo(paused['positionMs'] as int, 140));
    expect(hostCalls, containsAllInOrder([('awake', id, false), ('focus', id, false)]));

    final audio = (paused['audioTracks'] as List).cast<Map>().singleWhere(
      (track) => (track['label'] as String).endsWith(' · Second'),
    );
    final text = (paused['textTracks'] as List).cast<Map>().single;
    expect(audio['selected'], isFalse);
    expect(text['selected'], isFalse);
    await player.control(id, 'audio', {'id': audio['id'] as String});
    await waitFor(
      id,
      '更换音轨',
      (state) => (state['audioTracks'] as List).any(
        (track) => track['id'] == audio['id'] && track['selected'] == true,
      ),
    );
    await player.control(id, 'subtitle', {'id': text['id'] as String});
    await player.control(id, 'seek', {'positionMs': 1650});
    final sought = await waitFor(
      id,
      '定位后解出内嵌字幕',
      (state) =>
          ((state['positionMs'] as int) - 1650).abs() < 120 &&
          state['buffering'] == false &&
          state['subtitle'] == 'Synthetic caption',
    );
    expect((sought['textTracks'] as List).single['selected'], isTrue);
    expect(sought['playing'], isFalse);
    await player.control(id, 'subtitle', {'id': ''});
    await waitFor(
      id,
      '关闭字幕',
      (state) => (state['textTracks'] as List).single['selected'] == false && state['subtitle'] == '',
    );

    await player.control(id, 'seek', {'positionMs': 5450});
    await waitFor(id, '拖到片尾前', (state) => ((state['positionMs'] as int) - 5450).abs() < 120);
    await player.control(id, 'play', {});
    final end = await waitFor(id, '播放到片尾', (state) => state['ended'] == true);
    expect(end['playing'], isFalse);
    await player.control(id, 'play', {});
    await waitFor(
      id,
      '重播从开头推进',
      (state) =>
          state['ended'] == false &&
          state['playing'] == true &&
          (state['positionMs'] as int) > 120 &&
          (state['positionMs'] as int) < 1500,
    );
  }, skip: skip);

  test('切到 2× 时限制旧速音频引起的时钟回退，切回后恢复 1×', () async {
    final id = await open();
    await waitFor(id, '样片稳定播放', (s) => s['playing'] == true && s['positionMs'] > 400);

    // mpv subtracts speed × output delay from the written audio PTS. On a
    // 1× → 2× jump the old queue moves that clock back, making video wait.
    final before = await engine.call('get', 'audio-pts') as double;
    await player.control(id, 'speed', {'speed': 2.0, 'hold': true});
    final after = await engine.call('get', 'audio-pts') as double;
    expect(await engine.call('get', 'speed'), 2.0);
    expect(before - after, lessThan(3 / 24), reason: '24 fps 样片的音频时钟不应回退三帧');
    await player.control(id, 'speed', {'speed': 1.0, 'hold': true});
    expect(await engine.call('get', 'speed'), 1.0);
  }, skip: skip);

  test('长音频队列下长按保持时钟连续，快速松手和拖动清除补偿，暂停保留队列', () async {
    deviceBuffer = .15;
    final id = await open();
    await waitFor(id, '样片稳定播放', (s) => s['playing'] == true && s['positionMs'] > 400);

    Future<double> read(String key) async => await engine.call('get', key) as double;
    Future<double> clock() async => await read('audio-pts') + await read('audio-delay');
    Future<void> hold(double speed) => player.control(id, 'speed', {'speed': speed, 'hold': true});

    final before = await clock();
    final smoothing = await engine.call('get', 'autosync');
    await hold(2.0);
    expect(await engine.call('get', 'speed'), 2.0);
    expect(await clock(), closeTo(before, 2 / 24));
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await hold(1.0);
    expect(await engine.call('get', 'speed'), 1.0);
    expect(await read('audio-delay'), 0);
    expect(await engine.call('get', 'autosync'), smoothing);
    await Future<void>.delayed(const Duration(milliseconds: 550));
    expect(await read('avsync'), closeTo(0, 2 / 24));

    await hold(2.0);
    await player.control(id, 'pause', {});
    final paused = await read('audio-delay');
    expect(paused, greaterThan(.12));
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(await read('audio-delay'), paused);
    await player.control(id, 'play', {});
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(await read('audio-delay'), inExclusiveRange(0, paused));
    await player.control(id, 'seek', {'positionMs': 3000});
    expect(await read('audio-delay'), 0);
    expect(await engine.call('get', 'autosync'), smoothing);
  }, skip: skip);

  test('同一条回环 HLS 点播线路可先静音核验，再用播放器出帧', () async {
    final ts = await Process.run(ffmpeg, [
      '-nostdin',
      '-loglevel',
      'error',
      '-i',
      movie,
      '-map',
      '0:v:0',
      '-map',
      '0:a:0',
      '-c',
      'copy',
      '-f',
      'mpegts',
      'pipe:1',
    ], stdoutEncoding: null);
    expect(ts.exitCode, 0, reason: ts.stderr.toString());
    final segment = ts.stdout as List<int>;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final token = 'b' * 48;
    playlist = Uri.parse('http://127.0.0.1:${server.port}/$token/0.m3u8');
    server.listen((request) async {
      final response = request.response;
      if (request.uri.path == playlist!.path) {
        response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
        response.write('#EXTM3U\n#EXT-X-TARGETDURATION:7\n#EXTINF:6.0,\n1.ts\n#EXT-X-ENDLIST\n');
      } else if (request.uri.path == '/$token/1.ts') {
        response.headers.contentType = ContentType('video', 'mp2t');
        response.contentLength = segment.length;
        response.add(segment);
      } else {
        response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    final probe = AndroidMpvProbe(playlist!, hls: true, library: lib);
    expect(await probe.result, (width: 160, height: 90, duration: 6, codec: 'h264'));
    await probe.stopped;
    final id = await open();
    final state = await waitFor(id, 'HLS 播放', (s) => s['playing'] == true && s['positionMs'] > 100);
    expect(state['durationMs'], closeTo(6000, 100));
  }, skip: skip);

  test('焦点短暂丢失可恢复播放，旧会话事件不影响新会话', () async {
    final first = await open();
    await waitFor(first, '首个会话开始', (state) => state['playing'] == true);
    await hostEvent('focusLost', first);
    await waitFor(first, '焦点丢失暂停', (state) => state['playing'] == false);
    await hostEvent('focusGained', first);
    await waitFor(first, '焦点恢复续播', (state) => state['playing'] == true);

    final second = await open();
    expect(second, isNot(first));
    expect(hostCalls, containsAllInOrder([('closeSurface', first, null), ('openSurface', second, null)]));
    await waitFor(second, '新会话开始', (state) => state['playing'] == true);
    final count = hostCalls.length;
    await player.close(first);
    await hostEvent('focusLost', first);
    await hostEvent('pause', first);
    expect(hostCalls, hasLength(count));
    expect(player.state(second)['playing'], isTrue);
    expect(surface, second);
    await hostEvent('pause', second);
    await waitFor(second, '普通切出暂停且保留视频表面', (state) => state['playing'] == false);
    expect(surface, second);
    await player.control(second, 'play', {});
    await waitFor(second, '原会话继续放映', (state) => state['playing'] == true);
  }, skip: skip);
}
