import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/update.dart';
import 'package:togata/update.dart';

const _name = 'Togata-Android.apk';
const _url = 'https://github.com/M1gr4ine/Togata/releases/download/v3.1.0';
final _bytes = utf8.encode('Android test package');

UpdateRequest _release(Stream<List<int>> Function() download) {
  final digest = sha256.convert(_bytes);
  final sums = utf8.encode('${sha256.convert([0])}  Togata-Windows-x64.zip\r\n$digest  $_name\r\n');
  final release = utf8.encode(
    jsonEncode({
      'tag_name': 'v3.1.0',
      'draft': false,
      'prerelease': false,
      'body': '新版说明',
      'assets': [
        for (final name in ['Togata-Windows-x64.zip', _name, 'SHA256SUMS.txt'])
          {
            'name': name,
            'state': 'uploaded',
            'size': name == 'SHA256SUMS.txt' ? sums.length : _bytes.length,
            'browser_download_url': '$_url/$name',
            if (name == _name) 'digest': 'sha256:$digest',
          },
      ],
    }),
  );
  return (uri) async {
    final body = switch (uri.toString()) {
      'https://api.github.com/repos/M1gr4ine/Togata/releases/latest' => Stream.value(release),
      '$_url/SHA256SUMS.txt' => Stream.value(sums),
      '$_url/$_name' => download(),
      _ => throw StateError('不应请求：$uri'),
    };
    return (status: 200, length: null, location: null, body: body);
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late File apk;
  setUp(() async {
    folder = await Directory.systemTemp.createTemp('togata-update-');
    apk = File(p.join(folder.path, 'updates', _name));
  });
  tearDown(() => folder.delete(recursive: true));

  test('Android 只取对应的正式版，损坏和取消都不留下可安装的半包，可重试并复核缓存', () async {
    final stalled = StreamController<List<int>>();
    final responses = [Stream.value(_bytes.reversed.toList()), stalled.stream, Stream.value(_bytes)].iterator;
    final request = _release(() {
      responses.moveNext();
      return responses.current;
    });
    final current = AndroidUpdate(apk, currentVersion: '3.1.0', request: request);
    expect(await current.check(), isNull);
    final update = AndroidUpdate(apk, currentVersion: '3.0.0', request: request);
    expect(await update.check(), '3.1.0');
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

  testWidgets('用户确认才下载、安装；拒绝后可再次授权，返回时继续安装而不重下', (tester) async {
    final library = await tester.runAsync(() => MobileLibrary.open(p.absolute('content'), folder.path));
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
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
      await tester.pump();
      final target = find.text(next).hitTestable();
      for (var i = 0; i < 100 && target.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();
      expect(target, findsOneWidget);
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
}
