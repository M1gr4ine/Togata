import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'environment.dart';

part 'windows_update_cleanup.dart';

typedef UpdateResponse = ({int status, int? length, String? location, Stream<List<int>> body});
typedef UpdateRequest = Future<UpdateResponse> Function(Uri uri);
typedef UpdateLaunch = Future<void> Function(
  String executable,
  List<String> arguments,
  String workingDirectory,
);

final class UpdateCancelled implements Exception {
  const UpdateCancelled();
  @override
  String toString() => '更新操作已取消。';
}

final class UpdateHttpException extends HttpException {
  const UpdateHttpException(super.message);

  @override
  String toString() => message;
}

const desktopVersion = '3.3.0-beta.3';

sealed class PackageUpdate {
  PackageUpdate(this._assetName, this._maxSize, this.currentVersion, this._requestOverride);

  final String _assetName;
  final int _maxSize;
  final String currentVersion;
  final UpdateRequest? _requestOverride;
  _Release? _release;
  _Operation? _active;

  String get notes => _release?.notes ?? '';
  String get version => _checked.version;
  int get downloadSize => _release?.size ?? 0;
  _Release get _checked => _release ?? (throw StateError('请先检查更新。'));

  Future<String?> check({bool includeBeta = false, bool Function(String)? isSkipped}) async {
    final job = _begin(const Duration(seconds: 30));
    _release = null;
    try {
      final candidate = await _candidate(job, includeBeta);
      if (candidate == null) return null;
      final (tag, assets, notes) = candidate;
      final version = tag.substring(1);
      if (isSkipped?.call(version) == true) return null;
      Map<String, dynamic> asset(String name) {
        final matches = assets
            .whereType<Map<String, dynamic>>()
            .where((row) => row['name'] == name)
            .take(2)
            .toList();
        if (matches.length != 1 ||
            matches.single['state'] != 'uploaded' ||
            matches.single['browser_download_url'] != _assetUri(tag, name).toString()) {
          throw const FormatException('发布文件缺失、重复或地址无效。');
        }
        return matches.single;
      }

      final assetInfo = asset(_assetName), manifest = asset(_sumName);
      final size = assetInfo['size'], manifestSize = manifest['size'];
      if (size is! int ||
          size <= 0 ||
          size > _maxSize ||
          manifestSize is! int ||
          manifestSize <= 0 ||
          manifestSize > 65536) {
        throw const FormatException('发布文件大小无效。');
      }
      final bytes = await _read(job, _assetUri(tag, _sumName), 65536);
      if (bytes.length != manifestSize) throw const FormatException('校验清单长度不符。');
      final lines = const LineSplitter()
          .convert(utf8.decode(bytes))
          .where((line) => line.isNotEmpty)
          .toList();
      final parsed = lines.map(_sumLine.firstMatch).toList();
      if (parsed.any((match) => match == null)) throw const FormatException('校验清单格式无效。');
      final found = parsed.whereType<RegExpMatch>().where((match) => match[2] == _assetName).take(2).toList();
      if (found.length != 1) throw FormatException('$_assetName 校验值缺失或重复。');
      final checksum = found.single[1]!.toLowerCase();
      final digest = assetInfo['digest'];
      if (digest != null && (digest is! String || digest.toLowerCase() != 'sha256:$checksum')) {
        throw const FormatException('发布校验值不一致。');
      }
      job.guard();
      _release = _Release(
        tag,
        version,
        size,
        checksum,
        _assetUri(tag, _assetName),
        notes,
      );
      return version;
    } finally {
      _end(job);
    }
  }

  Future<(String, List<Object?>, String)?> _candidate(_Operation job, bool includeBeta) async {
    final current = currentVersion.split('+').first;
    final currentTag = _releaseTag.firstMatch('v$current');
    final currentBase = currentTag ?? _releaseTag.firstMatch('v${current.split('-').first}');
    if (currentBase == null) throw const FormatException('当前版本号无效。');
    final installed = _versionOrder(currentBase, local: currentTag == null);
    var newest = installed;
    (String, List<Object?>, String)? selected;
    for (final endpoint in includeBeta ? _releasePages : [_latest]) {
      final bytes = await _read(job, endpoint, (includeBeta ? 8 : 1) * 1024 * 1024, api: true);
      final response = jsonDecode(utf8.decode(bytes));
      final rows = switch ((includeBeta, response)) {
        (false, final Object? value) => [value],
        (true, final List<Object?> values) when values.length <= _releasePageSize => values,
        _ => throw const FormatException('发布列表格式无效。'),
      };
      for (final value in rows) {
        if (value is! Map<String, dynamic> || value['draft'] is! bool || value['prerelease'] is! bool) {
          throw const FormatException('发布信息格式无效。');
        }
        final prerelease = value['prerelease'] == true;
        if (value['draft'] == true || (!includeBeta && prerelease)) continue;
        final tag = value['tag_name'];
        if (tag is! String || tag.isEmpty) throw const FormatException('发布版本号无效。');
        final match = _releaseTag.firstMatch(tag);
        if (match == null) {
          if (includeBeta) continue;
          throw const FormatException('发布版本号无效。');
        }
        if ((match[4] != null) != prerelease) {
          throw const FormatException('发布版本号与渠道不符。');
        }
        final order = _versionOrder(match);
        if (!_isNewer(order, installed)) continue;
        final assets = value['assets'];
        if (assets is! List<Object?>) throw const FormatException('缺少发布文件。');
        if (prerelease && !assets.whereType<Map<String, dynamic>>().any((row) => row['name'] == _assetName)) {
          continue;
        }
        if (!_isNewer(order, newest)) continue;
        newest = order;
        final notes = value['body'];
        selected = (tag, assets, notes is String ? notes : '');
      }
      if (!includeBeta || rows.length < _releasePageSize) return selected;
    }
    throw const FormatException('发布列表超过检查范围。');
  }

  Future<void> _receive(
    _Operation job,
    _Release release,
    File archive,
    void Function(int, int) onProgress,
  ) async {
    final downloaded = await _open(job, release.url);
    if (downloaded.length != null && downloaded.length != release.size) {
      await downloaded.body.listen((_) {}).cancel();
      throw const FormatException('更新包长度与发布信息不符。');
    }
    final output = await archive.open(mode: FileMode.write);
    final digest = _LastDigest();
    final verify = sha256.startChunkedConversion(digest);
    var written = 0, lastSent = -100;
    final elapsed = Stopwatch()..start();
    try {
      await for (final bytes in job.stream(downloaded.body)) {
        written += bytes.length;
        if (written > release.size) throw const FormatException('更新包超过声明大小。');
        verify.add(bytes);
        await output.writeFrom(bytes);
        if (elapsed.elapsedMilliseconds - lastSent >= 100 && written < release.size) {
          onProgress(written, release.size);
          lastSent = elapsed.elapsedMilliseconds;
        }
      }
      verify.close();
      if (written != release.size || digest.value.toString() != release.checksum) {
        throw const FormatException('更新包大小或 SHA-256 校验不符。');
      }
      await output.flush();
    } finally {
      await output.close();
    }
    onProgress(written, release.size);
    job.guard();
  }

  void cancel() => _active?.cancel(const UpdateCancelled());

  _Operation _begin(Duration timeout) {
    if (_active != null) throw StateError('已有更新操作在进行。');
    return _active = _Operation(timeout);
  }

  void _end(_Operation job) {
    job.close();
    _active = null;
  }

  Future<Uint8List> _read(_Operation job, Uri uri, int limit, {bool api = false}) async {
    final response = await _open(job, uri, api: api);
    if ((response.length ?? 0) > limit) {
      await response.body.listen((_) {}).cancel();
      throw const FormatException('更新服务返回的内容过大。');
    }
    final data = BytesBuilder(copy: false);
    await for (final bytes in job.stream(response.body)) {
      if (data.length + bytes.length > limit) throw const FormatException('更新服务返回的内容过大。');
      data.add(bytes);
    }
    return data.takeBytes();
  }

  Future<UpdateResponse> _open(_Operation job, Uri uri, {bool api = false}) async {
    for (var hop = 0; hop <= 5; hop++) {
      job.guard();
      if (!_trusted(uri, api)) throw const FormatException('更新地址不是官方 HTTPS 发布源。');
      final transport = _requestOverride;
      final response = await job.wait(transport != null ? transport(uri) : job.get(uri));
      if (const {301, 302, 303, 307, 308}.contains(response.status)) {
        await response.body.listen((_) {}).cancel();
        if (api) throw const FormatException('版本查询服务不允许跳转。');
        final location = response.location;
        if (location == null) throw const FormatException('官方更新跳转缺少地址。');
        uri = uri.resolve(location);
        continue;
      }
      if (response.status != 200) {
        await response.body.listen((_) {}).cancel();
        final service = api ? '版本查询服务' : 'GitHub 发布文件';
        if (response.status == 429) {
          throw UpdateHttpException('$service请求过多 (HTTP 429)，请稍后再试。');
        }
        throw UpdateHttpException('$service请求失败 (HTTP ${response.status})。');
      }
      return response;
    }
    throw const FormatException('更新服务跳转次数过多。');
  }
}

/// Apple builds use the same release metadata and checksum manifest. Installation
/// is handled outside the application, never by the Android or Windows installer.
final class AppleUpdate extends PackageUpdate {
  AppleUpdate(String asset, {required String currentVersion, UpdateRequest? request})
    : super(asset, _maxTotal, currentVersion, request);

  Uri get releasePage => Uri.https('github.com', '/$_repository/releases/tag/${_checked.tag}');
}

final class AndroidUpdate extends PackageUpdate {
  AndroidUpdate(this.apk, {required String currentVersion, UpdateRequest? request})
    : super(p.basename(apk.path), _maxFile, currentVersion, request);

  final File apk;

  // The system may have closed Togata while the user was in installation settings.
  Future<bool> verifiedCache() async {
    final release = _checked;
    final job = _begin(const Duration(minutes: 2));
    try {
      final stat = await apk.stat();
      job.guard();
      if (stat.size != release.size) return false;
      final digest = await sha256.bind(job.stream(apk.openRead())).single;
      job.guard();
      return digest.toString() == release.checksum;
    } finally {
      _end(job);
    }
  }

  Future<void> download(void Function(int, int) onProgress) async {
    final release = _checked;
    final job = _begin(const Duration(minutes: 30));
    final partial = File('${apk.path}.part');
    try {
      await apk.parent.create(recursive: true);
      await _receive(job, release, partial, onProgress);
      await partial.rename(apk.path);
    } catch (_) {
      if (await partial.exists()) await partial.delete();
      rethrow;
    } finally {
      _end(job);
    }
  }
}

final class WindowsUpdate extends PackageUpdate {
  WindowsUpdate(
    this.paths, {
    String currentVersion = desktopVersion,
    UpdateRequest? request,
    UpdateLaunch? start,
    String Function(String executable)? readVersion,
  }) : _start = start ?? _startDetached,
       _readVersion = readVersion ?? _windowsVersion,
       super(_zipName, _maxTotal, currentVersion, request);

  final Paths paths;
  final UpdateLaunch _start;
  final String Function(String executable) _readVersion;
  String? _prepared;

  String? get preparedDirectory => _prepared;

  Future<String> download(void Function(int, int) onProgress) async {
    final release = _checked;
    final job = _begin(const Duration(minutes: 30));
    _prepared = null;
    Directory? temporary;
    try {
      final previous = p.normalize(p.absolute(paths.installation));
      final parent = p.dirname(previous);
      if (parent == previous || !await _regular(parent, FileSystemEntityType.directory)) {
        throw const FileSystemException('更新需要可写且不是链接的上级目录。');
      }
      temporary = await Directory(parent).createTemp('.togata-update-');
      job.marker = p.join(temporary.path, '.cancelled');
      job.guard();
      final archive = File(p.join(temporary.path, 'update.zip'));
      await _receive(job, release, archive, onProgress);
      final staging = p.join(temporary.path, 'installation'), marker = job.marker!, input = archive.path;
      final inspect = _readVersion, expected = release.version;
      await Isolate.run(
        () => extractWindowsBundle(input, staging, expected, marker: marker, inspectVersion: inspect),
      );
      job.guard();
      var destination = p.join(parent, 'Togata-${release.version}');
      if (await FileSystemEntity.type(destination, followLinks: false) != FileSystemEntityType.notFound) {
        // The settings panel may have been closed after a previous download.
        // Reuse only an exact copy of the newly verified archive.
        final prepared = await _findPreparedUpdate(parent, release.version, staging, paths);
        if (prepared != null) {
          job.guard();
          return _prepared = prepared;
        }
        destination = '$destination-${p.basename(temporary.path).substring('.togata-update-'.length)}';
      }
      if (await FileSystemEntity.type(destination, followLinks: false) != FileSystemEntityType.notFound) {
        throw const FileSystemException('新版目录已存在，请重试。');
      }
      final profile = p.isWithin(parent, paths.profile)
          ? p.relative(paths.profile, from: destination)
          : paths.profile;
      await File(p.join(staging, Paths.profileLinkName)).writeAsString(profile, flush: true);
      job.guard();
      await Directory(staging).rename(destination);
      _prepared = destination;
      return destination;
    } finally {
      job.marker = null;
      try {
        if (temporary != null && await temporary.exists()) await temporary.delete(recursive: true);
      } finally {
        _end(job);
      }
    }
  }

  Future<void> launch() async {
    final target = _prepared;
    if (target == null) throw StateError('新版还没有准备好。');
    final old = p.normalize(p.absolute(paths.installation));
    final executable = p.join(target, 'Togata.exe');
    if (p.dirname(target).toLowerCase() != p.dirname(old).toLowerCase() ||
        target.toLowerCase() == old.toLowerCase() ||
        !await _regular(target, FileSystemEntityType.directory) ||
        !await _regular(p.join(target, 'media'), FileSystemEntityType.directory) ||
        !await _regular(p.join(target, 'data'), FileSystemEntityType.directory) ||
        !await _regular(p.join(target, Paths.profileLinkName), FileSystemEntityType.file) ||
        !await _regular(p.join(target, 'data', 'app.so'), FileSystemEntityType.file)) {
      throw const FileSystemException('新版文件已移动或不完整。');
    }
    for (final name in _windowsBinaries) {
      if (!await _regular(p.join(target, name), FileSystemEntityType.file)) {
        throw const FileSystemException('新版文件已移动或不完整。');
      }
    }
    if (await Directory(p.join(target, 'media')).list(followLinks: false).length != 1) {
      throw const FileSystemException('新版传输目录混有其他文件，请重新下载。');
    }
    final next = Paths.fromArgs([], executable: executable);
    if (!next.linkedProfile || !next.sameProfile(paths)) {
      throw const FileSystemException('新版未关联当前资料。请恢复新版的 userdata.path 后再重启。');
    }
    await _start(executable, ['--updated-from', p.basename(old)], target);
  }

  static Future<bool> redirectShortcut(
    Paths paths,
    String previousName, {
    required String desktop,
    required bool confirmed,
  }) async {
    if (!confirmed ||
        !Platform.isWindows ||
        desktop.isEmpty ||
        previousName.isEmpty ||
        !_cleanPath(previousName) ||
        previousName.contains('/'))
      return false;
    final current = p.normalize(p.absolute(paths.installation));
    final parent = p.dirname(current);
    final previous = p.join(parent, previousName);
    final from = p.join(previous, 'Togata.exe'),
        to = p.join(current, 'Togata.exe'),
        shortcut = p.join(desktop, 'Togata.lnk');
    if (current.toLowerCase() == previous.toLowerCase() ||
        !await _regular(current, FileSystemEntityType.directory) ||
        !await _regular(previous, FileSystemEntityType.directory) ||
        !await _regular(from, FileSystemEntityType.file) ||
        !await _regular(to, FileSystemEntityType.file) ||
        !await _regular(shortcut, FileSystemEntityType.file))
      return false;
    return await _shortcutTarget(shortcut, from: from, to: to) != null;
  }

  static Future<String?> _shortcutTarget(String shortcut, {String? from, String? to}) async {
    const script = r'''
$ErrorActionPreference = 'Stop'
$shell = New-Object -ComObject WScript.Shell
$link = $shell.CreateShortcut($env:TOGATA_UPDATE_LINK)
if (!$env:TOGATA_UPDATE_TO) {
  [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
  [Console]::Write($link.TargetPath)
  exit 0
}
if (-not [String]::Equals($link.TargetPath, $env:TOGATA_UPDATE_FROM, 'OrdinalIgnoreCase')) { exit 2 }
$link.TargetPath = $env:TOGATA_UPDATE_TO
$link.WorkingDirectory = [IO.Path]::GetDirectoryName($env:TOGATA_UPDATE_TO)
$link.IconLocation = $env:TOGATA_UPDATE_TO + ',0'
$link.Save()
$saved = $shell.CreateShortcut($env:TOGATA_UPDATE_LINK)
if (-not [String]::Equals($saved.TargetPath, $env:TOGATA_UPDATE_TO, 'OrdinalIgnoreCase')) { exit 3 }
''';
    final encoded = base64Encode(script.codeUnits.expand((unit) => [unit & 255, unit >> 8]).toList());
    final powershell = p.join(
      Platform.environment['SystemRoot']!,
      'System32',
      'WindowsPowerShell',
      'v1.0',
      'powershell.exe',
    );
    final result = await Process.run(
      powershell,
      ['-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', encoded],
      environment: {
        'TOGATA_UPDATE_LINK': shortcut,
        'TOGATA_UPDATE_FROM': from ?? '',
        'TOGATA_UPDATE_TO': to ?? '',
      },
      stdoutEncoding: utf8,
    );
    if (result.exitCode == 2) return null;
    if (result.exitCode != 0) throw const FileSystemException('桌面快捷方式未能同步。');
    return to ?? result.stdout as String;
  }
}

const _zipName = 'Togata-Windows-x64.zip';
const _sumName = 'SHA256SUMS.txt';
const _repository = 'M1gr4ine/Togata';
const _maxTotal = 2 * 1024 * 1024 * 1024;
const _maxFile = 512 * 1024 * 1024;
// Update metadata never follows a user's sync or pairing configuration.
const _releases = 'https://togata-sync.togata.workers.dev/v1/releases';
final _latest = Uri.parse('$_releases/latest');
const _releasePageSize = 100;
final _releasePages = [
  for (var page = 1; page <= 3; page++) Uri.parse('$_releases/$page'),
];
final _releaseTag = RegExp(
  r'^v(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(?:-beta\.([1-9][0-9]{0,8}))?$',
);
final _sumLine = RegExp(r'^([a-fA-F0-9]{64})  ([^\r\n]+)$');

Uri _assetUri(String tag, String name) =>
    Uri.parse('https://github.com/$_repository/releases/download/$tag/$name');

bool _releaseApi(Uri uri) => uri == _latest || _releasePages.contains(uri);

bool _trusted(Uri uri, bool api) =>
    uri.scheme == 'https' &&
    uri.port == 443 &&
    uri.userInfo.isEmpty &&
    !uri.hasFragment &&
    (api
        ? _releaseApi(uri)
        : const {
            'github.com',
            'release-assets.githubusercontent.com',
            'objects.githubusercontent.com',
          }.contains(uri.host));

List<int> _versionOrder(RegExpMatch tag, {bool local = false}) => [
  int.parse(tag[1]!),
  int.parse(tag[2]!),
  int.parse(tag[3]!),
  // Existing local prereleases precede Betas, and the formal release follows all nine-digit Beta numbers.
  if (local) -1 else if (tag[4] case final beta?) int.parse(beta) else 1000000000,
];

bool _isNewer(List<int> next, List<int> current) {
  for (var i = 0; i < next.length; i++) {
    if (next[i] != current[i]) return next[i] > current[i];
  }
  return false;
}

final class _LastDigest implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

final class _Release {
  const _Release(this.tag, this.version, this.size, this.checksum, this.url, this.notes);
  final String tag, version, checksum, notes;
  final int size;
  final Uri url;
}

final class _Operation {
  _Operation(Duration timeout) {
    _deadline = Timer(timeout, () => cancel(TimeoutException('更新服务请求超时。')));
  }

  late final Timer _deadline;
  final _done = Completer<Exception>();
  HttpClient? _client;
  Exception? _failure;
  String? marker;

  void guard() {
    final failure = _failure;
    if (failure != null) throw failure;
  }

  Future<T> wait<T>(Future<T> work) => Future.any([work, _done.future.then<T>((error) => throw error)]);

  Stream<List<int>> stream(Stream<List<int>> feed) async* {
    final reader = StreamIterator(feed);
    try {
      while (await wait(reader.moveNext())) {
        guard();
        yield reader.current;
      }
    } finally {
      await reader.cancel();
    }
  }

  Future<UpdateResponse> get(Uri uri) async {
    final client = _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..autoUncompress = false
      ..userAgent = 'Togata-Updater/3.0';
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    request.headers.set(
      HttpHeaders.acceptHeader,
      _releaseApi(uri) ? 'application/json' : 'application/octet-stream',
    );
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    final response = await request.close();
    return (
      status: response.statusCode,
      length: response.contentLength < 0 ? null : response.contentLength,
      location: response.headers.value(HttpHeaders.locationHeader),
      body: response,
    );
  }

  void cancel(Exception error) {
    if (_done.isCompleted) return;
    _failure = error;
    _done.complete(error);
    _client?.close(force: true);
    final signal = marker;
    if (signal != null) File(signal).createSync();
  }

  void close() {
    _deadline.cancel();
    _client?.close(force: true);
  }
}

// The transport library keeps its FFI path. No other files belong in media/.
const _windowsBinaries = <String>{
  'Togata.exe',
  'flutter_windows.dll',
  'libmpv-2.dll',
  'togata-stream.exe',
  'media/togata_core.dll',
};

const windowsUpdateRequiredFiles = <String>{
  ..._windowsBinaries,
  'data/app.so',
  'data/icudtl.dat',
  'data/flutter_assets/AssetManifest.bin',
  'data/flutter_assets/FontManifest.json',
  'data/flutter_assets/NOTICES.Z',
  'data/flutter_assets/assets/Eri.png',
  'data/flutter_assets/assets/SmileySans-Oblique.ttf',
  'content/CREDITS.md',
  'content/CATALOG-CREDITS.md',
  'content/discover.json',
  'content/series.json',
  'content/site-index.json',
  'content/sources.json',
  'content/fonts/OFL.txt',
  'content/stations/bt-features.json',
  'content/stations/bt-international.json',
  'content/stations/bt-qhd.json',
  'content/stations/bt-russia.json',
  'content/stations/bt-series.json',
  'content/stations/bt-tags.json',
  'content/stations/bt-upgrades.json',
  'content/stations/bt-verified.json',
  'content/stations/quality.json',
  'licenses/Togata-GPL-3.0.txt',
  'licenses/Flutter.txt',
  'licenses/Rust-THIRD-PARTY-NOTICES.txt',
  'licenses/Core-NOTICES.txt',
  'licenses/libmpv/FFmpeg-COPYING.GPLv3.txt',
  'licenses/libmpv/FFmpeg-COPYING.LGPLv3.txt',
  'licenses/libmpv/FFmpeg-LICENSE.md.txt',
  'licenses/libmpv/LGPL-2.1.txt',
  'licenses/libmpv/mpv-Copyright.txt',
  'licenses/libmpv/NOTICE.txt',
};

final _device = RegExp(r'^(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])$', caseSensitive: false);
final _unsafePath = RegExp(r'[\\\x00-\x1f\x7f:*?"<>|]');
const _privatePathParts = {
  '.git',
  '.tools',
  '.vs',
  '.idea',
  'obj',
  '__pycache__',
  'artifacts',
  'outputs',
  'logs',
  'log',
  'cache',
  'profiles',
  'profile',
  'screenshots',
  'captures',
  Paths.portableProfileName,
  Paths.profileLinkName,
  'library.json',
  'library.lock',
  'translation-api.dat',
  '.ssh',
  '.env',
};

bool _cleanPath(String path) =>
    path.isNotEmpty &&
    path.length <= 240 &&
    !_unsafePath.hasMatch(path) &&
    path
        .split('/')
        .every(
          (part) =>
              part.isNotEmpty &&
              part != '.' &&
              part != '..' &&
              !part.endsWith('.') &&
              !part.endsWith(' ') &&
              !_privatePathParts.contains(part.toLowerCase()) &&
              !part.toLowerCase().startsWith('.env.') &&
              !_device.hasMatch(part.split('.').first),
        );

bool _allowedFile(String name) {
  if (windowsUpdateRequiredFiles.contains(name) || name == '使用说明.md') return true;
  final extension = p.posix.extension(name).toLowerCase();
  if (name.startsWith('content/'))
    return const {
      '.jpeg',
      '.jpg',
      '.png',
      '.webp',
      '.json',
      '.vtt',
      '.srt',
      '.ass',
      '.md',
      '.txt',
      '.ttf',
      '.otf',
      '.mp4',
    }.contains(extension);
  if (name.startsWith('data/flutter_assets/'))
    return const {'.bin', '.json', '.txt', '.png', '.ttf', '.otf', '.frag'}.contains(extension) ||
        name.endsWith('/NOTICES.Z');
  return false;
}

void extractWindowsBundle(
  String archive,
  String staging,
  String expected, {
  String? marker,
  String Function(String) inspectVersion = _windowsVersion,
}) {
  void guard() {
    if (marker != null && File(marker).existsSync()) throw const UpdateCancelled();
  }

  guard();
  if (FileSystemEntity.typeSync(staging, followLinks: false) != FileSystemEntityType.notFound) {
    throw const FileSystemException('更新解压需要全新的目录。');
  }
  final input = InputFileStream(archive);
  try {
    final cd = ZipDirectory()..read(input, verify: true);
    if (cd.filePosition < 0 || cd.fileHeaders.isEmpty || cd.fileHeaders.length > 10000)
      throw const FormatException('更新包文件数无效。');
    final entries = <String, ZipFileHeader>{};
    final lowercase = <String>{}, folders = <String, String>{};
    var total = 0;
    for (final header in cd.fileHeaders) {
      guard();
      if (!header.filename.startsWith('Togata/')) throw const FormatException('更新包根目录不正确。');
      final name = header.filename.substring(7);
      final mode = (header.externalFileAttributes >> 16) & 0xf000;
      final windowsFlags = header.externalFileAttributes & 0xffff;
      if (!_cleanPath(name) || !_allowedFile(name) || !lowercase.add(name.toLowerCase())) {
        throw FormatException('更新包路径无效、重复或超范围：$name');
      }
      if ((mode != 0 && mode != 0x8000) ||
          windowsFlags & 0x410 != 0 ||
          header.generalPurposeBitFlag & 1 != 0 ||
          !const {0, 8}.contains(header.compressionMethod) ||
          header.uncompressedSize <= 0 ||
          header.uncompressedSize > _maxFile ||
          header.diskNumberStart != 0 ||
          header.compressedSize <= 0)
        throw const FormatException('更新包包含不支持的文件。');
      total += header.uncompressedSize;
      if (total > _maxTotal) throw const FormatException('更新包解压后过大。');
      entries[name] = header;
      var offset = name.indexOf('/');
      while (offset >= 0) {
        final folder = name.substring(0, offset);
        final key = folder.toLowerCase();
        if (folders.putIfAbsent(key, () => folder) != folder) throw const FormatException('更新包存在目录大小写冲突。');
        offset = name.indexOf('/', offset + 1);
      }
    }
    if (folders.keys.any(lowercase.contains)) throw const FormatException('更新包存在文件和目录冲突。');
    for (final name in windowsUpdateRequiredFiles) {
      if (!entries.containsKey(name)) throw FormatException('更新包缺少必要文件：$name');
    }
    Directory(staging).createSync();
    for (final entry in entries.entries) {
      guard();
      final target = p.normalize(p.join(staging, entry.key));
      if (!p.isWithin(staging, target)) throw const FormatException('更新包路径越界。');
      Directory(p.dirname(target)).createSync(recursive: true);
      final source = entry.value.file!
        ..verify = true
        ..throwOnError = true;
      final output = OutputFileStream(target);
      try {
        source.decompress(output);
      } finally {
        output.closeSync();
      }
      if (output.length != entry.value.uncompressedSize) throw const FormatException('更新包内部文件不完整。');
    }
    guard();
    for (final name in _windowsBinaries) {
      if (!_x64Pe(p.join(staging, name))) throw FormatException('更新包不是 Windows x64：$name');
    }
    if (inspectVersion(p.join(staging, 'Togata.exe')) != expected)
      throw const FormatException('更新包内部版本与发布标签不符。');
  } finally {
    input.closeSync();
  }
}

bool _x64Pe(String path) {
  final file = File(path).openSync();
  try {
    final header = file.readSync(64);
    if (header.length != 64 || header[0] != 0x4d || header[1] != 0x5a) return false;
    final offset = ByteData.sublistView(header).getUint32(60, Endian.little);
    if (offset < 64 || offset + 26 > file.lengthSync()) return false;
    file.setPositionSync(offset);
    final pe = ByteData.sublistView(file.readSync(26));
    return pe.getUint32(0, Endian.little) == 0x4550 &&
        pe.getUint16(4, Endian.little) == 0x8664 &&
        pe.getUint16(24, Endian.little) == 0x20b;
  } finally {
    file.closeSync();
  }
}

final _kernel = DynamicLibrary.open('kernel32.dll');
final _attributes = _kernel.lookupFunction<Uint32 Function(Pointer<Utf16>), int Function(Pointer<Utf16>)>(
  'GetFileAttributesW',
);

Future<bool> _regular(String path, FileSystemEntityType kind) async {
  if (await FileSystemEntity.type(path, followLinks: false) != kind) return false;
  if (!Platform.isWindows) return true;
  final value = path.toNativeUtf16();
  try {
    final flags = _attributes(value);
    return flags != 0xffffffff && flags & 0x400 == 0;
  } finally {
    calloc.free(value);
  }
}

String _windowsVersion(String executable) {
  final lib = DynamicLibrary.open('version.dll');
  final size = lib
      .lookupFunction<
        Uint32 Function(Pointer<Utf16>, Pointer<Uint32>),
        int Function(Pointer<Utf16>, Pointer<Uint32>)
      >('GetFileVersionInfoSizeW');
  final read = lib
      .lookupFunction<
        Int32 Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>),
        int Function(Pointer<Utf16>, int, int, Pointer<Void>)
      >('GetFileVersionInfoW');
  final query = lib
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Utf16>, Pointer<Pointer<Void>>, Pointer<Uint32>),
        int Function(Pointer<Void>, Pointer<Utf16>, Pointer<Pointer<Void>>, Pointer<Uint32>)
      >('VerQueryValueW');
  return using((arena) {
    final filename = executable.toNativeUtf16(allocator: arena);
    final bytes = size(filename, arena<Uint32>());
    if (bytes <= 0 || bytes > 1024 * 1024) throw const FormatException('更新包缺少有效的 Windows 版本资源。');
    final memory = arena<Uint8>(bytes);
    if (read(filename, 0, bytes, memory.cast()) == 0) throw const FormatException('无法读取更新包 Windows 版本资源。');
    final result = arena<Pointer<Void>>(), length = arena<Uint32>();
    bool field(String name) =>
        query(memory.cast(), name.toNativeUtf16(allocator: arena), result, length) != 0;
    if (!field(r'\VarFileInfo\Translation') || length.value < 4) throw const FormatException('更新包缺少版本语言信息。');
    final translation = result.value.cast<Uint16>();
    final language = translation[0].toRadixString(16).padLeft(4, '0'),
        codePage = translation[1].toRadixString(16).padLeft(4, '0');
    if (!field('\\StringFileInfo\\$language$codePage\\ProductVersion') ||
        length.value < 2 ||
        length.value > 128) {
      throw const FormatException('更新包缺少产品版本号。');
    }
    return result.value.cast<Utf16>().toDartString(length: length.value - 1);
  });
}

Future<void> _startDetached(String executable, List<String> arguments, String directory) async {
  await Process.start(executable, arguments, workingDirectory: directory, mode: ProcessStartMode.detached);
}
