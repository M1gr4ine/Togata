part of 'studio.dart';

extension StudioActions on StudioState {
  Future<void> addFiles(List<String> files) async {
    try {
      final movies = files.where(isMoviePath).take(2000).toSet().map(importMovie).toList();
      if (movies.isEmpty) throw const FormatException('请选择本机电影文件。');
      await _addMovies(movies);
    } catch (e) {
      report(e);
    }
  }

  Future<void> _addMovies(List<Film> list) async {
    final ids = list.map((movie) => movie.id).toSet();
    prefs.imports.removeWhere((f) => ids.contains(f.id));
    prefs.imports.insertAll(0, list);
    await prefs.save();
    if (watching != null) await _leave();
    if (!mounted || quitting) return;
    _channel('本机', fromHome: false);
    tell('已导入 ${list.length} 部影片');
  }

  Future<void> open(String raw) async {
    final text = raw.trim();
    final value = RegExp(r'^"(.+)"$').firstMatch(text)?[1] ?? text;
    try {
      final ext = p.extension(value).toLowerCase();
      if (looksLikeBtInput(value)) {
        await _versions(null, query: value);
        return;
      }
      if (isLocalPath(value) && {'.srt', '.ass', '.ssa', '.vtt'}.contains(ext)) {
        final player = playerKey.currentState;
        if (player == null) {
          tell('先播放影片，再拖入字幕。');
        } else {
          _popSheets();
          await player.addSubtitle(value);
        }
        return;
      }
      if (value.startsWith('[') ||
          value.startsWith('{') ||
          value.startsWith('#EXT') ||
          value.contains('\n') ||
          isLocalPath(value) && {'.m3u', '.json', '.m3u8', '.txt'}.contains(ext)) {
        String text = value;
        if (isLocalPath(value)) {
          final file = File(value);
          if (await file.length() > 4000000) throw const FormatException('片单文件超过 4 MB。');
          text = await file.readAsString();
        }
        final json = text.trimLeft().startsWith('{') || text.trimLeft().startsWith('[')
            ? jsonDecode(text)
            : null;
        if (json is JsonMap ||
            json is List &&
                json.any(
                  (row) =>
                      row is JsonMap &&
                      (row.containsKey('api') || row.containsKey('name') && !row.containsKey('title')),
                )) {
          final rules = importRules(text);
          if (rules.isEmpty) throw const FormatException('没有可用的 HTTPS 片源。');
          if (!desk.loaded) await desk.load();
          final known = {
            for (final r in [...desk.catalog.rules, ...prefs.custom]) r.id,
          };
          final added = rules.where((r) => known.add(r.id)).toList();
          if (added.isEmpty) throw const FormatException('这些片源已经在列表里了。');
          await _sites(additions: added);
          return;
        }
        final list = importPlaylist(text, basePath: isLocalPath(value) ? p.dirname(value) : null);
        if (list.isEmpty) throw const FormatException('没找到可以播放的视频。请检查片单里的地址。');
        await _addMovies(list);
        return;
      }
      final movie = importMovie(value);
      await _play(Ticket(movie));
    } catch (e) {
      report(e);
    }
  }

  Future<void> _openSeries(Film series, {bool details = false, bool fromWatchlist = false}) async {
    final catalog = desk.catalog;
    if (!catalog.sitesIndexed) {
      final page = mode;
      try {
        await desk.indexSites();
      } catch (e) {
        if (mounted && !quitting) report(e);
        return;
      }
      if (!mounted || quitting || mode != page || drawerOpen || watching != null) return;
    }
    var onlineEpisodes = catalog.episodesOf(series, enabled: desk.enabled);
    late final btEpisodes = catalog.btEpisodesOf(series);
    var bt = fromWatchlist || mode == PageMode.saved ? prefs.savedFromBt(series) : onlineEpisodes.isEmpty;
    final episode = await sideSheet<Film>(
      context,
      (_) => StatefulBuilder(
        builder: (ctx, set) => Panel(
          bt ? 'BT 选集' : '电视剧选集',
          header: Padding(
            padding: const EdgeInsets.fromLTRB(30, 0, 30, 14),
            child: SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('在线播放'), icon: Icon(Icons.play_arrow_rounded)),
                ButtonSegment(value: true, label: Text('BT 片源'), icon: Icon(Icons.video_library_outlined)),
              ],
              expandedInsets: EdgeInsets.zero,
              selected: {bt},
              onSelectionChanged: (selection) => set(() => bt = selection.single),
            ),
          ),
          body: EpisodePicker.desktop(
            series,
            onlineEpisodes,
            prefs,
            key: ValueKey(desk.index.epoch),
            btEpisodes: bt ? btEpisodes : null,
            poster: Artwork(desk, series, size: 160),
            ratings: catalog.ratings,
            toggle: () => _toggle(series, btSeries: bt),
            refresh: bt ? null : () => catalog.refreshEpisodes(series, enabled: desk.enabled),
            chooseSites: () async {
              await _sites();
              if (ctx.mounted) set(() => onlineEpisodes = catalog.episodesOf(series, enabled: desk.enabled));
            },
          ),
        ),
      ),
    );
    if (!mounted || quitting || episode == null) return;
    if (bt) {
      await _versions(episode);
    } else if (details) {
      await _detail(episode);
    } else {
      await _play(Ticket(episode), onlineOnly: true);
    }
  }

  Future<void> _play(Ticket ticket, {bool onlineOnly = false}) async {
    try {
      final movie = ticket.film;
      if (movie.isSeries) return await _openSeries(movie);
      // Explicit online playback still resumes by time, never by a saved BT route.
      final history = onlineOnly ? null : await desk.historyTicket(ticket);
      if (!mounted || quitting) return;
      if (history != null) {
        final resumed = history.ticket;
        if (resumed == null) {
          if (history.bt) {
            final choose = await confirm(
              context,
              '上次播放的 BT 版本不可用',
              '原版本未找到或已失效。请选择 BT 版本，不会自动切换到普通片源。',
              '选择 BT 版本',
            );
            if (choose && mounted) {
              final film = history.film;
              await _versions(film, title: film.isEpisode ? null : desk.bookmark(film));
            }
          } else {
            tell('上次播放的线路不可用，请在影片详情中手动选择版本。');
          }
          return;
        }
        ticket = resumed;
      }
      if (!onlineOnly && history == null && !ticket.torrent && movie.id.startsWith('bt-')) {
        if (movie.id.startsWith('bt-file:')) {
          desktop.pick();
          return;
        }
        if (movie.id.startsWith('bt-magnet:')) {
          final magnet = btMagnetFromId(movie.id);
          if (magnet == null) throw const FormatException('历史记录中的磁力标识无效，请重新打开原链接。');
          await _versions(movie, query: magnet, position: ticket.position);
          return;
        }
        await desk.torrents();
        if (!mounted) return;
        await _versions(movie, title: desk.bookmark(movie), position: ticket.position);
        return;
      }
      if (!ticket.torrent && ticket.route == null && !movie.personal) {
        final direct = desk.routes(desk.current(movie), tier: ticket.tier);
        if (direct.isEmpty && movie.indexed && desk.enabled.isEmpty) {
          await _sites();
          if (!mounted || desk.enabled.isEmpty) return;
        }
      }
      if (!mounted || quitting) return;
      final player = playerKey.currentState;
      if (player != null) {
        _popSheets();
        await player.replace(ticket);
      } else {
        _start(ticket);
      }
    } catch (e) {
      report(e);
    }
  }

  Future<void> _versions(Film? film, {BtTitle? title, String query = '', double? position}) async {
    final ticket = film?.isEpisode == true
        ? await chooseEpisodeTorrent(context, desk, film!, position: position)
        : await chooseTorrent(
            context,
            desk,
            film,
            title: title,
            query: query,
            filter: browsing ? normal.bt : const BtFilter(),
            position: position,
          );
    if (ticket != null && mounted) await _play(ticket);
  }

  void _toggle(Film film, {bool btSeries = false}) {
    final now = prefs.toggle(film, btSeries: btSeries);
    save();
    change(_refresh);
    tell(now ? '已加入想看' : '已移出想看');
  }

  Future<void> _detail(Film film, {BtTitle? title}) async {
    if (film.isSeries) return _openSeries(film, details: true);
    final ticket = await sideSheet<Ticket>(
      context,
      (ctx) => _Details(
        desk,
        film,
        desktop: desktop,
        filter: browsing ? normal.bt : const BtFilter(),
        title: title,
        toggle: () => _toggle(film),
        setSites: _sites,
        download: _download,
      ),
    );
    if (ticket != null && mounted) {
      await _play(ticket, onlineOnly: !ticket.torrent && !ticket.film.personal && !ticket.fromHistory);
    }
  }

  Future<void> _sites({List<SourceRule> additions = const []}) async {
    final epoch = desk.index.epoch;
    final saved = await showSites(context, desk, additions: additions);
    if (!mounted || saved != true) return;
    _refreshSources(epoch);
  }

  void _refreshSources(int epoch) {
    final changed = desk.index.epoch != epoch;
    if (changed) {
      _cancelBrowsing();
      normal.page = 1;
      online = [];
      notice = problem = '';
    }
    change(_refresh);
    if (mode == PageMode.home) _prepareHero();
    if (!changed) return;
    _surveyCustomSites();
    if (mode == PageMode.library && normal.scope == '在线') _feed();
    if (searching && submittedEpoch != null && search.text.trim() == term) _requestSearch();
  }

  Future<void> _settings({PackageUpdate? readyUpdate}) async {
    widget.startupUpdate?.cancel();
    final epoch = desk.index.epoch;
    final selection = await sideSheet<String>(
      context,
      (ctx) => Settings(desk, desktop, quit: quit, readyUpdate: readyUpdate),
    );
    if (!mounted) return;
    _refreshSources(epoch);
    switch (selection) {
      case 'sites':
        await _sites();
      case 'quality':
        await _quality();
      case 'import':
        await _import();
    }
  }

  Future<void> _quality() async {
    _sampling?.cancel();
    final before = prefs.filterTier;
    await sideSheet<void>(context, (ctx) => QualityPanel(desk, browse: _byGrade));
    if (!mounted) return;
    if (before != prefs.filterTier) {
      _ordinaryFilters.grades = const {};
      _homeFilters?.grades = const {};
    }
    if (prefs.locked && normal.scope == '精选') normal.scope = '典藏';
    change(_refresh);
  }

  Future<void> _byGrade(int tier) async {
    if (prefs.locked && prefs.tier != tier) {
      prefs.tier = tier;
      save();
    }
    final pool = desk.gradeShelves()[tier] ?? const <Film>[];
    final film = await sideSheet<Film>(
      context,
      (ctx) => Panel(
        '${qualityName(tier)} 片单 · ${pool.length} 部',
        body: pool.isEmpty
            ? const Center(child: Hint('没有实测达标的影片。'))
            : ListView.builder(
                padding: const EdgeInsets.symmetric(horizontal: 27),
                itemCount: pool.length,
                itemBuilder: (context, i) =>
                    ActionRow(pool[i].title, detail: meta(pool[i]), onTap: () => Navigator.pop(ctx, pool[i])),
              ),
      ),
    );
    if (film != null && mounted) await _play(Ticket(film, tier: tier));
  }

  Future<void> _import() async {
    String value = '';
    final result = await sideSheet<String>(
      context,
      (ctx) => Panel.list('打开影片', [
        ActionRow(
          '从电脑选择',
          icon: Icons.folder_open_rounded,
          detail: '视频、片单、片源或 .torrent',
          onTap: () => Navigator.pop(ctx, 'pick'),
        ),
        ActionRow('添加到片库', icon: Icons.video_library_outlined, onTap: () => Navigator.pop(ctx, 'add')),
        const Section('粘贴地址'),
        TextField(
          autofocus: true,
          minLines: 3,
          maxLines: 7,
          onChanged: (input) => value = input,
          decoration: const InputDecoration(hintText: '视频直链、磁力、BT 详情链接或片单内容'),
        ),
        TextButton.icon(
          onPressed: () => Navigator.pop(ctx, 'bt'),
          icon: const Icon(Icons.video_library_outlined),
          label: const Text('查找 BT 版本'),
        ),
      ], footer: FilledButton(onPressed: () => Navigator.pop(ctx, value.trim()), child: const Text('打开'))),
    );
    if (!mounted || result == null) return;
    if (result == 'pick') {
      desktop.pick();
    } else if (result == 'add') {
      desktop.pickMovies();
    } else if (result == 'bt') {
      await _versions(null, query: value.trim());
    } else if (result.isNotEmpty) {
      await open(result);
    }
  }

  Future<void> _queries() async {
    final term = await sideSheet<String>(
      context,
      (ctx) => Panel.list(
        '最近搜索',
        [
          if (prefs.queries.isEmpty) const Hint('还没有搜索记录。'),
          for (final q in prefs.queries)
            ActionRow(q, icon: Icons.history_rounded, onTap: () => Navigator.pop(ctx, q)),
        ],
        footer: prefs.queries.isEmpty
            ? null
            : TextButton(
                onPressed: () {
                  prefs.queries.clear();
                  save();
                  Navigator.pop(ctx);
                },
                child: const Text('清除搜索记录'),
              ),
      ),
    );
    if (term != null && mounted) {
      search.text = term;
      _submit(term, immediate: true);
    }
  }

  Future<void> _random() async {
    int limit = 0;
    var pick = draw.next(prefs, limit, _matchesGrade);
    final film = await centeredPanel<Film>(
      context,
      (ctx) => StatefulBuilder(
        builder: (ctx, set) {
          final selected = pick.film;
          return Panel.list(
            '随机放映',
            [
              Hint('共 ${pick.count} 部想看'),
              Wrap(
                spacing: 7,
                runSpacing: 7,
                children: [
                  for (final n in [0, 60, 90, 120, 150])
                    Pill(
                      n == 0 ? '不限片长' : '$n 分钟内',
                      n == limit,
                      () => set(() {
                        limit = n;
                        pick = draw.next(prefs, limit, _matchesGrade);
                      }),
                    ),
                ],
              ),
              const SizedBox(height: 25),
              if (selected != null) ...[
                AspectRatio(
                  aspectRatio: 16 / 9,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: Artwork(desk, selected, wide: true, size: 600),
                  ),
                ),
                Section(selected.title),
                Hint(meta(selected)),
                Text(
                  selected.description,
                  maxLines: 6,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(height: 1.7),
                ),
                if (pick.count > 1)
                  TextButton.icon(
                    onPressed: () => set(() => pick = draw.next(prefs, limit, _matchesGrade)),
                    icon: const Icon(Icons.shuffle_rounded),
                    label: const Text('再抽一部'),
                  ),
              ] else
                Hint(prefs.watchlist.isEmpty ? '先把想看的影片收藏起来。' : '没有符合片长或当前画质的影片。'),
            ],
            footer: selected == null
                ? null
                : FilledButton(
                    onPressed: () => Navigator.pop(ctx, selected),
                    child: Text(selected.isSeries ? '选集' : '播放这一部'),
                  ),
          );
        },
      ),
    );
    if (film == null || !mounted) return;
    if (film.isSeries) return _openSeries(film, fromWatchlist: true);
    await _play(Ticket(film));
  }

  void _removeHistory(Film film) {
    change(() {
      prefs.removeRecord(film);
      _refresh();
    });
    save();
  }

  void _removeImport(Film film) {
    change(() {
      prefs.imports.removeWhere((v) => sameFilm(film, v));
      _refresh();
    });
    save();
  }

  Future<void> _clearHistory() async {
    final marks = frames;
    final title = marks ? '清空留影标记？' : '清空观看记录？';
    final detail = marks
        ? '将移除 ${prefs.frames.length} 条留影标记，保留截图原件。'
        : '将移除全部 ${prefs.history.length} 条观看记录。';
    if (!await confirm(context, title, detail, '清空')) return;
    change(() {
      if (marks) {
        prefs.frames.clear();
      } else {
        prefs.clearProgress();
      }
      _refresh();
    });
    save();
  }

  Widget _frameCard(Frame frame) {
    final file = frame.file(desk.paths);
    void jump() {
      final film = frame.find([
        ...prefs.history.map((v) => v.film),
        ...prefs.imports,
        ...prefs.watchlist,
        ...desk.catalog.films,
      ]);
      if (film == null) {
        tell('影片不在当前片库。重新导入或启用原片源后再试。');
      } else {
        _play(Ticket(film, position: frame.position, previousDuration: frame.duration));
      }
    }

    return InkWell(
      onTap: jump,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                Image.file(
                  file,
                  fit: BoxFit.cover,
                  cacheWidth: 480,
                  errorBuilder: (ctx, e, s) => const Center(child: Text('原图不在截图目录')),
                ),
                Positioned(
                  right: 5,
                  top: 5,
                  child: IconButton(
                    onPressed: () {
                      change(() => prefs.frames.remove(frame));
                      save();
                      tell('已移出留影，保留截图原件');
                    },
                    icon: const Icon(Icons.close, size: 18, color: paper),
                    tooltip: '移除时间标记',
                    style: IconButton.styleFrom(backgroundColor: Colors.black54),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text(frame.title, overflow: TextOverflow.ellipsis),
          Text(
            sentence([clockText(frame.position), briefDate(frame.taken)]),
            style: TextStyle(color: context.muted, fontSize: 12),
          ),
        ],
      ),
    );
  }
}

class _Details extends StatefulWidget {
  const _Details(
    this.desk,
    this.film, {
    this.title,
    required this.desktop,
    required this.filter,
    required this.toggle,
    required this.setSites,
    required this.download,
  });
  final FilmDesk desk;
  final Desktop desktop;
  final Film film;
  final BtTitle? title;
  final BtFilter filter;
  final VoidCallback toggle;
  final Future<void> Function() setSites;
  final Future<String> Function(Ticket) download;
  @override
  State<_Details> createState() => _DetailsState();
}

class _DetailsState extends State<_Details> {
  late final online = ValueNotifier((film: desk.current(widget.film), working: false, note: ''));
  Film get movie => online.value.film;
  bool restart = false;
  String btNote = '', downloadResult = '';
  BtTitle? title;
  StreamSubscription<OnlineUpdate>? checks;
  FilmDesk get desk => widget.desk;
  @override
  void initState() {
    super.initState();
    title = widget.title;
    if (title == null && !movie.personal && !movie.isEpisode)
      desk.torrents().then(
        (catalog) {
          if (!mounted) return;
          setState(() {
            title = desk.bookmark(movie) ?? catalog.directoryMatch(movie);
          });
        },
        onError: (Object e) {
          if (mounted) setState(() => btNote = errorText(e));
        },
      );
  }

  void _findOnline() {
    online.value = (film: movie, working: true, note: '');
    checks?.cancel();
    final errors = <String>[];
    checks = desk
        .resolve(movie, 0)
        .listen(
          (event) {
            if (event.issue != null) errors.add('${event.name}：${event.issue}');
            if (event.film != null) online.value = (film: desk.current(movie), working: true, note: '');
          },
          onError: (Object e) => errors.add(errorText(e)),
          onDone: () {
            final note = desk.routes(movie, all: true).isEmpty ? errors.firstOrNull ?? '当前片源没有找到匹配的正片。' : '';
            online.value = (film: movie, working: false, note: note);
          },
        );
  }

  Future<void> _chooseSites() async {
    await widget.setSites();
    if (mounted) setState(() => online.value = (film: desk.current(movie), working: false, note: ''));
  }

  double? get _position => restart ? 0 : null;

  @override
  void dispose() {
    checks?.cancel();
    online.dispose();
    super.dispose();
  }

  Future<void> _bt() async {
    final ticket = movie.isEpisode
        ? await chooseEpisodeTorrent(context, desk, movie, position: _position)
        : await chooseTorrent(context, desk, movie, title: title, position: _position, filter: widget.filter);
    if (mounted && ticket != null) Navigator.pop(context, ticket);
  }

  Future<void> _download() async {
    if (desk.downloads.active) {
      await showDownloads(context, desk, widget.desktop);
      return;
    }
    if (!movie.personal &&
        desk.enabled.isNotEmpty &&
        !online.value.working &&
        !desk.routes(movie, all: true).any(canDownloadSource)) {
      _findOnline();
    }
    final chosen = await centeredPanel<Ticket>(
      context,
      hideOnPush: true,
      (ctx) => ValueListenableBuilder(
        valueListenable: online,
        builder: (ctx, state, _) {
          final film = state.film;
          final sources = desk.routes(film, all: true).where(canDownloadSource).toList();
          return Panel.list('选择下载版本', [
            Hint(film.title),
            if (state.working) ...[const LinearProgressIndicator(minHeight: 2), const Hint('正在查找在线线路…')],
            for (final (index, source) in sources.indexed) ...downloadVersionRows(ctx, film, source, index),
            if (!film.personal && !state.working)
              if (desk.enabled.isEmpty)
                ActionRow(
                  '选择在线片源',
                  icon: Icons.tune_rounded,
                  onTap: () async {
                    await _chooseSites();
                    if (ctx.mounted && desk.enabled.isNotEmpty) _findOnline();
                  },
                )
              else ...[
                if (sources.isEmpty) Hint(state.note.isEmpty ? '没有可下载的在线线路。' : state.note, warning: true),
                TextButton.icon(
                  onPressed: _findOnline,
                  icon: const Icon(Icons.search_rounded, size: 18),
                  label: Text(sources.isEmpty ? '重新查找在线线路' : '查找更多线路'),
                ),
              ],
            if (!film.personal && !film.isEpisode)
              ActionRow(
                '选择 BT 下载版本',
                icon: Icons.video_library_outlined,
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () async {
                  final ticket = await chooseTorrent(
                    ctx,
                    desk,
                    film,
                    title: title,
                    filter: widget.filter,
                    downloading: true,
                  );
                  if (ctx.mounted && ticket != null) Navigator.pop(ctx, ticket);
                },
              ),
          ]);
        },
      ),
    );
    if (!mounted || chosen == null) return;
    setState(() => downloadResult = '');
    final result = await widget.download(chosen);
    if (mounted) setState(() => downloadResult = result);
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: online,
    builder: (context, state, _) => _details(context, state.working, state.note),
  );

  Widget _details(BuildContext context, bool working, String note) {
    final profile = desk.profile;
    final saved = profile.saved(movie);
    final routes = desk.routes(movie, all: true);
    final downloadable = routes.any(canDownloadSource);
    final grades = verifiedGrades(movie, routes);
    final needsSites = !movie.personal && routes.isEmpty && desk.enabled.isEmpty;
    final view = profile.last(movie);
    final resume = view?.resume ?? 0;
    void play(Ticket ticket) => Navigator.pop(context, ticket);
    return Panel.list(
      '影片详情',
      [
        if (movie.backdrop.isNotEmpty || movie.poster.isNotEmpty)
          AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(7),
              child: Artwork(desk, movie, wide: true, size: 540),
            ),
          ),
        Section(
          movie.title,
          action: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListenableBuilder(
                listenable: desk.downloads,
                builder: (context, _) {
                  final active = desk.downloads.active;
                  final available = active || downloadable || !movie.personal;
                  final local = !available && routes.any((source) => source.local);
                  final button = TextButton.icon(
                    onPressed: available ? _download : null,
                    icon: Icon(active ? Icons.downloading_rounded : Icons.download_rounded, size: 19),
                    label: Text(
                      active
                          ? '下载进度'
                          : local
                          ? '已在本机'
                          : '下载',
                    ),
                  );
                  if (available || local) return button;
                  return Tooltip(message: '该线路不支持下载', child: button);
                },
              ),
              IconButton(
                onPressed: () {
                  widget.toggle();
                  setState(() {});
                },
                tooltip: saved ? '移出想看' : '加入想看',
                icon: Icon(saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded),
              ),
            ],
          ),
        ),
        if (downloadResult.isNotEmpty) Hint(downloadResult),
        if (movie.originalTitle.isNotEmpty && movie.originalTitle != movie.title) Text(movie.originalTitle),
        Hint(meta(movie)),
        ImdbScore(desk.catalog.ratings, movie),
        if (movie.director.isNotEmpty) Hint('导演  ${movie.director}'),
        if (movie.description.isNotEmpty)
          Text(movie.description, style: const TextStyle(fontSize: 14, height: 1.8)),
        if (movie.credit.isNotEmpty) Hint(movie.credit),
        if (movie.personal && resume > 0)
          TextButton.icon(
            onPressed: () => play(Ticket(movie, position: 0)),
            icon: const Icon(Icons.replay_rounded),
            label: const Text('从头播放'),
          ),
        if (publicWeb(movie.website) case final site?)
          TextButton.icon(
            onPressed: () => Desktop.openWebsite(movie.website),
            icon: const Icon(Icons.open_in_new, size: 16),
            label: Text('影片官网 · ${site.host}'),
          ),
        if (!movie.personal || routes.isNotEmpty)
          Section(
            movie.personal ? '播放版本' : '在线线路',
            action: working
                ? const SizedBox.square(dimension: 17, child: CircularProgressIndicator(strokeWidth: 2))
                : !movie.personal && desk.enabled.isNotEmpty && routes.isNotEmpty
                ? TextButton(onPressed: _findOnline, child: const Text('查找更多线路'))
                : null,
          ),
        if (note.isNotEmpty) Hint(note, warning: true),
        if (needsSites)
          ActionRow('选择片源', detail: '尚未启用在线片源，仍可查找 BT 版本。', onTap: _chooseSites)
        else if (!movie.personal && !working && routes.isEmpty)
          ActionRow('查找在线线路', icon: Icons.search_rounded, onTap: _findOnline),
        if (grades.isNotEmpty) ...[
          Wrap(
            spacing: 6,
            runSpacing: 5,
            children: [
              for (final grade in grades)
                Pill(
                  qualityName(grade),
                  grade == profile.filterTier,
                  () => play(Ticket(movie, tier: grade, position: _position)),
                ),
            ],
          ),
          const SizedBox(height: 7),
        ],
        for (final source in routes)
          ActionRow(
            sourceName(source),
            detail: sourceDetail(source),
            onTap: () => play(Ticket(movie, route: source, position: _position)),
          ),
        if (!movie.personal) const Section('BT 版本'),
        if (btNote.isNotEmpty) Hint(btNote, warning: true),
        if (movie.isEpisode)
          ActionRow('查找本集 BT 版本', onTap: _bt)
        else if (!movie.personal)
          ActionRow('查找 BT 版本', detail: title?.providers.join(' / ') ?? '', onTap: _bt),
      ],
      footer: movie.personal
          ? FilledButton.icon(
              onPressed: () => play(Ticket(movie, position: _position)),
              icon: const Icon(Icons.play_arrow_rounded),
              label: Text(movie.id.startsWith('bt-file:') ? '重新选择种子文件' : actionLabel(view)),
            )
          : resume > 0
          ? Row(
              children: [
                Expanded(
                  child: TextButton.icon(
                    onPressed: () => play(Ticket(movie, fromHistory: true)),
                    icon: const Icon(Icons.history_rounded, size: 18),
                    label: Text('继续上次版本 · ${clockText(resume)}'),
                  ),
                ),
                Semantics(
                  checked: restart,
                  child: TextButton.icon(
                    onPressed: () => setState(() => restart = !restart),
                    icon: Icon(
                      restart ? Icons.check_box_rounded : Icons.check_box_outline_blank_rounded,
                      size: 18,
                    ),
                    label: const Text('从头播放'),
                  ),
                ),
              ],
            )
          : null,
    );
  }
}
