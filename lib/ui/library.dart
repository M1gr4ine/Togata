part of 'studio.dart';

const _sheetSize = options.sheetSize;
const _genres = options.genres;
const _regions = options.regions;
const _years = options.years;
const _tiers = options.tiers;
const _order = options.order;
const _defaultChannel = '全部';

class _Filters {
  String scope = _defaultChannel, query = '';
  Set<String> genres = const {},
      regions = const {},
      periods = const {},
      ratings = const {},
      doubanRatings = const {},
      categories = const {},
      grades = const {};
  int page = 1, pages = 1;
  bool get series => scope == '电视剧';
  CatalogSort sort = CatalogSort.recommended;

  String get genre => options.selectionLabel(genres, _genres.first);
  String get area => options.selectionLabel(regions, _regions.first);
  String get period => options.selectionLabel(periods, _years.first);
  int get tier => grades.length == 1 ? btTier(grades.single) : 0;
  Set<String> qualityLabels(int pinned) => grades.isNotEmpty || pinned == 0 ? grades : {qualityName(pinned)};

  BtFilter get bt => BtFilter(
    query: query,
    tiers: grades.map(btTier).toSet(),
    genres: genres,
    regions: regions,
    periods: periods,
    ratings: ratings,
    doubanRatings: doubanRatings,
    sort: sort,
    russian: scope == '只看俄站' || scope == '俄站升级',
    upgrades: scope == '原片升级' || scope == '俄站升级',
  );

  void reset({bool resetScope = false}) {
    if (resetScope && !series) scope = _defaultChannel;
    genres = regions = periods = ratings = doubanRatings = categories = grades = const {};
    page = pages = 1;
    sort = CatalogSort.recommended;
  }
}

extension _Library on StudioState {
  bool get _browsingSeries => inBt ? torrents!.series : mode == PageMode.library && normal.series;
  bool get _localLibrarySearch => inBt || _browsingSeries;

  bool _matchesGrade(Film film) => film.isSeries || !prefs.locked || desk.grades(film).contains(prefs.tier);

  bool get _hasLive =>
      desk.catalog.enabledRules(desk.enabled, custom: prefs.custom).any((rule) => !rule.directoryOnly);
  bool get _hasDirectory => desk.catalog.directoryCards(enabled: desk.enabled).isNotEmpty;

  List<String> get _channels => [
    _defaultChannel,
    if (desk.catalog.arrivals.films.isNotEmpty) '最近上新',
    if (_hasLive || _hasDirectory) '精选',
    if (_hasLive && (!prefs.locked || normal.scope == '在线')) '在线',
    if (_hasDirectory) '片源目录',
    '典藏',
    if (desk.verified.isNotEmpty || prefs.locked && prefs.remember && desk.enabled.isNotEmpty) '已核实',
    '本机',
  ];

  List<Film> _ordinary(_Filters f) {
    final active = desk.enabled;
    final scope = f.scope;
    final shared = scope == _defaultChannel || scope == '电视剧';
    final tiers = f.series ? const <int>{} : f.qualityLabels(prefs.filterTier).map(btTier).toSet();
    final filter = CatalogFilter(
      scope: scope == '本机' ? '个人' : scope,
      query: f.series ? f.query : '',
      genres: f.genres,
      regions: f.regions,
      periods: f.periods,
      ratings: f.ratings,
      doubanRatings: f.doubanRatings,
      sort: f.sort,
      tiers: shared || scope == '典藏' ? tiers : const {},
    );
    if (shared) return desk.catalog.browse(filter: filter, enabled: active);
    final additions = switch (scope) {
      '在线' => online,
      '本机' => prefs.imports,
      '精选' => desk.checked?.activeFilms(withRoutes: true) ?? const <Film>[],
      _ => desk.verified,
    };
    final pool = desk.catalog.browse(
      filter: filter,
      additions: additions,
      enabled: active,
      observedGrades: desk.index.sampledGrades,
    );
    final indexedOnly = scope == '精选' && !_hasLive
        ? desk.catalog.directoryCards(enabled: active).map((m) => m.identity).toSet()
        : null;
    return pool.where((movie) {
      if (indexedOnly != null && movie.indexed && !indexedOnly.contains(movie.identity)) return false;
      if (tiers.isNotEmpty && !desk.grades(movie).any(tiers.contains)) return false;
      if (scope != '典藏' || f.categories.isEmpty) return true;
      return f.categories.any(
        (category) => switch (category) {
          '有声轨' => movie.hasAudio,
          '长片' => movie.durationSeconds >= 2400,
          '中篇' => movie.durationSeconds >= 900 && movie.durationSeconds < 2400,
          '随片字幕' => movie.subtitles.isNotEmpty,
          _ => false,
        },
      );
    }).toList();
  }

  void _refresh() {
    expiry?.cancel();
    final next = desk.nextExpiry;
    if (next != null && watching == null) {
      expiry = Timer(next.difference(DateTime.now()), () => change(_refresh));
    }
    switch (mode) {
      case PageMode.home:
        _front();
      case PageMode.library:
        if (!normal.series && !_channels.contains(normal.scope)) {
          normal.reset();
          normal.scope = _defaultChannel;
        }
        movies = _ordinary(normal);
        if (normal.scope != '在线') {
          normal.pages = normal.scope == '本机' ? 1 : math.max(1, (movies.length / _sheetSize).ceil());
          normal.page = normal.page.clamp(1, normal.pages);
        }
      case PageMode.bt:
        final f = torrents!;
        final bt = desk.bt;
        if (f.series) {
          titles = [];
          movies = bt == null
              ? []
              : desk.catalog.browseBtSeries(
                  bt,
                  filter: CatalogFilter(
                    query: f.query,
                    genres: f.genres,
                    regions: f.regions,
                    periods: f.periods,
                    ratings: f.ratings,
                    doubanRatings: f.doubanRatings,
                    sort: f.sort,
                  ),
                  matchedOnly: false,
                );
        } else {
          titles = bt?.browse(f.bt) ?? [];
          movies = [];
        }
      case PageMode.saved:
        movies = prefs.watchlist.where(_matchesGrade).toList();
      case PageMode.history:
        movies = prefs.history.map((v) => v.film).where(_matchesGrade).toList();
      case PageMode.frames:
        break;
      case PageMode.search:
        final selected = searchIndex < 0 ? null : movies.elementAtOrNull(searchIndex)?.identity;
        final local = desk.catalog.search(
          term,
          additions: [
            ...desk.verified,
            ...prefs.imports,
            ...prefs.watchlist,
            ...prefs.history.map((v) => v.film),
          ],
          enabled: desk.enabled,
          limit: 500,
        );
        final available = _hasLive || _hasDirectory || desk.catalog.arrivals.films.isNotEmpty;
        movies = mergeFilms(
          [...online, ...local.where((f) => !f.indexed || available)],
          query: term,
        ).where((f) => (previous.lastOrNull != PageMode.library || !f.isSeries) && _matchesGrade(f)).toList();
        if (selected != null) searchIndex = movies.indexWhere((f) => f.identity == selected);
    }
  }

  Future<void> _loadBt() async {
    change(() => thinking = true);
    try {
      await desk.torrents();
      if (inBt) change(_refresh);
    } catch (e) {
      if (inBt) change(() => problem = errorText(e));
    } finally {
      if (inBt) change(() => thinking = false);
    }
  }

  void _channel(
    String scope, {
    String? area,
    String? genre,
    String? category,
    String? period,
    bool fromHome = true,
  }) {
    final filters = fromHome ? _Filters() : _ordinaryFilters;
    filters
      ..reset()
      ..query = ''
      ..scope = scope;
    if (area != null) filters.regions = {area};
    if (genre != null) filters.genres = {genre};
    if (category != null) filters.categories = {category};
    if (period != null) filters.periods = {period};
    _move(PageMode.library, reset: true, homeFilters: fromHome ? filters : null);
  }

  void _submit(String value, {bool immediate = false, bool activate = false}) {
    final text = value.trim();
    final local = _localLibrarySearch;
    final filters = inBt ? torrents! : normal;
    debounce?.cancel();
    if (!immediate && !inBt) {
      submittedEpoch = null;
      if (searching) _cancelBrowsing();
    }
    if (text.isEmpty) {
      if (searching) {
        if (previous.lastOrNull == PageMode.library) previous.removeLast();
        normal.query = '';
        torrents?.query = '';
        _move(PageMode.library, back: true);
        searchFocus.requestFocus();
        return;
      }
      if (local) {
        change(() {
          normal.query = '';
          torrents?.query = '';
          term = '';
          online = [];
          submittedEpoch = null;
          filters.page = 1;
          searchIndex = -1;
          _refresh();
        });
        _position(0);
      }
      return;
    }
    if (!isSearchTerm(text)) {
      if (immediate) {
        if (looksLikeBtInput(text) || webUri(text) != null || isLocalPath(text)) {
          unawaited(open(text));
        } else {
          tell(_browsingSeries ? '请输入电视剧名、原名或年份。' : '请输入电影、导演、年份或视频地址。');
        }
      }
      return;
    }
    if (immediate) {
      prefs.query(text);
      save();
      if (activate && searchIndex >= 0 && text == (local ? filters.query : term)) {
        _activate(searchIndex);
        return;
      }
    }

    void run() {
      if (local) {
        change(() {
          filters.query = text;
          filters.page = 1;
          searchIndex = -1;
          _refresh();
        });
        _position(0);
        return;
      }
      _cancelBrowsing();
      if (!searching) {
        if (scroll.hasClients) positions[_positionKey] = scroll.offset;
        previous.add(mode);
      }
      final hadTabs = _showLibraryTabs;
      change(() {
        mode = PageMode.search;
        _animateSwitch(hadTabs);
        term = text;
        expanded = notice = problem = '';
        searchIndex = -1;
        online = [];
        _refresh();
      });
      _position(0);
      if (immediate) _requestSearch();
    }

    if (immediate) {
      run();
    } else {
      debounce = Timer(const Duration(milliseconds: 145), run);
    }
  }

  void _requestSearch() {
    final epoch = desk.index.epoch;
    submittedEpoch = epoch;
    if (desk.enabled.isEmpty) return;
    final stamp = ++_revision;
    var responded = 0;
    final failures = <String>[];
    change(() => thinking = true);
    _searching = desk.catalog
        .searchOnline(term, enabled: desk.enabled, custom: prefs.custom, targetHeight: prefs.filterTier)
        .listen(
          (result) {
            if (stamp != _revision) return;
            if (result.issue != null) failures.add('${result.name}：${result.issue}');
            if (result.done) responded++;
            final found = result.film;
            change(() {
              if (found != null) {
                desk.index.remember(found, epoch: epoch);
                online = mergeFilms([found, ...online], query: term);
                _refresh();
              }
              notice = '已查 $responded 站 · 在线 ${online.length} 部';
            });
          },
          onError: (Object e) {
            if (stamp == _revision) change(() => problem = errorText(e));
          },
          onDone: () {
            if (stamp == _revision)
              change(() {
                thinking = false;
                if (failures.isNotEmpty) problem = '${failures.length} 站未返回 · ${failures.first}';
              });
          },
        );
  }

  void _feed() {
    _feeding?.cancel();
    final stamp = ++_revision;
    change(() {
      online = [];
      movies = [];
      notice = problem = '';
      thinking = true;
      normal.pages = normal.page;
    });
    final failed = <String>[];
    _feeding = desk.catalog
        .feedGenres(normal.genres, normal.page, enabled: desk.enabled, custom: prefs.custom)
        .listen(
          (page) {
            if (stamp != _revision) return;
            if (page.issue != null) failed.add('${page.provider}：${page.issue}');
            change(() {
              normal.pages = math.max(normal.pages, page.pages.clamp(1, 100000));
              online = mergeFilms([...online, ...page.films]);
              _refresh();
            });
          },
          onError: (Object e) {
            if (stamp == _revision) change(() => problem = errorText(e));
          },
          onDone: () {
            if (stamp == _revision)
              change(() {
                thinking = false;
                if (failed.isNotEmpty) problem = '${failed.length} 站未返回 · ${failed.first}';
              });
          },
        );
  }

  void _activate(int index) {
    if (inBt && !_browsingSeries) {
      final title = titles.elementAtOrNull(index);
      if (title != null) _versions(title.film, title: title);
    } else {
      final movie = movies.elementAtOrNull(index);
      if (movie != null) _play(Ticket(movie));
    }
  }

  Widget _searchBox() => Focus(
    onKeyEvent: (node, event) {
      final key = event.logicalKey;
      if (event is KeyUpEvent ||
          !(_localLibrarySearch || searching) ||
          key != LogicalKeyboardKey.arrowDown && key != LogicalKeyboardKey.arrowUp)
        return KeyEventResult.ignored;
      final count = inBt && !_browsingSeries ? titles.length : movies.length;
      final paged = !inBt && _browsingSeries;
      final first = paged ? (normal.page - 1) * _sheetSize : 0;
      final end = paged ? math.min(count, first + _sheetSize) : count;
      if (first >= end) return KeyEventResult.ignored;
      change(
        () => searchIndex = (searchIndex + (key == LogicalKeyboardKey.arrowDown ? 1 : -1)).clamp(
          first,
          end - 1,
        ),
      );
      if (scroll.hasClients) {
        final position = scroll.position;
        final top = ((searchIndex - first) ~/ grid.columns) * grid.stride;
        final bottom = top + grid.stride - 18;
        if (top < position.pixels) {
          scroll.jumpTo(top);
        } else if (bottom > position.pixels + position.viewportDimension) {
          scroll.jumpTo(math.min(position.maxScrollExtent, bottom - position.viewportDimension));
        }
      }
      return KeyEventResult.handled;
    },
    child: TextField(
      controller: search,
      focusNode: searchFocus,
      style: const TextStyle(fontSize: 14),
      textInputAction: TextInputAction.search,
      onChanged: (text) => _submit(text),
      onSubmitted: (text) => _submit(text, immediate: true, activate: true),
      decoration: InputDecoration(
        hintText: _browsingSeries
            ? '搜索电视剧名、原名或年份'
            : inBt
            ? '在 BT 片库搜索片名、原名、年份或 IMDb'
            : '搜索电影、导演或视频链接',
        fillColor: context.panel.withValues(alpha: .91),
        prefixIcon: IconButton(
          style: const ButtonStyle(overlayColor: WidgetStatePropertyAll(Colors.transparent)),
          onPressed: () {
            if (search.text.trim().isEmpty) {
              searchFocus.requestFocus();
            } else {
              _submit(search.text, immediate: true);
            }
          },
          tooltip: '搜索 · Enter',
          icon: const Icon(Icons.search_rounded, size: 21),
        ),
        suffixIcon: ValueListenableBuilder(
          valueListenable: search,
          builder: (ctx, value, child) {
            if (value.text.isNotEmpty)
              return IconButton(
                onPressed: () {
                  search.clear();
                  _submit('');
                  searchFocus.requestFocus();
                },
                tooltip: '清空搜索',
                icon: const Icon(Icons.close_rounded, size: 17),
              );
            return IconButton(
              onPressed: _queries,
              tooltip: '搜索记录 · /',
              icon: Text('/', style: TextStyle(color: context.muted)),
            );
          },
        ),
      ),
    ),
  );

  void _selectKind(bool series) {
    final f = inBt ? torrents! : normal;
    final query = search.text.trim();
    if (inBt) {
      debounce?.cancel();
    } else {
      _cancelBrowsing();
    }
    change(() {
      final genres = series ? options.seriesGenres : _genres;
      final regions = series ? options.seriesRegions : _regions;
      final order = series ? options.seriesOrder : _order;
      f.scope = series ? '电视剧' : _defaultChannel;
      f.page = f.pages = 1;
      f.grades = f.categories = const {};
      f.genres = f.genres.where(genres.contains).toSet();
      f.regions = f.regions.where(regions.contains).toSet();
      f.periods = f.periods.where(_years.contains).toSet();
      if (!order.containsKey(f.sort)) f.sort = CatalogSort.recommended;
      if (inBt || series) {
        f.query = query;
      } else {
        search.clear();
        f.query = '';
      }
      expanded = notice = problem = '';
      searchIndex = -1;
      _refresh();
    });
    _position(0);
  }

  void _filter(String label, String pick, {Set<String>? next}) {
    final f = inBt ? torrents! : normal;
    final wasLive = !inBt && normal.scope == '在线';
    final reloadPage = f.page != 1 || label == '类型';
    change(() {
      if (next == null) expanded = '';
      switch (label) {
        case '范围':
          f.categories = const {};
          f.scope = pick;
        case '类型':
          f.genres = next!;
        case '地区':
          f.regions = next!;
        case '年份':
          f.periods = next!;
        case 'IMDb 评分':
          f.ratings = next!;
        case '豆瓣评分':
          f.doubanRatings = next!;
        case '典藏分类':
          f.categories = next!;
        case '画质':
          f.grades = next!;
          if (!inBt) {
            // A single grade retains the existing fixed-playback shortcut.
            // Multiple grades constrain this shelf without locking playback.
            prefs.qualityPicked = next.length == 1;
            prefs.tier = prefs.qualityPicked ? btTier(next.single) : 1080;
            if (next.length == 1) f.grades = const {};
            save();
          }
        case '排序':
          final order = f.series ? options.seriesOrder : _order;
          f.sort = order.keys.firstWhere((sort) => order[sort] == pick);
        case '清空':
          f.reset(resetScope: true);
          if (!inBt && _homeFilters != null) {
            positions.remove(_ordinaryFilters);
            _ordinaryFilters = f;
            _homeFilters = null;
          }
      }
      f.page = 1;
      searchIndex = -1;
      _refresh();
    });
    _position(0);
    if (!inBt && normal.scope == '在线' && (!wasLive || reloadPage)) {
      _feed();
    } else if (wasLive && normal.scope != '在线') {
      _cancelBrowsing();
      notice = problem = '';
    }
  }

  Widget _filters() {
    final f = inBt ? torrents! : normal;
    final series = f.series;
    final grades = f.qualityLabels(inBt ? 0 : prefs.filterTier);
    final order = series ? options.seriesOrder : _order;
    final selections = <String, Set<String>>{
      '类型': f.genres,
      '地区': f.regions,
      '年份': f.periods,
      'IMDb 评分': f.ratings,
      '豆瓣评分': f.doubanRatings,
      '画质': grades,
      '典藏分类': f.categories,
    };
    final entries = <String, (String, List<String>)>{
      if (!series) '范围': (f.scope, inBt ? options.btScopes : _channels),
      if (f.scope == '典藏')
        '典藏分类': (options.selectionLabel(f.categories, '全部'), ['全部', '有声轨', '长片', '中篇', '随片字幕']),
      '类型': (f.genre, series ? const ['全部类型', ...options.seriesGenres] : _genres),
      '地区': (f.area, series ? options.seriesRegions : _regions),
      '年份': (f.period, [..._years, if (inBt && !series) '2021 年起']),
      'IMDb 评分': (options.selectionLabel(f.ratings, options.ratings.first), options.ratings),
      '豆瓣评分': (options.selectionLabel(f.doubanRatings, options.ratings.first), options.ratings),
      if (!series) '画质': (options.selectionLabel(grades, _tiers.first), _tiers),
      '排序': (order[f.sort]!, order.values.toList()),
    };
    final label = expanded;
    final showing = entries[label];
    final selected = selections[label];
    bool picked(String pick) =>
        selected == null || selected.isEmpty ? showing!.$1 == pick : selected.contains(pick);
    final active = entries.entries.any(
      (entry) => (inBt || entry.key != '画质' || f.grades.isNotEmpty) && entry.value.$1 != entry.value.$2.first,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 7,
          runSpacing: 6,
          children: [
            LibraryKindSelector(series: series, onChanged: _selectKind),
            for (final entry in entries.entries)
              Tooltip(
                message: entry.key,
                child: TextButton(
                  onPressed: () => change(() => expanded = expanded == entry.key ? '' : entry.key),
                  style: TextButton.styleFrom(
                    backgroundColor: Colors.transparent,
                    foregroundColor: expanded == entry.key || entry.value.$1 != entry.value.$2.first
                        ? context.accent
                        : context.ink,
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(entry.key, style: TextStyle(color: context.muted, fontSize: 12)),
                      const SizedBox(width: 8),
                      Text(
                        entry.value.$1,
                        style: TextStyle(
                          fontWeight: expanded == entry.key || entry.value.$1 != entry.value.$2.first
                              ? FontWeight.w600
                              : FontWeight.normal,
                        ),
                      ),
                      const SizedBox(width: 7),
                      AnimatedRotation(
                        turns: expanded == entry.key ? .5 : 0,
                        duration: const Duration(milliseconds: 210),
                        curve: Curves.easeOutCubic,
                        child: const Icon(Icons.expand_more, size: 15),
                      ),
                    ],
                  ),
                ),
              ),
            TextButton(
              onPressed: active ? () => _filter('清空', '') : null,
              style: TextButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                minimumSize: const Size(62, 32),
                foregroundColor: context.ink,
              ),
              child: const Text('清空筛选'),
            ),
          ],
        ),
        if (showing != null)
          TweenAnimationBuilder<double>(
            key: ValueKey(expanded),
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 205),
            curve: Curves.easeOutCubic,
            tween: Tween(begin: 0, end: 1),
            builder: (context, progress, child) => Transform.translate(
              offset: Offset(0, -10 * (1 - progress)),
              child: Opacity(opacity: .62 + .38 * progress, child: child),
            ),
            child: Padding(
              padding: const EdgeInsets.only(top: 9),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final pick in showing.$2)
                    Semantics(
                      selected: picked(pick),
                      child: TextButton(
                        key: ValueKey('filter-$label-$pick'),
                        onPressed: () {
                          if (picked(pick) && (selected == null || selected.isEmpty)) {
                            change(() => expanded = '');
                          } else {
                            _filter(
                              label,
                              pick,
                              next: selected == null
                                  ? null
                                  : options.toggleSelection(selected, pick, showing.$2.first),
                            );
                          }
                        },
                        style: TextButton.styleFrom(
                          backgroundColor: picked(pick)
                              ? context.accent.withValues(alpha: .11)
                              : Colors.transparent,
                          foregroundColor: picked(pick) ? context.accent : context.muted,
                          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
                          minimumSize: const Size(0, 32),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          textStyle: TextStyle(
                            fontFamily: bodyFont,
                            fontSize: 13,
                            fontWeight: picked(pick) ? FontWeight.w600 : FontWeight.normal,
                          ),
                        ),
                        child: Text(pick),
                      ),
                    ),
                  if (label == 'IMDb 评分' || label == '豆瓣评分' ||
                      label == '排序' && !desk.catalog.ratings.available)
                    ImdbUpdate(desk.catalog.ratings),
                  if (label == '豆瓣评分')
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 7),
                      child: Text(doubanRatingNote, style: TextStyle(color: context.muted, fontSize: 12)),
                    ),
                  if (!inBt && label == '画质')
                    TextButton.icon(
                      onPressed: _quality,
                      icon: const Icon(Icons.hd_outlined, size: 18),
                      label: const Text('画质设置'),
                    ),
                  if (selected != null)
                    TextButton(
                      onPressed: () => change(() => expanded = ''),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 32),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const Text('完成'),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _poster(Film film, {bool wide = false, BtTitle? title}) {
    final last = prefs.last(film);
    final label = mode == PageMode.history && last != null
        ? sentence([last.finished ? '已看完' : '看到 ${clockText(last.position)}', briefDate(last.updated)])
        : title != null
        ? [
            '${title.year}',
            if (title.minutes > 0) '${title.minutes} 分钟',
            title.providers.join(' / '),
          ].join(' · ')
        : '';
    return Poster(
      desk,
      film,
      key: ValueKey(film.id),
      wide: wide,
      bt: title,
      canWarm: !film.isSeries && (!searching || submittedEpoch != null),
      label: label,
      selected: inBt ? torrents!.tier : prefs.filterTier,
      play: () => title == null ? _play(Ticket(film)) : _versions(film, title: title),
      details: () => _detail(film),
      remove: switch (mode) {
        PageMode.saved => () => _toggle(film),
        PageMode.history => () => _removeHistory(film),
        PageMode.library when normal.scope == '本机' => () => _removeImport(film),
        _ => null,
      },
    );
  }

  Widget _libraryTabs() {
    final width = _tabWidth;
    Widget tab(String label, PageMode page) {
      final selected = inBt == (page == PageMode.bt);
      return SizedBox(
        width: width,
        child: Semantics(
          selected: selected,
          child: TextButton(
            onPressed: () => _move(page),
            style: TextButton.styleFrom(
              overlayColor: Colors.transparent,
              textStyle: const TextStyle(fontFamily: bodyFont, fontSize: 17, fontWeight: FontWeight.w600),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              minimumSize: const Size(0, 40),
              padding: const EdgeInsets.symmetric(vertical: 7),
            ),
            child: Text(label),
          ),
        ),
      );
    }

    return _libraryMotion.track(
      context,
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          tab('普通片库', PageMode.library),
          const SizedBox(width: _tabGap),
          tab('BT 片库', PageMode.bt),
        ],
      ),
    );
  }

  Widget _header(int count) {
    final title = switch (mode) {
      PageMode.search => '“$term”',
      PageMode.saved => '想看',
      PageMode.history || PageMode.frames => '历史',
      _ => '片库',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            if (_showLibraryTabs)
              _libraryTabs()
            else if (inHistory)
              Text(title, style: headline(28))
            else
              Flexible(
                child: Text(title, style: headline(28), maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            if (inHistory) ...[
              const SizedBox(width: 24),
              Pill('观看记录', !frames, () => _move(PageMode.history, back: true)),
              const SizedBox(width: 6),
              Pill('我的留影', frames, () => _move(PageMode.frames, back: true)),
              IconButton(
                onPressed: (frames ? prefs.frames.isEmpty : prefs.history.isEmpty) ? null : _clearHistory,
                tooltip: frames ? '清空留影标记' : '清空观看记录',
                icon: const Icon(Icons.delete_outline_rounded),
              ),
            ],
            if (!browsing) ...[
              const SizedBox(width: 14),
              Text('$count ${frames ? '张' : '部'}', style: TextStyle(color: context.muted, fontSize: 13)),
            ],
            const Spacer(),
            if (thinking)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 12),
                child: SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              ),
            if (searching) ...[
              TextButton(
                onPressed: () {
                  searchIndex = -1;
                  _submit(search.text, immediate: true);
                },
                child: Text(submittedEpoch == null ? '搜索片源' : '重新搜索'),
              ),
              TextButton(onPressed: _sites, child: const Text('选择片源')),
              TextButton(onPressed: () => _move(PageMode.bt), child: const Text('BT 大片')),
            ],
            if (mode == PageMode.saved)
              TextButton.icon(
                onPressed: _random,
                icon: const Icon(Icons.shuffle_rounded),
                label: const Text('随机放映'),
              ),
            if (browsing && !_browsingSeries)
              TextButton(
                onPressed: () => showVerification(context, desk).then((_) => change(_refresh)),
                style: TextButton.styleFrom(foregroundColor: context.muted),
                child: const Text('核验 BT 片源'),
              ),
            if (!browsing && !frames)
              TextButton.icon(
                onPressed: _quality,
                icon: const Icon(Icons.hd_outlined, size: 18),
                label: Text(prefs.locked ? qualityName(prefs.tier) : '画质'),
              ),
          ],
        ),
        if (browsing) ...[const SizedBox(height: 9), _follow(_filters(), horizontal: 12)],
        if (notice.isNotEmpty || problem.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              sentence([notice, problem]),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: problem.isEmpty ? context.muted : context.accent, fontSize: 12),
            ),
          ),
        SizedBox(height: browsing ? 10 : 18),
      ],
    );
  }

  Widget _empty() {
    final unavailable = searching || mode == PageMode.library && normal.scope != '本机' && desk.enabled.isEmpty;
    final series = _browsingSeries;
    final message = switch (mode) {
      PageMode.saved => prefs.watchlist.isEmpty ? '还没有想看的影片' : '想看中没有符合当前画质的影片',
      PageMode.history => prefs.history.isEmpty ? '还没有观看记录' : '没有符合当前画质的观看记录',
      PageMode.frames => '播放中按 S，留下第一张画面',
      PageMode.library when normal.scope == '本机' => '打开视频或导入片单',
      PageMode.library when series && !desk.catalog.hasSeries(desk.enabled) => '请先启用非凡资源或魔都资源',
      PageMode.library when series => '没有匹配的电视剧',
      PageMode.bt when series => thinking ? '正在读取电视剧目录…' : '没有匹配的 BT 电视剧',
      PageMode.library when normal.scope == '已核实' => '在搜索和播放时核实的在线版本会出现在这里',
      PageMode.library when unavailable => '打开影片或启用在线片源',
      _ => thinking ? '正在查找影片…' : '没有匹配的影片',
    };
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            inBt ? Icons.movie_filter_outlined : Icons.local_movies_outlined,
            color: context.muted,
            size: 35,
          ),
          const SizedBox(height: 14),
          Text(message, style: headline(23)),
          const SizedBox(height: 18),
          if (!thinking)
            Wrap(
              spacing: 8,
              children: [
                if (prefs.locked && !inBt && !frames && !series)
                  TextButton(onPressed: _quality, child: const Text('更换画质')),
                if (!inBt && (unavailable || series))
                  TextButton(onPressed: _sites, child: const Text('选择片源')),
                if (inBt && !series)
                  TextButton(
                    onPressed: () => _versions(null, query: search.text),
                    child: const Text('按原名在线查找'),
                  ),
                if (mode == PageMode.saved)
                  TextButton(onPressed: () => _move(PageMode.library), child: const Text('浏览片库')),
                TextButton(onPressed: _import, child: const Text('打开影片')),
              ],
            ),
        ],
      ),
    );
  }

  void _turnPage(int page) {
    if (mode != PageMode.library || page == normal.page || page < 1 || page > normal.pages) return;
    _pageDirection = (page - normal.page).sign;
    if (!MediaQuery.disableAnimationsOf(context)) _pageClock.forward(from: 0);
    change(() {
      normal.page = page;
      searchIndex = -1;
    });
    if (normal.scope == '在线') _feed();
    _position(0);
  }

  Widget _libraryPager() => _Pages(
    normal.page,
    normal.pages,
    _turnPage,
    busy: thinking,
    mixed: normal.scope == '在线' && normal.genres.isEmpty,
  );

  Widget _summary(int count) {
    final live = normal.scope == '在线';
    final label = live
        ? online.length == count
              ? '本页 $count 部'
              : '本页 ${online.length} 部中有 $count 部符合筛选'
        : '$count 部${normal.series ? '电视剧' : '电影'}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(1, 3, 16, 16),
      child: Row(
        children: [
          Expanded(
            child: Text(label, style: TextStyle(color: context.muted, fontSize: 13)),
          ),
          if (normal.scope != '本机') _libraryPager(),
        ],
      ),
    );
  }

  // These lists scroll continuously. Keep quick navigation out of the poster wall.
  Widget _continuousNavigation(int count, int columns, double stride) {
    final pages = (count / (columns * 5)).ceil();
    final step = stride * 5;
    int current() {
      final position = scroll.positions.lastOrNull;
      if (position == null || !position.hasContentDimensions) return 1;
      if (position.maxScrollExtent > 0 && position.extentAfter < .5) return pages;
      return ((position.pixels + .5) ~/ step + 1).clamp(1, pages);
    }

    void jump(int page) {
      if (!scroll.hasClients || page == current()) return;
      scroll.jumpTo(math.min((page - 1) * step, scroll.position.maxScrollExtent));
    }

    if (!inBt) {
      if (pages < 2) return const SizedBox.shrink();
      return AnimatedBuilder(animation: scroll, builder: (ctx, child) => _Pages(current(), pages, jump));
    }
    final series = _browsingSeries;
    final label = Text(
      '$count 部${series ? '电视剧' : '电影'}',
      style: TextStyle(color: context.muted, fontSize: 13),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(1, 3, 16, 16),
      child: SizedBox(
        height: 32,
        child: Row(
          children: [
            if (pages > 1)
              Tooltip(
                message: '跳转页码',
                child: TextButton(
                  onPressed: () => _showPagePicker(context, current(), pages, jump),
                  style: TextButton.styleFrom(padding: EdgeInsets.zero),
                  child: label,
                ),
              )
            else
              label,
            const Spacer(),
            if (!series && torrents!.query.isNotEmpty)
              TextButton(
                onPressed: () => _versions(null, query: search.text),
                child: const Text('查找版本'),
              ),
          ],
        ),
      ),
    );
  }

  Widget _grid() {
    final count = frames
        ? prefs.frames.length
        : inBt && !_browsingSeries
        ? titles.length
        : movies.length;
    final library = mode == PageMode.library;
    final paged = library && normal.scope != '在线' && normal.scope != '本机';
    final start = paged ? (normal.page - 1) * _sheetSize : 0;
    final shown = paged ? math.min(_sheetSize, count - start) : count;
    final wide =
        inHistory ||
        library &&
            (normal.scope == '本机' ||
                normal.scope == '典藏' && normal.categories.length == 1 && normal.categories.contains('长片'));
    return Padding(
      padding: const EdgeInsets.fromLTRB(31, 9, 24, 12),
      child: LayoutBuilder(
        builder: (ctx, box) {
          final columns = wide ? (box.maxWidth ~/ 288).clamp(2, 6) : (box.maxWidth ~/ 190).clamp(4, 10);
          final width = (box.maxWidth - 16 - (columns - 1) * 16) / columns;
          final height = width * (wide ? 9 / 16 : 1.4) + 54;
          final stride = height + 23;
          grid = (columns: columns, stride: stride);
          final cards = CustomScrollView(
            key: PageStorageKey(mode),
            controller: scroll,
            scrollCacheExtent: const ScrollCacheExtent.pixels(350),
            slivers: [
              if (library) SliverToBoxAdapter(child: _summary(count)),
              if (shown == 0)
                SliverFillRemaining(hasScrollBody: false, child: _empty())
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(0, 2, 16, 24),
                  sliver: SliverGrid.builder(
                    itemCount: shown,
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: columns,
                      mainAxisSpacing: 23,
                      crossAxisSpacing: 16,
                      mainAxisExtent: height,
                    ),
                    itemBuilder: (ctx, index) {
                      if (frames) return _frameCard(prefs.frames[index]);
                      final title = inBt && !_browsingSeries ? titles[index] : null;
                      final card = _poster(title?.film ?? movies[start + index], title: title, wide: wide);
                      if (start + index != searchIndex) return card;
                      return DecoratedBox(
                        decoration: BoxDecoration(border: Border.all(color: context.accent, width: 2)),
                        child: card,
                      );
                    },
                  ),
                ),
              if (library && normal.scope != '本机' && shown >= 12)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(0, 6, 16, 36),
                    child: Center(child: _libraryPager()),
                  ),
                ),
            ],
          );
          return Column(
            children: [
              _follow(_header(count), vertical: 10),
              if (inBt) _follow(_continuousNavigation(count, columns, stride), horizontal: 22, vertical: 16),
              Expanded(
                child: Scrollbar(
                  controller: scroll,
                  child: ScrollConfiguration(
                    behavior: ScrollConfiguration.of(ctx).copyWith(scrollbars: false),
                    child: ClipRect(child: _follow(cards, vertical: 16, horizontal: 22, page: library)),
                  ),
                ),
              ),
              if (!browsing) _continuousNavigation(count, columns, stride),
            ],
          );
        },
      ),
    );
  }
}

class _Pages extends StatelessWidget {
  const _Pages(this.page, this.total, this.jump, {this.busy = false, this.mixed = false});
  final int page, total;
  final bool busy, mixed;
  final ValueChanged<int> jump;

  @override
  Widget build(BuildContext context) {
    Widget arrow(IconData icon, String tooltip, VoidCallback? action) => IconButton(
      onPressed: action,
      tooltip: tooltip,
      style: IconButton.styleFrom(
        minimumSize: const Size.square(32),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: Icon(icon, size: 18),
    );

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        arrow(Icons.chevron_left_rounded, '上一页', page > 1 ? () => jump(page - 1) : null),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Tooltip(
            message: '跳转页码',
            child: TextButton(
              onPressed: !busy && total > 1
                  ? () => _showPagePicker(context, page, total, jump, mixed: mixed)
                  : null,
              style: TextButton.styleFrom(
                foregroundColor: context.muted,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(mixed ? '第 $page 页' : '$page   /   $total', semanticsLabel: '跳转页码，当前第 $page 页'),
            ),
          ),
        ),
        arrow(Icons.chevron_right_rounded, '下一页', !busy && page < total ? () => jump(page + 1) : null),
      ],
    );
  }
}

Future<void> _showPagePicker(
  BuildContext context,
  int page,
  int total,
  ValueChanged<int> jump, {
  bool mixed = false,
}) async {
  final selected = await centeredPanel<int>(
    context,
    (ctx) => SizedBox(height: 290, child: _PagePicker(page, total, mixed)),
  );
  if (selected != null && selected != page && context.mounted) jump(selected);
}

class _PagePicker extends StatefulWidget {
  const _PagePicker(this.page, this.total, this.mixed);
  final int page, total;
  final bool mixed;
  @override
  State<_PagePicker> createState() => _PagePickerState();
}

class _PagePickerState extends State<_PagePicker> {
  late final input = TextEditingController(text: '${widget.page}')
    ..selection = TextSelection(baseOffset: 0, extentOffset: '${widget.page}'.length);
  String? issue;

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  void submit() {
    final n = int.tryParse(input.text);
    if (n == null || n < 1 || n > widget.total) {
      setState(() => issue = '请输入 1 到 ${widget.total} 之间的页码。');
    } else {
      Navigator.pop(context, n);
    }
  }

  @override
  Widget build(BuildContext context) => Panel.list('跳到哪一页？', [
    const SizedBox(height: 6),
    Hint('可输入 1 到 ${widget.total}，当前是第 ${widget.page} 页'),
    const SizedBox(height: 8),
    TextField(
      autofocus: true,
      controller: input,
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
      decoration: InputDecoration(errorText: issue),
      onChanged: (_) {
        if (issue != null) setState(() => issue = null);
      },
      onSubmitted: (_) => submit(),
    ),
    const SizedBox(height: 18),
    Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        FilledButton(onPressed: submit, child: const Text('跳转')),
        TextButton(onPressed: () => Navigator.pop(context, 1), child: const Text('第一页')),
        if (!widget.mixed)
          TextButton(onPressed: () => Navigator.pop(context, widget.total), child: const Text('最后一页')),
      ],
    ),
  ]);
}
