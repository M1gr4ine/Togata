// Offline checks of Apple project, build and privacy configuration.
// Linking and playback still require the native Apple toolchain.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _read(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n');

void _requires(String text, Iterable<String> entries, String source) {
  for (final entry in entries) {
    expect(text, contains(entry), reason: '$source 缺少 $entry');
  }
}

String _capture(String text, String pattern) {
  final match = RegExp(pattern, multiLine: true).firstMatch(text);
  expect(match, isNotNull, reason: '未找到 $pattern');
  return match![1]!;
}

// Follow the IDs of the actual Runner phases and their file references.
// A file in the Xcode navigator or in RunnerTests alone is insufficient.
void _checkProject(String platform, List<String> files) {
  final project = _read('$platform/Runner.xcodeproj/project.pbxproj');
  String object(String id) => _capture(project, '^\\t\\t$id /\\* .*? \\*/ = \\{([\\s\\S]*?)^\\t\\t\\};');
  final runner = object(_capture(project, r'^\t\t(\w+) /\* Runner \*/ = \{\s+isa = PBXNativeTarget;'));
  String phase(String name) => object(_capture(runner, '(\\w+) /\\* $name \\*/'));
  final sources = phase('Sources');
  for (final file in files) {
    final name = RegExp.escape(file);
    final build = _capture(sources, '(\\w+) /\\* $name in Sources \\*/');
    final ref = _capture(project, '$build [^\\n]+isa = PBXBuildFile; fileRef = (\\w+) ');
    final type = file.endsWith('.m') ? 'sourcecode.c.objc' : 'sourcecode.swift';
    expect(project, matches(RegExp('$ref [^\\n]+isa = PBXFileReference; [^\\n]*= $type; path = $name;')));
    expect(File('$platform/Runner/$file').existsSync(), isTrue, reason: file);
  }
  final list = object(_capture(runner, r'buildConfigurationList = (\w+) '));
  for (final mode in ['Debug', 'Profile', 'Release']) {
    final settings = object(_capture(list, '(\\w+) /\\* $mode \\*/'));
    final config = platform == 'macos'
        ? 'AppInfo'
        : mode == 'Debug'
        ? 'Debug'
        : 'Release';
    expect(settings, contains('/* $config.xcconfig */'), reason: '$platform $mode');
  }
  final setting = platform == 'ios' ? 'IPHONEOS_DEPLOYMENT_TARGET' : 'MACOSX_DEPLOYMENT_TARGET';
  final build = _read('build-$platform.sh');
  final minOs = _capture(build, '$setting=([0-9.]+)');
  expect(project, contains('$setting = $minOs;'));
  if (platform == 'ios') {
    expect(phase('Frameworks'), contains('MPVKit in Frameworks'));
    _requires(phase('Resources'), ['content in Resources', 'licenses in Resources', 'LICENSE in Resources'], 'iOS');
    for (final config in ['Debug', 'Release']) {
      expect(_read('ios/Flutter/$config.xcconfig'), contains('#include "Togata.xcconfig"'));
    }
  } else {
    expect(phase('ShellScript'), contains('embed.sh'));
  }
}

void main() {
  final ios = _read('ios/Flutter/Togata.xcconfig');
  final mac = _read('macos/Runner/Configs/AppInfo.xcconfig');
  final buildIos = _read('build-ios.sh');
  final buildMac = _read('build-macos.sh');

  test('iOS Runner 包含通道、播放、核验、字幕和密钥实现以及 MPVKit', () {
    _checkProject('ios', [
      'AppDelegate.swift',
      'SceneDelegate.swift',
      'SecretVault.swift',
      'SubtitlePicker.swift',
      'MobilePlayer.swift',
      'MediaProbe.swift',
    ]);
    expect(buildIos, contains('--target lib/main_ios.dart'));
    expect(ios, contains('FLUTTER_TARGET = lib/main_ios.dart'));
  });

  test('macOS Runner 编译原生桥接和纹理代码，应用包包含同架构的独立中继', () {
    _checkProject('macos', ['AppDelegate.swift', 'MainFlutterWindow.swift', 'Desktop.m', 'Video.m']);
    _requires(mac, [
      'SWIFT_OBJC_BRIDGING_HEADER = Runner/Togata.h',
      '-lmpv',
      '-framework CoreVideo',
      '-framework UniformTypeIdentifiers',
      '-framework Network',
    ], 'macOS');
    _requires(buildMac, ['--target lib/main.dart', r'TOGATA_RUST_TARGET = $target', r'--target "$target"'], 'macOS');
    _requires(_read('macos/embed.sh'), [
      r'$TOGATA_RUST_TARGET/release/togata-stream',
      'Core-NOTICES.txt',
      'Rust-THIRD-PARTY-NOTICES.txt',
    ], 'embed.sh');
  });

  test('Apple 两端配置静态核心链接和动态符号导出', () {
    for (final config in [ios, mac]) {
      _requires(config, [
        '-Wl,-export_dynamic',
        'libtogata_core.a',
        'ENABLE_DEBUG_DYLIB = NO',
        'STRIP_INSTALLED_PRODUCT = NO',
        '-framework CFNetwork',
        '-framework CoreFoundation',
      ], 'Runner');
    }
    expect(mac, contains('-force_load'));
    for (final name in ['togata_core_command', 'togata_core_free']) {
      expect(ios, contains('-Wl,-u,_$name'));
    }
    final flags = _capture(
      ios,
      r'^OTHER_LDFLAGS = (.+)$',
    ).replaceAllMapped(RegExp(r'\$\((TOGATA_MPV_\w+)\)'), (m) => _capture(ios, '^${m[1]} = (.+)\$'));
    for (final name in [
      'mpv_client_api_version',
      'mpv_create',
      'mpv_initialize',
      'mpv_terminate_destroy',
      'mpv_set_option_string',
      'mpv_set_property_string',
      'mpv_get_property',
      'mpv_observe_property',
      'mpv_command_ret',
      'mpv_wait_event',
      'mpv_set_wakeup_callback',
      'mpv_free_node_contents',
      'mpv_error_string',
    ]) {
      expect(flags, contains('-Wl,-u,_$name'));
    }
  });

  test('Apple 平台声明本地网络用途，并保持 HTTP 与麦克风权限收敛', () {
    for (final platform in ['ios', 'macos']) {
      final plist = _read('$platform/Runner/Info.plist');
      expect(plist, contains('<key>NSLocalNetworkUsageDescription</key>'));
      expect(plist, isNot(contains('NSAllowsArbitraryLoads')));
      expect(plist, isNot(contains('NSMicrophoneUsageDescription')));
    }
  });

  test('Mac 上用原生工具解析 Xcode 工程、plist 和 Swift 语法', () async {
    for (final platform in ['ios', 'macos']) {
      final result = await Process.run('plutil', [
        '-lint',
        '$platform/Runner/Info.plist',
        '$platform/Runner.xcodeproj/project.pbxproj',
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
      final swift = Directory('$platform/Runner').listSync().map((f) => f.path).where((s) => s.endsWith('.swift'));
      final syntax = await Process.run('xcrun', ['swiftc', '-frontend', '-parse', ...swift]);
      expect(syntax.exitCode, 0, reason: syntax.stderr.toString());
    }
  }, skip: Platform.isMacOS ? false : '需要 Mac 上的 Xcode 工具链');
}
