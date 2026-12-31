import 'package:flutter_test/flutter_test.dart';
import 'package:togata/transport.dart';
import 'package:togata/worker.dart';

void main() {
  const source = 'https://media.example.test/film.m3u8';
  const loopback = 'http://127.0.0.1:40123/session/playlist';

  for (final mode in ['system', 'direct', 'auto']) {
    test('HLS $mode 播放检查当前回环分片，跳转撤销旧故障', () {
      var failed = true;
      final relay = RustRelay.open(
        source,
        hls: true,
        mode: mode,
        command: (op, payload) {
          if (op == 'relayOpen') return {'url': loopback};
          expect(payload, {'url': loopback});
          if (op == 'relaySeek') {
            failed = false;
            return {};
          }
          expect(op, 'relayPlaybackIssue');
          return {'failed': failed};
        },
      );
      expect(RustRelay.playbackFailed(relay), isTrue);
      RustRelay.seek(relay);
      expect(RustRelay.playbackFailed(relay), isFalse);
    });
  }

  for (final (hls, vodOnly, mode) in [
    (true, false, 'auto'),
    (true, false, 'system'),
    (true, false, 'direct'),
    (true, true, 'auto'),
    (false, false, 'auto'),
  ]) {
    test('手机中继只为自动择优的 HLS 播放发送预取指令 ($hls, $vodOnly, $mode)', () {
      RustRelay.mediaMode = (_, _) => mode;
      addTearDown(() => RustRelay.mediaMode = null);
      final calls = <Message>[];
      final relay = RustRelay.open(
        source,
        hls: hls,
        vodOnly: vodOnly,
        command: (op, payload) {
          calls.add({'op': op, ...payload});
          return op == 'relayOpen' ? {'url': loopback} : {};
        },
      );

      RustRelay.mediaMode = (_, _) => 'direct';
      const enabled = [true, false, true, true];
      for (final value in enabled) {
        RustRelay.prefetch(relay, enabled: value);
      }
      relay.close();

      expect(calls, [
        {'op': 'relayOpen', 'url': source, 'hls': hls, 'vodOnly': vodOnly, 'mode': mode},
        if (hls && !vodOnly && mode == 'auto')
          for (final value in enabled) {'op': 'relayPrefetch', 'url': loopback, 'enabled': value},
        {'op': 'relayClose', 'url': loopback},
      ]);
    });
  }
}
