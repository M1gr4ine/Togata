import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/domain_rules.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/desk.dart';
import 'package:togata/downloads.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/player/ticket.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/ui/protection_selector.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/worker.dart';

const _magnet = 'magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567';
const _version = BtOption(name: '样片', provider: '磁力', quality: '', magnet: _magnet);
final _film = Film(id: 'fixture', title: '样片', personal: true);

class _Mobile extends Fake implements MobileLibrary {
  _Mobile(this.library);
  final MobileLibrary library;
  int transfers = 0;
  @override
  Paths get paths => library.paths;
  @override
  Profile get profile => library.profile;
  @override
  MovieDownloads get downloads => library.downloads;
  @override
  MethodChannel get channel => library.channel;
  @override
  String? internalUrl(Film film, MovieSource source) => library.internalUrl(film, source);
  @override
  MediaTransport createBtTransfer() {
    transfers++;
    throw StateError('不应创建 BT 传输');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final blocked = throwsA(isA<WorkerProblem>().having((e) => e.message, 'message', contains('严格防护')));

  test('桌面已准备的 BT 请求在保存中和生效后均不能建连，磁力、本机种子及下载同样受限', () async {
    final root = await Directory.systemTemp.createTemp('togata-strict-bt-');
    addTearDown(() => root.delete(recursive: true));
    final paths = Paths(p.current, root.path);
    final profile = Profile(paths);
    var opens = 0;
    final desk = FilmDesk(
      paths,
      profile,
      media: RustBt.forTesting((op, body) {
        opens++;
        throw const WorkerProblem('模拟节点');
      }),
    );
    addTearDown(desk.shutdown);
    final begin = await desk.prepareBtPlayback(_version, networkRevision: RustBt.networkRevision);
    final saving = profile.saveNetworkSettings(
      {},
      const BtNetwork(),
      NetworkPolicy.strict,
      mediaActive: false,
    );
    expect(begin, throwsA(isA<WorkerProblem>().having((e) => e.message, 'message', contains('正在保存'))));
    await saving;
    expect(begin, blocked);
    final local = BtOption(name: '种子', provider: '本机', quality: '', magnet: p.join(root.path, 'a.torrent'));
    await expectLater(desk.torrentRequest(local), blocked);
    await expectLater(desk.prepareBtPlayback(_version, networkRevision: RustBt.networkRevision), blocked);
    expect(await desk.download(Ticket(_film, bt: _version)), contains('严格防护'));
    expect(opens, 0);
    expect(profile.protectionLog.entries.single.event, ProtectionEvent.btRestricted);
    expect(profile.protectionLog.entries.single.count, 4);
    await desk.saveNetworkRules({}, policy: NetworkPolicy.custom.withProxy('127.0.0.1:8976'));
    expect(begin, throwsA(isA<WorkerProblem>().having((e) => e.message, 'reason', contains('固定代理'))));
    expect(await desk.download(Ticket(_film, bt: _version)), contains('固定代理'));
    expect(opens, 0);
  });

  test('BT 下载在取清单前及异步请求返回后检查当前模式，不启动传输', () async {
    final root = await Directory.systemTemp.createTemp('togata-strict-download-');
    addTearDown(() => root.delete(recursive: true));
    var policy = NetworkPolicy.strict;
    final records = <ProtectionEvent>[];
    final downloads = MovieDownloads(
      root.path,
      mobile: true,
      policy: () => policy,
      onBlocked: records.add,
      add: (_) async => fail('不应保存'),
      createBt: () => fail('不应连接节点'),
    );
    addTearDown(downloads.dispose);
    final started = Completer<void>();
    final metadata = Completer<Message>();
    Future<String> download() => downloads.start(
      _film,
      MovieSource(provider: 'BT', url: _magnet),
      mode: 'system',
      torrentRequest: () {
        started.complete();
        return metadata.future;
      },
    );
    expect(await download(), contains('严格防护'));
    expect(started.isCompleted, isFalse);
    policy = NetworkPolicy.basic;
    final task = download();
    await started.future;
    policy = NetworkPolicy.strict;
    metadata.complete({'input': _magnet});
    expect(await task, contains('严格防护'));
    expect(records, [ProtectionEvent.btRestricted, ProtectionEvent.btRestricted]);
    expect(downloads.active, isFalse);
  });

  group('手机', () {
    late MobileLibrary library;
    final calls = <MethodCall>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    setUp(() async {
      final root = await Directory.systemTemp.createTemp('togata-strict-mobile-');
      addTearDown(() => root.delete(recursive: true));
      library = await MobileLibrary.open(p.absolute('content'), root.path);
      addTearDown(library.shutdown);
      library.profile.networkPolicy = NetworkPolicy.strict;
      calls.clear();
      messenger.setMockMethodCallHandler(library.channel, (call) async {
        calls.add(call);
        return call.method == 'openVideo' ? true : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(library.channel, null));
    });

    test('严格防护和域名规则拦截外部播放及分享，保留本机视频和允许的分享', () async {
      final source = MovieSource(url: 'https://media.example.org/movie.mp4');
      await expectLater(library.openVideo(_film, source), blocked);
      await expectLater(library.openVideo(_film, source, player: 'share'), blocked);
      final ref = 'imports/${'1' * 32}.mp4';
      final local = await File(p.join(library.paths.profile, ref)).create(recursive: true);
      await local.writeAsBytes([1]);
      expect(library.internalUrl(_film, MovieSource(url: ref)), await local.resolveSymbolicLinks());
      for (final action in DomainAction.values) {
        library.profile.networkPolicy = NetworkPolicy(NetworkProtection.custom, {'*.example.org': action});
        await expectLater(library.openVideo(_film, source, player: 'VLC'), throwsA(isA<WorkerProblem>()));
      }
      expect(calls, isEmpty);
      expect(library.opened, isEmpty);
      expect(library.profile.protectionLog.entries.single.event, ProtectionEvent.externalRestricted);
      expect(
        await library.openVideo(_film, MovieSource(url: 'https://example.org/a.mp4'), player: 'share'),
        isTrue,
      );
      expect(calls.single.method, 'openVideo');
    });

    test('固定代理拒绝外部播放和分享，本机基础模式也拦截清单命中的域名', () async {
      final source = MovieSource(url: 'https://media.example.org/movie.mp4');
      final proxy = NetworkPolicy.custom.withProxy('127.0.0.1:9876');
      library.profile.networkPolicy = proxy;
      for (final action in ['VLC', 'share']) {
        await expectLater(
          library.openVideo(_film, source, player: action),
          throwsA(isA<WorkerProblem>().having((e) => e.message, '原因', contains('固定代理'))),
        );
      }
      library.profile.networkPolicy = proxy.withMode(NetworkProtection.basic);
      await expectLater(
        library.openVideo(_film, MovieSource(url: 'https://cdn.localtest.me/movie.mp4'), player: 'share'),
        throwsA(isA<WorkerProblem>()),
      );
      expect(calls, isEmpty);
      expect(await library.openVideo(_film, source, player: 'share'), isTrue);
      expect(calls.single.method, 'openVideo');
    });

    testWidgets('手机严格防护拒绝进入 BT 清单和重试，不创建传输', (tester) async {
      final mobile = _Mobile(library);
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: MobilePlayerPage(
            library: mobile,
            film: _film,
            routes: [MovieSource(provider: 'BT', url: _magnet)],
            versions: const [
              BtOption(name: '样片', provider: 'YTS', quality: '', magnet: _magnet, hasManifest: true),
            ],
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('严格防护'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pump();
      expect(mobile.transfers, 0);
      expect(library.profile.protectionLog.entries.single.count, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(library.profile.protectionLog.settle);
    });
  });

  testWidgets('隐私模式在窄屏大字下完整纵排，切换显示风险说明，保存中禁用', (tester) async {
    NetworkProtection selected = NetworkProtection.basic;
    Future<void> show({bool saving = false}) => tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(true),
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 256,
                child: ProtectionSelector(value: selected, onChanged: saving ? null : (v) => selected = v),
              ),
            ),
          ),
        ),
      ),
    );
    await show();
    expect(tester.getTopLeft(find.text('严格防护')).dy, greaterThan(tester.getBottomLeft(find.text('基础防护')).dy));
    await tester.tap(find.text('严格防护'));
    expect(selected, NetworkProtection.strict);
    await show(saving: true);
    expect(find.textContaining('系统 HTTP 代理'), findsOneWidget);
    expect(find.textContaining('系统 DNS'), findsOneWidget);
    await tester.tap(find.text('自定义'));
    expect(selected, NetworkProtection.strict);
    expect(tester.takeException(), isNull);
  });
}
