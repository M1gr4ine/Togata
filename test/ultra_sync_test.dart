import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/sync/merge.dart';
import 'package:togata/sync/session.dart';
import 'package:togata/sync/settings.dart';
import 'package:togata/sync/transport.dart';

// Opaque in-memory handles stand in for the portable group's separate codec.
// No network, credentials, native library or actual media is used here.
class _Server {
  final vault = <String, (String, String)>{};
  int reads = 0, writes = 0;
  RemoteFile? current;
  bool offline = false;
  Completer<void>? hold;
  Future<String> seal(String data, String pass) async {
    final id = 'mock-envelope-${vault.length}';
    vault[id] = (pass, data);
    return id;
  }

  Future<String> open(String id, String pass) async {
    final entry = vault[id];
    if (entry == null || entry.$1 != pass) throw const FormatException();
    return entry.$2;
  }

  String get payload => vault[current!.envelope]!.$2;
}

class _Client implements SyncFile {
  _Client(this.server);
  final _Server server;
  bool cancelled = false;
  @override
  void cancel() => cancelled = true;
  @override
  Future<RemoteFile?> read() async {
    server.reads++;
    await server.hold?.future;
    if (cancelled) throw cancelledSync;
    if (server.offline) throw const SocketException('fixture-only-detail');
    return server.current;
  }

  @override
  Future<void> write(String envelope, {required String? matching}) async {
    if (cancelled) throw cancelledSync;
    if (server.current?.etag != matching) throw staleRemote;
    if (!server.vault.containsKey(envelope)) throw StateError('plaintext');
    server.current = (envelope: envelope, etag: '"${++server.writes}"');
  }
}

Film _movie(int number) => Film(
  id: 'film:$number',
  title: '测试片 $number',
  year: 2023,
  indexed: true,
  origin: 'Community',
  durationSeconds: 5400,
);
const _failure = TypeMatcher<SyncFailure>();
Future<void> _sync(SyncSession session) async {
  await session.preview();
  await session.apply();
}

Future<void> _until(bool Function() done) async {
  for (int i = 0; i < 300; i++) {
    if (done()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('自动同步未在限定时间内结束');
}

void main() {
  late Directory root, sandbox;
  late Profile a, b;
  late SyncSession left, right;
  late _Server server;
  late List<SyncSession> sessions;
  bool foreground = true;
  final film = _movie(1), second = _movie(2);
  SyncSession device(Profile profile, {String phrase = 'mock passphrase', EnvelopeOperation? seal}) {
    final session = SyncSession(
      profile,
      SyncTarget('https://storage.invalid/example.dat', user: 'mock-user', password: 'mock-app-password'),
      phrase,
      active: () => foreground,
      transport: () => _Client(server),
      open: server.open,
      seal: seal ?? server.seal,
      delay: const Duration(milliseconds: 15),
    );
    sessions.add(session);
    return session;
  }

  setUp(() async {
    root = await Directory(p.absolute('_work', 'ultra-sync')).create(recursive: true);
    sandbox = await root.createTemp('pair-');
    Future<Profile> blank(String name) async {
      final dir = await Directory(p.join(sandbox.path, name)).create();
      return Profile(Paths(sandbox.path, dir.path));
    }

    server = _Server();
    sessions = [];
    foreground = true;
    a = await blank('a');
    b = await blank('b');
    left = device(a);
    right = device(b);
  });

  tearDown(() async {
    for (final s in sessions) {
      s.lock();
    }
    await a.close();
    await b.close();
    final parent = await root.resolveSymbolicLinks();
    final path = await sandbox.resolveSymbolicLinks();
    if (p.dirname(path) != parent || !p.basename(path).startsWith('pair-')) throw StateError('sandbox');
    await sandbox.delete(recursive: true);
  });

  test('默认关闭。手动预览只读，确认后两端共享时间、看完标记和三项偏好，撤销仅恢复本机', () async {
    a
      ..toggle(film)
      ..record(film, 237.5, 5400)
      ..record(second, 5400, 5400, finished: true)
      ..light = true
      ..tier = 1440
      ..qualityPicked = true
      ..showChineseSubtitles = false;
    b
      ..toggle(second)
      ..query('本机搜索')
      ..directVerifiedBt = true
      ..volume = 12;
    scheduleProfileSync(a);
    stopProfileSync(a);
    left.schedule();
    expect(left.enableAutomatic, throwsA(_failure));
    expect(server.reads, 0);
    await left.preview();
    expect(left.plan!.creating, isTrue);
    expect(server.writes, 0);
    expect(Directory(a.paths.profile).listSync(), isEmpty);
    await left.apply();
    expect(left.automatic, isFalse);
    await right.preview();
    expect(b.saved(film), isFalse);
    expect(b.history, isEmpty);
    expect(right.plan!.changes.where((c) => c.conflict), hasLength(3));
    await right.apply();
    expect(b.saved(film) && b.saved(second), isTrue);
    expect(b.last(film)?.updated.microsecondsSinceEpoch, a.last(film)!.updated.microsecondsSinceEpoch);
    expect(b.last(film)?.resume, 237.5);
    expect(b.last(second)?.finished, isTrue);
    expect((b.light, b.qualityPicked, b.tier, b.showChineseSubtitles), (true, true, 1440, false));
    expect((b.directVerifiedBt, b.volume), (true, 12.0));
    expect(Profile.read(b.paths).history.first.finished, isTrue);
    await _sync(left);
    expect(a.saved(second), isTrue);
    final writes = server.writes;
    await _sync(right);
    expect(server.writes, writes);
    expect(right.canUndo, isTrue);
    await right.undo();
    expect(b.saved(second), isTrue);
    expect(b.saved(film), isFalse);
    expect(b.history, isEmpty);
    expect(b.queries, ['本机搜索']);
    expect(server.writes, writes);
    expect(right.automatic, isFalse);
    expect(Profile.read(b.paths).light, isFalse);
    expect(right.enableAutomatic, throwsA(_failure));
  });

  test('个人导入、敏感标题、原始链接、搜索与网络设置始终留在本机，合并不覆盖专属条目', () async {
    final private = Film(id: 'personal:local', title: '私有文件', personal: true, indexed: true);
    final unsafe = [
      private,
      Film(id: 'imports/private.mp4', title: '本地导入', indexed: true),
      Film(id: 'bt-magnet:fake', title: '手工磁力', indexed: true),
      Film(
        id: 'local',
        title: '手机导入',
        sources: [MovieSource(url: 'imports/private.mp4')],
      ),
      Film(
        id: 'desktop',
        title: '桌面导入',
        sources: [MovieSource(url: r'D:\fixtures\private.mp4')],
      ),
      film.copyWith(id: 'bad', title: 'https://fixture.invalid/secret'),
      film.copyWith(id: 'bad2', title: 'token=secret'),
      film.copyWith(id: 'bad3', title: 'unsafe', identity: 'secret-identity'),
    ];
    for (final v in unsafe) {
      a
        ..toggle(v)
        ..record(v, 88, 500);
    }
    a
      ..query('保密搜索')
      ..imports.add(private)
      ..networkRules['private-domain'] = 1
      ..toggle(
        film.copyWith(
          origin: 'Studio',
          description: 'secret-description',
          website: 'https://fixture.invalid/secret',
          poster: 'images/secret',
          sources: [MovieSource(url: 'https://fixture.invalid/secret')],
          subtitles: [const Caption(url: 'secret')],
        ),
      );
    await _sync(left);
    for (final value in [
      'secret',
      'fixture',
      '私有文件',
      '手工磁力',
      '手机导入',
      '桌面导入',
      '本地导入',
      '保密搜索',
      'private',
      'mock-user',
      'mock-app-password',
      'mock passphrase',
      'url',
      'networkRules',
    ]) {
      expect(server.payload.contains(value), isFalse);
    }
    final base = Directory(a.paths.profile).listSync().whereType<File>().single;
    expect(await base.readAsString(), startsWith('mock-envelope-'));
    expect(base.path, isNot(contains('storage.invalid')));
    b
      ..toggle(second)
      ..record(second, 109, 600);
    await _sync(right);
    expect(b.history, hasLength(1));
    expect(b.watchlist.first.sources, isEmpty);
    await _sync(left);
    expect(a.saved(second), isTrue);
    for (final v in unsafe) {
      expect(a.saved(v), isTrue);
      expect(a.last(v)?.position, 88);
    }
    expect(a.imports.single, same(private));
  });

  test('离线修改跨重启合并；已同步的删除使用无标题标记，新设备不会静默复活旧记录', () async {
    a
      ..toggle(film)
      ..record(film, 98, 5400);
    await _sync(left);
    await _sync(right);
    server.offline = true;
    b
      ..toggle(film)
      ..clearProgress();
    await b.save();
    await expectLater(right.preview(), throwsA(_failure));
    expect(right.status.contains('fixture-only-detail'), isFalse);
    expect(server.writes, 1);
    right.lock();
    final restarted = device(Profile.read(b.paths));
    server.offline = false;
    await restarted.preview();
    expect(restarted.plan!.changes.where((c) => c.deletion), hasLength(2));
    await restarted.apply();
    expect(server.payload, isNot(contains(film.title)));
    await _sync(left);
    expect(a.saved(film), isFalse);
    expect(a.last(film), isNull);
    final old = Profile(b.paths)..toggle(film);
    final preview = SyncMerge(old, remote: server.payload).preview();
    expect(preview.changes.single.conflict, isTrue);
    expect(preview.changes.single.deletion, isTrue);
    expect(preview.changes.single.upload, isFalse);
    b.toggle(film);
    await _sync(right = device(b));
    await _sync(left);
    expect(a.saved(film), isTrue);
  });

  test('两端改同一进度可逐项选本机；另一项选远端。再次同步不会回写旧进度', () async {
    a
      ..record(film, 50, 5400)
      ..record(second, 80, 5400);
    await _sync(left);
    await _sync(right);
    a
      ..record(film, 70, 5400)
      ..removeRecord(second);
    b
      ..record(film, 12, 5400)
      ..record(second, 501, 5400);
    await _sync(left);
    await right.preview();
    final rows = right.plan!.changes;
    expect(rows.where((v) => v.conflict), hasLength(2));
    right.choose({for (final row in rows) row.key: row.name.contains(film.title)});
    await right.apply();
    await _sync(left);
    expect(a.last(film)!.position, 12);
    expect(a.last(second), isNull);
    await left.preview();
    expect(left.plan!.changes, isEmpty);
  });

  test('预览过期、同时创建、条件写入失败和远端回退均不会覆盖新数据', () async {
    a.toggle(film);
    b.toggle(second);
    await Future.wait([left.preview(), right.preview()]);
    await left.apply();
    final first = server.current;
    await expectLater(right.apply(), throwsA(same(staleRemote)));
    expect(b.saved(film), isFalse);
    await _sync(right);
    await left.preview();
    b.record(second, 90, 5400);
    await _sync(right);
    await expectLater(left.apply(), throwsA(same(staleRemote)));
    expect(a.saved(second), isFalse);
    await _sync(left);
    a.toggle(film);
    await left.preview();
    a.record(second, 120, 5400);
    await expectLater(left.apply(), throwsA(same(staleLocal)));
    expect(a.last(second)!.position, 120);
    await left.preview();
    b.toggle(_movie(3));
    await _sync(right);
    await expectLater(left.apply(), throwsA(same(staleRemote)));
    expect(a.saved(_movie(3)), isFalse);
    server.current = first;
    await expectLater(left.preview(), throwsA(_failure));
    server.current = null;
    await expectLater(left.preview(), throwsA(_failure));
  });

  test('错误口令、未知密文、本机写入失败均不导入，也无明文回退', () async {
    a.toggle(film);
    await _sync(left);
    await expectLater(device(b, phrase: 'other mock phrase').preview(), throwsA(_failure));
    await Directory(b.paths.library).create();
    await right.preview();
    await expectLater(right.apply(), throwsA(_failure));
    expect(b.saved(film), isFalse);
    expect(right.canUndo, isFalse);
    server.current = (envelope: 'corrupt', etag: '"bad"');
    await expectLater(right.preview(), throwsA(_failure));
    expect(server.writes, 1);
  });

  test('前台自动同步、保存回调不递归、冲突暂停和用户停止后不再请求', () async {
    await _sync(left);
    await _sync(right);
    b.onPersisted = (_) => right.schedule();
    right.enableAutomatic();
    a.toggle(second);
    await _sync(left);
    foreground = false;
    right.schedule();
    final before = server.reads;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(server.reads, before);
    foreground = true;
    right.schedule();
    await _until(() => b.saved(second) && !right.busy);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(server.reads, before + 2); // Read and validate ETag again before applying.
    b.toggle(film);
    await b.save();
    await _until(() => server.writes == 3 && !right.busy);
    b.toggle(second);
    await b.save();
    await _until(() => !right.automatic);
    expect(right.status, contains('暂停'));
    expect(server.writes, 3);
    right.enableAutomatic();
    server.hold = Completer<void>();
    right.schedule();
    await _until(() => right.busy);
    right.lock();
    server.hold!.complete();
    await _until(() => !right.busy);
    final after = server.reads;
    right.schedule();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(server.reads, after);
    expect(server.writes, 3);
  });

  test('自动拉取期间远端再次变化，本机拒绝旧预览并在下次重新合并', () async {
    await _sync(left);
    final started = Completer<void>(), release = Completer<void>();
    var hold = false;
    final reader = device(
      b,
      seal: (data, pass) async {
        if (hold) {
          started.complete();
          await release.future;
        }
        return server.seal(data, pass);
      },
    );
    await _sync(reader);
    reader.enableAutomatic();
    a.toggle(film);
    await _sync(left);
    hold = true;
    reader.schedule();
    await started.future.timeout(const Duration(seconds: 3));
    a.toggle(second);
    await _sync(left);
    hold = false;
    release.complete();
    await _until(() => !reader.busy);
    expect(b.watchlist, isEmpty);
    expect(reader.status, staleRemote.message);
    reader.schedule();
    await _until(() => !reader.busy && b.saved(film) && b.saved(second));
    expect(server.writes, 3);
  });

  test('加密中禁用后不提交，停用记住观看进度不开始网络操作', () async {
    final start = Completer<void>(), release = Completer<void>();
    final delayed = device(
      a,
      seal: (data, pass) async {
        start.complete();
        await release.future;
        return server.seal(data, pass);
      },
    );
    await delayed.preview();
    final applying = expectLater(delayed.apply(), throwsA(same(cancelledSync)));
    await start.future;
    delayed.lock();
    release.complete();
    await applying;
    expect(server.writes, 0);
    b.remember = false;
    await expectLater(right.preview(), throwsA(_failure));
    expect(server.reads, 1);
  });

  test('本机专属进度优先保留，被容量挡住的远端记录下次不会当作删除', () {
    for (var i = 0; i < 300; i++) {
      a.record(_movie(i), 21, 2400);
    }
    final private = Film(id: 'personal:item', title: '本机', indexed: true, personal: true);
    b.record(private, 11, 2400);
    final remote = SyncMerge(a).preview().remoteData;
    final first = SyncMerge(b, remote: remote).preview();
    expect(first.hidden, 1);
    first.after.restore(b);
    expect(b.history, hasLength(300));
    expect(b.last(private)!.resume, 11);
    final again = SyncMerge(b, remote: remote, checkpoint: first.checkpoint).preview();
    expect(again.changes, isEmpty);
    expect(again.uploads, isFalse);
  });

  test('本机历史满额后再观看私人影片不误删远端，明确清空才传递删除', () {
    final start = DateTime.utc(2026, 1, 1);
    a.replaceSyncedLists([], [
      for (var i = 0; i < 300; i++) Viewed(_movie(i), 21, 2400, start.subtract(Duration(minutes: i)), false),
    ]);
    final original = SyncMerge(a).preview();
    final private = Film(id: 'personal:1', title: '私人影片', personal: true, indexed: true);
    a.record(private, 55, 1200);
    final next = SyncMerge(a, remote: original.remoteData, checkpoint: original.checkpoint).preview();
    expect(next.changes, isEmpty);
    expect(next.hidden, 1);
    expect(next.remoteData, original.remoteData);
    a.clearProgress();
    final cleared = SyncMerge(a, remote: original.remoteData, checkpoint: next.checkpoint).preview();
    expect(cleared.changes.where((row) => row.deletion), hasLength(300));
    expect(cleared.needsReview, isTrue);
  });

  test('校验拒绝恶意地址、额外字段、重复键、非法时间与大小超限，不能修改本机', () {
    a.record(film, 37, 5400);
    final clean = SyncMerge(a).preview().remoteData;
    final data = jsonDecode(clean) as JsonMap;
    final rows = data['rows'] as JsonMap;
    final key = rows.keys.singleWhere((v) => v.startsWith('h:'));
    String change(int index, Object? value) {
      final list = [...rows[key] as List];
      list[index] = value;
      return jsonEncode({
        ...data,
        'rows': {...rows, key: list},
      });
    }

    for (final bad in [
      change(0, 'imports/private.mp4'),
      change(1, 'https://bad.invalid/'),
      change(3, -1),
      change(4, -5),
      change(5, 100000000),
      change(6, 99999999999999999),
      change(7, 'true'),
      jsonEncode({
        ...data,
        'rows': {...rows, 'networkRules': {}},
      }),
      jsonEncode({
        ...data,
        'rows': {
          ...rows,
          'quality': [9999, true],
        },
      }),
      clean.replaceFirst('"light":false', '"light":true,"light":false'),
      clean.replaceFirst('37.0', '1e999'),
      'x' * (1024 * 1024 + 1),
    ]) {
      expect(() => SyncMerge(b, remote: bad), throwsA(_failure));
    }
    expect(b.history, isEmpty);
    b.tier = 9999;
    expect(() => SyncMerge(b), throwsA(_failure));
  });
}
