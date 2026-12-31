import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/catalog/domain_rules.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/ui/domain_rules.dart';
import 'package:togata/ui/settings_ui.dart';
import 'package:togata/ui/theme.dart';

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await Scrollable.ensureVisible(tester.element(finder), alignment: .5);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _open(
  WidgetTester tester,
  Map<String, DomainAction> rules,
  ValueChanged<Map<String, DomainAction>?> onClose, {
  bool desktop = false,
  NetworkProtection mode = NetworkProtection.basic,
  double scale = 1,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: magazineTheme(!desktop)
          .copyWith(platform: desktop ? TargetPlatform.windows : TargetPlatform.android),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async =>
                onClose(await editDomainRules(context, NetworkPolicy(mode, rules), desktop: desktop)),
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
  expect(find.text('自定义网络规则'), findsOneWidget);
}

void main() {
  test('规则只接受公网域名，统一大小写和末尾点，允许 Punycode', () {
    expect(normalizeDomainPattern(' *.CDN.Example.org. '), '*.cdn.example.org');
    expect(normalizeDomainPattern('XN--FSQU00A.XN--0ZWM56D'), 'xn--fsqu00a.xn--0zwm56d');
    expect(normalizeDomainPattern('123.example.org'), '123.example.org');
    final longest = ['a' * 63, 'b' * 63, 'c' * 63, 'd' * 61].join('.');
    expect(normalizeDomainPattern('$longest.'), longest);
    for (final invalid in [
      '',
      '*',
      '*.org',
      '*example.org',
      'a.*.org',
      '*.*.example.org',
      'example.org..',
      '.example.org',
      'a..org',
      '-bad.org',
      'bad-.org',
      '_bad.org',
      'bad.-org',
      'bad.org-',
      '${longest}x',
      '${'a' * 64}.org',
      '例子.org',
      'K.org',
      'localhost',
      '127.0.0.1',
      '8.8.8.8',
      '127.1',
      '0x7f.0x1',
      '0177.1',
      '2130706433',
      '[::1]',
      '::ffff:127.0.0.1',
      'https://example.org',
      'user:pass@example.org',
      'example.org:443',
      'example.org/path',
      r'example.org\path',
      'example.org?key',
      'example.org#fragment',
      'example.org\n',
      '\texample.org',
      'ex\u0000ample.org',
      'example.org\u007f',
      'example.org\u0085',
      for (final suffix in ['localhost', 'local', 'localdomain', 'internal', 'home', 'lan', 'arpa', 'onion'])
        '*.Router.$suffix.',
    ]) {
      expect(() => normalizeDomainPattern(invalid), throwsFormatException, reason: invalid);
    }
  });

  test('通配符只匹配完整子域，精确与多层通配符冲突时取最严', () {
    const rules = {
      '*.example.org': DomainAction.proxy,
      'cdn.example.org': DomainAction.system,
      '*.video.example.org': DomainAction.block,
      'a.video.example.org': DomainAction.proxy,
      'media.example.net': DomainAction.system,
    };
    for (final host in ['example.org', 'badexample.org', 'a.example.org.biz', 'sub.media.example.net']) {
      expect(domainRuleFor(rules, host), isNull);
    }
    expect(domainRuleFor(rules, 'CDN.Example.ORG.'), DomainAction.proxy);
    expect(domainRuleFor(rules, 'video.example.org'), DomainAction.proxy);
    expect(domainRuleFor(rules, 'a.video.example.org'), DomainAction.block);
    expect(domainRuleFor(rules, 'deep.b.video.example.org'), DomainAction.block);
    expect(domainRuleFor(rules, 'media.example.net'), DomainAction.system);
  });

  test('所有防护档位合并同名规则取最严，域名设置不能放松严格防护', () {
    for (final mode in NetworkProtection.values) {
      final policy = NetworkPolicy(mode, {
        'CDN.Example.org.': DomainAction.block,
        'cdn.example.org': DomainAction.system,
        'api.example.org': DomainAction.system,
      });
      expect(policy.domains, {'cdn.example.org': DomainAction.block, 'api.example.org': DomainAction.system});
      expect(policy.action('cdn.example.org'), DomainAction.block);
      expect(policy.action('api.example.org'), policy.isStrict ? DomainAction.proxy : DomainAction.system);
    }
    expect(
      () => NetworkPolicy(NetworkProtection.basic, {
        for (var i = 0; i <= maxDomainRules; i++) '$i.example.org': DomainAction.block,
      }),
      throwsFormatException,
    );
  });

  testWidgets('桌面添加和修改只改变草稿，预览随规则更新，应用后返回独立结果', (tester) async {
    const initial = {'*.example.org': DomainAction.proxy};
    late Map<String, DomainAction>? result;
    await _open(tester, initial, (value) => result = value, desktop: true);
    expect(find.widgetWithText(Panel, '自定义网络规则'), findsOneWidget);
    expect(tester.widget<SettingsButton>(find.byType(SettingsButton)).onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'example.org');
    await tester.pump();
    expect(find.text('未匹配自定义规则'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'cdn.example.org');
    await tester.pump();
    expect(find.text('草稿匹配结果 · 仅系统代理'), findsOneWidget);
    await _tap(tester, find.text('添加规则'));
    final domain = find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField));
    await tester.enterText(domain, 'CDN.Example.ORG.');
    await tester.pump();
    await _tap(tester, find.text('跟随系统'));
    await _tap(tester, find.text('添加'));
    expect(find.textContaining('按「仅系统代理」处理'), findsOneWidget);
    await _tap(tester, find.widgetWithText(SettingsRow, 'cdn.example.org'));
    await _tap(tester, find.text('禁止访问'));
    await _tap(tester, find.text('完成'));
    expect(find.text('草稿匹配结果 · 禁止访问'), findsOneWidget);
    await _tap(tester, find.text('应用到草稿'));
    expect(result, {'*.example.org': DomainAction.proxy, 'cdn.example.org': DomainAction.block});
    expect(initial, {'*.example.org': DomainAction.proxy});
  });

  testWidgets('严格防护预览涵盖未命中和跟随系统，删除重叠禁令后恢复仅系统代理', (tester) async {
    const initial = {
      'cdn.example.org': DomainAction.system,
      '*.video.example.org': DomainAction.block,
      'a.video.example.org': DomainAction.system,
    };
    late Map<String, DomainAction>? result;
    await _open(tester, initial, (value) => result = value, mode: NetworkProtection.strict);
    expect(find.text('严格防护下按「仅系统代理」处理'), findsOneWidget);
    expect(find.textContaining('按「禁止访问」处理'), findsOneWidget);
    for (final host in ['example.org', 'cdn.example.org']) {
      await tester.enterText(find.byType(TextField), host);
      await tester.pump();
      expect(find.text('严格防护 · 仅系统代理'), findsOneWidget);
    }
    await tester.enterText(find.byType(TextField), 'a.video.example.org');
    await tester.pump();
    expect(find.text('草稿匹配结果 · 禁止访问'), findsOneWidget);
    await _tap(tester, find.byTooltip('删除 *.video.example.org'));
    expect(find.text('严格防护 · 仅系统代理'), findsOneWidget);
    expect(find.text('严格防护下按「仅系统代理」处理'), findsNWidgets(2));
    await _tap(tester, find.text('应用到草稿'));
    expect(result, {'cdn.example.org': DomainAction.system, 'a.video.example.org': DomainAction.system});
  });

  testWidgets('手机窄屏大字下拒绝网址、控制字符、重名，改名后可撤销删除或退出放弃', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final initial = {'example.org': DomainAction.block, 'a.example.org': DomainAction.system};
    late Map<String, DomainAction>? result;
    await _open(tester, initial, (value) => result = value, scale: 2);
    final row = find.widgetWithText(SettingsRow, 'example.org');
    await tester.scrollUntilVisible(row, 160, scrollable: find.byType(Scrollable).first);
    await _tap(tester, row);
    final domain = find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField));
    for (final input in ['https://a.example.org/', 'cdn.example.org\n', 'A.EXAMPLE.ORG.']) {
      await tester.enterText(domain, input);
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '完成')).onPressed, isNull);
    }
    await tester.enterText(domain, 'cdn.example.org');
    await tester.pumpAndSettle();
    await _tap(tester, find.text('完成'));
    await _tap(tester, find.byTooltip('删除 cdn.example.org'));
    expect(find.widgetWithText(SettingsRow, 'cdn.example.org'), findsNothing);
    await _tap(tester, find.text('撤销'));
    expect(find.widgetWithText(SettingsRow, 'cdn.example.org'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(result, isNull);
    expect(initial, {'example.org': DomainAction.block, 'a.example.org': DomainAction.system});
    expect(tester.takeException(), isNull);
  });

  testWidgets('满 128 条时可删不可新增，删除后允许继续添加', (tester) async {
    final initial = {for (var i = 0; i < maxDomainRules; i++) '$i.example.org': DomainAction.block};
    late Map<String, DomainAction>? result;
    await _open(tester, initial, (value) => result = value);
    final add = find.widgetWithText(TextButton, '添加规则');
    expect(tester.widget<TextButton>(add).onPressed, isNull);
    await _tap(tester, find.byTooltip('删除 0.example.org'));
    expect(tester.widget<TextButton>(add).onPressed, isNotNull);
    await _tap(tester, find.text('应用到草稿'));
    expect(result, hasLength(127));
    expect(result, isNot(contains('0.example.org')));
    expect(initial, hasLength(128));
  });
}
