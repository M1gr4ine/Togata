import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show AlertDialog, AppLifecycleState, MaterialApp, Scaffold;
import 'package:path/path.dart' as p;
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/startup_update.dart';
import 'package:togata/update.dart';

import '../tool/package_check.dart' show verifyWindowsBundleFiles;

const _repo = 'https://github.com/M1gr4ine/Togata/releases/download';
const _api = 'https://togata-sync.togata.workers.dev/v1/releases';
const _list = '$_api/1';
const _zip = 'Togata-Windows-x64.zip';
const _version = '3.5.2';
const _windowsX64Images = [
  'Togata.exe',
  'flutter_windows.dll',
  'libmpv-2.dll',
  'media/togata_core.dll',
  'togata-stream.exe',
];

void main() {
  late Directory sandbox, installations;
  late Paths paths;
  late File original, profile;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('togata-win-update-');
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

  testWidgets('跳过仅作用于启动提醒，重开不下载清单，手动仍能检查，同版本转正再提醒', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    final bytes = _package(), requests = <Uri>[];
    const beta = '$_version-beta.2';
    WindowsUpdate release(String version) => WindowsUpdate(
      paths,
      currentVersion: '3.5.1',
      request: _fixture(
        bytes,
        seen: requests,
        listing: [_releaseInfo(bytes, version: version, prerelease: version == beta)],
      ),
    );
    final prefs = Profile(paths)..betaUpdates = true;
    Future<void> launch(Profile local, WindowsUpdate update, {required bool shouldPrompt, bool skip = false}) async {
      final check = StartupUpdate();
      Future<void> start() => check.run(
        context,
        local,
        create: () => update,
        onUpdate: (_) async => fail('不应开始下载'),
      );
      var finished = false;
      final pending = start().whenComplete(() => finished = true);
      await start();
      final dialog = find.byType(AlertDialog);
      for (var i = 0; i < 100 && !finished && dialog.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>(() {}));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();
      expect(dialog, shouldPrompt ? findsOneWidget : findsNothing);
      if (shouldPrompt) {
        expect(find.textContaining(update.version), findsOneWidget);
        if (skip) {
          await tester.tap(find.text('跳过此版本'));
        } else {
          await tester.binding.handlePopRoute();
        }
        await tester.pumpAndSettle();
        for (var i = 0; i < 100 && !finished; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
      }
      expect(finished, isTrue);
      await pending;
      expect(dialog, findsNothing);
    }

    await launch(prefs, release(beta), shouldPrompt: true, skip: true);
    expect(requests.map((u) => u.toString()), [_list, '$_repo/v$beta/SHA256SUMS.txt']);
    final reopened = Profile.read(paths);
    expect(reopened.isUpdateSkipped(beta), isTrue);
    requests.clear();
    final manual = release(beta);
    await launch(reopened, manual, shouldPrompt: false);
    expect(requests.map((u) => u.toString()), [_list]);
    expect(await tester.runAsync(() => manual.check(includeBeta: reopened.betaUpdates)), beta);
    requests.clear();
    await launch(reopened, release(_version), shouldPrompt: true);
    expect(requests.map((u) => u.toString()), [_list, '$_repo/v$_version/SHA256SUMS.txt']);
    expect(reopened.isUpdateSkipped(_version), isFalse);
  });

  testWidgets('启动检查返回时若已切换渠道、进入放映或切到后台，不再打断用户', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    for (final reason in ['channel', 'playing', 'inactive']) {
      final prefs = Profile(paths);
      var playing = false;
      final fixture = _fixture(_package());
      final update = WindowsUpdate(
        paths,
        currentVersion: '3.5.1',
        request: (uri) {
          if (reason == 'channel') prefs.betaUpdates = true;
          if (reason == 'playing') playing = true;
          return fixture(uri);
        },
      );
      tester.binding.handleAppLifecycleStateChanged(
        reason == 'inactive' ? AppLifecycleState.inactive : AppLifecycleState.resumed,
      );
      await tester.runAsync(
        () => StartupUpdate().run(
          context,
          prefs,
          create: () => update,
          canShow: () => !playing,
          onUpdate: (_) async => fail('不应开始下载'),
        ),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(update.version, _version);
      expect(find.byType(AlertDialog), findsNothing, reason: reason);
      expect(prefs.isUpdateSkipped(_version), isFalse);
    }
  });

  testWidgets('启动时断网、没有更高版本或校验不通过均不弹窗', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    final bytes = _package();
    for (final request in <UpdateRequest>[
      (_) async => throw const SocketException('offline'),
      _fixture(bytes, version: '3.0.0'),
      _fixture(bytes, advertisedDigest: 'sha256:${'0' * 64}'),
    ]) {
      await tester.runAsync(
        () => StartupUpdate().run(
          context,
          Profile(paths),
          create: () => WindowsUpdate(paths, currentVersion: '3.5.1', request: request),
          onUpdate: (_) async => fail('不应开始下载'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    }
  });

  test('official Windows x64 release installs into a fresh sibling, launching only on request', () async {
    final bytes = _package();
    final oldMedia = await Directory(p.join(paths.installation, 'media')).create();
    final previous = await File(p.join(oldMedia.path, 'Togata.Media.exe')).writeAsString('legacy');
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
    expect(await previous.readAsString(), 'legacy');
    final media = Directory(p.join(installation, 'media'));
    expect(await media.list().map((entry) => p.basename(entry.path)).toList(), ['togata_core.dll']);
    expect(progress.last, (bytes.length, bytes.length));
    expect(await File(p.join(installation, 'data', 'app.so')).exists(), isTrue);
    expect(history.map((uri) => uri.host), [
      'togata-sync.togata.workers.dev',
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
    final stale = await File(p.join(media.path, 'coreclr.dll')).writeAsString('legacy');
    await expectLater(update.launch(), throwsA(isA<FileSystemException>()));
    expect(commands, isEmpty);
    await stale.delete();

    for (final name in [..._windowsX64Images, 'data/app.so', Paths.profileLinkName]) {
      final file = File(p.join(installation, name));
      final contents = await file.readAsBytes();
      await file.delete();
      await expectLater(update.launch(), throwsA(isA<FileSystemException>()), reason: 'missing $name');
      final wrongType = await Directory(file.path).create();
      await expectLater(update.launch(), throwsA(isA<FileSystemException>()), reason: 'directory at $name');
      await wrongType.delete();
      await file.writeAsBytes(contents);
    }
    expect(commands, isEmpty);
    await update.launch();
    expect(commands.single.$1, p.join(installation, 'Togata.exe'));
    expect(commands.single.$2, ['--updated-from', p.basename(paths.installation)]);
    expect(commands.single.$3, installation);
    expect(Paths.fromArgs(commands.single.$2, executable: commands.single.$1).profile, paths.profile);
    expect(Paths.fromArgs([], executable: commands.single.$1).profile, paths.profile);
    expect(await original.readAsString(), 'old executable');
    expect(await profile.readAsString(), '{"theme":"light","progress":172}');
    expect(
      await WindowsUpdate.redirectShortcut(paths, 'other-sibling', desktop: sandbox.path, confirmed: false),
      isFalse,
    );
  });

  test('重复下载复用同资料的完整校验包，保留被修改或换过资料的目录', () async {
    final fixture = _fixture(_package());
    Future<String> download() async {
      final update = WindowsUpdate(paths, request: fixture, readVersion: (_) => _version);
      await update.check();
      return update.download((_, _) {});
    }

    final first = await download();
    expect(await download(), first);
    expect(await installations.list().length, 2);
    final app = File(p.join(first, 'data', 'app.so'));
    final bytes = await app.readAsBytes();
    await app.writeAsBytes([...bytes]..[0] ^= 1);
    final second = await download();
    expect(second, isNot(first));
    expect(await app.readAsBytes(), isNot(bytes));
    await app.writeAsBytes(bytes);
    final link = File(p.join(first, Paths.profileLinkName));
    await link.writeAsString(sandbox.path);
    expect(await download(), second);
    expect(await installations.list().length, 3);
    expect(await link.readAsString(), sandbox.path);
  });

  group('Windows 更新后清理', () {
    const current = '3.5.2-beta.10';
    late File zip;
    late Map<String, String> versions;
    late WindowsUpdate updater;
    late Directory active;

    Directory install(String version, {String suffix = '', String? reference}) {
      final root = Directory(p.join(installations.path, 'Togata-$version$suffix'));
      extractWindowsBundle(zip.path, root.path, version, inspectVersion: (_) => version);
      versions[root.path] = version;
      File(p.join(root.path, Paths.profileLinkName))
          .writeAsStringSync(reference ?? p.relative(paths.profile, from: root.path));
      return root;
    }

    String readVersion(String exe) => versions[p.dirname(exe)]!;

    setUp(() {
      versions = {};
      zip = File(p.join(sandbox.path, _zip))..writeAsBytesSync(_package());
      active = install(current, suffix: '-53f6d244');
      // Normal shortcuts can pass --profile, so linkedProfile alone is insufficient.
      updater = WindowsUpdate(
        Paths(active.path, paths.profile),
        currentVersion: current,
        readVersion: readVersion,
      );
    });

    test('清理旧版和完全相同的副本，保留当前、不同内容、更新版和非更新目录', () async {
      final old = install('3.5.1', reference: paths.profile);
      final beta = install('3.5.2-beta.2', suffix: '-89abcdef');
      final duplicate = install(current);
      final changed = install(current, suffix: '-12345678');
      File(p.join(changed.path, 'data', 'app.so')).writeAsStringSync('local build');
      final stable = install(_version);
      final newer = install('3.5.2-beta.11');
      final manual = install('3.5.0', suffix: '-backup');
      expect(await updater.cleanupPrevious(desktop: sandbox.path), 3);
      for (final root in [old, beta, duplicate]) {
        expect(root.existsSync(), isFalse, reason: root.path);
      }
      for (final root in [active, changed, stable, newer, manual]) {
        expect(File(p.join(root.path, 'Togata.exe')).existsSync(), isTrue);
      }
      expect(await updater.cleanupPrevious(desktop: sandbox.path), 0);
      expect(await original.readAsString(), 'old executable');
      expect(await profile.readAsString(), '{"theme":"light","progress":172}');
    });

    test('跳过其他资料、不完整的包、版本冲突、额外文件、资料目录和链接', () async {
      final other = install('3.4.0', reference: sandbox.path);
      final missing = install('3.4.1');
      File(p.join(missing.path, 'data', 'app.so')).deleteSync();
      final mismatch = install('3.4.2');
      versions[mismatch.path] = '3.4.3';
      final personal = install('3.4.3');
      final note = File(p.join(personal.path, 'content', 'movie.mp4'))..writeAsStringSync('mine');
      final portable = install('3.4.4');
      Directory(p.join(portable.path, 'userdata')).createSync();
      final linked = install('3.4.5');
      final junction = Link(p.join(linked.path, 'content', 'images'));
      if (Platform.isWindows) {
        final result = await Process.run(
          'powershell.exe',
          [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            r'New-Item -ItemType Junction -Path $env:TEST_LINK -Target $env:TEST_TARGET -ErrorAction Stop',
          ],
          environment: {'TEST_LINK': junction.path, 'TEST_TARGET': paths.profile},
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
      } else {
        junction.createSync(paths.profile);
      }
      final unbound = install('3.4.6');
      File(p.join(unbound.path, Paths.profileLinkName)).deleteSync();
      final invalid = install('3.4.8');
      File(p.join(invalid.path, 'libmpv-2.dll')).writeAsBytesSync(_pe(false));
      final safe = install('3.4.7');
      expect(await updater.cleanupPrevious(desktop: sandbox.path), 1);
      expect(safe.existsSync(), isFalse);
      for (final root in [other, missing, mismatch, personal, portable, linked, unbound, invalid]) {
        expect(File(p.join(root.path, 'Togata.exe')).existsSync(), isTrue);
      }
      expect(note.readAsStringSync(), 'mine');
      expect(junction.existsSync(), isTrue);
      expect(profile.existsSync(), isTrue);
    });

    test('新版本资料不符、包不完整或版本不符时不作清理', () async {
      final old = install('3.5.1');
      versions[active.path] = '3.5.1';
      expect(await updater.cleanupPrevious(desktop: sandbox.path), 0);
      versions[active.path] = current;
      final link = File(p.join(active.path, Paths.profileLinkName));
      link.writeAsStringSync(sandbox.path);
      expect(await updater.cleanupPrevious(desktop: sandbox.path), 0);
      link.writeAsStringSync(paths.profile);
      File(p.join(active.path, 'media', 'togata_core.dll')).deleteSync();
      expect(await updater.cleanupPrevious(desktop: sandbox.path), 0);
      expect(old.existsSync(), isTrue);
    });

    test('旧快捷方式和正在使用的组件会阻止删除，之后可重试', () async {
      final old = install('3.5.1');
      // WScript inspects the target's PE resources when saving a shortcut.
      final systemExe = File(p.join(Platform.environment['SystemRoot']!, 'System32', 'where.exe'));
      for (final directory in [old, active]) {
        await systemExe.copy(p.join(directory.path, 'Togata.exe'));
      }
      final desktop = await sandbox.createTemp('desktop-');
      final shortcut = File(p.join(desktop.path, 'Togata.lnk'));
      final result = await Process.run(
        'powershell.exe',
        [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          r'$link = (New-Object -ComObject WScript.Shell).CreateShortcut($env:TEST_LINK); '
              r'$link.TargetPath = $env:TEST_OLD; $link.Save()',
        ],
        environment: {'TEST_LINK': shortcut.path, 'TEST_OLD': p.join(old.path, 'Togata.exe')},
      );
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(shortcut.existsSync(), isTrue);
      final older = install('3.5.0');
      expect(await updater.cleanupPrevious(desktop: desktop.path), 1);
      expect(older.existsSync(), isFalse);
      expect(old.existsSync(), isTrue);
      expect(
        await WindowsUpdate.redirectShortcut(
          updater.paths,
          p.basename(old.path),
          desktop: desktop.path,
          confirmed: true,
        ),
        isTrue,
      );
      final held = File(p.join(old.path, 'data', 'app.so')).openSync();
      try {
        expect(await updater.cleanupPrevious(desktop: desktop.path), 0);
        expect(File(p.join(old.path, 'Togata.exe')).existsSync(), isTrue);
      } finally {
        held.closeSync();
      }
      expect(await updater.cleanupPrevious(desktop: desktop.path), 1);
      expect(old.existsSync(), isFalse);
    }, skip: !Platform.isWindows);
  });

  test('extraction refuses to merge new files into an existing installation', () async {
    final zip = await File(p.join(sandbox.path, _zip)).writeAsBytes(_package());
    expect(
      () => extractWindowsBundle(zip.path, paths.installation, _version, inspectVersion: (_) => _version),
      throwsA(isA<FileSystemException>()),
    );
    expect(await original.readAsString(), 'old executable');
    expect(await Directory(paths.installation).list().length, 1);
  });

  test('package audit compares every extracted path and byte, excluding only the source profile', () async {
    final zip = await File(p.join(sandbox.path, _zip)).writeAsBytes(_package());
    final app = Directory(p.join(sandbox.path, 'build'));
    final extracted = Directory(p.join(sandbox.path, 'extracted'));
    for (final dir in [app, extracted]) {
      extractWindowsBundle(zip.path, dir.path, _version, inspectVersion: (_) => _version);
    }
    await Directory(p.join(app.path, 'userdata')).create();
    await File(p.join(app.path, 'userdata', 'library.json')).writeAsString('local');
    await File(p.join(app.path, 'userdata.path')).writeAsString('userdata');
    expect(await verifyWindowsBundleFiles(app, extracted), windowsUpdateRequiredFiles.length);
    final extra = await File(p.join(app.path, 'media', 'MonoTorrent.dll')).writeAsString('legacy');
    await expectLater(verifyWindowsBundleFiles(app, extracted), throwsStateError);
    await extra.delete();
    final included = await File(p.join(extracted.path, 'userdata.path')).writeAsString('userdata');
    await expectLater(verifyWindowsBundleFiles(app, extracted), throwsStateError);
    await included.delete();
    final core = File(p.join(extracted.path, 'media', 'togata_core.dll'));
    await core.writeAsBytes(_pe(false));
    await expectLater(verifyWindowsBundleFiles(app, extracted), throwsStateError);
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
    final sameStable = WindowsUpdate(paths, currentVersion: _version, request: _fixture(bytes));
    expect(await sameStable.check(), isNull);
  });

  test('Beta opt-in selects by version and skips drafts and Betas without this platform', () async {
    const current = '3.6.0-beta.2', beta = '3.6.0-beta.10';
    final bytes = _package(), history = <Uri>[];
    final update = WindowsUpdate(
      paths,
      currentVersion: current,
      request: _fixture(
        bytes,
        version: '3.5.9',
        seen: history,
        listing: [
          _releaseInfo(bytes, version: beta, prerelease: true),
          _releaseInfo(bytes, version: '3.6.0-beta.9', prerelease: true),
          _releaseInfo(bytes, version: current, prerelease: true),
          _releaseInfo(bytes, version: '3.5.10'),
          {'draft': true, 'prerelease': true, 'tag_name': 'v9.0.0-beta.1'},
          {'draft': false, 'prerelease': true, 'tag_name': 'v8.0.0-beta.1', 'assets': []},
          _releaseInfo(bytes, version: '7.0.0-rc.1', prerelease: true),
          _releaseInfo(bytes, version: '7.0.0-beta.0', prerelease: true),
        ],
      ),
      readVersion: (_) => beta,
    );
    expect(await update.check(), isNull);
    expect(history.map((uri) => uri.toString()), ['$_api/latest']);
    expect(await update.check(includeBeta: true), beta);
    final installed = await update.download((_, _) {});
    expect(p.basename(installed), 'Togata-$beta');
    expect(history.map((uri) => uri.toString()), [
      '$_api/latest',
      _list,
      '$_repo/v$beta/SHA256SUMS.txt',
      '$_repo/v$beta/$_zip',
    ]);
    expect(await update.check(), isNull);
    await expectLater(update.download((_, _) {}), throwsStateError);
  });

  test('the formal release upgrades the same Beta with either channel', () async {
    final bytes = _package();
    final update = WindowsUpdate(
      paths,
      currentVersion: '$_version-beta.10',
      request: _fixture(
        bytes,
        listing: [
          _releaseInfo(bytes, version: '$_version-beta.11', prerelease: true),
          _releaseInfo(bytes, version: _version),
        ],
      ),
      readVersion: (_) => _version,
    );
    expect(await update.check(includeBeta: true), _version);
    expect(await update.check(), _version);
    expect(p.basename(await update.download((_, _) {})), 'Togata-$_version');
  });

  test('Beta list errors and invalid update metadata prevent checking or downloading an update', () async {
    const beta = '3.8.0-beta.10';
    final bytes = _package();
    final release = _releaseInfo(bytes, version: beta, prerelease: true);
    final assets = release['assets'] as List<Map<String, Object?>>;
    for (final listing in <Object>[
      release,
      [null],
      [{...release, 'tag_name': 'v3.8.0'}],
      [{...release, 'prerelease': false}],
      [{...release, 'assets': [...assets, assets.first]}],
      [{...release, 'assets': [assets.first]}],
      [
        {
          ...release,
          'assets': [{...assets.first, 'state': 'new'}, assets.last],
        },
      ],
      [_releaseInfo(bytes, version: beta, prerelease: true, assetUrl: 'https://other.example/$_zip')],
      [_releaseInfo(bytes, version: beta, prerelease: true, advertisedDigest: 'sha256:${'0' * 64}')],
    ]) {
      final update = WindowsUpdate(
        paths,
        request: _fixture(bytes, listing: listing),
      );
      await expectLater(update.check(includeBeta: true), throwsFormatException);
      await expectLater(update.download((_, _) {}), throwsStateError);
    }

    for (final location in ['https://other.example/releases', 'https://github.com/M1gr4ine/Togata/releases']) {
      final redirect = WindowsUpdate(
        paths,
        request: (uri) async {
          expect(uri.toString(), _list);
          return (status: 302, length: 0, location: location, body: const Stream<List<int>>.empty());
        },
      );
      await expectLater(redirect.check(includeBeta: true), throwsFormatException);
    }
  });

  test('macOS 在缓存列表里跳过缺包的 Beta，向 GitHub 核验正式版并打开发布页', () async {
    const mac = 'Togata-macOS.zip';
    final bytes = _package(), seen = <Uri>[];
    final update = AppleUpdate(
      mac,
      currentVersion: '3.5.1',
      request: _fixture(
        bytes,
        seen: seen,
        assetName: mac,
        listing: [
          _releaseInfo(bytes, version: '3.6.0-beta.1', prerelease: true),
          _releaseInfo(bytes, version: _version, assetName: mac),
        ],
      ),
    );
    expect(await update.check(includeBeta: true), _version);
    expect(seen.map((uri) => uri.toString()), [_list, '$_repo/v$_version/SHA256SUMS.txt']);
    expect(update.releasePage.toString(), 'https://github.com/M1gr4ine/Togata/releases/tag/v$_version');
  });

  test('a full release page checks the next page instead of relying on list order', () async {
    final bytes = _package(), history = <Uri>[];
    final update = WindowsUpdate(
      paths,
      request: _fixture(
        bytes,
        listing: List.generate(
          100,
          (index) => _releaseInfo(bytes, version: '3.5.$index-beta.1', prerelease: true),
        ),
        nextPage: [_releaseInfo(bytes, version: '3.6.0')],
        seen: history,
      ),
    );
    expect(await update.check(includeBeta: true), '3.6.0');
    expect(history.map((uri) => uri.toString()), [
      _list,
      '$_api/2',
      '$_repo/v3.6.0/SHA256SUMS.txt',
    ]);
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
      for (final target in ['https://untrusted.example.org/file', '$_api/latest']) {
        final seen = <Uri>[];
        final redirected = WindowsUpdate(paths, request: _fixture(bytes, redirect: target, seen: seen));
        expect(await redirected.check(), _version);
        await expectLater(redirected.download((_, _) {}), throwsFormatException);
        expect(seen, [
          Uri.parse('$_api/latest'),
          Uri.parse('$_repo/v$_version/SHA256SUMS.txt'),
          Uri.parse('$_repo/v$_version/$_zip'),
        ]);
      }
      expect(await installations.list().length, 1);
    },
  );

  test('archives reject path escapes, links, casing collisions and incomplete versions', () async {
    for (final unsafe in [
      (path: 'Togata/../escaped.exe', mode: 0x8000),
      (path: 'Togata/content/other.json', mode: 0xa000),
      (path: 'Togata/content/NUL.json', mode: 0x8000),
      (path: 'Togata/data/app.so:malicious', mode: 0x8000),
      (path: 'Togata/content/DISCOVER.json', mode: 0x8000),
      (path: 'Togata/UserData/library.json', mode: 0x8000),
      (path: 'Togata/userdata.path', mode: 0x8000),
      (path: 'Togata/content/extra/UserData/private.txt', mode: 0x8000),
      (path: 'Togata/content/custom/library.json', mode: 0x8000),
      (path: 'Togata/media/Togata.Media.exe', mode: 0x8000),
      (path: 'Togata/media/subfolder/togata_core.dll', mode: 0x8000),
      (path: 'Togata/licenses/dotnet/THIRD-PARTY-NOTICES.TXT', mode: 0x8000),
    ]) {
      final bytes = _package(unsafe: unsafe);
      final update = WindowsUpdate(paths, request: _fixture(bytes), readVersion: (_) => _version);
      await update.check();
      await expectLater(update.download((_, _) {}), throwsFormatException, reason: unsafe.path);
    }
    for (final (archive, version) in [
      (_package(missing: 'libmpv-2.dll'), _version),
      (_package(missing: 'media/togata_core.dll'), _version),
      (_package(missing: 'togata-stream.exe'), _version),
      (_package(missing: 'content/series.json'), _version),
      (_package(missing: 'licenses/Togata-GPL-3.0.txt'), _version),
      (_package(missing: 'licenses/Flutter.txt'), _version),
      (_package(missing: 'data/flutter_assets/NOTICES.Z'), _version),
      (_package(missing: 'licenses/Rust-THIRD-PARTY-NOTICES.txt'), _version),
      (_package(missing: 'licenses/Core-NOTICES.txt'), _version),
      (_package(missing: 'licenses/libmpv/NOTICE.txt'), _version),
      (_package(missing: 'licenses/libmpv/FFmpeg-COPYING.LGPLv3.txt'), _version),
      (_package(), '3.5.1'),
      for (final name in _windowsX64Images) (_package(wrongArchitecture: name), _version),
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

Uint8List _package({({String path, int mode})? unsafe, String? missing, String? wrongArchitecture}) {
  final archive = Archive();
  for (final name in windowsUpdateRequiredFiles.where((path) => path != missing)) {
    final pe = name.endsWith('.exe') || name.endsWith('.dll');
    final bytes = pe ? _pe(name != wrongArchitecture) : utf8.encode('Synthetic package fixture: $name');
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
  String assetName = _zip,
  bool prerelease = false,
  String? assetUrl,
  String? advertisedDigest,
  Uint8List? downloadBytes,
  String? redirect,
  List<Uri>? seen,
  Stream<List<int>> Function()? slow,
  Object? listing,
  List<Object?>? nextPage,
}) {
  final hash = sha256.convert(good).toString();
  final checksum = utf8.encode('$hash  $assetName\n');
  final updates = utf8.encode(
    jsonEncode(
      _releaseInfo(
        good,
        version: version,
        assetName: assetName,
        prerelease: prerelease,
        assetUrl: assetUrl,
        advertisedDigest: advertisedDigest,
      ),
    ),
  );
  UpdateResponse response(List<int> body) =>
      (status: 200, length: body.length, location: null, body: Stream.value(body));
  return (uri) async {
    seen?.add(uri);
    if (uri.toString() == '$_api/latest') return response(updates);
    if (uri.toString() == _list && listing != null) return response(utf8.encode(jsonEncode(listing)));
    if (uri.toString() == '$_api/2' && nextPage != null) return response(utf8.encode(jsonEncode(nextPage)));
    if (uri.host == 'togata-sync.togata.workers.dev') fail('Unexpected release API request: $uri');
    if (uri.path.endsWith('SHA256SUMS.txt')) return response(checksum);
    if (uri.host == 'github.com' && redirect != null)
      return (status: 302, length: 0, location: redirect, body: const Stream<List<int>>.empty());
    return slow == null
        ? response(downloadBytes ?? good)
        : (status: 200, length: good.length, location: null, body: slow());
  };
}

Map<String, Object?> _releaseInfo(
  Uint8List good, {
  required String version,
  String assetName = _zip,
  bool prerelease = false,
  String? assetUrl,
  String? advertisedDigest,
}) {
  final hash = sha256.convert(good).toString();
  final checksum = '$hash  $assetName\n';
  final tag = 'v$version';
  return {
    'tag_name': tag,
    'prerelease': prerelease,
    'draft': false,
    'body': '发行说明',
    'assets': [
      {
        'name': assetName,
        'state': 'uploaded',
        'size': good.length,
        'digest': advertisedDigest ?? 'sha256:$hash',
        'browser_download_url': assetUrl ?? '$_repo/$tag/$assetName',
      },
      {
        'name': 'SHA256SUMS.txt',
        'state': 'uploaded',
        'size': checksum.length,
        'browser_download_url': '$_repo/$tag/SHA256SUMS.txt',
      },
    ],
  };
}
