import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../transport.dart' show RustRelay;
import 'domain_rules.dart';
import 'models.dart';
import 'protection.dart';
import 'site_covers.dart';
import 'source_blocklist.dart';
import 'windows_proxy.dart';

typedef WebResponse = ({int status, Map<String, String> headers, Uint8List bytes});
typedef WebTransport = Future<WebResponse> Function(Uri uri, bool direct, int limit);

// Thrown only when a connection fails before an HTTP request can be sent.
final class UnsentConnectionException implements Exception {
  const UnsentConnectionException(this.cause);
  final Exception cause;
  @override
  String toString() => cause.toString();
}

final class CatalogHttpException extends HttpException {
  const CatalogHttpException(this.statusCode, String message, {super.uri}) : super(message);
  final int statusCode;
}

// Only these messages are safe to show without exposing a URL or an address.
final class CatalogConnectionException extends SocketException {
  const CatalogConnectionException(super.message, {super.osError});
}

// A direct attempt cannot use a synthetic answer. The system may still have
// a VPN route even when its HTTP proxy selector returns DIRECT.
final class _DirectFakeIp extends HttpException {
  const _DirectFakeIp() : super('直连无法使用 Fake-IP，请在「网络加速」将对应线路改为「跟随系统」。');
}

final _unsafeReference = RegExp(r'[\s\\#\x00-\x1f\x7f-\x9f]|\{\$|%(?:[01][\da-f]|7f)', caseSensitive: false);
final _authority = RegExp(r'^(?:https?:)?//([^/?]*)', caseSensitive: false);
final _domain = RegExp(r'^[a-z0-9_-]+(?:\.[a-z0-9_-]+)+$', caseSensitive: false);
final _numericSuffix = RegExp(r'\.(?:[0-9]+|0x[0-9a-f]*)$', caseSensitive: false);

String _blockedSourceHint({required bool mixedDns}) => switch (mixedDns) {
  true => '域名同时解析出非公网地址，已拦截访问，请换线或检查网络与 DNS 设置。',
  false => '该来源的目标地址不安全，已拦截访问，请换线或核对片源地址。',
};

String _dnsName(String host) => host.endsWith('.') ? host.substring(0, host.length - 1) : host;

InternetAddress _unmap(InternetAddress address) {
  if (address.type != InternetAddressType.IPv6) return address;
  final bytes = address.rawAddress;
  if (bytes[10] != 255 || bytes[11] != 255 || bytes.take(10).any((byte) => byte != 0)) return address;
  return InternetAddress.fromRawAddress(bytes.sublist(12));
}

bool publicAddress(InternetAddress address) {
  final bytes = _unmap(address).rawAddress;
  if (bytes.length == 16) {
    final first = bytes[0] << 8 | bytes[1], second = bytes[2] << 8 | bytes[3];
    return first >= 0x2000 &&
        first < 0x3fff &&
        first != 0x2002 &&
        !(first == 0x2001 && (second <= 0x01ff || second == 0x0db8));
  }
  return switch (bytes) {
    [0 || 10 || 127 || >= 224, ...] ||
    [100, >= 64 && <= 127, ...] ||
    [169, 254, ...] ||
    [172, >= 16 && <= 31, ...] ||
    [192, 0, 0 || 2, _] ||
    [192, 88, 99, _] ||
    [192, 168, ...] ||
    [198, 18 || 19, ...] ||
    [198, 51, 100, _] ||
    [203, 0, 113, _] => false,
    _ => true,
  };
}

bool publicOrigin(Uri uri, {String? raw}) {
  if ((uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      (uri.scheme == 'https' ? uri.port != 443 : uri.port != 80) ||
      uri.toString().length > 8192)
    return false;
  // Uri normalizes empty userinfo and an empty port away before we see the host.
  final reference = raw ?? uri.toString();
  if (reference.isEmpty || reference.length > 8192 || _unsafeReference.hasMatch(reference)) return false;
  final authority = _authority.firstMatch(reference)?[1];
  if (authority != null && (authority.isEmpty || authority.contains('@') || authority.endsWith(':'))) {
    return false;
  }
  final host = _dnsName(uri.host);
  if (host.contains('%')) return false;
  final address = InternetAddress.tryParse(host);
  return address != null
      ? publicAddress(address)
      : _domain.hasMatch(host) && !localDomainName(host) && !_numericSuffix.hasMatch(host);
}

final class CatalogWeb {
  CatalogWeb(
    this.rules,
    String cacheDirectory, {
    NetworkPolicy Function()? policy,
    this.onBlocked,
    WebTransport? transport,
    Future<List<InternetAddress>> Function(String)? lookup,
    Future<List<InternetAddress>> Function(String)? lookupIPv4,
    Future<bool> Function(InternetAddress)? vpnRoutes,
    Future<String> Function(String origin)? systemProxy,
    DateTime Function()? clock,
    int memoryBytes = 88 * 1024 * 1024,
    int diskBytes = 96 * 1024 * 1024,
  }) : _policy = policy,
       _directory = Directory(cacheDirectory),
       _clock = clock ?? DateTime.now,
       _lookup = lookup ?? InternetAddress.lookup,
       _lookupIPv4 =
           lookupIPv4 ?? lookup ?? ((host) => InternetAddress.lookup(host, type: InternetAddressType.IPv4)),
       _vpnRoutes = vpnRoutes,
       _systemProxy = systemProxy ?? _nativeProxy(),
       _override = transport,
       _memoryLimit = memoryBytes,
       _diskLimit = diskBytes;

  // 抽样和评分各自拥有连接池，取消任务不会打断手动查找或海报请求。
  CatalogWeb isolated() => CatalogWeb(
    rules,
    _directory.path,
    policy: _policy,
    onBlocked: onBlocked,
    transport: _override,
    lookup: _lookup,
    lookupIPv4: _lookupIPv4,
    vpnRoutes: _vpnRoutes,
    systemProxy: _systemProxy,
    clock: _clock,
  );

  final Map<String, int> rules;
  final NetworkPolicy Function()? _policy;
  NetworkPolicy get policy => _policy?.call() ?? NetworkPolicy.custom;
  final void Function(ProtectionEvent)? onBlocked;
  final Directory _directory;
  final DateTime Function() _clock;
  final Future<List<InternetAddress>> Function(String) _lookup, _lookupIPv4;
  final Future<bool> Function(InternetAddress)? _vpnRoutes;
  final Future<String> Function(String origin)? _systemProxy;
  final _proxyQueries = <String, Future<String>>{};
  int _networkVersion = 0;
  final WebTransport? _override;
  final int _memoryLimit, _diskLimit;
  final _windows = WindowsProxy();
  final _clients = LinkedHashMap<String, _Pool>();
  final _retiring = <_Pool>{};
  final _routes = <String, _RouteRead>{};
  final _dns = <String, Future<List<InternetAddress>>>{};
  final _answers = <String, (DateTime, List<InternetAddress>)>{};
  final _approved = <String>{};
  final _memory = LinkedHashMap<String, _CoverEntry>();
  final _flights = <String, _CoverFlight>{};
  final _disk = LinkedHashMap<String, int>();
  final _writes = <String, Future<void>>{};
  Future<void> _fileOperations = Future.value();
  bool _diskReady = false, _readingCover = false, _disposed = false;
  int _memorySize = 0, _diskSize = 0, _activeCovers = 0, _generation = 0;

  // One row of posters on a typical desktop grid, plus a slot for the hero.
  static const _posterSlots = 6;
  static const _coverLimit = 6 * 1024 * 1024;
  static const _formatHeader = 40;
  static final _groups = Map<String, List<String>>.unmodifiable({
    '普通片源': const [
      'api.ffzyapi.com',
      'www.mdzyapi.com',
      'api.yyzy-tv.vip',
      '360zyzz.com',
      'cj.rycjapi.com',
      'api.dyttcj.com',
      'api.ukuapi88.com',
      'suoniapi.com',
      'caiji.shandianzy.vip',
      'cj.yayazy.net',
      'caiji.mgzyapi.com',
    ],
    'BT 目录': const ['movies-api.accel.li', 'rutor.info', 'nnmclub.to', 'yts.pw', 'torrentio.strem.fun'],
    '海报': List<String>.unmodifiable(['image.tmdb.org', 'images.metahub.space', ...siteCoverHosts.values]),
  });

  Map<String, List<String>> get groups => _groups;
  static const hlsRule = 'group:其他 HLS';
  static final _groupFor = {
    for (final group in _groups.entries)
      for (final host in group.value) host: group.key,
  };

  static bool _fakeIp(InternetAddress address) {
    final bytes = address.rawAddress;
    return switch (bytes) {
      [198, 18 || 19, _, _] => true, // 198.18.0.0/15
      [0x20, 1, 0, 2, 0, 0, ...] => true, // 2001:2::/48
      _ => false,
    };
  }

  static bool _bundledHttps(Uri uri) =>
      uri == SourceBlocklist.endpoint ||
      (uri.scheme == 'https' &&
          publicOrigin(uri) &&
          _groupFor.containsKey(uri.host) &&
          (!siteCoverHosts.containsValue(uri.host) || isSiteCover(uri.toString())));

  static bool _bundledFakeIp(Uri uri, List<InternetAddress> answers) =>
      _bundledHttps(uri) && answers.isNotEmpty && answers.every(_fakeIp);

  // Some dual-stack resolvers pair a synthetic A record with an AAAA in
  // Mihomo's fdfe:dcba:9876::/64. A ULA is never a connection candidate or
  // permission to delegate DNS to a proxy. Recheck A via the same OS resolver.
  static bool _needsV4Check(Uri uri, List<InternetAddress> answers) {
    if (!_bundledHttps(uri) || _groupFor[uri.host] != 'BT 目录') return false;
    var synthetic = false, ula = false;
    for (final address in answers) {
      switch (address.rawAddress) {
        case [198, 18 || 19, _, _]:
          synthetic = true;
        case [0xfd, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0, 0, ...]:
          ula = true;
        default:
          return false;
      }
    }
    return synthetic && ula;
  }

  // A local CONNECT proxy resolves the name itself, unlike a VPN's virtual interface.
  static bool canTunnelFakeIp(Uri uri, String? proxyHost, List<InternetAddress> answers) {
    if (proxyHost == null || !_bundledFakeIp(uri, answers)) return false;
    if (proxyHost == '::1') return true;
    // Keep the exact endpoint chosen by the system without resolving aliases.
    final ip = InternetAddress.tryParse(proxyHost);
    return ip != null &&
        ip.type == InternetAddressType.IPv4 &&
        ip.isLoopback &&
        ip.rawAddress.join('.') == proxyHost;
  }

  static Future<String> Function(String)? _nativeProxy() {
    if (Platform.isAndroid || Platform.isIOS) return RustRelay.systemProxy;
    if (Platform.isMacOS &&
        !Platform.environment.keys.any(
          (key) => const {'http_proxy', 'https_proxy'}.contains(key.toLowerCase()),
        ))
      return RustRelay.systemProxy;
    return null;
  }

  static final _proxyAddress = RegExp(r'^PROXY ([a-zA-Z0-9.-]+|\[[a-fA-F0-9:.]+\]):([0-9]{1,5})$');

  static bool _validProxy(String choice) {
    final port = int.tryParse(_proxyAddress.firstMatch(choice)?.group(2) ?? '') ?? 0;
    return port > 0 && port <= 65535;
  }

  Never _block(ProtectionEvent event, String message) {
    onBlocked?.call(event);
    throw HttpException(message);
  }

  // Native proxy selection sees no path, query or credentials. Coalesce
  // simultaneous lookups only. A new default network invalidates pending work.
  Future<String> _systemRoute(Uri uri) async {
    final resolve = _systemProxy;
    if (resolve == null) {
      final windows = Platform.isWindows ? await _windows.resolve(uri) : null;
      return windows ?? HttpClient.findProxyFromEnvironment(uri);
    }
    final origin = uri.origin;
    return _proxyQueries.putIfAbsent(origin, () {
      late final Future<String> pending;
      pending = Future.sync(() => resolve(origin))
          .then((choice) {
            if (choice != 'DIRECT' && !_validProxy(choice)) throw const HttpException('不支持该系统代理。');
            return choice;
          })
          .whenComplete(() {
            if (identical(_proxyQueries[origin], pending)) _proxyQueries.remove(origin);
          });
      return pending;
    });
  }

  // Never let a direct trial borrow a socket connected to a synthetic VPN
  // answer. Plain HTTP proxy connections also need per-origin validation.
  _Pool _acquire(String proxy, Uri uri, {required bool allowVpn}) {
    final route = proxy == 'DIRECT'
        ? (allowVpn && _vpnRoutes != null ? 'SYSTEM' : 'DIRECT')
        : uri.scheme == 'http'
        ? '$proxy ${uri.origin}'
        : proxy;
    // Other paths must not borrow a trusted cover or rule update's Fake-IP tunnel.
    final key = uri == SourceBlocklist.endpoint
        ? 'RULES $route'
        : siteCoverHosts.containsValue(uri.host) && !isSiteCover(uri.toString())
        ? 'OTHER $route'
        : route;
    if (_disposed) throw StateError('网络客户端已经关闭。');
    final pool =
        _clients.remove(key) ??
        _Pool(
          HttpClient()
            ..connectionTimeout = const Duration(seconds: 6)
            ..idleTimeout = const Duration(minutes: 5)
            ..maxConnectionsPerHost = 8
            ..userAgent = 'Togata/3.0'
            ..connectionFactory = ((uri, host, port) => _connect(uri, host, port, allowVpn: allowVpn))
            ..findProxy = (_) => proxy,
        );
    if (_clients.length >= 8) _retire(_clients.remove(_clients.keys.first)!);
    _clients[key] = pool;
    pool.active++;
    return pool;
  }

  void _retire(_Pool pool) {
    if (pool.active == 0) {
      pool.client.close();
    } else {
      _retiring.add(pool);
    }
  }

  void resetConnections() {
    for (final pool in _clients.values) {
      _retire(pool);
    }
    _clients.clear();
    _networkVersion++;
    _proxyQueries.clear();
    _windows.clear();
    _routes.clear();
    _dns.clear();
    _answers.clear();
  }

  static String _mode(int? value) => switch (value) {
    1 => 'auto',
    2 => 'direct',
    _ => 'system',
  };

  String mode(String host) {
    if (policy.fixedRouting || policy.action(host) != null) return 'system';
    final key = host.toLowerCase();
    final group = _groupFor[key];
    if (group == null) return 'system';
    return _mode(rules[key] ?? rules['group:$group']);
  }

  // A VOD API and its HLS CDN usually have different hosts. Only an
  // explicit media rule can opt unlisted playlists into a direct route.
  String mediaMode(MovieSource source) => mediaRoute(source.url, source.hls);

  String mediaRoute(String url, bool hls) {
    if (policy.fixedRouting) return 'system';
    final uri = Uri.parse(url);
    if (uri.scheme != 'https' || policy.action(uri.host) != null) return 'system';
    // A poster host must not opt an unrelated stream into the poster rule.
    if (siteCoverHosts.containsValue(uri.host)) return hls ? _mode(rules[hlsRule]) : 'system';
    if (hls && !_groupFor.containsKey(uri.host)) return _mode(rules[hlsRule]);
    return mode(uri.host);
  }

  bool canTestDirect(String host) => _groupFor.containsKey(host) && mode(host) != 'system';

  // Explicit, single-host check. Complete the same TLS handshake as a real
  // connection, without requesting a page or creating an HTTP timing sample.
  Future<void> testDirect(String host) async {
    if (_disposed || !canTestDirect(host)) throw StateError('该域名未启用直连优选。');
    final route = _routes.putIfAbsent(host, _RouteRead.new);
    route.previous = null;
    route.connection = null;
    _answers.remove(host);
    final task = await _connect(Uri.https(host), null, null);
    final socket = await task.socket.timeout(
      const Duration(seconds: 6),
      onTimeout: () {
        task.cancel();
        throw TimeoutException('直连测试超时。');
      },
    );
    socket.destroy();
  }

  String reading(String host) {
    if (policy.fixedProxy != null && policy.action(host) != DomainAction.block) return '仅使用固定代理';
    switch (policy.action(host)) {
      case DomainAction.block:
        return '已禁止访问';
      case DomainAction.proxy:
        return '仅使用系统代理';
      default:
        break;
    }
    final routeMode = mode(host);
    final route = _routes[host.toLowerCase()];
    if (routeMode == 'system') return '跟随系统';
    final tcp = route?.connection;
    if (routeMode == 'direct') return tcp ?? '下次建立直连时优选地址';
    if (route?.systemDirect == true) {
      if (route?.systemVpn == true) return '系统 VPN · 已核验虚拟地址路由';
      return '系统未使用代理 · ${route!.system.label}${tcp == null ? '' : '\n$tcp'}';
    }
    final system = route?.system.label ?? '待测', direct = route?.direct.label ?? '待测';
    return '系统 $system  ·  直连 $direct  ·  当前优先${route?.preferDirect == true ? '直连' : '系统'}${tcp == null ? '' : '\n$tcp'}';
  }

  Future<Uint8List> fetch(Uri uri, int maxBytes) async => (await _fetch(uri, maxBytes)).response.bytes;

  Future<Uint8List> fetchDataset(Uri uri, int limit) async =>
      (await _fetch(uri, limit, dataset: true)).response.bytes;

  Future<Uint8List> fetchBlocklist(Uri uri, int limit) async =>
      (await _fetch(uri, limit, blocklist: true)).response.bytes;

  Future<({Uri uri, WebResponse response})> _fetch(
    Uri uri,
    int limit, {
    String? coverUrl,
    bool dataset = false,
    bool blocklist = false,
  }) async {
    if (_disposed) throw StateError('网络客户端已经关闭。');
    if (limit <= 0) throw RangeError.value(limit, 'maxBytes');
    final deadline = Stopwatch()..start();
    final maxTime = Duration(
      seconds: dataset
          ? 90
          : coverUrl != null || blocklist
          ? 8
          : 20,
    );
    final version = _networkVersion;
    var raw = coverUrl;
    DomainAction? restriction;
    for (var hop = 0; hop < 5; hop++) {
      if (!publicOrigin(uri, raw: raw)) {
        _block(ProtectionEvent.unsafeAddress, _blockedSourceHint(mixedDns: false));
      }
      // A redirect may add a restriction, but cannot relax the original request's route.
      final action = policy.action(uri.host);
      if (action == DomainAction.block) _block(ProtectionEvent.blockedDomain, '网络防护已禁止访问该域名。');
      if (action != null && (restriction == null || action.index > restriction.index)) restriction = action;
      if ((restriction == DomainAction.proxy || policy.fixedProxy != null || blocklist) &&
          uri.scheme != 'https') {
        _block(ProtectionEvent.insecureRedirect, '仅代理访问的资源必须使用 HTTPS。');
      }
      final left = maxTime - deadline.elapsed;
      if (left <= Duration.zero) throw TimeoutException('请求超时');
      final response = await _request(uri, limit, left, restriction, dataset: dataset);
      if (_disposed || version != _networkVersion) throw const HttpException('请求已取消。');
      if (blocklist && response.status != HttpStatus.ok) throw const HttpException('规则清单暂时无法下载。');
      if (dataset && response.status != HttpStatus.ok) throw const HttpException('评分数据暂时无法下载。');
      final location = response.headers['location'];
      if (response.status >= 300 && response.status < 400 && location != null && uri.host != 'yts.pw') {
        final next = Uri.tryParse(location);
        if (next == null) _block(ProtectionEvent.unsafeAddress, _blockedSourceHint(mixedDns: false));
        final target = uri.resolveUri(next);
        if (uri.scheme == 'https' && target.scheme != 'https') {
          _block(ProtectionEvent.insecureRedirect, '不安全的跳转。');
        }
        uri = target;
        raw = location;
        continue;
      }
      if (response.status < 200 || response.status >= 300) {
        throw CatalogHttpException(
          response.status,
          response.status == 429 ? '站点暂时限流，请稍后重试。' : '请求失败 (HTTP ${response.status})',
          uri: uri,
        );
      }
      if (response.bytes.length > limit) throw const FormatException('文件超出允许的大小。');
      return (uri: uri, response: response);
    }
    throw const HttpException('资源跳转次数过多。');
  }

  Future<WebResponse> _request(
    Uri uri,
    int limit,
    Duration timeout,
    DomainAction? restriction, {
    required bool dataset,
  }) async {
    final version = _networkVersion;
    final routeMode = restriction == null && _bundledHttps(uri) ? mode(uri.host) : 'system';
    final route = routeMode == 'system' ? null : _routes.putIfAbsent(uri.host, _RouteRead.new);
    var (direct, sample) = routeMode == 'auto' ? route!.begin(_clock()) : (routeMode == 'direct', false);
    final deadline = Stopwatch()..start();
    HttpClientRequest? request;
    var timedOut = false;
    var headersObserved = false;
    void sampled(int status) {
      headersObserved = true;
      if (sample)
        route!.end(
          direct,
          _clock(),
          milliseconds: status >= 200 && status < 300 ? deadline.elapsedMicroseconds / 1000 : null,
        );
    }

    Future<WebResponse> send({Exception? fallback}) async {
      final transport = _override;
      var proxy = 'DIRECT';
      final fixed = policy.fixedProxy;
      if (fixed != null && restriction == null) {
        proxy = 'PROXY $fixed';
      } else if (!direct && (transport == null || restriction == DomainAction.proxy || fixed != null)) {
        try {
          proxy = await _systemRoute(uri);
        } on Exception {
          if (restriction == DomainAction.proxy || fixed != null)
            onBlocked?.call(ProtectionEvent.proxyRequired);
          rethrow;
        }
        if (timedOut) throw TimeoutException('请求超时');
        if (version != _networkVersion) throw const HttpException('线路已切换。');
        if (restriction == DomainAction.proxy || fixed != null) {
          // A PAC response may include a DIRECT fallback. Never pass it to HttpClient.
          proxy = proxy.split(';').first.trim();
          if (!_validProxy(proxy)) _block(ProtectionEvent.proxyRequired, '没有可用的系统代理，已停止请求。');
          if (fixed != null && proxy != 'PROXY $fixed') {
            _block(ProtectionEvent.proxyRequired, '系统线路和固定代理不一致，已停止请求。');
          }
        }
      }
      if (transport != null) {
        final response = await transport(uri, direct, limit);
        if (!timedOut) sampled(response.status);
        return (
          status: response.status,
          bytes: response.bytes,
          headers: {for (final entry in response.headers.entries) entry.key.toLowerCase(): entry.value},
        );
      }
      if (routeMode == 'auto' && !direct) route!.systemDirect = proxy == 'DIRECT';
      if (fallback != null && proxy == 'DIRECT' && (fallback is! _DirectFakeIp || _vpnRoutes == null)) {
        throw fallback;
      }
      final pool = _acquire(proxy, uri, allowVpn: !direct);
      try {
        final outgoing = await pool.client.getUrl(uri);
        request = outgoing;
        if (version != _networkVersion) {
          outgoing.abort();
          throw const HttpException('线路已切换。');
        }
        if (timedOut) {
          outgoing.abort();
          throw TimeoutException('请求超时');
        }
        outgoing.followRedirects = false;
        if (dataset) {
          outgoing.headers.set(
            HttpHeaders.userAgentHeader,
            'TogataFilmIndex/3.2 (https://github.com/M1gr4ine/Togata)',
          );
        }
        final response = await outgoing.close();
        if (!timedOut) sampled(response.statusCode);
        final headers = <String, String>{};
        response.headers.forEach((name, values) {
          headers[name.toLowerCase()] = values.join(', ');
        });
        if (response.statusCode < 200 || response.statusCode >= 300) {
          await response.listen((_) {}).cancel();
          return (status: response.statusCode, headers: headers, bytes: Uint8List(0));
        }
        if (response.contentLength > limit) {
          await response.listen((_) {}).cancel();
          throw const FormatException('文件超出允许的大小。');
        }
        final output = BytesBuilder(copy: false);
        await for (final chunk in response) {
          if (timedOut) throw TimeoutException('请求超时');
          if (output.length + chunk.length > limit) throw const FormatException('文件超出允许的大小。');
          output.add(chunk);
        }
        return (status: response.statusCode, headers: headers, bytes: output.takeBytes());
      } finally {
        pool.active--;
        if (pool.active == 0 && _retiring.remove(pool)) pool.client.close();
      }
    }

    Future<WebResponse> withinDeadline({Exception? fallback}) {
      final remaining = timeout - deadline.elapsed;
      if (remaining <= Duration.zero) throw TimeoutException('请求超时');
      return send(fallback: fallback).timeout(
        remaining,
        onTimeout: () {
          timedOut = true;
          request?.abort();
          throw TimeoutException('请求超时');
        },
      );
    }

    try {
      try {
        return await withinDeadline();
      } on UnsentConnectionException catch (error, stack) {
        if (routeMode != 'auto' || !direct || timedOut) {
          Error.throwWithStackTrace(error.cause, stack);
        }
        // Only connection failures explicitly marked as pre-request are safe
        // to retry. The same overall deadline applies to both attempts.
        route!.end(true, _clock(), failed: true, ownsSample: sample);
        direct = false;
        sample = false;
        return await withinDeadline(fallback: error.cause);
      }
    } on Exception catch (error) {
      if (routeMode == 'auto' && !headersObserved) {
        final failed = error is SocketException || error is TimeoutException || error is TlsException;
        if (sample || failed) route!.end(direct, _clock(), failed: failed, ownsSample: sample);
      }
      rethrow;
    }
  }

  // Share concurrent lookups. Reuse entirely public answers briefly for the
  // built-in direct destinations only. Proxy policy checks always re-resolve.
  Future<List<InternetAddress>> _resolve(String host, {required bool reuse}) {
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return Future.value([literal]);
    final prior = reuse ? _answers[host] : null;
    if (prior != null && _clock().isBefore(prior.$1)) return Future.value(prior.$2);
    return _dns.putIfAbsent(host, () {
      late final Future<List<InternetAddress>> pending;
      pending = Future.sync(() => _lookup(host))
          .onError<SocketException>((error, stack) {
            Error.throwWithStackTrace(CatalogConnectionException('域名解析失败', osError: error.osError), stack);
          })
          .timeout(
            const Duration(seconds: 4),
            onTimeout: () => throw const CatalogConnectionException('域名解析超时'),
          )
          .then((resolved) {
            final values = resolved.map(_unmap).toList(growable: false);
            if (identical(_dns[host], pending) && _groupFor.containsKey(host)) {
              if (values.isNotEmpty && values.every(publicAddress)) {
                _answers[host] = (_clock().add(const Duration(seconds: 30)), List.unmodifiable(values));
              } else {
                _answers.remove(host);
              }
            }
            return values;
          })
          .whenComplete(() {
            if (identical(_dns[host], pending)) _dns.remove(host);
          });
      return pending;
    });
  }

  Future<ConnectionTask<Socket>> _connect(
    Uri uri,
    String? proxyHost,
    int? proxyPort, {
    bool allowVpn = false,
  }) async {
    final version = _networkVersion;
    final host = uri.host;
    if (proxyHost != null &&
        (_dnsName(proxyHost.toLowerCase()) == _dnsName(host) ||
            proxyPort == null ||
            proxyPort <= 0 ||
            proxyPort > 65535)) {
      _block(ProtectionEvent.unsafeAddress, '代理目标无效。');
    }
    // Explicit direct tests use a bare origin, even for path-restricted image hosts.
    final routeMode = !allowVpn || _bundledHttps(uri) ? mode(host) : 'system';
    final fast = proxyHost == null && uri.scheme == 'https' && routeMode != 'system';
    final directRoute = fast ? _routes[host] : null;
    List<InternetAddress> addresses;
    try {
      addresses = await _resolve(host, reuse: fast);
    } on Exception catch (error) {
      if (fast && !allowVpn && (error is SocketException || error is TimeoutException)) {
        throw UnsentConnectionException(error);
      }
      rethrow;
    }
    final vpnRoutes = _vpnRoutes;
    if (_disposed || version != _networkVersion) throw const HttpException('线路已切换。');
    if (_needsV4Check(uri, addresses)) {
      if (fast && !allowVpn) throw const UnsentConnectionException(_DirectFakeIp());
      if (allowVpn && proxyHost == null && vpnRoutes != null && routeMode != 'direct') {
        final first = addresses.where(_fakeIp).toSet();
        final checked = (await _lookupIPv4(host).timeout(const Duration(seconds: 4))).map(_unmap).toSet();
        if (_disposed || version != _networkVersion) throw const HttpException('线路已切换。');
        if (first.length != checked.length || !first.containsAll(checked)) {
          throw const HttpException('两次解析的虚拟地址不一致，请稍后重试。');
        }
        addresses = checked.toList();
      }
    }
    final syntheticOnly = addresses.isNotEmpty && addresses.every(_fakeIp);
    if (!syntheticOnly && !addresses.every(publicAddress)) {
      onBlocked?.call(ProtectionEvent.unsafeAddress);
      if (addresses.any(publicAddress) || addresses.any(_fakeIp)) {
        throw HttpException(_blockedSourceHint(mixedDns: true));
      }
      throw const CatalogConnectionException('没有可连接的公网地址。');
    }
    final usable = syntheticOnly ? <InternetAddress>[] : addresses.toSet().toList();
    if (syntheticOnly &&
        allowVpn &&
        vpnRoutes != null &&
        proxyHost == null &&
        routeMode != 'direct' &&
        _bundledHttps(uri)) {
      for (final address in addresses.toSet()) {
        if (await vpnRoutes(address)) usable.add(address);
      }
    }
    if (_disposed || version != _networkVersion || directRoute != null && directRoute != _routes[host]) {
      throw const HttpException('线路已切换。');
    }
    if (proxyHost != null && usable.isEmpty && canTunnelFakeIp(uri, proxyHost, addresses)) {
      return Socket.startConnect(proxyHost, proxyPort!);
    }
    if (syntheticOnly && usable.isEmpty) {
      if (fast && !allowVpn) throw const UnsentConnectionException(_DirectFakeIp());
      if (!_bundledHttps(uri)) throw const HttpException('此地址不支持使用 Fake-IP。');
      if (proxyHost != null) throw const HttpException('当前系统代理无法安全解析该虚拟地址。');
      throw const HttpException('未能确认 Fake-IP 由当前 VPN 接管，请检查应用是否在 VPN 允许范围内。');
    }
    if (usable.isEmpty) throw const CatalogConnectionException('没有可连接的公网地址。');
    if (proxyHost != null) {
      return Socket.startConnect(proxyHost, proxyPort!);
    }

    // A VPN mapping is not a reusable direct-route measurement.
    if (allowVpn) directRoute?.systemVpn = syntheticOnly;
    final route = syntheticOnly ? null : directRoute;
    final now = _clock();
    final prior = route?.previous;
    final warm =
        prior != null && now.difference(prior.$2) < const Duration(minutes: 5) && usable.remove(prior.$1);
    if (warm) usable.insert(0, prior.$1);
    final family = usable.indexWhere((address) => address.type != usable.first.type);
    if (family > 1) usable.insert(1, usable.removeAt(family));
    final failed = route?.failedAddress;
    final deprioritized = failed != null && now.isBefore(failed.$2) && usable.remove(failed.$1);
    if (deprioritized) usable.add(failed.$1);

    // Only one cold race per host. Other simultaneous cover connections
    // stagger their second socket to avoid doubling a whole grid's burst.
    final race = route != null && !warm && !deprioritized && !route.racing && usable.length > 1;
    if (race) route.racing = true;
    final timer = Stopwatch()..start();
    InternetAddress? chosen;
    var tcpMs = 0;
    final tcp = _raceSockets(usable, uri.port, (address, latency) {
      chosen = address;
      tcpMs = latency;
    }, parallel: race);
    var cancelled = false;
    Future<Socket> connect() async {
      try {
        final socket = await tcp.socket;
        if (uri.scheme != 'https') return socket;
        // HttpClient handles CONNECT itself. Direct TLS must use the URL host.
        final secure = await SecureSocket.secure(socket, host: host);
        if (cancelled) {
          secure.destroy();
          throw const SocketException('TLS 连接已取消。');
        }
        if (route != null) {
          route.previous = (chosen!, _clock());
          if (route.failedAddress?.$1 == chosen) route.failedAddress = null;
          final family = chosen!.type == InternetAddressType.IPv4 ? 'IPv4' : 'IPv6';
          route.connection =
              '${usable.length} 个候选 · $family ${chosen!.address}\nTCP $tcpMs ms · TLS ${timer.elapsedMilliseconds - tcpMs} ms';
        }
        return secure;
      } on Exception catch (error) {
        if (fast && !cancelled) {
          _answers.remove(host);
          route?.previous = null;
          route?.connection = null;
          if (chosen != null) {
            route?.failedAddress = (chosen!, _clock().add(const Duration(minutes: 1)));
          } else if (!allowVpn && (error is SocketException || error is TimeoutException)) {
            throw UnsentConnectionException(error);
          }
        }
        rethrow;
      } finally {
        if (race) route.racing = false;
      }
    }

    return ConnectionTask.fromSocket(connect(), () {
      cancelled = true;
      tcp.cancel();
      if (race) route.racing = false;
    });
  }

  void approveCovers(Iterable<String> urls) {
    for (final url in urls) {
      if (_tmdb.hasMatch(url)) {
        _approved.add(url);
        if (url.contains('/w1280/')) _approved.add(url.replaceFirst('/w1280/', '/w300/'));
      } else if (isSiteCover(url)) {
        _approved.add(url);
      }
    }
  }

  Future<Uint8List> cover(String url, {int width = 400}) async {
    final bytes = await coverView(url, width: width);
    // Preserve completion after persistence for callers taking a detached copy.
    await _writes[url];
    return Uint8List.fromList(bytes);
  }

  // MemoryImage keys use buffer identity. Keep one immutable view per response
  // so a tab switch can reuse the decoded image in the very first frame.
  FutureOr<Uint8List> coverView(String url, {int width = 400, bool Function()? stillNeeded}) {
    if (_disposed) return Future.error(StateError('网络客户端已经关闭。'));
    final existing = _memory.remove(url);
    if (existing != null) {
      if (existing.expires.isAfter(_clock())) {
        _memory[url] = existing;
        _touchDisk(_coverKey(url));
        return existing.bytes;
      }
      _memorySize -= existing.bytes.length;
    }
    final pending = _flights[url];
    if (pending != null) {
      pending.width = math.max(pending.width, width);
      pending.watch(stillNeeded);
      _pump();
      return pending.result.future;
    }
    final waiting = _flights.values.where((job) => job.stage != _CoverStage.downloading);
    if (waiting.length >= 64) {
      final old =
          waiting.where((job) => !job.needed).firstOrNull ??
          (width >= 900 ? waiting.where((job) => !job.priority).lastOrNull : null);
      if (old == null) return Future.error(const HttpException('封面加载队列已满。'));
      _discardCover(old);
    }
    final eligible = _approved.contains(url) || _metahub.hasMatch(url);
    final job = _CoverFlight(url, width, _generation, eligible)..watch(stillNeeded);
    _flights[url] = job;
    _pump();
    return job.result.future;
  }

  void _discardCover(_CoverFlight job) {
    _flights.remove(job.url);
    job.result.completeError(const HttpException('旧封面请求已被新页面替换。'));
  }

  // Look up local files independently, even when every download is stalled.
  Future<void> _checkDisk(_CoverFlight job) async {
    try {
      final cached = await _diskRead(job);
      if (!identical(_flights[job.url], job)) return;
      if (cached != null) {
        _flights.remove(job.url);
        _remember(job.url, cached);
        job.result.complete(cached.bytes);
        return;
      }
      job.stage = _CoverStage.queued;
    } catch (error, stack) {
      if (!identical(_flights[job.url], job)) return;
      _flights.remove(job.url);
      job.result.completeError(error, stack);
    } finally {
      _readingCover = false;
      _pump();
    }
  }

  void _pump() {
    // Leave pending reads in the bounded queue so a fast scroll can discard
    // them without enqueueing a file operation for every passing card.
    if (!_readingCover && !_disposed) {
      final next = _flights.values.where((job) => job.stage == _CoverStage.checkingDisk).firstOrNull;
      if (next != null) {
        _readingCover = true;
        unawaited(_checkDisk(next));
      }
    }
    // Keep build order within each class. Slivers build the first rows before
    // their off-screen cache; shared requests keep their original position.
    while (!_disposed && _activeCovers <= _posterSlots) {
      final ready = _flights.values.where((job) => job.stage == _CoverStage.queued);
      final job = ready.where((job) => job.priority).firstOrNull ?? ready.firstOrNull;
      if (job == null || _activeCovers == _posterSlots && !job.priority) return;
      if (!job.needed) {
        _discardCover(job);
        continue;
      }
      job.stage = _CoverStage.downloading;
      _activeCovers++;
      unawaited(_loadCover(job));
    }
  }

  Future<void> _loadCover(_CoverFlight job) async {
    try {
      final target = Uri.tryParse(job.url);
      if (target == null) throw HttpException(_blockedSourceHint(mixedDns: false));
      final fetched = await _fetch(target, _coverLimit, coverUrl: job.url);
      if (job.generation != _generation) return;
      final data = fetched.response.bytes.asUnmodifiableView();
      if (!_isImage(data)) throw const FormatException('封面不是可识别的图片。');
      final policy = fetched.response.headers['cache-control']?.toLowerCase() ?? '';
      final blocked = RegExp(r'(?:^|,|\s)(?:no-store|no-cache)(?:[=,\s]|$)').hasMatch(policy);
      final now = _clock();
      if (!blocked) {
        var expires = now.add(job.eligible ? const Duration(days: 7) : const Duration(minutes: 15));
        final maxAge = int.tryParse(RegExp(r'(?:^|,|\s)max-age\s*=\s*"?(\d+)').firstMatch(policy)?[1] ?? '');
        final age = int.tryParse(fetched.response.headers['age'] ?? '') ?? 0;
        if (maxAge != null) {
          final valid = now.add(Duration(seconds: (maxAge - age).clamp(0, 604800)));
          if (valid.isBefore(expires)) expires = valid;
        }
        final expiry = fetched.response.headers['expires'];
        if (expiry != null) {
          try {
            final valid = HttpDate.parse(expiry);
            if (valid.isBefore(expires)) expires = valid;
          } on FormatException {
            // Invalid HTTP expiry headers do not override a valid Cache-Control limit.
          }
        }
        if (expires.isAfter(now)) {
          final entry = _CoverEntry(data, expires);
          _remember(job.url, entry);
          if (job.eligible &&
              _writes.length <= _posterSlots &&
              !RegExp(r'(?:^|,|\s)private(?:[=,\s]|$)').hasMatch(policy) &&
              fetched.uri.toString() == job.url) {
            // Keep at most one batch of writes alive on slow storage. Further
            // results can still be displayed and reused from the memory cache.
            _writes[job.url] = _diskWrite(job.url, entry, job.generation).whenComplete(() {
              _writes.remove(job.url);
            });
          }
        }
      }
      if (job.generation == _generation) job.result.complete(data);
    } catch (error, stack) {
      if (!job.result.isCompleted) job.result.completeError(error, stack);
    } finally {
      if (identical(_flights[job.url], job)) _flights.remove(job.url);
      _activeCovers--;
      _pump();
    }
  }

  void _remember(String url, _CoverEntry entry) {
    if (entry.bytes.length > _memoryLimit) return;
    _memorySize -= _memory.remove(url)?.bytes.length ?? 0;
    while (_memory.isNotEmpty && (_memory.length >= 256 || _memorySize + entry.bytes.length > _memoryLimit)) {
      _memorySize -= _memory.remove(_memory.keys.first)!.bytes.length;
    }
    _memory[url] = entry;
    _memorySize += entry.bytes.length;
  }

  String _coverKey(String url) => '${sha256.convert(utf8.encode(url))}.poster';

  Future<T> _diskQueue<T>(Future<T> Function() action) {
    final next = _fileOperations.then((_) => action());
    _fileOperations = next.then((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<void> _initializeDisk() async {
    if (_diskReady) return;
    final type = await FileSystemEntity.type(_directory.path, followLinks: false);
    if (type == FileSystemEntityType.link) throw const FileSystemException('封面目录不能是链接。');
    await _directory.create(recursive: true);
    final saved = <(String, FileStat)>[];
    final cutoff = _clock().subtract(const Duration(days: 7));
    Future<void> inspect((File, String) item) async {
      final (file, name) = item;
      final stat = await file.stat();
      if (name.endsWith('.part') ||
          stat.size <= _formatHeader ||
          stat.size > _formatHeader + _coverLimit ||
          !stat.modified.isAfter(cutoff)) {
        await file.delete();
      } else {
        saved.add((name, stat));
      }
    }

    // Bound both the open operations and the number of round trips at startup.
    final batch = <(File, String)>[];
    await for (final file in _directory.list(followLinks: false)) {
      if (file is! File) continue;
      final name = p.basename(file.path);
      if (!isCoverCacheFileName(name)) continue;
      batch.add((file, name));
      if (batch.length == 32) {
        await Future.wait(batch.map(inspect));
        batch.clear();
      }
    }
    await Future.wait(batch.map(inspect));
    saved.sort((a, b) => a.$2.accessed.compareTo(b.$2.accessed));
    _disk.clear();
    _diskSize = 0;
    for (final (name, stat) in saved) {
      _disk[name] = stat.size;
      _diskSize += stat.size;
    }
    await _makeRoom(0);
    _diskReady = true;
  }

  void _touchDisk(String key) {
    if (!_disk.containsKey(key)) return;
    unawaited(
      _diskQueue(() async {
        final size = _disk.remove(key);
        if (size == null) return;
        _disk[key] = size;
        try {
          await File(p.join(_directory.path, key)).setLastAccessed(_clock());
        } on FileSystemException {
          /* Disk recency is best-effort; memory remains usable. */
        }
      }),
    );
  }

  Future<void> _eraseDisk(String key) async {
    final size = _disk[key];
    if (size == null) return;
    final path = p.join(_directory.path, key);
    if (await FileSystemEntity.type(path, followLinks: false) == FileSystemEntityType.file)
      await File(path).delete();
    _disk.remove(key);
    _diskSize -= size;
  }

  Future<void> _makeRoom(int want) async {
    while (_disk.isNotEmpty && _diskSize + want > _diskLimit) {
      await _eraseDisk(_disk.keys.first);
    }
  }

  Future<_CoverEntry?> _diskRead(_CoverFlight job) => _diskQueue(() async {
    final url = job.url;
    if (!identical(_flights[url], job) || !job.needed) return null;
    try {
      await _initializeDisk();
      final key = _coverKey(url);
      final expected = _disk[key];
      if (expected == null) return null;
      final path = p.join(_directory.path, key);
      if (await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.file) {
        await _eraseDisk(key);
        return null;
      }
      final file = File(path);
      if (await file.length() != expected) {
        await _eraseDisk(key);
        return null;
      }
      final raw = await file.readAsBytes();
      final now = _clock();
      final expires = DateTime.fromMillisecondsSinceEpoch(
        ByteData.sublistView(raw, 0, 8).getInt64(0, Endian.little),
      );
      final bytes = Uint8List.sublistView(raw, _formatHeader);
      final checksum = Hmac(sha256, utf8.encode(url)).convert(bytes).bytes;
      if (expires.isAfter(now) &&
          !expires.isAfter(now.add(const Duration(days: 7))) &&
          _isImage(bytes) &&
          List.generate(32, (i) => raw[i + 8] == checksum[i]).every((value) => value)) {
        _disk.remove(key);
        _disk[key] = expected;
        await file.setLastAccessed(now);
        return _CoverEntry(bytes.asUnmodifiableView(), expires);
      }
      await _eraseDisk(key);
    } on FileSystemException {
      return null;
    } on RangeError {
      // A malformed persisted timer or checksum is an invalid cache entry.
      await _eraseDisk(_coverKey(url));
    }
    return null;
  });

  Future<void> _diskWrite(String url, _CoverEntry entry, int generation) => _diskQueue(() async {
    final size = _formatHeader + entry.bytes.length;
    if (size > _diskLimit || generation != _generation) return;
    try {
      await _initializeDisk();
      final key = _coverKey(url);
      await _eraseDisk(key);
      await _makeRoom(size);
      final data = Uint8List(size);
      ByteData.sublistView(data, 0, 8).setInt64(0, entry.expires.millisecondsSinceEpoch, Endian.little);
      data.setAll(8, Hmac(sha256, utf8.encode(url)).convert(entry.bytes).bytes);
      data.setAll(_formatHeader, entry.bytes);
      final temp = File(p.join(_directory.path, '$key.part'));
      await temp.writeAsBytes(data);
      try {
        if (generation == _generation) {
          await temp.rename(p.join(_directory.path, key));
          _disk[key] = size;
          _diskSize += size;
        }
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    } on FileSystemException {
      // Offline or read-only cache folders never prevent displaying fresh bytes.
    }
  });

  void cancelCovers() {
    _generation++;
    for (final job in _flights.values) {
      if (!job.result.isCompleted) job.result.completeError(const HttpException('封面请求已取消。'));
    }
    _flights.clear();
  }

  Future<void> clearCovers() {
    cancelCovers();
    _memory.clear();
    _memorySize = 0;
    return _diskQueue(() async {
      await _initializeDisk();
      for (final key in _disk.keys.toList()) {
        await _eraseDisk(key);
      }
    });
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    cancelCovers();
    for (final pool in [..._clients.values, ..._retiring]) {
      pool.client.close(force: true);
    }
    _clients.clear();
    _retiring.clear();
    _networkVersion++;
    _proxyQueries.clear();
    _windows.clear();
    _dns.clear();
    _answers.clear();
    _memory.clear();
    _memorySize = 0;
  }
}

final _tmdb = RegExp(r'^https://image\.tmdb\.org/t/p/(?:w342|w1280)/[a-zA-Z0-9]{1,40}\.jpg$');
final _metahub = RegExp(r'^https://images\.metahub\.space/poster/medium/tt[0-9]{7,10}/img$');
final _coverFilename = RegExp(r'^[a-f0-9]{64}\.poster(?:\.part)?$');
bool isCoverCacheFileName(String name) => _coverFilename.hasMatch(name);

bool _isImage(Uint8List data) {
  if (data.length < 12) return false;
  bool bytesAt(int offset, List<int> signature) =>
      signature.indexed.every((pair) => data[offset + pair.$1] == pair.$2);
  return bytesAt(0, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) ||
      bytesAt(0, [0xff, 0xd8, 0xff]) ||
      bytesAt(0, [0x47, 0x49, 0x46, 0x38]) ||
      bytesAt(0, [0x52, 0x49, 0x46, 0x46]) && bytesAt(8, [0x57, 0x45, 0x42, 0x50]) ||
      bytesAt(4, [0x66, 0x74, 0x79, 0x70]) &&
          (bytesAt(8, [0x61, 0x76, 0x69, 0x66]) || bytesAt(8, [0x61, 0x76, 0x69, 0x73])) ||
      bytesAt(0, [0x42, 0x4d]);
}

final class _CoverEntry {
  const _CoverEntry(this.bytes, this.expires);
  final Uint8List bytes;
  final DateTime expires;
}

enum _CoverStage { checkingDisk, queued, downloading }

final class _CoverFlight {
  _CoverFlight(this.url, this.width, this.generation, this.eligible)
    : stage = eligible ? _CoverStage.checkingDisk : _CoverStage.queued;
  final String url;
  int width;
  final int generation;
  final bool eligible;
  final result = Completer<Uint8List>();
  _CoverStage stage;
  bool get priority => width >= 900;

  // A card leaving the tree cannot cancel another card's copy of the same URL.
  List<bool Function()>? _watchers = [];
  void watch(bool Function()? stillNeeded) {
    if (stillNeeded == null) {
      _watchers = null;
    } else {
      _watchers?.add(stillNeeded);
    }
  }

  bool get needed => _watchers?.any((check) => check()) ?? true;
}

final class _Pool {
  _Pool(this.client);
  final HttpClient client;
  int active = 0;
}

final class _Sample {
  bool sampling = false;
  DateTime? when;
  double? milliseconds;
  bool failed = false;
  String get label => failed
      ? '连接失败'
      : milliseconds == null
      ? '待测'
      : '${milliseconds!.round()} ms';
  bool due(DateTime now) => when == null || now.difference(when!) >= Duration(seconds: failed ? 60 : 300);
}

final class _RouteRead {
  final system = _Sample(), direct = _Sample();
  bool preferDirect = false, systemDirect = false, systemVpn = false, racing = false;
  DateTime? cooldown;
  (InternetAddress, DateTime)? previous, failedAddress;
  String? connection;

  (bool, bool) begin(DateTime now) {
    // The first two distinct requests in a burst can sample both routes.
    // Never race two HTTP requests for the same resource.
    final preferred = !systemDirect && preferDirect;
    if (cooldown?.isAfter(now) == true) return (preferred, false);
    final checkSystem = !system.sampling && system.due(now);
    final checkDirect = !systemDirect && !direct.sampling && direct.due(now);
    final bool bypass;
    if (checkSystem || checkDirect) {
      bypass =
          checkDirect &&
          (!checkSystem ||
              (direct.when?.millisecondsSinceEpoch ?? 0) < (system.when?.millisecondsSinceEpoch ?? 0));
    } else {
      bypass = preferred;
    }
    final sample = bypass ? direct : system;
    if (sample.sampling) return (bypass, false);
    sample.sampling = true;
    return (bypass, true);
  }

  void end(bool bypass, DateTime now, {double? milliseconds, bool failed = false, bool ownsSample = true}) {
    final sample = bypass ? direct : system;
    if (ownsSample) sample.sampling = false;
    if (milliseconds == null && !failed) {
      cooldown = now.add(const Duration(minutes: 1));
      return;
    }
    sample.when = now;
    sample.failed = failed;
    sample.milliseconds = milliseconds == null
        ? null
        : sample.milliseconds == null
        ? milliseconds
        : (milliseconds + sample.milliseconds!) / 2;
    final a = system.milliseconds, b = direct.milliseconds;
    preferDirect = !direct.failed && (system.failed || (b != null && (a == null || b + 20 < a)));
  }
}

ConnectionTask<Socket> _raceSockets(
  List<InternetAddress> addresses,
  int port,
  void Function(InternetAddress, int) winner, {
  required bool parallel,
}) {
  final ready = Completer<Socket>();
  final pending = <ConnectionTask<Socket>>{};
  final clock = Stopwatch()..start();
  Timer? schedule;
  var next = 0, active = 0;
  void fail() {
    if (active == 0 && next >= addresses.length && !ready.isCompleted)
      ready.completeError(const CatalogConnectionException('无法建立 TCP 连接'));
  }

  Future<void> attempt() async {
    if (ready.isCompleted || active >= 2 || next >= addresses.length) return;
    final address = addresses[next++];
    active++;
    ConnectionTask<Socket>? task;
    try {
      task = await Socket.startConnect(address, port);
      pending.add(task);
      if (ready.isCompleted) task.cancel();
      final socket = await task.socket.timeout(
        const Duration(milliseconds: 1800),
        onTimeout: () {
          task!.cancel();
          throw TimeoutException('TCP 连接超时');
        },
      );
      if (ready.isCompleted) {
        socket.destroy();
        return;
      }
      pending.remove(task);
      socket.setOption(SocketOption.tcpNoDelay, true);
      winner(address, clock.elapsedMilliseconds);
      ready.complete(socket);
      schedule?.cancel();
      for (final remaining in pending) {
        remaining.cancel();
      }
    } on Exception {
      // A failed TCP candidate leaves other DNS answers eligible within the same request.
    } finally {
      if (task != null) pending.remove(task);
      active--;
      if (!ready.isCompleted && next < addresses.length) unawaited(attempt());
      fail();
    }
  }

  unawaited(attempt());
  if (addresses.length > 1) {
    if (parallel) {
      unawaited(attempt());
    } else {
      schedule = Timer(const Duration(milliseconds: 180), () {
        unawaited(attempt());
      });
    }
  }
  return ConnectionTask.fromSocket(ready.future, () {
    schedule?.cancel();
    if (!ready.isCompleted) ready.completeError(const SocketException('TCP 连接已取消。'));
    for (final task in pending) {
      task.cancel();
    }
  });
}
