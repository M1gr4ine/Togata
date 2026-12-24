part of 'player.dart';

extension _Menus on PlayerViewState {
  Future<void> _info() => _drawer(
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

  Future<void> _audio() => _drawer(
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
  );

  Future<void> _speed() => _drawer(
    (ctx) => AnimatedBuilder(
      animation: session,
      builder: (ctx, child) => Panel.list('播放速度', [
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(
              onPressed: session.speed > .5 ? () => session.rate(session.speed - .25) : null,
              icon: const Icon(Icons.remove_rounded),
            ),
            SizedBox(
              width: 125,
              child: Text(rateText(session.speed), style: headline(43), textAlign: TextAlign.center),
            ),
            IconButton(
              onPressed: session.speed < 3 ? () => session.rate(session.speed + .25) : null,
              icon: const Icon(Icons.add_rounded),
            ),
          ],
        ),
        const SizedBox(height: 18),
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            for (double n = .5; n <= 3; n += .25)
              Pill(rateText(n), session.speed == n, () => session.rate(n)),
          ],
        ),
        const Hint('英文逗号、句号每次调节 0.25 倍。'),
      ]),
    ),
  );

  Future<void> _quality() => _overlay(() async {
    final selection = await sideSheet<Ticket>(context, (ctx) => _Routes(session, widget.open));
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

  Future<void> _captionMenu() => _drawer((ctx) => _Captions(session));
}

class _Routes extends StatefulWidget {
  const _Routes(this.session, this.open);
  final Screening session;
  final Future<void> Function() open;
  @override
  State<_Routes> createState() => _RoutesState();
}

class _RoutesState extends State<_Routes> {
  Screening get session => widget.session;
  FilmDesk get desk => session.desk;
  late Film movie;
  BtTitle? title;
  List<BtOption> options = [];
  String issue = '';
  StreamSubscription<OnlineUpdate>? _direct;
  WorkerCall? _checking;
  int _choice = 0;
  String checking = '';
  bool loading = false;

  @override
  void initState() {
    super.initState();
    movie = session.film;
    if (!movie.personal) {
      _findBt();
      if (desk.enabled.isNotEmpty) _findDirect();
    }
  }

  void _findDirect() {
    loading = true;
    _direct = desk
        .resolve(movie, 0)
        .listen(
          (event) {
            if (!mounted) return;
            if (event.film != null) setState(() => movie = desk.current(movie));
            if (event.issue != null && issue.isEmpty) setState(() => issue = '${event.name}：${event.issue}');
          },
          onDone: () {
            if (mounted) setState(() => loading = false);
          },
          onError: (Object e) {
            if (mounted) setState(() => issue = errorText(e));
          },
        );
  }

  Future<void> _findBt() async {
    try {
      final catalog = await desk.torrents();
      if (!mounted) return;
      setState(
        () => title = desk.bookmark(movie) ?? catalog.match(movie) ?? catalog.match(movie, upgrade: true),
      );
      if (title == null || !session.bt) return;
      final rows = await catalog.versions(title!);
      if (mounted)
        setState(() => options = rows.where((o) => o.fingerprint != session.torrent?.fingerprint).toList());
    } catch (e) {
      if (mounted) setState(() => issue = errorText(e));
    }
  }

  @override
  void dispose() {
    _direct?.cancel();
    _checking?.cancel();
    super.dispose();
  }

  void _choose(Ticket selection) {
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

  // A playlist's RESOLUTION is only a hint. Check a new rendition and its
  // timeline while the current decoder and relay are still playing.
  Future<void> _grade(int tier) async {
    final choice = ++_choice;
    final label = tier == 0 ? '最高画质' : qualityName(tier);
    setState(() {
      checking = '正在核对 $label';
      issue = '';
    });
    try {
      await _checking?.cancel();
      if (!mounted || choice != _choice) return;
      final length = session.state.duration.round();
      bool matches(MovieSource route) =>
          route.knownSize &&
          (tier == 0 || route.tier == tier) &&
          sameRendition(length, route.durationSeconds);
      final routes = desk.routes(movie, all: true);
      MovieSource? best = rankSources(routes.where(matches), preferredTier: tier).firstOrNull;
      final masters = routes.where(
        (s) =>
            s.hls &&
            s.targetHeight != tier &&
            (tier == 0 || s.availableTiers.contains(tier) || s.measuredTiers.contains(tier)),
      );
      Object? failure;
      for (final master in masters.take(4)) {
        if (best != null && tier > 0) break;
        if (best != null && !master.availableTiers.any((v) => v > best!.tier)) continue;
        final probe = _checking = desk.request('check', master, tier);
        try {
          final data = await probe.result;
          if (!mounted || choice != _choice) return;
          final route = desk.measured(master, data).copyWith(targetHeight: tier);
          if (!matches(route) ||
              !sameRendition(master.durationSeconds, route.durationSeconds) ||
              movie.origin == 'Community' && route.durationSeconds < 1200)
            continue;
          if (!movie.personal) desk.index.observe(route);
          if (best == null || best.tier < route.tier) best = route;
        } on WorkerProblem catch (e) {
          if (!mounted || choice != _choice) return;
          failure = e;
        }
      }
      final lateMatch = rankSources(
        desk.routes(movie, all: true).where(matches),
        preferredTier: tier,
      ).firstOrNull;
      if (lateMatch != null && (best == null || lateMatch.tier > best.tier)) best = lateMatch;
      if (best != null) {
        _choose(Ticket(movie, route: best, tier: tier));
        return;
      }
      final edition = desk.editions(movie).where((e) => e.route.tier == tier).firstOrNull;
      if (edition != null) {
        if (await confirmEdition(context, desk, edition) && mounted && choice == _choice) {
          _choose(Ticket(movie, edition: edition));
        }
        return;
      }
      issue = failure == null ? '暂时没有核实到 $label 的同版线路。' : errorText(failure);
    } finally {
      if (mounted && choice == _choice)
        setState(() {
          _checking = null;
          checking = '';
        });
    }
  }

  Future<void> _torrent() async {
    final selected = await chooseTorrent(
      context,
      desk,
      movie,
      title: title,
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
        const Hint('P2P 会向节点公开 IP，也可能上传已接收的分片。请只播放有权分享的内容。'),
      ], footer: FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认切换'))),
    );
    if (mounted && accepted == true)
      _choose(Ticket(movie, bt: option, listing: desk.bt!.listingFor(title!, option)));
  }

  @override
  Widget build(BuildContext context) {
    final direct = desk.routes(movie, all: true);
    final bt = desk.editions(movie);
    final current = session.source;
    final measured = {for (final edition in bt) edition.measurement.fingerprint};
    final grades = {...desk.grades(movie), if (session.tier > 0) session.tier}.toList()
      ..sort((a, b) => b - a);
    final candidates = {
      for (final route in direct)
        if (route.hls) ...route.availableTiers,
    }.difference(grades.toSet()).toList()..sort((a, b) => b - a);
    return Panel.list('播放画质', [
      if (session.ready)
        Hint('实测 ${session.state.width} × ${session.state.height}  ·  ${session.state.decoder}'),
      if (session.original case final ticket?)
        ActionRow(
          '返回原直连',
          detail: '从 ${clockText(ticket.position ?? 0)} 继续',
          icon: Icons.undo_rounded,
          onTap: () => _choose(ticket),
        ),
      if (grades.isNotEmpty || candidates.isNotEmpty)
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            if (direct.length > 1 || candidates.isNotEmpty || direct.any((s) => s.hls))
              Pill('自动', false, () => _grade(0)),
            for (final grade in grades) Pill(qualityName(grade), session.tier == grade, () => _grade(grade)),
            for (final grade in candidates) Pill('核对 ${qualityName(grade)}', false, () => _grade(grade)),
          ],
        ),
      if (checking.isNotEmpty) Hint(checking),
      if (issue.isNotEmpty) Hint(issue, warning: true),
      if (loading || checking.isNotEmpty)
        const Padding(padding: EdgeInsets.only(top: 13), child: LinearProgressIndicator(minHeight: 2)),
      if (direct.isNotEmpty) ...[
        const Section('直连线路'),
        for (final row in direct)
          ActionRow(
            sourceName(row),
            detail: sourceDetail(row),
            chosen: !session.bt && current?.url == row.url,
            onTap: () => _choose(Ticket(movie, route: row)),
          ),
      ],
      if (!movie.personal) ...[
        const Section('BT 片源'),
        for (final entry in bt)
          ActionRow(
            sourceName(entry.route),
            detail: sourceDetail(entry.route),
            chosen: entry.measurement.fingerprint == session.torrent?.fingerprint,
            onTap: () async {
              if (await confirmEdition(context, desk, entry) && mounted)
                _choose(Ticket(movie, edition: entry));
            },
          ),
        for (final row in options.where((r) => !measured.contains(r.fingerprint)))
          ActionRow(
            row.name,
            detail: sentence([
              row.provider,
              '标称 ${row.quality}',
              row.size ?? '',
              if (row.seeds != null) '站报做种 ${row.seeds}',
            ]),
            onTap: () => _release(row),
          ),
        ActionRow('查找其他 BT 版本', detail: title?.providers.join(' / ') ?? '按原名与年份查找', onTap: _torrent),
        ActionRow(
          '批量核验 BT',
          onTap: () async {
            await showVerification(context, desk);
            if (mounted) setState(() {});
          },
        ),
      ],
      ActionRow('打开其他影片', icon: Icons.folder_open_rounded, onTap: widget.open),
    ]);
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
      if (vault.profiles.isEmpty) return;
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
          const Hint('负数让字幕提前，正数让字幕延后。'),
        ]);
      },
    ),
  );

  Future<void> _preview(List<MediaTrack> subs) async {
    if (ai.mode == CaptionMode.text || ai.mode == CaptionMode.buffered) {
      await ai.select(session.state.selected('sub'));
      return;
    }
    final choices = subs
        .where((t) => t.text && captionRank(t) < 300 && (ai.api != null || english(t)))
        .toList();
    final source = ai.previewSource;
    if (source != null && !subs.any((t) => t.selected)) {
      await ai.openCaption(source, translate: true);
      return;
    }
    if (choices.isEmpty) {
      await ai.listen(buffered: true);
      return;
    }
    final preferred = choices.where((t) => t.selected && t.external).firstOrNull;
    if (preferred != null) {
      await ai.select(preferred, translate: true);
      return;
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
        ActionRow(
          '改用缓存音频',
          onTap: () {
            Navigator.pop(ctx);
            act(() => ai.listen(buffered: true));
          },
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
      return Panel.list('字幕与听译', [
        Row(
          children: [
            Pill('本地', ai.api == null, () => act(() => ai.changeApi(null))),
            const SizedBox(width: 6),
            Pill('API', ai.api != null, () => act(_api)),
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
          detail: '优先翻译文字字幕，没有可读文本时预读当前音轨。',
          chosen: ai.mode == CaptionMode.text || ai.mode == CaptionMode.buffered,
          onTap: () => act(() => _preview(subs)),
        ),
        ActionRow(
          '实时听译',
          detail: 'Whisper 只听当前播放器的声音。',
          chosen: ai.mode == CaptionMode.live,
          onTap: () => act(() => ai.mode == CaptionMode.live ? ai.select(null) : ai.listen(buffered: false)),
        ),
        if (ai.status.isNotEmpty) Hint(ai.status),
        if (issue.isNotEmpty) Hint(issue, warning: true),
        if (ai.api != null) const Hint('只发送当前进度附近的短文本，服务商可能计费。'),
        const Section('字幕轨'),
        ActionRow(
          '关闭字幕',
          chosen: ai.mode == CaptionMode.original && session.state.selected('sub') == null,
          onTap: () => act(() => ai.select(null)),
        ),
        if (subs.isEmpty && ai.pending.isEmpty) const Hint('没有字幕轨。可导入文件或使用听译。'),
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
