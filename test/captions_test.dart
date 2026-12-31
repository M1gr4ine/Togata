import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/player/bt_stats.dart';
import 'package:togata/player/caption_project.dart';
import 'package:togata/player/captions.dart';
import 'package:togata/player/engine.dart';
import 'package:togata/player/subtitles.dart';
import 'package:togata/player/translation.dart';
import 'package:togata/profile.dart';

MediaTrack track(int id, String lang, String title, {bool external = false}) => MediaTrack({
  'type': 'sub',
  'id': id,
  'lang': lang,
  'title': title,
  'codec': 'subrip',
  'external': external,
});

class _CaptionDesk extends Fake implements FilmDesk {
  _CaptionDesk(this.paths) : profile = Profile(paths);
  @override
  final Paths paths;
  @override
  final Profile profile;
}

class _CaptionWindow extends Fake implements Desktop {
  @override
  Uint8List protect(Uint8List bytes, {required bool decrypt}) => Uint8List.fromList(bytes);
}

class _CaptionEngine extends Fake implements Engine {
  final List<Map<String, dynamic>> lines = [], tracks = [];
  final commands = <List<String>>[];
  final changes = <(String, Object)>[];
  List<Object> get visibility => [
    for (final (key, value) in changes)
      if (key == 'sub-visibility') value,
  ];
  int? unavailableTrack;
  Completer<Object?>? pendingCues;
  @override
  Future<Object?> call(String action, [Object? data]) async => switch (action) {
    'cues' || 'contextCues' => pendingCues?.future ?? lines,
    'get' when data == 'track-list' => tracks,
    _ => throw StateError('Unexpected engine request: $action'),
  };
  @override
  Future<void> set(String key, Object value) async {
    if (key == 'sid' && value == unavailableTrack) throw StateError('字幕轨已失效');
    changes.add((key, value));
  }

  @override
  Future<void> command(List<String> arguments) async {
    commands.add(arguments);
    if (arguments.first == 'sub-add') {
      tracks.add({
        'type': 'sub',
        'id': tracks.length + 1,
        'title': arguments[3],
        'external': true,
        'external-filename': arguments[1],
      });
    }
  }
}

class _CaptionService extends Fake implements CaptionService {
  final requests = <List<String>>[];
  final analyses = <JsonMap>[];
  final contextual = <({JsonMap context, List<String> lines, List<String>? draft})>[];
  bool fail = false, closed = false;
  String? malformedLine;
  Completer<List<String>>? pending;
  Completer<List<String>>? pendingSmart;
  final startedAnalysis = Completer<void>();
  Completer<String>? pendingAnalysis;

  @override
  Future<CaptionAnalysis> analyzeCaptions(JsonMap context, List<String> dialogue) async {
    analyses.add({...context, 'dialogue': dialogue});
    startedAnalysis.complete();
    return (guide: await pendingAnalysis?.future ?? '人物表', joins: <int>{});
  }

  @override
  Future<List<String>> translateCaptions(
    JsonMap context,
    List<String> lines, {
    List<String>? draft,
    Map<String, String>? terms,
  }) async {
    contextual.add((context: context, lines: lines, draft: draft));
    if (terms != null && pendingSmart != null) return pendingSmart!.future;
    return [for (final text in lines) '译$text'];
  }

  @override
  Future<List<String>> translate(List<String> input, {Duration limit = const Duration(seconds: 8)}) async {
    requests.add(List.of(input));
    if (fail) throw const FormatException('模拟 API 失败');
    if (input.contains(malformedLine)) throw const CaptionReplyFormatException('模拟格式错误');
    if (pending != null) return pending!.future;
    return [for (final text in input) '译$text'];
  }

  @override
  void close() => closed = true;
}

void main() {
  test('任意拖动和预读窗口都返回全部重叠字幕，包含起点、排除终点', () {
    // Exhaust every pair of intervals on a small clock, including equal
    // starts, nested intervals, silence and backwards seeks.
    final intervals = [
      for (var start = 0; start < 5; start++)
        for (var end = start + 1; end <= 5; end++) (start: start, end: end, text: '$start-$end'),
    ];
    for (final a in intervals) {
      for (final b in intervals) {
        final track = CaptionTimeline([a, b]..sort((x, y) => x.start.compareTo(y.start)));
        for (var at = 6; at >= -1; at--) {
          final remaining = track.cues.where((cue) => cue.end > at);
          expect(track.remaining(at).firstOrNull, remaining.firstOrNull);
          expect(track.active(at), orderedEquals(remaining.where((cue) => cue.start <= at)));
          for (final ahead in [1, 3]) {
            expect(
              track.remaining(at, ahead: ahead),
              orderedEquals(remaining.where((cue) => cue.start <= at + ahead)),
              reason: '$a, $b at=$at ahead=$ahead',
            );
          }
        }
      }
    }
  });

  test('优先简中、其他中文、完整 CC；歌曲、强制、解说和无标识文件不自动发给服务商', () {
    final sub = track(1, 'zh-Hans', '字幕');
    expect(captionRank(sub), greaterThan(captionRank(track(2, 'zh-Hant', '字幕'))));
    expect(captionRank(track(2, 'zh-Hant', '字幕')), greaterThan(captionRank(track(3, 'en', 'SDH'))));
    expect(captionRank(track(1, '', '同名字幕 · SRT')), greaterThan(0));
    expect(captionRank(track(1, '', 'children accent')), 0);
    for (final entry in [
      ('', '同名字幕 · SRT'),
      ('und', 'unused'),
      ('en', 'Director commentary'),
      ('ja', 'songs'),
      ('en', 'signs'),
      ('en', '强制'),
      ('zh-Hans', '中英'),
      ('', 'Once in the West.srt'),
    ]) {
      expect(automaticText(entry.$1, entry.$2), isFalse, reason: entry.toString());
    }
    expect(automaticText('ja', 'Japanese'), isTrue);
    expect(automaticText('', 'English CC · VTT'), isTrue);
    expect(automaticText('en-US', 'subtitle'), isTrue);
    expect(english(track(1, 'und', '同名字幕 · SRT')), isTrue);
    expect(english(track(1, 'und', '')), isTrue);
    expect(english(track(1, 'und', 'Japanese')), isFalse);
    expect(english(track(1, '', '日本語 · CC')), isFalse);
    expect(english(track(1, 'und', 'Korean [SDH]')), isFalse);
  });

  test('切线重排轨号，按语言和标签找回手选轨，无标识的编号只对原线路有效', () {
    final previous = track(2, 'eng', 'Full');
    final selected = track(5, 'ENG', 'full');
    expect(
      matchingTrack(
        [track(2, 'ja', 'Full'), track(3, 'eng', 'full', external: true), selected],
        previous,
        sameRoute: false,
      ),
      same(selected),
    );
    final unnamed = track(3, '', '');
    expect(matchingTrack([unnamed], unnamed, sameRoute: false), isNull);
    expect(matchingTrack([unnamed], unnamed, sameRoute: true), same(unnamed));
  });

  test('预译跳过已译和过期字幕，只拿接下来 20 秒内的八条，长停顿后不提前发送', () {
    TimedCaption cue(int second) => (start: second * 1000, end: (second + 1) * 1000, text: '第 $second 句');
    final near = List.generate(24, cue);
    expect(captionBatch(near, 6000, {cue(6), cue(7)}), near.sublist(8, 16));
    expect(captionBatch([cue(9), cue(10), cue(18), cue(22)], 9000, {}), [cue(9), cue(10)]);
    expect(captionBatch([cue(55)], 10000, {}), isEmpty);
  });

  test('空白字幕不进入翻译批次，也不改变有效台词的顺序和内容', () {
    const first = (start: 0, end: 1000, text: ' Hello ');
    const blank = (start: 1000, end: 2000, text: ' \n\t ');
    const second = (start: 2000, end: 3000, text: 'World');
    expect(captionBatch([first, blank, second], 0, {}), [first, second]);
    expect(captionBatch([blank], 0, {}), isEmpty);
    expect(captionBatch([first, blank, second], 0, {first}), [second]);
  });

  test('双语重排保留说话人分行、句中标点和原文句点', () {
    const cue = (start: 0, end: 1000, text: 'Jay: Yes.\r\n- Are you\nsure?');
    expect(captionLines([cue], (_) => '杰：是的。我确定。\n- 真的？'), (
      text: '杰：是的。我确定\n- 真的？',
      original: 'Jay: Yes.\n- Are you sure?',
    ));
  });

  test('预译等待和回包共用同一行原文，关闭翻译保留字幕文件的排版', () {
    const cue = (start: 0, end: 1000, text: 'Meet me\r\n\r\nat 8:30.');
    expect(captionLines([cue], (c) => c.text, translating: false).text, cue.text);
    expect(captionLines([cue], (c) => c.text), (text: 'Meet me at 8:30.', original: ''));
    expect(captionLines([cue], (_) => '八点半（今晚）\n见。'), (text: '八点半（今晚）见', original: 'Meet me at 8:30.'));
  });

  test('重叠对白仅为实际显示的译文补上原文', () {
    const one = (start: 0, end: 1000, text: 'Hello');
    const two = (start: 0, end: 1000, text: 'OK');
    const three = (start: 0, end: 1000, text: 'Goodbye');
    expect(captionLines([one, two, three], (cue) => cue == one ? '你好' : cue.text), (
      text: '你好\nOK\nGoodbye',
      original: 'Hello',
    ));
  });

  group('仅 API 字幕预译', () {
    late Directory sandbox;
    late Paths paths;
    late _CaptionDesk desk;
    late _CaptionEngine engine;
    late _CaptionService service;
    late List<String> providers;
    late List<String> notices;
    late CaptionSession session;
    late Completer<void> saved;
    final movie = Film(id: 'test', title: '样片', imdb: 'tt0123456');
    final subData = {
      'type': 'sub',
      'id': 1,
      'lang': 'en',
      'title': 'English',
      'codec': 'subrip',
      'external': true,
      'selected': true,
    };
    late MediaTrack sub;
    late PlaybackSnapshot playing;
    late ApiProfile api;

    setUp(() async {
      sandbox = await Directory.systemTemp.createTemp('togata-api-captions-');
      paths = Paths(sandbox.path, sandbox.path);
      desk = _CaptionDesk(paths);
      engine = _CaptionEngine()
        ..tracks.add(subData)
        ..lines.addAll([
          {'start': 0.0, 'end': 1.0, 'text': ' Hello '},
          {'start': 1.0, 'end': 2.0, 'text': '  '},
          {'start': 2.0, 'end': 3.0, 'text': 'World'},
        ]);
      service = _CaptionService();
      providers = [];
      notices = [];
      saved = Completer<void>();
      session = CaptionSession(
        desk,
        _CaptionWindow(),
        engine,
        notices.add,
        service: (profile) {
          providers.add(profile.id);
          return service;
        },
        onChanged: () {
          if (session.output != null) saved.complete();
        },
      );
      sub = MediaTrack(subData);
      playing = PlaybackSnapshot(position: .5, duration: 30, tracks: [sub]);
      api = ApiProfile(name: '测试', endpoint: 'https://example.org', model: 'test', key: 'test-only');
    });

    tearDown(() async {
      await session.dispose();
      await sandbox.delete(recursive: true);
    });

    test('没有选 API 不发请求，明确选择后只发送非空字幕，关闭后恢复原文', () async {
      session.onState(playing);
      await session.select(sub);
      await expectLater(session.select(sub, translate: true), throwsFormatException);
      expect(session.mode, CaptionMode.original);
      expect(service.requests, isEmpty);
      await session.changeApi(api);
      await session.select(sub, translate: true);
      session.onState(PlaybackSnapshot(position: .5, paused: true, duration: 30, tracks: [sub]));
      await session.prefetch();
      expect(service.requests, [
        [' Hello ', 'World'],
      ]);
      expect(session.status, '已预译 2 条文字字幕');
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(engine.commands.where((args) => args.contains('ass-events')).last[3], contains(r'译 Hello\N'));
      await session.changeApi(null);
      expect(session.mode, CaptionMode.original);
      expect(engine.changes, contains(('sub-visibility', true)));
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, hasLength(1));
      expect(notices, isEmpty);
    });

    test('开场预译、句间空档、下一句和回跳都不短暂开启原生字幕', () async {
      await session.changeApi(api);
      await session.select(sub, translate: true);
      session.onState(
        PlaybackSnapshot(position: .5, paused: true, tracks: [sub], subtitle: 'Hello', subtitleEndMs: 1000),
      );
      await session.prefetch();
      expect(engine.commands.single[3], contains(r'译 Hello\N'));
      session.onState(PlaybackSnapshot(position: 1.5, tracks: [sub]));
      expect(engine.commands.last[2], 'none');
      session.onState(PlaybackSnapshot(position: 2, tracks: [sub]));
      expect(engine.commands.last[3], contains(r'译World\N'));
      await session.reset(cancelFull: false);
      session.onState(playing);
      expect(engine.commands.last[3], contains(r'译 Hello\N'));
      expect(engine.visibility, [false]);
      expect(engine.changes.first, ('sub-visibility', false));
      await session.setTranslationEnabled(false);
      expect(engine.commands.last[2], 'none');
      expect(engine.changes.last, ('sub-visibility', true));
    });

    test('暂停跳转时等待首批译文，回包慢时下一次刷新仍能看到原文', () async {
      await session.changeApi(api);
      await session.select(sub, translate: true);
      await session.reset(cancelFull: false);
      final paused = PlaybackSnapshot(
        position: 2.5,
        paused: true,
        tracks: [sub],
        subtitle: 'World',
        subtitleStartMs: 2000,
        subtitleEndMs: 3000,
      );
      service.pending = Completer<List<String>>();
      session.onState(paused);
      final reading = session.prefetch();
      await Future<void>.delayed(Duration.zero);
      expect(engine.commands, isEmpty);
      session.onState(paused);
      expect(engine.commands.single[3], endsWith('World'));
      service.pending!.complete(['世界']);
      await reading;
      expect(engine.commands.last[3], contains(r'世界\N'));
      expect(engine.visibility, [false]);
    });

    test('切换到已失效的文字轨后恢复原轨可见性', () async {
      session.onState(playing);
      await session.select(sub);
      await session.changeApi(api);
      engine.unavailableTrack = 2;
      await expectLater(session.select(track(2, 'en', '失效'), translate: true), throwsStateError);
      expect(session.mode, CaptionMode.original);
      expect(engine.visibility.last, isTrue);
      expect(service.requests, isEmpty);
    });

    test('播放中从快速切到智能，旧请求被关闭，新请求携带当前电影的 IMDb', () async {
      await session.begin(playing, const [], film: movie, route: 'one');
      await session.changeApi(api);
      await session.select(sub, translate: true);
      service.pending = Completer<List<String>>();
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests.single, [' Hello ', 'World']);

      await session.changeTranslationMode(TranslationMode.smart);
      expect(service.closed, isTrue);
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(service.contextual.single.context['film'], containsPair('imdb', movie.imdb));
      expect(service.contextual.single.lines, [' Hello ', 'World']);
      expect(engine.commands.last[3], endsWith('Hello'));
      service.pending!.complete(['已取消的译文', '已取消的译文']);
      await Future<void>.delayed(Duration.zero);
      session.onState(PlaybackSnapshot(position: 2.5, duration: 30, tracks: [sub]));
      expect(engine.commands.last[3], contains('译World'));
    });

    test('智能翻译在句内补齐双语，同译文换原文会重绘，两行都转义 ASS 标记', () async {
      engine.lines
        ..clear()
        ..addAll([
          {'start': 0.0, 'end': 2.0, 'text': r'Yes{\an8}'},
          {'start': 2.0, 'end': 4.0, 'text': 'Sure'},
        ]);
      await session.begin(playing, const [], film: movie, route: 'one');
      await session.changeApi(api);
      await session.changeTranslationMode(TranslationMode.smart);
      await session.select(sub, translate: true);
      service.pendingSmart = Completer<List<String>>();
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      final waiting = engine.commands.single[3];
      expect(waiting, contains(r'\fs22'));
      expect(waiting, isNot(contains(r'\N')));
      expect(waiting, endsWith('Yes｛＼an8｝'));
      service.pendingSmart!.complete([r'好的{\b0}', r'好的{\b0}']);
      await Future<void>.delayed(Duration.zero);
      final overlay = engine.commands.last[3];
      expect(overlay, contains(r'好的｛＼b0｝\N'));
      expect(overlay, endsWith(waiting.substring(waiting.indexOf(r'\fs22'))));
      for (final line in [waiting, overlay]) {
        expect(line, contains(r'\an2\pos(640,662)'));
      }
      final sizes = RegExp(r'\\fs(\d+)').allMatches(overlay).map((m) => int.parse(m[1]!));
      expect(sizes.first, greaterThan(sizes.last));
      expect(engine.visibility.last, isFalse);
      session.onState(PlaybackSnapshot(position: 2, duration: 30, tracks: [sub]));
      expect(engine.commands.last[3], endsWith('Sure'));
      session.viewport(1280, 720, 120, 0);
      expect(engine.commands.last[3], contains(r'\pos(640,590)'));
      expect(engine.commands.last[3], endsWith('Sure'));
      await session.setTranslationEnabled(false);
      expect(engine.commands.last[2], 'none');
      expect(engine.changes, contains(('sub-visibility', true)));
      expect(service.closed, isTrue);
    });

    test('智能翻译的回复跨过句末时，只补当前句', () async {
      await session.begin(playing, const [], film: movie, route: 'one');
      await session.changeApi(api);
      await session.changeTranslationMode(TranslationMode.smart);
      await session.select(sub, translate: true);
      service.pendingSmart = Completer<List<String>>();
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      session.onState(PlaybackSnapshot(position: 2.5, duration: 30, tracks: [sub]));
      service.pendingSmart!.complete(['过去了', '世界']);
      await Future<void>.delayed(Duration.zero);
      expect(engine.commands.last[3], contains(r'世界\N'));
      expect(engine.commands.last[3], endsWith('World'));
      expect(engine.commands.map((c) => c[3]), everyElement(isNot(contains('过去了'))));
    });

    test('外部字幕播放中切模式，保留已上屏的本句译文', () async {
      await session.begin(playing, const [], film: movie, route: 'one');
      await session.changeApi(api);
      await session.select(sub, translate: true);
      session.onState(PlaybackSnapshot(position: .5, duration: 30, paused: true, tracks: [sub]));
      await session.prefetch();
      session.onState(playing);
      expect(engine.commands.last[3], contains(r'译 Hello\N'));
      final overlays = engine.commands.length;

      service.pendingSmart = Completer<List<String>>()..complete(['新译文', '世界']);
      await session.changeTranslationMode(TranslationMode.smart);
      await session.prefetch();
      expect(service.contextual.single.context['film'], containsPair('imdb', movie.imdb));
      expect(engine.commands, hasLength(overlays));
      expect(engine.visibility.last, isFalse);
    });

    test('快速翻译返回原文时不重复显示，切到智能后仍能补上当前句', () async {
      await session.begin(playing, const [], film: movie, route: 'one');
      await session.changeApi(api);
      await session.select(sub, translate: true);
      session.onState(PlaybackSnapshot(position: .5, paused: true, duration: 30, tracks: [sub]));
      service.pending = Completer<List<String>>()..complete(['Hello', 'World']);
      await session.prefetch();
      session.onState(playing);
      expect(engine.commands.single[3], endsWith('Hello'));
      expect(engine.commands.single[3], isNot(contains(r'\N')));
      service.pendingSmart = Completer<List<String>>()..complete(['你好', '世界']);
      await session.changeTranslationMode(TranslationMode.smart);
      await Future<void>.delayed(Duration.zero);
      expect(engine.commands.last[3], contains(r'你好\N'));
      expect(engine.commands.last[3], endsWith('Hello'));
    });

    test('精译通读实际挂载的外挂字幕，定位和播完后继续校对并保存完整时间轴', () async {
      final file = File(p.join(sandbox.path, 'fixture.srt'));
      await file.writeAsString(
        '1\n00:00:00,000 --> 00:00:01,000\nFirst\n\n'
        '2\n00:01:30,000 --> 00:01:32,000\nLast\n',
      );
      await session.begin(playing, const [], film: movie, route: 'one');
      await session.add(file.path);
      final attached = MediaTrack(engine.tracks.last);
      await session.changeApi(api);
      await session.changeTranslationMode(TranslationMode.full);
      service.pendingAnalysis = Completer<String>();
      await session.select(attached, translate: true);
      await service.startedAnalysis.future;
      expect(service.analyses.single['dialogue'], ['First', 'Last']);
      expect(service.analyses.single['film'], containsPair('imdb', movie.imdb));

      await session.reset(cancelFull: false);
      session.onState(PlaybackSnapshot(position: 91, duration: 100, tracks: [attached]));
      await session.playbackEnded();
      expect(service.closed, isFalse);
      service.pendingAnalysis!.complete('人物表');
      await saved.future;
      expect(service.contextual.map((entry) => entry.draft), [
        null,
        ['译First', '译Last'],
      ]);
      expect(await session.output!.readAsString(), contains('00:01:30,000 --> 00:01:32,000\r\n译Last'));
      expect(service.requests, isEmpty);
    });

    test('没有可通读的字幕轨时精译不发请求并恢复原文', () async {
      await session.begin(playing, const [], film: movie, route: 'one');
      await session.changeApi(api);
      await session.changeTranslationMode(TranslationMode.full);
      await session.select(track(2, 'en', '内封字幕'), translate: true);
      await Future<void>.delayed(Duration.zero);
      expect(service.analyses, isEmpty);
      expect(session.output, isNull);
      expect(session.mode, CaptionMode.original);
      expect(notices.last, contains('请切换到智能翻译或导入字幕文件'));
      await session.changeTranslationMode(TranslationMode.smart);
      expect(session.status, isEmpty);
      expect(engine.changes.last, ('sub-visibility', true));
    });

    test('外挂慢回复保留本句原文，下一句按延迟后的时间轴显示译文', () async {
      await session.changeApi(api);
      service.pending = Completer<List<String>>();
      await session.select(sub, translate: true);
      session.onState(PlaybackSnapshot(position: .8, delay: .3, duration: 30, tracks: [sub]));
      await Future<void>.delayed(Duration.zero);
      expect(engine.commands.single[3], endsWith('Hello'));
      service.pending!.complete(['迟到译文', '第二句译文']);
      await Future<void>.delayed(Duration.zero);
      expect(engine.commands, hasLength(1), reason: '已经显示原文，本句不再插入迟到的快速译文');
      session.onState(PlaybackSnapshot(position: 2.299, delay: .3, duration: 30, tracks: [sub]));
      expect(engine.commands.last[2], 'none');
      session.onState(PlaybackSnapshot(position: 2.3, delay: .3, duration: 30, tracks: [sub]));
      expect(engine.commands.last[3], contains('第二句译文'));
      session.onState(PlaybackSnapshot(position: 3.3, delay: .3, duration: 30, tracks: [sub]));
      expect(engine.commands.last[2], 'none');
      expect(engine.visibility, [false]);
    });

    test('无轨时打开翻译，选文字轨即预取，关字幕保留意愿，关翻译恢复原文', () async {
      await session.changeApi(api);
      await session.setTranslationEnabled(true);
      expect(session.translationEnabled, isTrue);
      expect(service.requests, isEmpty);
      await session.select(sub);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests.single, [' Hello ', 'World']);
      expect(session.mode, CaptionMode.text);
      await session.select(MediaTrack({...subData, 'id': 2, 'codec': 'hdmv_pgs_subtitle'}));
      expect(session.translationEnabled, isTrue);
      expect(session.mode, CaptionMode.original);
      expect(service.requests, hasLength(1));
      expect(engine.changes.sublist(engine.changes.length - 2), [('sid', 2), ('sub-visibility', true)]);
      await session.select(null);
      expect(session.translationEnabled, isTrue);
      expect(session.mode, CaptionMode.original);
      await session.setTranslationEnabled(false);
      expect(session.translationEnabled, isFalse);
      expect(engine.visibility.last, isFalse);
    });

    test('内封字幕预读还在等待上一批时，下句原文按时间兜底，过期后清除', () async {
      final embedded = MediaTrack({...subData, 'external': false});
      await session.changeApi(api);
      await session.select(embedded, translate: true);
      engine.lines.removeRange(1, engine.lines.length);
      service.pending = Completer<List<String>>();
      session.onState(PlaybackSnapshot(position: .5, tracks: [embedded]));
      await Future<void>.delayed(Duration.zero);
      PlaybackSnapshot next(double position) => PlaybackSnapshot(
        position: position,
        delay: .3,
        tracks: [embedded],
        subtitle: r'Second{\an8}',
        subtitleStartMs: 2000,
        subtitleEndMs: 3000,
      );
      session.onState(next(2.29));
      expect(engine.commands.last[2], 'none');
      session.onState(next(2.5));
      expect(engine.commands.last[3], endsWith('Second｛＼an8｝'));
      expect(engine.commands.last[3], contains(r'\fs22'));
      service.pending!.complete(['迟到的第一句']);
      await Future<void>.delayed(Duration.zero);
      expect(engine.commands.last[3], endsWith('Second｛＼an8｝'));
      session.onState(next(3.3));
      expect(engine.commands.last[2], 'none');
      expect(engine.visibility, [false]);
      expect(service.requests.single, [' Hello ']);
    });

    test('跳转后按时间使用已翻译的字幕', () async {
      await session.changeApi(api);
      await session.select(sub, translate: true);
      session.onState(playing);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await session.reset(cancelFull: false);
      session.onState(PlaybackSnapshot(position: 2.5, duration: 30, tracks: [sub]));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(engine.commands.where((args) => args.contains('ass-events')).last[3], contains('译World'));
      expect(service.requests, hasLength(1));
    });

    test('跳转会关闭在途请求，过期译文不会覆盖当前字幕', () async {
      service.pending = Completer<List<String>>();
      await session.changeApi(api);
      await session.select(sub, translate: true);
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, hasLength(1));
      await session.reset();
      expect(service.closed, isTrue);
      service.pending!.complete(['过期一', '过期二']);
      await Future<void>.delayed(Duration.zero);
      expect(session.status, contains('等待'));
      expect(engine.visibility, [false]);
      expect(engine.commands.last[2], 'none');
      expect(engine.commands.map((c) => c[3]), everyElement(isNot(contains('过期'))));
    });

    test('读取字幕期间切换轨道不会发送旧轨内容', () async {
      engine.pendingCues = Completer<Object?>();
      await session.changeApi(api);
      await session.select(sub, translate: true);
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      final other = MediaTrack({'type': 'sub', 'id': 2, 'lang': 'ja', 'codec': 'subrip', 'selected': true});
      session.onState(PlaybackSnapshot(position: .5, duration: 30, tracks: [other]));
      engine.pendingCues!.complete(engine.lines);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, isEmpty);
    });

    test('等待 API 返回时切换字幕轨，不使用旧轨译文', () async {
      service.pending = Completer<List<String>>();
      await session.changeApi(api);
      await session.select(sub, translate: true);
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, hasLength(1));
      final other = MediaTrack({...subData, 'id': 2, 'lang': 'ja'});
      final changed = PlaybackSnapshot(position: .5, duration: 30, tracks: [other]);
      session.onState(changed);
      service.pending!.complete(['旧轨一', '旧轨二']);
      await Future<void>.delayed(Duration.zero);
      session.onState(changed);
      expect(session.status, isNot(contains('已预译')));
      expect(engine.commands.last[2], 'none');
      expect(engine.commands.map((c) => c[3]), everyElement(isNot(contains('旧轨'))));
    });

    test('回复格式异常只重试一次，保留已译字幕并继续预译后续字幕', () async {
      PlaybackSnapshot pausedAt(double position) =>
          PlaybackSnapshot(position: position, paused: true, duration: 30, tracks: [sub]);

      await session.changeApi(api);
      await session.select(sub, translate: true);
      session.onState(pausedAt(.5));
      await session.prefetch();
      expect(engine.commands.last[3], contains(r'译 Hello\N'));

      service.malformedLine = 'Bad line';
      engine.lines.add({'start': 3.0, 'end': 4.0, 'text': 'Bad line'});
      session.onState(pausedAt(3.5));
      await session.prefetch();
      expect(session.mode, CaptionMode.text);
      expect(engine.visibility, [false]);
      expect(engine.commands.last[3], endsWith('Bad line'));
      expect(session.status, contains('模拟格式错误'));

      engine.lines.add({'start': 4.0, 'end': 5.0, 'text': 'Next line'});
      await session.prefetch();
      expect(service.requests, [
        [' Hello ', 'World'],
        ['Bad line'],
        ['Bad line'],
        ['Next line'],
      ]);
      session.onState(pausedAt(4.5));
      expect(engine.commands.last[3], contains(r'译Next line\N'));
      session.onState(pausedAt(.5));
      expect(engine.commands.last[3], contains(r'译 Hello\N'));
    });

    test('请求发出后暂停，格式异常的重试次数不会在复播时重置', () async {
      await session.changeApi(api);
      await session.select(sub, translate: true);
      service.pending = Completer<List<String>>();
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, hasLength(1));
      session.onState(PlaybackSnapshot(position: .5, paused: true, duration: 30, tracks: [sub]));
      service.pending!.completeError(const CaptionReplyFormatException('模拟格式错误'));
      await session.prefetch();
      expect(service.requests, hasLength(2));
      service.pending = null;
      session.onState(playing);
      await session.prefetch();
      expect(service.requests, hasLength(2));
    });

    test('API 失败后提示并恢复原文，后续播放不自动重试', () async {
      await session.changeApi(api);
      await session.select(sub, translate: true);
      session.onState(PlaybackSnapshot(position: .5, paused: true, duration: 30, tracks: [sub]));
      await session.prefetch();
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(engine.commands.where((args) => args.contains('ass-events')), isNotEmpty);
      service.fail = true;
      service.closed = false;
      engine.lines.add({'start': 3.0, 'end': 4.0, 'text': 'Another line'});
      await Future<void>.delayed(const Duration(milliseconds: 520));
      session.onState(playing);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(session.mode, CaptionMode.original);
      expect(session.status, contains('已恢复原文'));
      expect(service.closed, isTrue);
      expect(engine.changes.last, ('sub-visibility', true));
      expect(notices.single, contains('模拟 API 失败'));
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, hasLength(2));
    });

    test('默认无配置或关闭时选择原始英文字幕，不发 API', () async {
      await session.begin(playing, const [], film: movie, route: 'one');
      expect(session.mode, CaptionMode.original);
      expect(engine.changes, contains(('sid', 1)));
      expect(notices.single, contains('保留原字幕'));
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, isEmpty);
    });

    test('已保存但未启用的 API 不会自动发送字幕', () async {
      await session.vault.save([api], api.id);
      await session.begin(playing, const [], film: movie, route: 'one');
      expect(session.mode, CaptionMode.original);
      expect(engine.changes, contains(('sid', 1)));
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, isEmpty);
    });

    test('关闭自动翻译设置时即使 API 已启用也不发送字幕', () async {
      final enabled = ApiProfile(
        name: '自动测试',
        endpoint: 'https://example.org',
        model: 'test',
        key: 'test-only',
        enabled: true,
      );
      await session.vault.save([enabled], enabled.id);
      desk.profile.translateCaptions = false;
      await session.begin(playing, const [], film: movie, route: 'one');
      expect(session.mode, CaptionMode.original);
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, isEmpty);
    });

    test('自动预译必须启用 API，且优先显示已有中文字幕', () async {
      final enabled = ApiProfile(
        name: '自动测试',
        endpoint: 'https://example.org',
        model: 'test',
        key: 'test-only',
        enabled: true,
      );
      await session.vault.save([enabled], enabled.id);
      engine.tracks.insert(0, {
        'type': 'sub',
        'id': 2,
        'lang': 'zh-Hans',
        'title': '中文',
        'codec': 'subrip',
        'selected': true,
      });
      await session.begin(playing, const [], film: movie, route: 'one');
      expect(session.mode, CaptionMode.original);
      expect(engine.changes, contains(('sid', 2)));
      expect(engine.changes.where((change) => change.$1 == 'sub-visibility').last, ('sub-visibility', true));
      expect(service.requests, isEmpty);
      await session.clear();
      engine.tracks.removeAt(0);
      await session.begin(
        playing,
        const [],
        film: Film(id: 'another'),
        route: 'two',
      );
      expect(session.mode, CaptionMode.text);
      session.onState(playing);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(service.requests.single, [' Hello ', 'World']);
    });

    test('内封英文使用选为默认的第二个启用配置并发送字幕', () async {
      final first = ApiProfile(
        name: '服务一',
        endpoint: 'https://first.example',
        model: 'test',
        key: 'test-only',
        enabled: true,
      );
      final selected = ApiProfile(
        name: '服务二',
        endpoint: 'https://second.example',
        model: 'test',
        key: 'test-only',
        enabled: true,
      );
      await session.vault.save([first, selected], selected.id);
      final embedded = {...subData, 'external': false};
      engine.tracks
        ..clear()
        ..add(embedded);
      final state = PlaybackSnapshot(position: .5, duration: 30, tracks: [MediaTrack(embedded)]);

      await session.begin(state, const [], film: movie, route: 'bt');
      expect(session.mode, CaptionMode.text);
      expect(session.api?.id, selected.id);
      expect(engine.changes, contains(('sid', 1)));
      session.onState(state);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(service.requests.single, [' Hello ', 'World']);
    });

    test('内封中文字幕优先于可翻译的内封英文', () async {
      final selected = ApiProfile(
        name: '自动',
        endpoint: 'https://example.org',
        model: 'test',
        key: 'test-only',
        enabled: true,
      );
      await session.vault.save([selected], selected.id);
      final english = {...subData, 'external': false};
      final chinese = {
        ...subData,
        'id': 2,
        'external': false,
        'lang': 'zh-Hans',
        'title': '中文',
        'selected': false,
      };
      engine.tracks
        ..clear()
        ..addAll([english, chinese]);
      final state = PlaybackSnapshot(
        position: .5,
        duration: 30,
        tracks: [MediaTrack(english), MediaTrack(chinese)],
      );

      await session.begin(state, const [], film: movie, route: 'bt');
      expect(session.mode, CaptionMode.original);
      expect(engine.changes, contains(('sid', 2)));
      session.onState(state);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, isEmpty);
    });

    test('默认配置未启用时不会改用其他已启用配置', () async {
      final enabled = ApiProfile(
        name: '其他服务',
        endpoint: 'https://other.example',
        model: 'test',
        key: 'test-only',
        enabled: true,
      );
      final disabled = ApiProfile(
        name: '默认服务',
        endpoint: 'https://default.example',
        model: 'test',
        key: 'test-only',
      );
      await session.vault.save([enabled, disabled], disabled.id);
      final embedded = {...subData, 'external': false};
      engine.tracks
        ..clear()
        ..add(embedded);
      final state = PlaybackSnapshot(position: .5, duration: 30, tracks: [MediaTrack(embedded)]);

      await session.begin(state, const [], film: movie, route: 'bt');
      expect(session.mode, CaptionMode.original);
      expect(session.api, isNull);
      expect(engine.changes, contains(('sid', 1)));
      session.onState(state);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, isEmpty);
    });

    test('播放中启用默认配置后自动预译当前内封字幕', () async {
      final embedded = {...subData, 'external': false};
      engine.tracks
        ..clear()
        ..add(embedded);
      final state = PlaybackSnapshot(position: .5, duration: 30, tracks: [MediaTrack(embedded)]);
      await session.begin(state, const [], film: movie, route: 'bt');
      expect(session.mode, CaptionMode.original);
      final selected = ApiProfile(
        name: '自动',
        endpoint: 'https://example.org',
        model: 'test',
        key: 'test-only',
        enabled: true,
      );

      await session.manageApi(() => session.vault.save([selected], selected.id));
      expect(session.mode, CaptionMode.text);
      expect(session.api?.id, selected.id);
      session.onState(state);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(service.requests.single, [' Hello ', 'World']);
    });

    test('手动关闭翻译后编辑默认配置不会重新开启', () async {
      final embedded = {...subData, 'external': false};
      engine.tracks
        ..clear()
        ..add(embedded);
      final state = PlaybackSnapshot(position: .5, duration: 30, tracks: [MediaTrack(embedded)]);
      await session.begin(state, const [], film: movie, route: 'bt');
      await session.changeApi(null);
      final selected = ApiProfile(
        name: '自动',
        endpoint: 'https://example.org',
        model: 'test',
        key: 'test-only',
        enabled: true,
      );

      await session.manageApi(() => session.vault.save([selected], selected.id));
      expect(session.mode, CaptionMode.original);
      expect(session.api, isNull);
      session.onState(state);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, isEmpty);
    });

    test('强制、图片和评论字幕轨不会自动发送翻译', () async {
      final selected = ApiProfile(
        name: '自动',
        endpoint: 'https://example.org',
        model: 'test',
        key: 'test-only',
        enabled: true,
      );
      await session.vault.save([selected], selected.id);
      final tracks = [
        {...subData, 'external': false, 'forced': true},
        {...subData, 'external': false, 'codec': 'hdmv_pgs_subtitle'},
        {...subData, 'external': false, 'title': 'English Commentary'},
      ];
      for (var i = 0; i < tracks.length; i++) {
        final candidate = tracks[i];
        engine.tracks
          ..clear()
          ..add(candidate);
        final state = PlaybackSnapshot(position: .5, duration: 30, tracks: [MediaTrack(candidate)]);
        await session.begin(
          state,
          const [],
          film: Film(id: 'test-$i'),
          route: 'bt',
        );
        expect(session.mode, CaptionMode.original, reason: '轨道 $i');
        session.onState(state);
        await Future<void>.delayed(Duration.zero);
        expect(service.requests, isEmpty, reason: '轨道 $i');
        await session.clear();
      }
    });

    test('桌面手选字幕与延迟只沿用到同版，剪辑或影片编号冲突时重置', () async {
      desk.profile.showChineseSubtitles = false;
      await session.begin(playing, const [], film: movie, route: 'one');
      await session.select(sub);
      await session.delay(.5);
      engine.changes.clear();
      await session.begin(playing, const [], film: movie, route: 'two');
      expect(engine.changes, contains(('sub-delay', .5)));
      expect(engine.changes, contains(('sid', 1)));
      for (final other in [movie, movie.copyWith(imdb: 'tt7654321')]) {
        await session.select(sub);
        await session.delay(.5);
        engine.changes.clear();
        await session.begin(
          playing,
          const [],
          film: other,
          route: 'next',
          changedCut: identical(other, movie),
        );
        expect(engine.changes, [('sid', 'no')]);
      }
    });

    for (final changedCut in [false, true]) {
      for (final disabled in [true, false]) {
        test('同片${changedCut ? "切换剪辑" : "实测片长变化"}后${disabled ? "关闭翻译仍无请求" : "只向手选 API 发请求"}', () async {
          final primary = ApiProfile(
            name: '默认配置',
            endpoint: 'https://primary.example.org',
            model: 'test',
            key: 'test-only',
            enabled: true,
          );
          await session.vault.save([primary, api], primary.id);
          await session.begin(playing, const [], film: movie, route: 'one');
          expect(session.mode, CaptionMode.text);
          if (disabled) {
            await session.setTranslationEnabled(false);
          } else {
            await session.changeApi(api);
          }
          await session.clear();
          service.requests.clear();
          providers.clear();
          await session.begin(
            PlaybackSnapshot(position: .5, duration: changedCut ? 30 : 90, tracks: [sub]),
            const [],
            film: movie,
            route: 'two',
            changedCut: changedCut,
          );
          await session.prefetch();
          expect(service.requests, hasLength(disabled ? 0 : 1));
          expect(providers, disabled ? isEmpty : equals([api.id]));
        });
      }
    }

    test('手动关闭会覆盖自动 API，切换线路后继续显示原文', () async {
      final enabled = ApiProfile(
        name: '自动测试',
        endpoint: 'https://example.org',
        model: 'test',
        key: 'test-only',
        enabled: true,
      );
      await session.vault.save([enabled], enabled.id);
      await session.begin(playing, const [], film: movie, route: 'one');
      expect(session.mode, CaptionMode.text);
      await session.changeApi(null);
      await session.begin(playing, const [], film: movie, route: 'two');
      expect(session.mode, CaptionMode.original);
      session.onState(playing);
      await Future<void>.delayed(Duration.zero);
      expect(service.requests, isEmpty);
    });
  });

  test('BT 片头超时区分节点发现、连接、协议流量、正片和已校验分片', () {
    final data = <String, dynamic>{
      'stage': 'video',
      'discovered': 0,
      'peers': 0,
      'received': 456,
      'payload': 0,
      'verifiedPieces': 0,
    };
    expect(BtStats.startup({...data, 'discovery': 'https'}), contains('HTTPS'));
    expect(BtStats.headerTimeout(data), contains('未发现节点'));
    data['discovered'] = 5;
    expect(BtStats.headerTimeout(data), contains('没有可用连接'));
    data['observedTcp'] = false;
    expect(BtStats.headerTimeout({...data, 'discovered': 534, 'connecting': 11}), contains('未观察到 TCP 连通'));
    expect(BtStats.headerTimeout({...data, 'discovery': 'unavailable'}), contains('补充查找也失败了'));
    data['observedTcp'] = true;
    expect(BtStats.headerTimeout(data), contains('未观察到 BT 握手成功'));
    data['observedHandshake'] = true;
    expect(BtStats.headerTimeout(data), contains('连接已断开'));
    data['peers'] = 2;
    expect(BtStats.headerTimeout(data), contains('未收到正片数据'));
    data['payload'] = 9012;
    expect(BtStats.headerTimeout(data), contains('尚无完整分片'));
    data['verifiedPieces'] = 1;
    expect(BtStats.headerTimeout(data), contains('缺少片头'));
  });

  test('BT 按累计有效载荷计算近十秒下载，跳转和暂停不计入卡顿', () {
    final stats = BtStats(3600000000);
    const playing = PlaybackSnapshot(duration: 3600, speed: 2);
    const waiting = PlaybackSnapshot(duration: 3600, speed: 2, buffering: true);
    stats.sample(0, 0);
    stats.sample(1000, 200000);
    stats.sample(11000, 10200000);
    expect(stats.received, 1);
    expect(stats.demand(playing), 2);
    stats.observe(10, waiting, positioning: true);
    stats.observe(110, waiting, positioning: false);
    stats.observe(300, waiting, positioning: false);
    stats.observe(610, playing, positioning: false);
    stats.observe(710, const PlaybackSnapshot(paused: true, buffering: true), positioning: false);
    expect(stats.stalls, 1);
    expect(stats.seconds(800), .5);
    expect(stats.reason(waiting, {'peers': 2, 'waitSeconds': 0}, positioning: false), contains('近 10 秒'));
    stats.sample(12000, 1200);
    expect(stats.received, isNull);
  });

  group('字幕外部边界', () {
    late Directory sandbox;
    late Paths paths;
    setUp(() async {
      final root = Directory(p.absolute('.', '_work', 'win3'));
      await root.create(recursive: true);
      sandbox = await root.createTemp('caption-');
      paths = Paths(Directory.current.path, sandbox.path);
    });
    tearDown(() async => sandbox.delete(recursive: true));

    test('远端 UTF-8 字幕缓存复用，错误文件不落盘', () async {
      const source = Caption(url: 'https://media.example.org/captions.srt', language: 'en');
      int requests = 0;
      Future<Uint8List> fetch(Uri url, int limit) async {
        requests++;
        expect(url.toString(), source.url);
        return utf8.encode('1\n00:00:01,000 --> 00:00:02,000\n“A”');
      }

      final local = await captionSource(source, paths, fetch);
      expect(await File(local).readAsString(), endsWith('“A”'));
      expect(await captionSource(source, paths, fetch), local);
      expect(requests, 1);
      await expectLater(
        captionSource(
          const Caption(url: 'https://media.example.org/bad.vtt'),
          paths,
          (uri, limit) async => utf8.encode('<html>not a caption</html>'),
        ),
        throwsFormatException,
      );
      expect(Directory(p.dirname(local)).listSync().length, 1);
    });

    test('HLS 只读本次会话地址，不落磁盘，拒绝其他中继路径', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = Uri.parse('http://127.0.0.1:${server.port}/test/index.m3u8');
      server.listen((request) async {
        if (request.uri.path != '/test/0.vtt') request.response.statusCode = 404;
        request.response.write('WEBVTT\n\n00:00.000 --> 00:02.000\nHello\n');
        await request.response.close();
      });
      Future<Uint8List> unexpected(Uri uri, int limit) => throw StateError('访问了会话外的地址');
      final local = await captionSource(
        Caption(url: base.resolve('0.vtt').toString()),
        paths,
        unexpected,
        relay: base,
      );
      expect(local, startsWith('memory://WEBVTT'));
      await expectLater(
        captionSource(
          Caption(url: base.resolve('../other/0.vtt').toString()),
          paths,
          unexpected,
          relay: base,
        ),
        throwsFormatException,
      );
      expect(sandbox.listSync(), isEmpty);
    });

    test('迁移单个旧配置；坏文件不会留下上一次可用的密钥，重复名称冲突不覆盖', () async {
      Uint8List copy(Uint8List bytes, {required bool decrypt}) => Uint8List.fromList(bytes);
      const old = {
        'Endpoint': 'https://api.example.org/v1',
        'Model': 'example-1',
        'ApiKey': 'example-test-only',
        'Enabled': true,
        'Speech': false,
      };
      final file = File(paths.secrets);
      await file.writeAsString(jsonEncode(old));
      final vault = Vault(paths, copy)..load();
      expect(vault.current?.enabled, isTrue);
      expect(vault.current?.mask, isNot(contains('example-test')));
      final other = Vault(paths, copy)
        ..profiles = [
          ApiProfile(
            name: vault.current!.name,
            endpoint: 'https://new.example.org',
            model: 'chat',
            key: 'demo',
          ),
        ];
      await expectLater(vault.merge(other), throwsFormatException);
      expect(await file.readAsString(), jsonEncode(old));
      await vault.save(vault.profiles, vault.currentId);
      final second = Vault(paths, copy)..load();
      expect(second.current?.id, vault.currentId);
      expect(second.contains(vault.current!), isTrue);
      await file.writeAsString('{"Version": 3,"Profiles":[],"CurrentId":""}');
      expect(second.load, throwsFormatException);
      expect(second.profiles, isEmpty);
      expect(second.current, isNull);
    });
  });

  test('本机模拟服务：只按显式请求查模型、小批翻译，拒绝跳转和重复回复编号', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final profile = ApiProfile(
      name: '字幕测试',
      endpoint: 'http://127.0.0.1:${server.port}',
      model: 'test',
      key: 'fixture-only-1234',
    );
    final api = CaptionService(profile);
    addTearDown(() async {
      api.close();
      await server.close(force: true);
    });
    final calls = <String>[];
    JsonMap reply(List<dynamic> rows) => {
      'choices': [
        {
          'message': {
            'content': jsonEncode({'translations': rows}),
          },
        },
      ],
    };
    server.listen((request) async {
      calls.add(request.uri.path);
      final body = await utf8.decoder.bind(request).join();
      expect(request.headers.value('Authorization'), 'Bearer fixture-only-1234');
      request.response.headers.contentType = ContentType.json;
      if (calls.length == 1) {
        expect(request.method, 'GET');
        expect(body, isEmpty);
        request.response.write(
          jsonEncode({
            'data': [
              {'id': 'whisper-large'},
              {'id': 'text-1'},
              {'id': 'text-1'},
            ],
          }),
        );
      } else if (calls.length == 2) {
        final payload = jsonDecode(body);
        expect(jsonDecode(payload['messages'].last['content'])['lines'].length, 2);
        expect(body, isNot(contains(profile.key)));
        request.response.write(
          jsonEncode(
            reply([
              {'id': 1, 'text': '谢谢'},
              {'id': 0, 'text': '你好'},
            ]),
          ),
        );
      } else {
        request.response.statusCode = 307;
        request.response.headers.set('Location', '/forbidden');
      }
      await request.response.close();
    });
    expect(await api.models(), ['text-1']);
    expect(await api.translate(['Hello', 'Thank you']), ['你好', '谢谢']);
    await expectLater(api.translate(['Test']), throwsA(isA<HttpException>()));
    expect(calls, ['/v1/models', '/v1/chat/completions', '/v1/chat/completions']);
    expect(
      () => CaptionService.translations(
        reply([
          {'id': 0, 'text': '甲'},
          {'id': 0, 'text': '乙'},
        ]),
        2,
      ),
      throwsFormatException,
    );
    expect(() => profile.payload(List.filled(9, 'too many')), throwsFormatException);
    expect(() => serviceAddress('http://example.org'), throwsFormatException);
  });
}
