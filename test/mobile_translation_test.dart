import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/translation.dart';
import 'package:togata/player/translation.dart';

const sample = '''1
00:00:01,000 --> 00:00:04,000
Hello there.

2
00:00:05,000 --> 00:00:07,000
How are you?
''';

class FakeService extends CaptionService {
  FakeService(super.profile, this.result);
  final Completer<List<String>> result;
  bool closed = false;
  @override
  Future<List<String>> translate(List<String> input, {Duration limit = const Duration(seconds: 8)}) =>
      result.future;
  @override
  void close() {
    closed = true;
    super.close();
  }
}

class ReadOnlySecretsChannel extends MethodChannel {
  ReadOnlySecretsChannel() : super('test/read-only-secrets');

  bool failDecrypt = false;
  Uint8List? returned;

  @override
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) async {
    if (method != 'decrypt' || failDecrypt) throw PlatformException(code: 'vault');
    final encrypted = arguments as Uint8List;
    final plain = Uint8List.fromList(base64Decode(utf8.decode(encrypted))).asUnmodifiableView();
    returned = plain;
    return plain as T;
  }
}

class OfflineHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('Network is disabled in this test');
}

Finder editorField(String label) =>
    find.byWidgetPredicate((widget) => widget is TextField && widget.decoration?.labelText == label);

String fieldValue(WidgetTester tester, String label) =>
    tester.widget<TextField>(editorField(label)).controller!.text;

Future<void> waitForWidget(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(finder, findsWidgets);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.togata.next/secrets');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory profile;
  late MobileLibrary library;
  late MobileTranslationStore store;
  var failDecrypt = false;
  setUp(() async {
    profile = await Directory.systemTemp.createTemp('togata-mobile-translation-');
    messenger.setMockMethodCallHandler(channel, (call) async {
      final bytes = call.arguments as Uint8List;
      if (call.method == 'encrypt') return Uint8List.fromList(utf8.encode(base64Encode(bytes)));
      if (call.method == 'decrypt' && !failDecrypt)
        return Uint8List.fromList(base64Decode(utf8.decode(bytes)));
      throw PlatformException(code: 'vault');
    });
    library = await MobileLibrary.open(p.absolute('content'), profile.path);
    store = MobileTranslationStore(library.paths, channel: channel);
  });
  tearDown(() async {
    failDecrypt = false;
    await library.shutdown();
    await profile.delete(recursive: true);
    messenger.setMockMethodCallHandler(channel, null);
  });
  ApiProfile api({bool enabled = true}) => ApiProfile(
    name: 'Fixture',
    endpoint: 'https://example.org/v1',
    model: 'fixture-model',
    key: 'fixture-key-123',
    enabled: enabled,
    id: 'fixture',
  );

  Future<void> openSettings(WidgetTester tester) async {
    final previousHttp = HttpOverrides.current;
    HttpOverrides.global = OfflineHttp();
    addTearDown(() => HttpOverrides.global = previousHttp);
    tester.view.physicalSize = const Size(450, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(home: MobileTranslationSettings(library)));
    await waitForWidget(tester, find.text('添加 API 配置'));
    await tester.pumpAndSettle();
  }

  testWidgets('new API editor presets, model search, manual model and provider secret reset', (tester) async {
    await openSettings(tester);
    await tester.tap(find.text('添加 API 配置'));
    await tester.pumpAndSettle();
    expect(fieldValue(tester, '配置名称'), providers.first.name);
    expect(fieldValue(tester, 'HTTPS 服务地址'), providers.first.endpoint);
    expect(fieldValue(tester, '模型 ID'), providers.first.models.first);

    await tester.tap(find.byTooltip('选择模型'));
    await tester.pumpAndSettle();
    final second = providers.first.models[1];
    await tester.enterText(find.widgetWithText(TextField, '筛选模型 ID'), second);
    await tester.pumpAndSettle();
    await tester.tap(find.text(second).last);
    await tester.pumpAndSettle();
    expect(fieldValue(tester, '模型 ID'), second);
    await tester.enterText(editorField('模型 ID'), 'manual-model-id');
    expect(fieldValue(tester, '模型 ID'), 'manual-model-id');

    await tester.enterText(editorField('API 密钥'), 'temporary-fixture-key');
    await tester.tap(find.text('服务商预设'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(providers[1].name).last);
    await tester.pumpAndSettle();
    expect(fieldValue(tester, 'HTTPS 服务地址'), providers[1].endpoint);
    expect(fieldValue(tester, '模型 ID'), providers[1].models.first);
    expect(fieldValue(tester, 'API 密钥'), isEmpty);

    await tester.enterText(editorField('API 密钥'), 'temporary-fixture-key');
    await tester.tap(find.text('服务商预设'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('自定义').last, 300, scrollable: find.byType(Scrollable).last);
    await tester.tap(find.text('自定义').last);
    await tester.pumpAndSettle();
    expect(fieldValue(tester, 'HTTPS 服务地址'), isEmpty);
    expect(fieldValue(tester, '模型 ID'), isEmpty);
    expect(fieldValue(tester, 'API 密钥'), isEmpty);

    await tester.enterText(editorField('API 密钥'), 'temporary-fixture-key');
    await tester.enterText(editorField('HTTPS 服务地址'), 'https://other.example/v1');
    expect(fieldValue(tester, 'API 密钥'), isEmpty);
  });

  testWidgets('editing restores profile fields and a changed address cannot reuse its key', (tester) async {
    final entry = ApiProfile(
      name: 'Fixture',
      endpoint: providers.first.endpoint,
      model: providers.first.models[1],
      key: 'old-fixture-key-123',
      enabled: true,
      id: 'fixture',
    );
    await tester.runAsync(() => store.save([entry], entry.id));
    await openSettings(tester);
    await tester.tap(find.text('Fixture'));
    await tester.pumpAndSettle();
    expect(fieldValue(tester, '配置名称'), entry.name);
    expect(fieldValue(tester, 'HTTPS 服务地址'), entry.endpoint);
    expect(fieldValue(tester, '模型 ID'), entry.model);
    expect(fieldValue(tester, 'API 密钥'), isEmpty);

    await tester.enterText(editorField('模型 ID'), 'manual-edited-model');
    await tester.ensureVisible(find.text('保存'));
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await waitForWidget(tester, find.textContaining('manual-edited-model'));
    final sameAddress = MobileTranslationStore(library.paths, channel: channel);
    await tester.runAsync(sameAddress.load);
    expect(sameAddress.current?.key, entry.key);
    expect(sameAddress.current?.model, 'manual-edited-model');
    await tester.tap(find.text('Fixture'));
    await tester.pumpAndSettle();

    await tester.enterText(editorField('HTTPS 服务地址'), 'https://other.example/v1');
    await tester.ensureVisible(find.text('保存'));
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(editorField('API 密钥'), findsOneWidget);
    expect(fieldValue(tester, 'API 密钥'), isEmpty);
    await tester.enterText(editorField('API 密钥'), 'replacement-fixture-key');
    await tester.ensureVisible(find.text('保存'));
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await waitForWidget(tester, find.textContaining('other.example'));
    final loaded = MobileTranslationStore(library.paths, channel: channel);
    await tester.runAsync(loaded.load);
    expect(loaded.current?.endpoint, 'https://other.example/v1');
    expect(loaded.current?.key, 'replacement-fixture-key');
    expect(loaded.current?.key, isNot(entry.key));
  });

  test('read-only channel bytes load successfully and decrypt failures retain existing data', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final before = await File(library.paths.secrets).readAsBytes();
    final readOnly = ReadOnlySecretsChannel();
    final loaded = MobileTranslationStore(library.paths, channel: readOnly);

    await loaded.load();
    expect(loaded.current?.id, entry.id);
    expect(loaded.current?.key, entry.key);
    expect(readOnly.returned, isNotNull);
    expect(() => readOnly.returned![0] = 0, throwsUnsupportedError);

    readOnly.failDecrypt = true;
    await expectLater(loaded.load(), throwsA(isA<PlatformException>()));
    expect(loaded.current?.id, entry.id);
    expect(loaded.current?.key, entry.key);
    expect(await File(library.paths.secrets).readAsBytes(), before);
  });

  testWidgets('adding an automatically named provider keeps the enabled current profile', (tester) async {
    final entry = ApiProfile(
      name: 'OpenAI',
      endpoint: providers.first.endpoint,
      model: providers.first.models.first,
      key: 'old-fixture-key-123',
      enabled: true,
      id: 'openai',
    );
    await tester.runAsync(() => store.save([entry], entry.id));
    await openSettings(tester);
    expect(find.text('OpenAI'), findsOneWidget);
    expect(find.textContaining('无法读取加密配置'), findsNothing);
    expect(
      tester
          .widget<FilledButton>(
            find.ancestor(of: find.text('添加 API 配置'), matching: find.bySubtype<FilledButton>()),
          )
          .onPressed,
      isNotNull,
    );

    await tester.tap(find.text('添加 API 配置'));
    await tester.pumpAndSettle();
    expect(fieldValue(tester, '配置名称'), 'OpenAI 2');
    await tester.enterText(editorField('API 密钥'), 'second-fixture-key-456');
    await tester.ensureVisible(find.text('保存'));
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await waitForWidget(tester, find.text('OpenAI 2'));

    final loaded = MobileTranslationStore(library.paths, channel: channel);
    await tester.runAsync(loaded.load);
    expect(loaded.profiles.map((profile) => profile.name), ['OpenAI', 'OpenAI 2']);
    expect(loaded.currentId, entry.id);
    expect(loaded.current?.enabled, isTrue);
    expect(loaded.profiles.last.enabled, isFalse);
    expect(loaded.profiles.first.key, entry.key);
    expect(loaded.profiles.last.key, 'second-fixture-key-456');
  });

  testWidgets('duplicate names stay in editor and preserve the existing profile', (tester) async {
    final entry = ApiProfile(
      name: 'OpenAI',
      endpoint: providers.first.endpoint,
      model: providers.first.models.first,
      key: 'old-fixture-key-123',
      enabled: true,
      id: 'openai',
    );
    await tester.runAsync(() => store.save([entry], entry.id));
    final before = await tester.runAsync(() => File(library.paths.secrets).readAsBytes());
    await openSettings(tester);
    await tester.tap(find.text('添加 API 配置'));
    await tester.pumpAndSettle();
    await tester.enterText(editorField('配置名称'), 'openai');
    await tester.enterText(editorField('API 密钥'), 'second-fixture-key-456');
    await tester.ensureVisible(find.text('保存'));
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(editorField('配置名称'), findsOneWidget);
    expect(fieldValue(tester, '配置名称'), 'openai');
    expect(find.text('配置名称已存在，请换个名称。'), findsOneWidget);
    expect(await tester.runAsync(() => File(library.paths.secrets).readAsBytes()), before);
    final loaded = MobileTranslationStore(library.paths, channel: channel);
    await tester.runAsync(loaded.load);
    expect(loaded.profiles.map((profile) => profile.name), ['OpenAI']);
    expect(loaded.currentId, entry.id);
    expect(loaded.current?.key, entry.key);
  });

  testWidgets('a genuine decrypt failure disables adding until retry succeeds', (tester) async {
    final entry = ApiProfile(
      name: 'OpenAI',
      endpoint: providers.first.endpoint,
      model: providers.first.models.first,
      key: 'old-fixture-key-123',
      enabled: true,
      id: 'openai',
    );
    await tester.runAsync(() => store.save([entry], entry.id));
    final before = await tester.runAsync(() => File(library.paths.secrets).readAsBytes());
    failDecrypt = true;
    await openSettings(tester);
    expect(find.textContaining('无法读取加密配置'), findsOneWidget);
    expect(find.text('重试读取'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.ancestor(of: find.text('添加 API 配置'), matching: find.bySubtype<FilledButton>()),
          )
          .onPressed,
      isNull,
    );
    expect(await tester.runAsync(() => File(library.paths.secrets).readAsBytes()), before);

    failDecrypt = false;
    await tester.tap(find.text('重试读取'));
    await tester.pump();
    await waitForWidget(tester, find.text('OpenAI'));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法读取加密配置'), findsNothing);
    expect(
      tester
          .widget<FilledButton>(
            find.ancestor(of: find.text('添加 API 配置'), matching: find.bySubtype<FilledButton>()),
          )
          .onPressed,
      isNotNull,
    );
    expect(await tester.runAsync(() => File(library.paths.secrets).readAsBytes()), before);
  });

  test('SRT and VTT timeline, overlap and malformed inputs', () {
    final cues = parseMobileCaptions(sample);
    expect(cues.map((c) => c.start), [1000, 5000]);
    expect(cues.first.end, 4000);
    final vtt = parseMobileCaptions('WEBVTT\n\n00:01.200 --> 00:02.300 align:start\n<i>Hi</i>\n');
    expect(vtt.single, (start: 1200, end: 2300, text: 'Hi'));
    expect(() => parseMobileCaptions('bad'), throwsFormatException);
    expect(() => parseMobileCaptions('x\x00y'), throwsFormatException);
  });

  test('store uses vault channel and restores selected profile', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final disk = await File(library.paths.secrets).readAsString();
    // This stub only checks use of the platform bridge, not cryptography.
    expect(disk, isNot(contains(entry.key)));
    final loaded = MobileTranslationStore(library.paths, channel: channel);
    await loaded.load();
    expect(loaded.current?.id, entry.id);
    expect(loaded.current?.key, entry.key);
    expect(loaded.current?.enabled, isTrue);
  });

  test('no configuration keeps original; external text uses timeline', () async {
    final captions = MobileCaptions(library, Film(id: 'fixture'), store: store);
    await captions.initialize();
    await captions.addExternal('English', sample, language: 'en');
    captions.update(1500);
    expect(captions.text, 'Hello there.');
    await captions.prepare();
    expect(captions.translating, isFalse);
    expect(captions.text, 'Hello there.');
    expect(captions.status, contains('未配置'));
    captions.update(4500);
    expect(captions.text, isEmpty);
    captions.dispose();
  });

  test('bundled caption file is selected and read from content', () async {
    final film = library.catalog.spotlight.firstWhere((film) => film.id == 'sprite-fright');
    final captions = MobileCaptions(library, film, store: store);
    await captions.initialize();
    expect(captions.selectedTrack?.label, contains('简体中文'));
    final source = await File(library.paths.asset(captions.selectedTrack!.url)).readAsString();
    final cue = parseMobileCaptions(source).first;
    captions.update(cue.start);
    expect(captions.text, contains(cue.text));
    captions.dispose();
  });

  test('translation waits without original flash and preserves batch order', () async {
    library.profile.translateCaptions = false;
    final entry = api();
    await store.save([entry], entry.id);
    final result = Completer<List<String>>();
    late FakeService worker;
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (api) => worker = FakeService(api, result),
    );
    await captions.initialize();
    await captions.addExternal('English', sample, language: 'en');
    captions.update(1500);
    await captions.select(captions.selectedTrack, translate: true);
    expect(captions.text, isEmpty);
    expect(captions.translating, isTrue);
    result.complete(['你好。', '你好吗？']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, '你好。');
    captions.update(5500);
    expect(captions.text, '你好吗？');
    expect(worker.closed, isTrue);
    captions.dispose();
  });

  test('late translation is ignored after changing track or disposal', () async {
    library.profile.translateCaptions = false;
    final entry = api();
    await store.save([entry], entry.id);
    final result = Completer<List<String>>();
    late FakeService worker;
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (api) => worker = FakeService(api, result),
    );
    await captions.initialize();
    await captions.addExternal('English', sample, language: 'en');
    captions.update(1500);
    await captions.select(captions.selectedTrack, translate: true);
    await captions.select(captions.selectedTrack);
    expect(worker.closed, isTrue);
    result.complete(['你好。', '你好吗？']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, 'Hello there.');
    captions.dispose();
  });

  test('seek cancels the old batch and translates the new position', () async {
    library.profile.translateCaptions = false;
    final entry = api();
    await store.save([entry], entry.id);
    final first = Completer<List<String>>(), second = Completer<List<String>>();
    final workers = <FakeService>[];
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (api) {
        final worker = FakeService(api, workers.isEmpty ? first : second);
        workers.add(worker);
        return worker;
      },
    );
    await captions.initialize();
    await captions.addExternal('English', sample, language: 'en');
    captions.update(1500);
    await captions.select(captions.selectedTrack, translate: true);
    captions.update(5500);
    expect(workers.length, 2);
    expect(workers.first.closed, isTrue);
    second.complete(['你好吗？']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, '你好吗？');
    first.complete(['过期内容', '过期内容']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, '你好吗？');
    captions.dispose();
  });

  test('failure restores original until manual retry without disclosing the exception', () async {
    library.profile.translateCaptions = false;
    final entry = api();
    await store.save([entry], entry.id);
    final result = Completer<List<String>>(), retried = Completer<List<String>>();
    final workers = <FakeService>[];
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (api) {
        final worker = FakeService(api, workers.isEmpty ? result : retried);
        workers.add(worker);
        return worker;
      },
    );
    await captions.initialize();
    await captions.addExternal('English', sample, language: 'en');
    captions.update(1500);
    await captions.select(captions.selectedTrack, translate: true);
    expect(captions.text, isEmpty);
    result.completeError(Exception('fixture-key-123'));
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, 'Hello there.');
    expect(captions.translating, isFalse);
    expect(captions.status, contains('失败'));
    expect(captions.status, contains('重试'));
    expect(captions.status, isNot(contains('fixture-key-123')));
    captions.update(5500);
    captions.update(1500);
    expect(captions.text, 'Hello there.');
    expect(workers.length, 1);
    await captions.prepare();
    expect(captions.text, isEmpty);
    expect(captions.translating, isTrue);
    expect(workers.length, 2);
    retried.complete(['你好。', '你好吗？']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, '你好。');
    captions.dispose();
  });

  test('timeout returns to original and an old failure cannot override a seek', () async {
    library.profile.translateCaptions = false;
    final entry = api();
    await store.save([entry], entry.id);
    final old = Completer<List<String>>(), current = Completer<List<String>>();
    final workers = <FakeService>[];
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (api) {
        final worker = FakeService(api, workers.isEmpty ? old : current);
        workers.add(worker);
        return worker;
      },
    );
    await captions.initialize();
    await captions.addExternal('English', sample, language: 'en');
    captions.update(1500);
    await captions.select(captions.selectedTrack, translate: true);
    captions.update(5500);
    old.completeError(TimeoutException('fixture-key-123'));
    await Future<void>.delayed(Duration.zero);
    expect(captions.translating, isTrue);
    expect(captions.text, isEmpty);
    current.completeError(TimeoutException('fixture-key-123'));
    await Future<void>.delayed(Duration.zero);
    expect(captions.translating, isFalse);
    expect(captions.text, 'How are you?');
    expect(captions.status, contains('重试'));
    expect(captions.status, isNot(contains('fixture-key-123')));
    captions.dispose();
  });

  test('unreadable vault falls back to original without replacing the file', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final before = await File(library.paths.secrets).readAsBytes();
    failDecrypt = true;
    final captions = MobileCaptions(library, Film(id: 'fixture'), store: store);
    await captions.initialize();
    await captions.addExternal('English', sample, language: 'en');
    captions.update(1500);
    await captions.prepare();
    expect(captions.text, 'Hello there.');
    expect(captions.translating, isFalse);
    expect(await File(library.paths.secrets).readAsBytes(), before);
    captions.dispose();
  });

  test('English external filename automatically pretranslates only with enabled settings', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final result = Completer<List<String>>();
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (api) => FakeService(api, result),
    );
    await captions.initialize();
    await captions.addExternal('movie.en.srt', sample);
    captions.update(1500);
    expect(captions.translating, isTrue);
    expect(captions.text, isEmpty);
    result.complete(['你好。', '你好吗？']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, '你好。');
    captions.dispose();
  });

  test('untagged English text inference stays conservative for ambiguous samples', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final result = Completer<List<String>>();
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (api) => FakeService(api, result),
    );
    await captions.initialize();
    await captions.addExternal('movie.srt', sample);
    captions.update(1500);
    expect(captions.translating, isFalse);
    expect(captions.text, 'Hello there.');
    await captions.addExternal('movie.srt', '''1
00:00:01,000 --> 00:00:04,000
What are you doing and where are we going to go with the others?
''');
    expect(captions.translating, isTrue);
    result.complete(['你在做什么？']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, '你在做什么？');
    captions.dispose();
  });
}
