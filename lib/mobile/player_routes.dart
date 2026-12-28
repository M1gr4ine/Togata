part of 'player.dart';

/// Routes keep their indices across filters, lookups, and failed opens. A BT
/// option stays with its own row: different providers can share one magnet
/// but supply different manifests. Mixed menus may also contain direct URLs.
class _MobileChoices {
  _MobileChoices(MobilePlayerPage page) : routes = [...page.routes] {
    final remaining = page.versions.toList();
    for (final (i, source) in routes.indexed) {
      if (source.provider != 'BT') continue;
      final matches = remaining.where((item) => item.magnet == source.url);
      final option =
          matches.where((item) => item.name == source.label).firstOrNull ??
          (page.film.isEpisode ? null : matches.firstOrNull);
      if (option != null) {
        versions[i] = option;
        remaining.remove(option);
      }
    }
    for (final route in page.film.sources) {
      if (route.provider != 'BT' && page.library.internalUrl(page.film, route) != null) add(route);
    }
  }

  final List<MovieSource> routes;
  final versions = <int, BtOption>{};

  int add(MovieSource source, {BtOption? option}) {
    final existing = routes.indexed
        .where(
          (row) =>
              row.$2.url == source.url &&
              versions[row.$1]?.provider == option?.provider &&
              versions[row.$1]?.episodeFile == option?.episodeFile,
        )
        .firstOrNull;
    final index = existing?.$1 ?? routes.length;
    if (existing == null) routes.add(source);
    if (option != null) versions[index] = option;
    return index;
  }

  void applyChecks(List<BtEdition> editions) {
    for (final (i, source) in routes.indexed) {
      final option = versions[i];
      if (option == null || source.measured) continue;
      final checked = editions.where((edition) => edition.matches(option)).firstOrNull;
      if (checked != null) routes[i] = checked.route.copyWith(url: source.url, label: source.label);
    }
  }
}

class _MobileRoutePicker extends StatefulWidget {
  const _MobileRoutePicker(this.library, this.film, this.choices, this.current);

  final MobileLibrary library;
  final Film film;
  final _MobileChoices choices;
  final int current;

  @override
  State<_MobileRoutePicker> createState() => _MobileRoutePickerState();
}

class _MobileRoutePickerState extends State<_MobileRoutePicker> {
  late bool bt = widget.choices.routes[widget.current].provider == 'BT';
  int tier = 0;
  bool loadingBt = false;
  String btMessage = '', directMessage = '';
  StreamSubscription<OnlineUpdate>? lookup;

  @override
  void initState() {
    super.initState();
    if (!widget.film.isEpisode && widget.choices.versions.isNotEmpty && widget.film.durationSeconds >= 3600) {
      unawaited(_checks());
    }
  }

  Future<void> _checks() async {
    try {
      final quality = mobileQuality(widget.library);
      await quality.load();
      if (mounted) setState(() => widget.choices.applyChecks(quality.editions(widget.film)));
    } on Exception {
      // A listing without a current check is still available with confirmation.
    }
  }

  @override
  void dispose() {
    if (lookup != null) {
      unawaited(lookup!.cancel());
      unawaited(cancelMobileProbes().catchError((Object _) {}));
    }
    super.dispose();
  }

  Future<void> _findBt() async {
    final library = widget.library, film = widget.film;
    if (film.isEpisode) {
      final option = await chooseEpisodeBt(context, film, library.torrents);
      if (!mounted || option == null) return;
      final source = MovieSource(provider: 'BT', url: option.magnet, label: option.name, tier: option.tier);
      final index = widget.choices.add(source, option: option);
      Navigator.pop(context, index);
      return;
    }
    setState(() {
      loadingBt = true;
      btMessage = '正在查找 BT 版本…';
    });
    try {
      final quality = mobileQuality(library);
      final catalog = await quality.load();
      if (!mounted) return;
      final title =
          catalog.titleForBookmark(film) ?? catalog.match(film) ?? catalog.match(film, upgrade: true);
      final options = title == null ? const <BtOption>[] : await catalog.versions(title);
      if (!mounted) return;
      var found = false;
      for (final option in options) {
        final source = MovieSource(provider: 'BT', url: option.magnet, label: option.name, tier: option.tier);
        if (library.internalUrl(film, source) == null) continue;
        found = true;
        widget.choices.add(source, option: option);
      }
      widget.choices.applyChecks(quality.editions(film, title: title));
      btMessage = found ? '' : '未找到可用的 BT 版本。';
    } on Exception {
      if (mounted) btMessage = '查找失败，请稍后重试。';
    } finally {
      if (mounted) setState(() => loadingBt = false);
    }
  }

  void _findDirect() {
    final library = widget.library, film = widget.film;
    final enabled = library.enabled;
    if (enabled.isEmpty) {
      setState(() => directMessage = '请先在「我的」启用普通片源。');
      return;
    }
    final custom = library.profile.custom;
    final target = tier > 0 ? tier : library.profile.filterTier;
    final updates = film.indexed
        ? library.catalog.resolve(film, enabled: enabled, custom: custom, targetHeight: target)
        : library.catalog.searchOnline(
            film.title,
            exact: film,
            enabled: enabled,
            custom: custom,
            targetHeight: target,
          );
    var found = false;
    setState(() => directMessage = '正在查找和核验普通片源…');
    lookup = updates.listen(
      (update) {
        if (!mounted) return;
        for (final source in update.film?.sources ?? const <MovieSource>[]) {
          if (!source.verified || source.provider == 'BT' || library.internalUrl(film, source) == null)
            continue;
          found = true;
          setState(() => widget.choices.add(source));
        }
      },
      onError: (Object _) {
        if (mounted) setState(() => directMessage = '部分站点查找失败。');
      },
      onDone: () {
        if (mounted)
          setState(() {
            lookup = null;
            directMessage = found ? '' : '未找到已核验的普通线路。';
          });
      },
    );
  }

  int _grade(MovieSource route) => route.knownSize || route.provider == 'BT' ? route.tier : 0;

  Widget _row(int i, MovieSource source) {
    final option = widget.choices.versions[i];
    final detail = [
      if (option != null) option.details else if (source.provider.isNotEmpty) source.provider,
      if (source.hls) 'HLS',
      if (source.knownSize)
        '实测 ${source.quality}'
      else if (bt && option == null && source.tier > 0)
        '标称 ${qualityName(source.tier)}',
      if (source.durationSeconds > 0) mobileTime(source.durationSeconds * 1000),
    ];
    return ActionRow(
      source.label.isEmpty ? '线路 ${i + 1}' : source.label,
      detail: detail.join(' · '),
      chosen: i == widget.current,
      onTap: () => Navigator.pop(context, i),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.choices.routes.indexed.where((row) => (row.$2.provider == 'BT') == bt);
    final grades = {
      for (final (_, route) in rows)
        if (_grade(route) > 0) _grade(route),
    }.toList()..sort((a, b) => b.compareTo(a));
    final pending = bt ? loadingBt : lookup != null;
    final message = bt ? btMessage : directMessage;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final tab in [false, true])
              Pill(
                tab ? 'BT 片源' : '普通片源',
                bt == tab,
                () => setState(() {
                  bt = tab;
                  tier = 0;
                }),
              ),
          ],
        ),
        if (grades.isNotEmpty) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final grade in [0, ...grades])
                Pill(
                  grade == 0 ? '全部' : qualityName(grade),
                  grade == tier,
                  () => setState(() => tier = grade),
                ),
            ],
          ),
        ],
        const SizedBox(height: 10),
        for (final (i, route) in rows)
          if (tier == 0 || _grade(route) == tier) _row(i, route),
        if (message.isNotEmpty) Text(message, style: const TextStyle(color: paper)),
        if (!widget.film.personal && !pending)
          ActionRow(
            bt ? '查找 BT 版本' : '重新查找普通片源',
            icon: Icons.search_rounded,
            onTap: bt ? _findBt : _findDirect,
          ),
      ],
    );
  }
}
