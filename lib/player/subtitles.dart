import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../environment.dart';
import '../profile.dart';

const _limit = 2 * 1024 * 1024;

String _captionText(Uint8List data) {
  if (data.isEmpty || data.length > _limit || data.contains(0)) {
    throw const FormatException('字幕文件为空、过大或不是文本。');
  }
  final text = utf8.decode(data);
  if (!text.contains('-->')) throw const FormatException('字幕文件缺少时间轴。');
  return text;
}

Future<String> captionSource(Caption track, Paths paths, CatalogFetch fetch, {Uri? relay}) async {
  final url = webUri(track.url);
  if (url == null) throw const FormatException('无效的字幕地址。');
  if (relay != null &&
      url.origin == relay.origin &&
      RegExp(r'^[0-9]+\.vtt$').hasMatch(p.basename(url.path)) &&
      relay.resolve(p.basename(url.path)) == url) {
    // HLS captions belong to a live relay token; never save that address to disk.
    final http = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      final request = await http.getUrl(url);
      request.followRedirects = false;
      final response = await request.close().timeout(const Duration(seconds: 21));
      if (response.statusCode != 200) throw const HttpException('这条 HLS 字幕不可用。');
      final body = BytesBuilder(copy: false);
      await for (final block in response.timeout(const Duration(seconds: 5))) {
        if (body.length + block.length > _limit) throw const FormatException('字幕文件太大。');
        body.add(block);
      }
      return 'memory://${_captionText(body.takeBytes())}';
    } finally {
      http.close(force: true);
    }
  }
  final extension = p.extension(url.path).toLowerCase();
  if (!publicOrigin(url) || !const {'.srt', '.vtt'}.contains(extension)) {
    throw const FormatException('在线字幕只支持公开的 SRT 或 WebVTT。');
  }
  final key = stableId(track.url);
  final file = File(p.join(paths.profile, 'subtitles', '$key$extension'));
  if (!await file.exists()) {
    final data = await fetch(url, _limit).timeout(const Duration(seconds: 9));
    final text = _captionText(data);
    await file.parent.create(recursive: true);
    await atomicWrite(file.path, utf8.encode(text));
  }
  return file.path;
}
