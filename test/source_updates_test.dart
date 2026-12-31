import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:togata/catalog/domain_rules.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/catalog/source_blocklist.dart';
import 'package:togata/catalog/web.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/source_updates.dart';
import 'package:togata/transport.dart';
import 'package:togata/worker.dart';

void main() {
  late Profile profile;
  late CatalogWeb net;
  late SourceUpdates updates;
  final blocked = <ProtectionEvent>[];
  final requested = <Uri>[];
  late int resets;
  late bool downloading;
  late int status;
  Completer<void>? pending;
  final entry = Uri.https('movie.example.org', '/one');
  final media = Uri.https('cdn.example.net', '/video.m3u8');

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('togata-rule-check-');
    addTearDown(() => root.delete(recursive: true));
    profile = Profile(Paths(root.path, root.path));
    addTearDown(profile.close);
    blocked.clear();
    requested.clear();
    downloading = false;
    resets = 0;
    pending = null;
    status = HttpStatus.ok;
    net = CatalogWeb(
      profile.networkRules,
      profile.paths.cache,
      policy: () => profile.networkPolicy,
      onBlocked: blocked.add,
      transport: (uri, direct, limit) async {
        requested.add(uri);
        expect(direct, isFalse);
        if (uri == entry || status == 302) {
          return (status: 302, bytes: Uint8List(0), headers: {'location': media.toString()});
        }
        expect(uri.toString(), 'https://togata-sync.togata.workers.dev/v1/source-blocklist');
        expect(limit, 16 * 1024);
        await pending?.future;
        return (
          status: status,
          bytes: utf8.encode(
            jsonEncode({
              'version': 2,
              'blocked': [...SourceBlocklist.builtin.blocked, '*.example.net'],
            }),
          ),
          headers: <String, String>{},
        );
      },
    );
    addTearDown(net.dispose);
    updates = SourceUpdates(
      profile,
      net,
      busy: () => downloading,
      invalidate: () {
        resets++;
        net.resetConnections();
      },
    );
    addTearDown(updates.dispose);
  });

  test('启动和手动检查共享一次请求，旧设置草稿不会清除新清单，目录跳转和中继均拦截', () async {
    final draft = NetworkPolicy.custom
        .withDomains({media.host: DomainAction.system})
        .withProxy('127.0.0.1:9876');
    await Future.wait([updates.onStartup(), updates.check()]);
    await updates.onStartup();
    expect(requested, hasLength(1));
    expect(updates.value.version, 2);
    expect(resets, 1);
    await profile.saveNetworkSettings({}, const BtNetwork(), draft, mediaActive: false);
    final saved = Profile.read(profile.paths).networkPolicy;
    expect(saved.fixedProxy, '127.0.0.1:9876');
    expect(saved.action(media.host), DomainAction.block);
    expect(saved.domains[media.host], DomainAction.system);
    expect(saved.mediaOptions['protection'], {
      'strict': false,
      'blocked': contains('*.example.net'),
      'rules': {media.host: 'system'},
      'proxy': saved.proxy,
    });
    await expectLater(net.fetch(entry, 20), throwsA(isA<HttpException>()));
    expect(requested.last, entry);
    expect(requested, hasLength(2));
    expect(
      () => RustRelay.open(
        media.toString(),
        hls: true,
        mode: 'direct',
        policy: saved,
        onBlocked: blocked.add,
        command: (_, _) => fail('已禁止的媒体不能交给中继'),
      ),
      throwsA(isA<WorkerProblem>()),
    );
    expect(blocked, [ProtectionEvent.blockedDomain, ProtectionEvent.blockedDomain]);
  });

  test('拒绝清单跳转和非完整响应，重启后沿用上次成功的拦截和错误状态', () async {
    await updates.check();
    final checked = updates.value.checkedAt;
    for (status in [302, 206, 404]) {
      await updates.check();
      expect(updates.value.error, isNotNull);
      expect(updates.value.checkedAt, checked);
      expect(updates.value.blocks(media.host), isTrue);
    }
    await updates.onStartup();
    expect(requested, hasLength(4));
    expect(requested.toSet(), hasLength(1));
    expect(resets, 1);
    final saved = Profile.read(profile.paths).networkPolicy;
    expect(saved.blocklist.error, isNotNull);
    expect(saved.action(media.host), DomainAction.block);
  });

  test('下载与播放中不自动请求，迟到的清单留待下次启动或空闲时应用', () async {
    downloading = true;
    await updates.onStartup();
    downloading = false;
    profile.activePlayers++;
    await updates.onStartup();
    await expectLater(updates.check(), throwsA(isA<NetworkInUse>()));
    expect(requested, isEmpty);
    profile.activePlayers--;
    pending = Completer<void>();
    final checking = updates.onStartup();
    profile.activePlayers++;
    pending!.complete();
    await checking;
    expect(requested, hasLength(1));
    expect(updates.value.version, 1);
    expect(resets, 0);
    expect(updates.value.pending?.version, 2);
    expect(Profile.read(profile.paths).networkPolicy.blocklist.version, 2);
    profile.activePlayers--;
    await updates.onStartup();
    expect(updates.value.version, 1);
    await updates.check();
    expect(updates.value.version, 2);
    expect(requested, hasLength(1));
  });

  test('检查中关闭自动更新后迟到的响应不能覆盖选择，仍可手动更新', () async {
    pending = Completer<void>();
    final checking = updates.onStartup();
    await updates.setAutomatic(false);
    pending!.complete();
    await checking;
    await updates.onStartup();
    expect(requested, hasLength(1));
    expect(updates.value.autoUpdate, isFalse);
    expect(updates.value.version, 1);
    await updates.check();
    expect(requested, hasLength(2));
    final saved = Profile.read(profile.paths).networkPolicy.blocklist;
    expect(saved.version, 2);
    expect(saved.autoUpdate, isFalse);
    expect(resets, 1);
  });

  test('严格防护下检查清单也必须走系统代理，禁止直连时继续使用内置规则', () async {
    profile.networkPolicy = NetworkPolicy.strict;
    final client = CatalogWeb(
      {},
      profile.paths.cache,
      policy: () => profile.networkPolicy,
      systemProxy: (_) async => 'DIRECT',
      onBlocked: blocked.add,
      transport: (_, _, _) async => fail('系统选择直连时不应发出更新请求'),
    );
    addTearDown(client.dispose);
    final result = await SourceBlocklist.builtin.check(client.fetchBlocklist);
    expect(result.error, isNotNull);
    expect(result.blocks('sub.localhost.direct'), isTrue);
    expect(blocked, [ProtectionEvent.proxyRequired]);
  });
}
