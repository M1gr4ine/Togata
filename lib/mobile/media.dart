import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../catalog/catalog.dart';
import '../profile.dart';
import 'ios_relay.dart';

const mobileMedia = MethodChannel('app.togata/media');

extension MobileBtDetails on BtOption {
  String get details => [
    provider,
    if (quality.isNotEmpty) '标称 $quality',
    if (size != null) size!,
    if (seeds != null) '站点报告 $seeds 个做种',
  ].join(' · ');
}

Future<MovieSource> probeMobileSource(MovieSource source, int target) async {
  if (publicWeb(source.url)?.scheme != 'https') throw const FormatException('需要公网 HTTPS 视频。');
  final Map<String, dynamic>? map;
  IosMediaRelay? relay;
  try {
    if (Platform.isIOS) relay = await IosMediaRelay.open(source.url, hls: source.hls);
    map = await mobileMedia
        .invokeMapMethod<String, dynamic>('probe', {'url': relay?.uri.toString() ?? source.url, 'hls': source.hls})
        .timeout(const Duration(seconds: 48));
  } on PlatformException catch (error) {
    if (error.code == 'probe') throw FormatException(error.message!);
    throw const FormatException('线路暂时无法核验。');
  } finally {
    relay?.close();
  }
  final width = map?['width'] as int? ?? 0;
  final height = map?['height'] as int? ?? 0;
  final duration = map?['duration'] as int? ?? 0;
  if (width < 1 || height < 1 || duration < 1) throw const FormatException('视频信息不完整。');
  return source.copyWith(
    width: width,
    height: height,
    measured: true,
    durationSeconds: duration,
    codec: map?['codec'] as String? ?? '',
  );
}

/// Android keeps the old app's SharedPreferences on a signed package upgrade.
/// Import once, on device, using only metadata. Source links must be resolved again.
Future<void> importPrevious(Profile profile, Catalog catalog) async {
  if (!Platform.isAndroid || File(profile.paths.library).existsSync()) return;
  final previous = await mobileMedia.invokeMethod<String>('previous');
  if (previous == null || previous.isEmpty) return;
  final data = jsonDecode(previous) as Map<String, dynamic>;
  for (final key in ['saved', 'recent']) {
    for (final row in (data[key] as List? ?? const []).whereType<Map<String, dynamic>>()) {
      final stub = Film.fromJson(row).copyWith(indexed: true);
      if (stub.id.isEmpty || stub.title.isEmpty) continue;
      final known = catalog.installedFilms.where((f) => f.id == stub.id).firstOrNull;
      final movie = known ?? stub;
      if (key == 'saved') {
        if (!profile.saved(movie)) profile.toggle(movie);
      } else {
        final position = (row['positionMs'] as num? ?? 0) / 1000;
        profile.record(movie, position, movie.durationSeconds.toDouble(), finished: position < 1);
      }
    }
  }
  await profile.save();
}
