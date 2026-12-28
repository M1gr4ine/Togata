part of 'player.dart';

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

  Future<void> _info() => _menu(
    _infoButton,
    (ctx) => AnimatedBuilder(
      animation: session,
      builder: (ctx, child) {
        final source = session.source;
        final s = session.state;
        final peer = session.stats;
        final decoded = s.decoder.isEmpty || s.decoder == 'no' ? '软件解码' : s.decoder;
        final audio = s.selected('audio'), sub = s.selected('sub');
        return Panel.list('播放信息', [
          Section(session.film.title),
          Hint(meta(session.film)),
          if (source != null) ActionRow(sourceName(source), detail: sourceDetail(source)),
          if (s.width > 0)
            ActionRow(
              '${s.width} × ${s.height}   ·   ${qualityName(session.tier)}',
              detail: sentence([s.codec, decoded, '${s.fps.toStringAsFixed(2)} fps', s.color]),
            ),
          ActionRow(
            session.bt && session.seeking
                ? '正在定位到 ${clockText(session.at)}'
                : '缓冲 ${s.buffer.toStringAsFixed(1)} 秒',
            detail: sentence([
              '丢帧 ${s.dropped}',
              clockText(s.position),
              '总时长 ${clockText(s.duration)}',
              rateText(s.speed),
            ]),
          ),
          if (audio != null) ActionRow('音轨 ${audio.label}', detail: s.audio),
          if (sub != null) ActionRow('字幕 ${sub.label}', detail: sub.codec),
          if (session.captions?.status.isNotEmpty == true) Hint(session.captions!.status),
          if (peer.isNotEmpty) ...[
            const Section('BT 节点'),
            Hint(_stats(peer)),
            if (session.rates case final rates?) ...[
              ActionRow(
                rates.received == null ? '接收速率采样中' : '近 10 秒 ${rates.received!.toStringAsFixed(2)} MB/s',
                detail: rates.demand(s) == null
                    ? '等待影片时长'
                    : '当前倍速估算需求 ${rates.demand(s)!.toStringAsFixed(2)} MB/s',
              ),
              ActionRow(
                '中途缓冲 ${rates.stalls} 次 · 共 ${rates.seconds(session.elapsed).toStringAsFixed(1)} 秒',
                detail: rates.reason(s, peer, positioning: session.seeking),
              ),
            ],
            ActionRow(
              '恢复缓冲 ${s.recovery.toStringAsFixed(1)} 秒',
              detail: sentence([
                '分片 ${readableBytes(peer['pieceBytes'])}',
                '请求等待 ${(peer['waitSeconds'] as num).toStringAsFixed(1)} 秒',
                '上行 ${readableBytes(peer['uploaded'])}',
                '内存上限 ${window.budget} MiB',
              ]),
            ),
          ],
          if (session.error.isNotEmpty) Hint(session.error, warning: true),
        ]);
      },
    ),
  );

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
                if (!item.selected) speech.stop();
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
    await session.play(
      Ticket(
        selection.film,
        route: selection.route,
        bt: selection.bt,
        edition: selection.edition,
        listing: selection.listing,
        tier: selection.tier,
        position: unknown ? 0 : session.at,
        previousDuration: session.state.duration,
        paused: session.state.paused,
      ),
    );
  });

  Future<void> _captionMenu() {
    _syncSpeech();
    return _menu(_subtitleButton, (ctx) => _Captions(session, speech));
  }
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
    final accepted = await sideSheet<bool>(
      context,
      (ctx) => Panel.list('确认切换', [
        Section(option.name),
        Hint('${option.provider} · 站点标称 ${option.quality}，从头播放。'),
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

  List<Widget> _btRows(MovieSource? current, List<BtEdition> editions, List<BtOption> candidates) {
    bool matches(int tier) => grade == 0 || grade == tier;
    final showCurrent = current != null && matches(current.tier);
    final verified = editions.where((e) => matches(e.route.tier));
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
      for (final entry in verified)
        ActionRow(
          sourceName(entry.route),
          detail: sourceDetail(entry.route),
          onTap: () async {
            if (await confirmEdition(context, desk, entry, previousSeconds: session.state.duration.round()) &&
                mounted) {
              _choose(Ticket(movie, edition: entry));
            }
          },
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
      else if (!movie.isEpisode && !findingBt && !showCurrent && verified.isEmpty && other.isEmpty)
        Hint(movie.personal ? '输入片名和年份查找 BT 版本。' : '暂未找到匹配的 BT 片源。'),
      ActionRow(
        movie.isEpisode ? '查找本集 BT 版本' : '查找其他 BT 版本',
        detail: title?.providers.join(' / ') ?? '',
        onTap: _torrent,
      ),
      if (!movie.personal && !movie.isEpisode)
        ActionRow(
          '批量核验 BT',
          onTap: () async {
            await showVerification(context, desk);
            if (mounted) setState(() {});
          },
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    // Measured dimensions take precedence over the advertised BT quality.
    // A release should never appear in two different grade filters.
    final grades = <int>{if (grade > 0) grade};
    final List<Widget> rows;
    if (btTab) {
      final current = session.bt ? session.source : null;
      final seen = <String>{};
      if (current != null) {
        if (!movie.isEpisode) grades.add(current.tier);
        if (session.torrent?.fingerprint case final id?) seen.add(id);
      }
      final editions = [
        if (!movie.personal && !movie.isEpisode)
          for (final e in desk.editions(movie))
            if (seen.add(e.measurement.fingerprint)) e,
      ];
      final candidates = [
        for (final row in options)
          if (row.fingerprint == null || seen.add(row.fingerprint!)) row,
      ];
      grades.addAll(editions.map((e) => e.route.tier));
      grades.addAll(candidates.map((o) => o.tier));
      rows = _btRows(current, editions, candidates);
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
  const _Captions(this.session, this.speech);
  final Screening session;
  final SpeechController speech;
  @override
  State<_Captions> createState() => _CaptionsState();
}

class _CaptionsState extends State<_Captions> {
  Screening get session => widget.session;
  CaptionSession get ai => session.captions!;
  String issue = '';

  Future<void> act(Future<void> Function() action) async {
    try {
      if (widget.speech.active) widget.speech.stop();
      await action();
      if (mounted) setState(() => issue = '');
    } catch (e) {
      if (mounted) setState(() => issue = errorText(e));
    }
  }

  Future<void> _listen() async {
    try {
      final started = await widget.speech.toggle(context, profile: () => ai.api ?? ai.vault.current);
      if (!mounted) return;
      if (started) await ai.select(null);
      if (mounted) setState(() => issue = '');
    } catch (_) {
      if (!mounted) return;
      widget.speech.stop();
      setState(() => issue = '无法启用语音听译，请检查服务设置。');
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

  Future<void> _files() => sideSheet<void>(
    context,
    (ctx) => AnimatedBuilder(
      animation: session,
      builder: (context, child) {
        final delay = session.state.delay;
        return Panel.list('文件与时间', [
          ActionRow(
            '导入字幕文件',
            detail: 'SRT · WebVTT · ASS · SSA',
            icon: Icons.note_add_outlined,
            onTap: () {
              Navigator.pop(ctx);
              session.window.pick(subtitle: true);
            },
          ),
          Section('字幕延迟 · ${delay.toStringAsFixed(1)} 秒'),
          Wrap(
            spacing: 7,
            runSpacing: 7,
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

  Future<void> _preview(List<MediaTrack> subs) async {
    if (ai.mode == CaptionMode.text) {
      await ai.select(session.state.selected('sub'));
      return;
    }
    if (ai.api == null) {
      throw const FormatException('请先选择或配置字幕翻译 API。');
    }
    final choices = subs.where((track) => track.text).toList();
    final selected = choices.where((track) => track.selected).firstOrNull;
    if (selected != null) {
      await ai.select(selected, translate: true);
      return;
    }
    final source = ai.previewSource;
    if (source != null) {
      await ai.openCaption(source, translate: true);
      return;
    }
    if (choices.isEmpty) {
      throw const FormatException('没有可预译的文字字幕。请选择随片字幕或导入字幕文件。');
    }
    final track = await sideSheet<MediaTrack>(
      context,
      (ctx) => Panel.list('选择文字轨', [
        for (final item in choices)
          ActionRow(
            item.label,
            detail: item.external ? '外挂或随片字幕' : '内置字幕预译',
            chosen: item.selected,
            onTap: () => Navigator.pop(ctx, item),
          ),
      ]),
    );
    if (track != null && mounted) await ai.select(track, translate: true);
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: session,
    builder: (context, child) {
      final subs = session.state.tracks.where((t) => t.type == 'sub').toList();
      return Panel.list('字幕与翻译', [
        Row(
          children: [
            Pill('关闭翻译', ai.api == null, () => act(() => ai.changeApi(null))),
            const SizedBox(width: 6),
            Pill('选择 API', ai.api != null, () => act(_api)),
            const Spacer(),
            TextButton(onPressed: _files, child: const Text('文件与时间')),
          ],
        ),
        if (ai.api case final selected?)
          ActionRow(
            selected.name,
            detail: sentence([selected.vendor, selected.model]),
            onTap: () => act(_api),
          ),
        const SizedBox(height: 10),
        ActionRow(
          '提前预译',
          chosen: ai.mode == CaptionMode.text,
          onTap: () => act(() => _preview(subs)),
        ),
        AnimatedBuilder(
          animation: widget.speech,
          builder: (context, _) => ActionRow(
            widget.speech.active ? '停止语音听译' : '语音听译',
            detail: widget.speech.status,
            chosen: widget.speech.active,
            onTap: _listen,
          ),
        ),
        if (ai.status.isNotEmpty) Hint(ai.status),
        if (issue.isNotEmpty) Hint(issue, warning: true),
        const Section('字幕轨'),
        ActionRow(
          '关闭字幕',
          chosen:
              !widget.speech.active &&
              ai.mode == CaptionMode.original &&
              session.state.selected('sub') == null,
          onTap: () => act(() => ai.select(null)),
        ),
        if (subs.isEmpty && ai.pending.isEmpty) const Hint('暂无字幕轨'),
        for (final track in subs)
          ActionRow(
            track.label,
            detail: sentence([track.external ? '外挂或随片字幕' : '内置字幕', track.codec]),
            chosen: track.selected && ai.mode == CaptionMode.original,
            onTap: () => act(() => ai.select(track)),
          ),
        for (final track in ai.pending)
          ActionRow(
            track.label,
            detail: sentence(['随片字幕', track.language]),
            onTap: () => act(() => ai.openCaption(track)),
          ),
        TextButton(
          onPressed: () => act(() => ai.manageApi(() => showApiSettings(context, ai.vault))),
          child: const Text('管理翻译 API'),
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
        child: Text(label),
      ),
    ),
  );
}
