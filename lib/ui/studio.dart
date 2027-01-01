import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../catalog/browse_options.dart' as options;
import '../catalog/catalog.dart';
import '../catalog/protection.dart';
import '../desk.dart';
import '../desktop.dart';
import '../grade_index.dart';
import '../player/ticket.dart';
import '../profile.dart';
import '../sync/settings.dart' show profileSyncChanges, startProfileSync, stopProfileSync;
import '../transport.dart' show RustBt;
import '../update.dart';
import 'artwork.dart';
import 'download.dart';
import 'episodes.dart';
import 'imdb.dart';
import 'library_movies.dart';
import 'player.dart';
import 'recent_search.dart';
import 'settings.dart';
import 'startup_update.dart';
import 'synopsis.dart';
import 'theme.dart';
import 'versions.dart';

part 'home.dart';
part 'library.dart';
part 'actions.dart';
part 'motion.dart';

enum PageMode { home, library, saved, history, frames, search }

class Studio extends StatefulWidget {
  const Studio({
    required this.desk,
    required this.desktop,
    required this.appearance,
    this.initial = const [],
    this.direct,
    this.previousName,
    this.startupUpdate,
    this.homeSeed,
    super.key,
  });
  final FilmDesk desk;
  final Desktop desktop;
  final ValueNotifier<bool> appearance;
  final List<String> initial;
  final Film? direct;
  final String? previousName;
  final StartupUpdate? startupUpdate;
  final int? homeSeed;
  @override
  State<Studio> createState() => StudioState();
}

class StudioState extends State<Studio> with TickerProviderStateMixin {
  FilmDesk get desk => widget.desk;
  Profile get prefs => desk.profile;
  Desktop get desktop => widget.desktop;
  final playerKey = GlobalKey<PlayerViewState>();
  final search = TextEditingController();
  final searchFocus = FocusNode();
  final recentSearch = GlobalKey<RecentSearchAnchorState>();
  late final _RailMotion _railMotion;
  late final AnimationController _heroClock, _pageClock;
  int _heroDirection = 0, _pageDirection = 0;
  late final _homeSeed = widget.homeSeed ?? math.Random().nextInt(1 << 32);
  int _homeBatch = 0;
  bool _canChangeBatch = false;
  final _frontScroll = ScrollController();
  final _listScroll = ScrollController();
  ScrollController get scroll => mode == PageMode.home ? _frontScroll : _listScroll;
  Object get _positionKey => mode == PageMode.library ? normal : mode;
  final positions = <Object, double>{};
  final previous = <PageMode>[];
  _Filters _ordinaryFilters = _Filters();
  _Filters? _homeFilters;
  _Filters get normal => _homeFilters ?? _ordinaryFilters;
  final draw = WatchlistDraw();
  final scrollKey = PageStorageBucket();
  PageMode mode = PageMode.home;
  String expanded = '', term = '', notice = '', problem = '', toast = '';
  int? submittedEpoch;
  int heroIndex = 0, searchIndex = -1;
  late ({int columns, double stride}) grid;
  bool quitting = false, thinking = false;
  bool _choosingClose = false, _trayFailed = false;
  Timer? debounce, toastTimer, prepare, expiry;
  Ticket? watching;
  int? _playbackNetwork;
  List<Film> focus = [], online = [];
  LibraryMovies movies = LibraryMovies([]);
  List<_Shelf> shelves = [];
  StreamSubscription<OnlineUpdate>? _searching;
  StreamSubscription<FeedPage>? _feeding;
  StreamSubscription<GradeProgress>? _sampling;
  int _revision = 0;
  bool get searching => mode == PageMode.search;
  bool get frames => mode == PageMode.frames;
  bool get inHistory => mode == PageMode.history || frames;
  bool get browsing => mode == PageMode.library;
  bool get drawerOpen => ModalRoute.of(context)?.isCurrent == false;

  @override
  void initState() {
    super.initState();
    profileSyncChanges(prefs).addListener(_syncChanged);
    if (desk.loaded) desk.catalog.ratings.addListener(_ratingsChanged);
    _railMotion = _RailMotion(this);
    _heroClock = AnimationController(vsync: this, duration: _travelTime, value: 1);
    _pageClock = AnimationController(vsync: this, duration: _travelTime, value: 1);
    HardwareKeyboard.instance.addHandler(_keyboard);
    if (widget.direct case final movie?) {
      watching = Ticket(movie);
    } else {
      _refresh();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || quitting) return;
      unawaited(startProfileSync(prefs, desktop: desktop, alive: () => mounted && !quitting, report: tell));
      desk.paths.log('flutter first frame dpi=${(View.of(context).devicePixelRatio * 96).round()}');
      desk.configureArrivals(() {
        desk.net.approveCovers(desk.catalog.arrivals.films.map((film) => film.poster));
        if (watching == null) change(_refresh);
      });
      if (watching != null) return;
      unawaited(_index());
      if (Platform.isWindows && widget.previousName != null) {
        try {
          await _redirectShortcut(widget.previousName!);
        } catch (error) {
          if (mounted && !quitting) report(error);
        }
      }
      if (!mounted || quitting) return;
      if (Platform.isWindows) unawaited(_cleanupUpdates());
      final files = widget.initial;
      if (files.length > 1) {
        await addFiles(files);
      } else if (files.isNotEmpty) {
        await open(files.single);
      } else if (prefs.selectedSites == null) {
        await _sites();
      } else {
        _prepareHero();
      }
      final startup = widget.startupUpdate;
      if (startup != null && mounted && !quitting && watching == null) {
        unawaited(
          startup.run(
            context,
            prefs,
            create: () => desktopUpdater(desk, request: startup.request),
            canShow: () => !quitting && watching == null,
            onUpdate: (update) => _settings(readyUpdate: update),
          ),
        );
      }
    });
  }

  Future<void> _redirectShortcut(String previous) async {
    final path = desktop.desktopFolder;
    if (await File(p.join(path, 'Togata.lnk')).exists() &&
        mounted &&
        await confirm(context, '更新桌面快捷方式？', '将桌面上的 Togata.lnk 指向当前版本。', '更新')) {
      final changed = await WindowsUpdate.redirectShortcut(
        desk.paths,
        previous,
        desktop: path,
        confirmed: true,
      );
      if (mounted && !quitting) tell(changed ? '已更新桌面快捷方式' : '未找到指向旧版的快捷方式，保留原设置。');
    }
  }

  Future<void> _cleanupUpdates() async {
    final updater = WindowsUpdate(desk.paths);
    if (!updater.isManagedInstallation) return;
    try {
      await updater.cleanupPrevious(desktop: desktop.desktopFolder);
    } on Exception {
      // A missing desktop or an inaccessible installation can wait until next launch.
    } on StateError {
      // The Windows shell may not be available.
    }
  }

  Future<void> _index() async {
    try {
      await Future.wait([
        desk.indexSites().then((_) {
          if (watching == null && (mode == PageMode.home || searching || mode == PageMode.library))
            change(_refresh);
        }),
        desk.torrents().then((_) {
          if (watching == null) change(_refresh);
        }),
      ]);
      if (mounted && !quitting && watching == null) _surveyCustomSites();
    } catch (e) {
      if (mounted && !quitting) report(e);
    }
  }

  void _surveyCustomSites() {
    _sampling?.cancel();
    if (!prefs.effectiveWarmup || !prefs.custom.any((r) => desk.enabled.contains(r.id))) return;
    _sampling = desk
        .surveyCustomSites()
        .listen(
          (row) => desk.paths.log('grade sample ${row.checked} / ${row.matched} ${row.note}'),
          onDone: () => change(_refresh),
          onError: report,
        );
  }

  void change(VoidCallback effect) {
    if (mounted && !quitting) setState(effect);
  }

  void windowChanged() {
    change(() {});
    playerKey.currentState?.windowChanged();
  }

  void report(Object error) {
    final message = errorText(error);
    if (playerKey.currentState case final player?) {
      player.notify(message);
    } else {
      tell(message);
    }
  }

  void tell(String message) {
    toastTimer?.cancel();
    change(() => toast = message);
    toastTimer = Timer(const Duration(seconds: 4), () => change(() => toast = ''));
  }

  void save() => unawaited(prefs.save().catchError(report));

  Future<String> _download(Ticket ticket) async {
    final String result;
    try {
      result = await desk.download(ticket);
    } catch (e) {
      final failure = errorText(e);
      if (mounted && !quitting) report(e);
      return failure;
    }
    if (mounted && !quitting) {
      if (playerKey.currentState case final player?) {
        player.notify(result);
      } else {
        if (desk.loaded) change(_refresh);
        tell(result);
      }
    }
    return result;
  }

  void _ratingsChanged() {
    if (watching == null && browsing) change(_refresh);
  }

  void _syncChanged() {
    if (!mounted || quitting) return;
    widget.appearance.value = prefs.light;
    if (desk.loaded && watching == null) setState(_refresh);
  }

  Future<void> requestClose() async {
    if (quitting || _choosingClose) return;
    _choosingClose = true;
    try {
      var action = prefs.closeAction;
      if (action == WindowCloseAction.ask || action == WindowCloseAction.tray && _trayFailed) {
        if (desktop.mini) desktop.miniPlayer(false);
        var remember = false;
        final tray = desk.paths.macOS ? '菜单栏' : '托盘';
        final choice = await centeredPanel<WindowCloseAction>(
          context,
          (ctx) => StatefulBuilder(
            builder: (ctx, set) => Panel.list(
              '关闭 Togata？',
              [
                Text('收至${tray}后，影片暂停，下载继续。可从${tray}重新打开或退出。', style: const TextStyle(height: 1.6)),
                const SizedBox(height: 12),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('记住我的选择'),
                  subtitle: const Text('可在「片源与设置 → 放映」中修改'),
                  value: remember,
                  onChanged: (value) => set(() => remember = value!),
                ),
              ],
              footer: Row(
                children: [
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
                  const Spacer(),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: ctx.ink,
                      overlayColor: const Color(0xffdc4328),
                      minimumSize: const Size(78, 44),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                    ),
                    onPressed: () => Navigator.pop(ctx, WindowCloseAction.quit),
                    child: const Text('退出'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, WindowCloseAction.tray),
                    child: Text('收至$tray'),
                  ),
                ],
              ),
            ),
          ),
          width: 410,
        );
        if (choice == null || !mounted || quitting) return;
        action = choice;
        if (remember) await prefs.setCloseAction(action);
      }
      if (action == WindowCloseAction.quit) {
        await quit();
      } else {
        await playerKey.currentState?.session.pauseForTray();
        if (!mounted || quitting) return;
        _trayFailed = true;
        await desktop.hideToTray();
        _trayFailed = false;
      }
    } catch (e) {
      report(e);
    } finally {
      _choosingClose = false;
    }
  }

  Future<void> quit() async {
    if (quitting) return;
    quitting = true;
    widget.startupUpdate?.cancel();
    try {
      _cancelBrowsing();
      await playerKey.currentState?.finish();
      stopProfileSync(prefs);
      await desk.shutdown();
      desktop.close();
    } catch (e) {
      quitting = false;
      desktop.restoreFromTray();
      report(e);
    }
  }

  @override
  void dispose() {
    widget.startupUpdate?.cancel();
    profileSyncChanges(prefs).removeListener(_syncChanged);
    if (desk.loaded) desk.catalog.ratings.removeListener(_ratingsChanged);
    stopProfileSync(prefs);
    HardwareKeyboard.instance.removeHandler(_keyboard);
    _cancelBrowsing();
    search.dispose();
    searchFocus.dispose();
    _railMotion.clock.dispose();
    _heroClock.dispose();
    _pageClock.dispose();
    _frontScroll.dispose();
    _listScroll.dispose();
    toastTimer?.cancel();
    super.dispose();
  }

  void _cancelBrowsing() {
    ++_revision;
    _sampling?.cancel();
    prepare?.cancel();
    expiry?.cancel();
    debounce?.cancel();
    _searching?.cancel();
    _feeding?.cancel();
    thinking = false;
  }

  void _popSheets() {
    Navigator.of(context).popUntil((route) => route.isFirst);
    FocusManager.instance.primaryFocus?.unfocus();
  }

  void _move(PageMode to, {bool back = false, bool reset = false, _Filters? homeFilters}) {
    if (debounce?.isActive == true && _browsingSeries) {
      final query = search.text.trim();
      normal.query = isSearchTerm(query) ? query : '';
    }
    _cancelBrowsing();
    _popSheets();
    if (scroll.hasClients) positions[_positionKey] = scroll.offset;
    if (!back && mode != to && !searching) {
      if (to == PageMode.home) {
        previous.clear();
      } else {
        previous.add(mode);
        if (previous.length > 12) previous.removeAt(0);
      }
    }
    change(() {
      if (reset || (to != PageMode.library && to != PageMode.search)) {
        positions.remove(_homeFilters);
        _homeFilters = homeFilters;
      }
      mode = to;
      _pageClock.value = 1;
      _animateSwitch();
      expanded = notice = problem = '';
      searchIndex = -1;
      if (reset) positions.remove(_positionKey);
      if (!searching) {
        term = '';
        submittedEpoch = null;
      }
      search.text = _browsingSeries ? normal.query : term;
      _refresh();
    });
    _position(positions[_positionKey] ?? 0);
    if (searching && submittedEpoch != null && submittedEpoch != desk.index.epoch) {
      _requestSearch();
    }
    if (to == PageMode.library && normal.scope == '在线') _feed();
    if (to == PageMode.home) _prepareHero();
  }

  void _position(double at) {
    final target = _positionKey;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || target != _positionKey || !scroll.hasClients) return;
      final offset = math.min(at, scroll.position.maxScrollExtent);
      if (offset != scroll.offset) scroll.jumpTo(offset);
    });
  }

  void navigateBack() {
    if (quitting) return;
    if (recentSearch.currentState?.dismiss() == true) return;
    if (drawerOpen) {
      Navigator.of(context).maybePop();
      return;
    }
    if (watching != null) {
      if (desktop.mini) {
        desktop.miniPlayer(false);
      } else if (desktop.full) {
        desktop.fullscreen();
      } else if (playerKey.currentState?.exiting == false) {
        _leave();
      }
      return;
    }
    if (expanded.isNotEmpty) {
      change(() => expanded = '');
    } else if (searching) {
      _move(previous.isEmpty ? PageMode.library : previous.removeLast(), back: true);
    } else if (search.text.isNotEmpty) {
      search.clear();
      _submit('');
      searchFocus.unfocus();
    } else if (searchFocus.hasFocus) {
      searchFocus.unfocus();
    } else if (previous.isNotEmpty || mode != PageMode.home) {
      _move(previous.isEmpty ? PageMode.home : previous.removeLast(), back: true);
    }
  }

  void _appearance(bool light) {
    widget.appearance.value = prefs.light = light;
    save();
  }

  bool _keyboard(KeyEvent event) {
    if (quitting || event is KeyUpEvent) return false;
    final key = event.logicalKey;
    final keyboard = HardwareKeyboard.instance;
    final ctrl = keyboard.isControlPressed || desk.paths.macOS && keyboard.isMetaPressed;
    if (key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.goBack ||
        (key == LogicalKeyboardKey.arrowLeft && HardwareKeyboard.instance.isAltPressed)) {
      if (event is KeyDownEvent) navigateBack();
      return true;
    }
    if (ctrl && (key == LogicalKeyboardKey.digit1 || key == LogicalKeyboardKey.digit2)) {
      _appearance(key == LogicalKeyboardKey.digit2);
      return true;
    }
    if (drawerOpen) return false;
    if (ctrl && key == LogicalKeyboardKey.keyO) {
      if (playerKey.currentState case final player?) {
        player.importMovie();
      } else {
        _import();
      }
      return true;
    }
    if (watching != null) return playerKey.currentState?.keyboard(event) ?? false;
    if (ctrl && (key == LogicalKeyboardKey.keyK || key == LogicalKeyboardKey.keyF) ||
        !searchFocus.hasFocus && key == LogicalKeyboardKey.slash) {
      searchFocus.requestFocus();
      search.selection = TextSelection(baseOffset: 0, extentOffset: search.text.length);
      return true;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent) navigateBack();
      return true;
    }
    if (ctrl && key == LogicalKeyboardKey.keyB) {
      if (event is! KeyRepeatEvent) _move(PageMode.library);
      return true;
    }
    if (ctrl && key == LogicalKeyboardKey.keyR) {
      _random();
      return true;
    }
    if (searchFocus.hasFocus) return false;
    if (mode == PageMode.home &&
        (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.arrowRight)) {
      _stepHero(key == LogicalKeyboardKey.arrowRight ? 1 : -1);
      return true;
    }
    return false;
  }

  void _start(Ticket ticket, int networkRevision) {
    _popSheets();
    _cancelBrowsing();
    if (scroll.hasClients) positions[_positionKey] = scroll.offset;
    change(() {
      toast = '';
      watching = ticket;
      _playbackNetwork = networkRevision;
    });
  }

  Future<void> _leave() async {
    if (desktop.mini) desktop.miniPlayer(false);
    if (!desk.loaded) {
      await desk.load();
    }
    await playerKey.currentState?.finish();
    if (!mounted || quitting) return;
    desk.catalog.ratings.addListener(_ratingsChanged);
    if (desktop.full) desktop.fullscreen();
    change(() {
      watching = null;
      _refresh();
    });
    _position(positions[_positionKey] ?? 0);
    if (desk.bt == null) unawaited(_index());
    if (prefs.selectedSites == null) await _sites();
  }

  Widget _rail(double height) {
    final selected = _railMotion.index;
    final compact = height < 9 * _railStep + 78;
    Widget link(IconData icon, String hint, VoidCallback action, {int? slot}) => SizedBox(
      width: 70,
      height: compact && slot == null ? 48 : _railStep,
      child: Center(
        child: Semantics(
          selected: slot == null ? null : slot == selected,
          child: IconButton(
            onPressed: action,
            tooltip: hint,
            icon: TweenAnimationBuilder<Color?>(
              tween: ColorTween(end: slot == selected ? context.ink : context.muted),
              duration: const Duration(milliseconds: 145),
              builder: (context, color, child) => Icon(icon, color: color),
            ),
          ),
        ),
      ),
    );
    return ColoredBox(
      color: context.ground,
      child: Column(
        children: [
          const SizedBox(height: 14),
          Semantics(
            label: 'Togata 首页',
            child: InkWell(
              onTap: () => _move(PageMode.home, reset: true),
              borderRadius: BorderRadius.circular(24),
              child: CircleAvatar(
                radius: 20,
                backgroundColor: paper,
                child: ClipOval(
                  child: Image.asset('assets/Eri.png', width: 38, height: 38, fit: BoxFit.cover),
                ),
              ),
            ),
          ),
          SizedBox(height: compact ? 10 : 18),
          _railMotion.track(
            context,
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                link(Icons.explore_outlined, '发现', () => _move(PageMode.home, reset: true), slot: 0),
                link(
                  Icons.video_library_outlined,
                  '片库 · ${desktopModifier}B',
                  () => _move(PageMode.library),
                  slot: 1,
                ),
                link(
                  selected == 2 ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
                  '想看',
                  () => _move(PageMode.saved),
                  slot: 2,
                ),
                link(Icons.history_rounded, '历史与留影', () => _move(PageMode.history), slot: 3),
              ],
            ),
          ),
          link(Icons.shuffle_rounded, '随机放映 · ${desktopModifier}R', _random),
          const Spacer(),
          link(Icons.download_rounded, '影片下载', () => showDownloads(context, desk, desktop)),
          link(
            Icons.contrast_rounded,
            '切换外观 · ${desktopModifier}1 / ${desktopModifier}2',
            () => _appearance(!prefs.light),
          ),
          link(Icons.create_new_folder_outlined, '打开影片或片单 · ${desktopModifier}O', _import),
          link(Icons.settings_rounded, '片源与设置', _settings),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  static const _topHeight = 70.0;

  Widget _wordmark() {
    const size = Size(96, 31);
    final logo = InkWell(
      onTap: () => _move(PageMode.home, reset: true),
      child: CustomPaint(painter: Wordmark(context.ink), size: size),
    );
    if (mode != PageMode.home) return logo;
    // 字标随首页滚动，但仍在窗口拖动区域上层接收点击。
    return ListenableBuilder(
      listenable: _frontScroll,
      child: logo,
      builder: (context, child) {
        final offset = _frontScroll.hasClients ? _frontScroll.offset : positions[PageMode.home] ?? 0.0;
        if (offset >= (_topHeight + size.height) / 2) return const SizedBox.shrink();
        return Transform.translate(offset: Offset(0, -offset), child: child);
      },
    );
  }

  Widget _top() => SizedBox(
    width: double.infinity,
    height: _topHeight,
    child: Stack(
      alignment: Alignment.center,
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) => desktop.drag(),
            onDoubleTap: desktop.maximize,
          ),
        ),
        Positioned(left: 25, child: _wordmark()),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 155),
          child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 760), child: _searchBox()),
        ),
        if (!desk.paths.macOS) Positioned(right: 10, child: WindowButtons(desktop, requestClose)),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    if (watching case final ticket?) {
      return PlayerView(
        key: playerKey,
        desk: desk,
        desktop: desktop,
        ticket: ticket,
        networkRevision: _playbackNetwork,
        leave: _leave,
        exit: requestClose,
        open: _import,
        changeMovie: _play,
        download: _download,
      );
    }
    final cover = mode == PageMode.home;
    return Scaffold(
      floatingActionButton: cover && _canChangeBatch ? _changeBatch() : null,
      body: Stack(
        children: [
          Row(
            children: [
              SizedBox(width: 70, child: LayoutBuilder(builder: (context, box) => _rail(box.maxHeight))),
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    PageStorage(
                      bucket: scrollKey,
                      child: Padding(
                        padding: EdgeInsets.only(top: cover ? 0 : _topHeight),
                        child: cover ? _home() : _grid(),
                      ),
                    ),
                    Align(alignment: Alignment.topCenter, child: _top()),
                  ],
                ),
              ),
            ],
          ),
          if (toast.isNotEmpty)
            Positioned(
              bottom: 22,
              left: 90,
              right: 30,
              child: IgnorePointer(
                child: Center(
                  child: Material(
                    elevation: 10,
                    borderRadius: BorderRadius.circular(7),
                    color: context.ink,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                      child: Text(
                        toast,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: context.ground),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
