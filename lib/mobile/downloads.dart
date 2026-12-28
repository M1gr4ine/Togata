import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../worker.dart';
import 'library.dart';

bool isMobileLocalMovie(MovieSource source) =>
    source.provider != 'BT' && (source.local || source.url.startsWith('imports/'));

Future<void> showMobileDownloadStatus(BuildContext context, MobileLibrary library) {
  final downloads = library.downloads;
  return showDialog<void>(
    context: context,
    builder: (dialog) => ListenableBuilder(
      listenable: downloads,
      builder: (context, _) => AlertDialog(
        title: const Text('影片下载'),
        scrollable: true,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (downloads.status.isNotEmpty) Text(downloads.status),
            if (downloads.active) ...[
              const SizedBox(height: 12),
              LinearProgressIndicator(value: downloads.progress),
            ],
            const SizedBox(height: 12),
            const Text('下载完成后，在「片库 → 范围 → 个人片库」离线播放。'),
          ],
        ),
        actions: [
          if (downloads.active) TextButton(onPressed: downloads.cancel, child: const Text('取消下载')),
          FilledButton(onPressed: () => Navigator.pop(dialog), child: const Text('关闭')),
        ],
      ),
    ),
  );
}

Future<void> startMobileDownload(
  BuildContext context,
  MobileLibrary library,
  Film film,
  MovieSource source, {
  BtOption? version,
}) async {
  final downloads = library.downloads;
  if (downloads.active) return showMobileDownloadStatus(context, library);
  final messages = ScaffoldMessenger.of(context);
  void notice(String text) {
    if (!messages.mounted) return;
    messages
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  final address = library.internalUrl(film, source);
  if (address == null) {
    notice('这条线路已不可用，请重新选择。');
    return;
  }
  if (isMobileLocalMovie(source)) {
    notice('这部影片已经在本机。');
    return;
  }
  final bt = source.provider == 'BT';
  if (bt) {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('确认 BT 下载'),
        scrollable: true,
        content: Text(
          '将下载《${film.title}》的 ${source.label.isEmpty ? '当前 BT 版本' : source.label}。'
          'BT 会连接公开 P2P 网络，其他节点可看到你的 IP，可能上传分片并消耗流量。只下载有权使用和分享的内容。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('开始下载')),
        ],
      ),
    );
    if (accepted != true || !context.mounted) return;
  }

  Uint8List? pickedSeed;
  if (bt && p.isAbsolute(address)) {
    try {
      // The import picker deletes its copy when playback closes.
      pickedSeed = File(address).readAsBytesSync();
    } on FileSystemException {
      notice('无法读取本机种子，请重新打开种子文件。');
      return;
    }
  }
  File? seed;
  Future<Message> torrentRequest() async {
    var input = address;
    Uint8List? metadata;
    if (pickedSeed case final bytes?) {
      final folder = await Directory.systemTemp.createTemp('togata-download-');
      final copy = seed = File(p.join(folder.path, 'source.torrent'));
      await copy.writeAsBytes(bytes);
      input = copy.path;
    } else if (version case final option? when option.hasManifest) {
      final catalog = await library.torrents();
      try {
        metadata = await catalog.manifest(option).timeout(const Duration(seconds: 4));
      } on IOException catch (error) {
        library.paths.log('bt download manifest ${error.runtimeType}; using peer metadata');
      } on TimeoutException {
        library.paths.log('bt download manifest timeout; using peer metadata');
      }
    }
    return {
      ...library.profile.btNetwork.playback(input, version),
      'folder': library.btCache,
      'directory': version?.fromDirectory ?? false,
      if (metadata != null) 'metadata': base64Encode(metadata),
    };
  }

  String result;
  var cleanupFailed = false;
  try {
    final job = downloads.start(
      film,
      source.copyWith(url: address, hls: source.hls),
      mode: bt ? 'system' : library.net.mediaRoute(address, source.hls),
      torrentRequest: bt ? torrentRequest : null,
    );
    if (downloads.active) notice('正在下载《${film.title}》');
    result = await job;
  } finally {
    if (seed case final copy?) {
      try {
        if (await copy.exists()) await copy.delete();
        await copy.parent.delete();
      } on FileSystemException {
        cleanupFailed = true;
      }
    }
  }
  notice(cleanupFailed ? '$result\n临时种子文件未能清理。' : result);
}
