import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/catalog/source_blocklist.dart';
import 'package:togata/ui/settings_ui.dart';
import 'package:togata/ui/source_blocklist.dart';
import 'package:togata/ui/theme.dart';

const _initial = SourceBlocklist.builtin;
final _checked = DateTime.utc(2026, 10, 8, 8, 15);
final _rules = [..._initial.blocked, 'video.example.org', '*.cdn.example.org'];

Uint8List _snapshot(int version, List<Object?> blocked) =>
    utf8.encode(jsonEncode({'version': version, 'blocked': blocked}));

void main() {
  test('初次离线使用内置规则，固定 HTTPS 请求可直接接收 Worker 的完整清单', () async {
    final initial = SourceBlocklist.read(null);
    expect(initial.autoUpdate, isTrue);
    expect(initial.due(_checked), isTrue);
    expect(initial.checkedAt, isNull);
    expect(initial.blocks('LOCALTEST.ME.'), isTrue);
    expect(initial.blocks('video.cdn.localhost.direct'), isTrue);
    expect(initial.blocks('notlocaltest.me'), isFalse);
    expect(() => initial.blocked.clear(), throwsUnsupportedError);
    final bytes = await File('tool/sync-cloudflare/source-blocklist.json').readAsBytes();
    final result = await initial.check((uri, limit) async {
      expect(uri.toString(), 'https://togata-sync.togata.workers.dev/v1/source-blocklist');
      expect(limit, 16 * 1024);
      return bytes;
    }, now: _checked);
    expect(result.error, isNull);
    expect(result.version, jsonDecode(utf8.decode(bytes))['version']);
    expect(result.checkedAt, _checked);
  });

  test('开关与规则独立，禁用自动检查仍能手动更新，升版可修正后加规则', () async {
    final disabled = _initial.withAutoUpdate(false);
    expect(disabled.due(_checked), isFalse);
    final update = await disabled.check((_, _) async => _snapshot(2, _rules), now: _checked);
    final cached = SourceBlocklist.read(jsonDecode(jsonEncode(update)));
    expect(cached.autoUpdate, isFalse);
    expect(cached.version, 2);
    expect(cached.checkedAt, _checked);
    expect(cached.blocks('VIDEO.example.org.'), isTrue);
    expect(cached.blocks('sub.video.example.org'), isFalse);
    expect(cached.blocks('a.b.cdn.example.org'), isTrue);
    expect(cached.blocks('cdn.example.org'), isFalse);
    expect(() => cached.blocked[0] = 'replace.org', throwsUnsupportedError);
    final enabled = cached.withAutoUpdate(true);
    expect(enabled.due(_checked.add(const Duration(hours: 23, minutes: 59))), isFalse);
    expect(enabled.due(_checked.add(const Duration(days: 1))), isTrue);
    expect(enabled.due(_checked.subtract(const Duration(days: 1))), isTrue);
    final correction = await enabled.check((_, _) async => _snapshot(3, _initial.blocked));
    expect(correction.blocks('video.example.org'), isFalse);
    expect(correction.blocks('localhost.direct'), isTrue);
    expect(correction.error, isNull);
  });

  test('无效、过大、回退、同版替换和网络失败均保留上次成功状态，错误可恢复且不保存网址', () async {
    final current = await _initial.check((_, _) async => _snapshot(2, _rules), now: _checked);
    final attempted = _checked.add(const Duration(days: 1));
    for (final response in [
      _snapshot(1, _initial.blocked),
      _snapshot(2, _initial.blocked),
      _snapshot(3, ['video.example.org']),
      _snapshot(3, [..._rules, _rules.first]),
      for (final invalid in [
        '*.org',
        'host.lan',
        'bad.org.',
        'https://bad.org',
        '127.0.0.1',
        '*.workers.dev',
        null,
      ])
        _snapshot(3, [..._rules, invalid]),
      utf8.encode(jsonEncode({'version': 3, 'blocked': _rules, 'allow': true})),
      _snapshot(3, [..._rules, for (var i = 0; i < 123; i++) '$i.example.org']),
      _snapshot(3, [..._rules, for (var i = 0; i < 100; i++) '$i.${'a' * 60}.${'b' * 60}.org']),
      utf8.encode('${utf8.decode(_snapshot(3, _rules))}${' ' * 16384}'),
      Uint8List.fromList([255]),
      utf8.encode('{"version":3'),
      const SocketException('sensitive.example.org'),
      TimeoutException('sensitive.example.org'),
    ]) {
      final result = await current.check((_, _) async {
        if (response is Uint8List) return response;
        throw response;
      }, now: attempted);
      final saved = jsonEncode(result);
      expect(saved, isNot(contains('sensitive.example.org')));
      final retained = SourceBlocklist.read(jsonDecode(saved));
      expect(retained.error, isNotNull);
      expect(retained.version, 2);
      expect(retained.blocked, _rules);
      expect(retained.checkedAt, _checked);
      expect(retained.attemptedAt, attempted);
      expect(retained.due(attempted.add(const Duration(hours: 1))), isFalse);
      final retry = await retained.check((_, _) async => _snapshot(2, _rules), now: attempted);
      expect(retry.checkedAt, attempted);
      expect(retry.error, isNull);
    }
  });

  test('损坏缓存不能取消内置规则或擅自开启自动检查，手动更新可恢复', () async {
    final saved = _initial.withAutoUpdate(false).toJson();
    saved['snapshot'] = {'version': 99, 'blocked': []};
    final restored = SourceBlocklist.read(saved);
    expect(restored.autoUpdate, isFalse);
    expect(restored.blocked, _initial.blocked);
    expect(restored.error, contains('缓存'));
    final update = await restored.check((_, _) async => _snapshot(2, _rules));
    expect(update.error, isNull);
    expect(update.autoUpdate, isFalse);
    expect(update.version, 2);
  });

  testWidgets('窄屏大字检查时锁住操作，失败保留规则和上次成功时间，可重试并关闭自动检查', (tester) async {
    var value = await _initial.check((_, _) async => _snapshot(2, _rules), now: _checked);
    var calls = 0;
    final pending = Completer<Uint8List>();
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(true).copyWith(platform: TargetPlatform.android),
        home: Scaffold(
          body: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: SizedBox(
              width: 280,
              child: SingleChildScrollView(
                child: StatefulBuilder(
                  builder: (context, update) => SourceBlocklistSection(
                    value: value,
                    onCheck: () async {
                      calls++;
                      final next = await value.check(
                        (_, _) async => calls == 1 ? pending.future : _snapshot(3, _rules),
                      );
                      update(() => value = next);
                    },
                    onAutoUpdate: (enabled) async => update(() => value = value.withAutoUpdate(enabled)),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final check = find.text('立即检查');
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.tap(check);
    await tester.pump();
    expect(calls, 1);
    expect(find.text('正在检查…'), findsOneWidget);
    expect(tester.widget<SettingsSwitch>(find.byType(SettingsSwitch)).onChanged, isNull);
    pending.completeError(const SocketException('sensitive.example.org'));
    await tester.pumpAndSettle();
    expect(find.textContaining('sensitive.example.org'), findsNothing);
    expect(find.textContaining('当前规则继续生效'), findsOneWidget);
    expect(find.textContaining('上次检查成功 2026-10'), findsOneWidget);
    expect(find.text('v2 · 6 条'), findsOneWidget);
    final retry = find.text('重试检查');
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(find.text('v3 · 6 条'), findsOneWidget);
    expect(find.textContaining('当前规则继续生效'), findsNothing);
    await tester.ensureVisible(find.byType(SettingsSwitch));
    await tester.tap(find.byType(SettingsSwitch));
    await tester.pumpAndSettle();
    expect(value.autoUpdate, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('未保存的出口禁止立即检查，自动检查开关仍可单独修改', (tester) async {
    var auto = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SourceBlocklistSection(
            value: _initial,
            pendingChanges: true,
            onCheck: () async => fail('不应使用未保存的出口'),
            onAutoUpdate: (enabled) async => auto = enabled,
          ),
        ),
      ),
    );
    expect(find.text('请先保存线路规则，再使用新出口检查。'), findsOneWidget);
    expect(tester.widget<TextButton>(find.bySubtype<TextButton>()).onPressed, isNull);
    await tester.tap(find.byType(SettingsSwitch));
    await tester.pumpAndSettle();
    expect(auto, isFalse);
  });

  testWidgets('桌面占用和保存失败显示操作提示，不泄露路径或改变开关状态', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false).copyWith(platform: TargetPlatform.windows),
        home: Scaffold(
          body: SourceBlocklistSection(
            value: _initial,
            onCheck: () async => throw const NetworkInUse(),
            onAutoUpdate: (_) async => throw const FileSystemException('private-path'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('立即检查'));
    await tester.pumpAndSettle();
    expect(find.textContaining('停止网络播放'), findsOneWidget);
    await tester.tap(find.byType(SettingsSwitch));
    await tester.pumpAndSettle();
    expect(find.textContaining('private-path'), findsNothing);
    expect(find.textContaining('无法保存'), findsOneWidget);
    expect(tester.widget<SettingsSwitch>(find.byType(SettingsSwitch)).value, isTrue);
  });
}
