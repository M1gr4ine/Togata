import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart'
    show RenderSliverGrid, SliverConstraints, SliverGeometry, SliverGridRegularTileLayout;

import '../catalog/browse_options.dart' as options;
import '../catalog/catalog.dart';
import '../ui/episodes.dart';
import '../ui/imdb.dart';
import '../ui/library_movies.dart';
import '../ui/theme.dart';
import 'library.dart';
import 'quality.dart';
import 'sources.dart';
import 'widgets.dart';

typedef OpenMovie = void Function(Film movie, {BtTitle? torrent});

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
  const MobileBrowser({
    super.key,
    required this.library,
    required this.onFilm,
    this.searchController,
    this.initialSeries = false,
  });
  final MobileLibrary library;
  final OpenMovie onFilm;
  final TextEditingController? searchController;
  final bool initialSeries;

  @override
  State<MobileBrowser> createState() => MobileBrowserState();
}

const _movies = ['全部', '普通目录', ...options.btScopes, '最近上新', '精选', '片源目录', '典藏', '个人片库'];
const _btGrades = ['不限画质', '标称 4K', '标称 2K', '标称 1080p', '标称 720p'];

class MobileBrowserState extends State<MobileBrowser> {
  final scroll = ScrollController();
  final filterScroll = ScrollController();
  final filters = <String, Set<String>>{};
  String? get scope => filters['范围']?.single;
  String? get _localScope {
    if (series) return '剧集';
    return scope == '全部' || scope == '普通目录' ? null : scope;
  }

  Iterable<SourceRule> get _searchRules => widget.library.catalog
      .enabledRules(widget.library.enabled, custom: widget.library.profile.custom)
      .where((rule) => !rule.directoryOnly);
  String get _input => widget.searchController?.text.trim() ?? '';
  late String query = _input;
  int page = 1;
  late LibraryMovies films;
  Set<String> sources = const {};
  late List<Film> arrivals = widget.library.catalog.arrivals.films;
  int importRevision = 0;
  MobileQuality get quality => mobileQuality(widget.library);
  late int pinned = widget.library.profile.filterTier;
  bool failed = false;
  bool directoryCoversApproved = false;
  StreamSubscription<OnlineUpdate>? _searching;
  String? _submitted;
  List<Film> _online = const [];
  int _searchRevision = 0, _responded = 0;
  bool _searchBusy = false;
  String? _searchProblem;
  ({Map<String, Set<String>> filters, bool series})? beforeDiscovery;
  late bool series = widget.initialSeries;
  bool get btOnly => options.btScopes.contains(scope);
  bool get includesBt => series || scope == null || btOnly;
  Map<CatalogSort, String> get order => series ? options.seriesOrder : options.order;
  int get count => films.length;
  int get pages => btOnly ? 1 : (count / options.sheetSize).ceil();
  int get start => (page - 1) * options.sheetSize;
  Map<String, List<String>> get choices => {
    '范围': series ? options.btSeriesScopes : _movies,
    '类型': series ? const ['全部类型', ...options.seriesGenres] : options.genres,
    '地区': series ? options.seriesRegions : options.regions,
    '年份': btOnly ? const [...options.years, '2021 年起'] : options.years,
    'IMDb 评分': options.ratings,
    '豆瓣评分': options.ratings,
    if (!series) '画质': btOnly ? _btGrades : options.tiers,
    '排序': order.values.toList(),
  };

  @override
  void initState() {
    super.initState();
    widget.searchController?.addListener(_inputChanged);
    quality.addListener(_qualityChanged);
    widget.library.catalog.ratings.addListener(_qualityChanged);
    _refresh();
    widget.library.addListener(_syncDirectory);
    _syncDirectory();
    if (widget.library.bt == null) _loadBt();
  }

  @override
  void dispose() {
    widget.searchController?.removeListener(_inputChanged);
    _searchRevision++;
    unawaited(_searching?.cancel());
    quality.removeListener(_qualityChanged);
    widget.library.catalog.ratings.removeListener(_qualityChanged);
    widget.library.removeListener(_syncDirectory);
    filterScroll.dispose();
    scroll.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant MobileBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.searchController != widget.searchController) {
      oldWidget.searchController?.removeListener(_inputChanged);
      widget.searchController?.addListener(_inputChanged);
      _inputChanged();
    }
  }

  void _inputChanged() {
    if (_submitted != null && _input != _submitted) cancelOnline();
  }

  void cancelOnline() {
    if (_submitted == null) return;
    _searchRevision++;
    unawaited(_searching?.cancel());
    _searching = null;
    setState(() {
      _submitted = null;
      _online = const [];
      _searchBusy = false;
      _searchProblem = null;
      _responded = 0;
      _refresh();
    });
  }

  void submitOnline({bool retry = false}) {
    final text = _input;
    if (_localScope != null || !isSearchTerm(text)) return;
    if (_submitted == text && !retry) return;
    final rules = _searchRules.map((rule) => rule.id).toSet();
    if (rules.isEmpty) return;
    if (_submitted == text) {
      _searchRevision++;
      unawaited(_searching?.cancel());
    } else {
      cancelOnline();
    }
    final library = widget.library;
    final revision = ++_searchRevision;
    setState(() {
      _submitted = text;
      _searchBusy = true;
      _searchProblem = null;
      _responded = 0;
    });
    bool current() => mounted && revision == _searchRevision && _input == text;
    _searching = library.catalog
        .searchOnline(text, enabled: rules, custom: library.profile.custom, targetHeight: pinned)
        .listen(
          (update) {
            if (!current()) return;
            setState(() {
              if (update.done) _responded++;
              if (update.issue != null) _searchProblem ??= '${update.name}：${update.issue}';
              final film = update.film;
              if (film != null) {
                _online = mergeFilms([film, ..._online], query: text);
                _refresh();
              }
            });
          },
          onError: (Object error) {
            if (current())
              setState(() {
                _searchBusy = false;
                _searchProblem = '联网搜索失败';
              });
          },
          onDone: () {
            if (current()) setState(() => _searchBusy = false);
          },
        );
  }

  void toTop() => scrollToStart(scroll);

  void search({bool? fromOutsideSeries}) {
    if (fromOutsideSeries != null) {
      series = fromOutsideSeries;
      query = _input;
      clearFilters();
    } else if (_input != query) {
      query = _input;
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

  void leaveLibrary() {
    cancelOnline();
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
    if (!sameSources) cancelOnline();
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
      await widget.library.torrents();
    } on Exception {
      if (mounted) setState(() => failed = true);
      return;
    }
    if (mounted) {
      setState(() {
        _refresh();
        page = page.clamp(1, math.max(1, pages));
      });
    }
  }

  void _qualityChanged() {
    if (!mounted) return;
    final tier = widget.library.profile.filterTier;
    final changed = !series && !btOnly && pinned != tier;
    if (changed && scroll.hasClients) scroll.jumpTo(0);
    setState(() {
      if (changed) filters.remove('画质');
      pinned = tier;
      _refresh();
      page = changed ? 1 : page.clamp(1, math.max(1, pages));
    });
  }

  void _refresh() {
    final chosen = filters['画质'] ?? const <String>{};
    final tier = series || btOnly ? 0 : pinned;
    final tiers = tier > 0 ? const <int>{} : chosen.map((label) => btTier(label.split(' ').last)).toSet();
    final sort = order.entries
        .firstWhere((e) => e.value == (filters['排序']?.single ?? order.values.first))
        .key;
    films = widget.library.browse(
      scope: scope ?? (series ? options.btSeriesScopes.first : _movies.first),
      query: query,
      online: _online,
      genres: filters['类型'] ?? const {},
      regions: filters['地区'] ?? const {},
      periods: filters['年份'] ?? const {},
      ratings: filters['IMDb 评分'] ?? const {},
      doubanRatings: filters['豆瓣评分'] ?? const {},
      tier: tier,
      tiers: tiers,
      sort: sort,
      verified: quality.verifiedFilms(),
      grades: quality.grades,
    );
  }

  void _update() {
    if (scroll.hasClients) scroll.jumpTo(0);
    setState(() {
      page = 1;
      _refresh();
    });
  }

  void clearFilters() {
    cancelOnline();
    beforeDiscovery = null;
    filters.clear();
    if (filterScroll.hasClients) filterScroll.jumpTo(0);
    _update();
  }

  void _selectKind(bool value) {
    if (series == value) return;
    cancelOnline();
    if (filterScroll.hasClients) filterScroll.jumpTo(0);
    series = value;
    filters.remove('范围');
    final allowed = choices;
    filters
      ..updateAll((key, selected) => selected.where((value) => allowed[key]?.contains(value) == true).toSet())
      ..removeWhere((key, selected) => selected.isEmpty);
    _update();
  }

  Future<void> _pick(String label, List<String> values) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final grades = !btOnly && label == '画质';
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
                        Expanded(child: Text(grades && !includesBt ? '按实测画质筛选' : label, style: headline(23))),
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
                          if (label == 'IMDb 评分' ||
                              label == '豆瓣评分' ||
                              label == '排序' && !widget.library.catalog.ratings.available)
                            ImdbUpdate(widget.library.catalog.ratings),
                          if (grades && includesBt) const Text('普通片源按实测画质筛选，BT 版本按标称画质筛选。'),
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
                              child: const Text('固定首选画质'),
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
    if (label == '范围') cancelOnline();
    final wasBtOnly = btOnly;
    if (result.isEmpty) {
      filters.remove(label);
    } else {
      filters[label] = result;
    }
    if (btOnly != wasBtOnly) {
      filters.remove('画质');
      final years = filters['年份'];
      if (!btOnly && years != null && years.contains('2021 年起')) {
        final remaining = years.difference({'2021 年起'});
        if (remaining.isEmpty) {
          filters.remove('年份');
        } else {
          filters['年份'] = remaining;
        }
      }
    }
    _update();
  }

  String _filterLabel(String key, String first) {
    if (!btOnly && key == '画质' && pinned > 0) {
      return '${includesBt ? '固定' : '实测'} ${qualityName(pinned)}';
    }
    final selected = filters[key];
    if (selected == null) return key == '范围' ? first : key;
    final summary = options.selectionLabel(selected, first);
    return switch (key) {
      'IMDb 评分' => 'IMDb $summary',
      '豆瓣评分' => '豆瓣 $summary',
      _ => summary,
    };
  }

  Widget _libraryBar() => Padding(
    padding: const EdgeInsets.fromLTRB(12, 4, 6, 0),
    child: Row(
      children: [
        Expanded(
          child: FittedBox(
            alignment: Alignment.centerLeft,
            fit: BoxFit.scaleDown,
            child: LibraryKindSelector(series: series, onChanged: _selectKind),
          ),
        ),
        TextButton(onPressed: filters.isEmpty ? null : clearFilters, child: const Text('清空筛选')),
        IconButton(
          tooltip: '选择片源',
          onPressed: () => chooseMobileSources(context, widget.library),
          icon: const Icon(Icons.dns_outlined, size: 20),
        ),
      ],
    ),
  );

  Widget _filters() => SizedBox(
    height: 48,
    child: ListView(
      key: const PageStorageKey('filters'),
      controller: filterScroll,
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      children: [
        for (final entry in choices.entries)
          TextButton(
            key: ValueKey('filter-${entry.key}'),
            onPressed: () => _pick(entry.key, entry.value),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 9),
              foregroundColor: filters.containsKey(entry.key) || !btOnly && entry.key == '画质' && pinned > 0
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
        child: Text('$count 部${series ? '电视剧' : '影片'}', style: TextStyle(color: context.muted, fontSize: 13)),
      ),
      if (pages > 1) _pagination(),
    ],
  );

  Widget _searchStatus() => Padding(
    padding: const EdgeInsets.fromLTRB(18, 0, 12, 8),
    child: Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      children: [
        if (_searchBusy)
          const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
        Text(
          _searchBusy ? '正在搜索片源…' : '已查 $_responded 站 · 在线 ${_online.length} 部',
          style: TextStyle(color: context.muted, fontSize: 13),
        ),
        if (_searchProblem != null)
          TextButton(
            onPressed: () => submitOnline(retry: true),
            child: Text(_online.isEmpty ? '联网失败 · 重试' : '部分片源未完成 · 重试'),
          ),
        if (_searchProblem != null)
          Text(_searchProblem!, style: TextStyle(color: context.muted, fontSize: 12)),
      ],
    ),
  );

  Widget _searchHint() {
    final localScope = _localScope;
    final available = _searchRules.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 0, 12, 8),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        children: [
          Text(
            localScope != null
                ? '当前仅搜索$localScope'
                : available
                ? '当前显示本地结果 · 提交后搜索片源'
                : '未启用可搜索片源，仅显示本地结果',
            style: TextStyle(color: context.muted, fontSize: 13),
          ),
          if (localScope != null)
            TextButton(
              onPressed: () {
                series = false;
                clearFilters();
              },
              child: const Text('切至全部电影'),
            )
          else if (!available)
            TextButton(
              onPressed: () => chooseMobileSources(context, widget.library),
              child: const Text('选择片源'),
            ),
        ],
      ),
    );
  }

  Widget _message() {
    if (includesBt && widget.library.bt == null && !failed) {
      return const Center(child: CircularProgressIndicator());
    }
    return Column(
      children: [
        Text('没有找到符合条件的${series ? '电视剧' : '电影'}', style: TextStyle(color: context.muted)),
        if (!btOnly && !series && pinned > 0)
          TextButton(
            onPressed: () => showMobileQuality(context, widget.library),
            child: const Text('调整首选画质'),
          ),
        if (query.isNotEmpty && filters.containsKey('范围'))
          TextButton(
            onPressed: () {
              clearFilters();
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
  Widget build(BuildContext context) => CustomScrollView(
    key: const PageStorageKey('mobile-library'),
    controller: scroll,
    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
    slivers: [
      SliverToBoxAdapter(child: _libraryBar()),
      SliverToBoxAdapter(child: _filters()),
      if (_submitted != null) SliverToBoxAdapter(child: _searchStatus()),
      if (_submitted == null && query.isNotEmpty) SliverToBoxAdapter(child: _searchHint()),
      if (failed && includesBt)
        SliverToBoxAdapter(
          child: Center(
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text('BT 目录加载失败'),
                TextButton(onPressed: _loadBt, child: const Text('重试')),
              ],
            ),
          ),
        ),
      if (count > 0) ...[
        SliverToBoxAdapter(
          child: Padding(padding: const EdgeInsets.fromLTRB(18, 0, 6, 8), child: _counter()),
        ),
        MobileFilmGrid(
          library: widget.library,
          films: films,
          start: start,
          itemCount: btOnly ? count : math.min(count - start, options.sheetSize),
          onFilm: widget.onFilm,
          onlineIds: {for (final film in _online) film.identity},
        ),
        if (pages > 1)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Center(child: _pagination()),
            ),
          ),
      ] else if (!failed || !includesBt)
        SliverToBoxAdapter(
          child: Padding(padding: const EdgeInsets.all(32), child: _message()),
        ),
    ],
  );
}

enum FilmGridLayout { standard, posterWall }

class MobileFilmGrid extends StatelessWidget {
  const MobileFilmGrid({
    required this.library,
    required this.films,
    required this.onFilm,
    this.start = 0,
    this.itemCount,
    this.layout = FilmGridLayout.standard,
    this.onlineIds = const {},
    super.key,
  });
  final MobileLibrary library;
  final List<Film> films;
  final int start;
  final int? itemCount;
  final OpenMovie onFilm;
  final FilmGridLayout layout;
  final Set<String> onlineIds;

  @override
  Widget build(BuildContext context) => SliverPadding(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 18),
    sliver: _PosterGrid(
      gridDelegate: _PosterLayout(layout),
      itemCount: itemCount ?? films.length,
      itemBuilder: (context, index) {
        final movies = films;
        final film = movies[start + index];
        final title = movies is LibraryMovies ? movies.titleAt(start + index) : null;
        return MobilePoster(
          library,
          film,
          () => onFilm(film, torrent: title),
          compact: layout == FilmGridLayout.posterWall,
          hasOnlineResult: onlineIds.contains(film.identity),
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
