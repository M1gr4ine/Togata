import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/gestures.dart' show Drag;
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart'
    show RenderSliverGrid, SliverConstraints, SliverGeometry, SliverGridRegularTileLayout;

import '../catalog/browse_options.dart' as options;
import '../catalog/catalog.dart';
import '../ui/episodes.dart';
import '../ui/imdb.dart';
import '../ui/theme.dart';
import 'library.dart';
import 'quality.dart';
import 'sources.dart';
import 'widgets.dart';

typedef OpenMovie = void Function(Film movie, {BtTitle? torrent});

// The top bar can search before the library tab is built. Use the same movie
// pool here and in the grid, including locally verified versions.
List<Film> browseMobileMovies(
  MobileLibrary library, {
  required String query,
  required int tier,
  String scope = '全部',
  String genre = '',
  String region = '',
  String period = '',
  Set<String> genres = const {},
  Set<String> regions = const {},
  Set<String> periods = const {},
  Set<String> ratings = const {},
  Set<String> doubanRatings = const {},
  Set<int> tiers = const {},
  CatalogSort sort = CatalogSort.recommended,
}) {
  final films = scope == '已核验 BT'
      ? const <Film>[]
      : library.browse(
          scope: scope,
          query: query,
          genre: genre,
          region: region,
          period: period,
          genres: genres,
          regions: regions,
          periods: periods,
          ratings: ratings,
          doubanRatings: doubanRatings,
          tiers: tiers,
          tier: tier,
          sort: sort,
        );
  if (scope != '已核验 BT' && (tier == 0 && tiers.isEmpty || scope != '全部' && scope != '典藏')) return films;
  final quality = mobileQuality(library);
  final extra = [
    if (scope != '已核验 BT') ...quality.recent,
    ...?quality.checked?.activeFilms(withRoutes: true),
  ];
  if (extra.isEmpty) return films;
  final filter = CatalogFilter(
    scope: '在线',
    genre: genre,
    region: region,
    period: period,
    genres: genres,
    regions: regions,
    periods: periods,
    ratings: ratings,
    doubanRatings: doubanRatings,
    tiers: tiers,
    tier: tier,
    sort: sort,
  );
  final combined = [...films, ...extra];
  return query.isEmpty
      ? library.catalog.browse(filter: filter, enabled: library.enabled, additions: combined)
      : library.catalog.search(
          query,
          filter: filter,
          enabled: library.enabled,
          additions: combined,
          limit: 1000,
        );
}

Future<void> scrollToStart(ScrollController scroll) async {
  if (!scroll.hasClients || scroll.offset == 0) return;
  // Avoid flying through thousands of covers on a long return trip.
  final height = scroll.position.viewportDimension;
  if (height <= 0 || MediaQuery.disableAnimationsOf(scroll.position.context.storageContext)) {
    scroll.jumpTo(0);
    return;
  }
  if (scroll.offset > 2 * height) scroll.jumpTo(height);
  await scroll.animateTo(0, duration: const Duration(milliseconds: 270), curve: Curves.easeOutCubic);
}

class MobileBrowser extends StatefulWidget {
  const MobileBrowser({super.key, required this.library, required this.onFilm, this.searchController});
  final MobileLibrary library;
  final OpenMovie onFilm;
  final TextEditingController? searchController;

  @override
  State<MobileBrowser> createState() => MobileBrowserState();
}

class MobileBrowserState extends State<MobileBrowser> with SingleTickerProviderStateMixin {
  late final tabs = TabController(
    length: 2,
    vsync: this,
    animationDuration: const Duration(milliseconds: 250),
  )..addListener(_libraryChanged);
  final pages = [GlobalKey<_LibraryPageState>(), GlobalKey<_LibraryPageState>()];
  final clearAction = ValueNotifier<VoidCallback?>(null);
  int active = 0;

  void _libraryChanged() {
    if (tabs.index == active) return;
    active = tabs.index;
    FocusManager.instance.primaryFocus?.unfocus();
    pages[active].currentState?.applyQuery();
    _filtersChanged();
  }

  void _filtersChanged() {
    final page = pages[active].currentState;
    clearAction.value = page != null && page.filters.isNotEmpty ? page.clearFilters : null;
  }

  @override
  void dispose() {
    clearAction.dispose();
    tabs.dispose();
    super.dispose();
  }

  void toTop() => scrollToStart(pages[active].currentState!.scroll);

  bool search() {
    // A drag reveals the neighbouring grid before TabController changes its index.
    for (final page in pages) {
      page.currentState?.applyQuery();
    }
    return (pages[active].currentState?.count ?? 0) > 0;
  }

  void showArrivals() {
    tabs.index = 0;
    final page = pages[0].currentState;
    if (page != null) {
      page.showArrivals();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) pages[0].currentState?.showArrivals();
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void leaveLibrary() {
    pages[0].currentState!.leaveDiscovery();
  }

  bool handleBack() {
    if (tabs.index == 0) return false;
    tabs.animateTo(0);
    return true;
  }

  Widget _libraryBar() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Flexible(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 235),
            child: TabBar(
              controller: tabs,
              dividerColor: Colors.transparent,
              indicatorSize: TabBarIndicatorSize.tab,
              indicatorPadding: const EdgeInsets.symmetric(vertical: 5),
              indicator: BoxDecoration(color: context.ink, borderRadius: BorderRadius.circular(6)),
              labelColor: context.ground,
              unselectedLabelColor: context.muted,
              labelStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              labelPadding: const EdgeInsets.symmetric(horizontal: 6),
              tabs: const [
                Tab(child: FittedBox(child: Text('普通片库'))),
                Tab(child: FittedBox(child: Text('BT 片库'))),
              ],
            ),
          ),
        ),
        ValueListenableBuilder(
          valueListenable: clearAction,
          builder: (context, clear, _) => TextButton(onPressed: clear, child: const Text('清空筛选')),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, space) => Column(
      children: [
        // Leave room for the filter row when a landscape keyboard covers the grid.
        if (space.maxHeight >= 56 + 48) _libraryBar(),
        Expanded(
          child: TabBarView(
            controller: tabs,
            children: [
              for (var i = 0; i < pages.length; i++)
                _LibraryPage(
                  key: pages[i],
                  library: widget.library,
                  onFilm: widget.onFilm,
                  bt: i == 1,
                  searchController: widget.searchController,
                  onFiltersChanged: _filtersChanged,
                ),
            ],
          ),
        ),
      ],
    ),
  );
}

class _LibraryPage extends StatefulWidget {
  const _LibraryPage({
    super.key,
    required this.library,
    required this.bt,
    required this.onFilm,
    required this.searchController,
    required this.onFiltersChanged,
  });
  final MobileLibrary library;
  final bool bt;
  final OpenMovie onFilm;
  final TextEditingController? searchController;
  final VoidCallback onFiltersChanged;
  @override
  State<_LibraryPage> createState() => _LibraryPageState();
}

const _regular = ['全部', '最近上新', '精选', '片源目录', '典藏', '个人片库', '已核验 BT'];
const _btGrades = [
  '不限画质',
  '只看实测',
  '实测 4K',
  '实测 2K',
  '实测 1080p',
  '实测 720p',
  '标称 4K',
  '标称 2K',
  '标称 1080p',
  '标称 720p',
];

class _LibraryPageState extends State<_LibraryPage> with AutomaticKeepAliveClientMixin {
  DragStartDetails? swipeStart;
  Drag? swipe;
  final scroll = ScrollController();
  final filterScroll = ScrollController();
  final filters = <String, Set<String>>{};
  String? get scope => filters['范围']?.single;
  String get _input => widget.searchController?.text.trim() ?? '';
  late String query = _input;
  int page = 1;
  List<Film> films = const [];
  Set<String> sources = const {};
  late List<Film> arrivals = widget.library.catalog.arrivals.films;
  int importRevision = 0;
  MobileQuality get quality => mobileQuality(widget.library);
  late int pinned = widget.library.profile.filterTier;
  List<BtTitle> titles = const [];
  BtCatalog? btCatalog;
  bool failed = false;
  bool directoryCoversApproved = false;
  ({Map<String, Set<String>> filters, bool series})? beforeDiscovery;
  bool series = false;
  bool get bt => widget.bt;
  bool get btFilms => bt && !series;
  Map<CatalogSort, String> get order => series ? options.seriesOrder : options.order;
  @override
  bool get wantKeepAlive => true;
  int get count => btFilms ? titles.length : films.length;
  int get pages => bt ? 1 : (count / options.sheetSize).ceil();
  int get start => (page - 1) * options.sheetSize;
  Map<String, List<String>> get choices => {
    if (bt || !series) '范围': bt ? (series ? options.btSeriesScopes : options.btScopes) : _regular,
    '类型': series ? const ['全部类型', ...options.seriesGenres] : options.genres,
    '地区': series ? options.seriesRegions : options.regions,
    '年份': btFilms ? const [...options.years, '2021 年起'] : options.years,
    'IMDb 评分': options.ratings,
    '豆瓣评分': options.ratings,
    if (!series) '画质': bt ? _btGrades : options.tiers,
    '排序': order.values.toList(),
  };

  @override
  void initState() {
    super.initState();
    quality.addListener(_qualityChanged);
    widget.library.catalog.ratings.addListener(_qualityChanged);
    if (bt) {
      _loadBt();
    } else {
      _refresh();
      if (pinned > 0) _loadBt();
      widget.library.addListener(_syncDirectory);
      _syncDirectory();
    }
  }

  @override
  void dispose() {
    quality.removeListener(_qualityChanged);
    widget.library.catalog.ratings.removeListener(_qualityChanged);
    if (!bt) widget.library.removeListener(_syncDirectory);
    swipe?.cancel();
    filterScroll.dispose();
    scroll.dispose();
    super.dispose();
  }

  void _swipe(DragUpdateDetails details) {
    // Lock the gesture to one pager, including when a drag reverses midway.
    final start = swipeStart;
    if (start != null) {
      swipeStart = null;
      final inner = Scrollable.of(context, axis: Axis.horizontal);
      final edge = details.delta.dx > 0 ? inner.position.extentBefore : inner.position.extentAfter;
      final target = edge == 0 ? Scrollable.of(inner.context, axis: Axis.horizontal) : inner;
      swipe = target.position.drag(start, () => swipe = null);
    }
    swipe?.update(details);
  }

  void applyQuery() {
    final text = _input;
    if (text != query) {
      query = text;
      _update();
    }
  }

  void showArrivals() {
    query = '';
    widget.searchController?.clear();
    beforeDiscovery = (filters: Map.of(filters), series: series);
    series = false;
    filters.clear();
    filters['范围'] = const {'最近上新'};
    if (filterScroll.hasClients) filterScroll.jumpTo(0);
    _update();
  }

  void leaveDiscovery() {
    if (beforeDiscovery case final previous?) {
      beforeDiscovery = null;
      series = previous.series;
      filters
        ..clear()
        ..addAll(previous.filters);
      _update();
    }
  }

  Future<void> _syncDirectory() async {
    final selected = widget.library.enabled;
    final sameSources = setEquals(sources, selected);
    final next = widget.library.catalog.arrivals.films;
    if (sameSources && importRevision == widget.library.importRevision && identical(arrivals, next)) return;
    arrivals = next;
    importRevision = widget.library.importRevision;
    sources = selected;
    if (!sameSources && selected.isNotEmpty) {
      try {
        await widget.library.catalog.prepareDirectory(selected);
        if (mounted && !directoryCoversApproved) {
          widget.library.net.approveCovers(widget.library.catalog.bundledCoverUrls);
          directoryCoversApproved = true;
        }
      } on Exception {
        if (!mounted || selected != sources) return;
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('本机片源目录加载失败。')));
      }
    }
    if (!mounted || !setEquals(selected, sources)) return;
    setState(() {
      _refresh();
      page = page.clamp(1, math.max(1, pages));
    });
  }

  Future<void> _loadBt() async {
    if (failed) setState(() => failed = false);
    try {
      final catalog = await quality.load();
      if (mounted)
        setState(() {
          btCatalog = catalog;
          _refresh();
        });
    } catch (_) {
      if (mounted && (bt || scope == '已核验 BT')) setState(() => failed = true);
    }
  }

  void _qualityChanged() {
    if (!mounted) return;
    final tier = widget.library.profile.filterTier;
    final changed = !bt && pinned != tier;
    if (changed && scroll.hasClients) scroll.jumpTo(0);
    setState(() {
      if (changed) filters.remove('画质');
      pinned = tier;
      _refresh();
      page = changed ? 1 : page.clamp(1, math.max(1, pages));
    });
    if (changed) widget.onFiltersChanged();
    if (changed && tier > 0 && quality.catalog == null) _loadBt();
  }

  void _refresh() {
    final genres = filters['类型'] ?? const <String>{};
    final regions = filters['地区'] ?? const <String>{};
    final periods = filters['年份'] ?? const <String>{};
    final ratings = filters['IMDb 评分'] ?? const <String>{};
    final doubanRatings = filters['豆瓣评分'] ?? const <String>{};
    final sort = order.entries
        .firstWhere((e) => e.value == (filters['排序']?.single ?? order.values.first))
        .key;
    if (series) {
      if (bt) {
        final catalog = btCatalog;
        films = catalog == null
            ? const []
            : widget.library.catalog.browseBtSeries(
                catalog,
                filter: CatalogFilter(
                  query: query,
                  genres: genres,
                  regions: regions,
                  periods: periods,
                  ratings: ratings,
                  doubanRatings: doubanRatings,
                  sort: sort,
                ),
                matchedOnly: scope != options.btSeriesScopes.last,
              );
      } else {
        films = widget.library.browse(
          scope: '电视剧',
          query: query,
          genres: genres,
          regions: regions,
          periods: periods,
          ratings: ratings,
          doubanRatings: doubanRatings,
          sort: sort,
        );
      }
      return;
    }
    final chosen = filters['画质'] ?? const <String>{};
    if (bt) {
      final russian = scope == '只看俄站' || scope == '俄站升级';
      final upgrades = scope == '原片升级' || scope == '俄站升级';
      final advertised = <int>{
        for (final label in chosen)
          if (label.startsWith('标称 ')) btTier(label.split(' ').last),
      };
      final measured = <int>{
        for (final label in chosen)
          if (label.startsWith('实测 ')) btTier(label.split(' ').last),
      };
      final anyGrade = chosen.contains('只看实测');
      final checkGrades = anyGrade || measured.isNotEmpty;
      titles =
          btCatalog?.browse(
            BtFilter(
              query: query,
              genres: genres,
              regions: regions,
              periods: periods,
              ratings: ratings,
              doubanRatings: doubanRatings,
              // A verified resolution may differ from the advertised one.
              tiers: checkGrades ? const {} : advertised,
              sort: checkGrades ? CatalogSort.recommended : sort,
              russian: russian,
              upgrades: upgrades,
            ),
          ) ??
          const [];
      if (checkGrades) {
        final grades = <BtTitle, int>{};
        final matches = titles.where((title) {
          final observed = quality.btGrades(title, russian: russian, upgrades: upgrades);
          var best = observed.firstWhere((tier) => anyGrade || measured.contains(tier), orElse: () => 0);
          for (final tier in advertised) {
            if (tier > best &&
                (upgrades ? title.upgrade(tier, russian: russian) : title.includes(tier, russian: russian))) {
              best = tier;
            }
          }
          if (best == 0) return false;
          if (sort == CatalogSort.quality) grades[title] = best;
          return true;
        }).toList();
        titles = sort.order(
          matches,
          qualityOf: (title) => grades[title]!,
          ratings: widget.library.catalog.ratings,
        );
      }
    } else {
      films = browseMobileMovies(
        widget.library,
        scope: scope ?? _regular.first,
        query: query,
        genres: genres,
        regions: regions,
        periods: periods,
        ratings: ratings,
        doubanRatings: doubanRatings,
        tier: pinned,
        tiers: pinned > 0 ? const {} : chosen.map(btTier).toSet(),
        sort: sort,
      );
    }
  }

  void _update() {
    widget.onFiltersChanged();
    if (scroll.hasClients) scroll.jumpTo(0);
    setState(() {
      page = 1;
      _refresh();
    });
  }

  void clearFilters() {
    beforeDiscovery = null;
    filters.clear();
    if (!bt) failed = false;
    if (filterScroll.hasClients) filterScroll.jumpTo(0);
    _update();
  }

  void _selectKind(bool value) {
    if (series == value) return;
    if (filterScroll.hasClients) filterScroll.jumpTo(0);
    series = value;
    if (!bt) failed = false;
    filters.remove('范围');
    final allowed = choices;
    filters
      ..updateAll((key, selected) => selected.where((value) => allowed[key]?.contains(value) == true).toSet())
      ..removeWhere((key, selected) => selected.isEmpty);
    _update();
  }

  Future<void> _openBtSeries(Film show, {BtTitle? torrent}) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final library = widget.library;
    final episode = await chooseEpisode(
      context,
      show,
      library.catalog.btEpisodesOf(show),
      library.profile,
      ratings: library.catalog.ratings,
    );
    if (mounted && episode != null) widget.onFilm(episode);
  }

  Future<void> _pick(String label, List<String> values) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final grades = !bt && label == '画质';
    if (grades && pinned > 0) {
      await showMobileQuality(context, widget.library);
      return;
    }
    final initial = filters[label] ?? const <String>{};
    final multiple = label != '范围' && label != '排序';
    var selected = initial;
    final result = await showModalBottomSheet<Set<String>>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      backgroundColor: context.panel,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (context) => StatefulBuilder(
        builder: (context, update) {
          Widget chip(String value) {
            final active = selected.isEmpty ? value == values.first : selected.contains(value);
            final style = TextStyle(color: active ? context.ground : context.ink);
            if (!multiple) {
              return ChoiceChip(
                label: Text(value),
                selected: active,
                showCheckmark: false,
                selectedColor: context.ink,
                backgroundColor: context.ground,
                labelStyle: style,
                onSelected: (_) => Navigator.pop(context, value == values.first ? <String>{} : {value}),
              );
            }
            return FilterChip(
              label: Text(value),
              selected: active,
              showCheckmark: false,
              selectedColor: context.ink,
              backgroundColor: context.ground,
              labelStyle: style,
              onSelected: (_) =>
                  update(() => selected = options.toggleSelection(selected, value, values.first)),
            );
          }

          return SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .65),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: Row(
                      children: [
                        Expanded(child: Text(grades ? '按实测画质筛选' : label, style: headline(23))),
                        if (multiple)
                          TextButton(
                            onPressed: () => Navigator.pop(context, selected),
                            child: const Text('完成'),
                          ),
                      ],
                    ),
                  ),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(20, 10, 20, 24),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (label == 'IMDb 评分' || label == '豆瓣评分' ||
                              label == '排序' && !widget.library.catalog.ratings.available)
                            ImdbUpdate(widget.library.catalog.ratings),
                          Wrap(spacing: 8, runSpacing: 4, children: values.map(chip).toList()),
                          if (label == '豆瓣评分')
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: Text(
                                doubanRatingNote,
                                style: TextStyle(color: context.muted, fontSize: 13),
                              ),
                            ),
                          if (grades)
                            TextButton(
                              onPressed: () => Navigator.pop(context, const {'首选画质'}),
                              child: const Text('固定首选画质和设置预读'),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (!mounted || result == null || setEquals(result, initial)) return;
    if (grades && result.contains('首选画质')) {
      await showMobileQuality(context, widget.library);
      return;
    }
    if (result.isEmpty) {
      filters.remove(label);
    } else {
      filters[label] = result;
    }
    if (!bt && label == '范围') {
      failed = false;
      if (scope == '已核验 BT' && quality.catalog == null) _loadBt();
    }
    if (grades && filters.containsKey('画质') && quality.catalog == null) _loadBt();
    _update();
  }

  String _filterLabel(String key, String first) {
    if (!bt && key == '画质' && pinned > 0) return '实测 ${qualityName(pinned)}';
    final selected = filters[key];
    if (selected == null) return key == '范围' ? first : key;
    final summary = options.selectionLabel(selected, first);
    return switch (key) {
      'IMDb 评分' => 'IMDb $summary',
      '豆瓣评分' => '豆瓣 $summary',
      _ => summary,
    };
  }

  Widget _filters() => SizedBox(
    height: 48,
    child: Row(
      children: [
        Expanded(
          child: ListView(
            key: PageStorageKey('filters-$bt'),
            controller: filterScroll,
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            children: [
              LibraryKindSelector(series: series, onChanged: _selectKind),
              for (final entry in choices.entries)
                TextButton(
                  key: ValueKey('filter-${entry.key}'),
                  onPressed: () => _pick(entry.key, entry.value),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                    foregroundColor: filters.containsKey(entry.key) || !bt && entry.key == '画质' && pinned > 0
                        ? context.accent
                        : context.muted,
                  ),
                  child: Row(
                    children: [
                      Text(_filterLabel(entry.key, entry.value.first)),
                      const Icon(Icons.expand_more, size: 16),
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (btFilms)
          IconButton(
            tooltip: '核验 BT 片源',
            onPressed: () => showMobileVerification(context, widget.library),
            icon: const Icon(Icons.fact_check_outlined, size: 21),
          )
        else if (!bt)
          IconButton(
            tooltip: '选择片源',
            onPressed: () => chooseMobileSources(context, widget.library),
            icon: const Icon(Icons.dns_outlined, size: 20),
          ),
      ],
    ),
  );

  void _goTo(int value) {
    if (value == page || value < 1 || value > pages) return;
    FocusManager.instance.primaryFocus?.unfocus();
    if (scroll.hasClients) scroll.jumpTo(0);
    setState(() => page = value);
  }

  Future<void> _jump() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final result = await showDialog<int>(
      context: context,
      builder: (_) => _PageJump(page: page, pages: pages),
    );
    if (result != null && mounted) _goTo(result);
  }

  Widget _pagination() => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      IconButton(
        tooltip: '上一页',
        constraints: const BoxConstraints.tightFor(width: 48, height: 48),
        onPressed: page > 1 ? () => _goTo(page - 1) : null,
        icon: const Icon(Icons.chevron_left),
      ),
      TextButton(
        style: TextButton.styleFrom(foregroundColor: context.ink, minimumSize: const Size(56, 48)),
        onPressed: _jump,
        child: Text('$page / $pages'),
      ),
      IconButton(
        tooltip: '下一页',
        constraints: const BoxConstraints.tightFor(width: 48, height: 48),
        onPressed: page < pages ? () => _goTo(page + 1) : null,
        icon: const Icon(Icons.chevron_right),
      ),
    ],
  );

  Widget _counter() => Row(
    mainAxisAlignment: MainAxisAlignment.spaceBetween,
    children: [
      Flexible(
        child: Text('$count 部${series ? '电视剧' : '电影'}', style: TextStyle(color: context.muted, fontSize: 13)),
      ),
      if (pages > 1) _pagination(),
    ],
  );

  Widget _message() {
    if (failed)
      return Column(
        children: [
          const Text('BT 目录加载失败'),
          TextButton(onPressed: _loadBt, child: const Text('重试')),
        ],
      );
    if (bt && btCatalog == null || scope == '已核验 BT' && quality.catalog == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final library = widget.library;
    final enabled = library.enabled;
    if (series &&
        !bt &&
        (enabled.isEmpty || library.catalog.sitesIndexed && !library.catalog.hasSeries(enabled))) {
      return Column(
        children: [
          Text('请先启用非凡资源或魔都资源', style: TextStyle(color: context.muted)),
          TextButton(onPressed: () => chooseMobileSources(context, library), child: const Text('选择片源')),
        ],
      );
    }
    return Column(
      children: [
        Text('没有找到符合条件的${series ? '电视剧' : '电影'}', style: TextStyle(color: context.muted)),
        if (!bt && !series && pinned > 0)
          TextButton(
            onPressed: () => showMobileQuality(context, widget.library),
            child: const Text('调整首选画质'),
          ),
        if (!bt && !series && query.isNotEmpty && filters.containsKey('范围'))
          TextButton(
            onPressed: () {
              filters.remove('范围');
              _update();
            },
            child: const Text('在全部片目中搜索'),
          ),
        if (filters.isNotEmpty || query.isNotEmpty)
          TextButton(
            onPressed: () {
              query = '';
              widget.searchController?.clear();
              clearFilters();
            },
            child: const Text('清除搜索和筛选'),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final visible = btFilms
        ? const <Film>[]
        : bt
        ? films
        : films.skip(start).take(options.sheetSize).toList();
    return GestureDetector(
      excludeFromSemantics: true,
      onHorizontalDragStart: (details) {
        FocusManager.instance.primaryFocus?.unfocus();
        swipeStart = details;
      },
      onHorizontalDragUpdate: _swipe,
      onHorizontalDragEnd: (details) => swipe?.end(details),
      onHorizontalDragCancel: () => swipe?.cancel(),
      child: CustomScrollView(
        key: PageStorageKey('mobile-library-$bt'),
        controller: scroll,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        slivers: [
          SliverToBoxAdapter(child: _filters()),
          if (count > 0) ...[
            SliverToBoxAdapter(
              child: Padding(padding: const EdgeInsets.fromLTRB(18, 0, 6, 8), child: _counter()),
            ),
            MobileFilmGrid(
              library: widget.library,
              films: visible,
              titles: btFilms ? titles : const [],
              onFilm: bt && series ? _openBtSeries : widget.onFilm,
            ),
            if (pages > 1)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: Center(child: _pagination()),
                ),
              ),
          ] else
            SliverToBoxAdapter(
              child: Padding(padding: const EdgeInsets.all(32), child: _message()),
            ),
        ],
      ),
    );
  }
}

enum FilmGridLayout { standard, posterWall }

class MobileFilmGrid extends StatelessWidget {
  const MobileFilmGrid({
    required this.library,
    required this.films,
    required this.onFilm,
    this.titles = const [],
    this.layout = FilmGridLayout.standard,
    super.key,
  });
  final MobileLibrary library;
  final List<Film> films;
  final List<BtTitle> titles;
  final OpenMovie onFilm;
  final FilmGridLayout layout;

  @override
  Widget build(BuildContext context) => SliverPadding(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 18),
    sliver: _PosterGrid(
      gridDelegate: _PosterLayout(layout),
      itemCount: titles.isEmpty ? films.length : titles.length,
      itemBuilder: (context, index) {
        final title = titles.isEmpty ? null : titles[index];
        final film = title?.film ?? films[index];
        return MobilePoster(
          library,
          film,
          () => onFilm(film, torrent: title),
          compact: layout == FilmGridLayout.posterWall,
          bt: title,
        );
      },
    ),
  );
}

// Calculate dimensions during layout. A SliverLayoutBuilder would rebuild the
// grid's child delegate and its visible posters for every change in scroll offset.
class _PosterLayout extends SliverGridDelegate {
  const _PosterLayout(this.layout);
  final FilmGridLayout layout;

  @override
  SliverGridRegularTileLayout getLayout(SliverConstraints constraints) {
    final width = constraints.crossAxisExtent;
    const gap = 12.0;
    final (columns, coverRatio) = switch (layout) {
      FilmGridLayout.standard => (math.max(2, ((width + gap) / 128).floor()), 1.4),
      FilmGridLayout.posterWall => (
        switch (width) {
          < 316 => 2,
          < 616 => 3,
          _ => 6,
        },
        3 / 2,
      ),
    };
    final cell = math.max(0.0, (width - (columns - 1) * gap) / columns);
    final height = cell * coverRatio + 50;
    return SliverGridRegularTileLayout(
      crossAxisCount: columns,
      crossAxisStride: cell + gap,
      mainAxisStride: height + 14,
      childMainAxisExtent: height,
      childCrossAxisExtent: cell,
      reverseCrossAxis: false,
    );
  }

  @override
  bool shouldRelayout(_PosterLayout oldDelegate) => oldDelegate.layout != layout;
}

class _PosterGrid extends SliverGrid {
  _PosterGrid({required super.gridDelegate, required super.itemCount, required super.itemBuilder})
    : super.builder();

  @override
  RenderSliverGrid createRenderObject(BuildContext context) =>
      _AnchoredGrid(childManager: context as SliverMultiBoxAdaptorElement, gridDelegate: gridDelegate);
}

class _AnchoredGrid extends RenderSliverGrid {
  _AnchoredGrid({required super.childManager, required super.gridDelegate});
  SliverGridRegularTileLayout? previous;
  double header = 0, offset = 0;

  @override
  void performLayout() {
    // Only the grid at the viewport's leading edge should anchor a rotation.
    final before = previous;
    // After rotation a taller preceding shelf can clamp the new scrollOffset to zero.
    final headerShift = constraints.precedingScrollExtent - header;
    final y = offset;
    final after = (gridDelegate as _PosterLayout).getLayout(constraints);
    previous = after;
    header = constraints.precedingScrollExtent;
    offset = constraints.scrollOffset;
    if (before != null &&
        y > 0 &&
        (before.crossAxisCount != after.crossAxisCount || before.mainAxisStride != after.mainAxisStride) &&
        y < before.computeMaxScrollOffset(childManager.childCount)) {
      // Anchor the first visible card centre. If only the bottom of this grid
      // remains, track its last card so the next shelf stays in view.
      final row = ((y - before.childMainAxisExtent / 2) / before.mainAxisStride).ceil();
      final anchor = math.min(row * before.crossAxisCount, childManager.childCount - 1);
      final oldTop = before.getGeometryForChildIndex(anchor).scrollOffset;
      final newTop = after.getGeometryForChildIndex(anchor).scrollOffset;
      final fraction = (y - oldTop) / before.childMainAxisExtent;
      final target = math.max(0.0, newTop + fraction * after.childMainAxisExtent);
      final correction = headerShift + target - y;
      if (correction.abs() > .01) {
        geometry = SliverGeometry(scrollOffsetCorrection: correction);
        return;
      }
    }
    super.performLayout();
  }
}

class _PageJump extends StatefulWidget {
  const _PageJump({required this.page, required this.pages});
  final int page, pages;
  @override
  State<_PageJump> createState() => _PageJumpState();
}

class _PageJumpState extends State<_PageJump> {
  late final input = TextEditingController(text: '${widget.page}')
    ..selection = TextSelection(baseOffset: 0, extentOffset: '${widget.page}'.length);
  bool invalid = false;

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  void _submit() {
    final next = int.tryParse(input.text);
    if (next != null && next >= 1 && next <= widget.pages) {
      Navigator.pop(context, next);
    } else {
      setState(() => invalid = true);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
    scrollable: true,
    title: Text('跳到哪一页？', style: headline(22)),
    content: TextField(
      key: const ValueKey('page-input'),
      controller: input,
      autofocus: true,
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      onSubmitted: (_) => _submit(),
      onChanged: (_) {
        if (invalid) setState(() => invalid = false);
      },
      decoration: InputDecoration(labelText: '1 – ${widget.pages}', errorText: invalid ? '页码超出范围' : null),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context, 1), child: const Text('第一页')),
      TextButton(onPressed: () => Navigator.pop(context, widget.pages), child: const Text('最后一页')),
      TextButton(onPressed: _submit, child: const Text('跳转')),
    ],
  );
}
