import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/online.dart' show SeriesDirectory;
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/sync/merge.dart';
import 'package:togata/sync/session.dart';
import 'package:togata/sync/transport.dart';

// Opaque in-memory handles stand in for the portable group's separate codec.
// No network, credentials, native library or actual media is used here.
class _Server {
  final vault = <String, (String, String)>{};
  int reads = 0, writes = 0;
  RemoteFile? current;
  bool offline = false;
  ({Completer<void> started, Completer<void> release})? hold;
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
    if (server.hold case final hold?) {
      hold.started.complete();
      await hold.release.future;
    }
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
  await session.syncNow();
  if (session.plan != null) await session.apply();
}

void main() {
  late Directory root, sandbox;
  late Profile a, b;
  late SyncSession left, right;
  late _Server server;
  late List<SyncSession> sessions;
  bool foreground = true;
  final film = _movie(1), second = _movie(2);
  SyncSession device(
    Profile profile, {
    String phrase = 'mock passphrase',
    EnvelopeOperation? seal,
    bool resumeAutomatic = false,
  }) {
    final session = SyncSession(
      profile,
      SyncTarget('https://storage.invalid/example.dat', user: 'mock-user', password: 'mock-app-password'),
      phrase,
      active: () => foreground,
      transport: () => _Client(server),
      open: server.open,
      seal: seal ?? server.seal,
      resumeAutomatic: resumeAutomatic,
    );
    sessions.add(session);
    return session;
  }

  Future<Profile> blank(String name) async {
    final dir = await Directory(p.join(sandbox.path, name)).create();
    return Profile(Paths(sandbox.path, dir.path));
  }

  setUp(() async {
    root = await Directory(p.absolute('_work', 'ultra-sync')).create(recursive: true);
    sandbox = await root.createTemp('pair-');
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

  test('默认关闭。首次创建一步完成，普通新增可在一次同步中双向合并', () async {
    a.toggle(film);
    await left.pullOnStartup();
    await left.syncPlayback();
    expect(left.enableAutomatic, throwsA(_failure));
    expect(server.reads, 0);
    expect(server.writes, 0);
    expect(Directory(a.paths.profile).listSync(), isEmpty);

    final shown = <SyncPlan?>[];
    left.addListener(() => shown.add(left.plan));
    right.addListener(() => shown.add(right.plan));
    await left.syncNow();
    expect(server.writes, 1);
    expect(left.confirmed, isTrue);
    expect(left.automatic, isFalse);

    b.toggle(second);
    await right.syncNow();
    expect(server.writes, 2);
    expect(b.saved(film) && b.saved(second), isTrue);
    expect(right.confirmed, isTrue);
    expect(right.automatic, isFalse);
    await left.syncNow();
    expect(a.saved(second), isTrue);
    expect(server.writes, 2);
    expect(shown, everyElement(isNull));
  });

  test('第二台电脑加入后，手机保留原空间，第一台电脑重启取回合并结果', () async {
    final folder = await Directory(p.join(sandbox.path, 'new-desktop')).create();
    final third = Profile(Paths(sandbox.path, folder.path));
    addTearDown(third.close);
    final newDesktop = device(third);
    final thirdFilm = _movie(3);
    a.toggle(film);
    b.toggle(second);
    third.toggle(thirdFilm);
    await left.syncNow();
    await right.syncNow();
    await left.pullAfterPairing();
    left.lock();
    await newDesktop.syncNow();
    await right.syncNow();
    await newDesktop.pullAfterPairing();
    final writes = server.writes;
    await device(a, resumeAutomatic: true).pullOnStartup();
    expect(server.writes, writes);
    for (final profile in [a, b, third]) {
      expect(
        profile.watchlist.map((f) => f.identity),
        unorderedEquals([film.identity, second.identity, thirdFilm.identity]),
      );
    }
  });

  test('首次同步合并两端想看与观看历史，重复电影和剧集各保留更长的进度', () async {
    final episode = Film(id: 'episode:sync-show:2', title: '测试剧第 2 集', year: 2023, indexed: true);
    final earlier = DateTime.now().subtract(const Duration(minutes: 2));
    final later = earlier.add(const Duration(minutes: 1));
    a.replaceSyncedLists(
      [film, second],
      [
        Viewed(film, 240, 5400, earlier, false),
        Viewed(second, 75, 5400, later, false),
        Viewed(episode, 60, 2400, later, false),
      ],
    );
    final third = _movie(3);
    b.replaceSyncedLists(
      [film, third],
      [
        Viewed(film, 120, 1300, later, false),
        Viewed(third, 95, 5400, later, false),
        Viewed(episode, 220, 2400, earlier, false),
      ],
    );

    await left.syncNow();
    await right.syncNow();
    expect(right.plan, isNull);
    final reads = server.reads;
    await left.pullAfterPairing();
    expect(server.reads - reads, 1);
    expect(server.writes, 2);
    expect(left.automatic, isFalse);
    expect(left.plan, isNull);
    for (final profile in [a, b, Profile.read(a.paths), Profile.read(b.paths)]) {
      expect(
        profile.watchlist.map((f) => f.identity),
        unorderedEquals([film.identity, second.identity, third.identity]),
      );
      expect(
        profile.history.map((v) => v.film.identity),
        unorderedEquals([film.identity, second.identity, third.identity, episode.identity]),
      );
      expect(profile.last(film)?.position, 240);
      expect(profile.last(film)?.duration, 5400);
      expect(profile.last(film)?.updated.microsecondsSinceEpoch, earlier.microsecondsSinceEpoch);
      expect(profile.last(episode)?.position, 220);
      expect(profile.last(episode)?.updated.microsecondsSinceEpoch, earlier.microsecondsSinceEpoch);
    }
    expect(server.writes, 2);
  });

  test('四份资料同步同剧最近观看的集数，首次合并保留较远断点，完播、回看和删除都更新到其他设备', () async {
    const rule = SourceRule(name: '测试站', url: 'https://fixture.invalid/api');
    final directory = SeriesDirectory(
      [
        for (final id in [7, 71])
          {
            'title': '同名剧',
            'year': 2023,
            'region': '中国',
            'genres': ['国产剧'],
            'episodes': 4,
            'sites': [
              {'host': 'fixture.invalid', 'id': id},
            ],
          },
      ],
      [rule],
    );
    final seasons = directory.btCards(TitleQuery('')).toList();
    final series = seasons.first, other = seasons.last;
    final online = directory.episodesOf(series, {rule.id});
    final bt = directory.btEpisodes(series);
    final otherEpisode = directory.btEpisodes(other).first;
    final option = BtOption(
      name: 'Fixture.S01E03.Theatrical.mkv',
      episodeFile: 'Fixture.S01E03.Theatrical.mkv',
      episodeRef: (imdb: 'tt1234567', season: 1, episode: 3),
      provider: 'Torrentio',
      quality: '1080p',
      magnet: 'magnet:?xt=urn:btih:${'A' * 40}',
    );
    final source = HistorySource.capture(
      MovieSource(provider: 'BT', url: option.magnet),
      option: option,
    )!;
    DateTime at(int minute) => DateTime.utc(2024, 1, 1, 0, minute);
    a.replaceSyncedLists([], [
      Viewed(otherEpisode, 99, 2400, at(4), false),
      Viewed(online[3], 150, 2400, at(2), false),
      Viewed(
        bt[2],
        320,
        2400,
        at(1),
        false,
        source: source,
        otherCuts: const {CutEdition.director: (position: 70.0, duration: 2500.0)},
      ),
      Viewed(online.first, 2400, 2400, at(0), true),
    ]);
    b.replaceSyncedLists([], [Viewed(online[2], 25, 2400, at(3), false)]);
    final c = await blank('c'), d = await blank('d');
    addTearDown(c.close);
    addTearDown(d.close);
    final third = device(c), fourth = device(d);
    for (final client in sessions) {
      await client.syncNow();
      expect(client.plan, isNull);
      client.enableAutomatic();
    }
    await left.pullOnStartup();
    expect(server.writes, 2);
    expect(server.payload, contains(bt[2].id));
    for (final private in [source.fingerprint, option.episodeFile, option.magnet, 'tt1234567', 'director']) {
      expect(server.payload, isNot(contains(private)));
    }
    for (final client in sessions) {
      final profile = client.profile;
      final recent = profile.lastEpisode(series)!;
      expect(recent.episodeLabel, '第3集');
      expect(recent.resume, 320);
      expect(recent.updated.microsecondsSinceEpoch, at(3).microsecondsSinceEpoch);
      expect(profile.lastEpisode(other)?.resume, 99);
      expect(profile.history, hasLength(4));
      expect(Profile.read(profile.paths).lastEpisode(series)?.film.id, online[2].id);
      expect(recent.source?.fingerprint, profile == a ? source.fingerprint : null);
      expect(recent.otherCuts[CutEdition.director]?.position, profile == a ? 70 : null);
      await client.syncNow();
    }
    expect(server.writes, 2);

    Future<void> publish(SyncSession from) async {
      await from.profile.save();
      await from.syncPlayback();
      for (final client in sessions.where((c) => c != from)) {
        await client.pullOnStartup();
      }
    }

    d.record(online[2], 2400, 2400, finished: true);
    await publish(fourth);
    for (final client in sessions) {
      expect(client.profile.lastEpisode(series)?.finished, isTrue);
    }
    c.record(bt.first, 42.5, 2400);
    await publish(third);
    for (final client in sessions) {
      final recent = client.profile.lastEpisode(series)!;
      expect(recent.episodeLabel, '第1集');
      expect(recent.resume, 42.5);
    }
    b.removeRecord(online.first);
    await b.save();
    await _sync(right);
    for (final client in sessions) {
      await _sync(client);
      final profile = Profile.read(client.profile.paths);
      expect(profile.last(online.first), isNull);
      expect(profile.lastEpisode(series)?.episodeLabel, '第3集');
      expect(profile.lastEpisode(other)?.film.id, otherEpisode.id);
    }
  });

  test('首次重复进度优先保留已看完，位置相同时保留较新的观看时间', () async {
    final earlier = DateTime.now().subtract(const Duration(minutes: 2));
    final later = earlier.add(const Duration(minutes: 1));
    a.replaceSyncedLists([], [
      Viewed(film, 900, 5400, later, false),
      Viewed(second, 180, 5400, earlier, false),
    ]);
    b.replaceSyncedLists([], [
      Viewed(film, 600, 5400, earlier, true),
      Viewed(second, 180, 5400, later, false),
    ]);

    await left.syncNow();
    await right.syncNow();
    expect(right.plan, isNull);
    await left.syncNow();
    for (final profile in [a, b]) {
      expect(profile.history, hasLength(2));
      expect(profile.last(film)?.finished, isTrue);
      expect(profile.last(film)?.position, 600);
      expect(profile.last(film)?.updated.microsecondsSinceEpoch, earlier.microsecondsSinceEpoch);
      expect(profile.last(second)?.updated.microsecondsSinceEpoch, later.microsecondsSinceEpoch);
    }
  });

  test('偏好冲突等待确认，两端共享时间、看完标记和三项偏好，撤销仅恢复本机', () async {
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
    await left.syncNow();
    await right.syncNow();
    expect(b.saved(film), isFalse);
    expect(b.history, isEmpty);
    expect(server.writes, 1);
    expect(right.enableAutomatic, throwsA(_failure));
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
    await expectLater(right.syncNow(), throwsA(_failure));
    expect(right.status.contains('fixture-only-detail'), isFalse);
    expect(server.writes, 1);
    right.lock();
    final restarted = device(Profile.read(b.paths));
    server.offline = false;
    await restarted.syncNow();
    expect(restarted.plan!.changes.where((c) => c.deletion), hasLength(2));
    expect(server.writes, 1);
    expect(server.payload, contains(film.title));
    await restarted.apply();
    expect(server.payload, isNot(contains(film.title)));
    await left.syncNow();
    expect(left.plan!.changes.where((c) => c.deletion), hasLength(2));
    expect(a.saved(film), isTrue);
    expect(a.last(film), isNotNull);
    await left.apply();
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
    await right.syncNow();
    final rows = right.plan!.changes;
    expect(rows.where((v) => v.conflict), hasLength(2));
    right.choose({for (final row in rows) row.key: row.name.contains(film.title)});
    await right.apply();
    await _sync(left);
    expect(a.last(film)!.position, 12);
    expect(a.last(second), isNull);
    final writes = server.writes;
    await left.syncNow();
    expect(left.plan, isNull);
    expect(server.writes, writes);
  });

  test('同时创建、待确认变更失效和远端回退均不会覆盖新数据', () async {
    a.toggle(film);
    b.toggle(second);
    final started = Completer<void>(), release = Completer<void>();
    final creating = device(
      b,
      seal: (data, pass) async {
        if (!started.isCompleted) {
          started.complete();
          await release.future;
        }
        return server.seal(data, pass);
      },
    );
    final staleCreation = expectLater(creating.syncNow(), throwsA(same(staleRemote)));
    await started.future.timeout(const Duration(seconds: 3));
    await left.syncNow();
    final first = server.current;
    release.complete();
    await staleCreation;
    expect(b.saved(film), isFalse);
    await _sync(right);
    await _sync(left);
    a.toggle(film);
    await left.syncNow();
    expect(left.plan!.changes.single.deletion, isTrue);
    a.record(second, 120, 5400);
    await expectLater(left.apply(), throwsA(same(staleLocal)));
    expect(a.last(second)!.position, 120);
    await left.syncNow();
    b.toggle(_movie(3));
    await _sync(right);
    await expectLater(left.apply(), throwsA(same(staleRemote)));
    expect(a.saved(_movie(3)), isFalse);
    server.current = first;
    await expectLater(left.syncNow(), throwsA(_failure));
    server.current = null;
    await expectLater(left.syncNow(), throwsA(_failure));
  });

  test('错误口令、未知密文、本机写入失败均不导入，也无明文回退', () async {
    a.toggle(film);
    await _sync(left);
    await expectLater(device(b, phrase: 'other mock phrase').syncNow(), throwsA(_failure));
    await Directory(b.paths.library).create();
    await expectLater(right.syncNow(), throwsA(_failure));
    expect(b.saved(film), isFalse);
    expect(right.canUndo, isFalse);
    server.current = (envelope: 'corrupt', etag: '"bad"');
    await expectLater(right.syncNow(), throwsA(_failure));
    expect(server.writes, 1);
  });

  test('播放期间只保存本机进度，前台退出时上传一次，禁用或退到后台不发送', () async {
    await _sync(left);
    await _sync(right);
    final reads = server.reads;
    final writes = server.writes;
    await left.syncPlayback();
    expect(server.reads, reads);
    left.enableAutomatic();
    for (final position in [30.0, 70.0, 120.0]) {
      a.record(film, position, 5400);
      await a.save();
    }
    expect(Profile.read(a.paths).last(film)?.resume, 120);
    expect(server.reads, reads);
    expect(server.writes, writes);
    foreground = false;
    await left.syncPlayback();
    expect(server.reads, reads);
    foreground = true;
    await left.syncPlayback();
    expect(server.reads, reads + 1);
    expect(server.writes, writes + 1);

    await right.pullOnStartup();
    expect(server.reads, reads + 1);
    expect(b.last(film), isNull);
    right.lock();
    right = device(b, resumeAutomatic: true);
    await right.pullOnStartup();
    expect(server.reads, reads + 2);
    expect(server.writes, writes + 1);
    expect(Profile.read(b.paths).last(film)?.resume, 120);
  });

  test('启动保留已同步影片的实际回看位置，未上传的新进度留到退出时同步', () async {
    a.record(film, 260, 5400);
    await left.syncNow();
    await right.syncNow();
    right.lock();
    b.record(second, 90, 5400);
    await b.save();
    a.record(film, 180, 5400);
    await left.syncNow();

    right = device(b, resumeAutomatic: true);
    expect(right.automatic, isTrue);
    expect(right.confirmed, isTrue);
    final writes = server.writes;
    await right.pullOnStartup();
    expect(server.writes, writes);
    expect(right.status, contains('已拉取'));
    expect(server.payload, isNot(contains(second.title)));
    final saved = Profile.read(b.paths);
    expect(saved.last(film)?.resume, 180);
    expect(saved.last(second)?.resume, 90);

    await right.syncPlayback();
    expect(server.writes, writes + 1);
    await left.syncNow();
    expect(a.last(second)?.resume, 90);
  });

  test('自动同步发现删除时暂停确认，用户锁定可中断正在进行的请求', () async {
    a.toggle(second);
    await left.syncNow();
    await right.syncNow();
    right.enableAutomatic();
    b.toggle(second);
    await b.save();
    await right.syncPlayback();
    expect(right.automatic, isFalse);
    expect(right.status, contains('暂停'));
    expect(right.plan!.changes.single.deletion, isTrue);
    expect(server.writes, 1);
    expect(right.enableAutomatic, throwsA(_failure));
    await right.apply();
    right.enableAutomatic();
    server.offline = true;
    await right.syncPlayback();
    expect(right.status, contains('同步未完成'));
    expect(right.automatic, isTrue);
    server.offline = false;

    final started = Completer<void>(), release = Completer<void>();
    server.hold = (started: started, release: release);
    final syncing = right.syncPlayback();
    await started.future.timeout(const Duration(seconds: 3));
    right.lock();
    release.complete();
    await syncing;
    final after = server.reads;
    await right.syncPlayback();
    expect(server.reads, after);
    expect(server.writes, 2);
  });

  test('已有同步的远端文件消失会暂停自动同步，也不会手动覆盖', () async {
    await left.syncNow();
    left.enableAutomatic();
    server.current = null;
    await left.pullOnStartup();
    expect(left.automatic, isFalse);
    expect(left.status, contains('同步文件已被删除'));
    expect(left.plan, isNull);
    expect(server.writes, 1);
    await expectLater(left.syncNow(), throwsA(_failure));
    expect(server.writes, 1);
  });

  test('自动拉取期间远端再次变化，本机拒绝过时变更并在下次重新合并', () async {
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
    final syncing = reader.syncPlayback();
    await started.future.timeout(const Duration(seconds: 3));
    a.toggle(second);
    await _sync(left);
    hold = false;
    release.complete();
    await syncing;
    expect(b.watchlist, isEmpty);
    expect(reader.status, staleRemote.message);
    await reader.syncPlayback();
    expect(b.saved(film) && b.saved(second), isTrue);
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
    final applying = expectLater(delayed.syncNow(), throwsA(same(cancelledSync)));
    await start.future.timeout(const Duration(seconds: 3));
    delayed.lock();
    release.complete();
    await applying;
    expect(server.writes, 0);
    b.remember = false;
    await expectLater(right.syncNow(), throwsA(_failure));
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
