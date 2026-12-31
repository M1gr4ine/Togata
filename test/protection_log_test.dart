import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/protection.dart';
import 'package:togata/desk.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/protection_log.dart';
import 'package:togata/sync/merge.dart';
import 'package:togata/ui/protection_history.dart';
import 'package:togata/ui/theme.dart';

void main() {
  late Directory folder;
  late File file;
  late DateTime now;
  ProtectionLog create() => ProtectionLog(folder.path, now: () => now);
  setUp(() {
    final root = Directory(p.absolute('_work', 'p1-playback', 'records'))..createSync(recursive: true);
    folder = root.createTempSync('profile-');
    file = File(p.join(folder.path, 'protection-log.json'));
    now = DateTime(2026, 12, 1, 14, 23, 50);
  });
  tearDown(() => folder.deleteSync(recursive: true));

  test('桌面片库拦截自动记到本机，导入资料和同步都不带走记录与开关', () async {
    final paths = Paths(Directory.current.path, folder.path);
    final profile = Profile(paths)..light = true;
    final desk = FilmDesk(paths, profile);
    final initial = SyncMerge(profile).preview();
    try {
      final written = profile.protectionLog.changes.first;
      await expectLater(desk.net.fetch(Uri.https('127.0.0.1', '/'), 1), throwsA(isA<HttpException>()));
      await written.timeout(const Duration(seconds: 5));
      expect(jsonDecode(file.readAsStringSync()).single['event'], 'unsafeAddress');
      await profile.protectionLog.setEnabled(false);
      await expectLater(desk.net.fetch(Uri.https('127.0.0.1', '/'), 1), throwsA(isA<HttpException>()));
      expect(profile.protectionLog.entries.single.count, 1);
    } finally {
      await desk.shutdown();
    }
    final sync = SyncMerge(profile, remote: initial.remoteData, checkpoint: initial.checkpoint).preview();
    expect(sync.remoteData, initial.remoteData);
    expect(sync.checkpoint, initial.checkpoint);
    final other = Profile(Paths(paths.installation, folder.createTempSync('import-').path));
    await other.importSettings(profile);
    await other.mergeLibrary(profile);
    await other.protectionLog.open();
    expect(other.light, isTrue);
    expect(other.protectionLog.enabled, isTrue);
    expect(other.protectionLog.entries, isEmpty);
    await other.close();
  });

  test('无事件不落盘，跨分钟、跨重启的短时间同类事件合并置顶，只保存类别、时间和次数', () async {
    final log = create();
    await log.settle();
    await log.open();
    expect(log.enabled, isTrue);
    expect(folder.listSync(), isEmpty);
    for (var i = 0; i < 500; i++) {
      log.record(ProtectionEvent.blockedDomain);
    }
    log.record(ProtectionEvent.unsafeAddress);
    final first = now;
    expect(file.existsSync(), isFalse);
    await log.settle();
    now = now.add(const Duration(seconds: 20));
    final reopened = create()..record(ProtectionEvent.blockedDomain);
    await reopened.settle();
    expect(reopened.error, isNull);
    expect(reopened.entries.first, (event: ProtectionEvent.blockedDomain, time: now, count: 501));
    expect(jsonDecode(file.readAsStringSync()), [
      {'event': 'blockedDomain', 'time': now.millisecondsSinceEpoch, 'count': 501},
      {'event': 'unsafeAddress', 'time': first.millisecondsSinceEpoch, 'count': 1},
    ]);
    expect(folder.listSync().single.path, file.path);
  });

  test('相隔满一分钟单列，写入中继续记录仍只保留最新 100 条，满七天过期', () async {
    final log = create();
    await log.open();
    final first = now;
    log.record(ProtectionEvent.mediaBlocked);
    final writing = log.settle();
    for (var i = 1; i <= 101; i++) {
      now = now.add(const Duration(minutes: 1));
      log.record(ProtectionEvent.mediaBlocked);
    }
    await writing;
    final reopened = create();
    await reopened.open();
    expect(reopened.entries, hasLength(100));
    expect(reopened.entries.first.time, now);
    expect(reopened.entries.last.time, first.add(const Duration(minutes: 2)));
    now = first.add(const Duration(days: 7, minutes: 100));
    await reopened.open();
    expect(reopened.entries.single.count, 1);
    expect(jsonDecode(file.readAsStringSync()), hasLength(1));
    now = now.add(const Duration(minutes: 1));
    final expired = create();
    await expired.open();
    expect(expired.entries, isEmpty);
    expect(file.existsSync(), isFalse);
  });

  test('关闭保留历史，重新启动的首次命中不写，清空不重置开关', () async {
    final log = create()..record(ProtectionEvent.btRestricted);
    await log.setEnabled(false);
    final reopened = create()..record(ProtectionEvent.unsafeAddress);
    await reopened.settle();
    expect(reopened.enabled, isFalse);
    expect(reopened.entries.single.event, ProtectionEvent.btRestricted);
    await reopened.clear();
    expect(file.existsSync(), isFalse);
    final off = create();
    await off.open();
    expect(off.enabled, isFalse);
    off.record(ProtectionEvent.networkChanged);
    await off.settle();
    expect(off.entries, isEmpty);
    expect(file.existsSync(), isFalse);
    await off.setEnabled(true);
    expect(folder.listSync(), isEmpty);
    off.record(ProtectionEvent.networkChanged);
    await off.settle();
    final on = create();
    await on.open();
    expect(on.entries.single.event, ProtectionEvent.networkChanged);
  });

  test('异常文件不覆盖、不展示未知内容，清空后可恢复', () async {
    const invalid = '[{"event":"unexpected-detail","time":0,"count":1}]';
    file.writeAsStringSync(invalid);
    final log = create()..record(ProtectionEvent.unsafeAddress);
    await log.settle();
    expect(log.entries, isEmpty);
    expect(log.error, contains('格式有误'));
    expect(log.error, isNot(contains('unexpected-detail')));
    expect(file.readAsStringSync(), invalid);
    await log.clear();
    expect(log.error, isNull);
    log.record(ProtectionEvent.unsafeAddress);
    await log.settle();
    expect(log.entries.single.count, 1);
  });

  Future<void> show(WidgetTester tester, ProtectionLog log, {required bool desktop}) async {
    tester.view.physicalSize = Size(desktop ? 850 : 300, 840);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(!desktop)
            .copyWith(platform: desktop ? TargetPlatform.windows : TargetPlatform.android),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showProtectionHistory(context, log, desktop: desktop),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('本地防护记录'), findsOneWidget);
    expect(find.byType(Panel), desktop ? findsOneWidget : findsNothing);
  }

  for (final desktop in [false, true]) {
    testWidgets('${desktop ? '桌面侧栏' : '窄屏手机'}显示合并时间和次数，单击关闭和清空各自生效', (tester) async {
      final log = create();
      await tester.runAsync(() async {
        log.record(ProtectionEvent.unsafeAddress);
        log.record(ProtectionEvent.unsafeAddress);
        await log.settle();
      });
      await show(tester, log, desktop: desktop);
      expect(find.text('合并 2 次'), findsOneWidget);
      expect(find.text('2026-12-01 14:23:50'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('记录防护事件'));
        await log.settle();
      });
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isFalse);
      expect(find.text('合并 2 次'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('清空记录'));
        await log.settle();
      });
      await tester.pumpAndSettle();
      expect(find.text('记录已关闭'), findsOneWidget);
      expect(file.existsSync(), isFalse);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('写入失败保留内存计数并在记录页显示脱敏错误，不向拦截调用者抛出异常', (tester) async {
    Directory('${file.path}.tmp').createSync();
    final log = create();
    await tester.runAsync(() async {
      log.record(ProtectionEvent.unsafeAddress);
      await log.settle();
    });
    await show(tester, log, desktop: false);
    expect(find.textContaining('未能保存'), findsOneWidget);
    expect(find.textContaining(folder.path), findsNothing);
    expect(find.text('已拦截不安全的地址'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
