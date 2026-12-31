import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../environment.dart';
import '../player/bt_stats.dart';
import '../profile.dart';
import '../worker.dart';

/// Only a bookmark read from history gets the five-second lead-in. An explicit
/// frame, a retry, and a live switch all carry an already absolute position.
class MobilePlaybackStart {
  MobilePlaybackStart({
    required int positionMs,
    required this.previousMs,
    required int nextSeconds,
    bool saved = false,
    this.crossSource = false,
  }) : unknownLength = nextSeconds <= 0 {
    final seconds = resumeAt(
      positionMs / 1000,
      previousMs / 1000,
      nextSeconds,
      saved: saved,
      crossSource: crossSource,
    );
    targetMs = (seconds * 1000).round();
  }

  late final int targetMs;
  final int previousMs;
  final bool unknownLength, crossSource;

  bool get deferred => targetMs > 0 && previousMs > 0 && unknownLength;
  int get openMs => deferred ? 0 : targetMs;

  bool matches(int actualMs) {
    final compatible = crossSource ? samePlaybackTimeline : sameRendition;
    return actualMs > targetMs && compatible((previousMs / 1000).round(), (actualMs / 1000).round());
  }
}

/// mpv track numbers are local to a file. Android prefixes labels with #id,
/// iOS appends the display order. Never guess between two identically named tracks.
class MobileSubtitleTrack {
  MobileSubtitleTrack(Map track)
    : id = track['id'] as String,
      image = track['image'] == true,
      name = (track['label'] as String)
          .toLowerCase()
          .replaceFirst(RegExp(r'^#\d+\s*·?\s*'), '')
          .replaceFirst(RegExp(r'\s+#\d+$'), '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();

  final String id, name;
  final bool image;

  MobileSubtitleTrack? match(List<Map> tracks) {
    if (name.isEmpty ||
        const {
          '字幕',
          '字幕 · 图片',
          'sub',
          'subtitle',
          'und',
          'srt',
          'subrip',
          'ass',
          'ssa',
          'webvtt',
          'mov_text',
          'hdmv_pgs_subtitle',
          'dvd_subtitle',
          'dvb_subtitle',
          'xsub',
        }.contains(name))
      return null;
    final matches = tracks.map(MobileSubtitleTrack.new).where((t) => t.image == image && t.name == name);
    return matches.length == 1 ? matches.first : null;
  }
}

/// A warm hint contains only a fingerprint and a short deadline. Rust owns and
/// revalidates both the manifest and the peer list, including on a cache miss.
class MobileRecentBt {
  final _recent = <String, DateTime>{};

  // A recent peer manifest may have no outer url-list when WebSeed is enabled later.
  bool canSkipManifest(String? fingerprint, {required bool webSeed}) =>
      !webSeed && _recent[fingerprint]?.isAfter(DateTime.now()) == true;

  Future<void> close(MediaTransport bt, {String? stream, String? fingerprint}) async {
    try {
      if (stream == null || fingerprint == null) return;
      await bt.call('btKeep', {'stream': stream});
    } on WorkerProblem {
      // The worker may have stopped since the last successful status sample.
      return;
    } finally {
      await bt.dispose();
    }
    _recent.remove(fingerprint);
    if (_recent.length >= 8) _recent.remove(_recent.keys.first);
    _recent[fingerprint] = DateTime.now().add(const Duration(minutes: 9));
  }
}

bool mobileBtVerified(MovieSource source, Message state, Message info) {
  final snapshot = BtStats.parse(info);
  final width = state['width'] as int? ?? 0, height = state['height'] as int? ?? 0;
  final ms = state['durationMs'] as int? ?? 0;
  if (source.provider != 'BT' ||
      state['frameReady'] != true ||
      width <= 0 ||
      height <= 0 ||
      ms <= 0 ||
      (state['audioTracks'] as List?)?.isNotEmpty != true ||
      state['buffering'] == true ||
      state['ended'] == true ||
      (state['error'] ?? '') != '' ||
      info['failure'] != null ||
      info['probeLimit'] == true ||
      snapshot.headerReady != true ||
      snapshot.inMetadataStage ||
      snapshot.verifiedPieces == 0)
    return false;
  if (!source.measured) return true;
  return (!source.knownSize || source.tier == videoTier(width, height)) &&
      sameRendition(source.durationSeconds, (ms / 1000).round());
}

String mobileTransferSummary(Message info) {
  String rate(num bytes) => '${(bytes / 1048576).toStringAsFixed(2)} MiB/s';
  final snapshot = BtStats.parse(info);
  return [
    if (snapshot.recovery case final message?) message,
    '${snapshot.peers} 个节点 · ${rate(snapshot.rate)}',
    if (snapshot.webSeedCount > 0) '${snapshot.webSeedCount} 个镜像 · ${rate(snapshot.webSeedRate)}',
  ].join('\n');
}

String mobileTransferDetails(Message info, int durationMs, double speed) {
  String mib(num bytes) => '${(bytes / 1048576).toStringAsFixed(2)} MiB';
  final snapshot = BtStats.parse(info);
  final bytes = info['bytes'] as int? ?? 0;
  final wait = info['waitSeconds'] as num? ?? 0;
  final metadata = info['metadataStats'];
  return [
    BtStats.desktopSummary(info, mib),
    if (metadata is Message) ...[
      if (BtStats.parse(metadata).protocolLine case final line when line.isNotEmpty) '清单连接   ·   $line',
    ],
    if (info['uploaded'] case final int uploaded) '已上传 ${mib(uploaded)}',
    if (bytes > 0 && durationMs > 0) '当前倍速平均需要 ${mib(bytes * speed * 1000 / durationMs)}/s',
    if (wait >= 1)
      [
        '等待分片',
        if (info['pieceBytes'] case final int size) mib(size),
        '  ·   ${wait.toStringAsFixed(1)} 秒',
      ].join(' '),
    if (!snapshot.isHeaderReady && info['peers'] != null && info['rate'] != null) BtStats.mobileStartup(info),
  ].join('\n');
}

/// Only the app's screenshot folder and the name generated by Frame.capture
/// may reach the platform. Reject link substitution and pre-existing files.
Future<void> captureMobileFrame(Paths paths, Frame frame, Future<void> Function(String path) capture) async {
  final file = frame.file(paths);
  final root = await Directory(paths.profile).resolveSymbolicLinks();
  final directory = await Directory(paths.frames).create(recursive: true);
  if (!p.isAbsolute(file.path) ||
      !p.equals(await directory.resolveSymbolicLinks(), p.join(root, 'screenshots')) ||
      await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.notFound) {
    throw const FileSystemException('无法创建留影文件。');
  }
  await capture(file.path);
  if (await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.file ||
      !p.equals(await file.resolveSymbolicLinks(), p.join(root, 'screenshots', frame.name))) {
    throw const FileSystemException('未生成留影文件。');
  }
  final input = await file.open();
  try {
    final length = await input.length();
    if (length < 45 || !listEquals(await input.read(8), const [137, 80, 78, 71, 13, 10, 26, 10])) {
      throw const FormatException('留影文件无效。');
    }
    await input.setPosition(length - 12);
    if (!listEquals(await input.read(12), const [0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])) {
      throw const FormatException('留影文件不完整。');
    }
  } finally {
    await input.close();
  }
}
