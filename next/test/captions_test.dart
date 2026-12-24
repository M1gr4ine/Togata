import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata_next/catalog/catalog.dart';
import 'package:togata_next/environment.dart';
import 'package:togata_next/player/bt_stats.dart';
import 'package:togata_next/player/captions.dart';
import 'package:togata_next/player/engine.dart';
import 'package:togata_next/player/subtitles.dart';
import 'package:togata_next/player/translation.dart';

MediaTrack track(int id, String lang, String title, {bool external = false}) => MediaTrack({
  'type': 'sub',
  'id': id,
  'lang': lang,
  'title': title,
  'codec': 'subrip',
  'external': external,
});

void main() {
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
      expect(automaticText(entry.$1, entry.$2, cloud: true), isFalse, reason: entry.toString());
    }
    expect(automaticText('ja', 'Japanese', cloud: true), isTrue);
    expect(automaticText('ja', 'Japanese', cloud: false), isFalse);
    expect(automaticText('', 'English CC · VTT', cloud: false), isTrue);
    expect(automaticText('en-US', 'subtitle', cloud: true), isTrue);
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
    Cue cue(int second) => (start: second.toDouble(), end: second + 1.0, text: '第 $second 句');
    final near = List.generate(24, cue);
    expect(captionBatch(near, 6, {cue(6), cue(7)}), near.sublist(8, 16));
    expect(captionBatch([cue(9), cue(10), cue(18), cue(22)], 9, {}), [cue(9), cue(10)]);
    expect(captionBatch([cue(55)], 10, {}), isEmpty);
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
      final root = Directory(p.absolute('..', '_work', 'win3'));
      await root.create(recursive: true);
      sandbox = await root.createTemp('caption-');
      paths = Paths(Directory.current.path, sandbox.path);
    });
    tearDown(() async => sandbox.delete(recursive: true));

    test('远端字幕缓存复用；已知 1252 字幕转换为 UTF-8，错误文件不落盘', () async {
      const source = Caption(
        url: 'https://archive.org/download/valkaama/Valkaama_Subtitles_en.srt',
        language: 'en',
        encoding: 'windows-1252',
      );
      int requests = 0;
      Future<Uint8List> fetch(Uri url, int limit) async {
        requests++;
        expect(url.toString(), source.url);
        return Uint8List.fromList([...ascii.encode('1\n00:00:01,000 --> 00:00:02,000\n'), 0x93, 65, 0x94]);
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
      expect(vault.current?.speech, isFalse);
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
