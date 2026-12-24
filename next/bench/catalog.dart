// Equivalent inputs and result checks to tests/Togata.Catalog.Bench.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:togata_next/catalog/catalog.dart';
import 'package:togata_next/environment.dart';
import 'package:togata_next/profile.dart';

Future<void> main(List<String> args) async {
  if (args.length != 2) throw ArgumentError('catalog <content> <results.json>');
  final root = Directory(args.first).absolute;
  final clock = Stopwatch()..start();
  final catalog = await Catalog.open(root.path);
  final openUs = clock.elapsedMicroseconds;
  final features = catalog.featured;
  final profile = Profile(Paths(root.parent.path, ''))..bind(catalog);
  for (final film in features) {
    profile.toggle(film);
  }
  for (final film in features.take(300)) {
    profile.record(film, 10, 7200);
  }
  clock.reset();
  final bt = await catalog.loadBt();
  final btUs = clock.elapsedMicroseconds;
  stdout.writeln('Ordinary: $openUs us, BT index: $btUs us');
  final sample = features.where((film) => film.durationSeconds >= 3600).take(32).toList();
  final draw = WatchlistDraw(Random(47));
  final rows = <JsonMap>[];

  void measure(String name, int Function() action) {
    final expected = action();
    if (expected == 0) throw StateError('Empty results: $name');
    final times = <double>[];
    final clock = Stopwatch();
    for (var i = 0; i < 21; i++) {
      clock.reset();
      clock.start();
      final result = action();
      clock.stop();
      if (result != expected) throw StateError('Inconsistent results: $name');
      times.add(clock.elapsedTicks * 1000 / clock.frequency);
    }
    times.sort();
    rows.add({'name': name, 'results': expected, 'median': times[10], 'max': times.last, 'ms': times});
    stdout.writeln(
      '$name results=$expected rounds=21 median=${times[10].toStringAsFixed(4)}ms max=${times.last.toStringAsFixed(3)}ms',
    );
  }

  measure('search', () => catalog.search('电影', filter: const CatalogFilter(scope: '精选')).length);
  measure('card state', () {
    var saved = 0, resumed = 0;
    for (final film in features) {
      if (profile.saved(film)) saved++;
      if ((profile.last(film)?.resume ?? 0) > 0) resumed++;
    }
    if (saved != features.length || resumed != 300) throw StateError('Incorrect card state');
    return saved + resumed;
  });
  measure('watchlist draw', () {
    final pick = draw.next(profile, 120, (film) => true);
    if (pick.film == null || profile.remaining(pick.film!) <= 0 || profile.remaining(pick.film!) > 7200) {
      throw StateError('Invalid draw');
    }
    return pick.count;
  });
  measure('BT routes (32 films)', () => sample.where((film) => bt.match(film) != null).length);
  measure('BT gallery', () => bt.browse().length);
  measure('BT search', () => bt.browse(const BtFilter(query: '沙丘')).length);
  final routes = features.map((film) => bt.match(film)?.listings.first.url ?? '-').toList();
  final digest = sha256.convert(utf8.encode(routes.join('\n'))).toString().toUpperCase();
  final matches = routes.where((url) => url != '-').length;
  stdout.writeln('BT full catalogue: matches=$matches SHA256=$digest');
  await File(args[1]).writeAsString(
    jsonEncode({
      'featured': features.length,
      'progress': profile.history.length,
      'bt': bt.titles.length,
      'ordinaryOpenUs': openUs,
      'btIndexUs': btUs,
      'matches': matches,
      'digest': digest,
      'rows': rows,
    }),
  );
}
