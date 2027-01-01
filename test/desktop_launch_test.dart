import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/main.dart' show openDesktopProfile;
import 'package:togata/profile.dart';

class _Windows extends Fake implements Desktop {
  final registered = <String?>[];
  final activations = <String>[];
  bool missFirst = false;

  @override
  void setProfileWindow(String? path) => registered.add(path);

  @override
  bool activateProfileWindow(String path) {
    activations.add(path);
    return registered.lastOrNull == path && !(missFirst && activations.length == 1);
  }
}

void main() {
  late Directory sandbox;
  late Paths portable;
  late _Windows windows;

  setUp(() async {
    final work = await Directory(p.absolute('_work', 'desktop-launch')).create(recursive: true);
    sandbox = await work.createTemp('启动 测试 ');
    addTearDown(() => sandbox.delete(recursive: true));
    portable = Paths.fromArgs([], executable: p.join(sandbox.path, 'Togata.exe'));
    windows = _Windows();
  });

  Future<Profile?> launch(Paths paths, {List<String> args = const [], bool upgrading = false}) async {
    final profile = await openDesktopProfile(paths, windows, args, upgrading: upgrading);
    if (profile != null) addTearDown(profile.close);
    return profile;
  }

  test('快捷方式与相对绑定指向同一份资料，窗口稍晚注册也只唤回原实例', () async {
    final exe = portable.exe('Togata.exe');
    final shortcut = Paths.fromArgs(['--profile', portable.profile], executable: exe);
    expect(await launch(shortcut), isNotNull);
    await File(portable.exe('userdata.path')).writeAsString('userdata');
    final linked = Paths.fromArgs([], executable: exe);
    windows.missFirst = true;
    expect(await launch(linked), isNull);
    expect(windows.registered, [shortcut.profile]);
    expect(windows.activations, [shortcut.profile, shortcut.profile]);
    await expectLater(Profile.open(linked), throwsA(isA<ProfileInUse>()));
  }, skip: !Platform.isWindows);

  test('同一程序可以分别打开两个资料目录', () async {
    final other = Paths(portable.installation, p.join(sandbox.path, '其他资料'));
    expect(await launch(portable), isNotNull);
    expect(await launch(other), isNotNull);
    expect(windows.registered, [portable.profile, other.profile]);
    expect(windows.activations, isEmpty);
  });

  test('退出和读取失败都注销窗口，允许下一次启动接管', () async {
    final owner = await launch(portable);
    await owner!.close();
    expect(windows.registered, [portable.profile, null]);
    final library = File(portable.library);
    await library.writeAsString('{');
    await expectLater(launch(portable), throwsFormatException);
    expect(windows.registered, [portable.profile, null, portable.profile, null]);
    await library.writeAsString('{}');
    expect(await launch(portable), isNotNull);
    expect(windows.activations, isEmpty);
  });

  test('资料占用时保留文件、链接和后台检查的原有报错，不触发唤回', () async {
    await launch(portable);
    for (final arg in ['影片.mp4', 'https://example.invalid/movie', '--background-check']) {
      await expectLater(launch(portable, args: [arg]), throwsA(isA<ProfileInUse>()));
    }
    expect(windows.activations, isEmpty);
    expect(windows.registered, [portable.profile]);
  }, skip: !Platform.isWindows);

  test('后台检查与 macOS 启动不注册 Windows 窗口', () async {
    expect(await launch(portable, args: ['--background-check']), isNotNull);
    final mac = Paths.fromArgs([], executable: portable.exe('Togata'), macOSHome: sandbox.path);
    expect(await launch(mac), isNotNull);
    expect(windows.registered, isEmpty);
    expect(windows.activations, isEmpty);
  });

  test('锁由不可唤回的进程持有时，保留资料占用错误', () async {
    final owner = await Profile.open(portable);
    addTearDown(owner.close);
    await expectLater(launch(portable), throwsA(isA<ProfileInUse>()));
    expect(windows.activations, isNotEmpty);
    expect(windows.registered, isEmpty);
  }, skip: !Platform.isWindows);

  test('升级重启等待旧进程释放片库锁，接管后才能被快捷方式唤回', () async {
    final old = await Profile.open(portable);
    final restart = launch(portable, upgrading: true);
    try {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(windows.registered, isEmpty);
      expect(windows.activations, isEmpty);
    } finally {
      await old.close();
    }
    expect(await restart, isNotNull);
    expect(windows.registered, [portable.profile]);
    expect(await launch(portable), isNull);
    expect(windows.activations, [portable.profile]);
  }, skip: !Platform.isWindows);
}
