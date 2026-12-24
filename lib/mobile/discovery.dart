import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../ui/theme.dart';
import 'library.dart';
import 'widgets.dart';

/// A scrollable discovery page. The surrounding app owns navigation and safe areas.
class MobileDiscovery extends StatelessWidget {
  const MobileDiscovery({
    required this.library,
    required this.onFilm,
    required this.onLibrary,
    required this.controller,
    super.key,
  });

  final MobileLibrary library;
  final ValueChanged<Film> onFilm;
  final VoidCallback onLibrary;
  final ScrollController controller;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: library,
    builder: (context, _) {
      final featured = library.catalog.featured;
      final spotlight = library.catalog.spotlight.isNotEmpty ? library.catalog.spotlight : featured;
      final heroes = spotlight.take(5).toList(growable: false);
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
      // The featured index mostly has remote posters. Lead with bundled artwork
      // when the reader hasn't opted into online covers.
      final localPicks = spotlight.skip(heroes.length).where((film) => film.poster.startsWith('images/'));
      add('本期片单', library.coversEnabled ? featured : localPicks);
      add('华语经典', classics.where((film) => regionMatches(film.region, '华语')), wide: true);
      add('海外馆藏', classics.where((film) => !regionMatches(film.region, '华语')), wide: true);
      if (!library.coversEnabled) add('精选电影', featured);
      add('华语佳作', featured.where((film) => regionMatches(film.region, '华语')));
      add('动画长片', featured.where((film) => film.genres.contains('动画')));
      if (shelves.isEmpty) add('随附片库', public);

      return CustomScrollView(
        controller: controller,
        key: const PageStorageKey('mobile.discovery'),
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 12, 10),
              child: Row(
                children: [
                  Expanded(child: Text('本期放映', style: headline(25))),
                  TextButton(onPressed: onLibrary, child: const Text('浏览片库')),
                ],
              ),
            ),
          ),
          if (heroes.isNotEmpty)
            SliverToBoxAdapter(
              child: _HeroDeck(library: library, films: heroes, onFilm: onFilm),
            ),
          if (heroes.isEmpty)
            const SliverToBoxAdapter(
              child: Padding(padding: EdgeInsets.fromLTRB(20, 12, 20, 24), child: Text('片库暂无影片。')),
            ),
          SliverList.builder(
            itemCount: shelves.length,
            itemBuilder: (context, index) =>
                _ShelfView(library: library, shelf: shelves[index], onFilm: onFilm),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 28)),
        ],
      );
    },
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
  final pages = PageController();
  int page = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !pages.hasClients) return;
      final restored = (pages.page ?? 0).round().clamp(0, widget.films.length - 1);
      if (restored != page) setState(() => page = restored);
    });
  }

  @override
  void didUpdateWidget(_HeroDeck oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (page >= widget.films.length) page = widget.films.length - 1;
  }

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
      final screen = MediaQuery.sizeOf(context);
      final landscape = screen.width > screen.height;
      final safeHeight = screen.height - MediaQuery.paddingOf(context).vertical;
      final maxHeight = landscape ? (safeHeight - 170).clamp(205.0, 300.0) : 360.0;
      final height = (width * .65).clamp(205.0, maxHeight);
      return Column(
        children: [
          SizedBox(
            height: height,
            child: PageView.builder(
              key: const PageStorageKey('mobile.discovery.heroes'),
              controller: pages,
              itemCount: widget.films.length,
              onPageChanged: (value) => setState(() => page = value),
              itemBuilder: (context, index) {
                final film = widget.films[index];
                final saved = widget.library.profile.saved(film);
                final metadata = [
                  if (film.year > 0) '${film.year}',
                  if (film.region.isNotEmpty) film.region,
                  ...film.genres.take(2),
                ].join(' · ');
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(7),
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
                                  colors: [Colors.transparent, Color(0x55000000), Color(0xf2000000)],
                                  stops: [0, .4, 1],
                                ),
                              ),
                            ),
                            Positioned(
                              left: 16,
                              right: 12,
                              bottom: 10,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    film.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 24,
                                      height: 1.2,
                                      color: Colors.white,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  if (metadata.isNotEmpty) ...[
                                    const SizedBox(height: 4),
                                    Text(
                                      metadata,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(color: Colors.white70, fontSize: 12),
                                    ),
                                  ],
                                  Row(
                                    children: [
                                      TextButton.icon(
                                        onPressed: () => widget.onFilm(film),
                                        icon: const Icon(Icons.info_outline_rounded, size: 18),
                                        label: const Text('详情'),
                                        style: TextButton.styleFrom(foregroundColor: Colors.white),
                                      ),
                                      IconButton(
                                        onPressed: () => _toggle(film),
                                        tooltip: saved ? '移出想看' : '加入想看',
                                        color: Colors.white,
                                        icon: Icon(
                                          saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
                                        ),
                                      ),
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
          ),
          if (widget.films.length > 1)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (var i = 0; i < widget.films.length; i++)
                    Semantics(
                      button: true,
                      selected: i == page,
                      label: '推荐 ${i + 1}，${widget.films[i].title}',
                      child: InkWell(
                        onTap: () => pages.animateToPage(
                          i,
                          duration: const Duration(milliseconds: 220),
                          curve: Curves.easeOutCubic,
                        ),
                        child: SizedBox(
                          width: i == page ? 30 : 22,
                          height: 32,
                          child: Center(
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 160),
                              width: i == page ? 22 : 9,
                              height: 2,
                              color: i == page ? context.ink : context.ink.withValues(alpha: .35),
                            ),
                          ),
                        ),
                      ),
                    ),
                  const SizedBox(width: 5),
                  Text(
                    '${page + 1} / ${widget.films.length}',
                    style: TextStyle(color: context.muted, fontSize: 11),
                  ),
                ],
              ),
            ),
        ],
      );
    },
  );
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
