import 'dart:math';

import 'package:togata/catalog/catalog.dart';
import 'package:togata/player/subtitle_parser.dart';

/// Compare ordered results before timing. Run with the same AOT executable.
void compare<T>(String name, List<T> Function() scan, List<T> Function() indexed, int repeats) {
  final reference = scan(), actual = indexed();
  if (reference.isEmpty ||
      reference.length != actual.length ||
      reference.indexed.any((e) => actual[e.$1] != e.$2)) {
    throw StateError('$name: empty or different results');
  }
  double measure(List<T> Function() action) {
    final clock = Stopwatch()..start();
    for (var i = 0; i < repeats; i++) {
      if (action().length != reference.length) throw StateError('$name: inconsistent result');
    }
    clock.stop();
    return clock.elapsedTicks * 1e6 / clock.frequency / repeats;
  }

  final times = [<double>[], <double>[]];
  for (var round = 0; round < 24; round++) {
    for (final i in [round % 2, 1 - round % 2]) {
      final us = measure(i == 0 ? scan : indexed);
      if (round >= 3) times[i].add(us);
    }
  }
  final [a, b] = [for (final row in times) (row..sort())[10]];
  print(
    '$name: ${reference.length} matches, median scan ${a.toStringAsFixed(2)} us, '
    'index ${b.toStringAsFixed(2)} us, ${(a / b).toStringAsFixed(1)}x',
  );
}

Future<void> main() async {
  final bt = await BtCatalog.load('content');
  final now = DateTime.utc(2026, 12, 24);
  final index = bt.verifiedIndex(now: now);
  final urls = index.records.map((row) => row.url).toSet();
  compare(
    'BT measured only / ${bt.titles.length} titles',
    () => bt.titles.where((t) => t.listings.any((row) => urls.contains(row.url))).toList(),
    () => bt.browseMeasured(const BtFilter(), index, measuredTiers: const {}, blocked: const {}, now: now),
    20,
  );

  final cues = [
    for (var i = 0; i < 3000; i++)
      (start: 3000 * i, end: 3000 * i + (i % 10 == 0 ? 5000 : 2000), text: 'Line $i'),
  ];
  final random = Random(47);
  final positions = List.generate(1000, (_) => random.nextInt(cues.last.end));
  final timeline = CaptionTimeline(cues);
  compare(
    '1000 seeks / ${cues.length} cues',
    () => [
      for (final at in positions)
        for (final c in cues.where((c) => c.start <= at && at < c.end)) (at, c),
    ],
    () => [
      for (final at in positions)
        for (final c in timeline.active(at)) (at, c),
    ],
    1,
  );
}
