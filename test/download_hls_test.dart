import 'package:flutter_test/flutter_test.dart';
import 'package:togata/catalog/models.dart';
import 'package:togata/download_hls.dart';

const _relay = 'http://127.0.0.1:8123/0123456789abcdef0123456789abcdef0123456789abcdef';
final _root = Uri.parse('$_relay/0.m3u8');

const _ts = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-PLAYLIST-TYPE:VOD
#EXT-X-TARGETDURATION:4
#EXT-X-MEDIA-SEQUENCE:0
#EXTINF:4.0,
0.ts
#EXTINF:2.0,
1.ts
#EXT-X-ENDLIST
''';

void main() {
  test('桌面点播按清单顺序保存 TS 分片', () async {
    final result = await planHlsDownload(_root, MovieSource(), (_) async => _ts);
    expect(result.extension, '.ts');
    expect(result.parts, [Uri.parse('$_relay/0.ts'), Uri.parse('$_relay/1.ts')]);
  });

  test('手机 fMP4 下载只取一次初始化分片，保留分片顺序', () async {
    final result = await planHlsDownload(
      _root,
      MovieSource(),
      (_) async =>
          '''
#EXTM3U
#EXT-X-TARGETDURATION:4
#EXT-X-MAP:URI="$_relay/1.mp4"
#EXTINF:3.0,
$_relay/2.m4s
#EXT-X-MAP:URI="$_relay/1.mp4"
#EXTINF:4.0,
$_relay/3.m4s
#EXT-X-ENDLIST
''',
    );
    expect(result.extension, '.mp4');
    expect(result.parts, ['1.mp4', '2.m4s', '3.m4s'].map((name) => Uri.parse('$_relay/$name')));
  });

  test('总清单在当前实测、目标档位和自动模式下选择对应画质', () async {
    for (final (source, chosen) in [
      (MovieSource(width: 1920, height: 800, measured: true, targetHeight: 720), '2.m3u8'),
      (MovieSource(targetHeight: 720), '1.m3u8'),
      (MovieSource(), '3.m3u8'),
    ]) {
      final called = <Uri>[];
      await planHlsDownload(_root, source, (uri) async {
        called.add(uri);
        return uri == _root
            ? '''
#EXTM3U
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="captions",NAME="中文,完整",URI="$_relay/4.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=1280x720
$_relay/1.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1600000,RESOLUTION=1920x800,CODECS="avc1.4d401f,mp4a.40.2"
$_relay/2.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1800000,RESOLUTION=1920x1080,SUBTITLES="captions"
$_relay/3.m3u8
'''
            : _ts;
      });
      expect(called, [_root, Uri.parse('$_relay/$chosen')]);
    }
  });

  test('目标画质只有外置音轨时不退档保存，自动模式选有内封音轨的版本', () async {
    Future<String> read(Uri uri) async => uri == _root
        ? '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="separate",NAME="声音",URI="$_relay/3.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=1800000,RESOLUTION=1920x1080,AUDIO="separate"
$_relay/1.m3u8
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="in-band",NAME="声音"
#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720,AUDIO="in-band"
$_relay/2.m3u8
'''
        : _ts.replaceFirst('0.ts', '8.ts');
    await expectLater(planHlsDownload(_root, MovieSource(targetHeight: 1080), read), throwsFormatException);
    await expectLater(planHlsDownload(_root, MovieSource(targetHeight: 2160), read), throwsFormatException);
    final result = await planHlsDownload(_root, MovieSource(), (uri) {
      expect(uri, anyOf(_root, Uri.parse('$_relay/2.m3u8')));
      return read(uri);
    });
    expect(result.parts.first, Uri.parse('$_relay/8.ts'));
  });

  test('拒绝不完整的点播、加密、分片断裂及带外引用', () async {
    for (final body in [
      _ts.replaceFirst('#EXT-X-ENDLIST', ''),
      _ts.replaceFirst('0.ts', '#EXT-X-KEY:METHOD=AES-128,URI="$_relay/5.key"\n0.ts'),
      _ts.replaceFirst('#EXTINF:2.0,', '#EXT-X-DISCONTINUITY\n#EXTINF:2.0,'),
      _ts.replaceFirst('0.ts', '#EXT-X-BYTERANGE:8@0\n0.ts'),
      _ts.replaceFirst('0.ts', '$_relay/0.ts?access=hidden'),
      _ts.replaceFirst('0.ts', '$_relay/../other/0.ts'),
      _ts.replaceFirst('0.ts', 'https://upstream.invalid/0.ts'),
      _ts.replaceFirst('0.ts', '#EXT-X-MAP:URI="2.mp4",BYTERANGE="8@0"\n0.ts'),
      _ts.replaceFirst('#EXTINF:2.0,', '#EXT-X-MAP:URI="3.mp4"\n#EXTINF:2.0,'),
    ]) {
      await expectLater(planHlsDownload(_root, MovieSource(), (_) async => body), throwsFormatException);
    }
  });
}
