import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/translation.dart';
import 'package:togata/player/caption_project.dart';
import 'package:togata/player/translation.dart';

class _Store extends MobileTranslationStore {
  _Store(super.paths, ApiProfile api) {
    profiles = [api];
    currentId = api.id;
  }

  @override
  Future<void> load() async {}
}

void main() {
  late HttpServer server;
  late Directory root;
  late ApiProfile api;
  late List<JsonMap> requests;
  late JsonMap Function(JsonMap) respond;
  final film = Film(
    title: '夜车',
    originalTitle: 'Night Train',
    year: 2001,
    director: 'Test Director',
    imdb: 'tt1234567',
    description: '车站里的一次误会',
    website: 'https://example.invalid/private',
    sources: [MovieSource(url: 'https://example.invalid/private?token=secret')],
  );

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    root = await Directory.systemTemp.createTemp('togata-translation-');
    api = ApiProfile(
      endpoint: 'http://127.0.0.1:${server.port}',
      name: '本机模拟',
      model: 'sample',
      key: 'fixture-only-1234',
      enabled: true,
    );
    requests = [];
    respond = (data) {
      if (data.containsKey('dialogue')) return {'guide': '笔记${requests.length}'};
      return {
        'translations': [
          for (final row in (data['lines'] as List).reversed)
            {'id': row['id'], 'text': '${row['draft'] == null ? '初译' : '定稿'}${row['text']}'},
        ],
      };
    };
    server.listen((request) async {
      final payload = jsonDecode(await utf8.decoder.bind(request).join());
      final data = jsonDecode(payload['messages'].last['content']) as JsonMap;
      requests.add(data);
      request.response.write(
        jsonEncode({
          'choices': [
            {
              'message': {'content': jsonEncode(respond(data))},
            },
          ],
        }),
      );
      await request.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await root.delete(recursive: true);
  });

  FullCaptionJob job(List<TimedCaption> cues, {int at = 0, void Function()? changed}) => FullCaptionJob(
    paths: Paths(root.path, root.path),
    film: film,
    api: api,
    cues: cues,
    positionMs: () => at,
    onChanged: changed ?? () {},
    service: CaptionService.new,
  );

  for (final mode in [TranslationMode.quick, TranslationMode.smart]) {
    test('手机内封字幕${mode.label}只重试一次，坏批显示原文，前后译文均可用', () async {
      final library = await MobileLibrary.open(p.absolute('content'), root.path);
      addTearDown(library.shutdown);
      final captions = MobileCaptions(library, film, store: _Store(library.paths, api));
      addTearDown(captions.dispose);
      captions.setMode(mode);
      await captions.selectEmbedded(translate: true);
      const first = (start: 1000, end: 2000, text: 'First.');
      const bad = (start: 2000, end: 3000, text: 'Bad.');
      const last = (start: 3000, end: 4000, text: 'Last.');
      final regular = respond;
      respond = (data) {
        if (requests.length == 1 && mode == TranslationMode.smart) {
          return {
            ...regular(data),
            'terms': {'Jo': '错误称呼', 'Lee': 42},
          };
        }
        if (requests.length == 1 || (data['lines'] as List).first['text'] == bad.text) {
          return {'translations': []};
        }
        return regular(data);
      };
      void show(MobileCue cue) {
        captions.update(cue.start);
        captions.updateEmbedded(cue.text, cue.start, cue.end);
      }

      captions.prefetchEmbedded([first]);
      await captions.waitForLead();
      show(first);
      expect(captions.text, '初译First.');
      expect(requests[1], requests.first);

      captions.prefetchEmbedded([bad]);
      await captions.waitForLead();
      show(bad);
      expect(captions.text, bad.text);
      expect(captions.original, isEmpty);
      expect(captions.status, contains('原文'));
      expect(captions.translating, isTrue);
      captions.update(bad.start, paused: true);
      captions.prefetchEmbedded([bad, last]);
      await captions.waitForLead();
      show(last);
      expect(captions.text, '初译Last.');
      expect(captions.original, last.text);
      expect(captions.status, contains('已预译 2 条'));
      captions.update(first.start, seeking: true);
      show(first);
      expect(captions.text, '初译First.');
      expect(requests.map((data) => (data['lines'] as List).single['text']), [
        first.text,
        first.text,
        bad.text,
        bad.text,
        last.text,
      ]);
    });
  }

  test('快速仍只发待译内容，智能按时间补上下文、剧集和称呼，不带播放地址或私人文件名', () async {
    final client = CaptionService(api);
    addTearDown(client.close);
    const one = (start: 100000, end: 101000, text: 'You told her?');
    const two = (start: 101000, end: 102000, text: 'I did.');
    const three = (start: 103000, end: 104000, text: 'When?');
    await client.translate([two.text]);
    expect(requests.single.keys, ['lines']);
    final result = await smartTranslate(
      client,
      film: film,
      episode: (imdb: 'tt7654321', season: 2, episode: 3),
      targets: [two],
      translated: {one: '你跟她说了？', (start: 1, end: 1000, text: '遥远对白'): '旧译'},
      nearby: [one, two, three],
      terms: {},
    );
    expect(result, ['初译I did.']);
    final sent = requests.last;
    expect(sent['film'], containsPair('imdb', 'tt7654321'));
    expect(sent['film'], containsPair('season', 2));
    expect(sent['film'], containsPair('episode', 3));
    expect(sent['before'], [
      {'text': one.text, 'translation': '你跟她说了？'},
    ]);
    expect(sent['after'], [three.text]);
    expect(sent['lines'], [
      {'id': 0, 'text': two.text},
    ]);
    await smartTranslate(
      client,
      film: Film(personal: true, title: 'private-filename', imdb: 'bad-id'),
      targets: [one],
      translated: {},
      nearby: [one],
      terms: {},
    );
    expect(requests.last['film'], isEmpty);
    expect(jsonEncode(requests), isNot(contains('private')));
    expect(jsonEncode(requests), isNot(contains(api.key)));
  });

  test('智能跳转后优先眼前对白，跨屏长句一起翻译，换人和停顿处分开', () async {
    const old = (start: 0, end: 900, text: 'Earlier.');
    const cues = [
      (start: 60000, end: 61200, text: 'Listen.'),
      (start: 61300, end: 62500, text: 'Guess what?'),
      (start: 62600, end: 65000, text: 'I met the man'),
      (start: 65100, end: 66500, text: 'you told me about'),
      (start: 66700, end: 68000, text: '- No way'),
      (start: 70000, end: 72000, text: 'Really?'),
      (start: 85000, end: 87000, text: 'Later.'),
    ];
    final next = smartCaptionBatch(cues, 60000, {old: '以前。'});
    expect(next, cues.take(2));
    expect(smartCaptionBatch(cues.skip(4), 66700, {}), cues.skip(4).take(2));
    final translated = {cues[0]: '听着。', cues[1]: '猜怎么着？'};
    final batch = smartCaptionBatch(cues, 60000, translated);
    expect(batch, cues.skip(2));
    final client = CaptionService(api);
    addTearDown(client.close);
    final result = await smartTranslate(
      client,
      film: film,
      targets: batch,
      translated: translated,
      nearby: cues,
      terms: {},
    );
    expect(requests.single['joins'], [1]);
    expect(requests.single['durationMs'], [2400, 1400, 1300, 2000, 2000]);
    expect(result, ['初译I met the man', '初译you told me about', '初译- No way', '初译Really?', '初译Later.']);
  });

  test('智能翻译跨场景保留模型确定的称呼，不重发远处对白', () async {
    final client = CaptionService(api);
    addTearDown(client.close);
    final terms = <String, String>{};
    const one = (start: 100, end: 510, text: 'Hi, Jo.');
    const two = (start: 502000, end: 503000, text: 'Jo!');
    respond = (data) => {
      'translations': [
        {'id': 0, 'text': '小乔'},
      ],
      'terms': {'Jo': '小乔'},
    };
    for (final cue in [one, two]) {
      await smartTranslate(
        client,
        film: film,
        targets: [cue],
        translated: {},
        nearby: [one, two],
        terms: terms,
      );
    }
    expect(requests.first['terms'], isEmpty);
    expect(requests.last['terms'], {'Jo': '小乔'});
    expect(requests.last['before'], isEmpty);
  });

  test('精译先读完全部对白，按播放位置优先校对，逆序回包按原时间轴生成 SRT，重开命中缓存', () async {
    final cues = [for (var i = 0; i < 51; i++) (start: i * 1000 + 4, end: i * 1000 + 942, text: 'Line $i')];
    late final FullCaptionJob full;
    String? duringReview;
    full = job(
      cues,
      at: 25000,
      changed: () {
        if (full.status.startsWith('正在校对') && full.translated.isEmpty) {
          duringReview = full.displayText(cues[24]);
          expect(full.output, isNull);
        }
      },
    );
    await full.run();
    expect(duringReview, '初译Line 24');
    expect(full.displayText(cues[24]), '定稿Line 24');
    expect(requests.first['dialogue'], [
      for (final (i, cue) in cues.indexed) [i, cue.text],
    ]);
    for (final request in requests) {
      expect(request['film'], containsPair('imdb', film.imdb));
      expect(request['film'], containsPair('originalTitle', film.originalTitle));
      expect(request['film'], containsPair('year', film.year));
      expect(jsonEncode(request), isNot(contains('example.invalid')));
    }
    expect((requests[1]['lines'] as List).first['text'], 'Line 24');
    expect((requests[2]['lines'] as List).first['draft'], '初译Line 24');
    expect(requests.skip(1).every((request) => request['guide'] == '笔记1'), isTrue);
    expect((requests[3]['before'] as List).last['translation'], '定稿Line 47');
    final file = await full.output!.readAsString();
    expect(file, startsWith('1\r\n00:00:00,004 --> 00:00:00,942\r\n'));
    expect(parseCaptions(file), [
      for (final cue in cues) (start: cue.start, end: cue.end, text: '定稿${cue.text}'),
    ]);
    requests.clear();
    final replay = job(cues);
    await replay.run();
    expect(requests, isEmpty);
    expect(replay.translated, full.translated);
    expect(await replay.output!.readAsString(), file);
    await job([cues.first]).run();
    expect(requests.first['dialogue'], [
      [0, 'Line 0'],
    ]);
  });

  test('通读标出的跨句组合在取消后仍整体翻译，中文可调序，原时间轴不变', () async {
    final cues = [
      for (var i = 0; i < 23; i++) (start: i * 1000, end: i * 1000 + 900, text: 'Line $i.'),
      (start: 23000, end: 25500, text: 'I met the man...'),
      (start: 25600, end: 27000, text: 'you told me about.'),
      (start: 27100, end: 28000, text: '- Who?'),
    ];
    final regular = respond;
    respond = (data) {
      if (data.containsKey('dialogue'))
        return {
          'guide': '车站相遇',
          'joins': [24, 25],
        };
      final lines = data['lines'] as List;
      if (lines.first['draft'] != '初译I met the man...') return regular(data);
      return {
        'translations': [
          {'id': 2, 'text': '谁？'},
          {'id': 0, 'text': '你跟我提过的那个人，'},
          {'id': 1, 'text': '我见到他了。'},
        ],
      };
    };
    late final FullCaptionJob first;
    first = job(
      cues,
      changed: () {
        if (first.status.startsWith('正在翻译')) first.cancel();
      },
    );
    await first.run();
    expect(requests, hasLength(1));
    final resumed = job(cues, at: 26000);
    await resumed.run();
    for (final request in requests.skip(1).take(2)) {
      expect(request['joins'], [1]);
      expect(request['durationMs'], [2500, 1400, 900]);
      expect((request['lines'] as List).map((row) => row['text']), cues.skip(23).map((cue) => cue.text));
    }
    expect(resumed.displayText(cues[23]), '你跟我提过的那个人，');
    expect(resumed.displayText(cues[24]), '我见到他了。');
    final exported = parseCaptions(await resumed.output!.readAsString());
    expect(exported.skip(23), [
      (start: 23000, end: 25500, text: '你跟我提过的那个人，'),
      (start: 25600, end: 27000, text: '我见到他了。'),
      (start: 27100, end: 28000, text: '谁？'),
    ]);
  });

  test('跨批重叠时，先翻译仍在显示的长句', () async {
    final cues = [
      (start: 0, end: 30000, text: 'Long'),
      for (var i = 1; i <= 24; i++) (start: i * 1000, end: i * 1000 + 500, text: 'Line $i'),
    ];
    await job(cues, at: 23750).run();
    expect((requests[1]['lines'] as List).first['text'], 'Long');
  });

  test('长轨衔接通读笔记，取消后不再发送，恢复时只补未校对部分', () async {
    final cues = [
      for (var i = 0; i < 50; i++) (start: i * 1000, end: i * 1000 + 900, text: '$i ${'x' * 500}'),
    ];
    late final FullCaptionJob first;
    first = job(
      cues,
      changed: () {
        if (first.translated.isNotEmpty) first.cancel();
      },
    );
    await first.run();
    expect(first.output, isNull);
    expect(requests[1]['guide'], '笔记1');
    final pages = requests.take(2).expand((request) => request['dialogue'] as List);
    expect(pages.map((row) => row[1]), cues.map((c) => c.text));
    expect(requests[1]['previous'], (requests[0]['dialogue'] as List).last[1]);
    expect(requests.length, 4);
    expect(requests[2]['guide'], '笔记2');
    requests.clear();
    final resumed = job(cues);
    await resumed.run();
    expect(requests.first['guide'], '笔记2');
    expect((requests.first['lines'] as List).first['text'], cues[first.translated.length].text);
    expect(resumed.translated.length, cues.length);
  });

  test('字幕正文中的箭头保留，混有超限对白时明确失败，不把缺行字幕当整片', () async {
    const arrow = '00:00:00,000 --> 00:00:01,200\nA --> B\n\n';
    expect(parseCaptions(arrow).single.text, 'A --> B');
    String long(int size) => '${arrow}00:00:02,000 --> 00:00:05,000\n${'x' * size}\n';
    expect(() => parseCaptions(long(4097)), throwsFormatException);
    await expectLater(job(parseCaptions(long(641))).run(), throwsFormatException);
    expect(requests, isEmpty);
  });

  test('翻译服务拒绝缺行、空译文和回显密钥的响应', () async {
    final client = CaptionService(api);
    addTearDown(client.close);
    for (final bad in <List<String>>[
      [],
      [''],
      ['sensitive ${api.key}'],
    ]) {
      respond = (_) => {
        'translations': [
          for (final (id, text) in bad.indexed) {'id': id, 'text': text},
        ],
      };
      await expectLater(client.translate(['Original']), throwsFormatException);
    }
  });

  test('精译只重试出错的步骤，校对连续漏行时继续下一批，补齐前不导出', () async {
    final cues = [for (var i = 0; i < 25; i++) (start: i * 1000, end: i * 1000 + 900, text: 'Line $i')];
    final regular = respond;
    respond = (data) {
      if (requests.length == 1) return {'guide': ''};
      if (data['lines'] case List rows when rows.first['text'] == 'Line 0' && rows.first['draft'] != null) {
        return {'translations': []};
      }
      return regular(data);
    };
    final partial = job(cues);
    await partial.run();
    expect(requests, hasLength(7));
    expect(requests[0], requests[1]);
    expect(requests[3], requests[4]);
    expect(partial.displayText(cues.first), isNull);
    expect(partial.displayText(cues.last), '定稿Line 24');
    expect(partial.output, isNull);
    expect(partial.incomplete, isTrue);
    expect(partial.status, contains('24 条'));
    requests.clear();
    respond = regular;
    final resumed = job(cues);
    await resumed.run();
    expect(requests, hasLength(2));
    expect((requests.first['lines'] as List).map((row) => row['text']), cues.take(24).map((c) => c.text));
    expect(parseCaptions(await resumed.output!.readAsString()).map((c) => c.text), [
      for (final cue in cues) '定稿${cue.text}',
    ]);
  });

  test('通读泄露密钥立即停止，分句越界只重试一次', () async {
    final cues = parseCaptions('00:01.010 --> 00:02.900\nLook.\n');
    respond = (data) => {'guide': '内容${api.key}'};
    await expectLater(job(cues).run(), throwsFormatException);
    expect(requests, hasLength(1));
    respond = (data) => {
      'guide': '背景',
      'joins': [1],
    };
    await expectLater(job(cues).run(), throwsFormatException);
    expect(requests, hasLength(3));
  });

  test('手机精译唯一一批校对连续漏行，已显示的初译恢复原文，不导出半成品', () async {
    final library = await MobileLibrary.open(p.absolute('content'), root.path);
    addTearDown(library.shutdown);
    final captions = MobileCaptions(library, film, store: _Store(library.paths, api));
    addTearDown(captions.dispose);
    captions.setMode(TranslationMode.full);
    await captions.addExternal('sample.srt', '00:01.010 --> 00:02.900\nLook.\n');
    final finished = Completer<void>();
    captions.addListener(() {
      if (captions.translating && !captions.refining && !finished.isCompleted) finished.complete();
    });
    respond = (data) {
      if (data.containsKey('dialogue')) return {'guide': '背景'};
      if ((data['lines'] as List).first['draft'] != null) {
        captions.update(1500);
        expect(captions.text, '看');
        return {'translations': []};
      }
      return {
        'translations': [
          {'id': 0, 'text': '看。'},
        ],
      };
    };
    await captions.setTranslationEnabled(true);
    await finished.future;
    expect(requests, hasLength(4));
    expect(captions.status, contains('未完成'));
    expect(captions.text, 'Look.');
    expect(captions.original, isEmpty);
    expect(captions.output, isNull);
    expect(root.listSync(recursive: true).where((e) => e.path.endsWith('.srt')), isEmpty);
  });
}
