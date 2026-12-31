part of 'studio.dart';

enum _ShelfOrder { original, shuffled, rotating }

class _Shelf {
  _Shelf(this.name, this.films, this.wide, this.more, this.batch);
  final String name;
  final List<Film> films;
  final bool wide;
  final VoidCallback more;
  final int? batch;
}

extension _FrontPage on StudioState {
  void _front({bool nextBatch = false}) {
    if (nextBatch) _homeBatch++;
    final oldId = nextBatch ? null : focus.elementAtOrNull(heroIndex)?.id;
    final catalog = desk.catalog;
    final directory = catalog.directoryCards(enabled: desk.enabled);
    final ids = _hasLive ? null : directory.map((m) => m.identity).toSet();
    final featured = catalog.featured.where((f) => f.browseable && (ids == null || ids.contains(f.identity)));
    final live = featured.isNotEmpty;
    final eligible = prefs.locked ? _ordinary(_Filters()..scope = '典藏') : const <Film>[];
    final imports = prefs.imports.where(_matchesGrade);
    final suggestions = <Film>[];
    final random = math.Random(_homeSeed);
    if (prefs.locked) {
      suggestions.addAll(eligible.followedBy(imports));
      suggestions.shuffle(random);
      int score(Film f) =>
          (f.backdrop.isNotEmpty ? 4 : 0) + (f.hasAudio ? 2 : 0) + (f.subtitles.isNotEmpty ? 1 : 0);
      suggestions.sort((a, b) => score(b).compareTo(score(a)));
    } else {
      void suggest(Iterable<Film> films) => suggestions.addAll(films.toList()..shuffle(random));
      suggest(featured.where((f) => f.backdrop.isNotEmpty));
      suggest(imports);
    }
    final seen = <String>{};
    suggestions.retainWhere((f) => seen.add(f.identity));
    focus = rotateRecommendations(suggestions, _homeBatch, 5).take(5).toList();
    _canChangeBatch = suggestions.length > focus.length;
    heroIndex = math.max(0, focus.indexWhere((f) => f.id == oldId));
    shelves = [];
    void shelf(
      String name,
      Iterable<Film> pool,
      bool wide,
      VoidCallback action, {
      _ShelfOrder order = _ShelfOrder.rotating,
      bool Function(Film)? prefer,
    }) {
      final size = wide ? 6 : 10;
      final batch = order == _ShelfOrder.rotating ? _homeBatch : null;
      // 片源目录异步加载，独立洗牌才不会让后面的片架跟着换片。
      var candidates = pool;
      if (order != _ShelfOrder.original) {
        final shuffled = pool.toList()..shuffle(math.Random(_homeSeed ^ name.hashCode));
        if (batch != null && shuffled.length > size) _canChangeBatch = true;
        candidates = batch == null ? shuffled : rotateRecommendations(shuffled, batch, size);
      }
      final ordered = prefer == null
          ? candidates
          : candidates.where(prefer).followedBy(candidates.where((f) => !prefer(f)));
      final films = ordered.where(_matchesGrade).take(size).toList();
      if (films.isNotEmpty) shelves.add(_Shelf(name, films, wide, action, batch));
    }

    shelf(
      '继续观看',
      prefs.history.where((v) => v.resume > 0 && v.film.browseable).map((v) => v.film),
      true,
      () => _move(PageMode.history),
      order: _ShelfOrder.original,
    );
    shelf(
      '最近上新',
      catalog.arrivals.films,
      false,
      () => _channel('最近上新'),
      order: _ShelfOrder.original,
    );
    if (!prefs.locked) {
      if (live) {
        final heroIds = focus.map((f) => f.identity).toSet();
        final primary = featured.where((f) => !heroIds.contains(f.identity));
        shelf('本期片单', primary, false, () => _channel('精选'));
        shelf(
          '新片放映',
          primary.where((f) => f.year >= DateTime.now().year - 1 && f.backdrop.isNotEmpty),
          true,
          () => _channel('精选', period: '近两年'),
        );
        shelf(
          '华语佳作',
          primary.where((f) => regionMatches(f.region, '华语')),
          false,
          () => _channel('精选', area: '华语'),
        );
      }
      shelf('片源目录', directory, false, () => _channel('片源目录'), prefer: (f) => f.poster.isNotEmpty);
    } else {
      shelf('在线影片', eligible.where((f) => f.origin == 'Community'), false, () => _channel('典藏'));
    }
    shelf(
      '电视剧',
      catalog.seriesCards(desk.enabled).take(60),
      false,
      () => _channel('电视剧'),
      order: _ShelfOrder.shuffled,
      prefer: (film) => film.poster.isNotEmpty,
    );
    shelf('本机与片单', imports, true, () => _channel('本机'), order: _ShelfOrder.original);
    if (prefs.locked) {
      final gradeName = qualityName(prefs.tier);
      shelf(
        '$gradeName 长片',
        eligible.where((f) => f.durationSeconds >= 2400),
        true,
        () => _channel('典藏', category: '长片'),
      );
      shelf(
        '$gradeName 中篇',
        eligible.where((f) => f.durationSeconds >= 900 && f.durationSeconds < 2400),
        true,
        () => _channel('典藏', category: '中篇'),
      );
      return;
    }
    if (live) {
      shelf(
        '动画长片',
        featured.where((f) => f.genres.contains('动画')),
        false,
        () => _channel('精选', genre: '动画'),
      );
    }
  }

  void _prepareHero() {
    prepare?.cancel();
    if (focus.isEmpty || !prefs.effectiveWarmup || prefs.selectedSites == null || drawerOpen) return;
    prepare = Timer(const Duration(milliseconds: 600), () {
      if (mounted && !quitting && watching == null && mode == PageMode.home && focus.isNotEmpty) {
        unawaited(desk.warm(focus[heroIndex]));
      }
    });
  }

  void _stepHero(int step) {
    if (focus.length < 2 || step == 0) return;
    change(() {
      heroIndex = (heroIndex + step) % focus.length;
      _heroDirection = step.sign;
      if (!MediaQuery.disableAnimationsOf(context)) _heroClock.forward(from: 0);
    });
    _prepareHero();
  }

  Widget _changeBatch() => FloatingActionButton.small(
    tooltip: '换一批',
    shape: CircleBorder(side: BorderSide(color: context.line)),
    backgroundColor: context.panel,
    foregroundColor: context.ink,
    hoverColor: context.ink.withValues(alpha: .10),
    onPressed: () {
      change(() => _front(nextBatch: true));
      _prepareHero();
    },
    child: const Icon(Icons.refresh_rounded, size: 21, semanticLabel: '换一批'),
  );

  Widget _home() => LayoutBuilder(
    builder: (context, box) {
      final height = (box.maxHeight * .645).clamp(425.0, 690.0);
      final top = focus.isNotEmpty || shelves.isEmpty ? 1 : 0;
      return ListView.builder(
        controller: scroll,
        padding: EdgeInsets.only(top: top == 0 ? 70 : 0),
        scrollCacheExtent: const ScrollCacheExtent.pixels(270),
        itemCount: shelves.length + top,
        itemBuilder: (context, index) {
          if (index < top) {
            if (focus.isEmpty) {
              final filtered = prefs.locked && (desk.enabled.isNotEmpty || prefs.imports.isNotEmpty);
              return Padding(
                padding: const EdgeInsets.fromLTRB(34, 118, 34, 58),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(filtered ? '没有符合画质的影片' : '还没有可浏览的影片', style: headline(32)),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 8,
                      children: [
                        if (desk.bt != null)
                          FilledButton(onPressed: () => _move(PageMode.library), child: const Text('浏览片库')),
                        TextButton(onPressed: _import, child: const Text('打开影片')),
                        TextButton(onPressed: _sites, child: const Text('选择片源')),
                        if (filtered) TextButton(onPressed: _quality, child: const Text('更换画质')),
                      ],
                    ),
                  ],
                ),
              );
            }
            final film = focus[heroIndex];
            return SizedBox(
              height: height,
              child: InkWell(
                onTap: () => _detail(film),
                child: _feature(film, box.maxWidth, height),
              ),
            );
          }
          final row = shelves[index - top];
          return _follow(
            Padding(
              padding: EdgeInsets.fromLTRB(36, 4, _canChangeBatch ? 68 : 34, 25),
              child: _ShelfView(
                key: PageStorageKey((row.name, row.batch)),
                shelf: row,
                poster: (movie) => _poster(movie, wide: row.wide),
              ),
            ),
            vertical: 16,
          );
        },
      );
    },
  );

  Widget _feature(Film film, double width, double height) {
    final title = film.title;
    final saved = prefs.saved(film);
    final small = height < 485;
    final base = context.ground;
    final action = film.personal ? '查看详情' : '选择片源';
    final lower = height * (small ? .14 : .17);
    final textWidth = (width * .33).clamp(320.0, 560.0);
    return Stack(
      fit: StackFit.expand,
      children: [
        Artwork(desk, film, wide: true, size: width.ceil(), dissolve: true),
        IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  base,
                  base.withValues(alpha: .80),
                  base.withValues(alpha: .23),
                  base.withValues(alpha: .035),
                ],
                stops: const [0, .18, .5, .84],
              ),
            ),
          ),
        ),
        // 横幅底边可能落在物理像素中间，让渐变提前变为纯底色并盖过图片边缘。
        Positioned.fill(
          bottom: -1,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    base.withValues(alpha: .62),
                    base.withValues(alpha: .02),
                    base.withValues(alpha: .08),
                    base,
                  ],
                  stops: const [0, .37, .62, .99],
                ),
              ),
            ),
          ),
        ),
        Positioned(left: 34, top: 80, child: Grades(desk.grades(film), prefs.filterTier)),
        Positioned(
          left: 37,
          bottom: lower,
          width: textWidth,
          child: _follow(
            Column(
              key: ValueKey(film.id),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (film.originalTitle.isNotEmpty && film.originalTitle != film.title)
                  Padding(
                    padding: const EdgeInsets.only(left: 1, bottom: 10),
                    child: Text(
                      film.originalTitle.toUpperCase(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'Segoe UI',
                        fontSize: small ? 11 : 12,
                        letterSpacing: 3.3,
                        fontWeight: FontWeight.w600,
                        color: context.ink,
                      ),
                    ),
                  ),
                FittedBox(
                  alignment: Alignment.centerLeft,
                  fit: BoxFit.scaleDown,
                  child: Text(title, maxLines: 1, style: headline(small ? 56 : 75, height: 1.17)),
                ),
                SizedBox(height: small ? 12 : 19),
                Text(
                  meta(film),
                  style: TextStyle(fontSize: 13, height: 1.6, color: context.ink),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                if (film.description.isNotEmpty) ...[
                  const SizedBox(height: 9),
                  Text(
                    film.description,
                    style: TextStyle(fontSize: 13, height: 1.75, color: context.ink.withValues(alpha: .91)),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
                SizedBox(height: small ? 18 : 26),
                Row(
                  children: [
                    FilledButton.icon(
                      onPressed: () => _detail(film),
                      icon: const Icon(Icons.video_library_outlined, size: 21),
                      label: Text(action),
                      style: FilledButton.styleFrom(minimumSize: const Size(133, 46)),
                    ),
                    const SizedBox(width: 16),
                    IconButton(
                      onPressed: () => _toggle(film),
                      tooltip: saved ? '移出想看' : '加入想看',
                      icon: Icon(
                        saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
                        color: saved ? context.accent : context.ink,
                      ),
                    ),
                  ],
                ),
              ],
            ),
            vertical: 12,
            horizontal: 16,
            hero: true,
          ),
        ),
        Positioned(
          bottom: small ? 8 : 38,
          right: 29,
          child: _follow(
            Row(
              children: [
                IconButton(
                  onPressed: () => _stepHero(-1),
                  tooltip: '上一部 · ←',
                  icon: const Icon(Icons.chevron_left_rounded, size: 20),
                ),
                Text(
                  '${(heroIndex + 1).toString().padLeft(2, '0')}   /   ${focus.length.toString().padLeft(2, '0')}',
                  style: const TextStyle(fontSize: 12, fontFamily: 'Segoe UI'),
                ),
                const SizedBox(width: 14),
                for (final (i, f) in focus.indexed)
                  Semantics(
                    label: f.title,
                    child: InkWell(
                      onTap: () => _stepHero(i - heroIndex),
                      child: SizedBox(
                        width: 30,
                        height: 32,
                        child: Center(
                          child: AnimatedContainer(
                            duration: MediaQuery.disableAnimationsOf(context)
                                ? Duration.zero
                                : const Duration(milliseconds: 240),
                            curve: Curves.easeOutCubic,
                            width: i == heroIndex ? 26 : 13,
                            height: 2,
                            color: i == heroIndex ? context.ink : context.ink.withValues(alpha: .45),
                          ),
                        ),
                      ),
                    ),
                  ),
                IconButton(
                  onPressed: () => _stepHero(1),
                  tooltip: '下一部 · →',
                  icon: const Icon(Icons.chevron_right_rounded, size: 20),
                ),
              ],
            ),
            vertical: 12,
          ),
        ),
      ],
    );
  }
}

class _ShelfView extends StatefulWidget {
  const _ShelfView({super.key, required this.shelf, required this.poster});
  final _Shelf shelf;
  final Widget Function(Film) poster;
  @override
  State<_ShelfView> createState() => _ShelfViewState();
}

class _ShelfViewState extends State<_ShelfView> {
  final position = ScrollController();
  bool back = false;
  @override
  void dispose() {
    position.dispose();
    super.dispose();
  }

  void page(int direction, double step) {
    final goal = (position.offset + step * direction).clamp(0.0, position.position.maxScrollExtent);
    if (direction > 0 && goal == position.offset) {
      widget.shelf.more();
    } else {
      position.animateTo(goal, duration: const Duration(milliseconds: 330), curve: Curves.easeOutCubic);
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (ctx, box) {
      final shelf = widget.shelf;
      const gap = 16.0;
      final columns = (box.maxWidth / (shelf.wide ? 290 : 181)).round().clamp(2, 11);
      final width = (box.maxWidth - (columns - 1) * gap) / columns;
      final height = width * (shelf.wide ? 9 / 16 : 1.45) + 53;
      final step = (width + gap) * columns;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: InkWell(
                    onTap: shelf.more,
                    child: Text(shelf.name, style: headline(25)),
                  ),
                ),
              ),
              if (back)
                IconButton(
                  onPressed: () => page(-1, step),
                  tooltip: '向左翻页',
                  icon: const Icon(Icons.arrow_back_rounded),
                ),
              IconButton(
                onPressed: () => page(1, step),
                tooltip: '更多',
                icon: const Icon(Icons.arrow_forward_rounded),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: height,
            child: NotificationListener<ScrollNotification>(
              onNotification: (event) {
                if ((event.metrics.pixels > 3) != back) setState(() => back = !back);
                return false;
              },
              child: ListView.separated(
                key: PageStorageKey(shelf.name),
                controller: position,
                scrollDirection: Axis.horizontal,
                itemCount: shelf.films.length,
                separatorBuilder: (ctx, i) => const SizedBox(width: gap),
                itemBuilder: (ctx, i) => SizedBox(width: width, child: widget.poster(shelf.films[i])),
              ),
            ),
          ),
        ],
      );
    },
  );
}
