import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/translation.dart';
import 'package:togata/player/translation.dart';
import 'package:togata/profile.dart';

const _srt = '''1
00:00:01,000 --> 00:00:03,000
First

2
00:00:02,000 --> 00:00:04,000
Second

3
00:00:30,000 --> 00:00:31,000
Later
''';

const _ass = r'''[Script Info]
Title: Not dialogue
[V4+ Styles]
Format: Name, Fontname, Fontsize
[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Comment: 0,0:00:00.00,0:00:09.00,Default,,0,0,0,,Hidden
Dialogue: 0,0:00:01.23,0:00:03.40,Default,,0,0,0,,{\i1}First, second{\i0}\NLast\hline
Dialogue: 0,0:00:03.40,0:00:04.00,Default,,0,0,0,,{\p1}m 0 0 l 10 20{\p0}Hello
Dialogue: 0,0:00:03.40,0:00:04.00,Default,,0,0,0,,{\p1}m 0 0 l 10 20
[Fonts]
Dialogue: 0,0:00:00.00,0:00:09.00,Default,,0,0,0,,Hidden
''';

const _key = 'synthetic-fixture-only';
ApiProfile _profile(String id, {bool enabled = true}) => ApiProfile(
  name: 'Profile $id',
  id: id,
  endpoint: 'https://service.invalid/v1',
  model: 'fixture-model',
  key: _key,
  enabled: enabled,
);

class _Library extends Fake implements MobileLibrary {
  @override
  final paths = Paths(p.absolute('_work/ultra-subs'), p.absolute('_work/ultra-subs/empty-profile'));
  @override
  late final profile = Profile(paths);
}

class _Store extends MobileTranslationStore {
  _Store(super.paths) {
    profiles = [_profile('one'), _profile('two')];
    currentId = 'one';
  }
  Completer<void>? loading;
  bool fail = false;
  int loads = 0;
  @override
  Future<void> load() async {
    loads++;
    await loading?.future;
    if (fail) throw StateError(_key);
  }

  @override
  Future<void> save(List<ApiProfile> entries, String selected) async => throw StateError('Unexpected write');
}

class _Client extends Fake implements CaptionService {
  _Client(this.profile);
  @override
  final ApiProfile profile;
  final result = Completer<List<String>>();
  late final List<String> lines;
  bool closed = false;
  @override
  Future<List<String>> translate(List<String> input, {Duration limit = const Duration(seconds: 8)}) {
    lines = input;
    return result.future;
  }

  @override
  void close() => closed = true;
}

Future<void> _flush() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Library library;
  late _Store store;
  late MobileCaptions captions;
  late List<_Client> calls;

  MobileCaptions create([List<Caption> files = const []]) {
    final value = MobileCaptions(
      library,
      Film(id: 'sample', subtitles: files),
      store: store,
      service: (api) {
        final client = _Client(api);
        calls.add(client);
        return client;
      },
    );
    addTearDown(value.dispose);
    return value;
  }

  setUp(() {
    library = _Library();
    store = _Store(library.paths);
    calls = [];
    captions = create();
  });

  test('ASS and SSA keep commas, centiseconds, line breaks and event field order', () {
    expect(parseMobileCaptions('\ufeff$_ass'.replaceAll('\n', '\r\n')), [
      (start: 1230, end: 3400, text: 'First, second\nLast line'),
      (start: 3400, end: 4000, text: 'Hello'),
    ]);
    const ssa = r'''[events]
Format: Marked, End, Start, Style, Text
Dialogue: Marked=0,0:00:04.10,0:00:00.09,Default,One, two\nThree
Dialogue: 0,0:00:05.00,0:00:06.00,Default,Inverted
Dialogue: 0,0:00:06.00,0:65:00.00,Default,Invalid
''';
    expect(parseMobileCaptions(ssa).single, (start: 90, end: 4100, text: 'One, two\nThree'));
  });

  test('SRT and WebVTT exclude notes and malformed, oversized or binary input', () {
    expect(parseMobileCaptions(_srt).map((c) => c.start), [1000, 2000, 30000]);
    const vtt = '''WEBVTT

NOTE ignored
00:00.000 --> 00:02.000
Example

cue-id
00:01.030 --> 00:02.200 align:start
<i>Tom &amp; Q</i>
''';
    expect(parseMobileCaptions(vtt).single, (start: 1030, end: 2200, text: 'Tom & Q'));
    for (final text in [
      '',
      'bad',
      '$_srt\x00',
      '字' * 700000,
      '[Events]\nFormat: Start, End, Text\nDialogue: x,0:00:00.90,No',
      '12345:00:01,000 --> 12345:00:02,000\ninvalid',
    ]) {
      expect(() => parseMobileCaptions(text), throwsFormatException);
    }
  });

  test('embedded and bundled compete before any API call, full Chinese and text win', () async {
    final mixed = create([const Caption(language: 'eng', label: 'English')]);
    final id = await mixed.initializeWithEmbedded([
      {'id': '1', 'label': '#1 · eng'},
      {'id': '2', 'label': '简体中文', 'image': true},
      {'id': '3', 'label': '繁體中文'},
      {'id': '4', 'label': '简体中文 Forced'},
      {'id': '5', 'label': 'zh-Hans #5'},
    ]);
    expect(id, '5');
    expect(mixed.translating, isFalse);
    mixed.update(1234);
    mixed.updateEmbedded('中文', 1000, 2000);
    expect(mixed.text, '中文');
    expect(calls, isEmpty);
  });

  test('auto uses known foreign speech only and honors preference and disabled default', () async {
    const tracks = [
      {'id': '1', 'label': 'eng #1', 'image': true},
      {'id': '2', 'label': '#2 · eng · Commentary'},
      {'id': '3', 'label': '#3 · und'},
      {'id': '4', 'label': 'jpn #4'},
    ];
    expect(await captions.initializeWithEmbedded(tracks), '4');
    expect(captions.translating, isTrue);
    captions.updateEmbedded('Hi', 0, 1000);
    expect(calls.single.profile.id, 'one');
    library.profile.translateCaptions = false;
    store.fail = true;
    final loads = store.loads;
    expect(await captions.initializeWithEmbedded(tracks), '4');
    expect(store.loads, loads);
    expect(calls.single.closed, isTrue);
    expect(captions.translating, isFalse);
    expect(captions.status, isEmpty);
    store.fail = false;
    library.profile.translateCaptions = true;
    store.profiles = [_profile('one', enabled: false), _profile('two')];
    expect(await captions.initializeWithEmbedded(tracks), '4');
    captions.updateEmbedded('Hello', 0, 1000);
    expect(captions.text, 'Hello');
    expect(calls, hasLength(1));
    library.profile.showChineseSubtitles = false;
    expect(await captions.initializeWithEmbedded(tracks), isNull);
    expect(captions.text, isEmpty);
    library.profile.showChineseSubtitles = true;
    expect(await captions.initializeWithEmbedded(tracks.take(3)), isNull);
  });

  test('translation switch, duplicate polls, half-open intervals, cache and stop', () async {
    await captions.selectEmbedded(translate: false);
    captions.update(1000);
    captions.updateEmbedded('Hi', 1000, 2200);
    expect(captions.text, 'Hi');
    await captions.setTranslationEnabled(true);
    captions.prefetchEmbedded([(start: 1000, end: 2200, text: 'Hi')]);
    for (var i = 0; i < 5; i++) {
      captions.update(1100 + i);
      captions.updateEmbedded('Hi', 1000, 2200);
    }
    expect(captions.text, 'Hi');
    expect(calls.single.lines, ['Hi']);
    calls.single.result.complete(['你好']);
    await _flush();
    expect(captions.text, '你好');
    captions.update(2200);
    expect(captions.text, isEmpty);
    captions.updateEmbedded('', 0, 0);
    captions.update(1300);
    captions.updateEmbedded('Hi', 1000, 2200);
    expect(captions.text, '你好');
    expect(calls, hasLength(1));
    await captions.setTranslationEnabled(false);
    expect(captions.text, 'Hi');
    captions.updateEmbedded('', 0, 0);
    expect(captions.text, isEmpty);
  });

  test('out-of-window, untimed and too-long text is never sent', () async {
    await captions.selectEmbedded(translate: true);
    captions.update(30000);
    captions.updateEmbedded('Past', 1000, 3000);
    captions.updateEmbedded('Future', 50001, 51000);
    expect(captions.text, isEmpty);
    expect(calls, isEmpty);
    captions.updateEmbedded('Untimed', 0, 0);
    expect(captions.text, 'Untimed');
    captions.updateEmbedded('Z' * 641, 29999, 30500);
    expect(captions.text.length, 641);
    expect(calls, isEmpty);
  });

  test('seek, new track, cancellation and stale error never replace the active cue', () async {
    await captions.selectEmbedded(translate: true);
    captions.updateEmbedded('First', 0, 2000);
    captions.update(31000);
    expect(calls.single.closed, isTrue);
    captions.updateEmbedded('Second', 31000, 33333);
    expect(calls.last.lines, ['Second']);
    await captions.selectEmbedded(translate: true);
    expect(calls.last.closed, isTrue);
    expect(captions.text, isEmpty);
    captions.updateEmbedded('Third', 31000, 33333);
    expect(calls, hasLength(3));
    calls[1].result.complete(['过期']);
    calls[0].result.completeError(TimeoutException(_key));
    calls[2].result.complete(['第三句']);
    await _flush();
    expect(captions.text, '第三句');
    expect(captions.translating, isTrue);
    await captions.select(null);
    captions.updateEmbedded('Third', 31000, 33333);
    expect(captions.text, isEmpty);
    expect(calls, hasLength(3));
  });

  test('an expired request cannot stall the next short cue', () async {
    await captions.selectEmbedded(translate: true);
    captions.updateEmbedded('A', 0, 500);
    captions.update(500);
    captions.updateEmbedded('B', 500, 1000);
    expect(calls, hasLength(2));
    expect(calls.first.closed, isTrue);
    calls.first.result.completeError(StateError(_key));
    calls.last.result.complete(['乙']);
    await _flush();
    expect(captions.text, '乙');
  });

  test('timeout, invalid reply and sensitive reply restore original until explicit retry', () async {
    await captions.selectEmbedded(translate: true);
    captions.updateEmbedded('Original', 0, 2500);
    calls.single.result.completeError(TimeoutException(_key));
    await _flush();
    for (var i = 0; i < 5; i++) {
      captions.update(100 + i);
      captions.updateEmbedded('Original', 0, 2500);
    }
    expect(captions.text, 'Original');
    expect(captions.translating, isFalse);
    expect(captions.status, contains('重试'));
    expect(captions.status.contains(_key), isFalse);
    expect(calls, hasLength(1));
    for (final bad in <List<String>>[
      [],
      [''],
      ['sensitive $_key'],
    ]) {
      await captions.setTranslationEnabled(false);
      await captions.setTranslationEnabled(true);
      calls.last.result.complete(bad);
      await _flush();
      expect(captions.text, 'Original');
      expect(captions.translating, isFalse);
    }
    await captions.setTranslationEnabled(false);
    await captions.setTranslationEnabled(true);
    calls.last.result.complete(['成功']);
    await _flush();
    expect(captions.text, '成功');
  });

  test('late config loads do not restart a closed track or overwrite a file import', () async {
    store.loading = Completer<void>();
    final pending = captions.selectEmbedded(translate: true);
    captions.updateEmbedded('Stale', 0, 3000);
    final imported = captions.addExternal('简体中文.ass', _ass);
    await captions.setTranslationEnabled(false);
    store.loading!.complete();
    await pending;
    await imported;
    captions.update(1230);
    expect(captions.text, 'First, second\nLast line');
    expect(calls, isEmpty);
    store.fail = true;
    await captions.setTranslationEnabled(true);
    expect(captions.text, 'First, second\nLast line');
    expect(captions.status.contains(_key), isFalse);
  });

  test('delay repositions external overlaps and delayed embedded clears, with bounds', () async {
    await captions.addExternal('简体中文.srt', _srt);
    captions.update(2100);
    expect(captions.text, 'First\nSecond');
    captions.delayMs = 500;
    expect(captions.text, 'First');
    captions.delayMs = -1000;
    expect(captions.text, 'Second');
    captions.delayMs = 900000;
    expect(captions.delayMs, 600000);
    captions.delayMs = -900000;
    expect(captions.delayMs, -600000);
    captions.delayMs = 500;
    await captions.selectEmbedded(translate: false);
    captions.update(1000);
    captions.updateEmbedded('Delayed', 1000, 2000);
    expect(captions.text, isEmpty);
    captions.update(1500);
    expect(captions.text, 'Delayed');
    captions.update(2000);
    expect(captions.text, 'Delayed');
    captions.update(2500);
    captions.updateEmbedded('', 0, 0);
    expect(captions.text, isEmpty);
    captions.delayMs = -500;
    captions.updateEmbedded('Early', 3000, 4000);
    expect(captions.text, 'Early');
  });

  test('external pretranslation only requests the nearby window and cancels on seek', () async {
    await captions.addExternal('movie.en.srt', _srt);
    expect(calls.single.lines, ['First', 'Second']);
    captions.update(30000);
    expect(calls, hasLength(2));
    expect(calls.first.closed, isTrue);
    expect(calls.last.lines, ['Later']);
    calls.last.result.complete(['稍后']);
    await _flush();
    expect(captions.text, 'Later');
    await expectLater(captions.addExternal('bad.ass', '[Events]'), throwsFormatException);
    expect(captions.text, 'Later');
    captions.update(29999, seeking: true);
    captions.update(30000);
    expect(captions.text, '稍后');
  });

  test('imported ASS auto translates only plain speech and stops on file change', () async {
    await captions.addExternal('sample.ja.ass', _ass);
    expect(calls.single.lines, ['First, second\nLast line', 'Hello']);
    await captions.addExternal('sample.zh.ssa', _ass);
    expect(calls.single.closed, isTrue);
    calls.single.result.complete(['旧', '旧']);
    await _flush();
    captions.update(1230);
    expect(captions.text, 'First, second\nLast line');
    expect(calls, hasLength(1));
  });

  testWidgets('per-film service selection and default fallback do not write settings', (tester) async {
    store.profiles = [_profile('one'), _profile('two', enabled: false)];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              return TextButton(onPressed: () => captions.chooseApi(context), child: const Text('API'));
            },
          ),
        ),
      ),
    );
    await captions.selectEmbedded(translate: true);
    captions.updateEmbedded('Original', 0, 2000);
    Future<void> choose(String label) async {
      await tester.tap(find.text('API'));
      await tester.pumpAndSettle();
      _expectNoEcho();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    await choose('Profile two');
    expect(calls.first.closed, isTrue);
    expect(calls.last.profile.id, 'two');
    expect(calls.last.profile.enabled, isFalse);
    expect(store.currentId, 'one');
    await choose('跟随默认配置');
    expect(calls.last.profile.id, 'one');
    expect(calls, hasLength(3));
    calls.last.result.complete(['默认']);
    await tester.pump();
    expect(captions.text, '默认');
  });

  test('seeking back drops pending native lookahead but keeps valid same-track translations', () async {
    await captions.selectEmbedded(translate: true);
    captions.update(5000);
    captions.updateEmbedded('Known', 5000, 6500);
    calls.single.result.complete(['已缓存']);
    await _flush();
    captions.update(12000);
    captions.updateEmbedded('Discarded', 12000, 14000);
    expect(calls, hasLength(2));
    captions.update(5100);
    expect(calls.last.closed, isTrue);
    captions.updateEmbedded('Known', 5000, 6500);
    expect(calls, hasLength(2));
    expect(captions.text, '已缓存');
    calls.last.result.completeError(StateError(_key));
    await _flush();
    expect(captions.text, '已缓存');
    expect(captions.translating, isTrue);
  });

  test('large progress changes within one native line keep a single pending request', () async {
    await captions.selectEmbedded(translate: true);
    captions.updateEmbedded('Long', 0, 10000);
    captions.update(5000);
    captions.updateEmbedded('Long', 0, 10000);
    expect(calls.single.closed, isFalse);
    calls.single.result.complete(['长句']);
    await _flush();
    expect(captions.text, '长句');
    captions.updateEmbedded('No timestamp', 0, 0);
    expect(captions.text, 'No timestamp');
    captions.update(24000);
    expect(captions.text, isEmpty);
  });

  test('file batches exclude long lines, deduplicate equivalent cues and stop at eight', () async {
    final sample = StringBuffer();
    void add(String value) => sample.writeln('00:00:01,000 --> 00:00:03,000\n$value\n');
    add('x' * 641);
    add('Repeated');
    add('Repeated');
    for (var i = 0; i < 8; i++) {
      add('line $i');
    }
    await captions.addExternal('sample.en.srt', sample.toString());
    expect(calls.single.lines, hasLength(8));
    expect(calls.single.lines.first, 'Repeated');
    expect(calls.single.lines.last, 'line 6');
    captions.update(1000);
    expect(captions.text.split('\n'), ['x' * 641, 'Repeated', 'Repeated', for (var i = 0; i < 8; i++) 'line $i']);
    calls.single.result.complete(List.filled(8, '译文'));
    await _flush();
    expect(calls.last.lines, ['line 7']);
    await captions.select(null);
    expect(calls.last.closed, isTrue);
  });

  test('unreadable bundled subtitles fall back to the best native text track', () async {
    final mixed = create([const Caption(language: 'zh-Hans', label: '简体中文', url: 'missing.ass')]);
    final id = await mixed.initializeWithEmbedded([
      {'id': '1', 'label': 'English'},
      {'id': '2', 'label': '繁體中文'},
    ]);
    expect(id, '2');
    expect(mixed.selectedTrack, isNull);
    expect(mixed.translating, isFalse);
    mixed.updateEmbedded('可用字幕', 0, 2000);
    expect(mixed.text, '可用字幕');
    expect(calls, isEmpty);
  });

  _settingsTests();
}

// These fakes intercept the complete shared CaptionService HTTP transport.
// No socket is opened, even when the configured host looks public.
class _Transport extends HttpOverrides {
  final requests = <_Request>[];
  final clients = <_Http>[];
  bool wait = false;
  bool fail = false;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = _Http(this);
    clients.add(client);
    return client;
  }
}

class _Http extends Fake implements HttpClient {
  _Http(this.transport);
  final _Transport transport;
  bool closed = false;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final request = _Request(transport, method, url.path);
    transport.requests.add(request);
    return request;
  }

  @override
  void close({bool force = false}) => closed = true;
}

class _Headers extends Fake implements HttpHeaders {
  bool supplied = false;
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    supplied = name == HttpHeaders.authorizationHeader && value == 'Bearer $_key';
  }

  @override
  ContentType? contentType;
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.transport, this.verb, this.path);
  final _Transport transport;
  final String verb, path;
  final gate = Completer<HttpClientResponse>();
  final bytes = <int>[];
  @override
  bool followRedirects = true;
  @override
  final _Headers headers = _Headers();
  @override
  void add(List<int> data) => bytes.addAll(data);
  @override
  Future<HttpClientResponse> close() async {
    if (transport.wait) return gate.future;
    if (transport.fail) throw StateError(_key);
    if (verb == 'GET') {
      return _Response({
        'data': [
          {'id': 'remote-chat'},
          {'id': 'remote-chat'},
          {'id': 'embedding-model'},
          {'id': _key},
        ],
      });
    }
    return _Response({
      'choices': [
        {
          'message': {
            'content': jsonEncode({
              'translations': [
                {'id': 0, 'text': '模拟成功'},
              ],
            }),
          },
        },
      ],
    });
  }
}

class _Response extends Fake implements HttpClientResponse {
  _Response(this.payload);
  final Map<String, dynamic> payload;
  @override
  int get statusCode => HttpStatus.ok;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream<List<int>>.value(utf8.encode(jsonEncode(payload)))
          .listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
}

// EditableText retains the input in its controller even while obscured.
// Check all readable text, and fail without printing the captured value.
void _expectNoEcho() {
  final visible = find.byWidgetPredicate(
    (widget) =>
        widget is Text && (widget.data ?? widget.textSpan?.toPlainText() ?? '').contains(_key) ||
        widget is EditableText && !widget.obscureText && widget.controller.text.contains(_key),
  );
  expect(visible.evaluate().isEmpty, isTrue);
}

void _settingsTests() {
  Finder field(String label) =>
      find.byWidgetPredicate((w) => w is TextField && w.decoration?.labelText == label);
  Future<_Transport> open(WidgetTester tester) async {
    final transport = _Transport();
    final old = HttpOverrides.current;
    HttpOverrides.global = transport;
    addTearDown(() => HttpOverrides.global = old);
    tester.view.physicalSize = const Size(450, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(home: MobileTranslationSettings(_Library())));
    for (var i = 0; i < 100 && find.text('添加 API 配置').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.tap(find.text('添加 API 配置'));
    await tester.pumpAndSettle();
    await tester.enterText(field('HTTPS 服务地址'), 'https://service.invalid/v1');
    await tester.enterText(field('API 密钥'), _key);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field('API 密钥')).obscureText, isTrue);
    expect(transport.requests, isEmpty);
    return transport;
  }

  testWidgets('explicit model discovery, selection and one sample translation use the mock only', (
    tester,
  ) async {
    final mock = await open(tester);
    await tester.enterText(field('模型 ID'), '');
    await tester.tap(find.text('获取模型'));
    await tester.pumpAndSettle();
    final first = mock.requests.single;
    expect(first.verb, 'GET');
    expect(first.path, '/v1/models');
    expect(first.followRedirects, isFalse);
    expect(first.headers.supplied, isTrue);
    expect(first.bytes, isEmpty);
    expect(find.text('remote-chat'), findsOneWidget);
    expect(find.text('embedding-model'), findsNothing);
    _expectNoEcho();
    await tester.tap(find.text('remote-chat'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field('模型 ID')).controller!.text, 'remote-chat');
    await tester.tap(find.text('测试连接'));
    await tester.pumpAndSettle();
    expect(mock.requests, hasLength(2));
    final last = mock.requests.last;
    expect(last.verb, 'POST');
    expect(last.path, '/v1/chat/completions');
    expect(last.followRedirects, isFalse);
    expect(last.headers.supplied, isTrue);
    final body = jsonDecode(utf8.decode(last.bytes));
    expect(body['model'], 'remote-chat');
    expect(jsonDecode(body['messages'].last['content'])['lines'], hasLength(1));
    expect(find.text('连接成功，已验证示例字幕翻译。'), findsOneWidget);
    expect(mock.clients.map((client) => client.closed), everyElement(isTrue));
    await tester.enterText(field('HTTPS 服务地址'), 'https://other.invalid/v1');
    expect(tester.widget<TextField>(field('API 密钥')).controller!.text, isEmpty);
    await tester.tap(find.text('测试连接'));
    await tester.pumpAndSettle();
    expect(mock.requests, hasLength(2));
    expect(find.textContaining('请先填写 API 密钥'), findsOneWidget);
  });

  testWidgets('cancelled and failed transport never displays raw errors or a late model list', (
    tester,
  ) async {
    final mock = await open(tester);
    mock.wait = true;
    await tester.tap(find.text('获取模型'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消请求'));
    await tester.pumpAndSettle();
    expect(mock.clients.single.closed, isTrue);
    mock.requests.first.gate.complete(
      _Response({
        'data': [
          {'id': 'late-model'},
        ],
      }),
    );
    await tester.pumpAndSettle();
    expect(find.text('late-model'), findsNothing);
    mock.wait = false;
    mock.fail = true;
    await tester.tap(find.text('测试连接'));
    await tester.pumpAndSettle();
    expect(find.textContaining('连接测试失败'), findsOneWidget);
    expect(mock.requests, hasLength(2));
    _expectNoEcho();
    expect(mock.clients.map((client) => client.closed), everyElement(isTrue));
  });
}
