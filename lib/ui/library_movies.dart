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
    final paired = <BtTitle, int>{};
    final visible = <Film>[];
    for (final film in films) {
      final title = bt.directoryMatch(film);
      if (title == null || candidates != null && !candidates.contains(title)) {
        visible.add(film);
        continue;
      }
      final index = paired[title];
      var card = film;
      if (index != null) {
        final previous = visible[index];
        // A saved BT card can arrive before the ordinary card. Alternate
        // ordinary names require an explicit link to this same IMDb entry.
        bool linked(Film f) => f.id.startsWith('bt-film:')
            ? f.identity == title.identity && f.sources.isEmpty
            : title.linkedById(f);
        if (!linked(previous) ||
            !linked(film) ||
            previous.durationSeconds > 0 &&
                film.durationSeconds > 0 &&
                (previous.durationSeconds - film.durationSeconds).abs() > 90) {
          visible.add(film);
          continue;
        }
        if (film.id.startsWith('bt-film:')) continue;
        if (!previous.id.startsWith('bt-film:')) {
          card = mergeFilmGroup([previous, film]);
          card = card.copyWith(
            linkedIdentities: {...previous.linkedIdentities, previous.identity, film.identity},
          );
        }
        pairs.remove(previous);
      }
      final hasAliases =
          !card.id.startsWith('bt-film:') &&
          title.linkedById(card) &&
          (card.identity != title.identity || title.directoryNames.length > 1);
      if (hasAliases || !title.genres.every(card.genres.contains)) {
        card = card.copyWith(
          imdb: hasAliases ? title.imdb : card.imdb,
          linkedIdentities: {
            ...card.linkedIdentities,
            if (hasAliases) ...[title.identity, ...title.directoryIdentities],
          }..remove(card.identity),
          genres: {...card.genres, ...title.genres}.toList(),
        );
      }
      pairs[card] = title;
      if (index == null) {
        paired[title] = visible.length;
        visible.add(card);
      } else {
        visible[index] = card;
      }
    }
    final remaining = paired.isEmpty ? titles : titles.where((t) => !paired.containsKey(t)).toList();
    // Both catalogues have a recommendation order. Give each a place on the
    // first page, then apply the selected sort to the entire combined list.
    final items = <CatalogItem>[
      for (var i = 0; i < math.max(visible.length, remaining.length); i++) ...[
        if (i < visible.length) visible[i],
        if (i < remaining.length) remaining[i],
      ],
    ];
    if (query.isNotEmpty) {
      final lookup = TitleQuery(splitTitle(query).title);
      return LibraryMovies(
        lookup.ranked(items, (item) {
          if (item.imdb == lookup.key) return 0;
          if (item is BtTitle) return lookup.rank(item.searchKey);
          final rank = lookup.rank((item as Film).searchNames);
          final candidate = pairs[item];
          return candidate == null ? rank : math.min(rank, lookup.rank(candidate.searchKey));
        }),
        pairs,
      );
    }
    int quality(CatalogItem item) {
      if (item is BtTitle) return item.tiers.firstOrNull ?? 0;
      final film = item as Film;
      return math.max(grades(film).firstOrNull ?? 0, pairs[film]?.tiers.firstOrNull ?? 0);
    }

    return LibraryMovies(sort.order(items, qualityOf: quality, ratings: bt.ratings), pairs);
  }
}
