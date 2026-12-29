import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/playback_session.dart';
import 'package:togata/profile.dart';
import 'package:togata/worker.dart';

import 'support/mobile_bt.dart';

void main() {
  test('历史只回退一次，短进度归零，重试、留影和同剪辑换线保留毫秒', () {
    MobilePlaybackStart start(int position, {bool saved = false, int next = 601}) =>
        MobilePlaybackStart(positionMs: position, previousMs: 600100, nextSeconds: next, saved: saved);
    final history = start(22541, saved: true);
    expect(history.openMs, 17541);
    expect(start(history.targetMs).openMs, 17541);
    expect(start(22541).openMs, 22541);
    expect(start(3999, saved: true).openMs, 0);
    expect(start(22541, next: 607).openMs, 0);
    expect(start(601000).openMs, 0);
    final pending = start(22541, saved: true, next: 0);
    expect(pending.deferred, isTrue);
    expect(pending.openMs, 0);
    expect(pending.targetMs, 17541);
    expect(pending.matches(600600), isTrue);
    expect(pending.matches(900000), isFalse);
    expect(pending.matches(0), isFalse);
  });

  test('换线只恢复名称、类型唯一的字幕，跨平台忽略轨道编号', () {
    final track = MobileSubtitleTrack({'id': '1', 'label': '#1 · 简体中文'});
    const match = {'id': '3', 'label': '简体中文 #7', 'image': false};
    expect(track.match([match])?.id, '3');
    expect(
      track.match([
        match,
        {...match, 'id': '4'},
      ]),
      isNull,
    );
    expect(
      track.match([
        {...match, 'image': true},
      ]),
      isNull,
    );
    expect(
      track.match([
        {'id': '1', 'label': 'English'},
      ]),
      isNull,
    );
    final anonymous = MobileSubtitleTrack({'id': '1', 'label': '字幕 #1'});
    expect(
      anonymous.match([
        {'id': '1', 'label': '字幕 #2'},
      ]),
      isNull,
    );
  });

  final bt = MovieSource(provider: 'BT', durationSeconds: 600, width: 1920, height: 1080, measured: true);
  const state = <String, dynamic>{
    'frameReady': true,
    'playing': true,
    'width': 1920,
    'height': 1080,
    'durationMs': 600000,
    'audioTracks': [
      {'id': '1'},
    ],
  };
  const stats = <String, dynamic>{
    'headerReady': true,
    'verifiedPieces': 5,
    'stage': 'decode',
    'peers': 1,
    'connecting': 3,
    'tcpConnections': 7,
    'handshakes': 4,
    'handshakeTimeout': 2,
    'bytes': 104857600,
    'pieceBytes': 2097152,
    'waitSeconds': 3.25,
  };

  test('BT 需要真实视频帧、实测音视频及通过核验的片头和分片', () {
    expect(mobileBtVerified(bt, state, stats), isTrue);
    for (final bad in [
      {'frameReady': false},
      {'height': 0},
      {'width': 0},
      {'audioTracks': []},
      {'width': 1280, 'height': 720},
      {'durationMs': 640000},
      {'durationMs': 0},
      {'ended': true},
      {'buffering': true},
      {'error': '中断'},
    ]) {
      expect(mobileBtVerified(bt, {...state, ...bad}, stats), isFalse);
    }
    for (final bad in [
      {'stage': 'metadata'},
      {'headerReady': false},
      {'verifiedPieces': 0},
      {'failure': '中断'},
      {'probeLimit': true},
    ]) {
      expect(mobileBtVerified(bt, state, {...stats, ...bad}), isFalse);
    }
    expect(mobileBtVerified(bt, state, const {}), isFalse);
  });

  test('BT 正常关闭先提交 btKeep，失败仍释放，不缓存失败提示', () async {
    final recent = MobileRecentBt();
    final trace = <String>[];
    MockMobileBt worker({bool fail = false}) => MockMobileBt((op, args) {
      expect(args, {'stream': 'active'});
      trace.add(op);
      if (fail) throw const WorkerProblem('已失效');
      return {};
    }, onDispose: () => trace.add('closed'));
    await recent.close(worker(), stream: 'active');
    await recent.close(worker(), fingerprint: 'no-stream');
    expect(trace, ['closed', 'closed']);
    expect(recent.canSkipManifest('no-stream', webSeed: false), isFalse);
    trace.clear();
    await recent.close(worker(fail: true), stream: 'active', fingerprint: 'failed');
    await recent.close(worker(), stream: 'active', fingerprint: 'remembered');
    expect(trace, ['btKeep', 'closed', 'btKeep', 'closed']);
    expect(recent.canSkipManifest('failed', webSeed: false), isFalse);
    expect(recent.canSkipManifest('remembered', webSeed: false), isTrue);
    expect(recent.canSkipManifest('remembered', webSeed: true), isFalse);
  });

  test('单节点慢速起播显示实测速率、分片大小和补充的候选数，断开时不继续显示正在接收', () {
    final slow = {
      'stage': 'video',
      'peers': 1,
      'startupPeers': 7,
      'payload': 950000,
      'verifiedPieces': 0,
      'rate': 12288,
      'pieceBytes': 2 << 20,
    };
    final text = mobileTransferDetails(slow, 0, 1);
    expect(text, contains('起播时补充了 7 个候选节点'));
    expect(text, contains('分片大小 2.00 MiB'));
    expect(text, contains('等待完整片头 · 1 个节点 · 12 KiB/s'));
    expect(mobileTransferDetails({...slow, 'peers': 0}, 0, 1), contains('等待节点重新连接'));
  });

  test('协议信息区分握手、等待、速率需求且不显示原始端点', () {
    final text = mobileTransferDetails({
      ...stats,
      'metadataStats': {'handshakes': 3},
      'url': 'private-value',
    }, 100000, 1.5);
    expect(text, contains('清单连接   ·   有效握手 3'));
    expect(text, contains('等待分片 2.00 MiB   ·   3.3 秒'));
    for (final field in ['有效握手 4', '握手超时 2', '1.50 MiB/s', '已校验 5 片']) {
      expect(text, contains(field));
    }
    expect(text, isNot(contains('private-value')));
    final negotiating = mobileTransferDetails({
      ...stats,
      'metadataStats': {'negotiationAttempts': 4},
    }, 100000, 1.5);
    expect(negotiating, contains('清单连接   ·   协商尝试 4'));
  });

  test('留影只写应用截图目录，不覆盖、不接受截断文件，遵守记录开关', () async {
    final root = await Directory(p.absolute('_work', 'ultra-mobplay')).create(recursive: true);
    final temp = await root.createTemp('frames-');
    addTearDown(() => temp.delete(recursive: true));
    final paths = Paths(temp.path, temp.path);
    final film = Film(id: 'synthetic', title: '合成测试');
    final frame = Frame.capture(film, 53.123, 120);
    final bytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
    );
    await captureMobileFrame(paths, frame, (path) async {
      expect(p.dirname(path), p.join(temp.path, 'screenshots'));
      expect(p.basename(path), frame.name);
      await File(path).writeAsBytes(bytes);
    });
    expect(await frame.file(paths).readAsBytes(), bytes);
    await expectLater(
      captureMobileFrame(paths, frame, (_) async => fail('不应覆盖')),
      throwsA(isA<FileSystemException>()),
    );
    final invalid = Frame(
      'Togata-20010101-000000-000.png',
      film.id,
      film.identity,
      film.title,
      0,
      55,
      120,
      DateTime(2001),
    );
    await expectLater(
      captureMobileFrame(paths, invalid, (path) async {
        await File(path).writeAsBytes(bytes.sublist(0, bytes.length - 1));
      }),
      throwsFormatException,
    );
    final profile = Profile(paths)..remember = false;
    profile.mark(frame);
    expect(profile.frames, isEmpty);
    profile.remember = true;
    profile.mark(frame);
    expect(profile.frames.single.position, 53.123);
  });
}
