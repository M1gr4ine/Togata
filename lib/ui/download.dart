import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../desk.dart';
import '../desktop.dart';
import 'theme.dart';

const btDownloadNotice = '将连接 BT 节点，可能公开 IP 并上传分片。';

bool canDownloadSource(MovieSource source) {
  final uri = publicWeb(source.url);
  return uri != null && uri.scheme == 'https' && !uri.path.toLowerCase().endsWith('.mpd');
}

Future<void> showDownloads(BuildContext context, FilmDesk desk, Desktop desktop) => centeredPanel<void>(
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
          const Divider(),
          _DownloadFolder(desk, desktop),
        ],
        footer: downloads.active
            ? OutlinedButton(onPressed: downloads.cancel, child: const Text('取消下载'))
            : null,
      );
    },
  ),
  maxHeight: 350,
);

class _DownloadFolder extends StatefulWidget {
  const _DownloadFolder(this.desk, this.desktop);
  final FilmDesk desk;
  final Desktop desktop;

  @override
  State<_DownloadFolder> createState() => _DownloadFolderState();
}

class _DownloadFolderState extends State<_DownloadFolder> {
  bool busy = false;
  String error = '';

  Future<void> _choose({bool reset = false}) async {
    setState(() {
      busy = true;
      error = '';
    });
    try {
      final path = reset ? null : await widget.desktop.pickDownloadFolder();
      if (!mounted || !reset && path == null) return;
      await widget.desk.setDownloadDirectory(path);
    } on FileSystemException {
      error = '无法保存下载目录，请检查本机资料目录的写入权限。';
    } catch (e) {
      error = errorText(e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final desk = widget.desk;
    final disabled = busy || desk.downloads.active;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Expanded(child: Text('下载目录')),
            if (desk.profile.downloadDirectory != null)
              TextButton(onPressed: disabled ? null : () => _choose(reset: true), child: const Text('恢复默认')),
            TextButton.icon(
              onPressed: disabled ? null : _choose,
              icon: const Icon(Icons.folder_open_rounded, size: 18),
              label: const Text('选择文件夹'),
            ),
          ],
        ),
        SelectableText(desk.downloads.directory, style: TextStyle(color: context.muted)),
        if (error.isNotEmpty) Hint(error, warning: true),
      ],
    );
  }
}
