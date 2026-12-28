import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/environment.dart';
import 'package:togata/sync/pairing.dart';
import 'package:togata/sync/transport.dart';

const _origin = 'https://mock-worker.mock-account.workers.dev';
const _code = '01234-56789-ABCDE-FGHJK-MNPQR-S5VSM';
const _fixtureQr = 'togata-sync:1:mock-worker.mock-account.workers.dev:$_code';
const _secrets = MethodChannel('app.togata.next/secrets');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('manual entry and QR share the same versioned identity and secrets', () {
    final manual = CloudPair.manual('  HTTPS://Mock-Worker.Mock-Account.workers.dev/ ', _code.toLowerCase());
    final scanned = CloudPair.scan(_fixtureQr);
    expect(manual.origin, _origin);
    expect(manual.code, _code);
    expect(manual.qr, _fixtureQr);
    expect(CloudPair.manual(_origin, _code.replaceAll('-', '  ')).qr, _fixtureQr);
    expect(manual.target.endpoint.toString(), '$_origin/v1/sync.dat');
    expect(manual.target.password, 'D-n-g6zeeSVCev_tDvS6kT3R4K-dwzoxB1Z4NI1wuh0');
    expect(manual.target.user, '29f3da388a7037f3ffcc67eacac72feb');
    expect(manual.passphrase, 'go6mqR65kjXoYHZ9u1bx7qGzYuONmjcnQrpIyXDf9dQ');
    expect(scanned.target.user, manual.target.user);
    expect(scanned.target.password, manual.target.password);
    expect(scanned.passphrase, manual.passphrase);
  });

  test('new pairings on the same worker use different sync spaces', () {
    final first = CloudPair.create(_origin);
    final second = CloudPair.create(_origin);
    expect(first.code, matches(r'^[0-9A-HJKMNP-TV-Z]{5}(?:-[0-9A-HJKMNP-TV-Z]{5}){5}$'));
    expect(first.target.endpoint, second.target.endpoint);
    expect(first.target.user, isNot(second.target.user));
    expect(first.target.password, isNot(second.target.password));
    expect(first.passphrase, isNot(first.target.password));
    expect(first.passphrase, isNot(second.passphrase));
    expect(CloudPair.scan(first.qr).target.user, first.target.user);
  });

  test('每次展示的扫码邀请独立，配对码和持久化空间保持不变', () {
    final original = CloudPair.scan(_fixtureQr);
    final first = CloudInvite.create(original);
    final another = CloudInvite.create(original);
    expect(first.id, isNot(another.id));
    final scanned = CloudInvite.scan(first.qr);
    expect(scanned.space.qr, _fixtureQr);
    expect(scanned.space.passphrase, original.passphrase);
    expect(scanned.id, first.id);
    expect(scanned.canJoin, isFalse);
    final fresh = CloudInvite.create(original, canJoin: true);
    expect(CloudInvite.scan(fresh.qr).canJoin, isTrue);
    for (final invalid in [_fixtureQr, '${first.qr}:other', first.qr.replaceFirst(first.id, 'invalid')]) {
      expect(() => CloudInvite.scan(invalid), throwsA(isA<SyncFailure>()));
    }
  });

  test('rejects malformed addresses, invalid checksums, and other QR types', () {
    for (final address in [
      'http://mock-worker.mock-account.workers.dev',
      'https://mock-worker.workers.dev',
      'https://mock-worker.mock-account.workers.dev.example.org',
      'https://mock-worker.mock-account.workers.dev:443',
      'https://mock-worker.mock-account.workers.dev/path',
      'https://mock-worker.mock-account.workers.dev/?query',
      'https://mock-worker.mock-account.workers.dev/#fragment',
      'https://-mock-worker.mock-account.workers.dev',
      'https://hidden@mock-worker.mock-account.workers.dev',
    ]) {
      expect(() => CloudPair.validateOrigin(address), throwsA(isA<SyncFailure>()));
    }
    final invalidChecksum = _code.substring(0, _code.length - 1) + '8';
    expect(() => CloudPair.manual('https://worker.other.workers.dev', _code), throwsA(isA<SyncFailure>()));
    expect(() => CloudPair.manual(_origin, invalidChecksum), throwsA(isA<SyncFailure>()));
    expect(() => CloudPair.manual(_origin, _code.replaceFirst('0', 'O')), throwsA(isA<SyncFailure>()));
    for (final qr in ['$_origin/$_code', _fixtureQr.replaceFirst(':1:', ':2:'), '$_fixtureQr:extra']) {
      expect(() => CloudPair.scan(qr), throwsA(isA<SyncFailure>()));
    }
  });

  test('protects pairing data on disk and keeps separate profiles independent', () async {
    final root = await Directory.systemTemp.createTemp('togata-pairing-');
    addTearDown(() => root.delete(recursive: true));
    final leftProfile = await Directory(p.join(root.path, 'left')).create();
    final rightProfile = await Directory(p.join(root.path, 'right')).create();
    final leftPaths = Paths(root.path, leftProfile.path);
    final rightPaths = Paths(root.path, rightProfile.path);
    final translations = File(leftPaths.secrets)..writeAsStringSync('fixture translations');
    final protected = <String, Uint8List>{};
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_secrets, (call) async {
      calls.add(call.method);
      final bytes = call.arguments as Uint8List;
      switch (call.method) {
        case 'encrypt':
          final handle = 'opaque-${protected.length}';
          protected[handle] = Uint8List.fromList(bytes);
          return utf8.encode(handle);
        case 'decrypt':
          final plain = protected[utf8.decode(bytes)];
          if (plain == null) throw PlatformException(code: 'vault', message: 'fixture internal error');
          return Uint8List.fromList(plain);
        default:
          throw MissingPluginException();
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_secrets, null));

    final left = CloudPairStore(leftPaths);
    final right = CloudPairStore(rightPaths);
    expect(await left.read(), isNull);
    expect(calls, isEmpty);
    await left.save(CloudPair.scan(_fixtureQr));
    final file = File(p.join(leftProfile.path, 'cloud-pair.dat'));
    expect(await file.readAsString(), 'opaque-0');
    expect(await translations.readAsString(), 'fixture translations');
    expect((await CloudPairStore(leftPaths).read())?.pair.qr, _fixtureQr);
    expect((await left.read())?.automatic, isNull);
    expect(await right.read(), isNull);
    final other = CloudPair.create(_origin);
    await right.save(other, automatic: true);
    expect((await CloudPairStore(rightPaths).read())?.automatic, isTrue);
    expect((await right.read())?.pair.qr, other.qr);
    await right.save(other, automatic: false);
    expect((await CloudPairStore(rightPaths).read())?.automatic, isFalse);

    await file.writeAsString('corrupt fixture');
    await expectLater(
      left.read(),
      throwsA(isA<SyncFailure>().having((error) => error.message, 'message', isNot(contains('fixture')))),
    );
    expect(await file.readAsString(), 'corrupt fixture');
    await left.forget();
    expect(await left.read(), isNull);
    expect(await translations.readAsString(), 'fixture translations');
    expect((await right.read())?.pair.qr, other.qr);
  });
}
