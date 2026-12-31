import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ChangeNotifier;
import 'package:path/path.dart' as p;

import 'catalog/catalog.dart';
import 'catalog/protection.dart';
import 'download_hls.dart';
import 'player/bt_protection.dart';
import 'player/bt_stats.dart';
import 'transport.dart';
import 'worker.dart';

// The desktop relay accepts only these explicit HLS targets.
const downloadTiers = {720, 1080, 1440, 2160};

/// One independent reader per profile. Neither seeking nor closing a player
/// should cancel the HTTP body that is being saved.
class MovieDownloads extends ChangeNotifier {
  MovieDownloads(
    this.profile, {
    required this.mobile,
    required this.add,
    this.desktopDirectory,
    this.policy,
    this.onBlocked,
    this.openRelay = RustRelay.open,
    this.createBt = RustBt.new,
  });

  final String profile;
  final bool mobile;
  final String? Function()? desktopDirectory;
  String get directory =>
      mobile ? p.join(profile, 'imports') : desktopDirectory?.call() ?? p.join(profile, 'downloads');
  final Future<void> Function(Film film) add;
  final NetworkPolicy Function()? policy;
  final void Function(ProtectionEvent)? onBlocked;
  final RustRelay Function(
    String, {
    required bool hls,
    required bool vodOnly,
    required String mode,
    NetworkPolicy? policy,
    void Function(ProtectionEvent)? onBlocked,
  })
  openRelay;
  final MediaTransport Function() createBt;

  Future<String>? _task;
  WorkerCall? _opening;
  Completer<int?>? _hlsChoiceCancelled;
  late HttpClient _client;
  bool _cancelled = false;
  bool _saving = false;
  bool _bt = false;
  bool get active => _task != null;
  bool get torrent => active && _bt;
  double? progress;
  String status = '';

  Future<String> start(
    Film film,
    MovieSource source, {
    required String mode,
    Future<Message> Function()? torrentRequest,
    MediaTransport? streams,
    Future<int?> Function(List<HlsDownloadVariant>)? chooseHls,
  }) {
    if (active) return Future.value('已有影片正在下载，请先完成或取消。');
    _bt = torrentRequest != null;
    if (!_bt && (source.local || source.url.startsWith('imports/'))) return Future.value('影片已在本机。');
    _client = HttpClient()
      ..autoUncompress = false
      ..findProxy = (_) => 'DIRECT';
    _cancelled = false;
    _saving = false;
    progress = null;
    status = '正在准备下载《${film.title}》';
    final job = _task = _run(film, source, mode, torrentRequest, streams, chooseHls);
    notifyListeners();
    return job;
  }

  Future<void> cancel() async {
    final job = _task;
    if (job == null) return;
    if (!_saving && !_cancelled) {
      _cancelled = true;
      _client.close(force: true);
      _hlsChoiceCancelled?.complete(null);
      await _opening?.cancel();
    }
    await job;
  }

  void _checkCancelled() {
    if (_cancelled) throw _downloadCancelled;
  }

  Future<int> _chooseHls(
    Future<int?> Function(List<HlsDownloadVariant>) choose,
    List<HlsDownloadVariant> variants,
  ) async {
    _checkCancelled();
    final cancelled = _hlsChoiceCancelled = Completer<int?>();
    try {
      final selected = await Future.any([choose(variants), cancelled.future]);
      if (selected == null) {
        _cancelled = true;
        throw _downloadCancelled;
      }
      _checkCancelled();
      return selected;
    } finally {
      _hlsChoiceCancelled = null;
    }
  }

  Future<String> _run(
    Film film,
    MovieSource source,
    String mode,
    Future<Message> Function()? torrentRequest,
    MediaTransport? streams,
    Future<int?> Function(List<HlsDownloadVariant>)? chooseHls,
  ) async {
    final networkRevision = RustBt.networkRevision;
    try {
      final folder = Directory(directory);
      await folder.create(recursive: true);
      if (await FileSystemEntity.type(folder.path, followLinks: false) != FileSystemEntityType.directory) {
        throw const FormatException('下载目录不能是链接。');
      }
      final random = Random.secure();
      final key = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
      var file = await File(p.join(folder.path, '.$key.part')).create(exclusive: true);
      try {
        _checkCancelled();
        final saved = await _transfer(
          file,
          film,
          source,
          mode,
          torrentRequest,
          streams,
          chooseHls,
          networkRevision,
        );
        source = saved.source;
        _checkCancelled();
        // Once publishing starts, the file and its library entry must commit together.
        _saving = true;
        final title = trimLength(film.title.replaceAll(_unsafeName, '_').trim(), 56);
        final name = mobile ? key : '$title - ${key.substring(0, 8)}';
        final path = p.join(folder.path, '$name${saved.extension}');
        if (await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.notFound) {
          throw const FormatException('已有同名文件，请重新下载。');
        }
        file = await file.rename(path);
        final ref = mobile ? 'imports/${p.basename(path)}' : path;
        final local = MovieSource(
          url: ref,
          label: '已下载',
          bytes: saved.bytes,
          width: source.width,
          height: source.height,
          measured: source.measured,
          durationSeconds: source.durationSeconds,
          codec: source.codec,
          audioCodec: source.audioCodec,
        );
        await add(
          Film(
            id: 'personal:${stableId(mobile ? ref : ref.toUpperCase())}',
            title: film.title,
            originalTitle: film.originalTitle,
            year: film.year,
            director: film.director,
            genres: film.genres,
            durationSeconds: source.durationSeconds > 0 ? source.durationSeconds : film.durationSeconds,
            personal: true,
            origin: 'Personal',
            sources: [local],
          ),
        );
        progress = 1;
        status = mobile ? '《${film.title}》已下载到个人片库。' : '已下载到本机片库：$path';
      } catch (_) {
        await file.delete();
        rethrow;
      }
    } catch (error) {
      if (error is WorkerProblem && error.code == BtStats.networkChangedCode) {
        onBlocked?.call(ProtectionEvent.networkChanged);
      }
      final reason = switch (error) {
        FormatException(:final message) => message,
        WorkerProblem(:final message) => message,
        FileSystemException() => '无法保存影片，请检查剩余空间和目录权限。',
        TimeoutException() => '读取片源超时。',
        IOException() => '影片传输中断，请检查网络或更换线路。',
        _ => '无法保存影片，请检查片库与播放组件。',
      };
      status = _cancelled ? '已取消下载《${film.title}》。' : '《${film.title}》下载失败：$reason';
      progress = null;
    } finally {
      _client.close(force: true);
      _task = null;
      notifyListeners();
    }
    return status;
  }

  Future<({String extension, int bytes, MovieSource source})> _transfer(
    File file,
    Film film,
    MovieSource source,
    String mode,
    Future<Message> Function()? torrentRequest,
    MediaTransport? streams,
    Future<int?> Function(List<HlsDownloadVariant>)? chooseHls,
    int networkRevision,
  ) async {
    MediaTransport? bt;
    RustRelay? relay;
    String? handle, btStream;
    try {
      late final Uri root;
      int? expected;
      if (torrentRequest != null) {
        void checkProtection() {
          if (policy?.call().btUnavailable case final reason?) {
            onBlocked?.call(ProtectionEvent.btRestricted);
            throw WorkerProblem(reason);
          }
        }

        checkProtection();
        final body = await torrentRequest();
        _checkCancelled();
        checkProtection();
        RustBt.checkNetwork(networkRevision, allowNetworkChange: body['allowNetworkChange'] == true);
        bt = createBt();
        _opening = bt.begin('btOpen', body);
        final reply = await _opening!.result;
        btStream = reply['stream'];
        root = Uri.parse(reply['url']);
        expected = reply['bytes'] as int;
      } else if (source.hls && streams != null) {
        _opening = streams.begin('open', {
          'url': source.url,
          'kind': 'hls',
          'target': downloadTiers.contains(source.targetHeight) ? source.targetHeight : 0,
          'mode': mode,
          ...?policy?.call().mediaOptions,
        });
        final reply = await _opening!.result;
        handle = reply['stream'];
        final duration = (reply['seconds'] as num).round();
        if (!film.personal &&
            (!sameCut(film.durationSeconds, duration) || !sameRendition(source.durationSeconds, duration))) {
          throw const FormatException('这条线路的片长已变化，请重新选择版本。');
        }
        if (source.targetHeight > 0 &&
            (reply['measured'] != true ||
                videoTier(reply['width'], reply['height']) != source.targetHeight)) {
          throw const FormatException('无法核实所选画质，请重新选择下载版本。');
        }
        if (reply['measured'] == true) {
          source = source.copyWith(
            width: reply['width'],
            height: reply['height'],
            measured: true,
            codec: reply['codec'],
            durationSeconds: duration,
          );
        }
        root = Uri.parse(reply['url']);
      } else {
        relay = openRelay(
          source.url,
          hls: source.hls,
          vodOnly: true,
          mode: mode,
          policy: policy?.call(),
          onBlocked: onBlocked,
        );
        root = relay.uri;
      }
      _opening = null;
      _checkCancelled();
      if (!_endpoint.hasMatch(root.toString()) || root.port < 1024 || root.port > 65535) {
        throw const FormatException('影片下载地址核验失败。');
      }
      final plan = source.hls
          ? await planHlsDownload(
              root,
              source,
              _playlist,
              chooseVariant: chooseHls == null
                  ? null
                  : (variants) async {
                      final selected = await _chooseHls(chooseHls, variants);
                      source = source.copyWith(
                        width: 0,
                        height: 0,
                        measured: false,
                        durationSeconds: 0,
                        codec: '',
                        audioCodec: '',
                      );
                      return selected;
                    },
            )
          : (extension: '', parts: [root]);
      final output = await file.open(mode: FileMode.write);
      var extension = plan.extension;
      var bytes = 0;
      final refresh = Stopwatch()..start();
      try {
        for (final (index, uri) in plan.parts.indexed) {
          final response = await _get(uri);
          final size = response.contentLength;
          if (expected != null && size != expected) throw const FormatException('BT 正片大小不符。');
          if (mobile && bytes + size > (16 << 30)) throw const FormatException('手机单个影片不能超过 16 GiB。');
          final head = BytesBuilder(copy: false);
          var received = 0;
          await for (final chunk in response.timeout(_timeout)) {
            _checkCancelled();
            if (head.length < 512) {
              head.add(chunk.length > 512 ? chunk.sublist(0, 512) : chunk);
              if (head.length >= min(512, size)) {
                extension = _videoType(head.toBytes(), uri, plan.extension, index);
              }
            }
            await output.writeFrom(chunk);
            received += chunk.length;
            bytes += chunk.length;
            if (progress == null || refresh.elapsedMilliseconds >= 180) {
              progress = (index + received / size) / plan.parts.length;
              status =
                  '正在下载《${film.title}》 · ${(progress! * 100).floor()}% · ${(bytes / 1048576).toStringAsFixed(1)} MiB';
              refresh.reset();
              notifyListeners();
            }
          }
          if (received != size) throw const FormatException('影片传输不完整。');
        }
        await output.flush();
      } finally {
        await output.close();
      }
      return (extension: extension, bytes: bytes, source: source);
    } on Exception {
      if (!_cancelled &&
          bt is RustBt &&
          btStream != null &&
          bt.activeFailure(btStream)?.code == BtStats.networkChangedCode) {
        throw const WorkerProblem('网络已变化，BT 下载已停止。请确认网络后重新下载。', BtStats.networkChangedCode);
      }
      rethrow;
    } finally {
      _opening = null;
      relay?.close();
      await bt?.dispose();
      if (handle != null) await streams!.call('close', {'stream': handle});
    }
  }

  Future<HttpClientResponse> _get(Uri uri) async {
    _checkCancelled();
    final request = await _client.getUrl(uri);
    request.followRedirects = false;
    final response = await request.close().timeout(_timeout);
    if (response.statusCode != HttpStatus.ok) throw const FormatException('无法读取影片，请换一条线路。');
    // The relay uses connection-close framing when the origin omits its length.
    // With that framing an upstream failure looks just like a successful EOF.
    if (response.contentLength <= 0) throw const FormatException('无法核对影片大小，请换一条线路。');
    return response;
  }

  Future<String> _playlist(Uri uri) async {
    final response = await _get(uri);
    if (response.contentLength > 4 * 1024 * 1024) throw const FormatException('HLS 清单过大。');
    return utf8.decoder.bind(response.timeout(_timeout)).join();
  }
}

const _timeout = Duration(seconds: 90);
const _downloadCancelled = WorkerProblem('下载已取消。', 'cancelled');
final _unsafeName = RegExp(r'[<>:"/\\|?*\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]');
final _endpoint = RegExp(
  r'^http://127\.0\.0\.1:[1-9]\d{3,4}/[a-f0-9]{48}/(?:index\.m3u8|0(?:\.[a-z0-9]{1,8})?|video\.[a-z0-9]{1,8})$',
);

// Infer the container from the media itself, not an untrusted URL suffix.
// A nominally successful response can still be an error page or a playlist.
String _videoType(Uint8List bytes, Uri uri, String hls, int index) {
  const invalid = FormatException('下载内容不是可保存的视频。');
  if (bytes.length < 12) throw invalid;
  final box = String.fromCharCodes(bytes, 4, 8);
  if (hls == '.mp4' && index > 0) {
    if (!const {'styp', 'sidx', 'moof', 'emsg', 'prft'}.contains(box)) throw invalid;
    return '.mp4';
  }
  if (bytes.length > 376 && bytes[0] == 0x47 && bytes[188] == 0x47 && bytes[376] == 0x47) {
    if (hls == '.mp4') throw invalid;
    return '.ts';
  }
  if (hls == '.ts') throw invalid;
  if (box == 'ftyp') {
    final ext = p.posix.extension(uri.path);
    return const {'.mov', '.m4v'}.contains(ext) ? ext : '.mp4';
  }
  if (hls.isNotEmpty) throw invalid;
  if (bytes[0] == 0x1a && bytes[1] == 0x45 && bytes[2] == 0xdf && bytes[3] == 0xa3) {
    return uri.path.endsWith('.webm') ? '.webm' : '.mkv';
  }
  if (bytes.length > 388 && bytes[4] == 0x47 && bytes[196] == 0x47 && bytes[388] == 0x47) return '.m2ts';
  final tag = String.fromCharCodes(bytes, 0, 4);
  if (tag == 'RIFF' && String.fromCharCodes(bytes, 8, 12) == 'AVI ') return '.avi';
  if (tag == 'OggS') return '.ogv';
  if (tag == 'FLV\x01') return '.flv';
  if (box == 'moov' || box == 'wide' || box == 'mdat') return '.mov';
  if (tag == '\x00\x00\x01\xba') return '.mpg';
  if (tag == '\x30\x26\xb2\x75') return '.wmv';
  throw invalid;
}
