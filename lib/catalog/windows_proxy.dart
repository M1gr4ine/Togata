import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

final class WindowsProxySettings {
  const WindowsProxySettings({this.autoDetect = false, this.configuration, this.server, this.bypass});
  final bool autoDetect;
  final String? configuration, server, bypass;
}

typedef WindowsProxyLoader = Future<WindowsProxySettings?> Function();
typedef WindowsProxyAutomatic = Future<List<String?>> Function(WindowsProxySettings settings, List<Uri> urls);

final class WindowsProxy {
  WindowsProxy({
    WindowsProxyLoader? load,
    WindowsProxyAutomatic? automatic,
    String? Function(Uri)? environment,
    DateTime Function()? clock,
    this.lifetime = const Duration(seconds: 5),
  }) : _load = load ?? _loadSettings,
       _automatic = automatic ?? _resolveAutomatic,
       _environment = environment ?? _environmentProxy,
       _clock = clock ?? DateTime.now;

  final WindowsProxyLoader _load;
  final WindowsProxyAutomatic _automatic;
  final String? Function(Uri) _environment;
  final DateTime Function() _clock;
  final Duration lifetime;
  WindowsProxySettings? _cached;
  DateTime? _expires;
  Future<WindowsProxySettings?>? _loading;
  int _generation = 0;
  final _batches = <WindowsProxySettings, List<({Uri uri, Completer<String?> result})>>{};

  void clear() {
    _generation++;
    _cached = null;
    _expires = null;
    _loading = null;
  }

  Future<WindowsProxySettings?> _settings() {
    final expires = _expires;
    if (expires != null && _clock().isBefore(expires)) return Future.value(_cached);
    final loading = _loading;
    if (loading != null) return loading;
    final generation = _generation;
    late final Future<WindowsProxySettings?> pending;
    pending = Future.sync(_load)
        .then((value) {
          if (generation == _generation && value != null) {
            _cached = value;
            _expires = _clock().add(lifetime);
          }
          return value;
        })
        .whenComplete(() {
          if (identical(_loading, pending)) _loading = null;
        });
    _loading = pending;
    return pending;
  }

  Future<String?> resolve(Uri uri) async {
    final environment = _environment(uri);
    if (environment != null) return environment;
    final settings = await _settings();
    if (settings == null) return null;
    final explicit = settings.configuration != null && settings.configuration!.isNotEmpty;
    if (explicit || settings.autoDetect) {
      final value = await _queueAutomatic(settings, uri);
      if (value != null) return value;
      final manual = _proxyRule(uri, settings.server, settings.bypass);
      if (manual != null) return manual;
      if (explicit) throw HttpException('无法解析系统代理自动配置。', uri: uri);
      return null;
    }
    return _proxyRule(uri, settings.server, settings.bypass);
  }

  Future<String?> _queueAutomatic(WindowsProxySettings settings, Uri uri) {
    final result = Completer<String?>();
    final batch = _batches.putIfAbsent(settings, () {
      scheduleMicrotask(() => _flush(settings));
      return [];
    });
    batch.add((uri: uri, result: result));
    return result.future;
  }

  Future<void> _flush(WindowsProxySettings settings) async {
    final pending = _batches.remove(settings);
    if (pending == null) return;
    try {
      final values = await _automatic(settings, [for (final item in pending) item.uri]);
      if (values.length != pending.length) throw StateError('代理解析返回数量不匹配。');
      for (var i = 0; i < pending.length; i++) {
        pending[i].result.complete(values[i]);
      }
    } catch (error, stack) {
      for (final item in pending) {
        item.result.completeError(error, stack);
      }
    }
  }
}

String? _environmentProxy(Uri uri) {
  final hasEnvironment = Platform.environment.keys.any(
    (key) => const {'http_proxy', 'https_proxy'}.contains(key.toLowerCase()),
  );
  return hasEnvironment ? HttpClient.findProxyFromEnvironment(uri) : null;
}

final class _IeProxy extends Struct {
  @Int32()
  external int autoDetect;
  external Pointer<Utf16> configuration, server, bypass;
}

final class _AutoProxy extends Struct {
  @Uint32()
  external int flags;
  @Uint32()
  external int detection;
  external Pointer<Utf16> url;
  external Pointer<Void> reserved;
  @Uint32()
  external int unused;
  @Int32()
  external int logon;
}

final class _ProxyInfo extends Struct {
  @Uint32()
  external int type;
  external Pointer<Utf16> server, bypass;
}

typedef _GlobalFree = Pointer<Void> Function(Pointer<Void>);
_GlobalFree _globalFree() =>
    DynamicLibrary.open('kernel32.dll')
        .lookupFunction<Pointer<Void> Function(Pointer<Void>), _GlobalFree>('GlobalFree');
String? _text(Pointer<Utf16> value) => value == nullptr ? null : value.toDartString();
void _release(_GlobalFree free, Pointer<Utf16> value) {
  if (value != nullptr) free(value.cast<Void>());
}

Future<WindowsProxySettings?> _loadSettings() => Isolate.run(() {
  final http = DynamicLibrary.open('winhttp.dll');
  final load = http.lookupFunction<Int32 Function(Pointer<_IeProxy>), int Function(Pointer<_IeProxy>)>(
    'WinHttpGetIEProxyConfigForCurrentUser',
  );
  final free = _globalFree();
  final configuration = calloc<_IeProxy>();
  try {
    if (load(configuration) == 0) return null;
    final current = configuration.ref;
    return WindowsProxySettings(
      autoDetect: current.autoDetect != 0,
      configuration: _text(current.configuration),
      server: _text(current.server),
      bypass: _text(current.bypass),
    );
  } finally {
    _release(free, configuration.ref.configuration);
    _release(free, configuration.ref.server);
    _release(free, configuration.ref.bypass);
    calloc.free(configuration);
  }
});

Future<List<String?>> _resolveAutomatic(WindowsProxySettings settings, List<Uri> urls) =>
    Isolate.run(() => _resolveBatch(settings, urls));

List<String?> _resolveBatch(WindowsProxySettings settings, List<Uri> urls) {
  final http = DynamicLibrary.open('winhttp.dll');
  final open = http
      .lookupFunction<
        Pointer<Void> Function(Pointer<Utf16>, Uint32, Pointer<Utf16>, Pointer<Utf16>, Uint32),
        Pointer<Void> Function(Pointer<Utf16>, int, Pointer<Utf16>, Pointer<Utf16>, int)
      >('WinHttpOpen');
  final resolve = http
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Utf16>, Pointer<_AutoProxy>, Pointer<_ProxyInfo>),
        int Function(Pointer<Void>, Pointer<Utf16>, Pointer<_AutoProxy>, Pointer<_ProxyInfo>)
      >('WinHttpGetProxyForUrl');
  final close = http.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
    'WinHttpCloseHandle',
  );
  final free = _globalFree();
  final handle = open(nullptr, 1, nullptr, nullptr, 0);
  if (handle == nullptr) return List.filled(urls.length, null);
  final script = settings.configuration;
  try {
    return [
      for (final uri in urls)
        () {
          final options = calloc<_AutoProxy>(), found = calloc<_ProxyInfo>();
          final input = uri.toString().toNativeUtf16();
          final scriptPointer = script == null || script.isEmpty ? nullptr : script.toNativeUtf16();
          try {
            options.ref.flags = scriptPointer != nullptr ? 2 : 1;
            options.ref.detection = 3;
            options.ref.url = scriptPointer;
            if (resolve(handle, input, options, found) == 0) return null;
            if (found.ref.type == 1) return 'DIRECT';
            return _proxyRule(uri, _text(found.ref.server), _text(found.ref.bypass));
          } finally {
            _release(free, found.ref.server);
            _release(free, found.ref.bypass);
            if (scriptPointer != nullptr) calloc.free(scriptPointer);
            calloc.free(input);
            calloc.free(options);
            calloc.free(found);
          }
        }(),
    ];
  } finally {
    close(handle);
  }
}

String? _proxyRule(Uri uri, String? configuration, String? bypass) {
  if (configuration == null || configuration.isEmpty) return null;
  if ((bypass ?? '').split(RegExp(r'[;\s]+')).where((s) => s.isNotEmpty).any((value) {
    if (value.toLowerCase() == '<local>') return !uri.host.contains('.');
    final escaped = value.split('*').map(RegExp.escape).join('.*');
    return RegExp('^' + escaped + r'$', caseSensitive: false).hasMatch(uri.host);
  }))
    return 'DIRECT';
  final configured = configuration.split(';').map((s) => s.trim()).where((s) => s.isNotEmpty);
  final matching = configured.where((s) => s.toLowerCase().startsWith(uri.scheme + '=')).firstOrNull;
  final address = matching?.split('=').last ?? configured.where((s) => !s.contains('=')).firstOrNull;
  if (address == null) return null;
  final proxy = Uri.tryParse(address.contains('://') ? address : 'http://' + address);
  if (proxy == null ||
      proxy.host.isEmpty ||
      proxy.scheme != 'http' ||
      proxy.userInfo.isNotEmpty ||
      proxy.port < 1 ||
      proxy.port > 65535)
    return null;
  final host = proxy.host.contains(':') ? '[' + proxy.host + ']' : proxy.host;
  return 'PROXY ' + host + ':' + (proxy.hasPort ? proxy.port : 80).toString();
}
