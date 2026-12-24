import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:togata_next/environment.dart';
import 'package:togata_next/update.dart';

Future<void> main(List<String> arguments) async {
  if (arguments.length != 2) throw ArgumentError('package_check.dart archive.zip built-folder');
  final archive = File(arguments.first).absolute;
  final app = Directory(arguments.last).absolute;
  final work = Directory(p.normalize(p.join(app.parent.parent.path, '_work', 'win3')));
  await work.create(recursive: true);
  final check = await work.createTemp('unpack-');
  final staging = p.join(check.path, 'Togata');
  try {
    final version = WindowsUpdate(Paths(app.path, check.path)).currentVersion;
    extractWindowsBundle(archive.path, staging, version);
    final originals = _bundleFiles(app).toList();
    final files = Directory(staging).listSync(recursive: true, followLinks: false).whereType<File>();
    if (files.length != originals.length) throw StateError('Bundle does not match build file count');
    for (final file in originals) {
      final relative = p.relative(file.path, from: app.path);
      final unpacked = File(p.join(staging, relative));
      final before = await sha256.bind(file.openRead()).single;
      final after = await sha256.bind(unpacked.openRead()).single;
      if (before != after) throw StateError('Mismatched bytes: $relative');
    }
    stdout.writeln('Verified $version, ${files.length} files and SHA-256 after Windows extraction.');
  } finally {
    await check.delete(recursive: true);
  }
}

Iterable<File> _bundleFiles(Directory directory) sync* {
  for (final entry in directory.listSync(followLinks: false)) {
    final name = p.basename(entry.path).toLowerCase();
    if (name == Paths.portableProfileName || name == Paths.profileLinkName) continue;
    if (entry is Directory) {
      yield* _bundleFiles(entry);
    } else if (entry is File) {
      yield entry;
    }
  }
}
