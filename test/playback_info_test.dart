import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/mobile/playback_session.dart';
import 'package:togata/player/engine.dart';
import 'package:togata/player/playback_diagnostics.dart';
import 'package:togata/transport.dart';
import 'package:togata/ui/playback_info.dart';
import 'package:togata/ui/theme.dart';

void main() {
  final online = MovieSource(url: 'https://fixture.invalid/stream.m3u8?token=secret', label: 'token=secret');
  final local = MovieSource(url: 'imports/private.mp4');

  test('字幕进度允许数字分隔符，不回显地址或文件路径', () {
    for (final value in ['正在通读分句 · 2 / 12', '正在翻译 · 已校对 0 / 8', '正在校对 · 3 / 12']) {
      expect(playbackCaptionStatus(value), value);
    }
    expect(playbackCaptionStatus('正在通读分句 · 2 / private/path'), isEmpty);
    expect(playbackCaptionStatus('字幕翻译失败：${online.url}'), '字幕翻译失败');
  });

  test('缺测、停止和加载状态不误报解码或网络故障', () {
    (String, String) advice(PlaybackSnapshot state, {MovieSource? source, double? seek, String error = ''}) =>
        PlaybackDiagnostics(
          source: source ?? online,
          state: state,
          ready: true,
          policy: NetworkPolicy.basic,
          error: error,
          seekTo: seek,
        ).advice(newDrops: 3);

    const stalled = PlaybackSnapshot(buffering: true, dropped: 9);
    expect(advice(stalled, source: local).$1, '正在读取本地文件');
    expect(advice(stalled).$1, '正在缓冲');
    expect(advice(stalled, seek: 18).$1, '正在定位');
    expect(advice(const PlaybackSnapshot(paused: true, buffer: 1)).$1, '已暂停');
    expect(advice(const PlaybackSnapshot()).$1, '播放中');
    expect(advice(stalled, error: hlsEarlyEnd).$1, '片源提前结束');
    expect(advice(stalled, error: '$hlsSegmentFailure secret').$1, 'HLS 分片加载失败');
    expect(advice(stalled, error: '没有可用的视频轨。').$1, '片源核验未通过');
    expect(advice(stalled, error: '无法输出视频画面，请重新打开或更换线路。').$1, '画面输出失败');
  });

  test('缺少节点读数不报零，真实的零值仍显示', () {
    final pending = mobileTransferDetails({'stage': 'metadata'}, 0, 1);
    expect(pending, contains('当前连接 未知'));
    expect(pending, contains('节点速率未知'));
    expect(pending, isNot(contains('0 个节点')));
    final measured = mobileTransferDetails(
      {
        'peers': 0,
        'rate': 0,
        'headerReady': true,
        'url': online.url,
        'webSeedCount': 1,
        'webSeedRoute': 'systemProxy',
      },
      0,
      1,
    );
    expect(measured, contains('当前连接 0'));
    expect(measured, contains('节点 0.00 MiB/s'));
    expect(measured, contains('镜像上次成功路径 · 系统代理'));
    expect(measured, isNot(contains('secret')));
  });

  testWidgets('窄屏大字体可读。实测与标称、配置与出口分别显示，未加载和错误不泄露地址', (tester) async {
    final changes = ValueNotifier(0);
    addTearDown(changes.dispose);
    final policy = NetworkPolicy(NetworkProtection.custom, {}, proxy: '127.0.0.1:9000');
    var data = PlaybackDiagnostics(
      source: null,
      state: const PlaybackSnapshot(),
      ready: false,
      policy: policy,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: SizedBox(
              width: 260,
              child: SingleChildScrollView(
                child: PlaybackInfo(changes: changes, read: () => data),
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text('等待片源'), findsOneWidget);
    expect(find.text('等待读数'), findsWidgets);
    expect(find.text('软件解码'), findsNothing);
    expect(find.text('0 帧'), findsNothing);

    Future<void> update(int drops, {String error = ''}) async {
      data = PlaybackDiagnostics(
        source: online,
        state: PlaybackSnapshot(
          width: 1280,
          height: 720,
          position: drops.toDouble(),
          speed: 2,
          buffer: 6,
          decoder: 'no',
          dropped: drops,
          codec: 'h264',
        ),
        subtitle: r'C:\private\secret.srt',
        declaredTier: 2160,
        ready: true,
        policy: policy,
        error: error,
      );
      changes.value++;
      await tester.pump(const Duration(milliseconds: 510));
      expect(tester.takeException(), isNull);
    }

    await update(25);
    expect(find.text('播放中'), findsOneWidget);
    expect(find.text('软件解码'), findsOneWidget);
    expect(find.text('1280 × 720 · 720p'), findsOneWidget);
    expect(find.text('4K'), findsOneWidget);
    expect(find.text('约可播 3.0 秒'), findsOneWidget);
    expect(find.text('固定本机 HTTP 代理'), findsOneWidget);
    expect(find.text('未测量'), findsOneWidget);
    await update(28);
    expect(find.text('播放中新增丢帧'), findsOneWidget);
    await update(30, error: online.url);
    expect(find.text('播放失败，原因未确定'), findsOneWidget);
    for (final value in ['127.0.0.1', 'fixture.invalid', 'secret', 'private']) {
      expect(find.textContaining(value), findsNothing);
    }
    changes.value++;
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  });
}
