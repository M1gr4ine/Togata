import 'dart:collection';
import 'dart:math' as math;

import '../catalog/catalog.dart';

/// Keep the ordinary film (and its playable sources) when a BT listing
/// describes the same movie. Only build BT film objects for visible cards.
class LibraryMovies extends UnmodifiableListView<Film> {
  LibraryMovies(this._items, [this._pairs = const {}])
    : super(_items.map((item) => item is BtTitle ? item.film : item as Film));

  late final int btCount = _items.whereType<BtTitle>().length + _pairs.length;
  final List<CatalogItem> _items;
  final Map<Film, BtTitle> _pairs;

  BtTitle? titleAt(int index) {
    final item = _items[index];
    return item is BtTitle ? item : _pairs[item];
  }

  // Preserve a keyboard selection when online results arrive. A BT-only card
  // can acquire an online counterpart even when their display names differ.
  int indexOfSelection(Film film, BtTitle? title) {
    if (title != null) {
      for (var i = 0; i < length; i++) {
        if (titleAt(i) == title) return i;
      }
    }
    return _items.indexWhere((item) => item is Film && item.identity == film.identity);
  }

  factory LibraryMovies.combine(
    List<Film> films,
    BtCatalog bt,
    List<BtTitle> titles, {
    String query = '',
    CatalogSort sort = CatalogSort.recommended,
    required List<int> Function(Film) grades,
  }) {
    if (films.isEmpty && query.isEmpty && sort == CatalogSort.recommended) {
      return LibraryMovies(titles);
    }
    final candidates = identical(titles, bt.titles) ? null : titles.toSet();
    final pairs = <Film, BtTitle>{};
    final paired = <BtTitle>{};
    for (final film in films) {
      final title = bt.directoryMatch(film);
      if (title != null && (candidates == null || candidates.contains(title)) && paired.add(title)) {
        pairs[film] = title;
      }
    }
    final remaining = paired.isEmpty ? titles : titles.where((t) => !paired.contains(t)).toList();
    // Both catalogues have a recommendation order. Give each a place on the
    // first page, then apply the selected sort to the entire combined list.
    final items = <CatalogItem>[
      for (var i = 0; i < math.max(films.length, remaining.length); i++) ...[
        if (i < films.length) films[i],
        if (i < remaining.length) remaining[i],
      ],
    ];
    if (query.isNotEmpty) {
      final key = displayKey(splitTitle(query).title);
      final exact = <CatalogItem>[], other = <CatalogItem>[];
      for (final item in items) {
        final candidate = item is BtTitle ? item : pairs[item];
        final hit =
            item is Film && (item.titleKey == key || item.originalKey == key || item.imdb == key) ||
            candidate != null && candidate.searchKey.split('|').contains(key);
        (hit ? exact : other).add(item);
      }
      return LibraryMovies([...exact, ...other], pairs);
    }
    int quality(CatalogItem item) {
      if (item is BtTitle) return item.tiers.firstOrNull ?? 0;
      final film = item as Film;
      return math.max(grades(film).firstOrNull ?? 0, pairs[film]?.tiers.firstOrNull ?? 0);
    }

    return LibraryMovies(sort.order(items, qualityOf: quality, ratings: bt.ratings), pairs);
  }
}
