import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/imports.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/mobile/sources.dart';
import 'package:togata/profile.dart';
import 'package:togata/worker.dart';

import 'support/mobile_bt.dart';

class _Playback extends ChangeNotifier implements MobileLibrary {
  _Playback(this.owner);
  final MobileLibrary owner;
  final requests = <Message>[];

  @override
  MethodChannel get channel => owner.channel;
  @override
  Paths get paths => owner.paths;
  @override
  Profile get profile => owner.profile;
  @override
  String get btCache => owner.btCache;
  @override
  Catalog get catalog => owner.catalog;
  @override
  String? internalUrl(Film film, MovieSource source) => owner.internalUrl(film, source);
  @override
  MediaTransport createBtTransfer() => MockMobileBt((op, body) {
    if (op == 'btOpen') {
      requests.add(body);
      throw const WorkerProblem('模拟停止。', 'cancelled');
    }
    return {};
  });
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 100; i++) {
    await tester.pump(const Duration(milliseconds: 100));
    if (ready()) return;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
  }
  fail('模拟文件操作没有完成。');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('app.togata/mobile');
  late Directory work;
  late MobileLibrary library;
  late String content;
  late String profile;
  final video = '${'a' * 32}.mkv';
  final seed = '${'b' * 32}.torrent';
  final magnet = 'magnet:?xt=urn:btmh:1220${'b' * 64}&xt=urn:btih:${'a' * 40}&dn=fixture';
  const api = 'https://film.example.org/vod';
  const listing = 'https://film.example.org/sample.m3u8';
  final custom = const SourceRule(name: '模拟站点', url: api);

  File imported(String key) => File(p.join(profile, 'imports', key));

  setUp(() async {
    final root = await Directory(p.absolute('_work', 'ultra-imports')).create(recursive: true);
    work = await root.createTemp('dart-');
    content = p.join(work.path, 'content');
    profile = p.join(work.path, 'profile');
    await Directory(p.join(content, 'stations')).create(recursive: true);
    await Directory(p.join(profile, 'imports')).create(recursive: true);
    for (final name in [
      'films',
      'classics',
      'commons',
      'modern',
      'discover',
      'sources',
      'stations/recent-archive',
      'stations/recent-world',
      'stations/recent-docs',
      'stations/nasa',
      'stations/documentaries',
      'stations/world',
      'stations/quality',
    ]) {
      await File(p.join(content, '$name.json')).writeAsString('[]');
    }
    library = await MobileLibrary.open(content, profile);
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await library.shutdown();
    await work.delete(recursive: true);
  });

  test('M3U、JSON 和 TXT 过滤本机路径、私网、协议降级和分片清单', () {
    final m3u = mobilePlaylist('#EXTM3U\n#EXTINF:-1,合成样片\n$listing\n../test.mp4\nhttp://127.0.0.1/a.mp4');
    expect(m3u.single.title, '合成样片');
    expect(m3u.single.sources.single.hls, isTrue);
    expect(library.internalUrl(m3u.single, m3u.single.sources.single), listing);
    expect(library.playableUrl(m3u.single, m3u.single.sources.single), isNull);
    final rows = mobilePlaylist(
      jsonEncode([
        {'title': '重复', 'url': listing},
        {'title': '合成样片', 'url': listing},
        {'url': 'https://10.0.0.1/demo.mp4'},
        {'url': 'http://film.example.org/movie.mp4'},
        {'url': 'https://film.example.org/sample.js'},
        {'url': 'file:///test.mp4'},
        {'url': imported(video).path},
        {'url': 'imports/$video'},
        {'url': magnet},
      ]),
    );
    expect(rows.single.title, '合成样片');
    expect(mobilePlaylist('$listing\nhttps://film.example.org/b.mp4'), hasLength(2));
    expect(() => mobilePlaylist('#EXT-X-TARGETDURATION:6\n$listing'), throwsFormatException);
    expect(() => mobilePlaylist('x' * 4000001), throwsFormatException);
  });

  test('导入去重、检索、持久化、删除和同步刷新仅涉及本机资料', () async {
    final film = mobilePlaylist('#EXTINF:0,筛选测试\n$listing').single;
    expect(await library.addMobileImports([film, film]), 1);
    expect(await library.addMobileImports([film]), 0);
    expect(library.browse().single.id, film.id);
    expect(library.browse(scope: '个人片库', query: '筛选').single.id, film.id);
    expect(library.browse(query: '测试').single.id, film.id);
    expect(library.browse(scope: '随附片库'), isEmpty);
    expect(library.browse(genre: '科幻'), isEmpty);
    expect(library.browse(scope: '个人片库', tier: 1080), isEmpty);
    expect(library.importRevision, 1);
    await library.shutdown();
    library = await MobileLibrary.open(content, profile);
    final before = jsonEncode(library.profile.toJson());
    var changed = 0;
    library.addListener(() => changed++);
    library.refreshAfterSync();
    expect(changed, 1);
    expect(library.importRevision, 1);
    expect(jsonEncode(library.profile.toJson()), before);
    final restored = library.browse().single;
    expect(restored.sources.single.url, listing);
    await library.removeMobileImport(restored);
    expect(library.profile.imports, isEmpty);
  });

  test('删除个人影片时保留共享副本，缺失副本也可移除记录', () async {
    final file = await imported(video).writeAsBytes([1, 2, 3]);
    Film film(String id) => Film(
      id: id,
      title: id,
      personal: true,
      origin: 'Personal',
      sources: [MovieSource(url: 'imports/$video')],
    );
    final first = film('first'), second = film('second');
    expect(await library.addMobileImports([first, second]), 2);
    await library.removeMobileImport(first);
    expect(library.profile.imports.single.id, second.id);
    expect(await file.readAsBytes(), [1, 2, 3]);
    await file.delete();
    await library.removeMobileImport(second);
    expect(library.profile.imports, isEmpty);
    expect(library.importRevision, 3);
  });

  test('私有文件仅接受受控相对名称并在打开前重新验证', () async {
    final file = await imported(video).writeAsBytes([1, 2, 3]);
    final torrent = await imported(seed).writeAsString('d4:infodee');
    final movie = Film(
      id: 'personal:local',
      title: '本地样片',
      personal: true,
      origin: 'Personal',
      sources: [MovieSource(url: 'imports/$video')],
    );
    final route = movie.sources.single;
    final bt = MovieSource(provider: 'BT', url: 'imports/$seed');
    expect(library.internalUrl(movie, route), file.resolveSymbolicLinksSync());
    expect(library.internalUrl(movie, bt), torrent.resolveSymbolicLinksSync());
    expect(library.playableUrl(movie, route), isNull);
    expect(library.internalUrl(movie, route.copyWith(hls: true)), isNull);
    expect(library.internalUrl(movie.copyWith(personal: false), route), isNull);
    expect(library.internalUrl(movie, bt.copyWith(hls: true)), isNull);
    expect(library.internalUrl(movie, route.copyWith(provider: 'BT')), isNull);
    expect(library.internalUrl(movie, bt.copyWith(provider: '')), isNull);
    for (final bad in [
      file.path,
      torrent.path,
      '../imports/$video',
      'imports/../imports/$video',
      'imports\\$video',
      'imports/$video/../$video',
      'imports/$video.exe',
      'file://$video',
      'imports/clip.mp4',
    ]) {
      expect(library.internalUrl(movie, route.copyWith(url: bad)), isNull);
      expect(library.internalUrl(movie, bt.copyWith(url: bad)), isNull);
    }
    await library.addMobileImports([movie]);
    await library.toggle(movie);
    await library.remember(movie, 23200, 60000);
    expect(await File(library.paths.library).readAsString(), isNot(contains(work.path)));
    await library.shutdown();
    library = await MobileLibrary.open(content, profile);
    final restored = library.browse().single;
    expect(library.internalUrl(restored, restored.sources.single), file.resolveSymbolicLinksSync());
    expect(library.profile.watchlist.single.sources.single.url, 'imports/$video');
    expect(library.profile.history.single.film.sources.single.url, 'imports/$video');
    expect(library.profile.last(restored)?.resume, 23.2);
    await library.removeMobileImport(restored);
    expect(file.existsSync(), isFalse);
    expect(torrent.existsSync(), isTrue);
    expect(library.internalUrl(movie, route), isNull);
    await torrent.writeAsBytes([]);
    expect(library.internalUrl(movie, bt), isNull);
    final handle = await torrent.open(mode: FileMode.write);
    await handle.truncate((8 << 20) + 1);
    await handle.close();
    expect(library.internalUrl(movie, bt), isNull);
  });

  test('磁力保留 V2 和混合双标识，拒绝错误的第二标识', () {
    final film = Film(id: 'bt', title: '示例', personal: true);
    MovieSource route(String link) => MovieSource(provider: 'BT', url: link);
    expect(library.internalUrl(film, route(magnet)), magnet);
    final pure = magnet.split('&').first;
    expect(library.internalUrl(film, route(pure)), pure);
    expect(library.internalUrl(film, route('$magnet&xt=urn:btmh:bad')), isNull);
    expect(library.internalUrl(film, route('magnet:?dn=sample')), isNull);
    expect(library.internalUrl(film.copyWith(personal: false), route(magnet)), cleanMagnet(magnet));
  });

  test('片源配置只解析公开接口，保留勾选与存档选项，新站点可供查询', () async {
    final rules = mobileSourceRules(
      jsonEncode({
        'sites': [
          {'name': custom.name, 'api': api, 'type': 1},
          {'name': '相同地址', 'url': api},
          {'name': '不支持', 'url': '$api.js'},
          {'name': '脚本', 'url': '$api/plugin', 'type': 3},
          {'name': '错误字段', 'url': '$api/wrong', 'kind': 8},
          {'name': '受限', 'url': 'https://localhost/api'},
          {'name': '含凭据', 'url': '$api?api_key=fixture'},
          {'name': '目录', 'url': '$api/dir', 'directoryOnly': true},
        ],
      }),
    );
    expect(rules.single.id, custom.id);
    await library.saveMobileSources({custom.id, archiveProviderId}, rules);
    await library.shutdown();
    library = await MobileLibrary.open(content, profile);
    expect(library.enabled, {custom.id, archiveProviderId});
    expect(
      library.catalog.enabledRules(library.enabled, custom: library.profile.custom).single.name,
      custom.name,
    );
    await library.saveMobileSources({}, []);
    expect(library.enabled, isEmpty);
    expect(library.profile.custom, isEmpty);
  });

  test('资料写入失败时还原个人片库和自定义片源', () async {
    await Directory(library.paths.library).create();
    await expectLater(library.addMobileImports(mobilePlaylist(listing)), throwsA(isA<FileSystemException>()));
    expect(library.profile.imports, isEmpty);
    expect(library.importRevision, 0);
    await expectLater(library.saveMobileSources({custom.id}, [custom]), throwsA(isA<FileSystemException>()));
    expect(library.profile.selectedSites, isNull);
    expect(library.profile.custom, isEmpty);
  });

  test('文本选择只提交操作类型，取消为空，拒绝二进制和过大输入', () async {
    String? data;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickImport');
      expect(call.arguments, {'kind': 'sources'});
      return data == null ? null : {'data': data};
    });
    expect(await pickMobileText(library, sources: true), isNull);
    data = '\ufeff[]';
    expect(await pickMobileText(library, sources: true), '[]');
    for (final bad in ['x\x00y', '汉' * 1400000]) {
      data = bad;
      await expectLater(pickMobileText(library, sources: true), throwsFormatException);
    }
  });

  testWidgets('取消磁力播放不打开传输，明确确认后以原始双标识进入 playMobile', (tester) async {
    final stub = _Playback(library);
    messenger.setMockMethodCallHandler(channel, (call) async => null);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) =>
                TextButton(onPressed: () => showMobileImports(context, stub), child: const Text('入口')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('入口'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), magnet);
    await tester.tap(find.text('播放'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(stub.requests, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(stub.requests, isEmpty);
    await tester.tap(find.text('播放'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('开始播放'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(MobilePlayerPage), findsOneWidget);
    expect(stub.requests.single['input'], magnet);
    expect(stub.requests.single['directory'], isFalse);
    expect(library.profile.imports, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('本机选择器只提供副本，种子取消后清理，片单确认后才写入', (tester) async {
    final copy = imported(video)..writeAsBytesSync([1, 2, 3]);
    final temp = imported(seed)..writeAsStringSync('d4:infodee');
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickImport');
      return switch (call.arguments['kind']) {
        'video' => {'name': '我的样片.mkv', 'key': video},
        'torrent' => {'name': '示例.torrent', 'key': seed},
        'playlist' => {'name': '示例.m3u', 'data': '#EXTM3U\n#EXTINF:0,网络样片\n$listing'},
        _ => throw StateError('意外的文件选择请求。'),
      };
    });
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
    await tester.tap(find.text('入口'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加本机视频'));
    await _until(tester, () => library.importRevision == 1);
    await tester.pumpAndSettle();
    expect(library.profile.imports.single.title, '我的样片');
    expect(copy.existsSync(), isTrue);
    await tester.tap(find.text('打开种子文件'));
    await _until(tester, () => find.text('确认 BT 播放').evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('取消'));
    await _until(
      tester,
      () =>
          !temp.existsSync() && tester.widget<ListTile>(find.widgetWithText(ListTile, '导入片单')).onTap != null,
    );
    await tester.pumpAndSettle();
    expect(copy.existsSync(), isTrue);
    await tester.ensureVisible(find.text('导入片单'));
    await tester.tap(find.text('导入片单'));
    await _until(tester, () => find.text('导入 1 部影片？').evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    expect(library.profile.imports, hasLength(1));
    await tester.tap(find.text('导入'));
    await _until(tester, () => library.importRevision == 2);
    await tester.pumpAndSettle();
    expect(library.profile.imports.map((movie) => movie.title), ['网络样片', '我的样片']);
  });

  testWidgets('配置预览仅展示域名且默认不选，保存仅写入勾选行', (tester) async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickImport');
      expect(call.arguments, {'kind': 'sources'});
      return {
        'data': jsonEncode([
          custom,
          {'name': '不添加', 'url': 'https://second.example.org/vod'},
        ]),
      };
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) =>
                TextButton(onPressed: () => chooseMobileSources(context, library), child: const Text('入口')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('入口'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('导入配置'));
    await _until(tester, () => find.text(custom.name).evaluate().isNotEmpty);
    expect(find.textContaining(api), findsNothing);
    expect(find.textContaining('film.example.org'), findsOneWidget);
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile).first).value, isFalse);
    expect(library.profile.custom, isEmpty);
    await tester.tap(find.text(custom.name));
    await tester.pump();
    await tester.tap(find.text('保存'));
    await _until(tester, () => find.text('保存').evaluate().isEmpty);
    expect(library.profile.custom.single.name, custom.name);
    expect(library.enabled, {custom.id});
  });

  testWidgets('片源新增、改址、删除都在本地暂存，取消整组操作不改资料', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) =>
                TextButton(onPressed: () => chooseMobileSources(context, library), child: const Text('入口')),
          ),
        ),
      ),
    );
    Future<void> tap(Finder button) async {
      await tester.tap(button);
      await tester.pumpAndSettle();
    }

    await tap(find.text('入口'));
    await tap(find.text('新增片源'));
    await tester.enterText(find.byType(TextField).first, custom.name);
    await tester.enterText(find.byType(TextField).last, api);
    await tap(find.text('添加并选择'));
    expect(library.profile.custom, isEmpty);
    expect(find.text(custom.name), findsOneWidget);
    await tap(find.byTooltip('管理${custom.name}'));
    await tap(find.text('编辑'));
    await tester.enterText(find.byType(TextField).last, 'https://updated.example.org/vod');
    await tap(find.text('完成'));
    expect(find.textContaining('updated.example.org'), findsOneWidget);
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile).first).value, isTrue);
    await tap(find.byTooltip('管理${custom.name}'));
    await tap(find.text('删除'));
    expect(find.text(custom.name), findsNothing);
    await tap(find.text('取消'));
    expect(library.profile.custom, isEmpty);
    expect(library.profile.selectedSites, isNull);
  });
}
