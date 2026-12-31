part of 'player.dart';

class BtScheduleHintLine extends StatelessWidget {
  const BtScheduleHintLine(this.data, {super.key});

  final Map<String, dynamic> data;

  @override
  Widget build(BuildContext context) {
    final hint = BtStats.scheduleHint(data);
    if (hint == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Text(
        hint,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: context.muted, fontSize: 13, height: 1.3),
      ),
    );
  }
}

extension _Menus on PlayerViewState {
  Future<void> _quickMenu() async {
    VoidCallback? action;
    await _menu(_speedButton, (ctx) {
      Widget option(String title, IconData icon, VoidCallback run) => ActionRow(
        title,
        icon: icon,
        onTap: () {
          action = run;
          Navigator.pop(ctx);
        },
      );
      return Panel.list('放映', [
        option(
          session.state.paused ? '继续播放' : '暂停',
          session.state.paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
          session.toggle,
        ),
        option('切换线路', Icons.tune_rounded, _quality),
        option('载入字幕', Icons.closed_caption_outlined, () => window.pick(subtitle: true)),
        option('保存当前画面', Icons.photo_camera_outlined, session.screenshot),
        option('播放信息', Icons.info_outline_rounded, _info),
        option(window.full ? '退出全屏' : '全屏', Icons.fullscreen_rounded, window.fullscreen),
      ]);
    }, width: 250);
    if (mounted && !exiting) action?.call();
  }

  Future<void> _info() =>
      _menu(_infoButton, (ctx) => Panel.list('播放信息', [PlaybackInfo(changes: session, read: _diagnostics)]));

  PlaybackDiagnostics _diagnostics() {
    final source = session.source;
    final policy = session.prefs.networkPolicy;
    final s = session.ready || session.finished || session.failedDuringPlayback
        ? session.state
        : PlaybackSnapshot(speed: session.speed);
    final peer = session.stats;
    final sub = s.selected('sub');
    final film = session.film;
    return PlaybackDiagnostics(
      source: source,
      state: s,
      ready: session.ready,
      ended: session.finished,
      seekTo: session.seeking ? session.at : null,
      error: session.error,
      errorCode: session.errorCode,
      policy: policy,
      mode: source != null && !source.local && !session.bt ? desk.net.mediaMode(source) : null,
      bt: session.bt,
      peers: peer,
      declaredTier: session.torrent?.tier ?? 0,
      edition: session.ready || session.failedDuringPlayback ? session.cut.edition?.label : null,
      film: film.personal ? '' : playbackLabel(film.title),
      meta: sentence([
        if (film.year > 0) '${film.year}',
        if (film.durationSeconds > 0) '${(film.durationSeconds / 60).round()} 分钟',
        playbackLabel(film.region),
        film.genres.take(3).map(playbackLabel).where((s) => s.isNotEmpty).join(' / '),
      ]),
      sourceDetails: source == null
          ? ''
          : sourceDetail(source.copyWith(codec: playbackLabel(source.codec), hdr: playbackLabel(source.hdr))),
      audio: s.selected('audio')?.label ?? '',
      subtitle: sub == null ? '' : sentence([playbackLabel(sub.label), playbackLabel(sub.codec)]),
      captions: session.captions?.status ?? '',
      btDetails: peer.isEmpty
          ? ''
          : [
              BtStats.desktopSummary(peer, readableBytes),
              if (session.rates case final rates?) ...[
                rates.received == null ? '接收速率采样中' : '近 10 秒 ${rates.received!.toStringAsFixed(2)} MB/s',
                if (rates.demand(s) case final demand?) '当前倍速估算需求 ${demand.toStringAsFixed(2)} MB/s',
                '中途缓冲 ${rates.stalls} 次 · 共 ${rates.seconds(session.elapsed).toStringAsFixed(1)} 秒',
                if (session.ready && peer['waitSeconds'] != null && peer['pieceBytes'] != null)
                  rates.reason(s, peer, positioning: session.seeking),
              ],
              sentence([
                if (peer['pieceBytes'] case final int bytes) '分片 ${readableBytes(bytes)}',
                if (peer['waitSeconds'] case final num wait) '请求等待 ${wait.toStringAsFixed(1)} 秒',
                if (peer['uploaded'] case final int uploaded) '上行 ${readableBytes(uploaded)}',
                '内存上限 ${window.budget} MiB',
              ]),
            ].join('\n'),
    );
  }

  Future<void> _audio() => _menu(
    _audioButton,
    (ctx) => AnimatedBuilder(
      animation: session,
      builder: (ctx, child) {
        final audio = session.state.tracks.where((t) => t.type == 'audio');
        return Panel.list('音轨', [
          if (audio.isEmpty) const Hint('这个版本没有音轨。'),
          for (final item in audio)
            ActionRow(
              item.label,
              detail: item.codec,
              chosen: item.selected,
              onTap: () async {
                await session.audio(item.id);
                if (ctx.mounted) Navigator.pop(ctx);
              },
            ),
        ]);
      },
    ),
    width: 320,
  );

  Future<void> _speed() => _menu(
    _speedButton,
    (ctx) => AnimatedBuilder(
      animation: session,
      builder: (ctx, child) =>
          PlayerSpeedMenu(speed: session.speed, onRate: session.rate, onClose: () => Navigator.pop(ctx)),
    ),
    width: 154,
  );

  Future<void> _quality() => _overlay(() async {
    final selection = await anchoredPanel<Ticket>(
      context,
      (ctx) => PlaybackRoutes(session, widget.open),
      anchor: _qualityButton,
      controlBar: true,
      backButton: (key: _backButton, press: widget.leave),
    );
    if (selection == null || !mounted || exiting) return;
    if (identical(selection, session.original)) {
      await session.play(selection);
      return;
    }
    final unknown = selection.torrent && selection.edition == null;
    final route = selection.route ?? selection.edition?.route;
    final next = PlaybackCut.of(route, option: selection.bt);
    final length = session.state.duration.round();
    final seconds = route?.durationSeconds ?? 0;
    final restart =
        !unknown &&
        (session.cut.conflicts(next) ||
            !session.finished &&
                session.at > 0 &&
                seconds > 0 &&
                (!sameRendition(length, seconds) || session.at >= seconds));
    if (restart) {
      final accepted = await centeredPanel<bool>(
        context,
        (ctx) => Panel.list(
          '从头播放新版本？',
          [CutChangeNotice(current: session.cut, next: next, currentSeconds: length, nextSeconds: seconds)],
          footer: Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            children: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('切换版本')),
            ],
          ),
        ),
      );
      if (accepted != true || !mounted || exiting) return;
    }
    await session.play(
      Ticket(
        selection.film,
        route: selection.route,
        bt: selection.bt,
        edition: selection.edition,
        listing: selection.listing,
        tier: selection.tier,
        position: unknown || restart ? 0 : session.at,
        previousDuration: session.state.duration,
        paused: session.state.paused,
      ),
    );
  });

  Future<void> _captionMenu() => _menu(_subtitleButton, (ctx) => _Captions(session), width: 390);
}

class PlaybackRoutes extends StatefulWidget {
  const PlaybackRoutes(this.session, this.open, {super.key});
  final Screening session;
  final Future<void> Function() open;
  @override
  State<PlaybackRoutes> createState() => _PlaybackRoutesState();
}

class _PlaybackRoutesState extends State<PlaybackRoutes> {
  Screening get session => widget.session;
  FilmDesk get desk => session.desk;
  late Film movie;
  late bool btTab;
  int grade = 0;
  BtTitle? title;
  List<BtOption> options = const [];
  StreamSubscription<OnlineUpdate>? _direct;
  bool findingDirect = false, findingBt = false, btRequested = false;
  String directIssue = '', btIssue = '', checkIssue = '';
  WorkerCall? _checking;
  int _choice = 0;
  String checking = '';

  @override
  void initState() {
    super.initState();
    movie = session.film;
    if (session.ready && !movie.personal && session.state.duration > 0) {
      movie = movie.copyWith(durationSeconds: session.state.duration.round());
    }
    btTab = session.bt;
    _loadTab();
  }

  void _loadTab() {
    // Never look up a local filename or a private magnet by its display name.
    if (movie.personal) return;
    if (btTab) {
      if (!movie.isEpisode && !btRequested) unawaited(_findBt());
    } else if (_direct == null && desk.enabled.isNotEmpty) {
      _findDirect();
    }
  }

  void _filter(bool bt, int tier) {
    if (btTab == bt && grade == tier) return;
    _cancelCheck();
    setState(() {
      btTab = bt;
      grade = tier;
      _loadTab();
    });
  }

  void _findDirect() {
    if (findingDirect) return;
    findingDirect = true;
    // Keep the old detail until completion so that the retry row stays in
    // place in the bottom-anchored menu, even on repeated clicks.
    String issue = '';
    _direct = desk
        .resolve(movie, 0)
        .listen(
          (event) {
            if (!mounted) return;
            if (event.film != null) setState(() => movie = desk.current(movie));
            if (event.issue != null && issue.isEmpty) {
              issue = '${event.name}：${event.issue}';
            }
          },
          onDone: () {
            if (mounted)
              setState(() {
                directIssue = issue;
                findingDirect = false;
              });
          },
          onError: (Object e) {
            if (mounted)
              setState(() {
                directIssue = errorText(e);
                findingDirect = false;
              });
          },
          cancelOnError: true,
        );
  }

  Future<void> _findBt() async {
    findingBt = btRequested = true;
    btIssue = '';
    try {
      final catalog = await desk.torrents();
      if (!mounted) return;
      setState(
        () => title = desk.bookmark(movie) ?? catalog.match(movie) ?? catalog.match(movie, upgrade: true),
      );
      if (title == null) return;
      final rows = await catalog.versions(title!);
      if (mounted) options = rows;
    } catch (e) {
      if (mounted) btIssue = errorText(e);
    } finally {
      if (mounted) setState(() => findingBt = false);
    }
  }

  void _cancelCheck() {
    _choice++;
    unawaited(_checking?.cancel());
    _checking = null;
    checkIssue = checking = '';
  }

  @override
  void dispose() {
    _direct?.cancel();
    _cancelCheck();
    super.dispose();
  }

  void _choose(Ticket selection) {
    if (ModalRoute.isCurrentOf(context) == false) return;
    _cancelCheck();
    final route = selection.route;
    if (session.ready &&
        !session.finished &&
        !session.bt &&
        route != null &&
        session.source?.url == route.url &&
        route.tier == session.tier &&
        (selection.tier == null || selection.tier == session.tier)) {
      Navigator.pop(context);
      return;
    }
    Navigator.pop(context, selection);
  }

  List<MovieSource> get _routes {
    final current = session.bt ? null : session.source;
    final rows = desk.routes(movie, all: true);
    return [
      if (current != null) current,
      for (final row in rows)
        if (row.provider != 'BT' && row.url != current?.url) row,
    ];
  }

  Iterable<int> _tiers(MovieSource row) sync* {
    if (row.knownSize) yield row.tier;
    if (row.hls) {
      yield* row.measuredTiers;
      yield* row.availableTiers;
    }
  }

  // A playlist's RESOLUTION is only a hint. Check a new rendition and its
  // timeline while the current decoder and relay are still playing.
  Future<void> _grade(int tier, {MovieSource? only}) async {
    final choice = ++_choice;
    final label = tier == 0 ? '最高画质' : qualityName(tier);
    setState(() {
      checking = '正在核对 $label';
      checkIssue = '';
    });
    try {
      await _checking?.cancel();
      if (!mounted || choice != _choice) return;
      final length = session.state.duration.round();
      bool matches(MovieSource route) =>
          route.knownSize &&
          (tier == 0 || route.tier == tier) &&
          (only != null || !session.cut.conflicts(PlaybackCut.of(route))) &&
          sameRendition(length, route.durationSeconds);
      final routes = only == null ? _routes : [only];
      MovieSource? best = rankSources(routes.where(matches), preferredTier: tier).firstOrNull;
      final masters = routes.where(
        (s) => s.hls && (tier == 0 || s.availableTiers.contains(tier) || s.measuredTiers.contains(tier)),
      );
      Object? failure;
      for (final master in masters.take(4)) {
        if (best != null && tier > 0) break;
        if (best != null && !_tiers(master).any((v) => v > best!.tier)) continue;
        final probe = _checking = desk.request('check', master, tier);
        try {
          final data = await probe.result;
          if (!mounted || choice != _choice) return;
          final route = desk.measured(master, data).copyWith(targetHeight: tier);
          if (!matches(route) ||
              !sameRendition(master.durationSeconds, route.durationSeconds) ||
              movie.origin == 'Community' && !movie.isEpisode && route.durationSeconds < 1200)
            continue;
          if (!movie.personal) desk.index.observe(route);
          if (best == null || best.tier < route.tier) best = route;
        } on WorkerProblem catch (e) {
          if (!mounted || choice != _choice) return;
          failure = e;
        }
      }
      final lateMatch = rankSources(
        (only == null ? _routes : [only]).where(matches),
        preferredTier: tier,
      ).firstOrNull;
      if (lateMatch != null && (best == null || lateMatch.tier > best.tier)) best = lateMatch;
      if (best != null) {
        _choose(Ticket(movie, route: best, tier: tier));
        return;
      }
      checkIssue = failure == null ? '暂时没有核实到 $label 的同版线路。' : errorText(failure);
    } finally {
      if (mounted && choice == _choice)
        setState(() {
          _checking = null;
          checking = '';
        });
    }
  }

  Future<void> _torrent() async {
    final selected = movie.isEpisode
        ? await chooseEpisodeTorrent(context, desk, movie, switching: true)
        : await chooseTorrent(
            context,
            desk,
            movie.personal ? null : movie,
            title: title,
            filter: BtFilter(tier: grade),
            switching: true,
            exclude: session.torrent?.fingerprint,
          );
    if (mounted && selected != null) _choose(selected);
  }

  Future<void> _release(BtOption option) async {
    final next = PlaybackCut.of(null, option: option);
    final accepted = await sideSheet<bool>(
      context,
      (ctx) => Panel.list('确认切换', [
        Section(option.name),
        if (session.cut.conflicts(next))
          CutChangeNotice(
            current: session.cut,
            next: next,
            currentSeconds: session.state.duration.round(),
            nextSeconds: 0,
          ),
        Hint('${option.provider} · 站点标称 ${option.quality}${session.cut.conflicts(next) ? '' : '，从头播放。'}'),
        const Hint('将连接 BT 节点，可能公开 IP 并上传分片。'),
      ], footer: FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认切换'))),
    );
    if (mounted && accepted == true)
      _choose(Ticket(movie, bt: option, listing: desk.bt!.listingFor(title!, option)));
  }

  Widget _filters(List<int> grades) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 7,
          runSpacing: 6,
          children: [
            Pill('普通片源', !btTab, () {
              if (btTab) _filter(false, 0);
            }),
            Pill('BT 片源', btTab, () {
              if (!btTab) _filter(true, 0);
            }),
          ],
        ),
        if (grades.isNotEmpty) ...[
          const SizedBox(height: 7),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              Pill('全部', grade == 0, () => _filter(btTab, 0)),
              for (final tier in grades) Pill(qualityName(tier), grade == tier, () => _filter(btTab, tier)),
            ],
          ),
        ],
      ],
    ),
  );

  Widget _directRow(MovieSource row) {
    if (grade != 0 && (!row.knownSize || grade != row.tier)) {
      final measured = row.measuredTiers.contains(grade);
      return ActionRow(
        sentence([qualityName(grade), row.label.isEmpty ? row.provider : row.label]),
        detail: measured ? 'HLS · 已实测' : 'HLS · 播放列表标称',
        onTap: () => _grade(grade, only: row),
      );
    }
    return ActionRow(
      sourceName(row),
      detail: sourceDetail(row),
      chosen: !session.bt && session.source?.url == row.url,
      onTap: () => _choose(Ticket(movie, route: row, tier: grade == 0 ? null : grade)),
    );
  }

  List<Widget> _directRows(List<MovieSource> routes) {
    final rows = routes.where((row) => grade == 0 || _tiers(row).contains(grade));
    final original = session.original;
    final canReturn = original != null && (grade == 0 || original.route?.tier == grade);
    return [
      if (canReturn)
        ActionRow(
          '返回原直连',
          detail: '从 ${clockText(original.position ?? 0)} 继续',
          icon: Icons.undo_rounded,
          onTap: () => _choose(original),
        ),
      if (checking.isNotEmpty) Hint(checking),
      if (checkIssue.isNotEmpty) Hint(checkIssue, warning: true),
      if (findingDirect || checking.isNotEmpty) const LinearProgressIndicator(minHeight: 2),
      if (grade == 0 && (routes.length > 1 || routes.any((s) => s.hls)))
        ActionRow('自动选择最高画质', icon: Icons.auto_awesome_outlined, onTap: () => _grade(0)),
      for (final row in rows) _directRow(row),
      if (rows.isEmpty && !canReturn) ...[
        if (movie.personal)
          const Hint('本地影片和磁力链接不自动匹配在线片源。')
        else if (routes.isNotEmpty)
          const Hint('当前画质没有可用的普通片源。')
        else if (desk.enabled.isEmpty)
          const Hint('请先在「片源与设置」中启用普通片源。')
        else
          ActionRow(
            findingDirect ? '正在查找普通片源…' : '重新查找普通片源',
            detail: directIssue.isNotEmpty
                ? directIssue
                : findingDirect
                ? '正在核对片名、年份和片长。'
                : '暂未找到可播放的同版线路。',
            icon: Icons.refresh_rounded,
            trailing: const SizedBox.shrink(),
            onTap: findingDirect ? null : () => setState(_findDirect),
          ),
      ],
    ];
  }

  List<Widget> _btRows(MovieSource? current, List<BtOption> candidates) {
    bool matches(int tier) => grade == 0 || grade == tier;
    final showCurrent = current != null && matches(current.tier);
    final other = candidates.where((o) => matches(o.tier));
    return [
      if (findingBt) const LinearProgressIndicator(minHeight: 2),
      if (showCurrent)
        ActionRow(
          sourceName(current),
          detail: sentence(['正在播放', sourceDetail(current)]),
          chosen: true,
          onTap: () => Navigator.pop(context),
        ),
      for (final row in other)
        ActionRow(
          row.name,
          detail: sentence([
            row.provider,
            if (row.quality.isNotEmpty) '标称 ${row.quality}',
            row.size ?? '',
            if (row.seeds != null) '站报做种 ${row.seeds}',
          ]),
          onTap: () => _release(row),
        ),
      if (btIssue.isNotEmpty)
        ActionRow(
          '重新加载 BT 目录',
          detail: btIssue,
          icon: Icons.refresh_rounded,
          onTap: () => setState(() {
            unawaited(_findBt());
          }),
        )
      else if (!movie.isEpisode && !findingBt && !showCurrent && other.isEmpty)
        Hint(movie.personal ? '输入片名和年份查找 BT 版本。' : '暂未找到匹配的 BT 片源。'),
      ActionRow(
        movie.isEpisode ? '查找本集 BT 版本' : '查找其他 BT 版本',
        detail: title?.providers.join(' / ') ?? '',
        onTap: _torrent,
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    // Keep the active stream only once, even when the directory advertises a different grade.
    final grades = <int>{if (grade > 0) grade};
    final List<Widget> rows;
    if (btTab) {
      final current = session.bt && session.ready ? session.source : null;
      final seen = <String>{};
      if (current != null) {
        if (!movie.isEpisode) grades.add(current.tier);
        if (session.torrent?.fingerprint case final id?) seen.add(id);
      }
      final candidates = [
        for (final row in options)
          if (row.fingerprint == null || seen.add(row.fingerprint!)) row,
      ];
      grades.addAll(candidates.map((o) => o.tier));
      rows = _btRows(current, candidates);
    } else {
      final routes = _routes;
      grades.addAll(routes.expand(_tiers));
      if (session.original?.route case final source?) grades.add(source.tier);
      rows = _directRows(routes);
    }
    final tiers = grades.where((t) => t > 0).toList()..sort((a, b) => b - a);
    return Panel.list('播放画质', [
      if (session.ready)
        Hint('当前实测 ${session.state.width} × ${session.state.height}  ·  ${session.state.decoder}'),
      ...rows,
      ActionRow('打开其他影片', icon: Icons.folder_open_rounded, onTap: widget.open),
    ], header: _filters(tiers));
  }
}

class _Captions extends StatefulWidget {
  const _Captions(this.session);
  final Screening session;
  @override
  State<_Captions> createState() => _CaptionsState();
}

class _CaptionsState extends State<_Captions> {
  Screening get session => widget.session;
  CaptionSession get ai => session.captions!;
  String issue = '';

  Future<void> act(Future<void> Function() action) async {
    try {
      await action();
      if (mounted) setState(() => issue = '');
    } catch (e) {
      if (mounted) setState(() => issue = errorText(e));
    }
  }

  Future<void> _api() async {
    final vault = ai.vault;
    vault.load();
    if (vault.profiles.isEmpty) {
      await ai.manageApi(() => showApiSettings(context, vault));
      if (!mounted) return;
      if (vault.profiles.isEmpty || ai.api != null) return;
    }
    final profiles = vault.profiles.where((e) => e.key.isNotEmpty).toList();
    if (profiles.isEmpty) throw const FormatException('需要先保存一套带密钥的翻译配置。');
    final selected = profiles.length == 1
        ? profiles.first
        : await sideSheet<ApiProfile>(
            context,
            (ctx) => Panel.list('本片翻译服务', [
              for (final entry in profiles)
                ActionRow(
                  entry.name,
                  detail: sentence([entry.vendor, entry.model, entry.mask]),
                  chosen: ai.api?.id == entry.id,
                  onTap: () => Navigator.pop(ctx, entry),
                ),
            ]),
          );
    if (selected != null) await ai.changeApi(selected);
  }

  Future<void> _timing() => sideSheet<void>(
    context,
    (ctx) => AnimatedBuilder(
      animation: session,
      builder: (context, child) {
        final delay = session.state.delay;
        return Panel.list('字幕延迟', [
          Center(child: Text('${delay.toStringAsFixed(1)} 秒', style: headline(20))),
          const SizedBox(height: 10),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            alignment: WrapAlignment.center,
            children: [
              for (final shift in [-5.0, -.5, 0.0, .5, 5.0])
                Pill(
                  shift == 0 ? '归零' : '${shift > 0 ? '+' : ''}$shift 秒',
                  shift == 0 && delay == 0,
                  () => ai.delay(shift == 0 ? 0 : delay + shift),
                ),
            ],
          ),
        ]);
      },
    ),
  );

  Future<void> _setTranslation(bool enabled) async {
    if (enabled && ai.availableTranslationApi == null) {
      await _api();
      if (!mounted || ai.availableTranslationApi == null) return;
    }
    await ai.setTranslationEnabled(enabled);
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: session,
    builder: (context, child) {
      final subs = session.state.tracks.where((t) => t.type == 'sub').toList();
      return Panel.list('字幕', [
        SubtitleControls(
          tracks: [
            for (final track in subs)
              (
                label: track.label,
                source: track.image
                    ? '图片字幕'
                    : !track.external
                    ? '视频自带'
                    : ai.isImported(track)
                    ? '文件导入'
                    : '片源提供',
                selected: track.selected,
                select: () => act(() => ai.select(track)),
              ),
            for (final track in ai.pending)
              (
                label: track.label,
                source: '片源提供',
                selected: false,
                select: () => act(() => ai.openCaption(track)),
              ),
          ],
          turnOff: () => act(() => ai.select(null)),
          importFile: () {
            Navigator.pop(context);
            session.window.pick(subtitle: true);
          },
          delay: session.state.delay,
          adjustDelay: _timing,
          mode: ai.translationMode,
          chooseMode: (mode) => act(() => ai.changeTranslationMode(mode)),
          api: ai.availableTranslationApi?.name ?? '',
          chooseApi: () => act(_api),
          manageApi: () => act(() => ai.manageApi(() => showApiSettings(context, ai.vault))),
          translationEnabled: ai.translationEnabled,
          setTranslationEnabled: (enabled) => act(() => _setTranslation(enabled)),
          status: ai.status,
          issue: issue,
          image: session.state.selected('sub')?.image == true,
          export: ai.output == null
              ? null
              : () => act(() async {
                  await Clipboard.setData(ClipboardData(text: ai.output!.path));
                  session.message('已复制精译字幕路径。');
                }),
        ),
      ]);
    },
  );
}

class PlayerSpeedMenu extends StatefulWidget {
  const PlayerSpeedMenu({required this.speed, required this.onRate, required this.onClose, super.key});
  final double speed;
  final ValueChanged<double> onRate;
  final VoidCallback onClose;

  @override
  State<PlayerSpeedMenu> createState() => _PlayerSpeedMenuState();
}

class _PlayerSpeedMenuState extends State<PlayerSpeedMenu> {
  late double speed = widget.speed.clamp(.5, 3.0);

  @override
  void didUpdateWidget(PlayerSpeedMenu oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.speed != oldWidget.speed) speed = widget.speed.clamp(.5, 3.0);
  }

  void _step(double delta) {
    final next = (speed + delta).clamp(.5, 3.0);
    if (next == speed) return;
    setState(() => speed = next);
    widget.onRate(next);
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 154,
    height: 73,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(7, 4, 7, 7),
      child: Column(
        children: [
          SizedBox(
            height: 28,
            child: Row(
              children: [
                const SizedBox(width: 5),
                const Expanded(child: Text('播放速度', style: TextStyle(fontSize: 14))),
                IconButton(
                  tooltip: '关闭 · Esc',
                  onPressed: widget.onClose,
                  icon: const Icon(Icons.close_rounded, size: 16),
                  style: IconButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(28, 28),
                    maximumSize: const Size(28, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Row(
              children: [
                _button('−', '放慢 0.25 倍', speed > .5 ? () => _step(-.25) : null),
                Expanded(
                  child: Text(
                    rateText(speed),
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    style: const TextStyle(fontFamily: bodyFont, fontSize: 17),
                  ),
                ),
                _button('+', '加快 0.25 倍', speed < 3 ? () => _step(.25) : null),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  Widget _button(String label, String tooltip, VoidCallback? onPressed) => Tooltip(
    message: tooltip,
    child: SizedBox(
      width: 32,
      height: 30,
      child: TextButton(
        onPressed: onPressed,
        style: TextButton.styleFrom(
          padding: EdgeInsets.zero,
          minimumSize: const Size(32, 30),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          textStyle: const TextStyle(fontSize: 16),
        ),
        child: Text(label, semanticsLabel: tooltip),
      ),
    ),
  );
}
