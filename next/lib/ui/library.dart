part of 'studio.dart';

const _sheetSize = 36;
const _genres = [
  '全部类型',
  '剧情',
  '科幻',
  '喜剧',
  '动作',
  '犯罪',
  '动画',
  '悬疑',
  '爱情',
  '惊悚',
  '战争',
  '恐怖',
  '纪录',
  '历史',
  '灾难',
  '奇幻',
  '冒险',
];
const _regions = ['不限地区', '华语', '香港', '台湾', '日本', '韩国', '美国', '英国', '法国', '欧美', '印度', '其他'];
const _years = ['不限年代', '近两年', '2020 年代', '2010 年代', '2000 年代', '90 年代', '更早'];
const _tiers = ['不限画质', '4K', '2K', '1080p', '720p'];
const _order = {
  CatalogSort.recommended: '默认顺序',
  CatalogSort.newest: '较新上映',
  CatalogSort.oldest: '较早上映',
  CatalogSort.shortest: '片长由短到长',
  CatalogSort.longest: '片长由长到短',
  CatalogSort.title: '片名排序',
  CatalogSort.quality: '画质优先',
};

class _Filters {
  String scope = '全部',
      genre = _genres.first,
      area = _regions.first,
      period = _years.first,
      category = '全部',
      host = '全部外网站点',
      kind = '全部片目',
      subtitle = '不限字幕',
      query = '';
  int tier = 0, minutes = 0, page = 1, pages = 1;
  CatalogSort sort = CatalogSort.recommended;
  BtFilter get bt => BtFilter(
    query: query,
    tier: tier,
    genre: genre == _genres.first ? '' : genre,
    region: area == _regions.first ? '' : area,
    period: period == _years.first ? '' : period,
    sort: sort,
    russian: scope == '只看俄站' || scope == '俄站升级',
    upgrades: scope == '原片升级' || scope == '俄站升级',
    recent: period == '2021 年起',
  );

  void reset(bool bt) {
    if (bt) scope = '全部';
    genre = _genres.first;
    area = _regions.first;
    period = _years.first;
    category = '全部';
    host = '全部外网站点';
    kind = '全部片目';
    subtitle = '不限字幕';
    tier = minutes = 0;
    page = pages = 1;
    sort = CatalogSort.recommended;
  }
}

extension _Library on StudioState {
  bool _matchesGrade(Film film) => !prefs.locked || desk.grades(film).contains(prefs.tier);

  bool get _hasLive => desk.catalog
      .enabledRules(desk.enabled, custom: prefs.custom)
      .any((rule) => !rule.isStation && !rule.directoryOnly);
  bool get _hasDirectory => desk.catalog.directoryCards(enabled: desk.enabled).isNotEmpty;
  String get _defaultChannel => prefs.locked
      ? '典藏'
      : _hasLive
      ? '精选'
      : _hasDirectory
      ? '片源目录'
      : '典藏';

  List<String> get _channels => [
    if (_hasLive || _hasDirectory) '精选',
    if (_hasLive && !prefs.locked) '在线',
    if (_hasDirectory) '片源目录',
    '外网',
    '典藏',
    if (desk.verified.isNotEmpty || prefs.locked && prefs.remember && desk.enabled.isNotEmpty) '已核实',
    '本机',
  ];

  List<Film> _ordinary(_Filters f) {
    final active = desk.enabled;
    final scope = f.scope;
    final additions = switch (scope) {
      '在线' => online,
      '本机' => prefs.imports,
      '精选' => desk.checked?.activeFilms(withRoutes: true) ?? const <Film>[],
      _ => desk.verified,
    };
    final filter = CatalogFilter(
      scope: scope == '本机' ? '个人' : scope,
      genre: f.genre,
      region: f.area,
      period: f.period,
      sort: f.sort,
      maxMinutes: f.minutes,
      externalHost: f.host,
      externalKind: f.kind,
      subtitle: f.subtitle,
      tier: scope == '典藏' ? prefs.filterTier : 0,
    );
    final pool = desk.catalog.browse(
      filter: filter,
      additions: additions,
      enabled: active,
      observedGrades: desk.index.sampledGrades,
    );
    final indexedOnly = scope == '精选' && !_hasLive
        ? desk.catalog.directoryCards(enabled: active).map((m) => m.identity).toSet()
        : null;
    return pool.where((movie) {
      if (indexedOnly != null && movie.indexed && !indexedOnly.contains(movie.identity)) return false;
      if (!_matchesGrade(movie)) return false;
      if (scope == '外网' && f.subtitle == '英文字幕' && !movie.subtitles.any((s) => s.language.startsWith('en')))
        return false;
      if (scope != '典藏') return true;
      return switch (f.category) {
        '有声轨' => movie.hasAudio,
        '长片' => movie.durationSeconds >= 2400,
        '中篇' => movie.durationSeconds >= 900 && movie.durationSeconds < 2400,
        '海外' => movie.origin == 'Classics' && !_chinese.contains(movie.title),
        '华语经典' => movie.origin == 'Classics' && _chinese.contains(movie.title),
        '随片字幕' => movie.subtitles.isNotEmpty,
        _ => true,
      };
    }).toList();
  }

  void _refresh() {
    expiry?.cancel();
    final next = desk.nextExpiry;
    if (next != null && watching == null) {
      expiry = Timer(next.difference(DateTime.now()), () => change(_refresh));
    }
    switch (mode) {
      case PageMode.home:
        _front();
      case PageMode.library:
        if (!_channels.contains(normal.scope)) {
          normal.reset(false);
          normal.scope = _defaultChannel;
        }
        movies = _ordinary(normal);
        if (normal.scope != '在线') {
          normal.pages = normal.scope == '本机' ? 1 : math.max(1, (movies.length / _sheetSize).ceil());
          normal.page = normal.page.clamp(1, normal.pages);
        }
      case PageMode.bt:
        titles = desk.bt?.browse(torrents!.bt) ?? [];
      case PageMode.saved:
        movies = prefs.watchlist.where(_matchesGrade).toList();
      case PageMode.history:
        movies = prefs.history.map((v) => v.film).where(_matchesGrade).toList();
      case PageMode.frames:
        break;
      case PageMode.search:
        final selected = searchIndex < 0 ? null : movies.elementAtOrNull(searchIndex)?.identity;
        final local = desk.catalog.search(
          term,
          additions: [
            ...desk.verified,
            ...prefs.imports,
            ...prefs.watchlist,
            ...prefs.history.map((v) => v.film),
          ],
          enabled: desk.enabled,
          limit: 500,
        );
        final available = _hasLive || _hasDirectory;
        movies = mergeFilms([
          ...online,
          ...local.where((f) => !f.indexed || available),
        ], query: term).where(_matchesGrade).toList();
        if (selected != null) searchIndex = movies.indexWhere((f) => f.identity == selected);
    }
  }

  Future<void> _loadBt() async {
    change(() => thinking = true);
    try {
      await desk.torrents();
      if (inBt) change(_refresh);
    } catch (e) {
      if (inBt) change(() => problem = errorText(e));
    } finally {
      if (inBt) change(() => thinking = false);
    }
  }

  void _channel(String scope, {String? area, String? genre, String? category, String? period, String? kind}) {
    normal.reset(false);
    normal.scope = scope;
    if (area != null) normal.area = area;
    if (genre != null) normal.genre = genre;
    if (category != null) normal.category = category;
    if (period != null) normal.period = period;
    if (kind != null) normal.kind = kind;
    _move(PageMode.library, reset: true);
  }

  void _submit(String value, {bool immediate = false, bool activate = false}) {
    final text = value.trim();
    debounce?.cancel();
    if (!immediate && !inBt) {
      submittedEpoch = null;
      if (searching) _cancelBrowsing();
    }
    if (text.isEmpty) {
      if (searching) {
        _move(previous.isEmpty ? PageMode.home : previous.removeLast(), back: true);
        searchFocus.requestFocus();
        return;
      }
      if (inBt) {
        change(() {
          torrents!.query = '';
          searchIndex = -1;
          _refresh();
        });
        _position(0);
      }
      return;
    }
    if (!isSearchTerm(text)) {
      if (immediate) {
        if (looksLikeBtInput(text) || webUri(text) != null || isLocalPath(text)) {
          unawaited(open(text));
        } else {
          tell('请输入电影、导演、年份或视频地址。');
        }
      }
      return;
    }
    if (immediate) {
      prefs.query(text);
      save();
      if (activate && searchIndex >= 0 && text == (inBt ? torrents!.query : term)) {
        _activate(searchIndex);
        return;
      }
    }

    void run() {
      if (inBt) {
        change(() {
          torrents!.query = text;
          searchIndex = -1;
          _refresh();
        });
        _position(0);
        return;
      }
      _cancelBrowsing();
      if (!searching) {
        if (scroll.hasClients) positions[mode] = scroll.offset;
        previous.add(mode);
      }
      change(() {
        mode = PageMode.search;
        term = text;
        expanded = notice = problem = '';
        searchIndex = -1;
        online = [];
        _refresh();
      });
      _position(0);
      if (immediate) _requestSearch();
    }

    if (immediate) {
      run();
    } else {
      debounce = Timer(const Duration(milliseconds: 145), run);
    }
  }

  void _requestSearch() {
    final epoch = desk.index.epoch;
    submittedEpoch = epoch;
    if (desk.enabled.isEmpty) return;
    final stamp = ++_revision;
    var responded = 0;
    final failures = <String>[];
    change(() => thinking = true);
    _searching = desk.catalog
        .searchOnline(
          term,
          enabled: desk.enabled,
          custom: prefs.custom,
          useArchive: prefs.archive,
          targetHeight: prefs.filterTier,
        )
        .listen(
          (result) {
            if (stamp != _revision) return;
            if (result.issue != null) failures.add('${result.name}：${result.issue}');
            if (result.done) responded++;
            final found = result.film;
            change(() {
              if (found != null) {
                desk.index.remember(found, epoch: epoch);
                online = mergeFilms([found, ...online], query: term);
                _refresh();
              }
              notice = '已查 $responded 站 · 在线 ${online.length} 部';
            });
          },
          onError: (Object e) {
            if (stamp == _revision) change(() => problem = errorText(e));
          },
          onDone: () {
            if (stamp == _revision)
              change(() {
                thinking = false;
                if (failures.isNotEmpty) problem = '${failures.length} 站未返回 · ${failures.first}';
              });
          },
        );
  }

  void _feed() {
    _feeding?.cancel();
    final stamp = ++_revision;
    change(() {
      online = [];
      movies = [];
      notice = problem = '';
      thinking = true;
      normal.pages = normal.page;
    });
    final failed = <String>[];
    _feeding = desk.catalog
        .feed(
          normal.genre == _genres.first ? '综合' : normal.genre,
          normal.page,
          enabled: desk.enabled,
          custom: prefs.custom,
        )
        .listen(
          (page) {
            if (stamp != _revision) return;
            if (page.issue != null) failed.add('${page.provider}：${page.issue}');
            change(() {
              normal.pages = math.max(normal.pages, page.pages.clamp(1, 100000));
              online = mergeFilms([...online, ...page.films]);
              _refresh();
            });
          },
          onError: (Object e) {
            if (stamp == _revision) change(() => problem = errorText(e));
          },
          onDone: () {
            if (stamp == _revision)
              change(() {
                thinking = false;
                if (failed.isNotEmpty) problem = '${failed.length} 站未返回 · ${failed.first}';
              });
          },
        );
  }

  void _activate(int index) {
    if (inBt) {
      final title = titles.elementAtOrNull(index);
      if (title != null) _versions(title.film, title: title);
    } else {
      final movie = movies.elementAtOrNull(index);
      if (movie != null) _play(Ticket(movie));
    }
  }

  Widget _searchBox() => Focus(
    onKeyEvent: (node, event) {
      final key = event.logicalKey;
      if (event is KeyUpEvent ||
          !(inBt || searching) ||
          key != LogicalKeyboardKey.arrowDown && key != LogicalKeyboardKey.arrowUp)
        return KeyEventResult.ignored;
      final count = inBt ? titles.length : movies.length;
      if (count == 0) return KeyEventResult.ignored;
      change(
        () =>
            searchIndex = (searchIndex + (key == LogicalKeyboardKey.arrowDown ? 1 : -1)).clamp(0, count - 1),
      );
      if (scroll.hasClients) {
        final position = scroll.position;
        final top = (searchIndex ~/ grid.columns) * grid.stride;
        final bottom = top + grid.stride - 18;
        if (top < position.pixels) {
          scroll.jumpTo(top);
        } else if (bottom > position.pixels + position.viewportDimension) {
          scroll.jumpTo(math.min(position.maxScrollExtent, bottom - position.viewportDimension));
        }
      }
      return KeyEventResult.handled;
    },
    child: TextField(
      controller: search,
      focusNode: searchFocus,
      style: const TextStyle(fontSize: 14),
      textInputAction: TextInputAction.search,
      onChanged: (text) => _submit(text),
      onSubmitted: (text) => _submit(text, immediate: true, activate: true),
      decoration: InputDecoration(
        hintText: inBt ? '在 BT 片库搜索片名、原名、年份或 IMDb' : '搜索电影、导演或视频链接',
        fillColor: context.panel.withValues(alpha: .91),
        prefixIcon: IconButton(
          style: const ButtonStyle(overlayColor: WidgetStatePropertyAll(Colors.transparent)),
          onPressed: () {
            if (search.text.trim().isEmpty) {
              searchFocus.requestFocus();
            } else {
              _submit(search.text, immediate: true);
            }
          },
          tooltip: '搜索 · Enter',
          icon: const Icon(Icons.search_rounded, size: 21),
        ),
        suffixIcon: ValueListenableBuilder(
          valueListenable: search,
          builder: (ctx, value, child) {
            if (value.text.isNotEmpty)
              return IconButton(
                onPressed: () {
                  search.clear();
                  _submit('');
                  searchFocus.requestFocus();
                },
                tooltip: '清空搜索',
                icon: const Icon(Icons.close_rounded, size: 17),
              );
            return IconButton(
              onPressed: _queries,
              tooltip: '搜索记录 · /',
              icon: Text('/', style: TextStyle(color: context.muted)),
            );
          },
        ),
      ),
    ),
  );

  void _filter(String label, String pick) {
    final f = inBt ? torrents! : normal;
    final wasLive = !inBt && normal.scope == '在线';
    final reloadPage = f.page != 1 || label == '类型' || label == '清除';
    change(() {
      expanded = '';
      switch (label) {
        case '范围':
          if (!inBt) f.reset(false);
          f.scope = pick;
        case '类型':
          f.genre = pick;
        case '地区':
          f.area = pick;
        case '年份':
          f.period = pick;
        case '分类':
          f.category = pick;
        case '字幕':
          f.subtitle = pick;
        case '站点':
          f.host = pick;
        case '片目':
          f.kind = pick;
        case '时长':
          f.minutes = pick == '不限时长' ? 0 : int.parse(pick.split(' ').first);
        case '画质':
          if (inBt) {
            f.tier = btTier(pick);
          } else {
            prefs.tier = pick == _tiers.first ? 1080 : btTier(pick);
            prefs.qualityPicked = pick != _tiers.first;
            save();
          }
        case '排序':
          f.sort = _order.keys.firstWhere((sort) => _order[sort] == pick);
        case '清除':
          f.reset(inBt);
          if (!inBt && prefs.locked) {
            prefs.qualityPicked = false;
            prefs.tier = 1080;
            save();
          }
      }
      f.page = 1;
      _refresh();
    });
    _position(0);
    if (!inBt && normal.scope == '在线' && (!wasLive || reloadPage)) {
      _feed();
    } else if (wasLive && normal.scope != '在线') {
      _cancelBrowsing();
      notice = problem = '';
    }
  }

  Widget _filters() {
    final f = inBt ? torrents! : normal;
    final grade = inBt ? f.tier : prefs.filterTier;
    final entries = <String, (String, List<String>)>{
      '范围': (f.scope, inBt ? ['全部', '原片升级', '只看俄站', '俄站升级'] : _channels),
      if (f.scope == '典藏') '分类': (f.category, ['全部', '海外', '有声轨', '长片', '华语经典', '中篇', '随片字幕']),
      if (f.scope == '外网') ...{
        '片目': (f.kind, ['全部片目', '近年长片', '近年纪录片', '重制版', '舞台实录']),
        '站点': (f.host, ['全部外网站点', '互联网档案馆', '维基共享资源', 'NASA', 'Dropbox', 'Vimeo']),
        '字幕': (f.subtitle, ['不限字幕', '有字幕', '英文字幕', '中文字幕']),
      },
      '类型': (f.genre, _genres),
      '地区': (f.area, _regions),
      '年份': (f.period, [..._years, if (inBt) '2021 年起']),
      if (!inBt)
        '时长': (
          f.minutes == 0 ? '不限时长' : '${f.minutes} 分钟内',
          ['不限时长', '60 分钟内', '90 分钟内', '120 分钟内', '150 分钟内'],
        ),
      '画质': (grade == 0 ? _tiers.first : qualityName(grade), _tiers),
      '排序': (_order[f.sort]!, _order.values.toList()),
    };
    final showing = entries[expanded];
    final active = entries.entries.any(
      (entry) => (inBt || entry.key != '范围') && entry.value.$1 != entry.value.$2.first,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 7,
          runSpacing: 6,
          children: [
            for (final entry in entries.entries)
              Tooltip(
                message: entry.key,
                child: TextButton(
                  onPressed: () => change(() => expanded = expanded == entry.key ? '' : entry.key),
                  style: TextButton.styleFrom(
                    backgroundColor: Colors.transparent,
                    foregroundColor: expanded == entry.key || entry.value.$1 != entry.value.$2.first
                        ? context.accent
                        : context.ink,
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(entry.key, style: TextStyle(color: context.muted, fontSize: 12)),
                      const SizedBox(width: 8),
                      Text(
                        entry.value.$1,
                        style: TextStyle(
                          fontWeight: expanded == entry.key || entry.value.$1 != entry.value.$2.first
                              ? FontWeight.w600
                              : FontWeight.normal,
                        ),
                      ),
                      const SizedBox(width: 7),
                      AnimatedRotation(
                        turns: expanded == entry.key ? .5 : 0,
                        duration: const Duration(milliseconds: 210),
                        curve: Curves.easeOutCubic,
                        child: const Icon(Icons.expand_more, size: 15),
                      ),
                    ],
                  ),
                ),
              ),
            TextButton(
              onPressed: active ? () => _filter('清除', '') : null,
              style: TextButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                minimumSize: const Size(62, 32),
                foregroundColor: context.muted,
              ),
              child: const Text('清除筛选'),
            ),
          ],
        ),
        if (showing != null)
          TweenAnimationBuilder<double>(
            key: ValueKey(expanded),
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 205),
            curve: Curves.easeOutCubic,
            tween: Tween(begin: 0, end: 1),
            builder: (context, progress, child) => Transform.translate(
              offset: Offset(0, -10 * (1 - progress)),
              child: Opacity(opacity: .62 + .38 * progress, child: child),
            ),
            child: Padding(
              padding: const EdgeInsets.only(top: 9),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final pick in showing.$2)
                    TextButton(
                      onPressed: () {
                        if (pick == showing.$1) {
                          change(() => expanded = '');
                        } else {
                          _filter(expanded, pick);
                        }
                      },
                      style: TextButton.styleFrom(
                        backgroundColor: Colors.transparent,
                        foregroundColor: pick == showing.$1 ? context.accent : context.muted,
                        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
                        minimumSize: const Size(0, 32),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        textStyle: TextStyle(
                          fontFamily: bodyFont,
                          fontSize: 13,
                          fontWeight: pick == showing.$1 ? FontWeight.w600 : FontWeight.normal,
                        ),
                      ),
                      child: Text(pick),
                    ),
                  if (!inBt && expanded == '画质')
                    TextButton.icon(
                      onPressed: _quality,
                      icon: const Icon(Icons.hd_outlined, size: 18),
                      label: const Text('画质设置'),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _poster(Film film, {bool wide = false, BtTitle? title}) {
    final last = prefs.last(film);
    final label = mode == PageMode.history && last != null
        ? sentence([last.finished ? '已看完' : '看到 ${clockText(last.position)}', briefDate(last.updated)])
        : title != null
        ? [
            '${title.year}',
            if (title.minutes > 0) '${title.minutes} 分钟',
            title.providers.join(' / '),
          ].join(' · ')
        : '';
    return Poster(
      desk,
      film,
      key: ValueKey(film.id),
      wide: wide,
      bt: title,
      canWarm: !searching || submittedEpoch != null,
      label: label,
      selected: inBt ? torrents!.tier : prefs.filterTier,
      play: () => title == null ? _play(Ticket(film)) : _versions(film, title: title),
      details: () => _detail(film),
      remove: switch (mode) {
        PageMode.saved => () => _toggle(film),
        PageMode.history => () => _removeHistory(film),
        PageMode.library when normal.scope == '本机' => () => _removeImport(film),
        _ => null,
      },
    );
  }

  Widget _libraryTabs() {
    final width = _tabWidth;
    Widget tab(String label, PageMode page) {
      final selected = inBt == (page == PageMode.bt);
      return SizedBox(
        width: width,
        child: Semantics(
          selected: selected,
          child: TextButton(
            onPressed: () => _move(page),
            style: TextButton.styleFrom(
              overlayColor: Colors.transparent,
              textStyle: const TextStyle(fontFamily: bodyFont, fontSize: 17, fontWeight: FontWeight.w600),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              minimumSize: const Size(0, 40),
              padding: const EdgeInsets.symmetric(vertical: 7),
            ),
            child: Text(label),
          ),
        ),
      );
    }

    return _libraryMotion.track(
      context,
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          tab('普通片库', PageMode.library),
          const SizedBox(width: _tabGap),
          tab('BT 片库', PageMode.bt),
        ],
      ),
    );
  }

  Widget _header(int count) {
    final title = switch (mode) {
      PageMode.search => '“$term”',
      PageMode.saved => '想看',
      PageMode.history || PageMode.frames => '历史',
      _ => '片库',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            if (_showLibraryTabs)
              _libraryTabs()
            else if (inHistory)
              Text(title, style: headline(28))
            else
              Flexible(
                child: Text(title, style: headline(28), maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            if (inHistory) ...[
              const SizedBox(width: 24),
              Pill('观看记录', !frames, () => _move(PageMode.history, back: true)),
              const SizedBox(width: 6),
              Pill('我的留影', frames, () => _move(PageMode.frames, back: true)),
              IconButton(
                onPressed: (frames ? prefs.frames.isEmpty : prefs.history.isEmpty) ? null : _clearHistory,
                tooltip: frames ? '清空留影标记' : '清空观看记录',
                icon: const Icon(Icons.delete_outline_rounded),
              ),
            ],
            if (!browsing) ...[
              const SizedBox(width: 14),
              Text('$count ${frames ? '张' : '部'}', style: TextStyle(color: context.muted, fontSize: 13)),
            ],
            const Spacer(),
            if (thinking)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 12),
                child: SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              ),
            if (searching) ...[
              TextButton(
                onPressed: () {
                  searchIndex = -1;
                  _submit(search.text, immediate: true);
                },
                child: Text(submittedEpoch == null ? '搜索片源' : '重新搜索'),
              ),
              TextButton(onPressed: _sites, child: const Text('选择片源')),
              TextButton(
                onPressed: () {
                  _move(PageMode.bt);
                  search.text = term;
                  _submit(term);
                },
                child: const Text('BT 大片'),
              ),
            ],
            if (mode == PageMode.saved)
              TextButton.icon(
                onPressed: _random,
                icon: const Icon(Icons.shuffle_rounded),
                label: const Text('随机放映'),
              ),
            if (browsing)
              TextButton(
                onPressed: () => showVerification(context, desk).then((_) => change(_refresh)),
                style: TextButton.styleFrom(foregroundColor: context.muted),
                child: const Text('核验 BT 片源'),
              ),
            if (!browsing && !frames)
              TextButton.icon(
                onPressed: _quality,
                icon: const Icon(Icons.hd_outlined, size: 18),
                label: Text(prefs.locked ? qualityName(prefs.tier) : '画质'),
              ),
          ],
        ),
        if (browsing) ...[const SizedBox(height: 9), _follow(_filters(), horizontal: 12)],
        if (notice.isNotEmpty || problem.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              sentence([notice, problem]),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: problem.isEmpty ? context.muted : context.accent, fontSize: 12),
            ),
          ),
        SizedBox(height: browsing ? 10 : 18),
      ],
    );
  }

  Widget _empty() {
    final unavailable =
        searching ||
        mode == PageMode.library && {'精选', '在线', '片源目录'}.contains(normal.scope) && desk.enabled.isEmpty;
    final message = switch (mode) {
      PageMode.saved => prefs.watchlist.isEmpty ? '还没有想看的电影' : '想看中没有符合当前画质的影片',
      PageMode.history => prefs.history.isEmpty ? '还没有观看记录' : '没有符合当前画质的观看记录',
      PageMode.frames => '播放中按 S，留下第一张画面',
      PageMode.library when normal.scope == '本机' => '打开视频或导入片单',
      PageMode.library when normal.scope == '已核实' => '在搜索和播放时核实的在线版本会出现在这里',
      _ => thinking ? '正在查找影片…' : '没有匹配的影片',
    };
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            inBt ? Icons.movie_filter_outlined : Icons.local_movies_outlined,
            color: context.muted,
            size: 35,
          ),
          const SizedBox(height: 14),
          Text(message, style: headline(23)),
          const SizedBox(height: 18),
          if (!thinking)
            Wrap(
              spacing: 8,
              children: [
                if (prefs.locked && !inBt && !frames)
                  TextButton(onPressed: _quality, child: const Text('更换画质')),
                if (unavailable) TextButton(onPressed: _sites, child: const Text('选择片源')),
                if (inBt)
                  TextButton(
                    onPressed: () => _versions(null, query: search.text),
                    child: const Text('按原名在线查找'),
                  ),
                if (mode == PageMode.saved)
                  TextButton(onPressed: () => _move(PageMode.library), child: const Text('浏览片库')),
                TextButton(onPressed: _import, child: const Text('打开影片')),
              ],
            ),
        ],
      ),
    );
  }

  void _turnPage(int page) {
    if (mode != PageMode.library || page == normal.page || page < 1 || page > normal.pages) return;
    _pageDirection = (page - normal.page).sign;
    if (!MediaQuery.disableAnimationsOf(context)) _pageClock.forward(from: 0);
    change(() => normal.page = page);
    if (normal.scope == '在线') _feed();
    _position(0);
  }

  Widget _libraryPager() => _Pages(
    normal.page,
    normal.pages,
    _turnPage,
    busy: thinking,
    mixed: normal.scope == '在线' && normal.genre == _genres.first,
  );

  Widget _summary(int count) {
    final live = normal.scope == '在线';
    final label = live
        ? online.length == count
              ? '本页 $count 部'
              : '本页 ${online.length} 部中有 $count 部符合筛选'
        : normal.scope == '典藏'
        ? '随附及已核验电影    $count 部'
        : '$count 部电影';
    return Padding(
      padding: const EdgeInsets.fromLTRB(1, 3, 16, 16),
      child: Row(
        children: [
          Expanded(
            child: Text(label, style: TextStyle(color: context.muted, fontSize: 13)),
          ),
          if (normal.scope != '本机') _libraryPager(),
        ],
      ),
    );
  }

  // These lists scroll continuously. Keep quick navigation out of the poster wall.
  Widget _continuousNavigation(int count, int columns, double stride) {
    final pages = (count / (columns * 5)).ceil();
    final step = stride * 5;
    int current() {
      final position = scroll.positions.lastOrNull;
      if (position == null || !position.hasContentDimensions) return 1;
      if (position.maxScrollExtent > 0 && position.extentAfter < .5) return pages;
      return ((position.pixels + .5) ~/ step + 1).clamp(1, pages);
    }

    void jump(int page) {
      if (!scroll.hasClients || page == current()) return;
      scroll.jumpTo(math.min((page - 1) * step, scroll.position.maxScrollExtent));
    }

    if (!inBt) {
      if (pages < 2) return const SizedBox.shrink();
      return AnimatedBuilder(animation: scroll, builder: (ctx, child) => _Pages(current(), pages, jump));
    }
    final label = Text('$count 部电影', style: TextStyle(color: context.muted, fontSize: 13));
    return Padding(
      padding: const EdgeInsets.fromLTRB(1, 3, 16, 16),
      child: SizedBox(
        height: 32,
        child: Row(
          children: [
            if (pages > 1)
              Tooltip(
                message: '跳转页码',
                child: TextButton(
                  onPressed: () => _showPagePicker(context, current(), pages, jump),
                  style: TextButton.styleFrom(padding: EdgeInsets.zero),
                  child: label,
                ),
              )
            else
              label,
            const Spacer(),
            if (torrents!.query.isNotEmpty)
              TextButton(
                onPressed: () => _versions(null, query: search.text),
                child: const Text('查找版本'),
              ),
          ],
        ),
      ),
    );
  }

  Widget _grid() {
    final count = frames
        ? prefs.frames.length
        : inBt
        ? titles.length
        : movies.length;
    final library = mode == PageMode.library;
    final paged = library && normal.scope != '在线' && normal.scope != '本机';
    final start = paged ? (normal.page - 1) * _sheetSize : 0;
    final shown = paged ? math.min(_sheetSize, count - start) : count;
    final wide =
        inHistory ||
        library &&
            (normal.scope == '本机' ||
                normal.scope == '典藏' && const {'华语经典', '长片'}.contains(normal.category)) ||
        !inBt &&
            !frames &&
            shown > 0 &&
            movies.skip(start).take(shown).every((movie) => movie.origin == 'Classics');
    return Padding(
      padding: const EdgeInsets.fromLTRB(31, 9, 24, 12),
      child: LayoutBuilder(
        builder: (ctx, box) {
          final columns = wide ? (box.maxWidth ~/ 288).clamp(2, 6) : (box.maxWidth ~/ 190).clamp(4, 10);
          final width = (box.maxWidth - 16 - (columns - 1) * 16) / columns;
          final height = width * (wide ? 9 / 16 : 1.4) + 54;
          final stride = height + 23;
          grid = (columns: columns, stride: stride);
          final cards = CustomScrollView(
            key: PageStorageKey(mode),
            controller: scroll,
            scrollCacheExtent: const ScrollCacheExtent.pixels(350),
            slivers: [
              if (library) SliverToBoxAdapter(child: _summary(count)),
              if (shown == 0)
                SliverFillRemaining(hasScrollBody: false, child: _empty())
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(0, 2, 16, 24),
                  sliver: SliverGrid.builder(
                    itemCount: shown,
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: columns,
                      mainAxisSpacing: 23,
                      crossAxisSpacing: 16,
                      mainAxisExtent: height,
                    ),
                    itemBuilder: (ctx, index) {
                      if (frames) return _frameCard(prefs.frames[index]);
                      final title = inBt ? titles[index] : null;
                      final card = _poster(title?.film ?? movies[start + index], title: title, wide: wide);
                      if (index != searchIndex) return card;
                      return DecoratedBox(
                        decoration: BoxDecoration(border: Border.all(color: context.accent, width: 2)),
                        child: card,
                      );
                    },
                  ),
                ),
              if (library && normal.scope != '本机' && shown >= 12)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(0, 6, 16, 36),
                    child: Center(child: _libraryPager()),
                  ),
                ),
            ],
          );
          return Column(
            children: [
              _follow(_header(count), vertical: 10),
              if (inBt) _follow(_continuousNavigation(count, columns, stride), horizontal: 22, vertical: 16),
              Expanded(
                child: Scrollbar(
                  controller: scroll,
                  child: ScrollConfiguration(
                    behavior: ScrollConfiguration.of(ctx).copyWith(scrollbars: false),
                    child: ClipRect(child: _follow(cards, vertical: 16, horizontal: 22, page: library)),
                  ),
                ),
              ),
              if (!browsing) _continuousNavigation(count, columns, stride),
            ],
          );
        },
      ),
    );
  }
}

class _Pages extends StatelessWidget {
  const _Pages(this.page, this.total, this.jump, {this.busy = false, this.mixed = false});
  final int page, total;
  final bool busy, mixed;
  final ValueChanged<int> jump;

  @override
  Widget build(BuildContext context) {
    Widget arrow(IconData icon, String tooltip, VoidCallback? action) => IconButton(
      onPressed: action,
      tooltip: tooltip,
      style: IconButton.styleFrom(
        minimumSize: const Size.square(32),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: Icon(icon, size: 18),
    );

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        arrow(Icons.chevron_left_rounded, '上一页', page > 1 ? () => jump(page - 1) : null),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Tooltip(
            message: '跳转页码',
            child: TextButton(
              onPressed: !busy && total > 1
                  ? () => _showPagePicker(context, page, total, jump, mixed: mixed)
                  : null,
              style: TextButton.styleFrom(
                foregroundColor: context.muted,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(mixed ? '第 $page 页' : '$page   /   $total', semanticsLabel: '跳转页码，当前第 $page 页'),
            ),
          ),
        ),
        arrow(Icons.chevron_right_rounded, '下一页', !busy && page < total ? () => jump(page + 1) : null),
      ],
    );
  }
}

Future<void> _showPagePicker(
  BuildContext context,
  int page,
  int total,
  ValueChanged<int> jump, {
  bool mixed = false,
}) async {
  final selected = await centeredPanel<int>(
    context,
    (ctx) => SizedBox(height: 290, child: _PagePicker(page, total, mixed)),
  );
  if (selected != null && selected != page && context.mounted) jump(selected);
}

class _PagePicker extends StatefulWidget {
  const _PagePicker(this.page, this.total, this.mixed);
  final int page, total;
  final bool mixed;
  @override
  State<_PagePicker> createState() => _PagePickerState();
}

class _PagePickerState extends State<_PagePicker> {
  late final input = TextEditingController(text: '${widget.page}')
    ..selection = TextSelection(baseOffset: 0, extentOffset: '${widget.page}'.length);
  String? issue;

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  void submit() {
    final n = int.tryParse(input.text);
    if (n == null || n < 1 || n > widget.total) {
      setState(() => issue = '请输入 1 到 ${widget.total} 之间的页码。');
    } else {
      Navigator.pop(context, n);
    }
  }

  @override
  Widget build(BuildContext context) => Panel.list('跳到哪一页？', [
    const SizedBox(height: 6),
    Hint('可输入 1 到 ${widget.total}，当前是第 ${widget.page} 页'),
    const SizedBox(height: 8),
    TextField(
      autofocus: true,
      controller: input,
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
      decoration: InputDecoration(errorText: issue),
      onChanged: (_) {
        if (issue != null) setState(() => issue = null);
      },
      onSubmitted: (_) => submit(),
    ),
    const SizedBox(height: 18),
    Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        FilledButton(onPressed: submit, child: const Text('跳转')),
        TextButton(onPressed: () => Navigator.pop(context, 1), child: const Text('第一页')),
        if (!widget.mixed)
          TextButton(onPressed: () => Navigator.pop(context, widget.total), child: const Text('最后一页')),
      ],
    ),
  ]);
}
