import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../desk.dart';
import 'theme.dart';

const btDownloadNotice = '下载需要连接 BT 节点，可能公开你的 IP 和上传分片。只下载和分享你有权使用的资源。';

bool canDownloadSource(MovieSource source) {
  final uri = publicWeb(source.url);
  return uri != null && uri.scheme == 'https' && !uri.path.toLowerCase().endsWith('.mpd');
}

Future<void> showDownloads(BuildContext context, FilmDesk desk) => centeredPanel<void>(
  context,
  (ctx) => AnimatedBuilder(
    animation: desk.downloads,
    builder: (context, child) {
      final downloads = desk.downloads;
      return Panel.list(
        '影片下载',
        [
          Text(downloads.status.isEmpty ? '当前没有下载任务。' : downloads.status),
          if (downloads.active) ...[
            const SizedBox(height: 14),
            LinearProgressIndicator(value: downloads.progress),
          ],
          const SizedBox(height: 14),
          const Hint('完成后可在「片库 → 范围 → 本机」离线播放。'),
          SelectableText(p.join(desk.paths.profile, 'downloads')),
        ],
        footer: downloads.active
            ? OutlinedButton(onPressed: downloads.cancel, child: const Text('取消下载'))
            : null,
      );
    },
  ),
  maxHeight: 350,
);
