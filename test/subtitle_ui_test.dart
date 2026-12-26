import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/player/translation.dart';
import 'package:togata/ui/api.dart';
import 'package:togata/ui/theme.dart';

class _Vault extends Fake implements Vault {
  @override
  List<ApiProfile> profiles = [
    ApiProfile(
      name: '电影字幕',
      endpoint: 'https://api.openai.com/v1',
      model: 'gpt-4.1-mini',
      key: 'test-key',
      enabled: true,
    ),
  ];
  @override
  String currentId = '';

  @override
  void load() {}

  @override
  Future<void> save(List<ApiProfile> items, String selected) async {
    profiles = items;
    currentId = selected;
  }
}

Future<_Vault> _openProfile(WidgetTester tester, {Size size = const Size(1000, 700)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final vault = _Vault();
  await tester.pumpWidget(
    MaterialApp(
      theme: magazineTheme(false),
      home: Scaffold(
        body: Builder(
          builder: (context) =>
              TextButton(onPressed: () => showApiSettings(context, vault), child: const Text('打开设置')),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开设置'));
  await tester.pumpAndSettle();
  expect(find.textContaining('未启用 API 时显示原字幕'), findsOneWidget);
  await tester.tap(find.text('电影字幕'));
  await tester.pumpAndSettle();
  return vault;
}

void main() {
  testWidgets('关闭文字字幕翻译后保存默认配置', (tester) async {
    final vault = await _openProfile(tester);
    expect(find.text('对文字字幕使用 API 翻译'), findsOneWidget);
    await tester.tap(find.text('对文字字幕使用 API 翻译'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存并设为默认'));
    await tester.pumpAndSettle();
    expect(vault.profiles.single.enabled, isFalse);
    expect(vault.currentId, vault.profiles.single.id);
  });
  testWidgets('供应商和模型菜单跟随触发控件并保留筛选及自定义', (tester) async {
    await _openProfile(tester);
    final provider = find.ancestor(of: find.text('模型供应商'), matching: find.byType(ActionRow)).first;
    await tester.ensureVisible(provider);
    final providerBounds = tester.getRect(provider);
    await tester.tap(provider);
    await tester.pumpAndSettle();
    final deepSeek = find.text('DeepSeek');
    expect(deepSeek, findsOneWidget);
    final choiceBounds = tester.getRect(deepSeek);
    expect(choiceBounds.left, greaterThanOrEqualTo(0));
    expect(choiceBounds.right, lessThanOrEqualTo(1000));
    expect(choiceBounds.top >= providerBounds.bottom || choiceBounds.bottom <= providerBounds.top, isTrue);
    await tester.tap(deepSeek);
    await tester.pumpAndSettle();
    expect(find.text('DeepSeek'), findsOneWidget);

    final trigger = find.byTooltip('选择模型');
    await tester.ensureVisible(trigger);
    await tester.tap(trigger);
    await tester.pumpAndSettle();
    final search = find.widgetWithText(TextField, '筛选模型 ID');
    expect(search, findsOneWidget);
    await tester.enterText(search, 'v4');
    await tester.pumpAndSettle();
    expect(find.text('deepseek-v4-pro'), findsOneWidget);
    expect(find.widgetWithText(ActionRow, 'deepseek-flash'), findsNothing);
    await tester.tap(find.text('deepseek-v4-pro'));
    await tester.pumpAndSettle();
    expect(find.text('deepseek-v4-pro'), findsOneWidget);
    await tester.tap(trigger);
    await tester.pumpAndSettle();
    await tester.tap(find.text('自定义模型…'));
    await tester.pumpAndSettle();
    final model = find.widgetWithText(TextField, '模型 ID');
    await tester.enterText(model, 'custom-model-id');
    expect(find.text('custom-model-id'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('窗口较矮时模型菜单会向上展开', (tester) async {
    await _openProfile(tester, size: const Size(800, 450));
    final trigger = find.byTooltip('选择模型');
    await Scrollable.ensureVisible(tester.element(trigger), alignment: 1);
    await tester.pumpAndSettle();
    final triggerBounds = tester.getRect(trigger);
    await tester.tap(trigger);
    await tester.pumpAndSettle();
    final menuTitle = find.text('选择模型');
    expect(menuTitle, findsOneWidget);
    final menuBounds = tester.getRect(menuTitle);
    expect(menuBounds.top, greaterThanOrEqualTo(0));
    expect(menuBounds.bottom, lessThan(triggerBounds.top));
    expect(tester.takeException(), isNull);
  });
}
