part of 'update.dart';

// Older updaters left no receipt. Only recognise the exact layout they produced.
// The ZIP allowlist also permits arbitrary images, subtitles and video, so it is
// deliberately not used to decide what may be removed.
const _installedFiles = {
  ...windowsUpdateRequiredFiles,
  '使用说明.md',
  'content/images/discover/tmdb.png',
  'content/licenses/Apache-2.0.txt',
  'content/stations/douban-ids.json',
  'content/stations/douban-scores.json',
  'content/stations/movie-ids.json',
  'data/flutter_assets/NativeAssetsManifest.json',
  'data/flutter_assets/fonts/MaterialIcons-Regular.otf',
  'data/flutter_assets/packages/material_ui/shaders/ink_sparkle.frag',
  'data/flutter_assets/shaders/ink_sparkle.frag',
  'data/flutter_assets/shaders/stretch_effect.frag',
};
final _collisionSuffix = RegExp(r'-[0-9a-f]{8}$');

String? _updateVersion(String directory) {
  final name = p.basename(directory);
  if (!name.startsWith('Togata-')) return null;
  final version = name.substring('Togata-'.length).replaceFirst(_collisionSuffix, '');
  return _releaseTag.hasMatch('v$version') ? version : null;
}

typedef _Installation = ({Set<String> files, List<Directory> directories});

// Walk one level at a time. Never descend into userdata, a junction, or a
// directory which isn't part of a known Windows distribution.
Future<_Installation?> _inspectInstallation(String root, Paths paths) async {
  if (!await _regular(root, FileSystemEntityType.directory)) return null;
  final reference = File(p.join(root, Paths.profileLinkName));
  if (!await _regular(reference.path, FileSystemEntityType.file) || await reference.length() > 32768) {
    return null;
  }
  // Do not follow a different installation's profile onto a network share.
  final linked = (await reference.readAsString()).trim();
  if (linked.isEmpty || p.isRootRelative(linked) || !p.equals(p.join(root, linked), paths.profile)) {
    return null;
  }

  final files = <String>{};
  final directories = [Directory(root)];
  for (var i = 0; i < directories.length; i++) {
    await for (final entry in directories[i].list(followLinks: false)) {
      final name = p.split(p.relative(entry.path, from: root)).join('/');
      if (entry is Directory &&
          _installedFiles.any((file) => file.startsWith('$name/')) &&
          await _regular(entry.path, FileSystemEntityType.directory)) {
        directories.add(entry);
      } else if (entry is File &&
          (name == Paths.profileLinkName || _installedFiles.contains(name)) &&
          await _regular(entry.path, FileSystemEntityType.file)) {
        if (name != Paths.profileLinkName) files.add(name);
      } else {
        return null;
      }
    }
  }
  if (!files.containsAll(windowsUpdateRequiredFiles) ||
      !_windowsBinaries.every((name) => _x64Pe(p.join(root, name)))) {
    return null;
  }
  return (files: files, directories: directories);
}

Future<bool> _identicalFiles(String root, String other, Set<String> names) => Isolate.run(() async {
  for (final name in names) {
    final a = File(p.join(root, name)), b = File(p.join(other, name));
    if (await a.length() != await b.length() ||
        await sha256.bind(a.openRead()).single != await sha256.bind(b.openRead()).single) {
      return false;
    }
  }
  return true;
});

Future<String?> _findPreparedUpdate(String parent, String version, String staging, Paths paths) async {
  final names = <String>{};
  await for (final entry in Directory(staging).list(recursive: true, followLinks: false)) {
    if (entry is File) names.add(p.split(p.relative(entry.path, from: staging)).join('/'));
  }
  await for (final entry in Directory(parent).list(followLinks: false)) {
    if (entry is! Directory || _updateVersion(entry.path) != version) continue;
    try {
      final existing = await _inspectInstallation(entry.path, paths);
      if (existing != null &&
          existing.files.length == names.length &&
          existing.files.containsAll(names) &&
          await _identicalFiles(entry.path, staging, names)) {
        return entry.path;
      }
    } on FileSystemException {
      continue;
    } on FormatException {
      continue;
    }
  }
  return null;
}

extension WindowsUpdateCleanup on WindowsUpdate {
  bool get isManagedInstallation => _updateVersion(paths.installation) == currentVersion;

  /// Called after the library has opened and any shortcut prompt has completed.
  /// A normal launch retries installations still in use during the last restart.
  Future<int> cleanupPrevious({required String desktop}) async {
    if (!isManagedInstallation || desktop.isEmpty) return 0;
    final current = p.normalize(p.absolute(paths.installation));
    final parent = p.dirname(current);
    final order = _versionOrder(_releaseTag.firstMatch('v$currentVersion')!);
    final candidates = <String, String>{};
    if (!await _regular(parent, FileSystemEntityType.directory)) return 0;
    await for (final entry in Directory(parent).list(followLinks: false)) {
      if (entry is! Directory || p.equals(current, entry.path)) continue;
      final version = _updateVersion(entry.path);
      if (version == null || _isNewer(_versionOrder(_releaseTag.firstMatch('v$version')!), order)) continue;
      candidates[entry.path] = version;
    }
    if (candidates.isEmpty) return 0;
    final active = await _inspectInstallation(current, paths);
    final exe = p.join(current, 'Togata.exe');
    if (active == null || _readVersion(exe) != currentVersion) return 0;

    // A declined redirect, a broken link or an unreadable desktop must never
    // leave the user's entry point pointing at a removed installation.
    if (!await Directory(desktop).exists()) return 0;
    final protected = <String>[];
    for (final name in const ['Togata.lnk', 'Togata Beta.lnk']) {
      final shortcut = p.join(desktop, name);
      if (await FileSystemEntity.type(shortcut, followLinks: false) == FileSystemEntityType.notFound)
        continue;
      if (!Platform.isWindows || !await _regular(shortcut, FileSystemEntityType.file)) return 0;
      final target = await WindowsUpdate._shortcutTarget(shortcut);
      if (target == null || !p.isAbsolute(target) || p.isRootRelative(target)) return 0;
      protected.add(await File(target).resolveSymbolicLinks());
    }

    final profile = await Directory(paths.profile).resolveSymbolicLinks();
    var removed = 0;
    for (final MapEntry(key: root, value: version) in candidates.entries) {
      try {
        if (!await _regular(root, FileSystemEntityType.directory)) continue;
        final real = await Directory(root).resolveSymbolicLinks();
        if (protected.any((target) => p.isWithin(real, target))) continue;
        if (p.equals(real, profile) || p.isWithin(real, profile) || p.isWithin(profile, real)) continue;
        final old = await _inspectInstallation(root, paths);
        if (old == null || _readVersion(p.join(root, 'Togata.exe')) != version) continue;
        if (version == currentVersion &&
            (old.files.length != active.files.length ||
                !active.files.containsAll(old.files) ||
                !await _identicalFiles(root, current, old.files))) {
          continue;
        }
        final files = [
          for (final name in {'Togata.exe', ...old.files, Paths.profileLinkName}) File(p.join(root, name)),
        ];
        if (Platform.isWindows &&
            (!old.directories.every((dir) => _plainDirectory(dir.path)) ||
                !files.every((file) => _canRemove(file.path))))
          continue;
        // Delete the executable first so an active process blocks the entire
        // cleanup. Never recursively remove uninspected or newly arrived files.
        for (final file in files) {
          await file.delete();
        }
        for (final directory in old.directories.reversed) {
          await directory.delete();
        }
        removed++;
      } on FileSystemException {
        continue;
      } on FormatException {
        continue;
      }
    }
    return removed;
  }
}

final _openFile = _kernel
    .lookupFunction<
      IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr),
      int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
    >('CreateFileW');
final _closeFile = _kernel.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');

bool _plainDirectory(String path) => using((arena) {
  final flags = _attributes(path.toNativeUtf16(allocator: arena));
  return flags & 0x410 == 0x10; // Directory, no reparse point.
});

// Probe for exclusive DELETE access without modifying or truncating the file.
bool _canRemove(String path) => using((arena) {
  final name = path.toNativeUtf16(allocator: arena);
  if (_attributes(name) & 0x411 != 0) return false; // Read-only, directory or reparse point.
  final handle = _openFile(name, 0x10000, 0, nullptr, 3, 0x200000, 0);
  if (handle == -1) return false;
  return _closeFile(handle) != 0;
});
