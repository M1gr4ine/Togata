import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/environment.dart';
import 'package:togata/mobile/translation.dart' show MobileTranslationStore;
import 'package:togata/player/translation.dart';
import 'package:togata/portable/api.dart';
import 'package:togata/portable/codec.dart';
import 'package:togata/portable/files.dart';

const _password = '模拟口令只供离线测试';
const _fixture = 'fixture-secret-abc';
const _channel = MethodChannel('app.togata.mobile/test-vault');
const _picker = MethodChannel('app.togata/mobile');
final _envelope = 'togata1.${'A' * 60}';

ApiProfile _profile(String name, {String key = _fixture, String model = 'model-1'}) =>
    ApiProfile(name: name, endpoint: 'https://service.invalid/v1', model: model, key: key, enabled: true);

Map<String, dynamic> _plainRow(String name) => {
  'name': name,
  'endpoint': 'https://service.invalid/v1',
  'model': 'model-1',
  'key': _fixture,
};

String _document(List<Object?> rows) =>
    jsonEncode({'kind': 'togata.translation-api', 'version': 1, 'profiles': rows});

/// Only opaque handles reach the test files. All synthetic vault payloads
/// remain in memory. Encryption and authentication run separately in Rust
/// tests and the standalone AOT + actual cdylib round trip.
class _Fixture {
  final payloads = <Uint8List>[];
  bool failRead = false, failWrite = false;
  String document = '';

  Uint8List protect(Uint8List bytes, {required bool decrypt}) {
    if (decrypt) {
      if (failRead) throw FormatException(_fixture);
      return Uint8List.fromList(payloads[bytes.single]);
    }
    if (failWrite) throw StateError(_fixture);
    payloads.add(Uint8List.fromList(bytes));
    return Uint8List.fromList([payloads.length - 1]);
  }

  Future<String> seal(String data, String passphrase) async {
    if (passphrase != _password) throw FormatException(_fixture);
    document = data;
    return _envelope;
  }

  Future<String> open(String data, String passphrase) async {
    if (passphrase != _password || data != _envelope) throw FormatException(_fixture);
    return document;
  }
}

final _sanitized = isA<FormatException>().having(
  (e) => [_password, _fixture, _envelope, 'service.invalid'].any(e.toString().contains),
  'contains private details',
  false,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root, folder;
  late Vault vault;
  late MobileTranslationStore store;
  late _Fixture fixture;
  late PortableApi desktop, mobile;

  setUp(() async {
    root = await Directory(p.absolute('_work', 'ultra-portable')).create(recursive: true);
    folder = await root.createTemp('profiles-');
    fixture = _Fixture();
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (!{'encrypt', 'decrypt'}.contains(call.method)) throw StateError('Unexpected method');
      return fixture.protect(call.arguments as Uint8List, decrypt: call.method == 'decrypt');
    });
    Paths paths(String device) {
      final data = Directory(p.join(folder.path, device))..createSync();
      return Paths(folder.path, data.path);
    }

    vault = Vault(paths('desktop'), fixture.protect);
    store = MobileTranslationStore(paths('mobile'), channel: _channel);
    desktop = PortableApi.desktop(vault, seal: fixture.seal, open: fixture.open);
    mobile = PortableApi.mobile(store, seal: fixture.seal, open: fixture.open);
  });
  tearDown(() async {
    for (final method in [_channel, _picker, SystemChannels.platform]) {
      messenger.setMockMethodCallHandler(method, null);
    }
    final actual = await folder.resolveSymbolicLinks();
    if (!p.isWithin(await root.resolveSymbolicLinks(), actual) ||
        !p.basename(actual).startsWith('profiles-')) {
      throw StateError('Unexpected fixture directory');
    }
    await folder.delete(recursive: true);
  });

  test('desktop export is opt-in per row, skips sensitive labels, omits keys by default', () async {
    final first = _profile('一');
    await vault.save([first, _profile('二'), _profile('密钥 $_fixture', key: 'other-fixture')], first.id);
    final rows = await desktop.forExport();
    expect(rows.skipped, 1);
    expect(rows.rows.length, 2);
    expect(rows.rows.toString().contains(_fixture), false);
    await expectLater(desktop.export(rows, {}, _password), throwsA(_sanitized));
    await expectLater(desktop.export(rows, {2}, _password), throwsA(_sanitized));
    await expectLater(desktop.export(rows, {0}, 'short'), throwsA(_sanitized));
    expect(fixture.document.isEmpty, true);
    final envelope = await desktop.export(rows, {0}, _password);
    final plain = jsonDecode(fixture.document) as Map;
    expect(plain.keys.toSet(), {'kind', 'version', 'profiles'});
    final row = (plain['profiles'] as List).single as Map;
    expect(row.keys.toSet(), {'name', 'endpoint', 'model'});
    expect(row['name'], '一');
    expect(fixture.document.contains(_fixture), false);
    final preview = await mobile.preview(envelope, _password);
    expect(preview.rows.single.hasKey, false);
    expect(File(store.paths.secrets).existsSync(), false);
    await mobile.confirm(preview, {0}, includeKeys: true);
    await store.load();
    expect(store.profiles.single.enabled, false);
    expect(store.profiles.single.key.isEmpty, true);
    expect(store.profiles.single.id == first.id, false);
    expect(store.currentId.isEmpty, true);
  });

  test('mobile to desktop keeps default and renames conflicts, repeated imports are idempotent', () async {
    final local = _profile('Home', model: 'local-model', key: 'retained-fixture');
    final remote = _profile('HOME');
    await vault.save([local], local.id);
    await store.save([remote, _profile('second')], remote.id);
    final available = await mobile.forExport();
    final data = await mobile.export(available, {0, 1}, _password, includeKeys: true);
    final preview = await desktop.preview(data, _password);
    expect(preview.rows.first.name, 'HOME (2)');
    expect(preview.rows.first.renamed, true);
    expect(preview.rows.first.hasKey, true);
    expect(preview.rows.toString().contains(_fixture), false);
    expect(vault.profiles.length, 1);
    await desktop.confirm(preview, {0}, includeKeys: true);
    vault.load();
    expect(vault.profiles.length, 2);
    expect(vault.currentId, local.id);
    expect(vault.current!.enabled, true);
    expect(vault.current!.key == local.key, true);
    expect(vault.profiles.last.enabled, false);
    expect(vault.profiles.last.key == remote.key, true);
    expect(vault.profiles.last.id == remote.id, false);
    expect(File(vault.paths.secrets).lengthSync(), 1);
    await expectLater(desktop.confirm(preview, {0}), throwsA(_sanitized));
    final again = await desktop.preview(data, _password);
    expect(again.skipped, 1);
    expect(again.rows.single.name, 'second');
    await desktop.confirm(again, {0});
    vault.load();
    expect(vault.profiles.last.key.isEmpty, true);
  });

  test('cancel, invalid preview, stale data and unavailable vault never replace local entries', () async {
    final original = _profile('existing');
    await store.save([original], original.id);
    fixture.document = _document([_plainRow('new')]);
    final canceled = await mobile.preview(_envelope, _password);
    mobile.cancel();
    await expectLater(mobile.confirm(canceled, {0}), throwsA(_sanitized));
    final old = await mobile.preview(_envelope, _password);
    await expectLater(mobile.preview(_envelope, 'wrong-test-password'), throwsA(_sanitized));
    await expectLater(mobile.confirm(old, {0}), throwsA(_sanitized));
    final stale = await mobile.preview(_envelope, _password);
    await store.save([original, _profile('concurrent')], original.id);
    await expectLater(mobile.confirm(stale, {0}), throwsA(_sanitized));
    final before = fixture.payloads.length;
    fixture.failRead = true;
    await expectLater(mobile.preview(_envelope, _password), throwsA(_sanitized));
    fixture.failRead = false;
    final ready = await mobile.preview(_envelope, _password);
    fixture.failWrite = true;
    await expectLater(mobile.confirm(ready, {0}), throwsA(_sanitized));
    expect(fixture.payloads.length, before);
    await store.load();
    expect(store.currentId, original.id);
    expect(store.profiles.last.name, 'concurrent');
  });

  test('credentials alone cannot create duplicate keyless rows or overwrite a local key', () async {
    final current = _profile('one', key: 'local-fixture');
    await vault.save([current], current.id);
    fixture.document = _document([_plainRow('ONE')]);
    final preview = await desktop.preview(_envelope, _password);
    expect(preview.rows.single.keyOnly, true);
    await expectLater(desktop.confirm(preview, {0}), throwsA(_sanitized));
    expect(vault.profiles.length, 1);
    await desktop.confirm(preview, {0}, includeKeys: true);
    vault.load();
    expect(vault.current!.key == current.key, true);
    expect(vault.profiles.last.key == _fixture, true);
    expect((await desktop.preview(_envelope, _password)).rows.isEmpty, true);
  });

  test('rejects unencrypted, oversized, cross-purpose and malformed input without leakage', () async {
    final row = _plainRow('one');
    for (final invalid in [
      _document([row]),
      '',
      'togata1.${'B' * (512 * 1024)}',
    ]) {
      await expectLater(desktop.preview(invalid, _password), throwsA(_sanitized));
    }
    for (final invalid in [
      'bad $_fixture',
      _document([row]).replaceFirst('translation-api', 'history'),
      _document([row]).replaceFirst('"version":1', '"version":2'),
      _document([row]).replaceFirst('"version":1', '"version":1,"history":[]'),
      _document([]),
      _document([row, _plainRow('ONE')]),
      _document(List.generate(21, (i) => _plainRow('item$i'))),
      _document([
        row,
        {..._plainRow('two'), 'model': _fixture, 'key': 'another-fixture'},
      ]),
      for (final fields in [
        {'id': 'reused'},
        {'enabled': true},
        {'password': _fixture},
        {'key': null},
        {'key': '\n'},
        {'model': 'bad id'},
        {'name': 'sk-abcdefghijkl'},
        {'endpoint': 'http://service.invalid/v1'},
        {'endpoint': 'https://user@service.invalid/v1'},
        {'endpoint': 'https://service.invalid/v1?token=$_fixture'},
        {'endpoint': 'https://service.invalid/%74oken'},
        {'endpoint': 'https://service.invalid/token/private'},
        {'endpoint': 'https://service.invalid/v1#fragment'},
      ])
        _document([
          {...row, ...fields},
        ]),
    ]) {
      fixture.document = invalid;
      await expectLater(desktop.preview(_envelope, _password), throwsA(_sanitized));
    }
    expect(fixture.payloads.isEmpty, true);
  });

  test('selection cannot overflow local capacity or overwrite a concurrently changed key', () async {
    final profiles = List.generate(19, (i) => _profile('entry$i'));
    await vault.save(profiles, profiles.first.id);
    fixture.document = _document([_plainRow('A'), _plainRow('B')]);
    final preview = await desktop.preview(_envelope, _password);
    expect(preview.capacity, 1);
    await expectLater(desktop.confirm(preview, {0, 1}), throwsA(_sanitized));
    await desktop.confirm(preview, {1}, includeKeys: true);
    expect(vault.profiles.length, 20);
    final full = await desktop.preview(_envelope, _password);
    expect(full.capacity, 0);
    await expectLater(desktop.confirm(full, {0}), throwsA(_sanitized));
    final available = await desktop.forExport();
    await vault.save([...vault.profiles.take(19), _profile('B', key: 'changed')], profiles.first.id);
    await expectLater(desktop.export(available, {19}, _password, includeKeys: true), throwsA(_sanitized));
  });

  test('file picker and clipboard are explicit, accept envelopes only and handle cancel safely', () async {
    const phone = PortableFiles(desktop: false);
    const computer = PortableFiles(desktop: true);
    var writes = 0;
    String? blob;
    messenger.setMockMethodCallHandler(_picker, (call) async {
      if (call.method == 'readPortable') {
        expect(call.arguments, isNull);
        return blob;
      }
      expect(call.method, 'writePortable');
      final args = call.arguments as Map;
      expect(args.keys.toSet(), {'name', 'data'});
      expect(args['name'], 'Togata-API.txt');
      expect(args['data'] == _envelope, true);
      writes++;
      return false;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': blob};
      expect(call.method, 'Clipboard.setData');
      expect(call.arguments['text'] == _envelope, true);
      writes++;
      return null;
    });
    expect(await phone.read(), isNull);
    blob = _fixture;
    for (final io in [phone, computer]) {
      await expectLater(io.read(), throwsA(_sanitized));
      await expectLater(io.write(_fixture), throwsA(_sanitized));
    }
    expect(writes, 0);
    blob = '$_envelope\r\n';
    expect(await phone.read() == _envelope, true);
    expect(await computer.read() == _envelope, true);
    expect(await phone.write(_envelope), false);
    expect(await computer.write(_envelope), true);
    expect(writes, 2);
  });

  test('codec guards reject invalid passwords, plain data and oversized input before native calls', () async {
    expect(PortableCodec.validPassphrase(_password), true);
    expect(PortableCodec.validPassphrase('1234567🔐'), true);
    for (final pass in ['short', '    1234567    ', '12345678\n', '\ud80012345678', '🔐' * 257]) {
      expect(PortableCodec.validPassphrase(pass), false);
      await expectLater(PortableCodec.seal(_fixture, pass), throwsA(_sanitized));
    }
    await expectLater(PortableCodec.open(_fixture, _password), throwsA(_sanitized));
    await expectLater(PortableCodec.seal('', _password), throwsA(_sanitized));
    await expectLater(PortableCodec.seal('x' * (16 * 1024 * 1024 + 1), _password), throwsA(_sanitized));
  });
}
