import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';

void main() {
  late Directory sandbox;
  late Paths data;
  setUp(() async {
    final root = Directory(p.normalize(p.absolute('.', '_work', 'win3', 'portable')));
    await root.create(recursive: true);
    sandbox = await root.createTemp('profile-');
    data = Paths(Directory.current.path, sandbox.path);
  });
  tearDown(() async => sandbox.delete(recursive: true));

  Film movie(int number) => Film(
    id: 'film:$number',
    title: '样片 $number',
    year: 2024,
    indexed: true,
    origin: 'Community',
    durationSeconds: 5400,
  );

  test('更新渠道默认稳定版，重开保留本机选择，导入设置后仍沿用本机渠道', () async {
    expect(Profile.read(data).betaUpdates, isFalse);
    await File(data.library).writeAsString('{}');
    final profile = Profile.read(data);
    expect(profile.betaUpdates, isFalse);

    await profile.setBetaUpdates(true);
    final reopened = Profile.read(data);
    expect(reopened.betaUpdates, isTrue);

    final other = await Directory(p.join(sandbox.path, 'other')).create();
    final receiver = Profile(Paths(data.installation, other.path));
    await receiver.importSettings(reopened);
    expect(Profile.read(receiver.paths).betaUpdates, isFalse);

    await reopened.setBetaUpdates(false);
    expect(Profile.read(data).betaUpdates, isFalse);
  });

  test('重开后只跳过本机选中的版本，Beta 转正和后续版本仍可提醒', () async {
    await File(data.library).writeAsString('{}');
    final profile = Profile.read(data);
    expect(profile.isUpdateSkipped('3.2.4-beta.1'), isFalse);
    await profile.setBetaUpdates(true);
    await profile.skipUpdate('3.2.4-beta.1');
    final reopened = Profile.read(data);
    expect(reopened.isUpdateSkipped('3.2.4-beta.1'), isTrue);
    expect(reopened.isUpdateSkipped('3.2.4-beta.2'), isFalse);
    expect(reopened.isUpdateSkipped('3.2.4'), isFalse);

    await reopened.skipUpdate('3.2.4');
    await reopened.setBetaUpdates(false);
    final stable = Profile.read(data);
    expect(stable.isUpdateSkipped('3.2.4-beta.1'), isTrue);
    expect(stable.isUpdateSkipped('3.2.4'), isTrue);
    expect(stable.isUpdateSkipped('3.2.5'), isFalse);
    await stable.skipUpdate('3.2.5');
    final updated = Profile.read(data);
    expect(updated.isUpdateSkipped('3.2.5'), isTrue);
    expect(updated.isUpdateSkipped('3.2.6'), isFalse);
    expect(updated.isUpdateSkipped('3.2.4-beta.1'), isTrue);
  });

  test('导入设置和合并片库都保留本机跳过记录', () async {
    final source = Profile(data);
    await source.skipUpdate('3.2.5');
    await source.skipUpdate('3.2.6-beta.1');
    final other = await Directory(p.join(sandbox.path, 'other')).create();
    final receiver = Profile(Paths(data.installation, other.path));
    await receiver.skipUpdate('3.2.4');
    await receiver.importSettings(source);
    await receiver.mergeLibrary(source);
    final reopened = Profile.read(receiver.paths);
    expect(reopened.isUpdateSkipped('3.2.4'), isTrue);
    expect(reopened.isUpdateSkipped('3.2.5'), isFalse);
    expect(reopened.isUpdateSkipped('3.2.6-beta.1'), isFalse);
  });

  test('跳过版本保存失败时还原原有记录，恢复可写后可重试', () async {
    final profile = Profile(data);
    await profile.skipUpdate('3.2.4');
    await File(data.library).rename('${data.library}.bak');
    final blocked = await Directory(data.library).create();
    for (final version in ['3.2.5', '3.2.6-beta.1']) {
      await expectLater(profile.skipUpdate(version), throwsA(isA<FileSystemException>()));
      expect(profile.isUpdateSkipped(version), isFalse);
      expect(profile.isUpdateSkipped('3.2.4'), isTrue);
    }
    await blocked.delete();
    await profile.skipUpdate('3.2.6-beta.1');
    final reopened = Profile.read(data);
    expect(reopened.isUpdateSkipped('3.2.4'), isTrue);
    expect(reopened.isUpdateSkipped('3.2.6-beta.1'), isTrue);
  });

  test('历史来源在重启后仍可识别同一 BT 版本，不记录磁力、镜像或临时直链', () async {
    final profile = Profile(data);
    final film = movie(1);
    final option = BtOption(
      name: '演示',
      provider: 'Rutor',
      quality: '2160p',
      magnet: 'magnet:?xt=urn:btih:${'A' * 40}&dn=private',
      webSeedUrls: const ['https://fixture.invalid/film.mp4?token=secret'],
    );
    final route = MovieSource(provider: 'BT', width: 3840, height: 2160);
    final direct = MovieSource(provider: 'Studio', url: 'https://fixture.invalid/film.mp4?token=secret');
    profile.record(film, 1781.25, 5400, source: HistorySource.capture(route, option: option));
    profile.record(movie(2), 90, 5400, source: HistorySource.capture(direct));
    await profile.save();
    final json = await File(data.library).readAsString();
    for (final value in ['magnet:', 'A' * 40, 'fixture.invalid', 'secret']) {
      expect(json, isNot(contains(value)));
    }
    final opened = Profile.read(data);
    final source = opened.resumeSource(film)!;
    expect(source.bt, isTrue);
    expect(source.tier, 2160);
    expect(source.fingerprint, option.fingerprint);
    expect(source.matchesRoute(MovieSource(provider: 'BT', url: option.magnet)), isTrue);
    expect(source.matchesRoute(MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'B' * 40}')), isFalse);
    expect(source.matchesRoute(direct), isFalse);
    expect(opened.resumeSource(movie(2))!.matchesRoute(direct), isTrue);
    expect(resumeAt(opened.last(film)!.resume, 5400, 5400, saved: true), 1776.25);
    opened.clearProgress();
    expect(opened.resumeSource(film), isNull);
    expect(HistorySource.fromJson({'bt': true, 'fingerprint': option.magnet, 'tier': 2160}), isNull);
  });

  test('异常非有限时长不能恢复已记录的线路，零时长仍可识别来源', () async {
    final film = movie(1);
    final sources = [
      HistorySource.capture(MovieSource(provider: 'Studio', url: 'https://fixture.invalid/video.mp4'))!,
      HistorySource.capture(MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'A' * 40}'))!,
    ];
    for (final source in sources) {
      final stored = Profile(data)..record(film, 321, 5400, source: source);
      for (final value in ['1e999', '-1e999']) {
        final snapshot = stored.toJson();
        ((snapshot['history'] as List).single as Map<String, dynamic>)['duration'] = 'nonfinite';
        final json = jsonEncode(snapshot).replaceFirst('"duration":"nonfinite"', '"duration":$value');
        await File(data.library).writeAsString(json);
        final restored = Profile.read(data);
        expect(restored.last(film)!.duration.isFinite, isFalse);
        expect(restored.resumeSource(film), isNull);
      }
      stored.record(film, 321, 0, source: source);
      expect(stored.resumeSource(film)?.fingerprint, source.fingerprint);
    }
  });

  test('旧 BT 历史只认观看前唯一相符的本机核验，不能猜测同片长的版本', () async {
    const listing = BtListing(
      title: '样片 1',
      originalTitle: 'Sample',
      year: 2024,
      imdb: 'tt1234567',
      url: 'https://rutor.info/torrent/123/fixture',
      quality: '2160p',
      provider: 'Rutor',
      durationSeconds: 5400,
    );
    final film = movie(1).copyWith(id: 'bt-film:${stableId(listing.url)}');
    final profile = Profile(data);
    BtMeasurement check(String hex, {DateTime? at}) => BtMeasurement.observe(
      listing,
      BtOption(
        name: 'Sample',
        provider: 'Rutor',
        quality: '2160p',
        magnet: 'magnet:?xt=urn:btih:${hex * 40}',
      ),
      width: 3840,
      height: 2160,
      seconds: 5400,
      now: at,
    )!;
    final measured = DateTime.now().subtract(const Duration(minutes: 5));
    final a = check('A', at: measured), b = check('B', at: measured.add(const Duration(minutes: 1)));
    profile.measure(a);
    profile.record(film, 321, 5400.03);
    expect(profile.resumeSource(film)?.fingerprint, a.fingerprint);
    profile.measure(b);
    expect(profile.resumeSource(film), isNull);
    profile.record(movie(1), 322, 5400);
    expect(profile.resumeSource(movie(1)), isNull);

    final watched = DateTime.now().subtract(const Duration(minutes: 2));
    final earlier = check('A', at: watched.subtract(const Duration(minutes: 1)));
    final later = check('B', at: watched.add(const Duration(minutes: 1)));
    final stored = Profile(data)
      ..record(film, 321, 5400)
      ..measure(earlier)
      ..measure(later);
    final snapshot = stored.toJson();
    ((snapshot['history'] as List).single as Map<String, dynamic>)['updated'] = watched
        .toUtc()
        .toIso8601String();
    await File(data.library).writeAsString(jsonEncode(snapshot));
    final restored = Profile.read(data);
    expect(restored.resumeSource(film)?.fingerprint, earlier.fingerprint);
    restored.blocked.add(earlier.fingerprint);
    expect(restored.resumeSource(film), isNull, reason: '不能用观看后核验的不同版本替代已撤销的原版本');
  });

  test('便携启动在 exe 同级落盘；绝对路径参数覆盖绑定而不更改绑定', () async {
    final install = await Directory(p.join(sandbox.path, '电影 程序')).create();
    final exe = p.join(install.path, 'Togata.exe');
    final portable = Paths.fromArgs([], executable: exe);
    expect(portable.profile, p.join(install.path, 'userdata'));
    final active = await Profile.open(portable);
    active.toggle(movie(0));
    await active.save();
    await active.close();

    final empty = p.join(sandbox.path, '指定 资料');
    final link = File(p.join(install.path, 'userdata.path'));
    await link.writeAsString('找不到的目录');
    expect(() => Paths.fromArgs([], executable: exe), throwsA(isA<FileSystemException>()));
    expect(() => Paths.fromArgs(['--profile'], executable: exe), throwsFormatException);
    expect(() => Paths.fromArgs(['--profile', '相对目录'], executable: exe), throwsFormatException);
    final custom = Paths.fromArgs(['--profile', empty], executable: exe);
    final separate = await Profile.open(custom);
    expect(separate.watchlist, isEmpty);
    await separate.close();
    expect(await link.readAsString(), '找不到的目录');

    await link.writeAsString('\uFEFFuserdata\r\n');
    final restored = await Profile.open(Paths.fromArgs([], executable: exe));
    expect(restored.saved(movie(0)), isTrue);
    await restored.close();
  });

  test('目标不可写时不切到另一份资料，提示如何改位置', () async {
    final install = await Directory(p.join(sandbox.path, '目录冲突')).create();
    await File(p.join(install.path, 'userdata')).writeAsString('existing file');
    final paths = Paths.fromArgs([], executable: p.join(install.path, 'Togata.exe'));
    await expectLater(
      Profile.open(paths),
      throwsA(isA<FileSystemException>().having((error) => error.message, 'message', contains('--profile'))),
    );
    expect(await File(paths.profile).readAsString(), 'existing file');
  });

  test('仅发现可导入且不是当前目录的 Next 测试版资料', () async {
    final appData = await Directory(p.join(sandbox.path, '模拟 AppData')).create();
    final old = await Directory(p.join(appData.path, 'Togata-Next')).create();
    final previous = Paths(data.installation, old.path);
    expect(Profile.previousNext(data, appData.path), isNull);
    final library = await File(previous.library).writeAsString('{"appearance":"editorial-light"}');
    expect(Profile.previousNext(previous, appData.path), isNull);
    final found = Profile.previousNext(data, appData.path)!;
    expect(found.profile, old.path);
    final current = Profile(data);
    await current.importSettings(Profile.read(found));
    expect(Profile.read(data).light, isTrue);
    expect(await library.readAsString(), '{"appearance":"editorial-light"}');
  });

  test('同目录互斥；保存途中收到更新，重开仍能看到最后的观看位置和收藏', () async {
    final active = await Profile.open(data);
    await expectLater(Profile.open(data), throwsStateError);
    final a = movie(0);
    active.toggle(a);
    active.record(a, 12, 5400);
    final writing = active.save();
    for (int i = 1; i <= 305; i++) {
      active.record(movie(i), 22, 5400);
    }
    active.record(a, 3000, 5400);
    active.toggle(movie(2));
    active.query('小城之春');
    active.query('小城之春');
    await Future.wait([writing, active.save()]);
    await active.close();

    final restored = await Profile.open(data);
    try {
      expect(restored.history.length, 300);
      expect(restored.saved(a), isTrue);
      expect(restored.saved(movie(2)), isTrue);
      expect(restored.last(a)?.resume, 3000);
      expect(restored.last(movie(1)), isNull);
      expect(restored.remaining(a), 2400);
      expect(restored.queries, ['小城之春']);
      expect(restored.toggle(a), isFalse);
      expect(restored.saved(a), isFalse);
      restored.remember = false;
      expect(restored.record(a, 3010, 5400), isFalse);
      restored.clearRecords();
      expect(restored.last(a), isNull);
      expect(restored.queries, isEmpty);
      expect(restored.saved(movie(2)), isTrue);
    } finally {
      await restored.close();
    }
  });

  test('网络规则写入失败后还原，重开保留单站选择和独立 HLS 模式', () async {
    final profile = await Profile.open(data);
    final desk = FilmDesk(data, profile);
    try {
      final blocked = await Directory(data.library).create();
      final rules = {'group:海报': 1, 'image.tmdb.org': 0, CatalogWeb.hlsRule: 2};
      await expectLater(desk.saveNetworkRules(rules), throwsA(isA<FileSystemException>()));
      expect(profile.networkRules, isEmpty);
      await blocked.delete();
      await desk.saveNetworkRules(rules);
      expect(Profile.read(data).networkRules, rules);
      expect(desk.net.mode('image.tmdb.org'), 'system');
      expect(desk.net.mode('images.metahub.space'), 'auto');
      expect(desk.net.mediaMode(MovieSource(url: 'https://media.example.org/list.m3u8')), 'direct');
      expect(desk.streams.active, isFalse);
    } finally {
      await desk.shutdown();
    }
  });

  test('旧资料重开后只启用仍可用的普通站和自定义站，保留想看', () async {
    final catalog = await Catalog.open(p.absolute('content'));
    final station = catalog.rules.first;
    const custom = SourceRule(name: '本机自选站', url: 'https://vod.example.org/api/');
    final profile = Profile(data)
      ..selectedSites = {station.url, custom.id, 'archive', '032A5ADBCC9AEB4756AA5C7C'}
      ..custom.add(custom)
      ..toggle(movie(1));
    await profile.save();
    final loaded = Profile.read(data)..bind(catalog);
    expect(loaded.enabled, {station.id, custom.id});
    expect(loaded.saved(movie(1)), isTrue);
    expect(
      catalog.enabledRules(loaded.enabled, custom: loaded.custom).map((rule) => rule.id),
      unorderedEquals([station.id, custom.id]),
    );
  });

  test('添加片源失败不改选择，成功后重开生效，移除时停用并刷新索引', () async {
    final paths = Paths(p.normalize(p.absolute('.')), sandbox.path, offlineCovers: true);
    final profile = await Profile.open(paths);
    final desk = FilmDesk(paths, profile);
    try {
      await desk.load();
      final source = importRules('[{"name":"测试片源","api":"https://vod.example.org/api/"}]').single;
      final unavailable = await Directory(paths.library).create();
      final before = desk.index.epoch;
      await expectLater(desk.saveSources({source.id}, [source]), throwsA(isA<FileSystemException>()));
      expect(profile.custom, isEmpty);
      expect(profile.selectedSites, isNull);
      expect(desk.index.epoch, before);
      await unavailable.delete();

      await desk.saveSources({source.id}, [source]);
      final restored = Profile.read(paths);
      expect(restored.custom.single.url, source.url);
      expect(restored.enabled, {source.id});
      final enabled = desk.index.epoch;
      expect(enabled, greaterThan(before));
      await desk.saveSources({}, []);
      expect(desk.index.epoch, greaterThan(enabled));
      expect(desk.enabled, isEmpty);
      expect(Profile.read(paths).custom, isEmpty);
    } finally {
      await desk.shutdown();
    }
  });

  test('清空观看进度只移除续播点，保留想看、搜索词和留影；隐私页可一次清空', () async {
    final a = movie(1);
    final profile = Profile(data)
      ..record(a, 75, 5400)
      ..toggle(a)
      ..query('小城之春')
      ..mark(Frame.capture(a, 72, 5400));
    expect(profile.last(a)?.resume, 75);
    profile.clearProgress();
    await profile.save();
    final saved = Profile.read(data);
    expect(saved.last(a), isNull);
    expect(saved.queries, ['小城之春']);
    expect(saved.frames.single.position, 72);
    expect(saved.saved(a), isTrue);
    saved.clearRecords();
    expect(saved.queries, isEmpty);
    expect(saved.frames, isEmpty);
    expect(saved.saved(a), isTrue);
  });

  test('2.0 数字来源、本机路径、同名留影中断续导：不覆盖旧文件、不重复导入', () async {
    final previous = Paths(data.installation, p.join(data.profile, 'old'));
    await Directory(previous.frames).create(recursive: true);
    await Directory(data.frames).create(recursive: true);
    final path = p.join(previous.profile, 'Movie.mp4');
    await File(path).writeAsBytes([1]);
    final imported = importMovie(path);
    final legacy = {
      'id': imported.id,
      'title': 'Movie',
      'origin': 3,
      'durationSeconds': 0,
      'sources': [
        {'label': '本地文件', 'url': path, 'height': 1080, 'width': 1920, 'measured': true},
      ],
    };
    final shot = Frame.capture(imported, 12, 120);
    final other = Frame(
      'Togata-20240930-101010-123.png',
      imported.id,
      imported.identity,
      'Movie',
      0,
      42,
      120,
      DateTime.utc(2024),
    );
    await shot.file(previous).writeAsBytes([12, 13, 14]);
    await shot.file(data).writeAsBytes([12, 13, 14]);
    await other.file(previous).writeAsBytes([42, 43, 44]);
    await other.file(data).writeAsBytes([45, 46, 47]);
    final oldJson = jsonEncode({
      'selectedSites': [],
      'quality': 4,
      'qualityPicked': true,
      'volume': 32,
      'networkRules': {'one': 1},
      'imports': [legacy],
      'watchlist': [legacy],
      'history': [
        {'movie': legacy, 'position': 12, 'duration': 120, 'updated': '2020-01-02T00:00:00Z'},
      ],
      'frames': [shot, other],
      'queries': ['电影'],
    });
    await File(previous.library).writeAsString(oldJson);
    final old = Profile.read(previous);
    expect(old.watchlist.single.personal, isTrue);
    expect(old.watchlist.single.sources.single.url, path);
    final current = Profile(data);
    current.record(imported, 36, 120);
    expect(await current.mergeLibrary(old), 1);
    expect(await current.mergeLibrary(old), 1);
    expect(current.tier, 1080);
    expect(current.watchlist.length, 1);
    expect(current.imports.length, 1);
    expect(current.frames.single.name, shot.name);
    expect(current.last(imported)?.resume, 36);
    expect(await other.file(data).readAsBytes(), [45, 46, 47]);
    expect(await File(previous.library).readAsString(), oldJson);
    await current.importSettings(old);
    final restored = Profile.read(data);
    expect(restored.tier, 2160);
    expect(restored.locked, isTrue);
    expect(restored.volume, 32);
    expect(restored.networkRules, {'one': 1});
    expect(restored.frames.single.find(restored.watchlist)?.id, imported.id);
  });

  test('BT 旧核验文件只读一次；用户撤销的指纹不会在下次启动被复活', () async {
    final measurement = BtMeasurement.fromJson({'fingerprint': 'abc', 'checkedAt': '2026-12-10T00:00:00Z'});
    await File(p.join(data.profile, 'bt-verified.json')).writeAsString(jsonEncode([measurement]));
    await File(data.library).writeAsString('{}');
    final current = Profile.read(data);
    expect(current.measurements.single.fingerprint, 'abc');
    current.measurements.clear();
    current.blocked.add('abc');
    await current.save();
    final restored = Profile.read(data);
    expect(restored.measurements, isEmpty);
    expect(restored.blocked, {'abc'});
  });

  test('按剩余时长抽片，一轮内不重复，跨轮不连抽同一部', () {
    final profile = Profile(data);
    for (final id in [1, 2, 3]) {
      profile.toggle(movie(id));
    }
    profile.record(movie(1), 5000, 5400);
    profile.record(movie(2), 4900, 5400);
    final draw = WatchlistDraw(Random(47));
    String pick() {
      final result = draw.next(profile, 10, (_) => true);
      expect(result.count, 2);
      return result.film!.id;
    }

    final first = pick(), second = pick();
    expect({first, second}, {'film:1', 'film:2'});
    expect(pick(), isNot(second));
    expect(draw.next(profile, 5, (_) => true).film, isNull);
  });
}
