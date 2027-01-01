import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/source_blocklist.dart';
import 'package:togata/main_ios.dart' as ios;
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/update.dart';
import 'package:togata/mobile/widgets.dart';

class _ReleaseClient extends Fake implements HttpClient {
  _ReleaseClient(this.reply);
  final List<int> Function(Uri) reply;

  @override
  Duration? connectionTimeout;
  @override
  bool autoUncompress = true;
  @override
  String? userAgent;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _ReleaseRequest(reply(url));

  @override
  void close({bool force = false}) {}
}

class _ReleaseRequest extends Fake implements HttpClientRequest {
  _ReleaseRequest(this.body);
  final List<int> body;

  @override
  bool followRedirects = true;
  @override
  final HttpHeaders headers = _ReleaseHeaders();

  @override
  Future<HttpClientResponse> close() async => _ReleaseResponse(body);
}

class _ReleaseResponse extends Fake implements HttpClientResponse {
  _ReleaseResponse(this.body);
  final List<int> body;

  @override
  int get statusCode => HttpStatus.ok;
  @override
  int get contentLength => body.length;
  @override
  final HttpHeaders headers = _ReleaseHeaders();

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream.value(body).listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
}

class _ReleaseHeaders extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  String? value(String name) => null;
}

Future<void> _launchIOS(
  WidgetTester tester,
  Object? Function(MethodCall) handleNativeCall, {
  List<Film> imports = const [],
}) async {
  const channel = MethodChannel('app.togata/mobile');
  final profile = Directory.systemTemp.createTempSync('togata-ios-test-');
  addTearDown(() => profile.delete(recursive: true));
  // The widget host has no native proxy symbols. Keep background source rule
  // checks offline while exercising the separate app update flow below.
  File(p.join(profile.path, 'library.json')).writeAsStringSync(
    jsonEncode({'imports': imports, 'sourceBlocklist': SourceBlocklist.builtin.withAutoUpdate(false)}),
  );
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    if (call.method == 'paths') {
      return {
        'content': p.absolute('content'),
        'profile': profile.path,
        'btCache': p.join(profile.path, 'bt'),
      };
    }
    return handleNativeCall(call);
  });
  addTearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    channel.setMethodCallHandler(null);
  });

  // The normal bootstrap reads files in an isolate, outside the widget test clock.
  tester.binding.resetEpoch();
  final library = await tester.runAsync(() async {
    await ios.main();
    final library = await tester
        .widget<FutureBuilder<MobileLibrary>>(find.byType(FutureBuilder<MobileLibrary>))
        .future!;
    await library.torrents();
    return library;
  });
  addTearDown(library!.shutdown);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('iOS 入口打开片库，安全区内复用底栏、侧栏和详情导航', (tester) async {
    const portrait = Size(390, 844);
    const landscape = Size(844, 390);
    const portraitPadding = FakeViewPadding(top: 47, bottom: 34);
    const landscapePadding = FakeViewPadding(left: 47, right: 47, bottom: 21);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = portrait;
    tester.view.padding = portraitPadding;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetPadding);

    final imported = Film(
      id: 'personal:ios-fixture',
      title: '个人片库样片',
      personal: true,
      sources: [MovieSource(url: 'https://example.org/fixture.mp4')],
    );
    await _launchIOS(tester, (call) => throw MissingPluginException(call.method), imports: [imported]);

    const labels = ['发现', '片库', '想看', '看过', '我的'];
    Finder destination(String label) => find.widgetWithText(InkWell, label).hitTestable();
    Rect navigation() => labels
        .map((label) => tester.getRect(destination(label)))
        .reduce((first, next) => first.expandToInclude(next));

    final discovery = find.byKey(const PageStorageKey('mobile.discovery'));
    final portraitSafe = EdgeInsets.fromViewPadding(portraitPadding, 1).deflateRect(Offset.zero & portrait);
    final bottomBar = navigation();
    expect(Theme.of(tester.element(discovery)).platform, TargetPlatform.iOS);
    expect(tester.getTopLeft(discovery).dy, greaterThanOrEqualTo(portraitSafe.top));
    expect(bottomBar.intersect(portraitSafe), bottomBar);
    expect(bottomBar.top, greaterThanOrEqualTo(tester.getBottomLeft(discovery).dy));

    await tester.dragFrom(tester.getBottomRight(discovery) - const Offset(40, 120), const Offset(-300, 0));
    await tester.pumpAndSettle();
    final ordinary = find.byKey(const PageStorageKey('mobile-library')).hitTestable();
    final posters = find.descendant(of: ordinary, matching: find.byType(MobilePoster)).hitTestable();
    final selected = tester.widget<MobilePoster>(posters.first).film;
    expect(selected.id, imported.id);
    await tester.tap(posters.first);
    await tester.pumpAndSettle();
    expect(find.text(selected.title).hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.byType(MobileDetail), findsNothing);
    expect(tester.widget<MobilePoster>(posters.first).film.id, selected.id);

    tester.view.physicalSize = landscape;
    tester.view.padding = landscapePadding;
    await tester.pumpAndSettle();
    final landscapeSafe = EdgeInsets.fromViewPadding(
      landscapePadding,
      1,
    ).deflateRect(Offset.zero & landscape);
    final sideBar = navigation();
    expect(sideBar.intersect(landscapeSafe), sideBar);
    expect(sideBar.right, lessThanOrEqualTo(tester.getTopLeft(ordinary).dx));
    expect(tester.getTopRight(ordinary).dx, lessThanOrEqualTo(landscapeSafe.right));
    await tester.tap(destination('我的'));
    await tester.pumpAndSettle();
    expect(find.text('在线片源'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('iOS 我的页面检查更新，只在确认后打开正式版发布页', (tester) async {
    const latest = 'https://togata-sync.togata.workers.dev/v1/releases/latest';
    const releases = 'https://github.com/M1gr4ine/Togata/releases';
    const tag = 'v3.1.0';
    const ipa = 'Togata-iOS.ipa';
    const apk = 'Togata-Android-arm64-v8a.apk';
    const manifest = 'SHA256SUMS.txt';
    const download = '$releases/download/$tag';
    const notes = 'iOS 更新测试说明';
    final digest = sha256.convert(utf8.encode('iOS test package'));
    final sums = utf8.encode('$digest  $apk\r\n$digest  $ipa\r\n');
    final release = utf8.encode(
      jsonEncode({
        'tag_name': tag,
        'draft': false,
        'prerelease': false,
        'body': notes,
        'assets': [
          for (final name in [manifest, apk, ipa])
            {
              'name': name,
              'state': 'uploaded',
              'size': name == manifest ? sums.length : 4096,
              'browser_download_url': '$download/$name',
              if (name == ipa) 'digest': 'sha256:$digest',
            },
        ],
      }),
    );

    final calls = <(String, Object?)>[];
    await _launchIOS(tester, (call) {
      calls.add((call.method, call.arguments));
      // Fail the automatic check before any network request. Manual retry is mocked below.
      if (call.method == 'updateInfo' && calls.length == 1) throw PlatformException(code: 'offline');
      return switch (call.method) {
        'updateInfo' => {'version': '3.0.0-beta.1'},
        'openRelease' => null,
        _ => throw MissingPluginException(call.method),
      };
    });
    expect(calls, [('updateInfo', null)]);
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(find.widgetWithText(InkWell, '我的'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('检查更新'),
      250,
      scrollable: find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('Togata · iOS'), findsOneWidget);
    final requests = <String>[];
    await HttpOverrides.runZoned(
      () async {
        await tester.tap(find.text('检查更新'));
        await tester.pump();
        final releaseLink = find.text('前往发布页').hitTestable();
        for (var turn = 0; turn < 8 && releaseLink.evaluate().isEmpty; turn++) {
          await tester.runAsync(() => Future<void>(() {}));
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(releaseLink, findsOneWidget, reason: 'Native calls: $calls, HTTP requests: $requests');
        expect(find.text('3.0.0-beta.1 → 3.1.0'), findsOneWidget);
        expect(find.text(notes), findsOneWidget);
        expect(find.text('下载更新'), findsNothing);
        expect(find.text('安装更新'), findsNothing);
        expect(find.text('去设置'), findsNothing);
        expect(calls, [('updateInfo', null), ('updateInfo', null)]);
        await tester.tap(releaseLink);
        await tester.pumpAndSettle();
      },
      createHttpClient: (_) => _ReleaseClient((uri) {
        requests.add(uri.toString());
        return switch (uri.toString()) {
          latest => release,
          '$download/$manifest' => sums,
          _ => throw StateError('不应请求：$uri'),
        };
      }),
    );
    expect(requests, [latest, '$download/$manifest']);
    expect(calls, [('updateInfo', null), ('updateInfo', null), ('openRelease', '$releases/tag/$tag')]);
    expect(find.byType(MobileUpdateDialog), findsNothing);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
