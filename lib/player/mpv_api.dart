// The libmpv handle and every borrowed event live in the playback isolate.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef Handle = Pointer<Void>;
typedef _SetC = Int32 Function(Handle, Pointer<Utf8>, Pointer<Utf8>);
typedef _Set = int Function(Handle, Pointer<Utf8>, Pointer<Utf8>);
typedef _Notify = Void Function(Handle);

final class MpvEvent extends Struct {
  @Int32()
  external int id;
  @Int32()
  external int error;
  @Uint64()
  external int userData;
  external Pointer<Void> data;
}

final class FileEnd extends Struct {
  @Int32()
  external int reason;
  @Int32()
  external int error;
  @Int64()
  external int entry;
}

final class _Data extends Union {
  @Int64()
  external int integer;
  @Int32()
  external int flag;
  @Double()
  external double number;
  external Pointer<Utf8> text;
  external Pointer<_Fields> list;
}

final class _Fields extends Struct {
  @Int32()
  external int count;
  external Pointer<_Node> values;
  external Pointer<Pointer<Utf8>> keys;
}

final class _Node extends Struct {
  external _Data data;
  @Int32()
  external int format;

  Object? copy() {
    switch (format) {
      case 1:
        return data.text.toDartString();
      case 3:
        return data.flag != 0;
      case 4:
        return data.integer;
      case 5:
        return data.number;
      case 7:
        final fields = data.list.ref;
        return [for (var i = 0; i < fields.count; i++) fields.values[i].copy()];
      case 8:
        final fields = data.list.ref;
        return <String, dynamic>{
          for (var i = 0; i < fields.count; i++) fields.keys[i].toDartString(): fields.values[i].copy(),
        };
      default:
        return null;
    }
  }
}

class MpvApi implements Finalizable {
  MpvApi(String? file) : _dll = file == null ? DynamicLibrary.process() : DynamicLibrary.open(file) {
    if (_version() >> 16 != 2) throw StateError('需要 libmpv 2.x 接口。');
    _handle = _create();
    if (_handle == nullptr) throw StateError('无法创建 libmpv 播放器。');
  }

  final DynamicLibrary _dll;
  late final Handle _handle;
  late final _version = _dll.lookupFunction<UnsignedLong Function(), int Function()>(
    'mpv_client_api_version',
  );
  late final _create = _dll.lookupFunction<Handle Function(), Handle Function()>('mpv_create');
  late final _initialize = _dll.lookupFunction<Int32 Function(Handle), int Function(Handle)>(
    'mpv_initialize',
  );
  late final _terminate = _dll.lookupFunction<Void Function(Handle), void Function(Handle)>(
    'mpv_terminate_destroy',
  );
  late final _option = _dll.lookupFunction<_SetC, _Set>('mpv_set_option_string');
  late final _set = _dll.lookupFunction<_SetC, _Set>('mpv_set_property_string');
  late final _get = _dll
      .lookupFunction<
        Int32 Function(Handle, Pointer<Utf8>, Int32, Pointer<Void>),
        int Function(Handle, Pointer<Utf8>, int, Pointer<Void>)
      >('mpv_get_property');
  late final _command = _dll
      .lookupFunction<
        Int32 Function(Handle, Pointer<Pointer<Utf8>>, Pointer<_Node>),
        int Function(Handle, Pointer<Pointer<Utf8>>, Pointer<_Node>)
      >('mpv_command_ret');
  late final _observe = _dll
      .lookupFunction<
        Int32 Function(Handle, Uint64, Pointer<Utf8>, Int32),
        int Function(Handle, int, Pointer<Utf8>, int)
      >('mpv_observe_property');
  late final _events = _dll
      .lookupFunction<Pointer<MpvEvent> Function(Handle, Double), Pointer<MpvEvent> Function(Handle, double)>(
        'mpv_wait_event',
      );
  late final _wakeup = _dll
      .lookupFunction<
        Void Function(Handle, Pointer<NativeFunction<_Notify>>, Handle),
        void Function(Handle, Pointer<NativeFunction<_Notify>>, Handle)
      >('mpv_set_wakeup_callback');
  late final _freeNode = _dll.lookupFunction<Void Function(Pointer<_Node>), void Function(Pointer<_Node>)>(
    'mpv_free_node_contents',
  );
  late final _error = _dll.lookupFunction<Pointer<Utf8> Function(Int32), Pointer<Utf8> Function(int)>(
    'mpv_error_string',
  );

  final _names = <String, Pointer<Utf8>>{};
  final _scratch = calloc<Double>();
  NativeCallable<_Notify>? _notification;
  Timer? _poll;
  NativeFinalizer? _finalizer;
  Handle? _surface;
  static final _android = DynamicLibrary.open('libtogata_core.so');
  static final _destroySurface = _android.lookup<NativeFunction<_Notify>>('togata_destroy_player');
  static final _detached = _android.lookupFunction<Bool Function(Handle), bool Function(Handle)>(
    'togata_player_detached',
  );
  static final _playerFinalizer = NativeFinalizer(_destroySurface);
  static final _probeFinalizer = NativeFinalizer(
    DynamicLibrary.open('libmpv.so').lookup<NativeFunction<_Notify>>('mpv_terminate_destroy'),
  );
  bool get detached => _surface != null && _detached(_surface!);
  void Function()? _detachTexture;

  void attachTexture() {
    final host = DynamicLibrary.executable();
    final attach = host.lookupFunction<Int32 Function(Handle), int Function(Handle)>('attachVideo');
    final detach = host.lookupFunction<Void Function(), void Function()>('detachVideo');
    _check(attach(_handle), '初始化视频纹理');
    _detachTexture = detach;
  }

  Pointer<Utf8> _name(String key) => _names.putIfAbsent(key, () => key.toNativeUtf8());
  String error(int code) => _error(code).toDartString();
  void _check(int code, String operation) {
    if (code < 0) throw StateError('$operation：' + error(code));
  }

  void start(
    Map<String, String> options,
    void Function() onEvent, {
    List<String> disableOptional = const [],
    bool poll = false,
    bool watchSubtitleTiming = false,
  }) {
    if (Platform.isAndroid) {
      // Flutter can tear down an isolate without running its Dart dispose().
      if (options['wid'] case final wid?) {
        final bind = _android.lookupFunction<Handle Function(Int64, Handle), Handle Function(int, Handle)>(
          'togata_bind_player',
        );
        final bound = bind(int.parse(wid), _handle);
        if (bound == nullptr) throw StateError('视频窗口已关闭。');
        _surface = bound;
      }
      _finalizer = _surface == null ? _probeFinalizer : _playerFinalizer;
      _finalizer!.attach(this, _surface ?? _handle, detach: this);
    }
    for (final item in options.entries) {
      using(
        (a) => _check(_option(_handle, _name(item.key), item.value.toNativeUtf8(allocator: a)), item.key),
      );
    }
    // Android builds can omit scripting and cURL entirely (MPV_ERROR_OPTION_NOT_FOUND).
    for (final key in disableOptional) {
      final result = _option(_handle, _name(key), _name('no'));
      if (result != -5) _check(result, key);
    }
    _check(_initialize(_handle), '初始化播放器');
    final observed = ['track-list', 'pause', 'paused-for-cache', 'mute', 'speed', 'volume', 'sub-delay'];
    for (var i = 0; i < observed.length; i++) {
      _check(_observe(_handle, i + 1, _name(observed[i]), 0), observed[i]);
    }
    if (watchSubtitleTiming) {
      for (final (key, format) in [('sub-start', 5), ('sub-end', 5), ('sub-text', 1)]) {
        _check(_observe(_handle, 0, _name(key), format), key);
      }
    }
    if (poll) {
      // No callbacks into a detached Flutter engine from Android decoder threads.
      _poll = Timer.periodic(const Duration(milliseconds: 40), (_) => onEvent());
    } else {
      _notification = NativeCallable<_Notify>.listener((Handle _) => onEvent());
      _wakeup(_handle, _notification!.nativeFunction, nullptr);
    }
  }

  MpvEvent nextEvent() => _events(_handle, 0).ref;

  void set(String key, Object value) => using((a) {
    final text = value is bool ? (value ? 'yes' : 'no') : value.toString();
    _check(_set(_handle, _name(key), text.toNativeUtf8(allocator: a)), key);
  });

  double number(String key, [double missing = 0]) {
    if (_get(_handle, _name(key), 5, _scratch.cast()) < 0) return missing;
    return _scratch.value;
  }

  bool flag(String key) =>
      _get(_handle, _name(key), 3, _scratch.cast()) >= 0 && _scratch.cast<Int32>().value != 0;

  Object? property(String key) => using((a) {
    final node = a<_Node>();
    if (_get(_handle, _name(key), 6, node.cast()) < 0) return null;
    try {
      return node.ref.copy();
    } finally {
      _freeNode(node);
    }
  });

  // Keep past dialogue separate so it cannot crowd the current cue out of the window.
  List<Map<String, dynamic>> cues(double at, {bool context = false}) => using((a) {
    final lines = <Map<String, dynamic>>[];
    final previous = <Map<String, dynamic>>[];
    final from = context ? at - 45 : at;
    final to = at + (context ? 45 : 20);
    final node = a<_Node>();
    if (_get(_handle, _name('sub-lines'), 6, node.cast()) < 0) return lines;
    try {
      if (node.ref.format != 7) return lines;
      final items = node.ref.data.list.ref;
      for (var i = 0; i < items.count && lines.length < 64; ++i) {
        final item = items.values[i];
        if (item.format != 8) continue;
        final fields = item.data.list.ref;
        // mpv exposes no index by time. Check numeric fields before copying text.
        double start = -1, end = -1;
        Pointer<Utf8> text = nullptr;
        for (var j = 0; j < fields.count; ++j) {
          final field = fields.values[j];
          switch (fields.keys[j].toDartString()) {
            case 'start' when field.format == 5:
              start = field.data.number;
            case 'end' when field.format == 5:
              end = field.data.number;
            case 'text' when field.format == 1:
              text = field.data.text;
          }
        }
        if (start >= 0 && start <= to && end > from && end > start && end <= 86400 && text != nullptr) {
          final content = text.toDartString().trim();
          if (content.isNotEmpty && content.length <= 640) {
            final row = {'start': start, 'end': end, 'text': content};
            if (end <= at) {
              if (previous.length == 12) previous.removeAt(0);
              previous.add(row);
            } else {
              lines.add(row);
            }
          }
        }
      }
      return previous.isEmpty ? lines : [...previous, ...lines];
    } finally {
      _freeNode(node);
    }
  });

  Pointer<Pointer<Utf8>> _argv(List<String> args, Arena a) {
    final argv = a<Pointer<Utf8>>(args.length + 1);
    for (var i = 0; i < args.length; i++) {
      if (args[i].contains('\x00')) throw const FormatException('参数含空字符。');
      argv[i] = args[i].toNativeUtf8(allocator: a);
    }
    argv[args.length] = nullptr;
    return argv;
  }

  Object? command(List<String> args) => using((a) {
    final result = a<_Node>();
    _check(_command(_handle, _argv(args, a), result), args.first);
    try {
      return result.ref.copy();
    } finally {
      _freeNode(result);
    }
  });

  void dispose() {
    _poll?.cancel();
    if (_notification != null) _wakeup(_handle, nullptr, nullptr);
    _detachTexture?.call();
    _finalizer?.detach(this);
    if (_surface case final bound?) {
      _destroySurface.asFunction<void Function(Handle)>()(bound);
    } else {
      _terminate(_handle);
    }
    _notification?.close();
    for (final name in _names.values) {
      malloc.free(name);
    }
    calloc.free(_scratch);
  }
}
