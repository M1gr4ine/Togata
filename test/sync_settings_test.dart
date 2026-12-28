import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/sync/pairing.dart';
import 'package:togata/sync/settings.dart';
import 'package:togata/ui/theme.dart';

class _Window extends Fake implements Desktop {
  @override
  Uint8List protect(Uint8List bytes, {required bool decrypt}) => Uint8List.fromList(bytes.reversed.toList());
}

const _origin = 'https://togata-sync.test-account.workers.dev';

class _WaitingClient extends Fake implements HttpClient {
  final waiting = Completer<HttpClientRequest>();
  @override
  Duration? connectionTimeout;
  @override
  bool autoUncompress = false;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    expect(method, 'POST');
    expect(url.toString(), '$_origin/v1/pair');
    return waiting.future;
  }

  @override
  void close({bool force = false}) {
    if (!waiting.isCompleted) waiting.completeError(const SocketException('cancelled'));
  }
}

class _PairServer extends HttpOverrides {
  final clients = <_WaitingClient>[];
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = _WaitingClient();
    clients.add(client);
    return client;
  }
}

void main() {
  late Directory root;
  late Profile profile;
  final desktop = _Window();
  late _PairServer server;
  late final qr = find.bySemanticsLabel('Cloudflare 同步配对二维码');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('togata-sync-ui-');
    profile = Profile(Paths(root.path, root.path));
  });

  tearDown(() async {
    stopProfileSync(profile);
    await profile.close();
    await root.delete(recursive: true);
  });

  Future<void> tap(WidgetTester tester, String label) async {
    final item = find.text(label).last;
    await tester.ensureVisible(item);
    await tester.tap(item);
    await tester.pumpAndSettle();
  }

  Future<void> waitFor(WidgetTester tester, Finder expected) async {
    for (var i = 0; i < 100 && expected.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pumpAndSettle();
    }
    expect(expected, findsOneWidget);
  }

  Future<void> launch(WidgetTester tester, String origin) async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = server = _PairServer();
    addTearDown(() => HttpOverrides.global = previous);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => showSyncSettings(ctx, profile, desktop: desktop, cloudOrigin: origin),
              child: const Text('同步'),
            ),
          ),
        ),
      ),
    );
    await tap(tester, '同步');
    await tap(tester, 'Cloudflare');
  }

  testWidgets('展示二维码只等待一次配对，不上传资料，返回后中止等待并保留原空间', (tester) async {
    await launch(tester, _origin);
    await waitFor(tester, qr);
    final store = CloudPairStore(profile.paths, desktop: desktop);
    final config = (await tester.runAsync(store.read))!;
    final saved = config.pair;
    expect(saved.origin, _origin);
    expect(tester.widgetList<SelectableText>(find.byType(SelectableText)).map((w) => w.data), [
      _origin,
      saved.code,
    ]);
    expect(config.automatic, isNull);
    await tester.pump(const Duration(seconds: 30));
    expect(server.clients, hasLength(1));
    await tap(tester, '加入已有空间');
    expect(server.clients.single.waiting.isCompleted, isTrue);
    expect(tester.widget<TextField>(find.byType(TextField).first).controller!.text, _origin);
    await tester.enterText(find.byType(TextField).last, 'invalid');
    await tap(tester, '立即同步');
    expect(find.textContaining('配对码无效'), findsOneWidget);
    await tap(tester, '本机二维码');
    expect(qr, findsOneWidget);
    await tap(tester, '返回');
    await tap(tester, '关闭');
    await tap(tester, '同步');
    await tap(tester, 'Cloudflare');
    await waitFor(tester, qr);
    expect(tester.widget<SelectableText>(find.byType(SelectableText).last).data, saved.code);
    await tap(tester, '返回');
    expect(server.clients.every((c) => c.waiting.isCompleted), isTrue);
  });

  testWidgets('未预设地址时允许创建，地址必须为部署的服务根地址', (tester) async {
    await launch(tester, '');
    await waitFor(tester, find.text('Cloudflare 服务地址'));
    await tester.enterText(find.byType(TextField), '$_origin/sync.dat');
    await tap(tester, '创建空间');
    expect(find.textContaining('有效的 HTTPS'), findsOneWidget);
    await tester.enterText(find.byType(TextField), _origin);
    await tap(tester, '创建空间');
    await waitFor(tester, qr);
    await tester.pump(const Duration(seconds: 96));
    expect(qr, findsNothing);
    expect(find.text('刷新二维码'), findsOneWidget);
    await tap(tester, '刷新二维码');
    expect(qr, findsOneWidget);
    await tap(tester, '返回');
  });

  testWidgets('无法解密时保留配对文件，确认解除后才能重新生成', (tester) async {
    final file = File(p.join(root.path, 'cloud-pair.dat'));
    await tester.runAsync(() => file.writeAsString('damaged'));
    await launch(tester, _origin);
    await waitFor(tester, find.textContaining('无法读取本机'));
    expect(find.text('立即同步'), findsNothing);
    await tap(tester, '解除本机配对');
    await tap(tester, '取消');
    expect(file.readAsStringSync(), 'damaged');
    await tap(tester, '解除本机配对');
    await tap(tester, '解除配对');
    await waitFor(tester, find.text('WebDAV'));
    expect(file.existsSync(), isFalse);
  });
}
