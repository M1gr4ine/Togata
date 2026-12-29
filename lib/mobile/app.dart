import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../catalog/catalog.dart';
import '../portable/settings.dart' show showPortableSettings;
import '../sync/settings.dart' show showSyncSettings, startProfileSync, profileSyncChanges, stopProfileSync;
import '../ui/artwork.dart' show Wordmark;
import '../ui/episodes.dart';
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
import 'quality.dart' show mobileQuality, showMobileQuality;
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
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => MobileUpdateDialog(library, request: widget.startupUpdate?.request, checked: checked),
    );
  }

  Widget _settings() => ListenableBuilder(
    listenable: library,
    builder: (context, _) => ListView(
      controller: settingsScroll,
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 28),
      children: [
        Text('我的', style: headline(26)),
        const SizedBox(height: 18),
        ActionRow(
          '在线片源',
          detail: library.enabled.isEmpty ? '' : '已启用 ${library.enabled.length} 个片源',
          icon: Icons.public,
          onTap: () => chooseMobileSources(context, library),
        ),
        ActionRow(
          '字幕翻译 API',
          detail: '文字字幕预译、模型和服务测试',
          icon: Icons.translate,
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute<void>(builder: (_) => MobileTranslationSettings(library)),
          ),
        ),
        ActionRow(
          '检查更新',
          detail: defaultTargetPlatform == TargetPlatform.iOS ? 'Togata · iOS' : 'Togata · Android',
          icon: Icons.system_update_rounded,
          onTap: _showUpdate,
        ),
        const SizedBox(height: 16),
        Text('片库与播放', style: headline(20)),
        const SizedBox(height: 8),
        ActionRow(
          '打开与导入',
          icon: Icons.create_new_folder_outlined,
          onTap: () => _action(() => showMobileImports(context, library)),
        ),
        ListenableBuilder(
          listenable: library.downloads,
          builder: (context, _) {
            final status = library.downloads.status;
            return ActionRow(
              '影片下载',
              detail: status,
              icon: Icons.download_outlined,
              onTap: () => showMobileDownloadStatus(context, library),
            );
          },
        ),
        ActionRow(
          '画质与核验',
          detail: '首选画质、片头预读和 BT 版本核验',
          icon: Icons.high_quality_outlined,
          onTap: () => _action(() => showMobileQuality(context, library)),
        ),
        ActionRow(
          '网络加速',
          detail: '分组线路、域名规则和连接读数',
          icon: Icons.route_outlined,
          onTap: () => _action(() => showMobileNetworkSettings(context, library)),
        ),
        ActionRow(
          '我的留影',
          detail: '${library.profile.frames.length} 张',
          icon: Icons.photo_library_outlined,
          onTap: () =>
              Navigator.push<void>(context, MaterialPageRoute<void>(builder: (_) => MobileFrames(library))),
        ),
        const SizedBox(height: 16),
        Text('设备与资料', style: headline(20)),
        const SizedBox(height: 8),
        ActionRow(
          '跨设备同步',
          icon: Icons.sync_rounded,
          onTap: () => _action(() => showSyncSettings(context, library.profile, mobile: library.channel)),
        ),
        ActionRow(
          '迁移翻译 API',
          icon: Icons.key_rounded,
          onTap: () => _action(() => showPortableSettings(context, library.paths)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('浅色外观'),
          value: library.profile.light,
          onChanged: (v) => _action(() => library.setLight(v)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('在线海报'),
          value: library.coversEnabled,
          onChanged: (v) => _action(() => library.setCovers(v)),
        ),
        if (library.coversEnabled) ...[
          const SizedBox(height: 8),
          Text('海报线路', style: headline(18)),
          const SizedBox(height: 8),
          SegmentedButton<int>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: 0, label: Text('默认')),
              ButtonSegment(value: 1, label: Text('自动择优')),
              ButtonSegment(value: 2, label: Text('直连')),
            ],
            selected: {library.coverRoute},
            onSelectionChanged: (selection) => _action(() => library.setCoverRoute(selection.single)),
          ),
        ],
        const Divider(height: 32),
        ActionRow(
          '观看历史',
          detail: '${library.profile.history.length} 部',
          icon: Icons.history_rounded,
          onTap: () => _select(3),
        ),
        if (library.opened.isNotEmpty)
          Row(
            children: [
              Expanded(child: Text('外部播放记录', style: headline(20))),
              TextButton(onPressed: () => _action(library.clearOpened), child: const Text('清空')),
            ],
          ),
        for (final film in library.opened)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(film.title),
            subtitle: Text(film.year > 0 ? '${film.year}' : '已打开'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _detail(film),
          ),
      ],
    ),
  );
}
