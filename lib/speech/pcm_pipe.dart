// libmpv's PCM output needs a name it can open. Both implementations are
// kernel pipes, never temporary sound files. Keep draining until mpv closes
// its writer, including during cancellation and mpv_terminate_destroy().
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

abstract class PcmPipe {
  static PcmPipe open() => Platform.isWindows ? _WindowsPipe() : _UnixPipe();

  String get path;
  int _read(Pointer<Uint8> data, int max);
  void _close();

  static const _block = 16384;
  late final _data = calloc<Uint8>(_block);
  int drain(Uint8List output, int offset) {
    // Don't monopolize the event loop even on a misbehaving input.
    for (var count = 0; count < 64; count++) {
      final size = _read(_data, _block);
      if (size <= 0) break;
      final end = min(output.length, offset + size);
      if (offset < end) output.setRange(offset, end, _data.asTypedList(size));
      offset += size;
    }
    return offset;
  }

  void close() {
    _close();
    _data.asTypedList(_block).fillRange(0, _block, 0);
    calloc.free(_data);
  }
}

class _WindowsPipe extends PcmPipe {
  static final _dll = DynamicLibrary.open('kernel32.dll');
  static final _create = _dll
      .lookupFunction<
        Pointer<Void> Function(Pointer<Utf16>, Uint32, Uint32, Uint32, Uint32, Uint32, Uint32, Pointer<Void>),
        Pointer<Void> Function(Pointer<Utf16>, int, int, int, int, int, int, Pointer<Void>)
      >('CreateNamedPipeW');
  static final _peek = _dll
      .lookupFunction<
        Int32 Function(
          Pointer<Void>,
          Pointer<Void>,
          Uint32,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Uint32>,
        ),
        int Function(Pointer<Void>, Pointer<Void>, int, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint32>)
      >('PeekNamedPipe');
  static final _readFile = _dll
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<Void>),
        int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)
      >('ReadFile');
  static final _closeHandle = _dll.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
    'CloseHandle',
  );

  @override
  late final String path;
  late final Pointer<Void> _handle;
  late final _size = calloc<Uint32>();

  _WindowsPipe() {
    final random = Random.secure();
    final id = List.generate(20, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    path = r'\\.\pipe\togata-' + id;
    // First instance only, inbound only, reject remote clients.
    _handle = using((a) => _create(path.toNativeUtf16(allocator: a), 0x80001, 8, 1, 0, 4096, 0, nullptr));
    if (_handle == Pointer<Void>.fromAddress(-1)) throw const FormatException('无法创建听译管道。');
  }

  @override
  int _read(Pointer<Uint8> data, int max) {
    if (_peek(_handle, nullptr, 0, nullptr, _size, nullptr) == 0 || _size.value == 0) return 0;
    return _readFile(_handle, data, min(max, _size.value), _size, nullptr) == 0 ? 0 : _size.value;
  }

  @override
  void _close() {
    _closeHandle(_handle);
    calloc.free(_size);
  }
}

class _UnixPipe extends PcmPipe {
  static final _libc = DynamicLibrary.process();
  static final _pipe = _libc.lookupFunction<Int32 Function(Pointer<Int32>), int Function(Pointer<Int32>)>(
    'pipe',
  );
  static final _fcntl = _libc
      .lookupFunction<Int32 Function(Int32, Int32, VarArgs<(Int32,)>), int Function(int, int, int)>('fcntl');
  static final _readFd = _libc
      .lookupFunction<IntPtr Function(Int32, Pointer<Uint8>, IntPtr), int Function(int, Pointer<Uint8>, int)>(
        'read',
      );
  static final _closeFd = _libc.lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  late final int _reader, _writer;

  _UnixPipe() {
    using((a) {
      final pair = a<Int32>(2);
      if (_pipe(pair) != 0) throw const FormatException('无法创建听译管道。');
      _reader = pair[0];
      _writer = pair[1];
    });
    final nonblocking = Platform.isAndroid || Platform.isLinux ? 0x800 : 4;
    // F_SETFL on the read end only. The writer must never drop samples.
    if (_fcntl(_reader, 4, nonblocking) < 0 || _fcntl(_reader, 2, 1) < 0 || _fcntl(_writer, 2, 1) < 0) {
      _close();
      throw const FormatException('无法配置听译管道。');
    }
  }

  @override
  String get path => Platform.isAndroid || Platform.isLinux ? '/proc/self/fd/$_writer' : '/dev/fd/$_writer';

  @override
  int _read(Pointer<Uint8> data, int max) => _readFd(_reader, data, max);

  @override
  void _close() {
    _closeFd(_reader);
    _closeFd(_writer);
  }
}
