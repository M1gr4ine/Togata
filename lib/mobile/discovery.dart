import 'dart:math';

import 'package:flutter/gestures.dart' show Drag;
import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../ui/theme.dart';
import 'browser.dart';
import 'library.dart';
import 'quality.dart';
import 'widgets.dart';

/// A scrollable discovery page. The surrounding app owns navigation and safe areas.
class MobileDiscovery extends StatefulWidget {
  const MobileDiscovery({
    required this.library,
    required this.onFilm,
    required this.onLibrary,
    this.onArrivals,
    required this.controller,
    this.masthead,
    this.refreshKey,
    super.key,
  });

  final MobileLibrary library;
  final ValueChanged<Film> onFilm;
  final VoidCallback onLibrary;
  final VoidCallback? onArrivals;
  final ScrollController controller;
  final Widget? masthead;
  final GlobalKey<RefreshIndicatorState>? refreshKey;

  @override
  State<MobileDiscovery> createState() => _MobileDiscoveryState();
}

class _DiscoveryOrder {
  final seed = Random().nextInt(1 << 32);
  int batch = 0;
  int? heroPage;
  PageStorageBucket pages = PageStorageBucket();

  // Deal successive hands from the same shuffled deck, including across a tab restore.
  Iterable<Film> deal(Iterable<Film> candidates, int step) {
    final films = candidates.toList()..shuffle(Random(seed));
    if (films.isEmpty) return films;
    final start = batch * step % films.length;
    return films.skip(start).followedBy(films.take(start));
  }
}

class _MobileDiscoveryState extends State<MobileDiscovery> {
  late final order = _restoreOrder();

  _DiscoveryOrder _restoreOrder() {
    const key = 'mobile.discovery.order';
    final bucket = PageStorage.of(context);
    final saved = bucket.readState(context, identifier: key);
    if (saved is _DiscoveryOrder) return saved;
    final order = _DiscoveryOrder();
    bucket.writeState(context, order, identifier: key);
    return order;
  }

  @override
  Widget build(BuildContext context) => RefreshIndicator(
    key: widget.refreshKey,
    color: context.accent,
    backgroundColor: context.panel,
    semanticsLabel: '换一批推荐',
    onRefresh: () async {
      setState(() {
        order.batch++;
        order.heroPage = null;
        order.pages = PageStorageBucket();
      });
    },
    child: ListenableBuilder(
      listenable: widget.library,
      builder: (context, _) {
        final library = widget.library;
        final featured = library.catalog.featured;
        final online =
            library.coversEnabled &&
            library.catalog
                .enabledRules(library.enabled, custom: library.profile.custom)
                .any((rule) => !rule.isStation);
        // Deal five slides and six posters. The first slide stays local even on a slow network.
        final local = order.deal(library.catalog.spotlight, online ? 1 : 11);
        final wideFilms = online
            ? order.deal(featured.where((film) => film.backdrop.isNotEmpty), 10)
            : const <Film>[];
        final heroes = local.isEmpty
            ? order.deal(featured, 5).take(5).toList()
            : local.take(1).followedBy(wideFilms.take(4)).followedBy(local.skip(1)).take(5).toList();
        final shown = heroes.map((film) => film.identity).toSet();
        final public = library.catalog.publicFilms(library.enabled).toList(growable: false);
        final classics = public.where((film) => film.origin == 'Classics');
        final shelves = <_Shelf>[];
        void add(String name, Iterable<Film> items) {
          final films = items.take(16).toList(growable: false);
          if (films.isNotEmpty) shelves.add(_Shelf(name, films));
        }

        add('继续观看', library.profile.history.where((v) => v.resume > 0).map((v) => v.film));
        add('最近打开', library.opened);
        add('想看', library.profile.watchlist);
        final recommendations = <_Shelf>[];
        final localPicks = local.where((film) => film.poster.startsWith('images/'));
        final highlights = (online ? wideFilms.skip(4) : localPicks)
            .where((film) => shown.add(film.identity))
            .take(6)
            .toList();
        if (highlights.isNotEmpty) {
          recommendations.add(_Shelf('精选电影', highlights));
        }
        final picks = (library.coversEnabled ? order.deal(featured, 16) : localPicks)
            .where((film) => shown.add(film.identity))
            .take(16)
            .toList();
        void recommend(String name, Iterable<Film> items) {
          final films = order.deal(items, 6).where((film) => shown.add(film.identity)).take(6).toList();
          if (films.isNotEmpty) recommendations.add(_Shelf(name, films));
        }

        recommend('华语经典', classics.where((film) => regionMatches(film.region, '华语')));
        recommend('海外馆藏', classics.where((film) => !regionMatches(film.region, '华语')));
        recommend('华语佳作', featured.where((film) => regionMatches(film.region, '华语')));
        recommend('动画长片', featured.where((film) => film.genres.contains('动画')));
        if (recommendations.isEmpty) recommend('随附片库', public);

        List<Widget> grid(_Shelf shelf, {bool first = false}) => [
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, first ? 0 : 12, 8, first ? 0 : 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      shelf.name,
                      style: headline(21),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (first)
                    TextButton(
                      onPressed: widget.onLibrary,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('浏览片库', style: TextStyle(color: context.muted)),
                          Icon(Icons.chevron_right_rounded, color: context.muted, size: 17),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
          MobileFilmGrid(
            library: library,
            films: shelf.films,
            layout: FilmGridLayout.posterWall,
            onFilm: (film, {torrent}) => widget.onFilm(film),
          ),
        ];

        return CustomScrollView(
          controller: widget.controller,
          physics: const AlwaysScrollableScrollPhysics(),
          key: const PageStorageKey('mobile.discovery'),
          slivers: [
            if (widget.masthead case final masthead?)
              SliverAppBar(
                floating: true,
                snap: !MediaQuery.disableAnimationsOf(context),
                primary: false,
                automaticallyImplyLeading: false,
                toolbarHeight: 52,
                titleSpacing: 0,
                scrolledUnderElevation: 0,
                backgroundColor: context.ground,
                title: masthead,
              ),
            if (heroes.isNotEmpty)
              SliverToBoxAdapter(
                child: _HeroDeck(
                  key: ValueKey(order.batch),
                  order: order,
                  library: library,
                  films: heroes,
                  onFilm: widget.onFilm,
                ),
              ),
            if (heroes.isEmpty)
              const SliverToBoxAdapter(
                child: Padding(padding: EdgeInsets.fromLTRB(20, 12, 20, 24), child: Text('片库暂无影片。')),
              ),
            if (library.catalog.arrivals.films.isNotEmpty)
              SliverToBoxAdapter(
                child: _ShelfView(
                  library: library,
                  shelf: _Shelf('最近上新', library.catalog.arrivals.films.take(16).toList()),
                  onFilm: widget.onFilm,
                  onMore: widget.onArrivals,
                ),
              ),
            // Keep the first screen swipeable even with several personal shelves.
            for (final shelf in recommendations.take(1)) ...grid(shelf, first: true),
            if (shelves.isNotEmpty)
              SliverList.builder(
                itemCount: shelves.length,
                itemBuilder: (context, index) =>
                    _ShelfView(library: library, shelf: shelves[index], onFilm: widget.onFilm),
              ),
            if (picks.isNotEmpty)
              SliverToBoxAdapter(
                child: PageStorage(
                  key: ValueKey(order.batch),
                  bucket: order.pages,
                  child: _ShelfView(library: library, shelf: _Shelf('本期片单', picks), onFilm: widget.onFilm),
                ),
              ),
            for (final shelf in recommendations.skip(1)) ...grid(shelf),
            const SliverToBoxAdapter(child: SizedBox(height: 28)),
          ],
        );
      },
    ),
  );
}

class _Shelf {
  const _Shelf(this.name, this.films);
  final String name;
  final List<Film> films;
}

class _HeroDeck extends StatefulWidget {
  const _HeroDeck({
    required this.order,
    required this.library,
    required this.films,
    required this.onFilm,
    super.key,
  });
  final _DiscoveryOrder order;
  final MobileLibrary library;
  final List<Film> films;
  final ValueChanged<Film> onFilm;

  @override
  State<_HeroDeck> createState() => _HeroDeckState();
}

class _HeroDeckState extends State<_HeroDeck> {
  // Start on a complete cycle so a right swipe on the first film goes to the last.
  late final pages = PageController(
    initialPage: widget.order.heroPage ?? widget.films.length * 1000,
    keepPage: false,
  );
  Drag? indicatorDrag;

  @override
  void dispose() {
    pages.dispose();
    super.dispose();
  }

  Future<void> _toggle(Film film) async {
    try {
      await widget.library.toggle(film);
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('保存失败，请重试。')));
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      final sideBySide = width >= 480;
      final height = sideBySide
          ? min(MediaQuery.sizeOf(context).height * .58, width * .55).clamp(208.0, 425.0)
          : (width * .70).clamp(242.0, 344.0);
      final slot = (width * .075).clamp(24.0, 40.0);
      final page = widget.order.heroPage ?? pages.initialPage;
      final film = widget.films[page % widget.films.length];
      final metadata = [
        if (film.year > 0) '${film.year}',
        if (sideBySide && film.durationSeconds > 0) '${(film.durationSeconds / 60).round()} 分钟',
        ...film.genres.take(2),
      ].join(' · ');
      final left = sideBySide ? 24.0 : 18.0;
      final bottom = sideBySide ? 12.0 : 0.0;
      return MobileWarmCandidate(
        library: widget.library,
        film: film,
        source: rankSources(film.sources, preferredTier: widget.library.profile.tier).firstOrNull,
        child: SizedBox(
          height: height,
          child: Stack(
            fit: StackFit.expand,
            children: [
              PageView.builder(
                key: const PageStorageKey('mobile.discovery.heroes'),
                controller: pages,
                onPageChanged: (next) => setState(() => widget.order.heroPage = next),
                itemBuilder: (context, index) =>
                    _feature(context, widget.films[index % widget.films.length], sideBySide, left, bottom),
              ),
              Positioned(
                left: left,
                right: 12,
                bottom: bottom,
                height: 48,
                child: Row(
                  children: [
                    Expanded(
                      child: IgnorePointer(
                        child: AnimatedSwitcher(
                          duration: MediaQuery.disableAnimationsOf(context)
                              ? Duration.zero
                              : const Duration(milliseconds: 150),
                          child: Align(
                            key: ValueKey(metadata),
                            alignment: Alignment.centerLeft,
                            child: Text(
                              metadata,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 13, color: context.ink.withValues(alpha: .84)),
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (widget.films.length > 1)
                      GestureDetector(
                        // Keep horizontal drags on the fixed controls in the carousel, not the tab bar.
                        onHorizontalDragStart: (details) {
                          indicatorDrag = pages.position.drag(details, () => indicatorDrag = null);
                        },
                        onHorizontalDragUpdate: (details) => indicatorDrag?.update(details),
                        onHorizontalDragEnd: (details) => indicatorDrag?.end(details),
                        onHorizontalDragCancel: () => indicatorDrag?.cancel(),
                        child: _indicators(context, page, slot),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  );

  Widget _feature(BuildContext context, Film film, bool sideBySide, double left, double bottom) {
    final base = context.ground;
    final saved = widget.library.profile.saved(film);
    return InkWell(
      onTap: () => widget.onFilm(film),
      child: Stack(
        fit: StackFit.expand,
        children: [
          DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  base.withValues(alpha: .65),
                  base.withValues(alpha: 0),
                  base.withValues(alpha: .05),
                  base.withValues(alpha: .78),
                  base,
                ],
                stops: const [0, .2, .42, .82, 1],
              ),
            ),
            child: MobileCover(
              widget.library,
              film,
              wide: true,
              placeholder: ColoredBox(color: context.panel),
            ),
          ),
          if (sideBySide)
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [base, base.withValues(alpha: .82), base.withValues(alpha: 0)],
                  stops: const [0, .24, .73],
                ),
              ),
            ),
          Positioned(
            left: left,
            right: 12,
            bottom: bottom + 48,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (film.originalTitle.isNotEmpty && film.originalTitle != film.title)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      film.originalTitle.toUpperCase(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        letterSpacing: 2.6,
                        fontWeight: FontWeight.w600,
                        color: context.ink,
                      ),
                    ),
                  ),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 60),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(film.title, maxLines: 1, style: headline(sideBySide ? 46 : 38, height: 1.15)),
                  ),
                ),
              ],
            ),
          ),
          Positioned(
            top: 8,
            right: 10,
            child: IconButton(
              tooltip: saved ? '移出想看' : '加入想看',
              onPressed: () => _toggle(film),
              style: IconButton.styleFrom(
                backgroundColor: Colors.black45,
                foregroundColor: saved ? flame : Colors.white,
                shape: const CircleBorder(),
              ),
              icon: Icon(saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded),
            ),
          ),
        ],
      ),
    );
  }

  Widget _indicators(BuildContext context, int page, double slot) {
    final count = widget.films.length;
    final index = page % count;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    return CustomPaint(
      painter: _HeroProgress(
        controller: reducedMotion ? null : pages,
        count: count,
        selected: index,
        inactive: context.ink.withValues(alpha: .52),
        active: context.accent,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < count; i++)
            Semantics(
              button: true,
              selected: i == index,
              label: '推荐 ${i + 1}，${widget.films[i].title}',
              child: InkWell(
                onTap: () {
                  var step = i - index;
                  if (step.abs() > count / 2) step -= step.sign * count;
                  if (reducedMotion) {
                    pages.jumpToPage(page + step);
                  } else {
                    pages.animateToPage(
                      page + step,
                      duration: const Duration(milliseconds: 300),
                      curve: Curves.easeInOutCubic,
                    );
                  }
                },
                child: SizedBox(width: slot, height: 48),
              ),
            ),
        ],
      ),
    );
  }
}

class _HeroProgress extends CustomPainter {
  _HeroProgress({
    required this.controller,
    required this.count,
    required this.selected,
    required this.inactive,
    required this.active,
  }) : super(repaint: controller);

  final PageController? controller;
  final int count, selected;
  final Color inactive, active;

  @override
  void paint(Canvas canvas, Size size) {
    final slot = size.width / count;
    final y = size.height / 2;
    final paint = Paint()..color = inactive;
    for (var i = 0; i < count; i++) {
      canvas.drawCircle(Offset((i + .5) * slot, y), 2.5, paint);
    }
    // Both ends track the actual drag or snap; wrap the stroke across the last/first seam.
    final page = (controller?.page ?? selected.toDouble()) % count;
    final t = page % 1;
    final start = (page.floor() + .5) * slot;
    final left = start + slot * Curves.easeIn.transform(t) - 6;
    final right = start + slot * Curves.easeOut.transform(t) + 6;
    paint
      ..color = active
      ..strokeWidth = 5
      ..strokeCap = StrokeCap.round;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.drawLine(Offset(left, y), Offset(right, y), paint);
    if (right + 2.5 > size.width) {
      canvas.drawLine(Offset(left - size.width, y), Offset(right - size.width, y), paint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_HeroProgress oldDelegate) =>
      controller != oldDelegate.controller ||
      selected != oldDelegate.selected ||
      count != oldDelegate.count ||
      active != oldDelegate.active ||
      inactive != oldDelegate.inactive;
}

class _ShelfView extends StatelessWidget {
  const _ShelfView({required this.library, required this.shelf, required this.onFilm, this.onMore});
  final MobileLibrary library;
  final _Shelf shelf;
  final ValueChanged<Film> onFilm;
  final VoidCallback? onMore;

  @override
  Widget build(BuildContext context) {
    const width = 128.0;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Expanded(child: Text(shelf.name, style: headline(21))),
                if (onMore != null)
                  TextButton(
                    onPressed: onMore,
                    child: Text('查看更多', style: TextStyle(color: context.muted)),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: width * 3 / 2 + 50,
            child: ListView.separated(
              key: PageStorageKey('mobile.discovery.shelf.${shelf.name}'),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              scrollDirection: Axis.horizontal,
              itemCount: shelf.films.length,
              separatorBuilder: (context, index) => const SizedBox(width: 12),
              itemBuilder: (context, index) {
                final film = shelf.films[index];
                return SizedBox(
                  width: width,
                  child: MobilePoster(library, film, () => onFilm(film), compact: true),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
