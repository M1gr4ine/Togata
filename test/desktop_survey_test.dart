import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/settings.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/worker.dart';

const _site = SourceRule(name: '自建', url: 'https://vod.example.org/api');

class _Profile extends Profile {
  _Profile() : super(Paths('.', '.', offlineCovers: true)) {
    networkPolicy = NetworkPolicy.custom;
    warmup = true;
    custom.add(_site);
    selectedSites = {_site.id};
  }

  @override
  Future<void> save() async {}
}

class _Desktop extends Fake implements Desktop {}

class _Desk extends FilmDesk {
  _Desk(WebTransport transport)
    : net = CatalogWeb({}, '', transport: transport),
      super(Paths('.', '.', offlineCovers: true), _Profile());

  @override
  final CatalogWeb net;
  final checks = <Completer<Message>>[];
  final started = List.generate(3, (_) => Completer<void>());
  final cancelled = <int>[];

  @override
  WorkerCall request(String op, MovieSource source, int tier) {
    if (op != 'check') throw StateError(op);
    final id = checks.length;
    final check = Completer<Message>();
    checks.add(check);
    started[id].complete();
    return WorkerCall(id, check.future, () async {
      cancelled.add(id);
      check.completeError(const WorkerProblem('请求已取消。', 'cancelled'));
    });
  }

  Future<void> open() async {
    catalog = await Catalog.open(
      p.absolute('content'),
      fetch: net.fetch,
      probe: probe,
      rememberOnline: false,
    );
  }
}

void main() {
  testWidgets('自动抽样等待分类时关闭预读，迟到的跳转不能继续请求', (tester) async {
    final pending = Completer<WebResponse>();
    final visits = <Uri>[];
    final desk = _Desk((uri, _, _) async {
      visits.add(uri);
      return pending.future;
    });
    addTearDown(desk.shutdown);
    await tester.runAsync(desk.open);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false).copyWith(platform: TargetPlatform.windows),
        home: Scaffold(body: Settings(desk, _Desktop(), quit: () async {})),
      ),
    );
    int? count;
    unawaited(desk.surveyCustomSites().length.then((n) => count = n));
    await tester.pump();
    expect(visits, hasLength(1));
    await tester.tap(find.text('提前准备片头'));
    await tester.pumpAndSettle();
    expect(desk.profile.effectiveWarmup, isFalse);
    pending.complete((status: 302, headers: {'location': '/next'}, bytes: utf8.encode('')));
    await tester.pump();
    expect(count, 0);
    expect(visits, hasLength(1));
    expect(desk.checks, isEmpty);
  });

  test('保存基础防护中止自动核验，不影响同一影片的手动核验', () async {
    final body = utf8.encode(
      jsonEncode({
        'class': [
          {'type_id': 1, 'type_name': '剧情片'},
        ],
        'list': [
          for (final id in [1, 2])
            {
              'vod_id': id,
              'vod_name': '测试电影$id',
              'vod_year': 2022,
              'vod_duration': '93分钟',
              'vod_play_url': 'https://video.example.org/$id.m3u8',
            },
        ],
      }),
    );
    final visits = <Uri>[];
    final desk = _Desk((uri, _, _) async {
      visits.add(uri);
      return (status: 200, headers: const <String, String>{}, bytes: body);
    });
    addTearDown(desk.shutdown);
    await desk.open();
    final automatic = desk.surveyCustomSites().toList();
    await desk.started[0].future;
    final manual = desk.index.survey(desk.catalog, desk.enabled, desk.profile.custom).last;
    await desk.started[1].future;
    await desk.saveNetworkRules({}, policy: NetworkPolicy.basic);
    expect(desk.profile.effectiveWarmup, isFalse);
    expect(desk.cancelled, [0]);
    expect(await automatic, hasLength(1));
    expect(await desk.surveyCustomSites().toList(), isEmpty);
    for (final id in [1, 2]) {
      await desk.started[id].future;
      desk.checks[id].complete({'seconds': 5580, 'width': 3840, 'height': 2160, 'measured': true});
    }
    expect((await manual).matched, 2);
    expect(desk.checks, hasLength(3));
    expect(visits, hasLength(4));
  });
}
