part of 'studio.dart';

const _chinese = {'马路天使', '小城之春', '铁扇公主', '夜半歌声', '十字街头', '白毛女', '大路', '我这一辈子', '渔光曲', '恋爱与义务', '红侠'};

class _Shelf {
  _Shelf(this.name, this.films, this.wide, this.more);
  final String name;
  final List<Film> films;
  final bool wide;
  final VoidCallback more;
}

extension _FrontPage on StudioState {
  void _front() {
    final oldId = focus.elementAtOrNull(heroIndex)?.id;
    final catalog = desk.catalog;
    final directory = catalog.directoryCards(enabled: desk.enabled);
    final ids = _hasLive ? null : directory.map((m) => m.identity).toSet();
    final featured = catalog.featured.where((f) => f.browseable && (ids == null || ids.contains(f.identity)));
    final public = catalog.publicFilms(desk.enabled).toList();
    final classics = public.where((f) => f.origin == 'Classics');
    final foreign = catalog.browse(
      filter: const CatalogFilter(scope: '外网'),
      enabled: desk.enabled,
    );
    final releases = catalog.browse(
      filter: const CatalogFilter(scope: '外网', externalKind: '近年长片'),
      enabled: desk.enabled,
    );
    final releaseIds = releases.map((f) => f.id).toSet();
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
      suggest(public.where((f) => f.backdrop.isNotEmpty));
      suggest(foreign);
      suggest(public.where((f) => f.hasAudio && f.subtitles.isNotEmpty));
      suggest(public);
    }
    final seen = <String>{};
    focus = suggestions
        .where(
          (f) => !{'recent:world-dominion', 'recent:ia-emesis-blue'}.contains(f.id) && seen.add(f.identity),
        )
        .take(5)
        .toList();
    heroIndex = math.max(0, focus.indexWhere((f) => f.id == oldId));
    shelves = [];
    void shelf(
      String name,
      Iterable<Film> pool,
      bool wide,
      VoidCallback action, {
      bool personal = false,
      bool Function(Film)? prefer,
    }) {
      // 片源目录异步加载，独立洗牌才不会让后面的片架跟着换片。
      final candidates = personal ? pool : (pool.toList()..shuffle(math.Random(_homeSeed ^ name.hashCode)));
      final ordered = prefer == null
          ? candidates
          : candidates.where(prefer).followedBy(candidates.where((f) => !prefer(f)));
      final films = ordered.where(_matchesGrade).take(wide ? 6 : 10).toList();
      if (films.isNotEmpty) shelves.add(_Shelf(name, films, wide, action));
    }

    shelf(
      '继续观看',
      prefs.history.where((v) => v.resume > 0 && v.film.browseable).map((v) => v.film),
      true,
      () => _move(PageMode.history),
      personal: true,
    );
    shelf(
      '最近上新',
      catalog.arrivals.films,
      false,
      () => _channel('最近上新'),
      personal: true,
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
      shelf('已核实的在线影片', eligible.where((f) => f.origin == 'Community'), false, () => _channel('已核实'));
    }
    final gradeName = qualityName(prefs.tier);
    shelf(
      '近年长片 · ${prefs.locked ? gradeName : '4K / 2K'}',
      releases,
      false,
      () => _channel('外网', kind: '近年长片'),
    );
    shelf('外网 · 电影与纪录片', foreign.where((f) => !releaseIds.contains(f.id)), false, () => _channel('外网'));
    if (prefs.locked) {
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
      shelf('本机与片单', imports, true, () => _channel('本机'), personal: true);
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
    shelf(
      '华语经典',
      classics.where((f) => _chinese.contains(f.title)),
      true,
      () => _channel('典藏', category: '华语经典'),
    );
    for (final grade in [2160, 1440]) {
      final matches = classics.where((f) => f.sources.any((s) => s.tier == grade));
      shelf(
        grade == 2160 ? '4K 经典电影' : '2K 影厅',
        matches,
        true,
        () => _byGrade(grade),
        prefer: (f) => f.hasAudio && f.subtitles.isNotEmpty,
      );
    }
    shelf(
      '海外馆藏',
      classics.where((f) => !_chinese.contains(f.title)),
      true,
      () => _channel('典藏', category: '海外'),
    );
    shelf(
      '带字幕的长片',
      classics.where((f) => f.durationSeconds >= 2400 && f.subtitles.isNotEmpty),
      true,
      () => _channel('典藏', category: '随片字幕'),
    );
  }

  void _prepareHero() {
    prepare?.cancel();
    if (focus.isEmpty || !prefs.warmup || prefs.selectedSites == null || drawerOpen) return;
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

  Widget _home() => LayoutBuilder(
    builder: (context, box) {
      final height = (box.maxHeight * .645).clamp(425.0, 690.0);
      return ListView.builder(
        controller: scroll,
        scrollCacheExtent: const ScrollCacheExtent.pixels(270),
        itemCount: shelves.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            if (focus.isEmpty)
              return Padding(
                padding: const EdgeInsets.fromLTRB(34, 118, 34, 58),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('没有符合画质的影片', style: headline(32)),
                    const Hint('更换画质或开启更多片源后再试。'),
                    FilledButton(onPressed: _quality, child: const Text('更换画质')),
                  ],
                ),
              );
            final film = focus[heroIndex];
            return SizedBox(
              height: height,
              child: InkWell(
                onTap: () => _detail(film),
                child: _feature(film, box.maxWidth, height),
              ),
            );
          }
          final row = shelves[index - 1];
          return _follow(
            Padding(
              padding: const EdgeInsets.fromLTRB(36, 4, 34, 25),
              child: _ShelfView(
                key: ValueKey(row.name),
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
    final action = actionLabel(prefs.last(film));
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
                      onPressed: () => _play(Ticket(film)),
                      icon: const Icon(Icons.play_arrow_rounded, size: 22),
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
                  Tooltip(
                    message: f.title,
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
