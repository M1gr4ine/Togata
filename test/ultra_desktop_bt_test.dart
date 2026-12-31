import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/desk.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/worker.dart';

final _hex = 'AB' * 20;
final _multi = '1220${'CD' * 32}';
final _v1 = 'magnet:?xt=urn:btih:$_hex';
final _v2 = 'magnet:?xt=urn:btmh:$_multi';
final _hybrid = '$_v1&xt=urn:btmh:$_multi';
const _tracker = 'udp://open.stealth.si:80/announce';

BtOption _option(String input, [String provider = '磁力']) =>
    BtOption(name: '样片', provider: provider, quality: '1080p', magnet: input);

void main() {
  group('磁力身份与历史记录', () {
    test('保留原 BTIH 指纹和历史标识，等价的 Base32 与十六进制为同一版本', () {
      expect(btFingerprint(_v1.toLowerCase()), sha256.convert(ascii.encode(_hex)).toString());
      expect(btMagnetId(_v1.toLowerCase()), 'bt-magnet:$_hex');
      final base32 = 'magnet:?xt=urn:btih:${'A' * 32}';
      final hex = 'magnet:?xt=urn:btih:${'0' * 40}';
      expect(btFingerprint(base32), btFingerprint(hex));
      expect(btMagnetFromId(btMagnetId(base32)!), base32);
      expect(cleanMagnet('$base32&xt=urn:btih:${'0' * 40}'), base32);
      expect(btFingerprint('$base32&xt=urn:btmh:$_multi'), btFingerprint('$hex&xt=urn:btmh:$_multi'));
      expect(btMagnetId('$base32&xt=urn:btmh:$_multi'), btMagnetId('$hex&xt=urn:btmh:$_multi'));
    });

    test('完整保留 V2 与混合精确主题，顺序、大小写和附加字段均不改变身份', () {
      final reversed =
          'MAGNET:?%78T=${Uri.encodeComponent('URN:BTMH:$_multi')}'
          '&dn=ignored&xt=urn:btih:${_hex.toLowerCase()}&xt=urn:btmh:${_multi.toLowerCase()}';
      expect(cleanMagnet(reversed), _hybrid);
      expect(cleanMagnet(_v2.toLowerCase()), _v2);
      expect(btFingerprint(_hybrid), btFingerprint(reversed));
      final identities = [
        _v1,
        _v2,
        _hybrid,
        '$_v1&xt=urn:btmh:1220${'E' * 64}',
        '$_v2&xt=urn:btih:${'F' * 40}',
      ];
      expect(identities.map(btFingerprint).whereType<String>().toSet(), hasLength(identities.length));
      for (final link in identities) {
        final id = btMagnetId('$link&dn=ignored&tr=$_tracker')!;
        expect(id, matches(RegExp(r'^bt-magnet:[A-F0-9+]+$')));
        expect(btMagnetFromId(id), cleanMagnet(link));
        expect(btFingerprint(btMagnetFromId(id)!), btFingerprint(link));
      }
    });

    test('只传递核心允许的 Tracker，忽略重复、伪装、私网地址及额外参数', () {
      const allowed = [
        'udp://tracker.opentrackr.org:1337/announce',
        _tracker,
        'udp://tracker.torrent.eu.org:451/announce',
      ];
      final link =
          '$_hybrid&dn=discard&ws=file:///x&x.pe=127.0.0.1:1&tr=http://192.168.1.2/'
          '&tr=$_tracker.evil&tr=$_tracker?key=discard&tr=udp://open.stealth.si:80/else'
          '&tr=${allowed.first.toUpperCase()}&TR=${Uri.encodeComponent(_tracker)}&tr=$_tracker&tr=${allowed.last}';
      final clean = cleanMagnet(link)!;
      expect(Uri.parse(clean).queryParametersAll, {
        'xt': ['urn:btih:$_hex', 'urn:btmh:$_multi'],
        'tr': allowed,
      });
      expect(cleanMagnet(clean), clean);
      expect(btFingerprint(clean), btFingerprint(_hybrid));
    });

    test('拒绝缺失、伪造、编码损坏、附带片段及冲突的身份，禁止回退到首个合法主题', () {
      final invalid = [
        'magnet:?dn=xt=urn:btih:$_hex',
        'magnet:?xt=urn:btih:${'0' * 32}',
        'magnet:?xt=urn:btmh:1220${'A' * 63}',
        'magnet:?xt=urn:btmh:1220${'A' * 65}',
        'magnet:?xt=urn:btmh:1220${'Z' * 64}',
        'magnet:?xt=urn:btmh:${'A' * 64}',
        'magnet:?xt=urn:btmh:1120${'A' * 64}',
        '$_v1&xt=urn:btmh:1220bad',
        '$_v1&xt=urn:btih:${'C' * 40}',
        '$_v1&%78%74=urn%3Abtih%3A${'D' * 40}',
        '$_hybrid&XT=urn:btmh:1220${'D' * 64}',
        '$_hybrid&xt=urn:btih:${'E' * 40}',
        '$_v1&xt=',
        '$_v1&xt=urn:unsupported:$_hex',
        '$_v1&xt=urn:btmh:%FF',
        '$_v1&xt=urn:btmh:%ZZ',
        '$_v1&xt.2=urn:btmh:$_multi',
        '$_v1&xt%00=urn:btmh:$_multi',
        '$_v1&amp;xt=urn:btmh:$_multi',
        '$_v1#&xt=urn:btmh:$_multi',
        '$_v2%0A',
        '$_v1\n',
        '$_v2&dn=${'a' * 16384}',
      ];
      for (final (index, input) in invalid.indexed) {
        expect(cleanMagnet(input), isNull, reason: '无效磁力 #$index');
        expect(btFingerprint(input), isNull);
        expect(btMagnetId(input), isNull);
      }
      for (final id in ['$_hex+', '$_hex+$_hex', '$_multi+$_hex', '$_hex&tr=x', '$_hex+$_multi+x']) {
        expect(btMagnetFromId('bt-magnet:$id'), isNull);
      }
    });

    test('目录中的单独散列字段不能注入查询参数，同一行不能混入不同磁力', () {
      final data = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'data': {
              'movies': [
                {
                  'title': 'Fixture',
                  'year': 2025,
                  'runtime': 110,
                  'torrents': [
                    {'quality': '1080p', 'hash': '$_hex&xt=urn:btmh:$_multi'},
                    {'quality': '1080p', 'hash': '$_hex&tr=$_tracker'},
                    {'quality': '1080p', 'hash': _hex},
                  ],
                },
              ],
            },
          }),
        ),
      );
      expect(parseYts(data).single.magnet, _v1);
      String row(String anchors) =>
          '<tr class="tum"><td>$anchors'
          '<a href="/torrent/123/test">Fixture (2025) 1080p</a></td></tr>';
      final html = row('<a href="${_hybrid.replaceAll('&', '&amp;')}">m</a>');
      expect(parseRutor(html, 'Fixture', 2025).single.magnet, _hybrid);
      expect(parseRutor(row('<a href="$_v1">m</a><a href="$_v2">m</a>'), 'Fixture', 2025), isEmpty);
      expect(parseRutor(row('<a href="$_v1&amp;xt=urn:btmh:bad">m</a>'), 'Fixture', 2025), isEmpty);
      expect(parseRutor(row('<a data-href="$_v1">m</a>'), 'Fixture', 2025), isEmpty);
      expect(parseRutor(row("""<a href="$_v1'&amp;xt=bad">m</a>"""), 'Fixture', 2025), isEmpty);
    });

    test('保存的混合版本不能匹配只含同一 BTIH 或同一 BTMH 的其他版本', () {
      const listing = BtListing(
        title: '样片',
        originalTitle: 'Fixture',
        year: 2025,
        imdb: 'tt1234567',
        url: 'https://rutor.info/torrent/123/test',
        quality: '1080p',
        provider: 'Rutor',
        durationSeconds: 7200,
      );
      BtOption option(String value) => _option(value, listing.provider);
      final row = BtMeasurement.observe(listing, option(_hybrid), width: 1920, height: 1080, seconds: 7200)!;
      expect(row.matches(option('$_hybrid&tr=$_tracker')), isTrue);
      expect(row.matches(option(_v1)), isFalse);
      expect(row.matches(option(_v2)), isFalse);
      expect(row.matches(option('$_hybrid&xt=bad')), isFalse);
    });
  });

  for (final macOS in [false, true]) {
    test('${macOS ? 'macOS' : 'Windows'} 的目录、本地、纯 V2 和混合磁力统一构造普通请求', () async {
      final root = p.absolute('_work', 'ultra-desktop');
      final paths = Paths(root, p.join(root, 'sandbox'), macOS: macOS);
      final desk = FilmDesk(paths, Profile(paths));
      addTearDown(desk.shutdown);
      final file = macOS ? '/Volumes/Fixture/movie.torrent' : r'D:\Fixture\movie.torrent';
      for (final option in [
        _option(_v1, 'YTS'),
        _option(_v1, '未知来源'),
        _option(_v2),
        _option('$_hybrid&dn=ignored&tr=$_tracker'),
        _option(file, '本机'),
      ]) {
        expect(await desk.torrentRequest(option), {
          'input': cleanMagnet(option.magnet) ?? file,
          'folder': p.join(paths.profile, 'bt'),
          'probe': false,
          'directory': option.provider == 'YTS',
          'listen': false,
          'upnp': false,
          'holepunch': false,
          'webSeed': false,
        });
      }
      for (final bad in [
        _option('$_hybrid&xt=bad'),
        _option(file, 'Rutor'),
        _option(_v1, '本机'),
        _option('relative.torrent', '本机'),
        _option('//host/movie.torrent', '本机'),
      ]) {
        await expectLater(desk.torrentRequest(bad), throwsA(isA<WorkerProblem>()));
      }
      expect(desk.streams.active, isFalse);
    });
  }

  test('桌面准备后换网，基础防护拦截旧请求，自定义明确允许才连接', () async {
    final paths = Paths(p.absolute('_work'), p.absolute('_work', 'ultra-desktop', 'sandbox'));
    final profile = Profile(paths)..btNetwork = const BtNetwork(allowNetworkChange: true);
    final requests = <Message>[];
    final desk = FilmDesk(
      paths,
      profile,
      media: RustBt.forTesting((op, body) {
        expect(op, 'btOpen');
        requests.add(body);
        throw const WorkerProblem('已抵达模拟节点连接入口', 'fixture-open');
      }),
    );
    addTearDown(desk.shutdown);
    for (final protect in [true, false]) {
      profile.networkPolicy = protect ? NetworkPolicy.basic : NetworkPolicy.custom;
      final begin = await desk.prepareBtPlayback(_option(_v1), networkRevision: RustBt.networkRevision);
      RustBt.networkChanged();
      await expectLater(
        Future.sync(() => begin().result),
        throwsA(
          isA<WorkerProblem>().having((e) => e.code, 'code', protect ? 'bt-network-changed' : 'fixture-open'),
        ),
      );
    }
    expect(requests.single['allowNetworkChange'], isTrue);
  });

  test('取消尚未就绪的请求只关闭对应会话，成功播放的缓存及关闭命令独立', () async {
    final progress = <Message>[], calls = <String>[];
    final token = 'a' * 48;
    final transfer = RustBt.forTesting((op, body) {
      final key = body['stream'] ?? (calls.isEmpty ? 'pending' : token);
      calls.add('$op/${key == token ? 'play' : 'pending'}');
      return switch (op) {
        'btOpen' => {'stream': key},
        'btStats' => {
          'stream': key,
          'headerReady': key == token,
          if (key == token) 'url': 'http://127.0.0.1:45678/$token/video.mp4',
        },
        'btKeep' || 'btClose' => {},
        _ => throw StateError(op),
      };
    });
    addTearDown(transfer.dispose);
    transfer.events.listen(progress.add);
    final pending = transfer.begin('btOpen', {'probe': false});
    final cancelled = expectLater(
      pending.result,
      throwsA(isA<WorkerProblem>().having((e) => e.code, 'code', 'cancelled')),
    );
    final play = await transfer.call('btOpen', {'probe': false});
    expect(play['stream'], token);
    await pending.cancel();
    await pending.cancel();
    await cancelled;
    expect(transfer.active, isTrue);
    expect(progress.single['request'], pending.id);
    expect(progress.single['event'], 'btProgress');
    await transfer.call('btKeep', {'stream': token});
    await transfer.call('btClose', {'stream': token});
    expect(transfer.active, isFalse);
    expect(calls, [
      'btOpen/pending',
      'btStats/pending',
      'btOpen/play',
      'btStats/play',
      'btClose/pending',
      'btKeep/play',
      'btClose/play',
    ]);
  });

  test('核对回环播放地址、片头和会话，拒绝不匹配的结果', () async {
    final stream = 'a' * 48;
    final other = 'b' * 48;
    final video = 'http://127.0.0.1:45678/$stream/video.mp4';
    final opened = {'stream': stream, 'url': video, 'headerReady': true};
    for (final invalid in [
      {...opened, 'stream': other},
      {...opened, 'headerReady': false},
      {...opened, 'url': video.replaceFirst(stream, other)},
      {...opened, 'url': video.replaceFirst('video.mp4', 'file.mp4')},
      {...opened, 'url': '$video?x=1'},
      {...opened, 'url': video.replaceFirst('127.0.0.1', 'example.invalid')},
      {...opened, 'url': video.replaceFirst('45678', '70000')},
    ]) {
      var closed = false;
      final transfer = RustBt.forTesting((op, body) {
        if (op == 'btOpen') return {'stream': stream};
        if (op == 'btStats') return invalid;
        closed = op == 'btClose' && body['stream'] == stream;
        return {};
      });
      await expectLater(
        transfer.call('btOpen'),
        throwsA(isA<WorkerProblem>().having((e) => e.code, 'code', 'bt-invalid-stream')),
      );
      expect(closed, isTrue);
      await transfer.dispose();
    }
  });

  test('进度与错误保留请求号、限额和片头超时原因，失败时关闭且不缓存', () async {
    for (final limit in [false, true]) {
      final calls = <String>[], events = <Message>[];
      final transfer = RustBt.forTesting((op, body) {
        calls.add(op);
        return switch (op) {
          'btOpen' => {'stream': 's'},
          'btStats' =>
            limit
                ? {'stream': 's', 'probeLimit': true, 'url': 'stale'}
                : {
                    'stream': 's',
                    'verifiedPieces': 2,
                    'stage': 'video',
                    'failure': 'timeout',
                    'failureCode': 'bt-head-timeout',
                  },
          'btClose' => {},
          _ => throw StateError(op),
        };
      });
      transfer.events.listen(events.add);
      final opening = transfer.begin('btOpen', {'probe': limit});
      await expectLater(
        opening.result,
        throwsA(
          isA<WorkerProblem>()
              .having((e) => e.code, 'code', limit ? 'bt-probe-limit' : 'bt-head-timeout')
              .having((e) => e.message, 'message', contains(limit ? '64 MiB' : '已有 2 片通过校验')),
        ),
      );
      await transfer.dispose();
      expect(events.single['request'], opening.id);
      expect(transfer.active, isFalse);
      expect(calls, ['btOpen', 'btStats', 'btClose']);
    }
  });
}
