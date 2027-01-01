import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/mobile/app.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/update.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/settings_ui.dart';
import 'package:togata/ui/startup_update.dart';
import 'package:togata/update.dart';

const _arm = 'Togata-Android-arm64-v8a.apk';
const _x64 = 'Togata-Android-x86_64.apk';
const _api = 'https://togata-sync.togata.workers.dev/v1/releases';
final _bytes = utf8.encode('ARM64 test package');
final _x64Bytes = utf8.encode('x86_64 test package');

UpdateRequest _release(
  Stream<List<int>> Function() download, {
  String tag = 'v3.1.0',
  String notes = '新版说明',
  List<int>? armBytes,
}) {
  final url = 'https://github.com/M1gr4ine/Togata/releases/download/$tag';
  final prerelease = tag.contains('-beta.');
  final packages = {_arm: armBytes ?? _bytes, _x64: _x64Bytes, if (!prerelease) 'Togata-iOS.ipa': _bytes};
  final sums = utf8.encode(
    packages.entries
        .map((e) => '${sha256.convert(e.value)}  ${e.key}\r\n')
        .join(),
  );
  final release = {
    'tag_name': tag,
    'draft': false,
    'prerelease': prerelease,
    'body': notes,
    'assets': [
      for (final name in [...packages.keys, 'SHA256SUMS.txt'])
        {
          'name': name,
          'state': 'uploaded',
          'size': name == 'SHA256SUMS.txt' ? sums.length : packages[name]!.length,
          'browser_download_url': '$url/$name',
          if (packages[name] case final bytes?) 'digest': 'sha256:${sha256.convert(bytes)}',
        },
    ],
  };
  return (uri) async {
    final body = switch (uri.toString()) {
      '$_api/latest' when !prerelease => Stream.value(utf8.encode(jsonEncode(release))),
      '$_api/1' when prerelease => Stream.value(utf8.encode(jsonEncode([release]))),
      final value when value == '$url/SHA256SUMS.txt' => Stream.value(sums),
      final value when value == '$url/$_arm' => download(),
      final value when value == '$url/$_x64' => Stream.value(_x64Bytes),
      _ => throw StateError('不应请求：$uri'),
    };
    return (status: 200, length: null, location: null, body: body);
  };
}

Future<void> _waitFor(WidgetTester tester, String label) async {
  await tester.pump();
  final target = find.text(label).hitTestable();
  for (var turn = 0; turn < 100 && target.evaluate().isEmpty; turn++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(target, findsOneWidget);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late File apk;
  setUp(() async {
    folder = await Directory.systemTemp.createTemp('togata-update-');
    apk = File(p.join(folder.path, 'updates', _arm));
  });
  tearDown(() => folder.delete(recursive: true));

  for (final (platform, cached) in const [
    (TargetPlatform.android, false),
    (TargetPlatform.android, true),
    (TargetPlatform.iOS, false),
  ]) {
    final ios = platform == TargetPlatform.iOS;
    final action = ios ? '打开 iOS 发布页' : cached ? '复用已核验安装包' : '下载后等待确认安装';
    testWidgets('启动只检查一次，点击更新后$action', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final library = (await tester.runAsync(() async {
        if (cached) {
          await apk.parent.create(recursive: true);
          await apk.writeAsBytes(_bytes);
        }
        return MobileLibrary.open(p.absolute('content'), folder.path);
      }))!;
      library.profile.selectedSites = {};
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(library.channel, (call) async {
        calls.add(call.method);
        if (call.method == 'updateInfo') return {'version': '3.0.1', if (!ios) 'apk': apk.path};
        if (call.method == 'openRelease') {
          expect(call.arguments, 'https://github.com/M1gr4ine/Togata/releases/tag/v3.1.0');
          return null;
        }
        throw MissingPluginException(call.method);
      });
      addTearDown(() async {
        messenger.setMockMethodCallHandler(library.channel, null);
        await library.shutdown();
      });
      final request = _release(() => Stream.value(_bytes));
      final requests = <String>[];
      final startup = StartupUpdate(request: (uri) {
        requests.add(uri.pathSegments.last);
        return request(uri);
      });
      await tester.pumpWidget(MobileApp(library: library, startupUpdate: startup));
      await _waitFor(tester, '跳过此版本');
      await tester.pumpAndSettle();
      expect(find.textContaining('3.0.1 → 3.1.0'), findsOneWidget);
      expect(calls, ['updateInfo']);
      expect(requests, ['latest', 'SHA256SUMS.txt']);

      await tester.tap(find.text('更新'));
      if (!ios) await _waitFor(tester, '安装更新');
      await tester.pumpAndSettle();
      expect(calls, ['updateInfo', if (ios) 'openRelease']);
      expect(requests, ['latest', 'SHA256SUMS.txt', if (!ios && !cached) _arm]);
      if (ios) {
        expect(find.byType(MobileUpdateDialog), findsNothing);
      } else {
        expect(apk.readAsBytesSync(), _bytes);
        expect(find.text('安装更新'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(platform));
  }

  test('Android 只取对应的正式版，损坏和取消都不留下可安装的半包，可重试并复核缓存', () async {
    final stalled = StreamController<List<int>>();
    final responses = [
      Stream.value(_bytes.reversed.toList()),
      stalled.stream,
      Stream.value(_bytes),
    ].iterator;
    final request = _release(() {
      responses.moveNext();
      return responses.current;
    });
    final current = AndroidUpdate(
      apk,
      currentVersion: '3.1.0',
      request: request,
    );
    expect(await current.check(), isNull);
    final update = AndroidUpdate(
      apk,
      currentVersion: '3.0.0',
      request: request,
    );
    expect(await update.check(), '3.1.0');
    final checking = update.verifiedCache();
    update.cancel();
    await expectLater(checking, throwsA(isA<UpdateCancelled>()));
    expect(await update.verifiedCache(), isFalse);
    await expectLater(update.download((_, _) {}), throwsFormatException);
    expect(await apk.parent.list().toList(), isEmpty);

    final progress = Completer<int>();
    final pending = expectLater(
      update.download((n, _) => progress.complete(n)),
      throwsA(isA<UpdateCancelled>()),
    );
    stalled.add(_bytes.sublist(0, 5));
    expect(await progress.future, 5);
    update.cancel();
    await pending;
    await stalled.close();
    expect(await apk.parent.list().toList(), isEmpty);

    await update.download((_, _) {});
    expect(await apk.readAsBytes(), _bytes);
    expect(await update.verifiedCache(), isTrue);
    await apk.writeAsBytes(_bytes.reversed.toList());
    expect(await update.verifiedCache(), isFalse);
  });

  test('x86_64 下载对应的 APK，按自己的校验值核对缓存', () async {
    final file = File(p.join(folder.path, 'updates', _x64));
    final update = AndroidUpdate(
      file,
      currentVersion: '3.0.0',
      request: _release(() => fail('误下载 ARM64 包')),
    );
    expect(await update.check(), '3.1.0');
    expect(update.downloadSize, _x64Bytes.length);
    await update.download((_, _) {});
    expect(await file.readAsBytes(), _x64Bytes);
    expect(await update.verifiedCache(), isTrue);
  });

  testWidgets('Android 下载按钮保留进度，取消后可以重试并确认安装', (tester) async {
    final library = (await tester.runAsync(() => MobileLibrary.open(p.absolute('content'), folder.path)))!;
    addTearDown(library.shutdown);
    final package = List<int>.filled(2048, 1);
    final partial = StreamController<List<int>>();
    final update = AndroidUpdate(
      apk,
      currentVersion: '3.0.1',
      request: _release(() => partial.isClosed ? Stream.value(package) : partial.stream, armBytes: package),
    );
    await tester.runAsync(() => update.check());
    await tester.pumpWidget(MaterialApp(home: MobileUpdateDialog(library, checked: update)));
    await _waitFor(tester, '取消下载');
    final button = find.byType(SettingsButton);
    expect(tester.widget<SettingsButton>(button).progress, 0);
    partial.add(package.sublist(0, 1024));
    await _waitFor(tester, '50%  ·  1 KiB / 2 KiB');
    expect(tester.getSemantics(button).value, '50%');
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await tester.tap(button);
    await _waitFor(tester, '下载更新');
    expect(find.text('已取消下载。'), findsOneWidget);
    expect(tester.widget<SettingsButton>(button).progress, isNull);
    unawaited(partial.close());
    await tester.tap(button);
    await _waitFor(tester, '安装更新');
    expect(tester.widget<SettingsButton>(button).progress, isNull);
    expect(apk.readAsBytesSync(), package);
  });

  testWidgets('用户确认才下载、安装；拒绝后可再次授权，返回时继续安装而不重下', (tester) async {
    final library = await tester.runAsync(
      () => MobileLibrary.open(p.absolute('content'), folder.path),
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var downloads = 0, settings = 0, installs = 0;
    messenger.setMockMethodCallHandler(library!.channel, (call) async {
      switch (call.method) {
        case 'updateInfo':
          return {'version': '3.0.1', 'apk': apk.path};
        case 'openInstallSettings':
          return ++settings == 2;
        case 'installUpdate':
          expect(call.arguments, '3.1.0');
          expect(apk.readAsBytesSync(), _bytes);
          installs++;
          if (settings < 2) throw PlatformException(code: 'permission');
          return null;
        default:
          throw MissingPluginException();
      }
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(library.channel, null);
      await library.shutdown();
    });
    final request = _release(() {
      downloads++;
      return Stream.value(_bytes);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => MobileUpdateDialog(library, request: request),
            ),
            child: const Text('检查更新'),
          ),
        ),
      ),
    );

    Future<void> tap(String label, String next) async {
      await tester.tap(find.text(label));
      await _waitFor(tester, next);
      await tester.pumpAndSettle();
    }

    await tap('检查更新', '下载更新');
    expect(find.textContaining('3.0.1 → 3.1.0'), findsOneWidget);
    expect(find.text('新版说明'), findsOneWidget);
    expect(downloads, 0);
    await tap('下载更新', '安装更新');
    expect(installs, 0);
    await tap('安装更新', '去设置');
    expect(settings, 0);
    await tap('去设置', '去设置');
    expect(installs, 1);
    expect(find.textContaining('还没有允许安装'), findsOneWidget);
    await tap('去设置', '检查更新');
    expect(installs, 2);
    await tap('检查更新', '安装更新');
    expect(downloads, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机区分版本查询限流和 GitHub 校验清单请求失败', (tester) async {
    final library = (await tester.runAsync(() => MobileLibrary.open(p.absolute('content'), folder.path)))!;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(library.channel, (call) async {
      expect(call.method, 'updateInfo');
      return {'version': '3.0.1', 'apk': apk.path};
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(library.channel, null);
      await library.shutdown();
    });
    final stable = _release(() => fail('检查失败时不应下载'));
    final requests = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: MobileUpdateDialog(
          library,
          request: (uri) async {
            requests.add(uri.toString());
            if (requests.length == 2) return stable(uri);
            return (
              status: requests.length == 1 ? 429 : 403,
              length: 0,
              location: null,
              body: const Stream<List<int>>.empty(),
            );
          },
        ),
      ),
    );
    await _waitFor(tester, '重新检查');
    expect(find.textContaining('版本查询服务请求过多 (HTTP 429)'), findsOneWidget);
    expect(requests, ['$_api/latest']);
    await tester.tap(find.text('重新检查'));
    await _waitFor(tester, '重新检查');
    expect(find.textContaining('GitHub 发布文件请求失败 (HTTP 403)'), findsOneWidget);
    expect(requests, [
      '$_api/latest',
      '$_api/latest',
      'https://github.com/M1gr4ine/Togata/releases/download/v3.1.0/SHA256SUMS.txt',
    ]);
  });

  testWidgets('切换更新渠道后只显示新候选，也会重新核验已经下载的安装包', (tester) async {
    final library = (await tester.runAsync(() async {
      await apk.parent.create(recursive: true);
      await apk.writeAsBytes(_bytes);
      return MobileLibrary.open(p.absolute('content'), folder.path);
    }))!;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(library.channel, (call) async {
      expect(call.method, 'updateInfo');
      return {'version': '3.0.1', 'apk': apk.path};
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(library.channel, null);
      await library.shutdown();
    });
    final stable = _release(() => fail('不应在用户未确认时下载'));
    final betaBytes = _bytes.reversed.toList();
    final beta = _release(
      () => Stream.value(betaBytes),
      tag: 'v3.1.1-beta.1',
      notes: 'Beta 说明',
      armBytes: betaBytes,
    );
    final betaListing = Completer<void>();
    final requests = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: MobileUpdateDialog(
          library,
          request: (uri) async {
            requests.add(uri.toString());
            final listing = uri.toString() == '$_api/1';
            if (listing) await betaListing.future;
            return listing || uri.path.contains('-beta.') ? beta(uri) : stable(uri);
          },
        ),
      ),
    );
    await _waitFor(tester, '安装更新');
    final selector = find.byType(SegmentedButton<bool>);
    expect(tester.widget<SegmentedButton<bool>>(selector).selected, {false});
    expect(requests.first, '$_api/latest');

    await tester.tap(find.text('Beta'));
    await _waitFor(tester, '正在检查更新');
    expect(tester.widget<SegmentedButton<bool>>(selector).onSelectionChanged, isNull);
    expect(find.textContaining('→ 3.1.0'), findsNothing);
    expect(find.text('安装更新'), findsNothing);
    betaListing.complete();
    await _waitFor(tester, '下载更新');
    expect(requests, contains('$_api/1'));
    expect(tester.widget<SegmentedButton<bool>>(selector).selected, {true});
    expect(find.textContaining('3.0.1 → 3.1.1-beta.1'), findsOneWidget);
    expect(find.text('Beta 说明'), findsOneWidget);
    expect(Profile.read(library.paths).betaUpdates, isTrue);

    await tester.tap(find.text('下载更新'));
    await _waitFor(tester, '安装更新');
    expect(apk.readAsBytesSync(), betaBytes);
    await tester.tap(find.text('稳定版'));
    await _waitFor(tester, '下载更新');
    expect(tester.widget<SegmentedButton<bool>>(selector).selected, {false});
    expect(find.textContaining('3.0.1 → 3.1.0'), findsOneWidget);
    expect(find.text('Beta 说明'), findsNothing);
    expect(find.text('安装更新'), findsNothing);
    expect(Profile.read(library.paths).betaUpdates, isFalse);
    expect(tester.takeException(), isNull);
  });
}
