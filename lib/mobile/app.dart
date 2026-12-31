import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../catalog/catalog.dart';
import '../portable/settings.dart' show showPortableSettings;
import '../profile.dart' show Viewed;
import '../sync/settings.dart' show showSyncSettings, startProfileSync, profileSyncChanges, stopProfileSync;
import '../ui/artwork.dart' show Wordmark;
import '../ui/episodes.dart';
import '../ui/network_settings.dart' show networkSummary;
import '../ui/recent_search.dart';
import '../ui/settings_ui.dart';
import '../ui/startup_update.dart';
import '../ui/theme.dart';
import '../update.dart' show PackageUpdate;
import 'auto_switch.dart';
import 'browser.dart';
import 'discovery.dart';
import 'downloads.dart';
import 'frames.dart';
import 'imports.dart' show showMobileImports;
import 'library.dart';
import 'network_settings.dart' show showMobileNetworkSettings;
import 'player.dart';
import 'quality.dart' show mobileQuality;
import 'sources.dart';
import 'translation.dart';
import 'update.dart';
import 'widgets.dart';

class MobileApp extends StatelessWidget {
  const MobileApp({required this.library, this.startupUpdate, super.key});
  final MobileLibrary library;
  final StartupUpdate? startupUpdate;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: library,
    child: _MobileHome(library, startupUpdate),
    builder: (context, child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Togata',
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: magazineTheme(library.profile.light),
      home: child,
    ),
  );
}

class _CoverCache extends StatefulWidget {
  const _CoverCache(this.library, {required this.active});
  final MobileLibrary library;
  final bool active;

  @override
  State<_CoverCache> createState() => _CoverCacheState();
}

class _CoverCacheState extends State<_CoverCache> {
  late Future<int> _size = widget.library.coverCacheBytes();
  bool _clearing = false;

  @override
  void didUpdateWidget(_CoverCache oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) _size = widget.library.coverCacheBytes();
  }

  Future<void> _clear() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清理封面缓存？'),
        content: const Text('片库、下载和留影原图都会保留。下次浏览时可能需要重新加载封面。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('清理')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _clearing = true);
    try {
      await widget.library.clearCoverCache();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('封面缓存已清理')));
    } on Exception catch (error) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('清理失败：${errorText(error)}')));
    } finally {
      if (mounted) {
        setState(() {
          _clearing = false;
          _size = widget.library.coverCacheBytes();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<int>(
    future: _size,
    builder: (context, snapshot) {
      final bytes = snapshot.data;
      return SettingsRow(
        '封面缓存',
        icon: Icons.image_outlined,
        detail: snapshot.hasError
            ? '无法读取缓存大小'
            : bytes == null
            ? '正在计算…'
            : '已占用 ${bytes < 1024 ? '$bytes B' : readableBytes(bytes)}',
        trailing: _clearing
            ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
            : snapshot.hasError
            ? TextButton(
                onPressed: () => setState(() {
                  _size = widget.library.coverCacheBytes();
                }),
                child: const Text('重试'),
              )
            : OutlinedButton(onPressed: bytes != null && bytes > 0 ? _clear : null, child: const Text('清理')),
      );
    },
  );
}

class _HistorySwipe extends StatefulWidget {
  const _HistorySwipe({required this.child, required this.onRemove, required super.key});

  final Widget child;
  final VoidCallback onRemove;

  @override
  State<_HistorySwipe> createState() => _HistorySwipeState();
}

class _HistorySwipeState extends State<_HistorySwipe> with SingleTickerProviderStateMixin {
  static const _width = 88.0;
  late final _slide = AnimationController(vsync: this, duration: const Duration(milliseconds: 160));

  @override
  void dispose() {
    _slide.dispose();
    super.dispose();
  }

  void _settle() {
    _slide.animateTo(_slide.value >= .5 ? 1 : 0, curve: Curves.easeOutCubic);
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _slide,
    child: widget.child,
    builder: (context, child) {
      final offset = _width * _slide.value;
      final colors = Theme.of(context).colorScheme;
      return TapRegion(
        enabled: offset > 0,
        onTapOutside: (_) => _slide.reverse(),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragUpdate: (drag) => _slide.value -= drag.delta.dx / _width,
          onHorizontalDragEnd: (_) => _settle(),
          onHorizontalDragCancel: _settle,
          onTap: offset > 0 ? _slide.reverse : null,
          child: ClipRect(
            child: Stack(
              children: [
                Transform.translate(
                  offset: Offset(-offset, 0),
                  child: IgnorePointer(ignoring: offset > 0, child: child),
                ),
                if (offset > 0)
                  Positioned(
                    right: offset - _width,
                    top: 6,
                    bottom: 6,
                    width: _width,
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: colors.errorContainer,
                        foregroundColor: colors.onErrorContainer,
                        padding: EdgeInsets.zero,
                      ),
                      onPressed: _slide.value == 1 ? widget.onRemove : null,
                      child: const Text('移除'),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _MobileHome extends StatefulWidget {
  const _MobileHome(this.library, this.startupUpdate);
  final MobileLibrary library;
  final StartupUpdate? startupUpdate;
  @override
  State<_MobileHome> createState() => _MobileHomeState();
}

class _MobileHomeState extends State<_MobileHome> with WidgetsBindingObserver {
  MobileLibrary get library => widget.library;
  final pages = PageController();
  final discovery = ScrollController();
  final refresh = GlobalKey<RefreshIndicatorState>();
  final saved = ScrollController();
  final watched = ScrollController();
  final settingsScroll = ScrollController();
  final browser = GlobalKey<MobileBrowserState>();
  final recentSearch = GlobalKey<RecentSearchAnchorState>();
  final search = TextEditingController();
  final searchFocus = FocusNode();
  Timer? debounce;
  String lastInput = '';
  int tab = 0;
  int? searchOrigin;
  bool searchSeries = false;
  bool savingWarmup = false, savingPip = false, savingAutoSwitch = false;
  static const destinations = [
    ('发现', Icons.explore_outlined, Icons.explore),
    ('片库', Icons.video_library_outlined, Icons.video_library),
    ('想看', Icons.bookmark_border_rounded, Icons.bookmark_rounded),
    ('看过', Icons.history_rounded, Icons.history_rounded),
    ('我的', Icons.person_outline_rounded, Icons.person_rounded),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    search.addListener(_edited);
    searchFocus.addListener(_focusChanged);
    library.startArrivals();
    profileSyncChanges(library.profile).addListener(_syncChanged);
    if (widget.startupUpdate case final startup?) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(
          startup.run(
            context,
            library.profile,
            create: () => createMobileUpdate(library, request: startup.request),
            onUpdate: _showUpdate,
            canShow: () => !searchFocus.hasFocus,
          ),
        );
      });
    }
    unawaited(
      startProfileSync(
        library.profile,
        alive: () => mounted,
        report: (message) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message))),
      ),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final downloads = library.downloads;
    if ((state == AppLifecycleState.paused || state == AppLifecycleState.detached) && downloads.torrent) {
      unawaited(downloads.cancel());
    }
  }

  void _syncChanged() {
    if (mounted) library.refreshAfterSync();
  }

  @override
  void dispose() {
    widget.startupUpdate?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    profileSyncChanges(library.profile).removeListener(_syncChanged);
    stopProfileSync(library.profile);
    debounce?.cancel();
    search.dispose();
    searchFocus.dispose();
    discovery.dispose();
    saved.dispose();
    watched.dispose();
    settingsScroll.dispose();
    pages.dispose();
    super.dispose();
  }

  void _edited() {
    if (!search.value.composing.isCollapsed) {
      debounce?.cancel();
      return;
    }
    if (lastInput == search.text) return;
    lastInput = search.text;
    debounce?.cancel();
    if (lastInput.trim().isEmpty) {
      browser.currentState?.search();
    } else {
      debounce = Timer(const Duration(milliseconds: 220), _search);
    }
  }

  void _focusChanged() => setState(() {});

  void _saveQueries() => unawaited(_action(library.profile.save));

  Future<void> _search({bool submit = false}) async {
    debounce?.cancel();
    final text = search.text.trim();
    if (text.isEmpty) {
      recentSearch.currentState?.show();
      return;
    }
    if (!search.value.composing.isCollapsed) return;
    if (submit) {
      recentSearch.currentState?.dismiss();
      searchFocus.unfocus();
      if (!isSearchTerm(text)) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('请输入片名、导演、年份或 IMDb 编号。')));
        return;
      }
      if (library.profile.remember) {
        library.profile.query(text);
        _saveQueries();
      }
    }
    if (tab == 1) {
      browser.currentState?.search();
      if (submit) browser.currentState?.submitOnline();
      return;
    }
    final origin = tab;
    bool current() =>
        mounted &&
        tab == origin &&
        search.text.trim() == text &&
        search.value.composing.isCollapsed &&
        (submit || searchFocus.hasFocus);
    final quality = mobileQuality(library);
    bool matches() => library
        .browse(query: text, tier: library.profile.filterTier, verified: quality.verifiedFilms())
        .isNotEmpty;
    try {
      await library.catalog.prepareDirectory(library.enabled);
    } on Exception {
      if (current()) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('本机片源目录加载失败。')));
      if (!submit) return;
    }
    if (!current()) return;
    var found = matches();
    if (!found && library.bt == null) {
      try {
        await library.torrents();
      } on Exception {
        if (current()) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('BT 目录加载失败')));
        if (!submit) return;
      }
      if (!current()) return;
      found = matches();
    }
    final series = !found && library.browse(scope: '电视剧', query: text).isNotEmpty;
    if (!found && !series && !submit) return;
    searchSeries = series;
    browser.currentState?.search(fromOutsideSeries: series);
    searchOrigin = tab;
    await _select(1, fromSearch: true);
    if (submit && !series) {
      await WidgetsBinding.instance.endOfFrame;
      if (mounted && tab == 1 && search.text.trim() == text) browser.currentState?.submitOnline();
    }
  }

  Future<void> _select(int next, {bool fromSearch = false}) async {
    if (!fromSearch) FocusManager.instance.primaryFocus?.unfocus();
    if (pages.page == next) {
      if (tab == 1) {
        browser.currentState?.toTop();
      } else if (tab == 0 && discovery.offset == 0) {
        refresh.currentState?.show();
      } else {
        scrollToStart(switch (tab) {
          0 => discovery,
          2 => saved,
          3 => watched,
          _ => settingsScroll,
        });
      }
      return;
    }
    if ((pages.page! - next).abs() <= 1 &&
        !MediaQuery.disableAnimationsOf(context) &&
        !MediaQuery.reduceMotionOf(context)) {
      await pages.animateToPage(
        next,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic,
      );
    } else {
      pages.jumpToPage(next);
    }
  }

  void _pageChanged(int next) {
    if (next != 1 || searchOrigin == null) {
      FocusManager.instance.primaryFocus?.unfocus();
      searchOrigin = null;
    }
    if (tab == 1) browser.currentState?.leaveLibrary();
    setState(() => tab = next);
  }

  Future<void> _showArrivals() async {
    await _select(1);
    if (!mounted) return;
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) browser.currentState?.showArrivals();
  }

  Future<void> _detail(Film film, {BtTitle? torrent}) async {
    FocusManager.instance.primaryFocus?.unfocus();
    var selected = film;
    bool? preferBt;
    if (film.isSeries) {
      final catalog = library.catalog;
      final origin = tab;
      if (!catalog.sitesIndexed) {
        try {
          await catalog.prepareDirectory(library.enabled);
        } on Exception {
          if (mounted)
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('本机片源目录加载失败。')));
          return;
        }
        if (!mounted || tab != origin) return;
      }
      final online = catalog.episodesOf(film, enabled: library.enabled);
      final initialBt = library.profile.savedFromBt(film) || online.isEmpty;
      preferBt = initialBt;
      final episode = await chooseEpisode(
        context,
        film,
        online,
        library.profile,
        ratings: catalog.ratings,
        refresh: () => catalog.refreshEpisodes(film, enabled: library.enabled),
        btEpisodes: catalog.btEpisodesOf(film),
        preferBt: initialBt,
        onSourceChanged: (bt) => preferBt = bt,
        onToggle: (bt) => unawaited(_action(() => library.toggle(film, btSeries: bt))),
      );
      if (!mounted || episode == null) return;
      selected = episode;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MobileDetail(
          library,
          selected,
          torrent: torrent ?? library.bt?.directoryMatch(selected),
          preferBtEpisode: preferBt,
        ),
      ),
    );
  }

  Future<void> _action(Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('保存失败：$e')));
    }
  }

  Widget _masthead() => Padding(
    padding: const EdgeInsets.fromLTRB(20, 2, 8, 2),
    child: Row(
      children: [
        if (!searchFocus.hasFocus) ...[
          Semantics(
            label: 'Togata',
            child: CustomPaint(painter: Wordmark(context.ink), size: const Size(84, 28)),
          ),
          const SizedBox(width: 16),
        ],
        Expanded(
          key: const ValueKey('mobile-search'),
          child: RecentSearchAnchor(
            key: recentSearch,
            controller: search,
            focusNode: searchFocus,
            profile: library.profile,
            onChanged: _saveQueries,
            onSelected: (_) => _search(submit: true),
            child: Stack(
              children: [
                Positioned.fill(
                  top: 6,
                  bottom: 6,
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: context.ink.withValues(alpha: .065),
                      shape: const StadiumBorder(),
                    ),
                  ),
                ),
                TextField(
                  controller: search,
                  focusNode: searchFocus,
                  onTap: () => recentSearch.currentState?.show(),
                  textInputAction: TextInputAction.search,
                  textAlignVertical: TextAlignVertical.center,
                  style: const TextStyle(fontSize: 14),
                  onSubmitted: (_) => _search(submit: true),
                  decoration: InputDecoration(
                    hintText: '搜索片库',
                    filled: false,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(vertical: 8),
                    prefixIconColor: WidgetStateColor.resolveWith(
                      (states) => states.contains(WidgetState.focused) ? context.accent : context.muted,
                    ),
                    prefixIcon: IconButton(
                      tooltip: '搜索片库',
                      onPressed: () => _search(submit: true),
                      icon: const Icon(Icons.search_rounded, size: 19),
                    ),
                    suffixIconConstraints: const BoxConstraints(),
                    suffixIcon: ValueListenableBuilder(
                      valueListenable: search,
                      builder: (context, value, _) => value.text.isEmpty
                          ? const SizedBox.shrink()
                          : IconButton(
                              tooltip: '清除搜索',
                              constraints: const BoxConstraints.tightFor(width: 48, height: 48),
                              onPressed: () {
                                search.clear();
                                searchFocus.requestFocus();
                              },
                              icon: const Icon(Icons.close_rounded, size: 18),
                            ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(width: 4),
        if (searchFocus.hasFocus)
          TextButton(
            onPressed: () {
              debounce?.cancel();
              searchFocus.unfocus();
            },
            child: const Text('取消'),
          )
        else
          IconButton(
            tooltip: '个人设置',
            onPressed: () => _select(4),
            constraints: const BoxConstraints.tightFor(width: 48, height: 48),
            icon: CircleAvatar(
              radius: 16,
              backgroundColor: paper,
              foregroundImage: const AssetImage('assets/Eri.png'),
            ),
          ),
      ],
    ),
  );

  Widget _navigation(bool rail) => Material(
    color: context.ground,
    child: Flex(
      direction: rail ? Axis.vertical : Axis.horizontal,
      children: [
        for (final (i, item) in destinations.indexed)
          Expanded(
            child: Semantics(
              selected: tab == i,
              onTapHint: tab != i
                  ? null
                  : i == 0
                  ? '回到顶部，在顶部时换一批推荐'
                  : '回到顶部',
              button: true,
              child: InkWell(
                onTap: () => _select(i),
                child: Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        AnimatedContainer(
                          duration: MediaQuery.disableAnimationsOf(context)
                              ? Duration.zero
                              : const Duration(milliseconds: 180),
                          curve: Curves.easeOut,
                          width: 46,
                          height: 29,
                          decoration: BoxDecoration(
                            color: i == tab ? context.accent.withValues(alpha: .13) : Colors.transparent,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Icon(
                            i == tab ? item.$3 : item.$2,
                            size: 22,
                            color: i == tab ? context.accent : context.muted,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          item.$1,
                          style: TextStyle(
                            color: i == tab ? context.accent : context.muted,
                            fontSize: 12,
                            fontWeight: i == tab ? FontWeight.w600 : FontWeight.normal,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );

  Widget _body(int index) => switch (index) {
    0 => MobileDiscovery(
      library: library,
      onFilm: _detail,
      onLibrary: () => _select(1),
      onImport: () => _action(() => showMobileImports(context, library)),
      onArrivals: _showArrivals,
      controller: discovery,
      refreshKey: refresh,
    ),
    1 => MobileBrowser(
      key: browser,
      library: library,
      onFilm: _detail,
      searchController: search,
      initialSeries: searchSeries,
    ),
    2 => _saved(),
    3 => _watched(),
    _ => _settings(),
  };

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final rail = size.width >= 720 || size.width >= 560 && size.width > size.height;
    final typing = MediaQuery.viewInsetsOf(context).bottom > 0;
    return PopScope(
      canPop: tab == 0 && !searchFocus.hasFocus,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (searchFocus.hasFocus) {
          searchFocus.unfocus();
          return;
        }
        if (tab == 0) return;
        if (tab == 1 && search.text.isNotEmpty) {
          search.clear();
          return;
        }
        _select(searchOrigin ?? 0);
      },
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: (context.night ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark).copyWith(
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: context.ground,
          systemNavigationBarIconBrightness: context.night ? Brightness.light : Brightness.dark,
        ),
        child: Scaffold(
          bottomNavigationBar: rail || typing
              ? null
              : SafeArea(
                  top: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Divider(height: 1),
                      SizedBox(height: 62, child: _navigation(false)),
                    ],
                  ),
                ),
          body: SafeArea(
            child: Row(
              children: [
                if (rail && !typing) ...[
                  SizedBox(width: 72, child: _navigation(true)),
                  const VerticalDivider(width: 1),
                ],
                Expanded(
                  key: const ValueKey('mobile-content'),
                  child: Column(
                    children: [
                      _masthead(),
                      Expanded(
                        child: PageView.custom(
                          controller: pages,
                          onPageChanged: _pageChanged,
                          childrenDelegate: SliverChildBuilderDelegate(
                            (context, i) => KeepAlive(
                              keepAlive: true,
                              child: RepaintBoundary(
                                child: TickerMode(
                                  enabled: i == tab,
                                  child: ExcludeFocus(excluding: i != tab, child: _body(i)),
                                ),
                              ),
                            ),
                            childCount: destinations.length,
                            addAutomaticKeepAlives: false,
                            addRepaintBoundaries: false,
                            addSemanticIndexes: false,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _saved() => ListenableBuilder(
    listenable: library,
    builder: (context, _) {
      final items = library.profile.watchlist;
      return CustomScrollView(
        controller: saved,
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
              child: Row(
                children: [
                  Expanded(child: Text('想看', style: headline(26))),
                  Text('${items.length} 部影片', style: TextStyle(color: context.muted)),
                ],
              ),
            ),
          ),
          if (items.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.bookmark_border_rounded, color: context.muted, size: 34),
                    const SizedBox(height: 14),
                    const Text('把想看的影片收在这里'),
                    const SizedBox(height: 14),
                    FilledButton(onPressed: () => _select(1), child: const Text('浏览片库')),
                  ],
                ),
              ),
            )
          else
            MobileFilmGrid(library: library, films: items, onFilm: _detail),
        ],
      );
    },
  );

  Future<void> _clearHistory() async {
    final clear = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空观看历史？'),
        content: const Text('同时清除内置播放器保存的续播位置。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('清空')),
        ],
      ),
    );
    if (clear == true && mounted) {
      ScaffoldMessenger.of(context).removeCurrentSnackBar();
      await _action(library.clearProgress);
    }
  }

  Future<void> _removeHistory(Viewed view) async {
    await library.removeHistory(view.film);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          persist: false,
          content: const Text('已移出历史'),
          action: SnackBarAction(
            label: '撤销',
            onPressed: () => _action(() async {
              final restored = await library.restoreHistory(view);
              if (mounted && !restored) {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('观看历史已更新，未覆盖现有记录。')));
              }
            }),
          ),
        ),
      );
  }

  Widget _watched() => ListenableBuilder(
    listenable: library,
    builder: (context, _) {
      final items = library.profile.history;
      return CustomScrollView(
        controller: watched,
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
              child: Row(
                children: [
                  Expanded(child: Text('看过', style: headline(26))),
                  if (items.isNotEmpty)
                    TextButton(onPressed: _clearHistory, child: const Text('清空'))
                  else
                    Text('0 部电影', style: TextStyle(color: context.muted)),
                ],
              ),
            ),
          ),
          if (items.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.history_rounded, color: context.muted, size: 34),
                    const SizedBox(height: 14),
                    const Text('暂无观看记录'),
                    const SizedBox(height: 14),
                    FilledButton(onPressed: () => _select(1), child: const Text('浏览片库')),
                  ],
                ),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 28),
              sliver: SliverList.builder(
                itemCount: items.length,
                itemBuilder: (context, index) {
                  final view = items[index];
                  return _HistorySwipe(
                    key: ObjectKey(view),
                    onRemove: () => _action(() => _removeHistory(view)),
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(vertical: 5),
                      leading: SizedBox(
                        width: 50,
                        height: 72,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(5),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              MobileCover(library, view.film),
                              if (view.fraction > 0)
                                Align(
                                  alignment: Alignment.bottomCenter,
                                  child: LinearProgressIndicator(
                                    value: view.fraction,
                                    minHeight: 3,
                                    color: flame,
                                    backgroundColor: Colors.white24,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                      title: Text(view.film.title),
                      subtitle: Text(
                        view.finished ? '已看完' : '上次看到 ${mobileTime((view.position * 1000).round())}',
                      ),
                      onTap: () => _detail(view.film),
                    ),
                  );
                },
              ),
            ),
        ],
      );
    },
  );

  Future<void> _showUpdate([PackageUpdate? checked]) {
    if (checked == null) widget.startupUpdate?.cancel();
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      useSafeArea: true,
      backgroundColor: context.panel,
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .8),
      builder: (_) => MobileUpdateDialog(library, request: widget.startupUpdate?.request, checked: checked),
    );
  }

  Future<void> _openedHistory() => Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (page) => ListenableBuilder(
        listenable: library,
        builder: (context, _) => Scaffold(
          appBar: AppBar(
            title: Text('外部播放记录', style: headline(22)),
            backgroundColor: context.ground,
            actions: [
              if (library.opened.isNotEmpty)
                TextButton(
                  onPressed: () async {
                    final clear = await showDialog<bool>(
                      context: page,
                      builder: (dialog) => AlertDialog(
                        title: const Text('清空外部播放记录？'),
                        content: const Text('「看过」里的观看历史会保留。'),
                        actions: [
                          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
                          TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('清空')),
                        ],
                      ),
                    );
                    if (clear == true && mounted) await _action(library.clearOpened);
                  },
                  child: const Text('清空'),
                ),
            ],
          ),
          body: SafeArea(
            child: library.opened.isEmpty
                ? const Center(child: Text('暂无外部播放记录'))
                : ListView.builder(
                    padding: const EdgeInsets.all(16),
                    itemCount: library.opened.length,
                    itemBuilder: (context, i) {
                      final film = library.opened[i];
                      return SettingsRow(
                        film.title,
                        value: film.year > 0 ? '${film.year}' : '',
                        onTap: () => _detail(film),
                      );
                    },
                  ),
          ),
        ),
      ),
    ),
  );

  Widget _shortcuts() {
    final downloads = library.downloads;
    Widget card(String label, String value, IconData icon, VoidCallback open, {bool active = false}) =>
        Material(
          color: context.panel,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: open,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(label, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                      ),
                      Icon(icon, color: active ? context.accent : context.muted, size: 20),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(value, style: TextStyle(fontSize: 13, color: active ? context.accent : context.muted)),
                ],
              ),
            ),
          ),
        );

    return LayoutBuilder(
      builder: (context, constraints) {
        final frames = card(
          '我的留影',
          '${library.profile.frames.where((f) => f.valid).length} 张',
          Icons.photo_library_outlined,
          () => Navigator.push<void>(context, MaterialPageRoute<void>(builder: (_) => MobileFrames(library))),
        );
        final tasks = ListenableBuilder(
          listenable: downloads,
          builder: (_, _) => card(
            '影片下载',
            downloads.active
                ? downloads.progress == null
                      ? '正在下载'
                      : '下载中 · ${(downloads.progress! * 100).floor()}%'
                : downloads.status.isEmpty
                ? '暂无任务'
                : '查看结果',
            Icons.download_outlined,
            () => showMobileDownloadStatus(context, library),
            active: downloads.active,
          ),
        );
        if (constraints.maxWidth < 19 * MediaQuery.textScalerOf(context).scale(14)) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [frames, const SizedBox(height: 10), tasks],
          );
        }
        return Row(
          children: [
            Expanded(child: frames),
            const SizedBox(width: 10),
            Expanded(child: tasks),
          ],
        );
      },
    );
  }

  Widget _settings() => ListenableBuilder(
    listenable: Listenable.merge([library, mobileQuality(library)]),
    builder: (context, _) {
      final profile = library.profile;
      final quality = mobileQuality(library);
      return ListView(
        controller: settingsScroll,
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
        children: [
          Text('我的', style: headline(24)),
          const SizedBox(height: 14),
          _shortcuts(),
          const Section('播放与片源'),
          SettingsGroup(
            children: [
              SettingsRow(
                '打开与导入',
                value: '链接、种子、本机视频',
                icon: Icons.folder_open_rounded,
                onTap: () => _action(() => showMobileImports(context, library)),
              ),
              SettingsRow(
                '在线片源',
                value: '已启用 ${library.enabled.length} 个',
                icon: Icons.public,
                onTap: () => chooseMobileSources(context, library),
              ),
              SettingsRow(
                '网络加速',
                value: profile.basicProtection
                    ? profile.networkPolicy.mode.label
                    : networkSummary(library.net, profile.effectiveBtNetwork),
                icon: Icons.route_outlined,
                onTap: () async {
                  await showMobileNetworkSettings(context, library);
                  if (mounted) setState(() {});
                },
              ),
              SettingsRow(
                '字幕翻译 API',
                icon: Icons.translate,
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(builder: (_) => MobileTranslationSettings(library)),
                ),
              ),
              SettingsSwitch(
                '自动小窗播放',
                detail: '播放中返回或切到其他应用时，用系统画中画继续播放。暂停后返回可退出放映。',
                value: profile.autoPip,
                onChanged: savingPip
                    ? null
                    : (value) async {
                        setState(() => savingPip = true);
                          await _action(() => library.setAutoPip(value));
                        if (mounted) setState(() => savingPip = false);
                      },
              ),
              SettingsSwitch(
                '候选预读',
                detail: profile.basicProtection
                    ? '${profile.networkPolicy.mode.label}已暂停预读。如需开启，请在「网络加速」中切换到自定义。'
                    : '停留时预读普通线路的片头或清单，每 30 秒至多一次，会消耗流量。',
                value: quality.warmup,
                onChanged: profile.basicProtection || savingWarmup
                    ? null
                    : (value) async {
                        setState(() => savingWarmup = true);
                        await _action(() => quality.setWarmup(value));
                        if (mounted) setState(() => savingWarmup = false);
                      },
              ),
              MobileAutoSwitchSetting(
                value: profile.autoSwitchMobile,
                strict: profile.strictProtection,
                onChanged: savingAutoSwitch
                    ? null
                    : (enabled) async {
                        setState(() => savingAutoSwitch = true);
                        await _action(() => profile.setAutoSwitchMobile(enabled));
                        if (mounted) setState(() => savingAutoSwitch = false);
                      },
              ),
            ],
          ),
          const Section('记录'),
          SettingsGroup(
            children: [
              SettingsRow(
                '观看历史',
                value: '${profile.history.length} 部',
                icon: Icons.history_rounded,
                onTap: () => _select(3),
              ),
              if (library.opened.isNotEmpty)
                SettingsRow(
                  '外部播放记录',
                  value: '${library.opened.length} 条',
                  icon: Icons.open_in_new_rounded,
                  onTap: _openedHistory,
                ),
            ],
          ),
          const Section('存储'),
          SettingsGroup(children: [_CoverCache(library, active: tab == 4)]),
          const Section('外观与显示'),
          SettingsGroup(
            children: [
              SettingsSwitch(
                '浅色外观',
                value: profile.light,
                onChanged: (v) => _action(() => library.setLight(v)),
              ),
              SettingsSwitch(
                '在线海报',
                value: library.coversEnabled,
                onChanged: (v) => _action(() => library.setCovers(v)),
              ),
            ],
          ),
          const Section('数据与版本'),
          SettingsGroup(
            children: [
              SettingsRow(
                '跨设备同步',
                icon: Icons.sync_rounded,
                onTap: () => _action(() => showSyncSettings(context, profile, mobile: library.channel)),
              ),
              SettingsRow(
                '迁移翻译 API',
                value: '加密导入与导出',
                icon: Icons.key_rounded,
                onTap: () => _action(() => showPortableSettings(context, library.paths)),
              ),
              SettingsRow(
                '检查更新',
                value: defaultTargetPlatform == TargetPlatform.iOS ? 'Togata · iOS' : 'Togata · Android',
                icon: Icons.system_update_rounded,
                onTap: _showUpdate,
              ),
            ],
          ),
        ],
      );
    },
  );
}
