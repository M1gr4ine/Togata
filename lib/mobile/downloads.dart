import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../download_hls.dart' show HlsDownloadVariant;
import '../player/bt_protection.dart';
import '../ui/theme.dart';
import '../worker.dart';
import 'library.dart';
import 'media.dart' show MobileBtDetails;

bool isMobileLocalMovie(MovieSource source) =>
    source.provider != 'BT' && (source.local || source.url.startsWith('imports/'));

typedef MobileDownloadChoice = ({MovieSource source, BtOption? version});

Widget _downloadSheet(BuildContext context, String title, List<Widget> rows) => SafeArea(
  top: false,
  child: Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(18, 0, 8, 8),
        child: Row(
          children: [
            Expanded(child: Text(title, style: headline(20))),
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          ],
        ),
      ),
      Flexible(
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(16, 0, 16, 12), children: rows),
      ),
    ],
  ),
);

Widget mobileDownloadVersions(
  BuildContext sheet, {
  required List<MovieSource> sources,
  required List<BtOption> versions,
  required String onlineStatus,
  required String btStatus,
  required bool looking,
  required bool btLooking,
  required bool hasSites,
  VoidCallback? findOnline,
  VoidCallback? findBt,
}) {
  void choose(MovieSource source, [BtOption? version]) =>
      Navigator.pop<MobileDownloadChoice>(sheet, (source: source, version: version));

  return _downloadSheet(sheet, '选择下载版本', [
    if (looking || btLooking) const LinearProgressIndicator(minHeight: 2),
    if (onlineStatus.isNotEmpty) Hint(onlineStatus),
    for (final (index, source) in sources.indexed)
      ActionRow(
        sentence([
          source.hls ? 'HLS' : (source.quality.isEmpty ? '原片' : source.quality),
          source.label.isNotEmpty ? source.label : '线路 ${index + 1}',
        ]),
        detail: sentence([
          if (source.hls && source.knownSize) '实测 ${source.quality}',
          if (!source.hls && source.knownSize) '${source.width} × ${source.height}',
          if (source.bytes > 0) readableBytes(source.bytes),
          publicWeb(source.url)?.host ?? '',
          if (source.hls) '有多档时可选画质',
        ]),
        icon: Icons.download_outlined,
        onTap: () => choose(source),
      ),
    if (findOnline != null && !looking)
      TextButton.icon(
        onPressed: findOnline,
        icon: const Icon(Icons.search_rounded),
        label: Text(
          !hasSites
              ? '选择在线片源'
              : sources.isEmpty
              ? '重新查找在线线路'
              : '查找更多线路',
        ),
      ),
    if (btStatus.isNotEmpty) Hint(btStatus),
    if (findBt != null && !btLooking && versions.isEmpty)
      ActionRow('选择 BT 下载版本', icon: Icons.video_library_outlined, onTap: findBt),
    for (final option in versions)
      ActionRow(
        option.name,
        detail: option.details,
        icon: Icons.download_outlined,
        onTap: () => choose(
          MovieSource(provider: 'BT', url: option.magnet, label: option.name, tier: option.tier),
          option,
        ),
      ),
  ]);
}

Future<int?> _chooseDownloadQuality(BuildContext context, List<HlsDownloadVariant> variants) async {
  if (!context.mounted || ModalRoute.isCurrentOf(context) != true) return null;
  return showModalBottomSheet<int>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    builder: (sheet) => _downloadSheet(sheet, '选择下载画质', [
      for (final (index, variant) in variants.indexed)
        ActionRow(
          variant.height > 0
              ? '标称 ${qualityName(videoTier(variant.width, variant.height))}'
              : '版本 ${index + 1}',
          detail: sentence([
            if (variant.height > 0) '${variant.width} × ${variant.height}',
            '${(variant.bandwidth / 1000000).toStringAsFixed(2)} Mbps',
          ]),
          icon: Icons.download_outlined,
          onTap: () => Navigator.pop(sheet, index),
        ),
    ]),
  );
}

Future<void> showMobileDownloadStatus(BuildContext context, MobileLibrary library) {
  final downloads = library.downloads;
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .8),
    backgroundColor: context.panel,
    builder: (dialog) => ListenableBuilder(
      listenable: downloads,
      builder: (context, _) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('影片下载', style: headline(22)),
              const SizedBox(height: 14),
              Text(downloads.status.isEmpty ? '当前没有下载任务。' : downloads.status),
              if (downloads.active) ...[
                const SizedBox(height: 12),
                LinearProgressIndicator(value: downloads.progress, minHeight: 3),
              ],
              const SizedBox(height: 16),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 12,
                children: [
                  if (downloads.active) TextButton(onPressed: downloads.cancel, child: const Text('取消下载')),
                  TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('关闭')),
                ],
              ),
            ],
          ),
        ),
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
  bool chooseQuality = false,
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
    if (library.profile.btRestriction() case final reason?) return notice(reason);
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('确认 BT 下载'),
        scrollable: true,
        content: Text('将连接 BT 节点下载《${film.title}》，可能公开 IP 并上传分片。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('开始下载')),
        ],
      ),
    );
    if (accepted != true || !context.mounted) return;
    if (library.profile.btRestriction() case final reason?) return notice(reason);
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
      library.profile.requireBtAllowed();
      try {
        metadata = await catalog.manifest(option).timeout(const Duration(seconds: 4));
      } on IOException catch (error) {
        library.paths.log('bt download manifest ${error.runtimeType}; using peer metadata');
      } on TimeoutException {
        library.paths.log('bt download manifest timeout; using peer metadata');
      }
    }
    return {
      ...library.profile.effectiveBtNetwork.playback(input, version),
      'folder': library.btCache,
      'directory': version?.fromDirectory ?? false,
      if (metadata != null) 'metadata': base64Encode(metadata),
    };
  }

  String result;
  var cleanupFailed = false;
  try {
    if (library.profile.changingNetwork) return notice(savingNetworkNotice);
    final job = downloads.start(
      film,
      source.copyWith(url: address, hls: source.hls),
      mode: bt ? 'system' : library.net.mediaRoute(address, source.hls),
      torrentRequest: bt ? torrentRequest : null,
      chooseHls: chooseQuality && source.hls ? (variants) => _chooseDownloadQuality(context, variants) : null,
    );
    if (downloads.active) notice(downloads.status);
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
