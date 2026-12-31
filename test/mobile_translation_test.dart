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
import 'package:togata/player/caption_project.dart' show TranslationMode;
import 'package:togata/player/translation.dart';
import 'package:togata/ui/theme.dart';

const sample = '''1
00:00:01,000 --> 00:00:04,000
Hello there.

2
00:00:05,000 --> 00:00:07,000
How are you?
''';

class FakeService extends Fake implements CaptionService {
  FakeService(this.profile, this.result);
  @override
  final ApiProfile profile;
  final Completer<List<String>> result;
  bool closed = false;
  int requests = 0;
  @override
  Future<List<String>> translate(List<String> input, {Duration limit = const Duration(seconds: 8)}) {
    requests++;
    return result.future;
  }

  @override
  void close() => closed = true;
}

class ContextService extends Fake implements CaptionService {
  ContextService(this.profile);
  @override
  final ApiProfile profile;
  final analysis = Completer<JsonMap>();
  final guide = Completer<String>();
  final batches = <({JsonMap context, List<String> lines, List<String>? draft})>[];
  bool closed = false;

  @override
  Future<CaptionAnalysis> analyzeCaptions(JsonMap context, List<String> dialogue) async {
    analysis.complete({...context, 'dialogue': dialogue});
    return (guide: await guide.future, joins: <int>{});
  }

  @override
  Future<List<String>> translateCaptions(
    JsonMap context,
    List<String> lines, {
    List<String>? draft,
    Map<String, String>? terms,
  }) async {
    batches.add((context: context, lines: lines, draft: draft));
    return [for (final line in lines) '${draft == null ? '初译' : '校对'} $line'];
  }

  @override
  void close() => closed = true;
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

  Future<MobileCaptions> translatingCaptions(CaptionService Function(ApiProfile) service) async {
    library.profile.translateCaptions = false;
    final entry = api();
    await store.save([entry], entry.id);
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: service,
    );
    addTearDown(captions.dispose);
    await captions.initializeWithEmbedded(const []);
    await captions.addExternal('English', sample, language: 'en');
    captions.update(1500);
    await captions.setTranslationEnabled(true);
    return captions;
  }

  Future<void> openSettings(WidgetTester tester, {bool largeText = false}) async {
    final previousHttp = HttpOverrides.current;
    HttpOverrides.global = OfflineHttp();
    addTearDown(() => HttpOverrides.global = previousHttp);
    tester.view.physicalSize = largeText ? const Size(320, 640) : const Size(450, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        builder: (context, child) => largeText
            ? MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.6)),
                child: child!,
              )
            : child!,
        home: MobileTranslationSettings(library),
      ),
    );
    await waitForWidget(tester, find.text('添加 API 配置'));
    await tester.pumpAndSettle();
  }

  testWidgets('窄屏大字可填写密钥、查看模型并保存配置', (tester) async {
    await openSettings(tester, largeText: true);
    await tester.tap(find.text('添加 API 配置'));
    await tester.pumpAndSettle();

    final scrollable = find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first;
    final key = editorField('API 密钥');
    await tester.scrollUntilVisible(key, 120, scrollable: scrollable);
    await tester.enterText(key, 'new-fixture-key');
    expect(tester.widget<TextField>(key).obscureText, isTrue);
    await tester.tap(find.byTooltip('显示输入的密钥'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(key).obscureText, isFalse);
    await tester.tap(find.byTooltip('隐藏密钥'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(key).obscureText, isTrue);

    final chooseModel = find.byTooltip('选择模型');
    await tester.scrollUntilVisible(chooseModel, 120, scrollable: scrollable);
    await tester.tap(chooseModel);
    await tester.pumpAndSettle();
    final model = providers.first.models[1];
    await tester.tap(find.text(model));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('保存'), 120, scrollable: scrollable);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await waitForWidget(tester, find.textContaining(model));
    await tester.runAsync(store.load);
    expect(store.current?.model, model);
    expect(store.current?.key, 'new-fixture-key');
    expect(tester.takeException(), isNull);
  });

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
    await captions.initializeWithEmbedded(const []);
    await captions.addExternal('English', sample, language: 'en');
    captions.update(1500);
    expect(captions.text, 'Hello there.');
    await captions.setTranslationEnabled(true);
    expect(captions.translating, isFalse);
    expect(captions.text, 'Hello there.');
    expect(captions.status, contains('未配置'));
    captions.update(4500);
    expect(captions.text, isEmpty);
    captions.dispose();
  });

  test('Chinese online captions use the offline cache and keep their timing', () async {
    final track = Caption(label: '简体中文', language: 'zh-Hans', url: 'https://example.org/fixture.srt');
    final folder = await Directory(p.join(profile.path, 'subtitles')).create();
    final path = p.join(folder.path, '${stableId(track.url)}.srt');
    await File(path).writeAsString(sample);
    final film = Film(id: 'fixture', subtitles: [track]);
    final captions = MobileCaptions(library, film, store: store);
    await captions.initializeWithEmbedded(const []);
    expect(captions.selectedTrack, track);
    captions.update(1500);
    expect(captions.text, 'Hello there.');
    captions.dispose();
  });

  test('late translation keeps the visible cue stable and applies the next cue on time', () async {
    final result = Completer<List<String>>();
    late FakeService worker;
    final captions = await translatingCaptions((api) => worker = FakeService(api, result));
    expect(captions.text, 'Hello there.');
    expect(captions.translating, isTrue);
    result.complete(['你好。', '你好吗？']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, 'Hello there.');
    expect(captions.original, isEmpty);
    captions.update(4000);
    expect(captions.text, isEmpty);
    captions.update(4999);
    expect(captions.text, isEmpty);
    captions.update(5000);
    expect(captions.text, '你好吗？');
    expect(captions.original, 'How are you?');
    expect(worker.closed, isTrue);
  });

  testWidgets('手机同片换剪辑保留手选 API，关闭后再次换版不发请求', (tester) async {
    final primary = api();
    final selected = ApiProfile(
      name: '本片配置',
      endpoint: 'https://selected.example.org',
      model: 'test',
      key: 'test-only',
    );
    library.profile.translateCaptions = true;
    await tester.runAsync(() => store.save([primary, selected], primary.id));
    final workers = <FakeService>[];
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (profile) {
        final worker = FakeService(profile, Completer<List<String>>()..complete(['你好', '好吗']));
        workers.add(worker);
        return worker;
      },
    );
    addTearDown(captions.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Builder(
            builder: (context) =>
                TextButton(onPressed: () => captions.chooseApi(context), child: const Text('选择本片 API')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('选择本片 API'));
    await waitForWidget(tester, find.text(selected.name));
    await tester.pumpAndSettle();
    await tester.tap(find.text(selected.name));
    await tester.pumpAndSettle();
    expect(captions.apiName, selected.name);
    await tester.runAsync(() async {
      await captions.setTranslationEnabled(true);
      captions.changeCut();
      await captions.addExternal('English', sample, language: 'en');
      captions.update(1500);
      expect(workers.single.profile.id, selected.id);
      expect(workers.single.requests, 1);
      await captions.setTranslationEnabled(false);
      captions.changeCut();
      await captions.addExternal('English', sample, language: 'en');
      captions.update(1500);
      expect(captions.translationEnabled, isFalse);
      expect(workers, hasLength(1));
      expect(workers.single.requests, 1);
    });
  });

  test('opening translation without a track starts on import and primes the initial subtitle', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final result = Completer<List<String>>();
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (profile) => FakeService(profile, result),
    );
    addTearDown(captions.dispose);
    await captions.setTranslationEnabled(true);
    expect(captions.translationEnabled, isTrue);
    expect(captions.translating, isFalse);
    captions.update(1500, paused: true);
    await captions.addExternal('fixture.srt', sample);
    expect(captions.translating, isTrue);
    final lead = captions.waitForLead();
    result.complete(['你好。', '你好吗？']);
    await lead;
    expect(captions.text, '你好');
    captions.update(1600);
    expect(captions.text, '你好');
    expect(captions.original, 'Hello there.');
    await captions.setTranslationEnabled(false);
    expect(captions.text, 'Hello there.');
    expect(captions.original, isEmpty);
    await captions.select(captions.selectedTrack);
    expect(captions.translating, isFalse);
  });

  test('embedded lookahead primes translation but native visibility uses the delayed media clock', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final result = Completer<List<String>>();
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (profile) => FakeService(profile, result),
    );
    addTearDown(captions.dispose);
    await captions.setTranslationEnabled(true);
    await captions.selectEmbedded(translate: false, image: true);
    expect(captions.translating, isFalse);
    await captions.selectEmbedded(translate: false);
    captions.delayMs = 500;
    final cue = parseMobileCaptions(sample).first;
    captions.prefetchEmbedded([cue]);
    result.complete(['你好。']);
    await captions.waitForLead();
    captions.update(1500);
    expect(captions.text, isEmpty);
    captions.updateEmbedded(cue.text, cue.start, cue.end);
    expect(captions.text, '你好');
    expect(captions.original, cue.text);
    captions.update(4500);
    expect(captions.text, isEmpty);
    expect(captions.original, isEmpty);
  });

  test('late translation is ignored after changing track', () async {
    final result = Completer<List<String>>();
    late FakeService worker;
    final captions = await translatingCaptions((api) => worker = FakeService(api, result));
    await captions.select(null);
    expect(worker.closed, isTrue);
    result.complete(['你好。', '你好吗？']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, isEmpty);
    expect(captions.translationEnabled, isTrue);
  });

  test('seek cancels the old batch and translates the new position', () async {
    final first = Completer<List<String>>(), second = Completer<List<String>>();
    final workers = <FakeService>[];
    final captions = await translatingCaptions((api) {
      final worker = FakeService(api, workers.isEmpty ? first : second);
      workers.add(worker);
      return worker;
    });
    captions.update(5500, seeking: true);
    expect(workers.length, 2);
    expect(workers.first.closed, isTrue);
    second.complete(['你好吗？']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, 'How are you?');
    first.complete(['过期内容', '过期内容']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, 'How are you?');
    captions.update(4600, seeking: true);
    captions.update(5500);
    expect(captions.text, '你好吗？');
  });

  test(
    'switching a running quick batch to smart sends episode information and surrounding dialogue',
    () async {
      final entry = api();
      await store.save([entry], entry.id);
      final quick = FakeService(entry, Completer<List<String>>());
      final smart = ContextService(entry);
      final captions = MobileCaptions(
        library,
        Film(id: 'episode:fixture.2', title: 'Fixture · 第2集'),
        episodeRef: () => (imdb: 'tt1234567', season: 1, episode: 2),
        store: store,
        service: (_) => quick.closed ? smart : quick,
      );
      addTearDown(captions.dispose);
      await captions.addExternal('fixture.srt', sample);
      captions.update(5500);
      await captions.setTranslationEnabled(true);
      expect(captions.mode, TranslationMode.quick);

      captions.setMode(TranslationMode.smart);
      await Future<void>.delayed(Duration.zero);
      expect(quick.closed, isTrue);
      final batch = smart.batches.single;
      expect(batch.lines, ['How are you?']);
      expect(batch.context['film'], containsPair('imdb', 'tt1234567'));
      expect(batch.context['film'], containsPair('episode', 2));
      expect(batch.context['before'], [containsPair('text', 'Hello there.')]);
      expect(captions.text, '初译 How are you?');
      expect(captions.original, 'How are you?');
      quick.result.complete(['过期译文']);
      await Future<void>.delayed(Duration.zero);
      expect(captions.text, '初译 How are you?');
      captions.update(4700, seeking: true);
      captions.update(5500);
      expect(captions.text, '初译 How are you?');
    },
  );

  test('智能预读先翻开头三句，复用服务分批补齐近期对白，内封原文随本句更新', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final clients = <ContextService>[];
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (profile) {
        final client = ContextService(profile);
        clients.add(client);
        return client;
      },
    );
    addTearDown(captions.dispose);
    captions.setMode(TranslationMode.smart);
    await captions.selectEmbedded(translate: true);
    final cues = [
      for (final second in [1, 3, 5, 9, 16, 23, 32, 40])
        (start: second * 1000, end: second * 1000 + 1500, text: 'Line $second'),
    ];
    captions.prefetchEmbedded(cues);
    captions.update(1100);
    captions.updateEmbedded('Line 1', 1000, 2500);
    expect(captions.text, 'Line 1');
    expect(captions.original, isEmpty);
    captions.update(3100);
    captions.updateEmbedded('Line 3', 3000, 4500);
    expect(captions.text, 'Line 3');
    await Future<void>.delayed(Duration.zero);
    final client = clients.single;
    expect(client.batches.map((b) => b.lines), [
      ['Line 1', 'Line 3', 'Line 5'],
      ['Line 9', 'Line 16', 'Line 23', 'Line 32'],
    ]);
    expect(captions.text, '初译 Line 3');
    expect(captions.original, 'Line 3');
    captions.update(4500);
    expect(captions.text, isEmpty);
    expect(captions.original, isEmpty);
    expect(client.closed, isFalse);
    await captions.setTranslationEnabled(false);
    expect(client.closed, isTrue);
  });

  test('full refinement reads the complete track, survives a seek, and produces timed SRT', () async {
    final entry = api();
    await store.save([entry], entry.id);
    library.profile.translateCaptions = true;
    final service = ContextService(entry);
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture', title: 'Fixture', imdb: 'tt1234567'),
      store: store,
      service: (_) => service,
    );
    addTearDown(captions.dispose);
    final finished = Completer<File>();
    captions.addListener(() {
      if (captions.output case final file? when !finished.isCompleted) finished.complete(file);
    });
    captions.setMode(TranslationMode.full);
    captions.update(1500);
    await captions.addExternal('fixture.en.srt', sample);
    final analysis = await service.analysis.future;
    expect(analysis['dialogue'], ['Hello there.', 'How are you?']);
    expect(analysis['film'], containsPair('imdb', 'tt1234567'));
    expect(captions.refining, isTrue);
    captions.update(5500);
    expect(service.closed, isFalse);
    service.guide.complete('保持称谓一致');

    final output = await finished.future;
    expect(captions.refining, isFalse);
    expect(service.batches.last.draft, ['初译 Hello there.', '初译 How are you?']);
    expect(captions.text, 'How are you?');
    captions.update(4700, seeking: true);
    captions.update(5500);
    expect(captions.text, '校对 How are you?');
    expect(captions.original, 'How are you?');
    final result = parseMobileCaptions(await output.readAsString());
    expect(result, [
      (start: 1000, end: 4000, text: '校对 Hello there.'),
      (start: 5000, end: 7000, text: '校对 How are you?'),
    ]);
  });

  test('cold start resolves episode metadata from the bundled index before reading the track', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final service = ContextService(entry);
    final captions = MobileCaptions(
      library,
      Film(id: 'episode:CCEADE9413D9547F7FE929F0-101175.2', title: '样片 · 第2集'),
      store: store,
      service: (_) => service,
    );
    addTearDown(captions.dispose);
    captions.setMode(TranslationMode.full);
    await captions.addExternal('sample.srt', sample);
    await captions.setTranslationEnabled(true);
    final film = (await service.analysis.future)['film'] as JsonMap;
    expect(film['imdb'], 'tt0375355');
    expect(film['season'], 2);
    expect(film['episode'], 2);
    await captions.setTranslationEnabled(false);
    service.guide.complete('cancelled');
    expect(service.closed, isTrue);
  });

  test('changing subtitle tracks cancels full refinement before translation', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final service = ContextService(entry);
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (_) => service,
    );
    addTearDown(captions.dispose);
    captions.setMode(TranslationMode.full);
    await captions.addExternal('fixture.srt', sample);
    await captions.setTranslationEnabled(true);
    await service.analysis.future;
    await captions.selectEmbedded(translate: false);
    service.guide.complete('已取消的结果');
    await Future<void>.delayed(Duration.zero);
    expect(service.closed, isTrue);
    expect(service.batches, isEmpty);
    expect(captions.output, isNull);
    expect(captions.translating, isFalse);
  });

  test('full refinement explains the embedded track limit and can switch to smart', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final service = ContextService(entry);
    final captions = MobileCaptions(
      library,
      Film(id: 'fixture'),
      store: store,
      service: (_) => service,
    );
    addTearDown(captions.dispose);
    captions.setMode(TranslationMode.full);
    await captions.selectEmbedded(translate: true);
    captions.update(1500);
    captions.updateEmbedded('Hello there.', 1000, 4000);
    expect(captions.text, 'Hello there.');
    expect(captions.translating, isFalse);
    expect(captions.status, contains('导入完整字幕'));
    expect(service.analysis.isCompleted, isFalse);

    captions.setMode(TranslationMode.smart);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, '初译 Hello there.');
  });

  test('关闭翻译后旧批次才返回格式错误，不再重发或覆盖字幕状态', () async {
    final result = Completer<List<String>>();
    late FakeService service;
    final captions = await translatingCaptions((api) => service = FakeService(api, result));
    await captions.setTranslationEnabled(false);
    result.completeError(const CaptionReplyFormatException('格式错误'));
    await Future<void>.delayed(Duration.zero);
    expect(service.requests, 1);
    expect(captions.translating, isFalse);
    expect(captions.text, 'Hello there.');
    expect(captions.status, isEmpty);
  });

  test('failure restores original until manual retry without disclosing the exception', () async {
    final result = Completer<List<String>>(), retried = Completer<List<String>>();
    final workers = <FakeService>[];
    final captions = await translatingCaptions((api) {
      final worker = FakeService(api, workers.isEmpty ? result : retried);
      workers.add(worker);
      return worker;
    });
    expect(captions.text, 'Hello there.');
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
    await captions.setTranslationEnabled(false);
    await captions.setTranslationEnabled(true);
    expect(captions.text, 'Hello there.');
    expect(captions.translating, isTrue);
    expect(workers.length, 2);
    retried.complete(['你好。', '你好吗？']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, 'Hello there.');
    captions.update(900, seeking: true);
    captions.update(1500);
    expect(captions.text, '你好');
  });

  test('timeout returns to original and an old failure cannot override a seek', () async {
    final old = Completer<List<String>>(), current = Completer<List<String>>();
    final workers = <FakeService>[];
    final captions = await translatingCaptions((api) {
      final worker = FakeService(api, workers.isEmpty ? old : current);
      workers.add(worker);
      return worker;
    });
    captions.update(5500);
    old.completeError(TimeoutException('fixture-key-123'));
    await Future<void>.delayed(Duration.zero);
    expect(captions.translating, isTrue);
    expect(captions.text, 'How are you?');
    current.completeError(TimeoutException('fixture-key-123'));
    await Future<void>.delayed(Duration.zero);
    expect(captions.translating, isFalse);
    expect(captions.text, 'How are you?');
    expect(captions.status, contains('重试'));
    expect(captions.status, isNot(contains('fixture-key-123')));
  });

  test('unreadable vault falls back to original without replacing the file', () async {
    final entry = api();
    await store.save([entry], entry.id);
    final before = await File(library.paths.secrets).readAsBytes();
    failDecrypt = true;
    final captions = MobileCaptions(library, Film(id: 'fixture'), store: store);
    await captions.initializeWithEmbedded(const []);
    await captions.addExternal('English', sample, language: 'en');
    captions.update(1500);
    await captions.setTranslationEnabled(true);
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
    await captions.initializeWithEmbedded(const []);
    await captions.addExternal('movie.en.srt', sample);
    expect(captions.translating, isTrue);
    expect(captions.text, isEmpty);
    result.complete(['你好。', '你好吗？']);
    await Future<void>.delayed(Duration.zero);
    captions.update(1500);
    expect(captions.text, '你好');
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
    await captions.initializeWithEmbedded(const []);
    await captions.addExternal('movie.srt', sample);
    captions.update(1500);
    expect(captions.translating, isFalse);
    expect(captions.text, 'Hello there.');
    captions.update(0, seeking: true);
    await captions.addExternal('movie.srt', '''1
00:00:01,000 --> 00:00:04,000
What are you doing and where are we going to go with the others?
''');
    expect(captions.translating, isTrue);
    result.complete(['你在做什么？']);
    await Future<void>.delayed(Duration.zero);
    expect(captions.text, isEmpty);
    captions.update(1000);
    expect(captions.text, '你在做什么？');
    captions.dispose();
  });
}
