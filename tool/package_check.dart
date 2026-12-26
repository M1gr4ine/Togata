import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:togata/environment.dart';
import 'package:togata/update.dart';

Future<void> main(List<String> arguments) async {
  if (arguments.length != 2) throw ArgumentError('package_check.dart archive.zip built-folder');
  final archive = File(arguments.first).absolute;
  final app = Directory(arguments.last).absolute;
  final work = Directory(p.normalize(p.join(app.parent.parent.path, '_work', 'win3')));
  await work.create(recursive: true);
  final check = await work.createTemp('unpack-');
  final staging = p.join(check.path, 'Togata');
  try {
    extractWindowsBundle(archive.path, staging, desktopVersion);
    final count = await verifyWindowsBundleFiles(app, Directory(staging));
    stdout.writeln('Verified $desktopVersion, $count files and SHA-256 after Windows extraction.');
  } finally {
    await check.delete(recursive: true);
  }
}

// Compare exact names as well as bytes, even on a case-insensitive filesystem.
Future<int> verifyWindowsBundleFiles(Directory app, Directory staging) async {
  final files = {for (final file in _bundleFiles(staging)) p.relative(file.path, from: staging.path): file};
  final count = files.length;
  for (final original in _bundleFiles(app, skipProfile: true)) {
    final relative = p.relative(original.path, from: app.path);
    final unpacked = files.remove(relative);
    if (unpacked == null) throw StateError('Unexpected file in the Windows build directory.');
    final before = await sha256.bind(original.openRead()).single;
    final after = await sha256.bind(unpacked.openRead()).single;
    if (before != after) throw StateError('Mismatched bytes: $relative');
  }
  if (files.isNotEmpty) throw StateError('Bundle contains files missing from the build directory.');
  return count;
}

Iterable<File> _bundleFiles(Directory directory, {bool skipProfile = false}) sync* {
  for (final entry in directory.listSync(followLinks: false)) {
    final name = p.basename(entry.path).toLowerCase();
    if (skipProfile && (name == Paths.portableProfileName || name == Paths.profileLinkName)) continue;
    if (entry is Directory) {
      yield* _bundleFiles(entry);
    } else if (entry is File) {
      yield entry;
    } else {
      throw StateError('Linked files cannot be distributed.');
    }
  }
}
