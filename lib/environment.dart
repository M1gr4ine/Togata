import 'dart:io';

import 'package:path/path.dart' as p;

class Paths {
  Paths(
    this.installation,
    this.profile, {
    this.diagnostics = false,
    this.offlineCovers = false,
    this.linkedProfile = false,
    this.macOS = false,
  });

  factory Paths.fromArgs(List<String> arguments, {String? executable, String? macOSHome}) {
    final installation = p.dirname(p.normalize(executable ?? Platform.resolvedExecutable));
    final data = arguments.indexOf('--profile');
    final link = File(p.join(installation, profileLinkName));
    var profile = p.join(installation, portableProfileName);
    var linked = false;
    if (data != -1) {
      if (data + 1 == arguments.length ||
          !p.isAbsolute(arguments[data + 1]) ||
          p.isRootRelative(arguments[data + 1])) {
        throw const FormatException('--profile 后面需要数据目录的绝对路径。');
      }
      profile = p.normalize(arguments[data + 1]);
    } else if (macOSHome != null) {
      profile = p.join(macOSHome, 'Library', 'Application Support', 'Togata');
    } else if (FileSystemEntity.typeSync(link.path, followLinks: false) != FileSystemEntityType.notFound) {
      final reference = link.readAsStringSync().trim();
      if (reference.isEmpty || _controlCharacters.hasMatch(reference) || p.isRootRelative(reference)) {
        throw FormatException('请在 ${link.path} 中填写一行有效的数据目录路径。');
      }
      profile = p.normalize(p.join(installation, reference));
      if (!Directory(profile).existsSync()) {
        throw FileSystemException('找不到已绑定的数据目录。请恢复原目录，或修改 ${link.path}。', profile);
      }
      linked = true;
    }
    return Paths(
      installation,
      profile,
      diagnostics: arguments.contains('--diagnostics'),
      offlineCovers: arguments.contains('--offline-covers'),
      linkedProfile: linked,
      macOS: macOSHome != null,
    );
  }

  static const portableProfileName = 'userdata';
  static const profileLinkName = 'userdata.path';
  static final _controlCharacters = RegExp(r'[\x00-\x1f\x7f]');
  final String installation;
  final String profile;
  final bool diagnostics, offlineCovers, linkedProfile, macOS;
  String get content =>
      macOS ? p.join(p.dirname(installation), 'Resources', 'content') : p.join(installation, 'content');
  String get frames => p.join(profile, 'screenshots');
  String get cache => p.join(profile, 'posters');
  String get library => p.join(profile, 'library.json');
  String get secrets => p.join(profile, 'translation-api.dat');

  bool sameProfile(Paths other) =>
      p.equals(profile, other.profile) ||
      Directory(profile).existsSync() &&
          p.equals(
            Directory(profile).resolveSymbolicLinksSync(),
            Directory(other.profile).resolveSymbolicLinksSync(),
          );

  String asset(String relative) {
    final absolute = p.normalize(p.join(content, relative));
    if (!p.isWithin(content, absolute)) {
      throw const FormatException('片库路径超出内容目录。');
    }
    return absolute;
  }

  String exe(String file) => p.join(installation, file);

  static final lifetime = Stopwatch()..start();
  void log(String message) {
    if (!diagnostics) return;
    final ms = (lifetime.elapsedMicroseconds / 1000).toStringAsFixed(2);
    File(p.join(profile, 'timing.log')).writeAsStringSync('$ms ms $message\n', mode: FileMode.append);
  }
}
