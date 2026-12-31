import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/domain_rules.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/desk.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/sync/merge.dart';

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

  test('关闭方式、侧边按键和自动小窗只改变各自的本机偏好，重开后能读回', () async {
    await File(data.library).writeAsString('{}');
    final profile = Profile.read(data);
    expect(profile.closeAction, WindowCloseAction.ask);
    expect(profile.autoPip, isFalse);
    expect(profile.railRight, isFalse);

    await profile.setCloseAction(WindowCloseAction.tray);
    await profile.setRailRight(true);
    final reopened = Profile.read(data);
    expect(reopened.railRight, isTrue);
    expect(reopened.closeAction, WindowCloseAction.tray);
    expect(reopened.autoPip, isFalse);
    await reopened.setAutoPip(true);
    expect(Profile.read(data).autoPip, isTrue);
    expect(Profile.read(data).closeAction, WindowCloseAction.tray);

    await reopened.setCloseAction(WindowCloseAction.quit);
    expect(Profile.read(data).closeAction, WindowCloseAction.quit);
    expect(Profile.read(data).autoPip, isTrue);
    await reopened.setCloseAction(WindowCloseAction.ask);
    await reopened.setAutoPip(false);
    final reset = Profile.read(data);
    expect(reset.closeAction, WindowCloseAction.ask);
    expect(reset.autoPip, isFalse);
    expect(reset.railRight, isTrue);
  });

  test('手机自动换线默认开启，关闭后重启或迁移其他设备的设置仍保留本机选择', () async {
    await File(data.library).writeAsString('{}');
    final profile = Profile.read(data);
    expect(profile.autoSwitchMobile, isTrue);
    await profile.setAutoSwitchMobile(false);
    final reopened = Profile.read(data);
    expect(reopened.autoSwitchMobile, isFalse);
    await reopened.importSettings(Profile(data));
    expect(Profile.read(data).autoSwitchMobile, isFalse);
    await reopened.setAutoSwitchMobile(true);
    expect(Profile.read(data).autoSwitchMobile, isTrue);
  });

  test('保存关闭方式、小窗和自动换线失败会恢复原偏好', () async {
    final profile = Profile(data)
      ..closeAction = WindowCloseAction.tray
      ..autoPip = true;
    await Directory(data.library).create();
    await expectLater(profile.setCloseAction(WindowCloseAction.quit), throwsA(isA<FileSystemException>()));
    await expectLater(profile.setAutoPip(false), throwsA(isA<FileSystemException>()));
    await expectLater(profile.setAutoSwitchMobile(false), throwsA(isA<FileSystemException>()));
    await expectLater(profile.setRailRight(true), throwsA(isA<FileSystemException>()));
    expect(profile.railRight, isFalse);
    expect(profile.closeAction, WindowCloseAction.tray);
    expect(profile.autoPip, isTrue);
    expect(profile.autoSwitchMobile, isTrue);
  });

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

  test('不同目录的同年同 IMDb 影片共用最新断点，重开后仍能从任一片名找回和移除', () async {
    final online = movie(1).copyWith(imdb: 'tt1111111');
    final torrent = online.copyWith(id: 'bt-film:fixture', title: 'Fixture', durationSeconds: 5440);
    final bt = HistorySource.capture(MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'a' * 40}'))!;
    final direct = HistorySource.capture(
      MovieSource(provider: 'A', url: 'https://fixture.invalid/video.mp4'),
    )!;
    final profile = Profile(data)..record(torrent, 322, 5440, source: bt);
    await profile.save();
    final reopened = Profile.read(data);
    expect(reopened.last(online)?.resume, 322);
    expect(reopened.last(online.copyWith(year: 2025)), isNull);
    expect(reopened.last(online.copyWith(personal: true)), isNull);
    expect(reopened.last(online.copyWith(id: 'episode:fixture.1')), isNull);
    expect(reopened.last(online.copyWith(durationSeconds: 4800)), isNull);
    expect(reopened.last(online.copyWith(imdb: 'tt2222222')), isNull);
    reopened.record(online, 410, 5400, source: direct);
    await reopened.save();
    final again = Profile.read(data);
    expect(again.history.single.position, 410);
    expect(again.last(torrent)?.resume, 410);
    expect(again.resumeSource(torrent)?.bt, isFalse);
    again.removeRecord(torrent);
    expect(again.history, isEmpty);
  });

  test('跨源容差只用于同片进度，保留越界、时长变化和同源重试保护', () {
    expect(resumeAt(320, 7200, 7290, crossSource: true, saved: true), 315);
    expect(resumeAt(320, 7290, 7200, crossSource: true), 320);
    expect(resumeAt(320, 7200, 7291, crossSource: true), 0);
    expect(resumeAt(320, 7200, 7240), 0);
    expect(resumeAt(7202, 7240, 7200, saved: true, crossSource: true), 0);
    expect(samePlaybackTimeline(600, 630), isTrue);
    expect(samePlaybackTimeline(600, 631), isFalse);
    expect(samePlaybackTimeline(7200, 0), isFalse);
  });

  test('同一时间轴的历史续播回退五秒，显式定位保持原位', () {
    for (final duration in [0, 1200, 5400, 12000]) {
      for (final position in [0.0, 4.75, 5.0, 5.25, 321.25]) {
        final reason = 'position=$position, duration=$duration';
        expect(resumeAt(position, duration.toDouble(), duration), position, reason: reason);
        expect(
          resumeAt(position, duration.toDouble(), duration, saved: true),
          position < 5 ? 0 : position - 5,
          reason: reason,
        );
      }
      if (duration > 0) {
        for (final position in [duration.toDouble(), duration + 0.25]) {
          for (final saved in [false, true]) {
            expect(
              resumeAt(position, duration.toDouble(), duration, saved: saved),
              0,
              reason: 'position=$position, duration=$duration, saved=$saved',
            );
          }
        }
        expect(
          resumeAt(321, duration.toDouble(), duration + 20, saved: true),
          0,
          reason: 'duration=$duration',
        );
      }
    }
  });

  test('无法换算为有限毫秒的历史位置或片长不影响其他书签', () async {
    final film = movie(1);
    final other = movie(2);
    final sources = [
      HistorySource.capture(MovieSource(provider: 'Studio', url: 'https://fixture.invalid/video.mp4'))!,
      HistorySource.capture(MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'A' * 40}'))!,
    ];
    for (final source in sources) {
      final stored = Profile(data)
        ..record(other, 300, 0, source: source)
        ..record(film, 321, 5400, source: source);
      for (final field in ['duration', 'position']) {
        for (final value in ['1e999', '-1e999', '1e308', '-1e308']) {
          final reason = 'BT=${source.bt}, $field=$value';
          final snapshot = stored.toJson();
          (snapshot['history'] as List<JsonMap>).first[field] = 'nonfinite';
          await File(data.library).writeAsString(jsonEncode(snapshot).replaceFirst('"nonfinite"', value));
          final restored = Profile.read(data);
          expect(restored.last(film), isNull, reason: reason);
          expect(restored.resumeSource(film), isNull, reason: reason);
          final invalid = double.parse(value);
          expect(
            restored.record(other, field == 'position' ? invalid : 321, field == 'duration' ? invalid : 0),
            isFalse,
            reason: reason,
          );
          await restored.save();
          final reopened = Profile.read(data);
          expect(reopened.last(other)?.resume, 300, reason: reason);
          expect(reopened.last(other)?.duration, 0, reason: reason);
          expect(reopened.resumeSource(other)?.fingerprint, source.fingerprint, reason: reason);
        }
      }
    }
  });

  test('无法换算为有限毫秒的留影位置或片长不影响其他留影', () async {
    final film = movie(1);
    final frame = Frame.capture(film, 12, 0);
    for (final field in ['duration', 'position']) {
      for (final value in ['1e999', '-1e999', '1e308', '-1e308']) {
        final reason = '$field=$value';
        final snapshot = (Profile(data)..mark(frame)).toJson();
        snapshot['frames'] = [
          {...frame.toJson(), 'name': 'Togata-20000101-000000-000.png', field: 'nonfinite'},
          frame.toJson(),
        ];
        await File(data.library).writeAsString(jsonEncode(snapshot).replaceFirst('"nonfinite"', value));
        final restored = Profile.read(data);
        expect(restored.frames.map((shot) => shot.name), [frame.name], reason: reason);
        expect(restored.frames.single.position, 12, reason: reason);
        await restored.save();
        expect(Profile.read(data).frames.single.duration, 0, reason: reason);
      }
    }
  });

  test('已记录的 BT 来源只匹配同一指纹和画质，未知画质只匹配指纹', () {
    const listing = BtListing(
      title: '样片',
      originalTitle: 'Sample',
      year: 2024,
      imdb: 'tt1234567',
      url: 'https://rutor.info/torrent/123/fixture',
      quality: '2160p',
      provider: 'Rutor',
      durationSeconds: 5400,
    );
    String magnet(String hex) => 'magnet:?xt=urn:btih:${hex * 40}';
    for (final release in ['A', 'B']) {
      final option = BtOption(name: '样片', provider: 'Rutor', quality: '2160p', magnet: magnet(release));
      final edition = BtEdition(
        listing,
        BtMeasurement.observe(listing, option, width: 3840, height: 2160, seconds: 5400)!,
      );
      for (final previous in ['A', 'B']) {
        for (final (tier, accepted) in [(0, true), (2160, true), (1080, false), (1440, false)]) {
          final route = MovieSource(provider: 'BT', url: magnet(previous), tier: tier);
          final source = HistorySource.capture(route)!;
          final restored = HistorySource.fromJson(source.toJson())!;
          expect(
            restored.matchesEdition(edition),
            release == previous && accepted,
            reason: 'release=$release, previous=$previous, tier=$tier',
          );
        }
      }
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
    final watched = DateTime.now().subtract(const Duration(minutes: 2));
    BtMeasurement check(String hex, DateTime at, {int seconds = 5400}) => BtMeasurement.observe(
      listing,
      BtOption(
        name: 'Sample',
        provider: 'Rutor',
        quality: '2160p',
        magnet: 'magnet:?xt=urn:btih:${hex * 40}',
      ),
      width: 3840,
      height: 2160,
      seconds: seconds,
      now: at,
    )!;
    final before = watched.subtract(const Duration(minutes: 1));
    final original = check('A', before);
    final alternatives = {
      '同样符合的版本': check('B', watched),
      '观看后才核验': check('B', watched.add(const Duration(minutes: 1))),
      '核验已过期': check('B', watched.subtract(const Duration(days: 31))),
      '片长相差超过一秒': check('B', before, seconds: 5402),
    };
    for (final scenario in alternatives.entries) {
      for (final order in [
        [original, scenario.value],
        [scenario.value, original],
      ]) {
        final stored = Profile(data);
        for (final row in order) {
          stored.measure(row);
        }
        stored.record(film, 321, 5400.03);
        final snapshot = stored.toJson();
        (snapshot['history'] as List<JsonMap>).single['updated'] = watched.toUtc().toIso8601String();
        await File(data.library).writeAsString(jsonEncode(snapshot));
        final restored = Profile.read(data);
        final ambiguous = scenario.key == '同样符合的版本';
        expect(
          restored.resumeSource(film)?.fingerprint,
          ambiguous ? null : original.fingerprint,
          reason: scenario.key,
        );
        restored.blocked.add(original.fingerprint);
        expect(
          restored.resumeSource(film)?.fingerprint,
          ambiguous ? scenario.value.fingerprint : null,
          reason: scenario.key,
        );
        restored.record(movie(1), 321, 5400);
        expect(restored.resumeSource(movie(1)), isNull, reason: scenario.key);
      }
    }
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

  test('新装默认防护，升级会保留已选线路、BT 高级选项和手机主动预读', () async {
    final fresh = Profile.read(data);
    expect(fresh.basicProtection, isTrue);
    expect(fresh.effectiveWarmup, isFalse);
    fresh.networkPolicy = NetworkPolicy.custom;
    expect(fresh.effectiveWarmup, isFalse);
    await fresh.save();
    expect(Profile.read(data).basicProtection, isFalse);

    Future<Profile> upgrade(Map<String, Object> settings) async {
      await File(data.library).writeAsString(jsonEncode({'warmup': true, ...settings}));
      return Profile.read(data);
    }

    final defaults = await upgrade({
      'networkRules': {'group:海报': 0},
    });
    expect(defaults.basicProtection, isTrue);
    expect(defaults.effectiveWarmup, isFalse);
    for (final mode in [1, 2]) {
      final custom = await upgrade({
        'networkRules': {'group:海报': mode},
      });
      expect(custom.basicProtection, isFalse);
      expect(custom.networkRules['group:海报'], mode);
    }
    final peers = await upgrade({
      'btNetwork': {'listen': true, 'upnp': true},
    });
    expect(peers.effectiveBtNetwork.upnp, isTrue);
    expect(peers.effectiveBtNetwork.allowNetworkChange, isFalse);
    await File(p.join(data.profile, 'mobile-warmup')).writeAsBytes([1]);
    expect((await upgrade({})).effectiveWarmup, isTrue);
    expect((await upgrade({'warmup': false})).basicProtection, isTrue);
  });

  test('基础防护暂停额外 BT 能力与预读，重开后切回自定义可恢复，本机选择不参与迁移或同步', () async {
    const preferences = BtNetwork(
      listen: true,
      upnp: true,
      holepunch: true,
      webSeed: true,
      autoPlayback: true,
      allowNetworkChange: true,
    );
    final custom = Profile(data)
      ..networkPolicy = NetworkPolicy.custom
      ..btNetwork = preferences
      ..warmup = true;
    final local = Profile(data);
    await local.importSettings(custom);
    expect(local.basicProtection, isTrue);
    expect(local.btNetwork.allowNetworkChange, isFalse);
    local.btNetwork = preferences;
    await local.save();
    final restored = Profile.read(data);
    expect(restored.effectiveBtNetwork, const BtNetwork());
    expect(restored.effectiveWarmup, isFalse);
    restored.networkPolicy = NetworkPolicy.custom;
    expect(restored.effectiveWarmup, isTrue);
    expect(restored.effectiveBtNetwork, preferences);
    final remote = SyncMerge(restored).preview().remoteData;
    expect(remote, isNot(contains('basicProtection')));
    expect(remote, isNot(contains('allowNetworkChange')));
    SyncMerge(local, remote: remote).preview().after.restore(local);
    expect(local.basicProtection, isTrue);
    expect(local.effectiveBtNetwork.allowNetworkChange, isFalse);
  });

  test('网络规则写入失败后还原，重开保留单站选择和独立 HLS 模式', () async {
    final profile = await Profile.open(data);
    final desk = FilmDesk(data, profile);
    try {
      final blocked = await Directory(data.library).create();
      final rules = {'group:海报': 1, 'image.tmdb.org': 0, CatalogWeb.hlsRule: 2};
      await expectLater(
        desk.saveNetworkRules(rules, policy: NetworkPolicy.custom),
        throwsA(isA<FileSystemException>()),
      );
      expect(profile.basicProtection, isTrue);
      expect(profile.networkRules, isEmpty);
      await blocked.delete();
      await desk.saveNetworkRules(rules, policy: NetworkPolicy.custom);
      expect(Profile.read(data).networkRules, rules);
      expect(desk.net.mode('image.tmdb.org'), 'system');
      expect(desk.net.mode('images.metahub.space'), 'auto');
      expect(desk.net.mediaMode(MovieSource(url: 'https://media.example.org/list.m3u8')), 'direct');
      await desk.saveNetworkRules(rules, policy: NetworkPolicy.basic);
      expect(desk.net.mode('images.metahub.space'), 'system');
      expect(desk.net.mediaMode(MovieSource(url: 'https://media.example.org/list.m3u8')), 'system');
      final reopened = Profile.read(data);
      expect(reopened.basicProtection, isTrue);
      expect(reopened.networkRules, rules);
      expect(desk.streams.active, isFalse);
    } finally {
      await desk.shutdown();
    }
  });

  test('严格模式和域名规则重开仍生效，退出严格模式时恢复自动换线、删除的规则不回流', () async {
    final profile = Profile(data)..warmup = true;
    final protected = NetworkPolicy(NetworkProtection.strict, {
      '*.example.org': DomainAction.block,
      'cdn.example.net': DomainAction.system,
    });
    await profile.saveNetworkSettings({}, const BtNetwork(), protected, mediaActive: false);
    final local = Profile.read(data);
    expect(local.strictProtection, isTrue);
    expect(local.effectiveWarmup, isFalse);
    expect(local.autoSwitchMobile, isFalse);
    expect(local.networkPolicy.action('media.example.org'), DomainAction.block);
    expect(local.networkPolicy.action('cdn.example.net'), DomainAction.proxy);
    expect(local.networkPolicy.action('unknown.example.com'), DomainAction.proxy);
    expect(local.toJson()['basicProtection'], isTrue);
    await local.saveNetworkSettings({}, const BtNetwork(), NetworkPolicy.basic, mediaActive: false);
    final cleared = Profile.read(data);
    expect(cleared.networkPolicy.sameAs(NetworkPolicy.basic), isTrue);
    expect(cleared.autoSwitchMobile, isTrue);
    expect(cleared.networkPolicy.action('localtest.me'), DomainAction.block);
    expect(cleared.networkPolicy.mediaOptions['protection'], {
      'strict': false,
      'rules': isEmpty,
      'blocked': cleared.networkPolicy.blocklist.blocked,
    });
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
