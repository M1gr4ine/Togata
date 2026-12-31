import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/mobile/android_mpv.dart';
import 'package:togata/player/engine.dart';
import 'package:togata/worker.dart';

import 'support/android_mpv.dart';

class _LocalTransfer extends Fake implements MediaTransport {
  final calls = <String>[];

  @override
  Future<Message> call(String op, [Message body = const {}]) async {
    calls.add(op);
    return op == 'btSeekArm' ? {'ticket': 19} : {};
  }
}

// Synthetic Blu-ray subtitles. A white rectangle on an otherwise black
// frame lets us verify that mpv really composites the bitmap, not just that
// it accepted a track id. The second display set clears it after 4 seconds.
List<int> _bitmap() {
  List<int> word(int n) => [(n >> 8) & 255, n & 255];
  List<int> segment(int pts, int type, List<int> payload) => [
    0x50,
    0x47,
    ...word(pts >> 16),
    ...word(pts),
    0,
    0,
    0,
    0,
    type,
    ...word(payload.length),
    ...payload,
  ];
  final pixels = [
    for (var row = 0; row < 12; row++) ...[0, 0xa0, 1, 0, 0],
  ];
  return [
    ...segment(0, 0x16, [0, 160, 0, 90, 0x20, 0, 0, 0x80, 0, 0, 1, 0, 0, 0, 0, 0, 64, 0, 62]),
    ...segment(0, 0x17, [1, 0, 0, 64, 0, 62, 0, 32, 0, 12]),
    ...segment(0, 0x14, [0, 0, 0, 16, 128, 128, 0, 1, 235, 128, 128, 255]),
    ...segment(0, 0x15, [0, 0, 0, 0xc0, 0, 0, pixels.length + 4, 0, 32, 0, 12, ...pixels]),
    ...segment(0, 0x80, []),
    ...segment(360000, 0x16, [0, 160, 0, 90, 0x20, 0, 1, 0, 0, 0, 0]),
    ...segment(360000, 0x80, []),
  ];
}

Future<int> _whitePixels(File file) async {
  final bytes = await file.readAsBytes();
  expect(bytes.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
  final codec = await ui.instantiateImageCodec(bytes);
  final image = (await codec.getNextFrame()).image;
  try {
    final rgba = (await image.toByteData())!;
    var count = 0;
    for (var i = 0; i < rgba.lengthInBytes; i += 4) {
      if (rgba.getUint8(i) > 200) count++;
    }
    return count;
  } finally {
    image.dispose();
    codec.dispose();
  }
}

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const host = MethodChannel('app.togata/player');
  final dll = Platform.environment['TOGATA_TEST_MPV_DLL'] ?? p.absolute('native/win-x64/libmpv-2.dll');
  final ffmpeg = Platform.environment['TOGATA_TEST_FFMPEG'] ?? p.absolute('.tools/engine/ffmpeg/ffmpeg.exe');
  final available = File(dll).existsSync() && File(ffmpeg).existsSync();

  test('文字、位图和非字幕轨的类型互斥', () {
    for (final codec in ['hdmv_pgs_subtitle', 'dvd_subtitle', 'dvb_subtitle', 'xsub', 'PGSSUB']) {
      final track = MediaTrack({'type': 'sub', 'id': 42, 'codec': codec});
      expect(track.image, isTrue);
      expect(track.text, isFalse);
    }
    final text = MediaTrack({'type': 'sub', 'id': 9, 'codec': 'ass'});
    expect(text.image, isFalse);
    expect(text.text, isTrue);
    expect(MediaTrack({'type': 'audio', 'id': 1}).text, isFalse);
  });

  test('本地视频、回环直链和核验后的 HLS 保持协议隔离', () {
    final local = mobileMpvOptions(remote: false, hls: false, bt: false);
    final bt = mobileMpvOptions(remote: true, hls: false, bt: true);
    final hls = mobileMpvOptions(remote: true, hls: true, bt: false);
    expect(local['stream-lavf-o'], 'protocol_whitelist=%4%file');
    expect(bt['stream-lavf-o'], 'protocol_whitelist=%8%http,tcp');
    expect(bt['access-references'], 'no');
    expect(hls['stream-lavf-o'], 'protocol_whitelist=%15%http,tcp,crypto');
    expect(hls['demuxer-lavf-format'], 'hls');
  });

  // The policy is pure Swift. Run the production type on a Mac without
  // starting an iOS Simulator, a Flutter texture, a network or a real clock.
  test(
    'iOS 的 BT 停顿、低速恢复、稳定播放及拖动目标',
    () async {
      const source = 'ios/Runner/MobilePlayer.swift';
      final swift = await File(source).readAsString();
      final start = swift.indexOf('private struct IOSBTRecovery {');
      expect(start, greaterThanOrEqualTo(0));
      final policy = swift.substring(start, swift.indexOf('\n}', start) + 2);
      // On a fresh Mac, Swift may have to build the Foundation module cache.
      final check = await Process.run('xcrun', [
        'swift',
        '-e',
        '''
import Foundation
$policy
func checkRecovery() {
  var recovery = IOSBTRecovery(bytes: 1048576, position: 10)
  func tick(_ now: Double, _ position: Double, _ waiting: Bool, _ expected: Double) {
    recovery.observe(now: now, position: position, duration: 100, waiting: waiting)
    precondition(recovery.seconds == expected)
  }
  tick(0, 0, false, 0.5)
  tick(1, 10, false, 0.5)
  tick(1.5, 10.5, false, 12)
  tick(2, 11, true, 12)
  tick(21, 11, true, 12)
  tick(22, 11, true, 6)
  tick(23, 11, false, 18)
  tick(24, 12, true, 18)
  tick(25, 12, false, 24)
  tick(115, 99, false, 12)
  recovery.seek(1)
  recovery.bytes = 512 * 1048576
  tick(116, 99, true, 0.5)
  tick(117, 1, false, 0.5)
  tick(118, 2, false, 8)
}
checkRecovery()
''',
      ]);
      expect(check.exitCode, 0, reason: check.stderr.toString());
    },
    skip: Platform.isMacOS ? false : '需要 Mac 上的 Swift 工具链',
    timeout: const Timeout(Duration(minutes: 3)),
  );

  group('离线 libmpv 与 Android 播放通道', skip: available ? false : '需要本机 libmpv 和 FFmpeg', () {
    late Directory work;
    late String movie, audio, shots;
    late AndroidMpv player;
    late Engine engine;
    int? active;
    var serial = 0;
    final focus = <bool>[];

    setUpAll(() async {
      final root = await Directory(p.absolute('_work/ultra-nativeplay')).create(recursive: true);
      work = await root.createTemp('sample-');
      final folder = await work.resolveSymbolicLinks();
      movie = p.join(folder, 'sample.mkv');
      audio = p.join(folder, 'audio.mka');
      shots = p.join(folder, 'profile', 'screenshots');
      final text = File(p.join(folder, 'caption.srt'));
      final bitmap = File(p.join(folder, 'bitmap.sup'));
      await text.writeAsString(
        '1\n00:00:01,000 --> 00:00:03,500\nSynthetic text\n\n'
        '2\n00:00:04,250 --> 00:00:05,250\nUpcoming text\n',
      );
      await bitmap.writeAsBytes(_bitmap());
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
        text.path,
        '-f',
        'sup',
        '-i',
        bitmap.path,
        '-map',
        '0:v',
        '-map',
        '1:a',
        '-map',
        '2:s',
        '-map',
        '3:s',
        '-t',
        '6',
        '-c:v',
        'libx264',
        '-threads:v',
        '1',
        '-g',
        '24',
        '-c:a',
        'pcm_s16le',
        '-c:s',
        'copy',
        movie,
        '-map',
        '1:a',
        '-t',
        '3',
        '-c:a',
        'pcm_s16le',
        audio,
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    });

    tearDownAll(() async {
      final root = await Directory(p.absolute('_work/ultra-nativeplay')).resolveSymbolicLinks();
      expect(p.dirname(await work.resolveSymbolicLinks()), root);
      await work.delete(recursive: true);
    });

    setUp(() {
      focus.clear();
      messenger.setMockMethodCallHandler(host, (call) async {
        final args = call.arguments as Map;
        if (call.method == 'openSurface') {
          active = ++serial;
          return {
            'textureId': active,
            'url': args['url'],
            'foreground': true,
            'filesDir': p.dirname(movie),
            'wid': 0,
            'width': 800,
            'height': 450,
          };
        }
        expect(args['textureId'], active);
        if (call.method == 'closeSurface') active = null;
        if (call.method == 'focus') {
          focus.add(args['enabled'] as bool);
          return true;
        }
        return null;
      });
      player = AndroidMpv(
        createEngine: (options) async => engine = await headlessAndroidEngine(dll, options),
      );
    });

    tearDown(() async {
      if (active case final id?) await player.close(id);
      host.setMethodCallHandler(null);
      messenger.setMockMethodCallHandler(host, null);
    });

    Future<int> open(String path) =>
        player.open({'url': path, 'hls': false, 'positionMs': 1500, 'paused': true, 'speed': 1.0});

    Future<Map<String, dynamic>> until(int id, bool Function(Map<String, dynamic>) ready) async {
      final clock = Stopwatch()..start();
      while (true) {
        final state = player.state(id);
        if (state['error'] != '' || clock.elapsed > const Duration(seconds: 5)) fail('状态异常或超时 $state');
        if (ready(state)) return state;
        await Future<void>.delayed(const Duration(milliseconds: 35));
      }
    }

    test('暂停起播仍能确认真实视频帧，纯音频和旧会话不能留影', () async {
      final first = await open(movie);
      final state = await until(first, (s) => s['frameReady'] == true);
      expect(state['playing'], isFalse);
      expect(state['width'], 160);
      expect(state['height'], 90);
      expect(state.containsKey('codec'), isFalse);
      final diagnostics = player.state(first, diagnostics: true);
      expect(diagnostics['codec'], 'h264');
      expect(diagnostics['decoder'], anyOf('', 'no'));
      expect(diagnostics['fps'], closeTo(24, .01));
      expect(diagnostics['audio'], 'pcm_s16le');
      expect(focus, isEmpty);
      await player.control(first, 'play', {});
      await until(first, (s) => s['playing'] == true && s['positionMs'] > 1650);
      expect(focus, [true]);
      final second = await open(audio);
      final sound = await until(second, (s) => s['buffering'] == false);
      expect(sound['frameReady'], isFalse);
      expect(sound['width'], 0);
      final path = p.join(shots, 'Togata-20260102-030405-100.png');
      for (final id in [first, second]) {
        await expectLater(player.control(id, 'capture', {'path': path}), throwsA(isA<PlatformException>()));
      }
      expect(File(path).existsSync(), isFalse);
    });

    test('BT 恢复目标受 64 MiB 预算限制，缓存内拖动重置目标且不打断传输', () async {
      final transport = _LocalTransfer();
      final id = await player.open(
        {'url': movie, 'bt': true, 'hls': false, 'positionMs': 0, 'speed': 1.0},
        transport: transport,
        stream: 'synthetic',
        torrentBytes: 32 * 1048576,
      );
      // floor(0.7 * 64 MiB * 6 s / 32 MiB)
      final playing = await until(id, (s) => s['frameReady'] == true && s['recovery'] == 8);
      expect(playing['playing'], isTrue);
      expect(await engine.call('get', 'cache-pause-wait'), 8);
      await player.control(id, 'pause', {});
      await until(id, (s) => s['playing'] == false && s['bufferedMs'] >= 3000);
      await player.control(id, 'seek', {'positionMs': 3000});
      await until(id, (s) => s['buffering'] == false && (s['positionMs'] - 3000).abs() < 50 && s['recovery'] == .5);
      expect(await engine.call('get', 'cache-pause-wait'), .5);
      expect(transport.calls, ['btSeekArm']);
      await player.control(id, 'play', {});
      await until(id, (s) => s['recovery'] == 8);
    });

    test('字幕时间、位图合成、切轨及关闭时清空文字', () async {
      final id = await open(movie);
      final state = await until(id, (s) => s['frameReady'] == true);
      final tracks = (state['textTracks'] as List).cast<Map>();
      final text = tracks.singleWhere((t) => t['image'] == false);
      final image = tracks.singleWhere((t) => t['image'] == true);
      await player.control(id, 'subtitle', {'id': image['id'] as String});
      // The bitmap display set precedes the keyframe at 1 s.
      await player.control(id, 'seek', {'positionMs': 1750});
      final selected = await until(id, (s) => s['buffering'] == false && (s['positionMs'] - 1750).abs() < 50);
      expect(selected['subtitle'], '');
      expect(selected['subtitleStartMs'], 0);
      expect(selected['subtitleEndMs'], 0);
      expect(await player.subtitleCues(id, 1750, true), isEmpty);
      expect(await engine.call('get', 'sub-visibility'), isTrue);
      expect(await engine.call('get', 'hr-seek-demuxer-offset'), 1);
      final bitmap = File(p.join(shots, 'Togata-20260102-030405-201.png'));
      await player.control(id, 'capture', {'path': bitmap.path});
      expect(await _whitePixels(bitmap), greaterThan(250));

      await player.control(id, 'subtitle', {'id': text['id'] as String});
      await player.control(id, 'seek', {'positionMs': 1950});
      final cue = await until(id, (s) => s['subtitle'] == 'Synthetic text' && (s['positionMs'] - 1950).abs() < 50);
      expect(cue['subtitleStartMs'], 1000);
      expect(cue['subtitleEndMs'], 3500);
      const current = {'start': 1.0, 'end': 3.5, 'text': 'Synthetic text'};
      const upcoming = {'start': 4.25, 'end': 5.25, 'text': 'Upcoming text'};
      expect(await player.subtitleCues(id, 1950, false), anyElement(current));
      expect(await player.subtitleCues(id, 6000, false), isEmpty);
      expect(await player.subtitleCues(id, 6000, true), anyElement(current));
      expect(player.state(id)['positionMs'], closeTo(1950, 50));
      expect(await engine.call('get', 'sub-visibility'), isFalse);
      expect(await engine.call('get', 'hr-seek-demuxer-offset'), 0);
      await player.control(id, 'seek', {'positionMs': 4750});
      await until(id, (s) => s['subtitle'] == 'Upcoming text' && (s['positionMs'] - 4750).abs() < 50);
      expect(await player.subtitleCues(id, 2000, false), anyElement(upcoming));
      expect(player.state(id)['positionMs'], closeTo(4750, 50));
      await player.control(id, 'subtitleDelay', {'seconds': 2.0});
      await player.control(id, 'seek', {'positionMs': 2100});
      await until(id, (s) => s['subtitle'] == '' && s['subtitleEndMs'] == 0);
      await player.control(id, 'seek', {'positionMs': 3250});
      final delayed = await until(id, (s) => s['subtitle'] == 'Synthetic text');
      expect(delayed['subtitleStartMs'], 1000);
      expect(delayed['subtitleEndMs'], 3500);
      await player.control(id, 'subtitle', {'id': ''});
      await until(id, (s) => s['subtitle'] == '' && s['subtitleStartMs'] == 0);
      expect(await player.subtitleCues(id, 3250, true), isEmpty);
      expect(await engine.call('get', 'sub-visibility'), isFalse);
      await expectLater(
        player.control(id, 'subtitleDelay', {'seconds': double.nan}),
        throwsA(isA<PlatformException>()),
      );
      await player.control(id, 'subtitleDelay', {'seconds': -999.0});
      expect(await engine.call('get', 'sub-delay'), -600.0);
    });

    test('拒绝越界、覆盖、目录链接和非标准截图文件名', () async {
      final id = await open(movie);
      await until(id, (s) => s['frameReady'] == true);
      const name = 'Togata-20260102-030405-301.png';
      final path = p.join(shots, name);
      Future<void> reject(String value) async {
        await expectLater(player.control(id, 'capture', {'path': value}), throwsA(isA<PlatformException>()));
      }

      for (final value in [
        name,
        p.join(work.path, name),
        p.join(shots, '..', name),
        p.join(shots, 'other.png'),
        p.join(shots, 'sub', name),
        path + '.jpg',
        path + '\x00',
        path + '\n',
      ]) {
        await reject(value);
      }
      await player.control(id, 'capture', {'path': path});
      expect(await _whitePixels(File(path)), 0);
      final bytes = await File(path).readAsBytes();
      await reject(path);
      expect(await File(path).readAsBytes(), bytes);

      final original = await Directory(shots).rename(shots + '-saved');
      final target = await Directory(p.join(work.path, 'shadow')).create();
      final link = Link(shots);
      if (Platform.isWindows) {
        // Junctions need no Windows developer-mode or symbolic-link privilege.
        final created = await Process.run('pwsh', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          'New-Item -ItemType Junction -Path profile/screenshots -Target (Resolve-Path shadow) -ErrorAction Stop',
        ], workingDirectory: work.path);
        expect(created.exitCode, 0, reason: created.stderr.toString());
      } else {
        await link.create(target.path);
      }
      try {
        await reject(path);
        expect(File(p.join(target.path, name)).existsSync(), isFalse);
      } finally {
        await link.delete();
        await original.rename(shots);
      }
    });
  });
}
