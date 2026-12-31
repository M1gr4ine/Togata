import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:togata/transport.dart';
import 'package:togata/ui/buffering_label.dart';
import 'package:togata/worker.dart';

void main() {
  for (final mode in ['system', 'direct', 'auto']) {
    test('手机 HLS $mode 复用故障查询，只有前台自动择优传可播秒数和倍速', () {
      const loopback = 'http://127.0.0.1:40404/test/index.m3u8';
      final calls = <Message>[];
      final relay = RustRelay.open(
        'https://player.example/video.m3u8',
        hls: true,
        mode: mode,
        command: (op, body) {
          if (op == 'relayOpen') return {'url': loopback};
          expect(op, 'relayPlaybackIssue');
          calls.add(body);
          return {'failed': true, 'policyBlocked': true};
        },
      );
      final state = {'positionMs': 5100, 'bufferedMs': 12300, 'playing': true};
      expect(RustRelay.playbackFailed(relay, state: state, active: true, speed: 2), isTrue);
      expect(RustRelay.playbackFailed(relay, state: state), isTrue);
      expect(RustRelay.policyBlocked(relay), isTrue);
      expect(calls, [
        {
          'url': loopback,
          if (mode == 'auto') ...{'seconds': 7.2, 'speed': 2},
        },
        {
          'url': loopback,
          if (mode == 'auto') ...{'seconds': 0, 'speed': 0},
        },
        {'url': loopback},
      ]);
    });
  }

  testWidgets('卡顿提示只报已有的可播时间，整数边界抖动不高估缓冲', (tester) async {
    Future<void> sample(double seconds) => tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: BufferingLabel(seconds: seconds, style: const TextStyle()),
      ),
    );
    await sample(0);
    expect(find.text('正在缓冲'), findsOneWidget);
    await sample(2.6);
    expect(find.text('正在缓冲 · 可播 2 秒'), findsOneWidget);
    await sample(1.9);
    await sample(2.1);
    expect(find.text('正在缓冲 · 可播 1 秒'), findsOneWidget);
    await sample(.9);
    expect(find.text('正在缓冲'), findsOneWidget);
  });
}
