import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/environment.dart';
import 'package:togata/update.dart';

const _repo = 'https://github.com/M1gr4ine/Togata/releases/download';
const _zip = 'Togata-Windows-x64.zip';
const _version = '3.5.2';

void main() {
  late Directory sandbox, installations;
  late Paths paths;
  late File original, profile;

  setUp(() async {
    final work = Directory(p.normalize(p.absolute('.', '_work', 'win3', 'portable')));
    await work.create(recursive: true);
    sandbox = await work.createTemp('update-');
    installations = await Directory(p.join(sandbox.path, '安放 程序')).create();
    final old = Directory(p.join(installations.path, 'existing-install'));
    final data = Directory(p.join(sandbox.path, '单独的 资料目录'));
    await old.create();
    await data.create();
    paths = Paths(old.path, data.path);
    original = await File(p.join(old.path, 'Togata.exe')).writeAsString('old executable');
    profile = await File(p.join(data.path, 'library.json')).writeAsString('{"theme":"light","progress":172}');
  });

  tearDown(() async {
    await sandbox.delete(recursive: true);
  });

  test('official Windows x64 release installs into a fresh sibling, launching only on request', () async {
    final bytes = _package();
    final occupied = await Directory(p.join(installations.path, 'Togata-$_version')).create();
    final existing = await File(p.join(occupied.path, 'untouched.txt')).writeAsString('unrelated');
    final history = <Uri>[];
    final commands = <(String, List<String>, String)>[];
    final fixture = _fixture(
      bytes,
      seen: history,
      redirect: 'https://release-assets.githubusercontent.com/official/file',
    );
    final update = WindowsUpdate(
      paths,
      request: fixture,
      readVersion: (_) => _version,
      start: (file, args, folder) async {
        commands.add((file, args, folder));
      },
    );
    expect(await update.check(), _version);
    expect(update.downloadSize, bytes.length);
    expect(update.notes, '发行说明');
    expect(commands, isEmpty);
    final progress = <(int, int)>[];
    final installation = await update.download((written, size) => progress.add((written, size)));
    expect(update.preparedDirectory, installation);
    expect(p.dirname(installation), installations.path);
    expect(installation, isNot(occupied.path));
    expect(await existing.readAsString(), 'unrelated');
    expect(await original.readAsString(), 'old executable');
    expect(await profile.readAsString(), '{"theme":"light","progress":172}');
    expect(progress.last, (bytes.length, bytes.length));
    expect(await File(p.join(installation, 'data', 'app.so')).exists(), isTrue);
    expect(history.map((uri) => uri.host), [
      'api.github.com',
      'github.com',
      'github.com',
      'release-assets.githubusercontent.com',
    ]);
    expect(commands, isEmpty);
    final reference = File(p.join(installation, Paths.profileLinkName));
    expect(await reference.readAsString(), paths.profile);
    await reference.writeAsString(sandbox.path);
    await expectLater(update.launch(), throwsA(isA<FileSystemException>()));
    expect(commands, isEmpty);
    await reference.writeAsString(paths.profile);
    await update.launch();
    expect(commands.single.$1, p.join(installation, 'Togata.exe'));
    expect(commands.single.$2, ['--updated-from', p.basename(paths.installation)]);
    expect(commands.single.$3, installation);
    expect(Paths.fromArgs(commands.single.$2, executable: commands.single.$1).profile, paths.profile);
    expect(Paths.fromArgs([], executable: commands.single.$1).profile, paths.profile);
    expect(
      await WindowsUpdate.redirectShortcut(paths, 'other-sibling', desktop: sandbox.path, confirmed: false),
      isFalse,
    );
  });

  test(
    'updated portable installation follows the original userdata, including after moving both folders',
    () async {
      final portable = Paths.fromArgs([], executable: original.path);
      await Directory(portable.profile).create();
      await File(portable.library).writeAsString('{"appearance":"editorial-light"}');
      final update = WindowsUpdate(portable, request: _fixture(_package()), readVersion: (_) => _version);
      await update.check();
      final installation = await update.download((_, _) {});
      final reference = File(p.join(installation, Paths.profileLinkName));
      expect(await reference.readAsString(), p.relative(portable.profile, from: installation));
      expect(Paths.fromArgs([], executable: p.join(installation, 'Togata.exe')).profile, portable.profile);

      final saved = await installations.rename(p.join(sandbox.path, '移动到 新位置'));
      final executable = p.join(saved.path, p.basename(installation), 'Togata.exe');
      final reopened = Paths.fromArgs([], executable: executable);
      expect(await File(reopened.library).readAsString(), '{"appearance":"editorial-light"}');
      await Directory(reopened.profile).rename(p.join(saved.path, '移开的 资料'));
      expect(() => Paths.fromArgs([], executable: executable), throwsA(isA<FileSystemException>()));
      expect(await Directory(p.join(p.dirname(executable), 'userdata')).exists(), isFalse);
    },
  );

  test('reject old, prerelease, forged asset URL and conflicting official checksums', () async {
    final bytes = _package();
    final old = WindowsUpdate(paths, request: _fixture(bytes, version: '2.0.0'));
    expect(await old.check(), isNull);
    final prerelease = WindowsUpdate(paths, request: _fixture(bytes, prerelease: true));
    expect(await prerelease.check(), isNull);
    final forged = WindowsUpdate(
      paths,
      request: _fixture(bytes, assetUrl: 'https://untrusted.example.org/$_zip'),
    );
    await expectLater(forged.check(), throwsFormatException);
    final disagreement = WindowsUpdate(
      paths,
      request: _fixture(bytes, advertisedDigest: 'sha256:${'0' * 64}'),
    );
    await expectLater(disagreement.check(), throwsFormatException);
    final stableOverDev = WindowsUpdate(
      paths,
      currentVersion: '3.0.0-dev.1',
      request: _fixture(bytes, version: '3.0.0'),
    );
    expect(await stableOverDev.check(), '3.0.0');
    final sameStable = WindowsUpdate(paths, request: _fixture(bytes, version: desktopVersion));
    expect(await sameStable.check(), isNull);
  });

  test(
    'wrong download hash and untrusted redirects do not leave an installation or temporary files',
    () async {
      final bytes = _package();
      final corrupted = Uint8List.fromList(bytes)..[16] ^= 1;
      final bad = WindowsUpdate(
        paths,
        request: _fixture(bytes, downloadBytes: corrupted),
        readVersion: (_) => _version,
      );
      expect(await bad.check(), _version);
      await expectLater(bad.download((_, _) {}), throwsFormatException);
      final seen = <Uri>[];
      final redirected = WindowsUpdate(
        paths,
        request: _fixture(bytes, redirect: 'https://untrusted.example.org/file', seen: seen),
      );
      expect(await redirected.check(), _version);
      await expectLater(redirected.download((_, _) {}), throwsFormatException);
      expect(seen.every((uri) => uri.host != 'untrusted.example.org'), isTrue);
      expect(await installations.list().length, 1);
    },
  );

  test('archives reject path escapes, links, casing collisions and incomplete versions', () async {
    for (final unsafe in [
      (path: 'Togata/../escaped.exe', mode: 0x8000),
      (path: 'Togata/content/other.json', mode: 0xa000),
      (path: 'Togata/content/NUL.json', mode: 0x8000),
      (path: 'Togata/data/app.so:malicious', mode: 0x8000),
      (path: 'Togata/content/FILMS.json', mode: 0x8000),
      (path: 'Togata/UserData/library.json', mode: 0x8000),
      (path: 'Togata/userdata.path', mode: 0x8000),
      (path: 'Togata/content/extra/UserData/private.txt', mode: 0x8000),
      (path: 'Togata/content/custom/library.json', mode: 0x8000),
    ]) {
      final bytes = _package(unsafe: unsafe);
      final update = WindowsUpdate(paths, request: _fixture(bytes), readVersion: (_) => _version);
      await update.check();
      await expectLater(update.download((_, _) {}), throwsFormatException, reason: unsafe.path);
    }
    for (final (archive, version) in [
      (_package(missing: 'libmpv-2.dll'), _version),
      (_package(missing: 'media/togata_core.dll'), _version),
      (_package(missing: 'licenses/Togata-GPL-3.0.txt'), _version),
      (_package(), '3.5.1'),
      (_package(x64: false), _version),
    ]) {
      final update = WindowsUpdate(paths, request: _fixture(archive), readVersion: (_) => version);
      await update.check();
      await expectLater(update.download((_, _) {}), throwsFormatException);
    }
    expect(await installations.list().length, 1);
  });

  test('cancel stops a pending stream and allows retry without touching the prior version', () async {
    final bytes = _package();
    final opened = Completer<void>();
    final stream = StreamController<List<int>>();
    var first = true;
    final fixture = _fixture(
      bytes,
      slow: () {
        if (!first) return Stream.value(bytes);
        first = false;
        opened.complete();
        return stream.stream;
      },
    );
    final update = WindowsUpdate(paths, request: fixture, readVersion: (_) => _version);
    expect(await update.check(), _version);
    final pending = expectLater(update.download((_, _) {}), throwsA(isA<UpdateCancelled>()));
    await opened.future;
    update.cancel();
    await pending;
    unawaited(stream.close());
    expect(await installations.list().length, 1);
    expect(await Directory(await update.download((_, _) {})).exists(), isTrue);
    expect(await original.readAsString(), 'old executable');
  });
}

Uint8List _package({({String path, int mode})? unsafe, String? missing, bool x64 = true}) {
  final archive = Archive();
  for (final name in windowsUpdateRequiredFiles.where((path) => path != missing)) {
    final pe = name.endsWith('.exe') || name.endsWith('.dll');
    final bytes = pe ? _pe(x64) : utf8.encode('Synthetic package fixture: $name');
    archive.addFile(ArchiveFile('Togata/$name', bytes.length, bytes)..mode = 0x81a4);
  }
  if (unsafe != null) {
    final bytes = utf8.encode('Synthetic extra');
    archive.addFile(ArchiveFile(unsafe.path, bytes.length, bytes)..mode = unsafe.mode);
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Uint8List _pe(bool x64) {
  final bytes = ByteData(96);
  bytes.setUint16(0, 0x5a4d, Endian.little);
  bytes.setUint32(60, 64, Endian.little);
  bytes.setUint32(64, 0x4550, Endian.little);
  bytes.setUint16(68, x64 ? 0x8664 : 0x14c, Endian.little);
  bytes.setUint16(88, x64 ? 0x20b : 0x10b, Endian.little);
  return bytes.buffer.asUint8List();
}

UpdateRequest _fixture(
  Uint8List good, {
  String version = _version,
  bool prerelease = false,
  String? assetUrl,
  String? advertisedDigest,
  Uint8List? downloadBytes,
  String? redirect,
  List<Uri>? seen,
  Stream<List<int>> Function()? slow,
}) {
  final hash = sha256.convert(good).toString();
  final checksum = utf8.encode('$hash  $_zip\n');
  final tag = 'v$version';
  final updates = utf8.encode(
    jsonEncode({
      'tag_name': tag,
      'prerelease': prerelease,
      'draft': false,
      'body': '发行说明',
      'assets': [
        {
          'name': _zip,
          'state': 'uploaded',
          'size': good.length,
          'digest': advertisedDigest ?? 'sha256:$hash',
          'browser_download_url': assetUrl ?? '$_repo/$tag/$_zip',
        },
        {
          'name': 'SHA256SUMS.txt',
          'state': 'uploaded',
          'size': checksum.length,
          'browser_download_url': '$_repo/$tag/SHA256SUMS.txt',
        },
      ],
    }),
  );
  UpdateResponse response(List<int> body) =>
      (status: 200, length: body.length, location: null, body: Stream.value(body));
  return (uri) async {
    seen?.add(uri);
    if (uri.host == 'api.github.com') return response(updates);
    if (uri.path.endsWith('SHA256SUMS.txt')) return response(checksum);
    if (uri.host == 'github.com' && redirect != null)
      return (status: 302, length: 0, location: redirect, body: const Stream<List<int>>.empty());
    return slow == null
        ? response(downloadBytes ?? good)
        : (status: 200, length: good.length, location: null, body: slow());
  };
}
