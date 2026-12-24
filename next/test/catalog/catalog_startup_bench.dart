import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:togata_next/catalog/catalog.dart';

Future<void> main(List<String> arguments) async {
  final root = p.absolute(arguments.firstOrNull ?? p.join('..', 'content'));
  final open = <int>[], directory = <int>[], full = <int>[];
  for (var round = 0; round < 5; round++) {
    final stopwatch = Stopwatch()..start();
    final first = await Catalog.open(root);
    open.add(stopwatch.elapsedMicroseconds);
    if (first.sitesIndexed || first.featured.length < 1500 || first.spotlight.isEmpty) {
      throw StateError('Built-in catalogue was not ready before directory indexing.');
    }
    stopwatch.reset();
    await first.indexSites();
    directory.add(stopwatch.elapsedMicroseconds);
    stopwatch.reset();
    final second = await Catalog.load(root);
    full.add(stopwatch.elapsedMicroseconds);
    if (!second.sitesIndexed ||
        first.directoryCards().length != second.directoryCards().length ||
        first.films.length != second.films.length ||
        first.directoryCards().length < 10000) {
      throw StateError('The split and complete catalogue produced different results.');
    }
  }
  double median(List<int> value) {
    value.sort();
    return value[value.length ~/ 2] / 1000;
  }

  print(
    jsonEncode({
      'trials': open.length,
      'open_ms': median(open),
      'indexSites_ms': median(directory),
      'load_ms': median(full),
    }),
  );
}
