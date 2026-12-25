import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../ui/theme.dart';
import 'browser.dart';
import 'library.dart';
import 'widgets.dart';

/// A scrollable discovery page. The surrounding app owns navigation and safe areas.
class MobileDiscovery extends StatefulWidget {
  const MobileDiscovery({
    required this.library,
    required this.onFilm,
    required this.onLibrary,
    required this.controller,
    this.masthead,
    this.refreshKey,
    super.key,
  });

  final MobileLibrary library;
  final ValueChanged<Film> onFilm;
  final VoidCallback onLibrary;
  final ScrollController controller;
  final Widget? masthead;
  final GlobalKey<RefreshIndicatorState>? refreshKey;

  @override
  State<MobileDiscovery> createState() => _MobileDiscoveryState();
}

class _DiscoveryOrder {
  final seed = Random().nextInt(1 << 32);
  int batch = 0;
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
        order.pages = PageStorageBucket();
      });
    },
    child: ListenableBuilder(
      listenable: widget.library,
      builder: (context, _) {
        final library = widget.library;
        final featured = library.catalog.featured;
        final local = order.deal(library.catalog.spotlight, 5);
        final online = library.coversEnabled &&
            library.catalog.enabledRules(library.enabled).any((rule) => !rule.isStation);
        final wideFilms = online
            ? order.deal(featured.where((film) => film.backdrop.isNotEmpty), 8)
            : const <Film>[];
        // The first frame uses bundled artwork even when the poster network is slow.
        final heroes = local.isEmpty
            ? order.deal(featured, 5).take(5).toList()
            : local.take(1).followedBy(wideFilms.take(4)).followedBy(local.skip(1)).take(5).toList();
        final shown = heroes.map((film) => film.identity).toSet();
        final public = library.catalog.publicFilms(library.enabled).toList(growable: false);
        final classics = public.where((film) => film.origin == 'Classics');
        final shelves = <_Shelf>[];
        void add(String name, Iterable<Film> items, {bool wide = false}) {
          final films = items.take(16).toList(growable: false);
          if (films.isNotEmpty) shelves.add(_Shelf(name, films, wide));
        }

        add('继续观看', library.profile.history.where((v) => v.resume > 0).map((v) => v.film), wide: true);
        add('最近打开', library.opened, wide: true);
        add('想看', library.profile.watchlist);
        final recommendations = <_Shelf>[];
        final highlights = wideFilms.skip(4).take(4).toList();
        if (highlights.isNotEmpty) {
          recommendations.add(_Shelf('精选电影', highlights, true));
          shown.addAll(highlights.map((film) => film.identity));
        }
        final localPicks = local.where((film) => film.poster.startsWith('images/'));
        final picks = (library.coversEnabled ? order.deal(featured, 16) : localPicks)
            .where((film) => shown.add(film.identity))
            .take(16)
            .toList();
        void recommend(String name, Iterable<Film> items, {bool wide = false}) {
          final count = wide ? 4 : 6;
          final films = order.deal(items, count)
              .where((film) => shown.add(film.identity))
              .take(count)
              .toList();
          if (films.isNotEmpty) recommendations.add(_Shelf(name, films, wide));
        }

        recommend('华语经典', classics.where((film) => regionMatches(film.region, '华语')), wide: true);
        recommend('海外馆藏', classics.where((film) => !regionMatches(film.region, '华语')), wide: true);
        if (!library.coversEnabled) recommend('精选电影', featured);
        recommend('华语佳作', featured.where((film) => regionMatches(film.region, '华语')));
        recommend('动画长片', featured.where((film) => film.genres.contains('动画')));
        if (recommendations.isEmpty) recommend('随附片库', public);

        List<Widget> grid(_Shelf shelf, {bool first = false}) => [
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, first ? 8 : 16, 8, first ? 0 : 8),
              child: Row(
                children: [
                  Expanded(child: Text(shelf.name, style: headline(21))),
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
            wide: shelf.wide,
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
                child: PageStorage(
                  key: ValueKey(order.batch),
                  bucket: order.pages,
                  child: _HeroDeck(library: library, films: heroes, onFilm: widget.onFilm),
                ),
              ),
            if (heroes.isEmpty)
              const SliverToBoxAdapter(
                child: Padding(padding: EdgeInsets.fromLTRB(20, 12, 20, 24), child: Text('片库暂无影片。')),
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
                  child: _ShelfView(
                    library: library,
                    shelf: _Shelf('本期片单', picks, false),
                    onFilm: widget.onFilm,
                  ),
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
  const _Shelf(this.name, this.films, this.wide);
  final String name;
  final List<Film> films;
  final bool wide;
}

class _HeroDeck extends StatefulWidget {
  const _HeroDeck({required this.library, required this.films, required this.onFilm});
  final MobileLibrary library;
  final List<Film> films;
  final ValueChanged<Film> onFilm;

  @override
  State<_HeroDeck> createState() => _HeroDeckState();
}

class _HeroDeckState extends State<_HeroDeck> {
  // Start on a complete cycle so a right swipe on the first film goes to the last.
  late final pages = PageController(initialPage: widget.films.length * 1000);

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
      final screen = MediaQuery.sizeOf(context);
      final landscape = screen.width > screen.height;
      final maxHeight = landscape ? (screen.height * .56).clamp(160.0, 300.0) : 360.0;
      final height = ((constraints.maxWidth - 32) / 2).clamp(160.0, maxHeight);
      return SizedBox(
        height: height + 8,
        child: PageView.builder(
          key: const PageStorageKey('mobile.discovery.heroes'),
          controller: pages,
          itemBuilder: (context, page) {
            final index = page % widget.films.length;
            final film = widget.films[index];
            final saved = widget.library.profile.saved(film);
            final metadata = [
              if (film.year > 0) '${film.year}',
              ...film.genres.take(2),
            ].join(' · ');
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(9),
                child: Material(
                  color: context.panel,
                  child: InkWell(
                    onTap: () => widget.onFilm(film),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        MobileCover(widget.library, film, wide: true),
                        const DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [Colors.transparent, Color(0x50000000), Color(0xe6000000)],
                              stops: [.32, .62, 1],
                            ),
                          ),
                        ),
                        Positioned(
                          top: 3,
                          right: 3,
                          child: IconButton(
                            tooltip: saved ? '移出想看' : '加入想看',
                            onPressed: () => _toggle(film),
                            style: IconButton.styleFrom(
                              foregroundColor: saved ? flame : Colors.white,
                              backgroundColor: Colors.black45,
                              minimumSize: const Size.square(32),
                              padding: EdgeInsets.zero,
                              shape: const CircleBorder(),
                            ),
                            icon: Icon(
                              saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
                              size: 19,
                            ),
                          ),
                        ),
                        Positioned(
                          left: 14,
                          right: 6,
                          bottom: 1,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                film.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: headline(27, color: Colors.white, height: 1.1),
                              ),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      metadata,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(color: Color(0xffe6e4df), fontSize: 12),
                                    ),
                                  ),
                                  if (widget.films.length > 1) _indicators(context, page, index),
                                ],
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
          },
        ),
      );
    },
  );

  Widget _indicators(BuildContext context, int page, int index) {
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < widget.films.length; i++)
          Semantics(
            button: true,
            selected: i == index,
            label: '推荐 ${i + 1}，${widget.films[i].title}',
            child: InkWell(
              onTap: () {
                final target = page - index + i;
                if (reducedMotion) {
                  pages.jumpToPage(target);
                } else {
                  pages.animateToPage(
                    target,
                    duration: const Duration(milliseconds: 240),
                    curve: Curves.easeOutCubic,
                  );
                }
              },
              child: SizedBox(
                width: 24,
                height: 40,
                child: Center(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: i == index ? flame : Colors.white60,
                      borderRadius: BorderRadius.circular(3),
                    ),
                    child: SizedBox(width: i == index ? 17 : 5, height: 5),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _ShelfView extends StatelessWidget {
  const _ShelfView({required this.library, required this.shelf, required this.onFilm});
  final MobileLibrary library;
  final _Shelf shelf;
  final ValueChanged<Film> onFilm;

  @override
  Widget build(BuildContext context) {
    final width = shelf.wide ? 204.0 : 128.0;
    final coverHeight = width * (shelf.wide ? 9 / 16 : 1.45);
    return Padding(
      padding: const EdgeInsets.only(top: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Text(shelf.name, style: headline(21)),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: coverHeight + 50,
            child: ListView.separated(
              key: PageStorageKey('mobile.discovery.shelf.${shelf.name}'),
              padding: const EdgeInsets.symmetric(horizontal: 20),
              scrollDirection: Axis.horizontal,
              itemCount: shelf.films.length,
              separatorBuilder: (context, index) => const SizedBox(width: 12),
              itemBuilder: (context, index) {
                final film = shelf.films[index];
                return SizedBox(
                  width: width,
                  child: MobilePoster(library, film, () => onFilm(film), wide: shelf.wide),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
