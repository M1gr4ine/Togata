import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/startup_update.dart';
import 'package:togata/ui/studio.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/update.dart';

class _Window extends Fake implements Desktop {
  @override
  bool get maximized => false;
}

// Keep even the temporary download directory away from the real installation.
class _Paths extends Paths {
  _Paths(String root) : super(p.join(root, 'app'), root, offlineCovers: true);

  @override
  String get content => p.absolute('content');
}

class _Desk extends FilmDesk {
  _Desk(super.paths, super.profile);

  @override
  final CatalogWeb net = CatalogWeb(
    {},
    '',
    diskBytes: 0,
    transport: (_, _, _) async => throw const SocketException('Offline fixture'),
  );
}

const _zip = 'Togata-Windows-x64.zip';
const _sums = 'SHA256SUMS.txt';
const _version = '9.0.0';

UpdateRequest _release(List<String> requests, {Future<void>? wait}) {
  const url = 'https://github.com/M1gr4ine/Togata/releases/download/v$_version';
  final sums = utf8.encode('${sha256.convert([1])}  $_zip\n');
  final metadata = utf8.encode(
    jsonEncode({
      'tag_name': 'v$_version',
      'prerelease': false,
      'draft': false,
      'body': '修复字幕切换',
      'assets': [
        for (final name in [_sums, _zip])
          {
            'name': name,
            'state': 'uploaded',
            'size': name == _sums ? sums.length : 1,
            'browser_download_url': '$url/$name',
          },
      ],
    }),
  );
  return (uri) async {
    final name = uri.pathSegments.last;
    requests.add(name);
    if (name == 'latest' && wait != null) await wait;
    if (name == _zip) throw const SocketException('离线下载测试');
    final body = name == _sums ? sums : metadata;
    return (status: 200, length: body.length, location: null, body: Stream<List<int>>.value(body));
  };
}

Future<void> _withStudio(WidgetTester tester, UpdateRequest request, Future<void> Function() check) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1318, 826);
  addTearDown(tester.view.reset);
  final folder = Directory.systemTemp.createTempSync('togata-startup-update-');
  final paths = _Paths(folder.path);
  final profile = Profile(paths)
    ..selectedSites = {}
    ..warmup = false;
  final desk = _Desk(paths, profile);
  final theme = ValueNotifier(false);
  try {
    await tester.runAsync(desk.load);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Studio(
          desk: desk,
          desktop: _Window(),
          appearance: theme,
          startupUpdate: StartupUpdate(request: request),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await check();
    expect(tester.takeException(), isNull);
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    theme.dispose();
    await tester.runAsync(desk.shutdown);
    folder.deleteSync(recursive: true);
  }
}

void main() {
  testWidgets('桌面启动只查版本，确认后直接下载同一份更新，失败仍能重试', (tester) async {
    final requests = <String>[];
    await _withStudio(tester, _release(requests), () async {
      for (var i = 0; i < 100 && find.text('更新').hitTestable().evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.text('发现新版本'), findsOneWidget, reason: '请求顺序 $requests');
      expect(find.textContaining(_version), findsOneWidget);
      expect(find.textContaining('修复字幕切换'), findsOneWidget);
      expect(find.text('跳过此版本'), findsOneWidget);
      expect(requests, ['latest', _sums]);
      await tester.tap(find.text('更新'));
      await tester.pumpAndSettle();
      final retry = find.text('更新到 $_version');
      for (var i = 0; i < 100 && retry.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(requests, ['latest', _sums, _zip]);
      expect(find.text('更新渠道'), findsOneWidget);
      expect(retry, findsOneWidget);
    });
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  testWidgets('桌面手动进入设置后，延迟的启动检查不会在设置上再弹窗', (tester) async {
    final requests = <String>[];
    final pending = Completer<void>();
    await _withStudio(tester, _release(requests, wait: pending.future), () async {
      expect(requests, ['latest']);
      await tester.tap(find.byTooltip('片源与设置'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('关于'));
      await tester.pumpAndSettle();
      pending.complete();
      await tester.pumpAndSettle();
      expect(find.text('检查更新').hitTestable(), findsOneWidget);
      expect(find.text('发现新版本'), findsNothing);
      expect(requests, isNot(contains(_zip)));
    });
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));
}
