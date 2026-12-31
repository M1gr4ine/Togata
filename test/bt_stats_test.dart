import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/player/bt_stats.dart';
import 'package:togata/player/engine.dart';
import 'package:togata/player/screening.dart';
import 'package:togata/player/ticket.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/ui/player.dart' show BtScheduleHintLine, PlayerView, PlayerViewState;
import 'package:togata/ui/theme.dart';
import 'package:togata/worker.dart';

import 'support/mobile_bt.dart';

class _FakeEngine implements Engine {
  final _events = StreamController<PlaybackEvent>.broadcast();

  @override
  Stream<PlaybackEvent> get events => _events.stream;

  @override
  Future<void> load(
    String url, {
    required int generation,
    double start = 0,
    bool pause = false,
    bool hls = false,
    double volume = 100,
    bool muted = false,
    double speed = 1,
    MediaTransport? transport,
    String? stream,
    int torrentBytes = 0,
    int budgetMiB = 64,
  }) async {
    scheduleMicrotask(() {
      _events.add(
        PlaybackEvent(
          generation,
          'started',
          const PlaybackSnapshot(
            width: 1920,
            height: 1080,
            duration: 5400,
            codec: 'h264',
            audio: 'aac',
            decoder: 'd3d11va',
          ),
        ),
      );
    });
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> set(String property, Object value) async {}

  @override
  Future<Object?> call(String name, [Object? argument]) async => null;

  @override
  Future<void> command(List<String> args) async {}

  @override
  Future<void> seek(double seconds, {Future<void>? prepare}) async {
    await prepare;
  }

  @override
  Future<void> dispose() async {
    await _events.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDesktop implements Desktop {
  @override
  bool mini = false;

  @override
  void miniPlayer(bool enabled) => mini = enabled;

  @override
  Uint8List protect(Uint8List bytes, {required bool decrypt}) => Uint8List.fromList(bytes);

  @override
  int get video => 0;

  @override
  int get budget => 256;

  @override
  bool get full => false;

  @override
  bool get maximized => false;

  @override
  Rect? get monitorFrame => null;

  @override
  void keepAwake(bool on) {}

  @override
  void showVideo(Rect pixels, {int top = 0, int bottom = 0, int right = 0}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockDesktopBt implements MediaTransport {
  _MockDesktopBt(this.onBegin, {this.onCall});

  final Future<Message> Function(int id, String op, Message body, void Function(Message) emit) onBegin;
  final FutureOr<Message> Function(String op, Message body)? onCall;
  final _events = StreamController<Message>.broadcast();
  int _nextId = 0;
  bool disposed = false;

  @override
  Stream<Message> get events => _events.stream;

  @override
  bool get active => !disposed;

  @override
  WorkerCall begin(String op, [Message body = const {}]) {
    final id = ++_nextId;
    final future = onBegin(id, op, body, (state) {
      _events.add({...state, 'event': 'btProgress', 'request': id});
    });
    return WorkerCall(id, future, () async {});
  }

  @override
  Future<Message> call(String op, [Message body = const {}]) async {
    if (onCall != null) return await onCall!(op, body);
    return begin(op, body).result;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await _events.close();
  }
}

class _WindowDesk extends FilmDesk {
  _WindowDesk(Paths paths) : super(paths, Profile(paths), media: _MockDesktopBt((_, _, _, _) async => {}));

  @override
  RustRelay openFileRelay(MovieSource source) => RustRelay.open(
    source.url,
    hls: false,
    command: (op, body) => switch (op) {
      'relayOpen' => {'url': 'http://127.0.0.1:41234/${'a' * 48}/0.mp4'},
      'relayClose' => {},
      _ => throw StateError(op),
    },
  );
}

class _MobileBtTestLibrary extends ChangeNotifier implements MobileLibrary {
  _MobileBtTestLibrary(this.real, this.factory);
  final MobileLibrary real;
  final MediaTransport Function() factory;

  @override
  late final downloads = real.downloads;
  @override
  Paths get paths => real.paths;
  @override
  Profile get profile => real.profile;
  @override
  MethodChannel get channel => real.channel;
  @override
  String get btCache => real.btCache;
  @override
  MediaTransport createBtTransfer() => factory();
  @override
  String? internalUrl(Film film, MovieSource route) => real.internalUrl(film, route);
  @override
  Future<void> remember(
    Film film,
    int positionMs,
    int durationMs, {
    bool finished = false,
    HistorySource? source,
  }) async {
    real.profile.record(film, positionMs / 1000, durationMs / 1000, finished: finished, source: source);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('共享 BT 统计契约与状态诊断', () {
    testWidgets('分片优先提示只显示实际调度，短等待、恢复和切网均不打扰', (tester) async {
      final state = <String, dynamic>{'stage': 'video', 'headerReady': false, 'peers': 5, 'priorityPeers': 2};
      expect(BtStats.desktopSummary(state, readableBytes), contains('优先读取片头 · 2 个节点'));
      expect(BtStats.scheduleHint({...state, 'priorityPeers': 1}), isNull);
      state.addAll({'stage': 'decode', 'headerReady': true, 'waitSeconds': 2.3});
      await tester.pumpWidget(
        MaterialApp(
          home: Center(child: SizedBox(width: 160, child: BtScheduleHintLine(state))),
        ),
      );
      const hint = '优先读取当前分片 · 2 个节点 · 已等 2 秒';
      expect(find.text(hint), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(BtStats.desktopSummary(state, readableBytes), contains(hint));
      for (final change in [
        {'failureCode': BtStats.networkChangedCode},
        {'failure': '异常'},
        {'recovery': 'waiting'},
        {'priorityPeers': null},
        {'priorityPeers': 3},
        {'waitSeconds': .3},
      ]) {
        expect(BtStats.scheduleHint({...state, ...change}), isNull);
      }
    });

    test('切网中止时，起播和传输详情都优先提示手动重连', () {
      final stopped = <String, dynamic>{
        'failureCode': 'bt-network-changed',
        'stage': 'metadata',
        'recovery': 'reconnecting',
      };
      for (final text in [
        BtStats.startup(stopped),
        BtStats.mobileStartup(stopped),
        BtStats.desktopSummary(stopped, (bytes) => '$bytes'),
      ]) {
        expect(text, contains('BT 传输已停止'));
        expect(text, contains('手动重连'));
      }
    });

    test('已开播后节点断开时显示恢复阶段，只接受已知状态和路由', () {
      final state = <String, dynamic>{
        'peers': 0,
        'discovered': 588,
        'verifiedPieces': 46,
        'headerReady': true,
        'recovery': 'searching',
        'webSeedCount': 1,
        'webSeedBytes': 100,
        'webSeedVerifiedBytes': 64,
        'webSeedRoute': 'tunnel',
      };
      final text = BtStats.desktopSummary(state, (n) => '${n}B');
      expect(text, contains('正在重新查找节点'));
      expect(text, contains('镜像已校验 64B'));
      expect(text, contains('VPN 隧道'));
      expect(BtStats.parse(state).incomingBytes, 100);
      state['webSeedRoute'] = state['recovery'] = 'private-url';
      expect(BtStats.desktopSummary(state, readableBytes), isNot(contains('private-url')));
    });

    test('uTP 握手与镜像流量独立显示，不推断 TCP 连接或已验片头', () {
      final state = <String, dynamic>{
        'stage': 'video',
        'tcpConnections': 0,
        'utpConnections': 2,
        'handshakeTimeout': 1,
        'headerReady': false,
      };
      expect(BtStats.parse(state).hasTcpConnection, isFalse);
      expect(BtStats.headerTimeout(state), contains('uTP'));
      expect(BtStats.headerTimeout(state), isNot(contains('TCP')));
      state.addAll({
        'payload': 4,
        'webSeedCount': 2,
        'webSeedBytes': 20,
        'webSeedRate': 5,
        'inbound': 'dual',
        'portMapping': 'mapped',
        'peers': 0,
      });
      final snapshot = BtStats.parse(state);
      expect(snapshot.incomingBytes, 24);
      expect(snapshot.isHeaderReady, isFalse);
      expect(snapshot.verifiedPieces, 0);
      final text = BtStats.desktopSummary(state, (bytes) => '${bytes}B');
      for (final part in ['uTP 2', '镜像 2 个', '镜像接收 20B', '5B/s', '入站 IPv4 和 IPv6', '端口映射 已映射']) {
        expect(text, contains(part));
      }
      expect(BtStats.startup(state), contains('镜像'));
      expect(BtStats.mobileStartup(state), contains('镜像'));
      expect(BtStats.headerTimeout(state), contains('镜像'));
      state['webSeedLastError'] = 'dnsBlocked';
      expect(BtStats.desktopSummary(state, readableBytes), contains('非公网地址'));
      state['webSeedLastError'] = 'private-url';
      expect(BtStats.desktopSummary(state, readableBytes), isNot(contains('private-url')));
    });

    test('清单和片头都显示 HTTPS 恢复进度，实际供片后不再显示旧失败', () {
      for (final stage in ['metadata', 'video']) {
        final event = <String, dynamic>{'stage': stage, 'discovered': 0};
        for (final status in [BtStats.startup, BtStats.mobileStartup]) {
          expect(status({...event, 'discovery': 'retryPending'}), contains('稍后自动重查'));
          expect(status({...event, 'discovery': 'retrying'}), contains('重新查找'));
          expect(status({...event, 'discovery': 'exhausted'}), contains('可切换版本'));
          expect(status({...event, 'discovery': 'exhausted', 'peers': 1}), isNot(contains('失败')));
        }
        expect(BtStats.headerTimeout({...event, 'discovery': 'exhausted'}), contains('补充查找也失败了'));
      }
    });

    test('零节点只显示已知的 HTTPS 查找失败类别，去重且不回显上游内容', () {
      final event = <String, dynamic>{'stage': 'video', 'discovered': 0, 'discovery': 'exhausted'};
      final failed = {
        ...event,
        'discoveryIssues': ['tls', 'dns', 'tls', 'private-url', 3, null],
      };
      for (final text in [
        BtStats.startup(failed),
        BtStats.mobileStartup(failed),
        BtStats.headerTimeout(failed),
        BtStats.desktopSummary(failed, readableBytes),
      ]) {
        expect(text, contains('TLS 握手失败、域名解析失败'));
        expect(text.split('TLS 握手失败'), hasLength(2));
        expect(text, isNot(contains('private-url')));
      }
      expect(BtStats.headerTimeout(failed), contains('未发现节点'));
      expect(BtStats.headerTimeout(failed), contains('切换版本'));
      expect(BtStats.mobileStartup(failed), contains('可切换版本'));
      expect(BtStats.headerTimeout({...failed, 'stage': 'metadata'}), contains('TLS 握手失败'));
      for (final invalid in ['private-url', ['private-url'], null]) {
        final unknown = {...event, 'discoveryIssues': invalid};
        expect(BtStats.mobileStartup(unknown), BtStats.mobileStartup(event));
        expect(BtStats.headerTimeout(unknown), BtStats.headerTimeout(event));
        expect(BtStats.desktopSummary(unknown, readableBytes), BtStats.desktopSummary(event, readableBytes));
      }
    });

    test('仅在两轮查找耗尽且没有任何连接或传输进展时提前提供重试', () {
      const event = <String, dynamic>{'stage': 'video', 'discovery': 'exhausted', 'discovered': 0};
      expect(BtStats.parse(event).canRetryDiscovery, isTrue);
      expect(BtStats.parse({'discovery': 'exhausted'}).canRetryDiscovery, isFalse);
      for (final progress in [
        {'discovery': 'retryPending'},
        {'discovery': 'retrying'},
        {'discovered': 1},
        {'connecting': 1},
        {'tcpConnections': 1},
        {'utpConnections': 1},
        {'webSeedCount': 1},
      ]) {
        expect(BtStats.parse({...event, ...progress}).canRetryDiscovery, isFalse, reason: '$progress');
      }
    });

    test('已收到数据或连接节点时优先显示真实进度', () {
      for (final progress in [
        {'peers': 1},
        {'payload': 30},
        {'webSeedBytes': 30},
        {'verifiedPieces': 1},
        {'headerReady': true},
        {'handshakes': 1},
      ]) {
        final state = <String, dynamic>{'stage': 'video', 'discovered': 0, ...progress};
        final failed = {...state, 'discovery': 'exhausted', 'discoveryIssues': ['tls']};
        expect(BtStats.parse(failed).canRetryDiscovery, isFalse, reason: '$progress');
        for (final status in [BtStats.startup, BtStats.mobileStartup, BtStats.headerTimeout]) {
          expect(status(failed), status(state));
        }
      }
    });

    test('清单阶段单独计数，不把仅清单握手或连接计作正片成功', () {
      final metadataOnly = <String, dynamic>{
        'stage': 'metadata',
        'discovered': 4,
        'connecting': 0,
        'peers': 0,
        'handshakes': 3,
        'observedTcp': true,
        'observedHandshake': true,
        'tcpConnections': 3,
        'negotiatedHandshakes': 2,
        'handshakeEof': 1,
        'payload': 0,
        'verifiedPieces': 0,
      };
      final parsed = BtStats.parse(metadataOnly);
      expect(parsed.inMetadataStage, isTrue);
      expect(parsed.validVideoHandshakes, 0);
      expect(parsed.hasValidHandshake, isFalse);
      expect(parsed.isHeaderReady, isFalse);
      expect(parsed.protocolLine, isEmpty);
      expect(BtStats.startup(metadataOnly), '等待种子清单');
      expect(BtStats.mobileStartup(metadataOnly), contains('节点'));
      expect(BtStats.mobileStartup({...metadataOnly, 'peers': 2}), '正在获取 BT 清单 · 已连接 2 个节点');
      expect(BtStats.headerTimeout(metadataOnly), contains('种子清单'));
      expect(BtStats.headerTimeout(metadataOnly), isNot(contains('完成 BT 握手')));
    });

    test('区分短连、零回包、部分握手、超时、拒绝、已校验非片头与真实片头，避免误归因 VPN 或节点策略', () {
      final base = <String, dynamic>{
        'stage': 'video',
        'discovered': 4,
        'connecting': 0,
        'peers': 0,
        'handshakes': 0,
        'received': 0,
        'payload': 0,
        'rate': 0,
        'verifiedPieces': 0,
        'headerReady': false,
      };

      // 1. 零回包 (handshakeEof)
      final eof = {...base, 'negotiationAttempts': 1, 'handshakeEof': 2};
      expect(BtStats.startup(eof), contains('无回包'));
      expect(BtStats.mobileStartup(eof), contains('零回包 2'));
      expect(
        BtStats.desktopSummary({...eof, 'tcpConnections': 2}, readableBytes),
        contains('TCP 2   ·   协商尝试 1   ·   零回包 2'),
      );
      final eofTimeout = BtStats.headerTimeout(eof);
      expect(eofTimeout, contains('零回包 2 次'));
      expect(eofTimeout, contains('1 次协议协商尝试'));
      expect(eofTimeout, contains('无法单凭此现象归因 VPN 或节点策略'));

      // 2. 部分握手 (handshakePartial)
      final partial = {...base, 'tcpConnections': 1, 'handshakePartial': 1};
      expect(BtStats.startup(partial), contains('未传完'));
      expect(BtStats.mobileStartup(partial), contains('部分握手 1'));
      expect(BtStats.desktopSummary(partial, readableBytes), contains('部分握手 1'));
      final partialTimeout = BtStats.headerTimeout(partial);
      expect(partialTimeout, contains('部分握手 1 次'));
      expect(partialTimeout, isNot(contains('检查 VPN')));

      // 3. 握手超时 (handshakeTimeout)
      final hsTimeout = {...base, 'tcpConnections': 3, 'handshakeTimeout': 3};
      expect(BtStats.startup(hsTimeout), contains('握手超时'));
      expect(BtStats.mobileStartup(hsTimeout), contains('握手超时 3'));
      expect(BtStats.desktopSummary(hsTimeout, readableBytes), contains('握手超时 3'));
      final hsTimeoutMsg = BtStats.headerTimeout(hsTimeout);
      expect(hsTimeoutMsg, contains('握手超时 3 次'));
      expect(hsTimeoutMsg, isNot(contains('检查 VPN')));

      // 4. 协议或身份拒绝 (handshakeRejected)
      final rejected = {...base, 'tcpConnections': 1, 'handshakeRejected': 1};
      expect(BtStats.startup(rejected), contains('校验未通过'));
      expect(BtStats.mobileStartup(rejected), contains('校验拒绝 1'));
      expect(BtStats.desktopSummary(rejected, readableBytes), contains('校验拒绝 1'));
      final rejectedMsg = BtStats.headerTimeout(rejected);
      expect(rejectedMsg, contains('校验拒绝 1 次'));
      expect(rejectedMsg, isNot(contains('检查 VPN')));

      // 混合握手失败同时保留各阶段计数
      final mixed = {
        ...base,
        'tcpConnections': 4,
        'handshakeEof': 2,
        'handshakePartial': 1,
        'handshakeTimeout': 1,
      };
      final mixedMsg = BtStats.headerTimeout(mixed);
      expect(mixedMsg, contains('零回包 2 次'));
      expect(mixedMsg, contains('部分握手 1 次'));
      expect(mixedMsg, contains('握手超时 1 次'));

      // 5. 短连（含 handshakeNoData 缺省、提供及协商握手后断开）
      final shortWithoutNoData = {...base, 'tcpConnections': 2, 'handshakes': 2};
      expect(BtStats.startup(shortWithoutNoData), contains('完成 BT 握手但已断开'));
      expect(BtStats.mobileStartup(shortWithoutNoData), contains('已完成 2 次 BT 握手但连接断开'));
      expect(BtStats.headerTimeout(shortWithoutNoData), contains('完成 2 次 BT 握手，连接已断开'));
      expect(BtStats.headerTimeout(shortWithoutNoData), contains('不能据此归因 VPN'));

      final shortWithNoDataAndEof = {
        ...base,
        'tcpConnections': 3,
        'handshakes': 1,
        'handshakeNoData': 1,
        'handshakeEof': 2,
      };
      final shortNoDataMsg = BtStats.headerTimeout(shortWithNoDataAndEof);
      expect(shortNoDataMsg, contains('短连 1 次'));
      expect(shortNoDataMsg, contains('零回包 2 次'));
      expect(
        BtStats.desktopSummary(shortWithNoDataAndEof, readableBytes),
        contains('有效握手 1   ·   短连无数据 1   ·   零回包 2'),
      );

      final shortNegotiated = {
        ...base,
        'tcpConnections': 2,
        'handshakes': 2,
        'negotiationAttempts': 2,
        'negotiatedHandshakes': 1,
      };
      expect(BtStats.headerTimeout(shortNegotiated), contains('完成协议协商及 BT 握手（累计 2 次）'));

      // 6. 已校验非片头 (verifiedPieces > 0 && headerReady == false)
      final verifiedNonHeader = {
        ...base,
        'peers': 1,
        'tcpConnections': 1,
        'handshakes': 1,
        'negotiationAttempts': 1,
        'negotiatedHandshakes': 1,
        'received': 262144,
        'payload': 262144,
        'verifiedPieces': 1,
        'headerReady': false,
      };
      expect(BtStats.parse(verifiedNonHeader).isHeaderReady, isFalse);
      expect(BtStats.parse(verifiedNonHeader).hasVerifiedNonHeader, isTrue);
      expect(BtStats.startup(verifiedNonHeader), '已校验分片，仍在等待正片片头');
      expect(BtStats.mobileStartup(verifiedNonHeader), '已校验 1 片非片头数据 · 1 个节点');
      expect(BtStats.desktopSummary(verifiedNonHeader, readableBytes), contains('有效握手 1（协商 1）   ·   片头未到'));
      final nonHeaderTimeout = BtStats.headerTimeout(verifiedNonHeader);
      expect(nonHeaderTimeout, contains('已有 1 片通过校验，尚未读到完整正片片头，仍缺少片头所需的分片'));
      expect(nonHeaderTimeout, contains('并非网络不通'));

      // 7. 真实片头 (headerReady == true，即使 stage 尚未切到 decode；以及 decode 下显式 false 的保护)
      final realHeader = {...verifiedNonHeader, 'headerReady': true};
      expect(BtStats.parse(realHeader).isHeaderReady, isTrue);
      expect(BtStats.parse(realHeader).hasVerifiedNonHeader, isFalse);
      expect(BtStats.startup(realHeader), '片头已到，等待出画');
      expect(BtStats.mobileStartup(realHeader), '已读到正片片头 · 正在准备画面');
      expect(BtStats.desktopSummary(realHeader, readableBytes), contains('片头已就绪'));

      final fakeDecode = {...verifiedNonHeader, 'stage': 'decode', 'headerReady': false};
      expect(BtStats.parse(fakeDecode).isHeaderReady, isFalse);
      expect(BtStats.startup(fakeDecode), '已校验分片，仍在等待正片片头');
    });
  });

  group('桌面端 Screening 状态刷新', () {
    late Directory sandbox;
    const option = BtOption(
      name: 'Fixture 1080p',
      provider: 'YTS',
      quality: '1080p',
      magnet: 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567',
    );
    setUp(() async {
      final root = Directory(p.absolute('.', '_work', 'bt-swarm-client'));
      await root.create(recursive: true);
      sandbox = await root.createTemp('desk-test-');
    });
    tearDown(() async {
      if (await sandbox.exists()) await sandbox.delete(recursive: true);
    });

    testWidgets('桌面播放信息显示实测解码与出口状态，小窗在最小尺寸能还原和返回片库', (tester) async {
      const normal = Size(1280, 760), compact = Size(480, 270), minimum = Size(320, 180);
      await tester.binding.setSurfaceSize(normal);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final paths = Paths(Directory.current.path, sandbox.path);
      final desk = _WindowDesk(paths);
      addTearDown(desk.shutdown);
      final desktop = _FakeDesktop();
      final ticket = Ticket(
        Film(id: 'mini-player', title: '小窗长片名测试' * 20, personal: true),
        route: MovieSource(url: 'https://fixture.invalid/mini-player.mp4'),
      );
      final leaveStarted = Completer<void>(), leaveFinished = Completer<void>();
      var showingPlayer = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: StatefulBuilder(
            builder: (_, setState) => showingPlayer
                ? PlayerView(
                    desk: desk,
                    desktop: desktop,
                    ticket: ticket,
                    createEngine: () async => _FakeEngine(),
                    leave: () async {
                      leaveStarted.complete();
                      await leaveFinished.future;
                      setState(() => showingPlayer = false);
                    },
                    exit: () async => fail('意外退出应用'),
                    open: () async {},
                    changeMovie: (_) async {},
                    download: (_) async => '',
                  )
                : const Scaffold(body: Text('片库')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final player = find.byType(PlayerView);
      final view = tester.state<PlayerViewState>(player);
      expect(view.session.ready, isTrue, reason: view.session.error);
      await tester.tap(find.byIcon(Icons.center_focus_weak_rounded));
      await tester.pumpAndSettle();
      expect(find.text('1920 × 1080 · 1080p'), findsOneWidget);
      expect(find.text('硬件解码 · d3d11va'), findsOneWidget);
      expect(find.text('实际出口'), findsOneWidget);
      expect(find.text('未测量'), findsOneWidget);
      expect(find.textContaining('fixture.invalid'), findsNothing);
      await tester.tap(find.byTooltip('关闭 · Esc'));
      await tester.pumpAndSettle();

      Future<void> resize(Size size) async {
        await tester.binding.setSurfaceSize(size);
        view.windowChanged();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      final entry = find.byTooltip('小窗播放');
      final restore = find.byTooltip('还原窗口');
      final library = find.byTooltip('返回片库');
      await tester.tap(entry);
      expect(desktop.mini, isTrue);
      for (final size in [compact, minimum]) {
        await resize(size);
        expect(entry, findsNothing);
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        for (final button in [find.byTooltip('暂停'), library, restore, find.byTooltip('关闭 Togata')]) {
          expect(button.hitTestable(), findsOneWidget);
          final bounds = tester.getRect(button);
          expect(bounds.left, greaterThanOrEqualTo(0));
          expect(bounds.bottom, lessThanOrEqualTo(size.height));
          expect(bounds.right, lessThanOrEqualTo(size.width));
        }
      }

      await tester.tap(restore);
      expect(desktop.mini, isFalse);
      await resize(normal);
      expect(restore, findsNothing);
      expect(entry.hitTestable(), findsOneWidget);

      await tester.tap(entry);
      await resize(minimum);
      await tester.tap(library);
      expect(leaveStarted.isCompleted, isTrue);
      await tester.runAsync(view.finish);
      leaveFinished.complete();
      await tester.pumpAndSettle();
      expect(player, findsNothing);
      expect(find.text('片库'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('桌面零节点可立即重试原版本，忽略旧请求，继续等待有进展后收起重试', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final paths = Paths(Directory.current.path, sandbox.path);
      final gate = Completer<Message>();
      final requests = <void Function(Message)>[];
      final bt = _MockDesktopBt((id, op, body, emit) {
        expect(op, 'btOpen');
        requests.add(emit);
        return gate.future;
      });
      final desk = FilmDesk(paths, Profile(paths), media: bt);
      addTearDown(desk.shutdown);
      final ticket = Ticket(Film(id: 'bt-retry', title: '回环样本', year: 2026), bt: option, position: 180);
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: PlayerView(
            desk: desk,
            desktop: _FakeDesktop(),
            ticket: ticket,
            createEngine: () async => _FakeEngine(),
            leave: () async {},
            exit: () async {},
            open: () async {},
            changeMovie: (_) async {},
            download: (_) async => '',
          ),
        ),
      );
      await tester.pump();
      final view = tester.state<PlayerViewState>(find.byType(PlayerView));
      const empty = <String, dynamic>{
        'stage': 'video',
        'discovery': 'exhausted',
        'discoveryIssues': ['route'],
        'discovered': 0,
        'peers': 0,
      };
      expect(requests, hasLength(1));
      requests.first(empty);
      await tester.pump();
      expect(find.text('暂未找到节点'), findsOneWidget);
      expect(find.textContaining('线路不可用'), findsOneWidget);
      expect(find.text('重试').hitTestable(), findsOneWidget);
      expect(find.text('切换线路').hitTestable(), findsOneWidget);
      expect(view.session.error, isEmpty);

      await tester.tap(find.text('重试'));
      await tester.pump();
      // Cancelling the broadcast subscription can complete outside fake time.
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(view.session.error, isEmpty);
      expect(requests, hasLength(2), reason: view.session.progress);
      expect(view.session.ticket, same(ticket));
      requests.first(empty);
      await tester.pump();
      expect(find.text('重试'), findsNothing);

      requests.last(empty);
      await tester.pump();
      expect(find.text('重试').hitTestable(), findsOneWidget);
      requests.last({...empty, 'discovered': 1, 'peers': 1});
      await tester.pump();
      expect(find.text('暂未找到节点'), findsNothing);
      expect(find.text('重试'), findsNothing);
      expect(view.session.error, isEmpty);
      expect(requests, hasLength(2));

      gate.completeError(const WorkerProblem('等待 BT 片头超时', 'bt-head-timeout'));
      await tester.pump();
      await tester.runAsync(view.finish);
    });

    test('Screening 同步等待阶段文案，失败保留最后统计并格式化超时，快速打开立即同步最终状态', () async {
      final paths = Paths(Directory.current.path, p.join(sandbox.path, 'screening'));
      await Directory(paths.profile).create(recursive: true);
      final gate = Completer<void>();
      late void Function(Message) push;
      var failCompat = true;

      final bt = _MockDesktopBt(
        (id, op, body, emit) async {
          if (op != 'btOpen') return {};
          push = emit;
          if (failCompat) {
            await gate.future;
            throw const WorkerProblem('等待 BT 片头超时', 'bt-head-timeout');
          }
          return {
            'stream': 's-fast',
            'url': 'http://127.0.0.1:41234/${'b' * 48}/video.mp4',
            'name': 'Fixture.mp4',
            'bytes': 10485760,
            'stage': 'decode',
            'discovered': 3,
            'connecting': 0,
            'peers': 1,
            'tcpConnections': 2,
            'handshakes': 1,
            'negotiatedHandshakes': 1,
            'received': 131072,
            'payload': 131072,
            'rate': 65536,
            'verifiedPieces': 1,
            'headerReady': true,
          };
        },
        onCall: (op, body) => switch (op) {
          'btClose' || 'btKeep' => <String, dynamic>{},
          'btStats' => <String, dynamic>{'peers': 1, 'payload': 131072, 'rate': 65536},
          _ => <String, dynamic>{},
        },
      );

      final desk = FilmDesk(paths, await Profile.open(paths), media: bt);
      addTearDown(desk.shutdown);
      final film = Film(id: 'bt-test', title: '回环样本', year: 2026);
      final session = Screening(
        desk,
        _FakeDesktop(),
        Ticket(film, bt: option),
        (_) {},
        createEngine: () async => _FakeEngine(),
      );
      addTearDown(() async {
        await session.finish();
        session.dispose();
      });

      final starting = session.start();
      await Future<void>.delayed(Duration.zero);

      push({
        'stage': 'video',
        'discovered': 2,
        'connecting': 0,
        'peers': 0,
        'tcpConnections': 2,
        'handshakeEof': 2,
        'payload': 0,
        'verifiedPieces': 0,
        'headerReady': false,
      });
      await Future<void>.delayed(Duration.zero);
      expect(session.progress, '节点连接无回包即断开，正在尝试其他节点');

      push({
        'stage': 'video',
        'discovered': 2,
        'connecting': 0,
        'peers': 1,
        'tcpConnections': 3,
        'handshakes': 1,
        'negotiatedHandshakes': 1,
        'received': 262144,
        'payload': 262144,
        'verifiedPieces': 1,
        'headerReady': false,
      });
      await Future<void>.delayed(Duration.zero);
      expect(session.progress, '已校验分片，仍在等待正片片头');

      gate.complete();
      await starting;
      expect(session.error, contains('已有 1 片通过校验，尚未读到完整正片片头'));
      expect(session.stats['verifiedPieces'], 1);
      expect(session.stats['headerReady'], isFalse);

      // Re-open on fast path where reply immediately contains headerReady: true.
      failCompat = false;
      await session.play(Ticket(film, bt: option));
      expect(session.ready, isTrue, reason: session.error);
      expect(session.stats['headerReady'], isTrue);
      expect(BtStats.desktopSummary(session.stats, readableBytes), contains('有效握手 1（协商 1）   ·   片头已就绪'));
    });
  });

  group('手机端 Android/iOS 等待状态与超时展示', () {
    late Directory temp;
    late MobileLibrary realLibrary;
    const bridge = MethodChannel('app.togata/player');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    setUp(() async {
      final root = Directory(p.absolute('.', '_work', 'bt-swarm-client'));
      await root.create(recursive: true);
      temp = await root.createTemp('mobile-bt-');
      realLibrary = await MobileLibrary.open(p.absolute('content'), temp.path);
      messenger.setMockMethodCallHandler(realLibrary.channel, (call) async => null);
    });

    tearDown(() async {
      messenger.setMockMethodCallHandler(bridge, null);
      messenger.setMockMethodCallHandler(realLibrary.channel, null);
      await realLibrary.shutdown();
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    for (final verified in [true, false]) {
      testWidgets('手机等待解码器时${verified ? '立即显示已核验的片头' : '不凭地址推断片头已就绪'}，忽略迟到的进度', (tester) async {
        final events = StreamController<Message>.broadcast();
        addTearDown(events.close);
        final opening = Completer<Message>();
        final decoder = Completer<int>();
        var decoding = false;
        messenger.setMockMethodCallHandler(bridge, (call) async {
          if (call.method == 'open') {
            decoding = true;
            return decoder.future;
          }
          if (call.method == 'state') return {'buffering': true};
          return null;
        });
        final library = _MobileBtTestLibrary(
          realLibrary,
          () => MockMobileBt(
            (op, body) => op == 'btOpen' ? opening.future : <String, dynamic>{},
            events: events.stream,
          ),
        );
        addTearDown(library.dispose);
        const magnet = 'magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567';
        await tester.pumpWidget(
          MaterialApp(
            theme: magazineTheme(false),
            home: MobilePlayerPage(
              library: library,
              film: Film(id: 'mobile-bt-open', title: '手机片头样本', year: 2026),
              routes: [MovieSource(provider: 'BT', url: magnet, label: '版本甲')],
            ),
          ),
        );
        const pending = <String, dynamic>{'stage': 'video', 'peers': 1, 'payload': 16384};
        events.add(pending);
        await tester.pump();
        expect(find.text(BtStats.mobileStartup(pending)), findsOneWidget);

        final stream = 'a' * 48;
        opening.complete({
          'stream': stream,
          'url': 'http://127.0.0.1:41234/$stream/video.mp4',
          if (verified) ...{'stage': 'decode', 'headerReady': true, 'verifiedPieces': 1},
        });
        await tester.pump();
        expect(decoding, isTrue);
        final ready = find.text('已读到正片片头 · 正在准备画面');
        expect(ready, verified ? findsOneWidget : findsNothing);
        events.add({'stage': 'video', 'discovered': 0, 'discovery': 'exhausted'});
        await tester.pump();
        expect(ready, verified ? findsOneWidget : findsNothing);
        expect(find.textContaining('HTTPS 查找失败'), findsNothing);
        if (verified) {
          await tester.tap(find.byTooltip('更多操作'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          await tester.tap(find.text('播放信息'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(find.textContaining('片头已就绪'), findsOneWidget);
          expect(find.textContaining(stream), findsNothing);
          expect(find.textContaining('127.0.0.1'), findsNothing);
        }
        decoder.complete(1);
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('MobilePlayerPage 实时区分握手中断、短连、已校验非片头与超时诊断', (tester) async {
      final events = StreamController<Message>.broadcast();
      addTearDown(events.close);
      final openGate = Completer<Message>();
      final fakeLibrary = _MobileBtTestLibrary(
        realLibrary,
        () => MockMobileBt(
          (op, body) => switch (op) {
            'btOpen' => openGate.future,
            'btStats' => {'peers': 0, 'rate': 0},
            _ => <String, dynamic>{},
          },
          events: events.stream,
        ),
      );
      addTearDown(fakeLibrary.dispose);

      const magnet = 'magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567';
      final routes = [
        MovieSource(provider: 'BT', url: magnet, label: '版本甲'),
        MovieSource(provider: 'BT', url: magnet, label: '版本乙'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: MobilePlayerPage(
            library: fakeLibrary,
            film: Film(id: 'mobile-bt', title: '手机诊断样本', year: 2026),
            routes: routes,
          ),
        ),
      );
      await tester.pump();

      events.add({
        'stage': 'video',
        'discovery': 'exhausted',
        'discoveryIssues': ['route'],
        'discovered': 0,
        'peers': 0,
      });
      await tester.pump();
      expect(find.text('暂未找到节点'), findsOneWidget);
      expect(find.textContaining('线路不可用'), findsOneWidget);
      expect(find.text('重试').hitTestable(), findsOneWidget);
      expect(find.text('切换线路').hitTestable(), findsOneWidget);
      expect(find.text('这条线路没有打开'), findsNothing);

      events.add({
        'stage': 'video',
        'peers': 0,
        'tcpConnections': 2,
        'handshakeEof': 2,
        'payload': 0,
        'verifiedPieces': 0,
        'headerReady': false,
      });
      await tester.pump();
      expect(find.text('连接未完成握手（零回包 2） · 继续尝试'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
      expect(find.text('暂未找到节点'), findsNothing);

      events.add({
        'stage': 'video',
        'peers': 0,
        'tcpConnections': 3,
        'handshakes': 1,
        'handshakeNoData': 1,
        'payload': 0,
        'verifiedPieces': 0,
        'headerReady': false,
      });
      await tester.pump();
      expect(find.text('已完成 1 次 BT 握手但连接断开 · 继续重连'), findsOneWidget);

      events.add({
        'stage': 'video',
        'peers': 1,
        'tcpConnections': 3,
        'handshakes': 2,
        'negotiatedHandshakes': 1,
        'payload': 262144,
        'verifiedPieces': 1,
        'headerReady': false,
      });
      await tester.pump();
      expect(find.text('已校验 1 片非片头数据 · 1 个节点'), findsOneWidget);

      events.add({'stage': 'video', 'peers': 1, 'payload': 262144, 'verifiedPieces': 1, 'headerReady': true});
      await tester.pump();
      expect(find.text('已读到正片片头 · 正在准备画面'), findsOneWidget);

      final timeoutState = <String, dynamic>{
        'stage': 'video',
        'discovered': 1,
        'peers': 0,
        'tcpConnections': 2,
        'negotiationAttempts': 1,
        'handshakeEof': 2,
        'payload': 0,
        'verifiedPieces': 0,
        'headerReady': false,
      };
      openGate.completeError(WorkerProblem(BtStats.headerTimeout(timeoutState), 'bt-head-timeout'));
      await tester.pump();

      expect(find.text('这条线路没有打开'), findsOneWidget);
      expect(find.textContaining('零回包 2 次'), findsOneWidget);
      expect(find.textContaining('无法单凭此现象归因 VPN 或节点策略'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('切换线路'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    });
  });
}
