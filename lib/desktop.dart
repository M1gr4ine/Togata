import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:ffi/ffi.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;

import 'catalog/catalog.dart' show publicWeb;

final desktopModifier = Platform.isMacOS ? '⌘' : 'Ctrl+';

typedef _WindowSignal = Void Function(Int32, Pointer<Utf16>);
typedef _Bounds = Void Function(Int32, Int32, Int32, Int32, Int32, Int32, Int32, Pointer<Int32>, Int32);

class Desktop {
  Desktop(this.onOpen, this.onImport, this.onClose, this.onWindowChanged) {
    _signal = NativeCallable<_WindowSignal>.listener(_event);
    if (Platform.isMacOS) {
      // Finder can launch the app by opening a film before Studio is mounted.
      WidgetsBinding.instance.addPostFrameCallback((_) => _subscribe(_signal.nativeFunction));
    } else {
      _subscribe(_signal.nativeFunction);
    }
  }

  final void Function(String) onOpen;
  final void Function(List<String>) onImport;
  final void Function({required bool quit}) onClose;
  final void Function() onWindowChanged;
  void Function()? onNetworkChanged;
  void Function(Object)? onVideoFailure;
  bool full = false, maximized = false;
  bool mini = false;
  Rect? monitorFrame;
  final _host = DynamicLibrary.executable();
  late final NativeCallable<_WindowSignal> _signal;
  late Completer<String?> _folderPicker;
  late Completer<void> _tray;
  late final _subscribe = _host
      .lookupFunction<
        Void Function(Pointer<NativeFunction<_WindowSignal>>),
        void Function(Pointer<NativeFunction<_WindowSignal>>)
      >('listenWindow');
  late final _command = _host.lookupFunction<Void Function(Int32), void Function(int)>('windowCommand');
  static final _openWebsite = DynamicLibrary.executable()
      .lookupFunction<Int32 Function(Pointer<Utf16>), int Function(Pointer<Utf16>)>('openWebsite');
  late final _bounds = _host
      .lookupFunction<_Bounds, void Function(int, int, int, int, int, int, int, Pointer<Int32>, int)>(
        'videoBounds',
      );
  late final _vault = _host
      .lookupFunction<
        Int32 Function(Int32, Pointer<Uint8>, Uint32, Pointer<Pointer<Uint8>>),
        int Function(int, Pointer<Uint8>, int, Pointer<Pointer<Uint8>>)
      >('protectSettings');
  late final _free = Platform.isMacOS
      ? malloc.free
      : DynamicLibrary.open('ole32.dll')
            .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('CoTaskMemFree');
  late final video = _videoTarget();
  int _videoTarget() {
    final target = _host.lookupFunction<IntPtr Function(), int Function()>('videoWindow')();
    if (target == 0) throw StateError('无法创建视频画面。');
    return target;
  }

  late final budget = _host.lookupFunction<Int32 Function(), int Function()>('cacheBudget')();
  late final _frame = _host.lookupFunction<Int32 Function(Pointer<Int32>), int Function(Pointer<Int32>)>(
    'monitorFrame',
  );

  void _event(int event, Pointer<Utf16> argument) {
    switch (event) {
      case 1 || 10:
        final file = argument.toDartString();
        _free(argument.cast());
        if (event == 10) {
          onImport(file.split('\n'));
        } else {
          onOpen(file);
        }
      case 11:
        throw StateError('无法打开选择窗口，请检查文件名或减少一次选择的数量。');
      case 12:
        onVideoFailure?.call(StateError('无法渲染视频帧，请退出放映后检查 libmpv 和可用内存。'));
      case 13:
        onNetworkChanged?.call();
      case 14:
        final path = argument == nullptr ? null : argument.toDartString();
        if (argument != nullptr) _free(argument.cast());
        _folderPicker.complete(path);
      case 15:
        _folderPicker.completeError(StateError('无法选择下载文件夹，请重试。'));
      case 2 || 16:
        onClose(quit: event == 16);
      case 17:
        _tray.completeError(StateError('无法创建后台图标，窗口已保留。请重新选择关闭方式。'));
      case 18:
        _tray.complete();
      case 19 || 20:
        mini = event == 19;
        onWindowChanged();
      case 21:
        throw StateError('托盘图标无法恢复，已重新打开窗口。');
      case 4 || 5:
        full = event == 4;
        onWindowChanged();
      case 6 || 7:
        maximized = event == 6;
        monitorFrame = maximized
            ? using((a) {
                final rect = a<Int32>(4);
                if (_frame(rect) == 0) throw StateError('无法获取显示器尺寸。');
                return Rect.fromLTRB(
                  rect[0].toDouble(),
                  rect[1].toDouble(),
                  rect[2].toDouble(),
                  rect[3].toDouble(),
                );
              })
            : null;
        onWindowChanged();
    }
  }

  void minimize() => _command(1);
  Future<void> hideToTray() {
    _tray = Completer<void>();
    _command(12);
    return _tray.future;
  }

  void restoreFromTray() => _command(13);
  void setProfileWindow(String? path) => using((a) {
    final register = _host.lookupFunction<Void Function(Pointer<Utf16>), void Function(Pointer<Utf16>)>(
      'setProfileWindow',
    );
    register(path?.toNativeUtf16(allocator: a) ?? nullptr);
  });

  bool activateProfileWindow(String path) => using((a) {
    final activate = _host.lookupFunction<Int32 Function(Pointer<Utf16>), int Function(Pointer<Utf16>)>(
      'activateProfileWindow',
    );
    return activate(path.toNativeUtf16(allocator: a)) != 0;
  });

  void miniPlayer(bool enabled) => _command(enabled ? 14 : 15);
  void maximize() => _command(2);
  void fullscreen() => _command(4);
  void drag() => _command(5);
  void pick({bool subtitle = false}) => _command(subtitle ? 7 : 6);
  void pickMovies() => _command(10);
  Future<String?> pickDownloadFolder() {
    _folderPicker = Completer<String?>();
    _command(11);
    return _folderPicker.future;
  }

  static void openWebsite(String url) {
    final address = publicWeb(url);
    if (address == null) throw const FormatException('只支持公开的 HTTP(S) 网页。');
    final opened = using((a) => _openWebsite(address.toString().toNativeUtf16(allocator: a)));
    if (opened == 0) throw StateError('无法用浏览器打开影片官网。');
  }

  String get desktopFolder => using((a) {
    final folder = DynamicLibrary.open('shell32.dll')
        .lookupFunction<
          Int32 Function(IntPtr, Int32, IntPtr, Uint32, Pointer<Utf16>),
          int Function(int, int, int, int, Pointer<Utf16>)
        >('SHGetFolderPathW');
    final buffer = a<Uint16>(260).cast<Utf16>();
    if (folder(0, 16, 0, 0, buffer) != 0) throw StateError('无法读取桌面目录。');
    return buffer.toDartString();
  });
  void keepAwake(bool on) => _command(on ? 8 : 9);
  void close() {
    onNetworkChanged = null;
    _subscribe(nullptr);
    _signal.close();
    _command(3);
  }

  (Rect, int, int, int)? _last;
  final _covers = <Object, (Rect, double)>{};

  void coverVideo(Object key, Rect? pixels, double radius) {
    if (Platform.isMacOS) return;
    if (pixels == null) {
      if (_covers.remove(key) == null) return;
    } else {
      final cover = (pixels, radius);
      if (_covers[key] == cover) return;
      _covers[key] = cover;
    }
    final last = _last;
    if (last == null || last.$1.isEmpty) return;
    final (frame, top, bottom, right) = last;
    _layout(frame, top, bottom, right);
  }

  void showVideo(Rect pixels, {int top = 0, int bottom = 0, int right = 0}) {
    if (Platform.isMacOS) return;
    final current = (pixels, top, bottom, right);
    if (current == _last) return;
    _last = current;
    _layout(pixels, top, bottom, right);
  }

  void _layout(Rect pixels, int top, int bottom, int right) => using((arena) {
    // Match runner.cpp's Cutout. Flutter reports physical window coordinates;
    // the video child can extend beyond the work area when maximized.
    final count = pixels.isEmpty ? 0 : _covers.length;
    final Pointer<Int32> regions = count == 0 ? nullptr : arena<Int32>(count * 5);
    if (count > 0) {
      var i = 0;
      for (final (box, radius) in _covers.values) {
        regions[i++] = box.left.floor() - pixels.left.round();
        regions[i++] = box.top.floor() - pixels.top.round();
        regions[i++] = box.right.ceil() - pixels.left.round();
        regions[i++] = box.bottom.ceil() - pixels.top.round();
        regions[i++] = (radius * 2).round();
      }
    }
    _bounds(
      pixels.left.round(),
      pixels.top.round(),
      pixels.width.round(),
      pixels.height.round(),
      top,
      bottom,
      right,
      regions,
      count,
    );
  });

  Uint8List protect(Uint8List bytes, {required bool decrypt}) => using((a) {
    final input = a<Uint8>(bytes.length);
    final output = a<Pointer<Uint8>>();
    final temp = input.asTypedList(bytes.length)..setAll(0, bytes);
    final len = _vault(decrypt ? 1 : 0, input, bytes.length, output);
    temp.fillRange(0, temp.length, 0);
    if (len <= 0) throw StateError('无法处理本机的翻译配置，错误码 $len');
    final result = output.value.asTypedList(len);
    final copy = Uint8List.fromList(result);
    result.fillRange(0, result.length, 0);
    _free(output.value.cast());
    return copy;
  });
}
