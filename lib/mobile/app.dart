import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../catalog/catalog.dart';
import '../portable/settings.dart' show showPortableSettings;
import '../sync/settings.dart' show showSyncSettings, startProfileSync, profileSyncChanges, stopProfileSync;
import '../ui/artwork.dart' show Wordmark;
import '../ui/episodes.dart';
import '../ui/network_settings.dart' show networkSummary;
import '../ui/settings_ui.dart';
import '../ui/startup_update.dart';
import '../ui/theme.dart';
import '../update.dart' show PackageUpdate;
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
  final search = TextEditingController();
  final searchFocus = FocusNode();
  Timer? debounce;
  String lastInput = '';
  int tab = 0;
  int? searchOrigin;
  bool savingWarmup = false;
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

  Future<void> _search({bool submit = false}) async {
    debounce?.cancel();
    final text = search.text.trim();
    if (text.isEmpty) {
      searchFocus.requestFocus();
      return;
    }
    if (submit) searchFocus.unfocus();
    if (browser.currentState == null) {
      final origin = tab;
      try {
        await library.catalog.prepareDirectory(library.enabled);
      } on Exception {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('本机片源目录加载失败。')));
        }
        return;
      }
      if (!mounted || tab != origin || search.text.trim() != text || !search.value.composing.isCollapsed)
        return;
    }
    final found =
        browser.currentState?.search() ??
        library
            .browse(
              query: text,
              tier: library.profile.filterTier,
              verified: mobileQuality(library).verifiedFilms(),
            )
            .isNotEmpty;
    if (tab == 1 || !submit && !searchFocus.hasFocus) return;
    if (!found) {
      if (submit) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('当前片库没有找到匹配的影片')));
      }
      return;
    }
    searchOrigin = tab;
    await _select(1, fromSearch: true);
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
    final selected = film.isSeries
        ? await chooseEpisode(
            context,
            film,
            library.catalog.episodesOf(film, enabled: library.enabled),
            library.profile,
            ratings: library.catalog.ratings,
            refresh: () => library.catalog.refreshEpisodes(film, enabled: library.enabled),
          )
        : film;
    if (!mounted || selected == null) return;
    Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => MobileDetail(library, selected, torrent: torrent)));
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
        Semantics(
          label: 'Togata',
          child: CustomPaint(painter: Wordmark(context.ink), size: const Size(84, 28)),
        ),
        const SizedBox(width: 16),
        Expanded(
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
        const SizedBox(width: 4),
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
    1 => MobileBrowser(key: browser, library: library, onFilm: _detail, searchController: search),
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
      canPop: tab == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || tab == 0) return;
        if (searchFocus.hasFocus) {
          searchFocus.unfocus();
          return;
        }
        if (tab == 1) {
          if (search.text.isNotEmpty) {
            search.clear();
            return;
          }
          if (browser.currentState!.handleBack()) return;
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
                  Text('${items.length} 部电影', style: TextStyle(color: context.muted)),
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
                    const Text('把想看的电影收在这里'),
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
    if (clear == true && mounted) await _action(library.clearProgress);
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
                  return ListTile(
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
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _detail(view.film),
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
                value: networkSummary(library.net, profile.btNetwork),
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
                '候选预读',
                detail: '停留时预读普通线路的片头或清单，每 30 秒至多一次，会消耗流量。',
                value: quality.warmup,
                onChanged: savingWarmup
                    ? null
                    : (value) async {
                        setState(() => savingWarmup = true);
                        await _action(() => quality.setWarmup(value));
                        if (mounted) setState(() => savingWarmup = false);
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
