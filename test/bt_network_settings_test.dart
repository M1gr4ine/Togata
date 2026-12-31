import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/catalog/network_rules.dart';
import 'package:togata/desk.dart';
import 'package:togata/downloads.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/imports.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/playback_session.dart';
import 'package:togata/profile.dart';
import 'package:togata/sync/merge.dart';
import 'package:togata/ui/bt_network.dart';
import 'package:togata/worker.dart';

import 'support/mobile_bt.dart';

const _on = BtNetwork(listen: true, upnp: true, holepunch: true, webSeed: true, autoPlayback: true);
final _topic = 'magnet:?xt=urn:btih:${'A' * 40}&xt=urn:btmh:1220${'B' * 64}';
const _base = 'https://files.example.org/movies/';
const _file = 'http://mirror.example.org/film.mkv';
final _signed = Uri.https('files.example.org', '/movie.mkv', {'ref': 'fixture+one&two'}).toString();
final _input = '$_topic&WS=${Uri.encodeQueryComponent(_base)}&%61s=${Uri.encodeQueryComponent(_signed)}';
final _root = Directory(p.absolute('_work', 'bt-boost', 'settings'));

class _Library extends ChangeNotifier implements MobileLibrary {
  _Library(this.profile);
  @override
  final Profile profile;
  @override
  Paths get paths => profile.paths;
  @override
  late final downloads = MovieDownloads(paths.profile, mobile: true, add: (_) async {});
  @override
  late final net = CatalogWeb(profile.networkRules, paths.cache);
  @override
  String get btCache => p.join(paths.profile, 'bt');
  @override
  final channel = const MethodChannel('app.togata/mobile');
  final opens = <Message>[];
  int resets = 0;
  @override
  void resetNetwork() => resets++;
  @override
  String internalUrl(Film film, MovieSource source) => source.url;
  @override
  MediaTransport createBtTransfer() => MockMobileBt((op, body) {
    if (op == 'btOpen') opens.add(body);
    throw const WorkerProblem('模拟停止。', 'cancelled');
  });
  @override
  void dispose() {
    downloads.dispose();
    net.dispose();
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<Profile> _profile() async {
  await _root.create(recursive: true);
  final temp = await _root.createTemp('profile-');
  addTearDown(() async {
    if (p.isWithin(_root.path, temp.path)) await temp.delete(recursive: true);
  });
  return Profile(Paths(temp.path, temp.path, macOS: !Platform.isWindows));
}

void main() {
  test('手机缓冲提示仅在镜像参与时单列镜像速率', () {
    final data = {'peers': 3, 'rate': 1048576};
    expect(mobileTransferSummary(data), '3 个节点 · 1.00 MiB/s');
    expect(mobileTransferSummary({'peers': 0, 'recovery': 'reconnecting'}), contains('正在重连供片节点'));
    expect(
      mobileTransferSummary({...data, 'webSeedCount': 2, 'webSeedRate': 524288}),
      '3 个节点 · 1.00 MiB/s\n2 个镜像 · 0.50 MiB/s',
    );
  });

  test('手机详情区分镜像流量与节点收速，仅展示已知入站与映射状态', () {
    final state = <String, dynamic>{
      'webSeedCount': 2,
      'webSeedBytes': 3145728,
      'webSeedVerifiedBytes': 2097152,
      'webSeedRoute': 'systemProxy',
      'webSeedRate': 524288,
      'rate': 1048576,
      'inbound': 'dual',
      'portMapping': 'pending',
      'headerReady': true,
    };
    final text = mobileTransferDetails(state, 0, 1);
    for (final part in [
      '1.00 MiB/s',
      '镜像 2 个',
      '镜像接收 3.00 MiB',
      '镜像已校验 2.00 MiB',
      '系统代理',
      '0.50 MiB/s',
      '入站 IPv4 和 IPv6',
      '端口映射 申请中',
    ]) {
      expect(text, contains(part));
    }
    expect(text, isNot(contains('1.50 MiB/s')));
    expect(mobileTransferDetails({'inbound': 'off', 'portMapping': 'off'}, 0, 1), isNot(contains('入站')));
    expect(mobileTransferDetails({'inbound': _signed, 'portMapping': _file}, 0, 1), isNot(contains('example.org')));
  });

  test('旧资料默认关闭，非布尔值不授权，关闭监听会撤销端口映射', () {
    const off = {'listen': false, 'upnp': false, 'holepunch': false, 'webSeed': false, 'autoPlayback': false};
    expect(BtNetwork.fromJson(null).toJson(), off);
    expect(BtNetwork.fromJson({'upnp': true, 'webSeed': 'true', 'listen': 1, 'autoPlayback': 1}).toJson(), off);
    expect(BtNetwork.fromJson({'webSeed': true}).autoPlayback, isFalse);
    final closed = _on.copyWith(listen: false);
    expect(closed.upnp, isFalse);
    expect(closed.copyWith(listen: true).upnp, isFalse);
    expect(closed.holepunch && closed.webSeed, isTrue);
  });

  test('桌面和手机只持久化开关，保留线路，历史与同步不含镜像', () async {
    final profile = await _profile();
    final desk = FilmDesk(profile.paths, profile);
    addTearDown(desk.shutdown);
    final library = _Library(profile);
    addTearDown(library.dispose);
    profile.networkRules['future'] = 2;
    final movie = Film(
      id: btMagnetId(_input)!,
      title: '测试',
      indexed: true,
      personal: true,
      sources: [MovieSource(url: _input, provider: 'BT')],
    );
    profile.record(movie, 10, 200);
    final snapshot = SyncSnapshot.capture(profile);
    await desk.saveNetworkRules({'future': 2}, bt: _on);
    final read = Profile.read(profile.paths);
    expect(read.btNetwork.toJson(), _on.toJson());
    expect(read.networkRules, {'future': 2});
    expect(read.history.single.film.sources, isEmpty);
    expect(snapshot.matches(profile), isTrue);
    final remote = SyncMerge(profile).preview().remoteData;
    expect(remote, isNot(contains('btNetwork')));
    expect(remote, isNot(contains('webSeed')));
    expect(remote, isNot(contains('autoPlayback')));
    expect(File(profile.paths.library).readAsStringSync(), isNot(contains('example.org')));
    await NetworkRuleDraft(library.net).save(library, bt: _on.copyWith(autoPlayback: false));
    final reopened = Profile.read(profile.paths).btNetwork;
    expect(reopened.autoPlayback, isFalse);
    expect(reopened.webSeed, isTrue);
    expect(library.resets, 0);
  });

  test('线路和 BT 选项保存失败时同时回滚', () async {
    final profile = await _profile();
    final desk = FilmDesk(profile.paths, profile);
    addTearDown(desk.shutdown);
    final library = _Library(profile);
    addTearDown(library.dispose);
    await Directory(profile.paths.library).create();
    final draft = NetworkRuleDraft(library.net)..select('future', 2);
    for (final save in [
      () => desk.saveNetworkRules({'future': 2}, bt: _on),
      () => draft.save(library, bt: _on),
    ]) {
      await expectLater(save(), throwsA(isA<FileSystemException>()));
      expect(profile.btNetwork.listen, isFalse);
      expect(profile.btNetwork.autoPlayback, isFalse);
      expect(profile.networkRules, isEmpty);
    }
  });

  test('手填镜像必须是标准端口的公网同文件直链，拒绝目录、本地地址与凭据', () {
    expect(btFileMirrors('$_file\r\n$_signed\n$_file\n'), [_file, _signed]);
    expect(btFileMirrors(' '), isEmpty);
    for (final invalid in [
      _base,
      'https://files.example.org',
      'file:///local',
      'https://localhost/a',
      'https://cdn.local/a',
      'http://home.internal/a',
      'http://domain.corp/a',
      'https://127.0.0.1/a',
      'http://8.8.8.8/a',
      'http://[::1]/a',
      'http://127.1/a',
      'http://user@files.example.org/a',
      'https://@files.example.org/a',
      'http://files.example.org:8080/a',
      '$_file#abc',
      '$_file%00',
      '$_file%0A',
      '$_file x',
      '$_file${'x' * 8192}',
      List.generate(9, (i) => '$_file$i').join('\n'),
    ]) {
      expect(() => btFileMirrors(invalid), throwsA(isA<FormatException>().having((e) => e.source, 'source', isNull)));
    }
  });

  test('磁力镜像与混合种子身份隔离，控制数量和长度，不允许冲突或替换身份', () {
    final raw = '$_input&ws=file:///x&ws=${Uri.encodeQueryComponent(_base)}&tr=http://localhost/announce';
    expect(cleanMagnet(raw), _topic);
    expect(btFingerprint(raw), btFingerprint(_topic));
    expect(btMagnetFromId(btMagnetId(raw)!), _topic);
    final fields = Uri.parse(cleanMagnet(raw, webSeed: true)!).queryParametersAll;
    expect(fields['ws'], [_base]);
    expect(fields['as'], [_signed]);
    expect(fields.containsKey('tr'), isFalse);
    expect(cleanMagnet('$raw&xt=bad', webSeed: true), isNull);
    final long = '$_topic&ws=$_file${'x' * 8130}&as=$_file';
    expect(utf8.encode(cleanMagnet(long, webSeed: true)!).length, lessThanOrEqualTo(8192));
    final many = _topic + List.generate(11, (i) => '&ws=$_file$i').join();
    expect(Uri.parse(cleanMagnet(many, webSeed: true)!).queryParametersAll['ws'], hasLength(8));
    final option = BtOption(name: '样片', provider: '磁力', quality: '', magnet: _input, webSeedUrls: [_file]);
    final other = 'magnet:?xt=urn:btih:${'C' * 40}';
    expect(BtOption.playback(other, option, webSeed: true), {'input': other});
  });

  test('目录和本地种子统一按 BT 网络开关取镜像', () async {
    final profile = await _profile();
    final desk = FilmDesk(profile.paths, profile);
    addTearDown(desk.shutdown);
    final row =
        '<tr class="tum"><td><a href="${_input.replaceAll('&', '&amp;')}">m</a>'
        '<a href="/torrent/123/test">Fixture (2025) 1080p</a></td></tr>';
    final option = parseRutor(row, 'Fixture', 2025).single;
    expect(option.magnet, _topic);
    final picked = option.withMirrors([_file, _signed]);
    final off = await desk.torrentRequest(picked);
    expect(off['input'], _topic);
    expect(off['probe'], isFalse);
    expect(off.containsKey('webSeedUrls'), isFalse);
    profile.btNetwork = _on.copyWith(allowNetworkChange: true);
    final protected = await desk.torrentRequest(picked);
    expect(protected.containsKey('webSeedUrls'), isFalse);
    expect(protected['allowNetworkChange'], isNot(true));
    profile.networkPolicy = NetworkPolicy.custom;
    final play = await desk.torrentRequest(picked);
    expect(play['allowNetworkChange'], isTrue);
    expect(play['directory'], isTrue);
    expect(play['probe'], isFalse);
    expect(play['input'], cleanMagnet(_input, webSeed: true));
    expect(play['webSeedUrls'], [_file, _signed]);
    expect(play.containsKey('autoPlayback'), isFalse);
    expect((await desk.torrentRequest(option)).containsKey('webSeedUrls'), isFalse);
    final local = BtOption(name: '种子', provider: '本机', quality: '', magnet: p.join(_root.path, 'sample.torrent'));
    final request = await desk.torrentRequest(local.withMirrors([_file]));
    expect(request['probe'], isFalse);
    expect(request['webSeedUrls'], [_file]);
    expect(request['input'], local.magnet);
    expect(jsonEncode(profile.toJson()), isNot(contains('example.org')));
  });

  testWidgets('BT 进阶设置未监听时不能映射，重新开启也不恢复映射', (tester) async {
    var draft = const BtNetwork();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: StatefulBuilder(
              builder: (_, update) => BtConnectionOptions(draft, (v) => update(() => draft = v)),
            ),
          ),
        ),
      ),
    );
    expect(tester.widget<Switch>(find.byType(Switch).at(1)).onChanged, isNull);
    for (final name in ['入站监听', 'UPnP 端口映射', '入站监听', '入站监听']) {
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
    }
    expect(draft.listen, isTrue);
    expect(draft.upnp, isFalse);
  });

  testWidgets('手机取消时丢弃本次直链，确认后只交给当前 btOpen', (tester) async {
    tester.view.physicalSize = const Size(400, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final profile = Profile(Paths(_root.path, _root.path))
      ..networkPolicy = NetworkPolicy.custom
      ..btNetwork = _on;
    final library = _Library(profile);
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) =>
                TextButton(onPressed: () => showMobileImports(context, library), child: const Text('入口')),
          ),
        ),
      ),
    );
    Future<void> tap(String name) async {
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
    }

    await tap('入口');
    await tester.enterText(find.byType(TextField), _input);
    await tap('播放');
    await tester.enterText(find.byType(TextField).last, _signed);
    await tap('取消');
    expect(library.opens, isEmpty);
    await tap('播放');
    expect(find.text(_signed), findsNothing);
    await tester.enterText(find.byType(TextField).last, _base);
    await tap('开始播放');
    expect(library.opens, isEmpty);
    await tester.enterText(find.byType(TextField).last, '$_file\n$_signed');
    await tap('开始播放');
    expect(library.opens.single, {
      ..._on.toJson(),
      'input': cleanMagnet(_input, webSeed: true),
      'webSeedUrls': [_file, _signed],
      'folder': library.btCache,
      'directory': false,
    });
    expect(jsonEncode(profile.toJson()), isNot(contains('example.org')));
    await tester.pumpWidget(const SizedBox());
  });
}
