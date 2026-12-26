import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Only these fixed messages reach the settings panel. Platform exceptions can
/// contain a full URL, remote response text or an Authorization header.
final class SyncFailure implements Exception {
  const SyncFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

const maxEnvelopeBytes = 2 * 1024 * 1024;
const staleRemote = SyncFailure('另一台设备已更新文件，请重新预览。');
const cancelledSync = SyncFailure('本次同步已取消。');
const oversizedSync = SyncFailure('同步文件超过容量限制，请检查文件或精简想看列表。');

typedef RemoteFile = ({String envelope, String etag});

abstract interface class SyncFile {
  Future<RemoteFile?> read();
  Future<void> write(String envelope, {required String? matching});
  void cancel();
}

final class SyncTarget {
  SyncTarget(String address, {this.user = '', this.password = ''}) {
    final uri = Uri.tryParse(address);
    if (address.length > 2048 ||
        RegExp(r'[\x00-\x20\x7f\\]').hasMatch(address) ||
        uri == null ||
        !uri.isScheme('https') ||
        uri.host.isEmpty ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.hasQuery ||
        uri.path.isEmpty ||
        uri.path.endsWith('/') ||
        uri.pathSegments.any((s) => RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(s))) {
      throw const SyncFailure('请输入完整的 HTTPS 文件地址，不含账号、查询参数或片段。');
    }
    if (user.isEmpty != password.isEmpty ||
        user.length > 256 ||
        password.length > 1024 ||
        user.contains(':') ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(user + password)) {
      throw const SyncFailure('请同时填写用户名与应用密码，或将两项都留空。');
    }
    endpoint = uri;
  }

  late final Uri endpoint;
  final String user, password;
}

/// A single user-selected object, never a directory or a discovery endpoint.
/// The server must implement strong ETags and conditional PUT atomically.
final class HttpsSyncFile implements SyncFile {
  HttpsSyncFile(this.target, {this.timeout = const Duration(seconds: 25)});
  final SyncTarget target;
  final Duration timeout;
  HttpClient? _active;
  bool _cancelled = false;

  @override
  void cancel() {
    _cancelled = true;
    _active?.close(force: true);
  }

  @override
  Future<RemoteFile?> read() => _request(null, null);

  @override
  Future<void> write(String envelope, {required String? matching}) async {
    if (matching != null) _strong(matching);
    await _request(envelope, matching);
  }

  String _strong(String? tag) {
    if (tag == null || tag.length > 256 || !RegExp(r'^"[\x21\x23-\x7e]+"$').hasMatch(tag)) {
      throw const SyncFailure('服务器没有返回有效的强 ETag，无法安全地并发同步。');
    }
    return tag;
  }

  Future<RemoteFile?> _request(String? envelope, String? tag) async {
    if (_cancelled) throw cancelledSync;
    if (_active != null) throw const SyncFailure('已有同步正在进行。');
    final client = _active = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..autoUncompress = false;
    Future<RemoteFile?> send() async {
      final req = await client.openUrl(envelope == null ? 'GET' : 'PUT', target.endpoint);
      if (_cancelled || _active != client) {
        req.abort();
        throw cancelledSync;
      }
      req.followRedirects = false;
      req.headers
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store');
      if (target.user.isNotEmpty) {
        final credentials = utf8.encode(target.user + ':' + target.password);
        req.headers.set(HttpHeaders.authorizationHeader, 'Basic ' + base64Encode(credentials));
      }
      if (envelope != null) {
        final bytes = utf8.encode(envelope);
        if (bytes.isEmpty || bytes.length > maxEnvelopeBytes) throw oversizedSync;
        req.headers
          ..set(tag == null ? HttpHeaders.ifNoneMatchHeader : HttpHeaders.ifMatchHeader, tag ?? '*')
          ..contentType = ContentType.binary;
        req.contentLength = bytes.length;
        req.add(bytes);
      }
      final response = await req.close();
      final code = response.statusCode;
      if (_cancelled) throw cancelledSync;
      if (code >= 300 && code < 400) throw const SyncFailure('同步不跟随重定向，请填写最终文件地址。');
      if (code == 401 || code == 403) throw const SyncFailure('服务器拒绝访问，请检查账号和文件权限。');
      if (code == 409 || code == 412) throw staleRemote;
      if (envelope != null) {
        if (code == 200 || code == 201 || code == 204) return null;
        throw const SyncFailure('未确认文件已保存，请检查目录和写入权限后重新预览。');
      }
      if (code == 404) return null;
      if (code != 200) throw const SyncFailure('读取同步文件失败，请检查文件地址和服务器状态。');
      final etag = _strong(response.headers.value(HttpHeaders.etagHeader));
      if (response.contentLength > maxEnvelopeBytes) throw oversizedSync;
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response) {
        if (bytes.length + chunk.length > maxEnvelopeBytes) throw oversizedSync;
        bytes.add(chunk);
      }
      if (bytes.isEmpty) throw const SyncFailure('服务器文件为空，未覆盖。请改用新的文件名。');
      return (envelope: utf8.decode(bytes.takeBytes()), etag: etag);
    }

    try {
      return await send().timeout(timeout);
    } on SyncFailure {
      rethrow;
    } on TlsException {
      throw const SyncFailure('HTTPS 证书或连接校验失败。');
    } on TimeoutException {
      throw const SyncFailure('同步超时，服务器状态待确认。请联网后重新预览。');
    } catch (_) {
      if (_cancelled) throw cancelledSync;
      throw const SyncFailure('无法完成同步，请检查网络和文件格式后重新预览。');
    } finally {
      _active = null;
      client.close(force: true);
    }
  }
}
