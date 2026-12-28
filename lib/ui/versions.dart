import 'dart:async';
import 'dart:isolate';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../desk.dart';
import '../player/bt_probe.dart';
import '../player/ticket.dart';
import 'artwork.dart';
import 'bt_network.dart';
import 'download.dart';
import 'episode_bt.dart';
import 'theme.dart';

String sourceName(MovieSource source) => sentence([
  source.knownSize
      ? source.quality
      : source.hls
      ? 'HLS'
      : '原片',
  source.label.isEmpty ? source.provider : source.label,
]);

String sourceDetail(MovieSource source) => sentence([
  if (source.knownSize) '${source.width} × ${source.height}',
  if (source.durationSeconds > 0) clockText(source.durationSeconds),
  source.codec,
  source.hdr,
  if (source.bytes > 0) readableBytes(source.bytes),
  if (source.megabits > 0) '${source.megabits.toStringAsFixed(1)} Mbps',
  if (source.openingKbps > 0) '首段 ${(source.openingKbps / 1000).toStringAsFixed(1)} Mbps',
  if (source.frequentResets) '时间轴重置 ${source.discontinuities} 次',
  if (source.verified) '已核实',
]);

const _peerNote = '将连接 BT 节点，可能公开 IP 并上传分片。';

Future<bool> confirmEpisodeBt(BuildContext context, BtOption option, {bool switching = false}) async {
  final action = switching ? '确认切换' : '开始 BT 播放';
  final agreed = await sideSheet<bool>(
    context,
    (ctx) => Panel.list(
      switching ? '确认切换' : '确认 BT 播放',
      [
        Section(option.name),
        Hint(option.provider),
        if (switching) const Hint('切换后将从本集开头播放。', warning: true),
        const Hint(_peerNote),
      ],
      footer: FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(action)),
    ),
  );
  return agreed == true;
}

Future<Ticket?> chooseEpisodeTorrent(
  BuildContext context,
  FilmDesk desk,
  Film episode, {
  bool switching = false,
  double? position,
}) async {
  final option = await chooseEpisodeBt(context, episode, desk.torrents);
  if (option == null || !context.mounted) return null;
  if (!await confirmEpisodeBt(context, option, switching: switching)) return null;
  final previous = desk.profile.resumeSource(episode);
  final resume = previous != null && previous.bt && previous.fingerprint == option.fingerprint;
  return Ticket(episode, bt: option, position: switching ? 0 : position ?? (resume ? null : 0));
}

Future<bool> confirmEdition(
  BuildContext context,
  FilmDesk desk,
  BtEdition edition, {
  int previousSeconds = 0,
}) async {
  final restart = !sameRendition(previousSeconds, edition.measurement.seconds);
  if (!restart && desk.profile.directVerifiedBt) return true;
  final selection = await sideSheet<bool>(
    context,
    (ctx) => Panel.list(restart ? '确认切换' : '播放已核验 BT 版本', [
      Section(edition.measurement.title),
      Hint(sourceDetail(edition.route)),
      if (restart) const Hint('这个版本与当前影片的片长不同，切换后将从头播放。', warning: true),
      const Hint(_peerNote),
      ActionRow(
        restart ? '确认切换' : '仅这一次',
        icon: Icons.play_arrow_rounded,
        onTap: () => Navigator.pop(ctx, false),
      ),
      if (!restart)
        ActionRow('以后直接播放已核验版本', onTap: () => Navigator.pop(ctx, true)),
    ]),
  );
  if (selection == true) {
    desk.profile.directVerifiedBt = true;
    await desk.profile.save();
  }
  return selection != null;
}

Future<Ticket?> chooseTorrent(
  BuildContext context,
  FilmDesk desk,
  Film? movie, {
  BtTitle? title,
  String query = '',
  BtFilter filter = const BtFilter(),
  double? position,
  bool switching = false,
  bool downloading = false,
  String? exclude,
}) => sideSheet<Ticket>(
  context,
  (ctx) => _Versions(desk, movie, title, query, filter, position, switching, downloading, exclude),
);

class _Versions extends StatefulWidget {
  const _Versions(
    this.desk,
    this.movie,
    this.title,
    this.query,
    this.filter,
    this.position,
    this.switching,
    this.downloading,
    this.exclude,
  );
  final FilmDesk desk;
  final Film? movie;
  final BtTitle? title;
  final String query;
  final BtFilter filter;
  final double? position;
  final bool switching, downloading;
  final String? exclude;
  @override
  State<_Versions> createState() => _VersionsState();
}

class _VersionsState extends State<_Versions> {
  late final TextEditingController search;
  late final String movieTerm;
  BtVersionSource? selected;
  BtTitle? title;
  final results = <BtVersionSource, List<BtOption>>{};
  final pending = <BtVersionSource>{};
  final errors = <BtVersionSource, String>{};
  List<BtOption> direct = [];
  String message = '';
  String? submitted;
  bool opening = false;
  int request = 0;
  FilmDesk get desk => widget.desk;
  Film? get movie {
    final film = widget.movie;
    if (film == null) return null;
    final input = search.text.trim();
    if (film.id.startsWith('bt-magnet:')) return btMagnetId(input) == film.id ? film : null;
    return input == movieTerm ? film : null;
  }

  Iterable<BtVersionSource> get sources => selected == null ? BtVersionSource.values : [selected!];

  @override
  void initState() {
    super.initState();
    final film = widget.movie;
    final name = film == null
        ? ''
        : film.originalTitle.isEmpty
        ? film.title
        : film.originalTitle;
    movieTerm = film != null && film.year > 0 ? '$name ${film.year}' : name;
    search = TextEditingController(text: widget.query.isEmpty ? movieTerm : widget.query);
    if (widget.filter.russian) selected = BtVersionSource.russian;
    if (widget.title != null || film != null || looksLikeBtInput(widget.query)) _load(initial: true);
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  // Change the request generation only when the query changes. Source switches
  // share the same results, even when one directory is still responding.
  void _reset() {
    request++;
    opening = false;
    title = null;
    submitted = null;
    message = '';
    results.clear();
    pending.clear();
    errors.clear();
    direct = [];
  }

  void _select(BtVersionSource? source) {
    if (source == selected) return;
    setState(() => selected = source);
    _fetchMissing();
  }

  void _fetchMissing() {
    final input = submitted;
    if (input == null || looksLikeBtInput(input)) return;
    for (final source in sources) {
      if (!results.containsKey(source) && !errors.containsKey(source) && pending.add(source)) {
        unawaited(_fetch(source, input, request));
      }
    }
  }

  Future<void> _fetch(BtVersionSource source, String input, int id) async {
    try {
      final catalog = await desk.torrents();
      if (!mounted || id != request) return;
      final filter = BtFilter(
        tier: widget.filter.tier,
        upgrades: widget.filter.upgrades,
        russian: source == BtVersionSource.russian,
      );
      final match = title;
      final List<BtOption> next;
      if (match != null) {
        next = await catalog.versions(match, filter: filter, source: source);
      } else {
        final parsed = splitTitle(input);
        next = await catalog.findVersions(parsed.title, parsed.year, russian: filter.russian);
      }
      if (!mounted || id != request) return;
      results[source] = next.where((option) {
        if (!source.includes(option.provider)) return false;
        if (filter.tier != 0 && option.tier != filter.tier) return false;
        if (filter.upgrades &&
            movie != null &&
            widget.title != null &&
            !filter.allows(widget.title!, option.tier))
          return false;
        return widget.exclude == null || option.fingerprint != widget.exclude;
      }).toList();
    } catch (e) {
      if (mounted && id == request) errors[source] = errorText(e);
    } finally {
      if (mounted && id == request) setState(() => pending.remove(source));
    }
  }

  Future<void> _load({bool initial = false}) async {
    final input = search.text.trim();
    setState(() {
      _reset();
      opening = true;
    });
    final id = request;
    try {
      final catalog = await desk.torrents();
      if (!mounted || id != request) return;
      final film = movie;
      List<BtOption> next;
      if (input.toLowerCase().startsWith('magnet:')) {
        final magnet = cleanMagnet(input, webSeed: desk.profile.btNetwork.webSeed);
        if (magnet == null) {
          throw const FormatException('磁力链接中的 BTIH 或 BTMH 标识无效或有冲突。');
        }
        next = [BtOption(name: film?.title ?? '磁力影片', provider: '磁力', quality: '', magnet: magnet)];
      } else if (p.isAbsolute(input) && input.toLowerCase().endsWith('.torrent')) {
        next = [
          BtOption(name: p.basenameWithoutExtension(input), provider: '本机', quality: '', magnet: input),
        ];
      } else if (btDirectoryHost(input).isNotEmpty) {
        next = await catalog.directory(input);
      } else {
        if (initial) {
          title = widget.title ?? (film == null ? null : desk.bookmark(film) ?? catalog.match(film));
        }
        if (title == null && (!isSearchTerm(input) || looksLikeBtInput(input))) {
          throw const FormatException('请输入片名和年份、磁力链接或目录详情链接。');
        }
        submitted = input;
        _fetchMissing();
        return;
      }
      if (!mounted || id != request) return;
      submitted = input;
      direct = next
          .where((option) => widget.exclude == null || option.fingerprint != widget.exclude)
          .toList();
      if (direct.length == 1 && {'本机', '磁力'}.contains(direct.first.provider)) await _confirm(direct.first);
    } catch (e) {
      if (mounted && id == request) message = errorText(e);
    } finally {
      if (mounted && id == request) setState(() => opening = false);
    }
  }

  String _option(BtOption option) => sentence([
    option.provider,
    if (option.quality.isNotEmpty) '标称 ${option.quality}',
    option.size ?? '',
    if (option.seeds != null) '站报做种 ${option.seeds}',
  ]);

  BtEdition? _verified(BtOption option) {
    final film = movie;
    return film == null ? null : desk.editions(film).where((e) => e.matches(option)).firstOrNull;
  }

  Future<void> _confirm(BtOption option) async {
    final measured = _verified(option);
    if (measured != null && !widget.downloading) {
      final previous = widget.switching ? movie?.durationSeconds ?? 0 : 0;
      if (!await confirmEdition(context, desk, measured, previousSeconds: previous) || !mounted) return;
    } else {
      List<String>? mirrors = const [];
      final confirmTitle = widget.switching ? '确认切换' : '确认 BT 播放';
      final action = widget.switching ? '确认切换' : '开始 BT 播放';
      final answer = await sideSheet<List<String>>(
        context,
        (ctx) => Panel.list(
          widget.downloading ? '确认 BT 下载' : confirmTitle,
          [
            Section(option.name),
            Hint(_option(option)),
            if (widget.switching) const Hint('站点标称的版本可能是不同剪辑，切换后从头播放。', warning: true),
            Hint(widget.downloading ? btDownloadNotice : _peerNote),
            if (measured == null && desk.profile.btNetwork.webSeed) BtMirrorField((urls) => mirrors = urls),
          ],
          footer: FilledButton(
            onPressed: () {
              if (mirrors != null) Navigator.pop(ctx, mirrors);
            },
            child: Text(widget.downloading ? '开始下载' : action),
          ),
        ),
      );
      if (answer == null || !mounted) return;
      option = option.withMirrors(answer);
    }
    final magnetId = btMagnetId(option.magnet);
    final chosenFilm =
        movie ??
        title?.film ??
        Film(
          title: option.name,
          id: magnetId ?? 'bt-file:${stableId(option.magnet.toUpperCase())}',
          indexed: true,
          personal: true,
          origin: 'Personal',
        );
    final listing = title == null ? null : desk.bt!.listingFor(title!, option);
    Navigator.pop(
      context,
      Ticket(
        chosenFilm,
        bt: option,
        edition: measured,
        listing: listing,
        position: widget.switching && measured == null || movie == null && option.fromDirectory
            ? 0
            : widget.position,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDirect = looksLikeBtInput(search.text.trim());
    final busy = opening || sources.any(pending.contains);
    final choices = isDirect
        ? direct
        : ([for (final source in sources) ...?results[source]]..sort(compareBtOptions));
    final failures = [
      for (final s in sources)
        if (errors[s] case final problem?) '${s.label} · $problem',
    ];
    return Panel.list(widget.downloading ? '选择 BT 下载版本' : 'BT 片源', [
      if (widget.movie != null) ...[Section(widget.movie!.title), Hint(meta(widget.movie!))],
      TextField(
        controller: search,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
        decoration: const InputDecoration(hintText: '原名 年份、磁力或目录详情链接'),
        onChanged: (_) => setState(_reset),
        onSubmitted: (_) => _load(),
      ),
      const SizedBox(height: 8),
      Row(
        children: [
          Expanded(
            child: isDirect
                ? const Hint('使用输入的链接或文件')
                : Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      Pill('全部', selected == null, () => _select(null)),
                      for (final source in BtVersionSource.values)
                        Pill(source.label, selected == source, () => _select(source)),
                    ],
                  ),
          ),
          const SizedBox(width: 8),
          FilledButton(onPressed: busy ? null : () => _load(), child: const Text('查找版本')),
        ],
      ),
      const SizedBox(height: 14),
      if (busy) const LinearProgressIndicator(minHeight: 2),
      if (message.isNotEmpty) Hint(message, warning: true),
      for (final failure in failures) Hint(failure, warning: true),
      if (submitted != null && !busy && choices.isEmpty && failures.isEmpty && message.isEmpty)
        Hint(
          !isDirect && selected != null
              ? '${selected!.label} 没有符合条件的版本。'
              : '未找到其他版本，试试英文原名和年份。',
        ),
      for (final option in choices)
        ActionRow(
          option.name,
          maxLines: 3,
          detail: sentence([_option(option), if (_verified(option) case final e?) sourceDetail(e.route)]),
          chosen: _verified(option) != null,
          onTap: () => _confirm(option),
        ),
    ]);
  }
}

Future<void> showVerification(BuildContext context, FilmDesk desk) =>
    sideSheet<void>(context, (ctx) => _Verification(desk));

class _Verification extends StatefulWidget {
  const _Verification(this.desk);
  final FilmDesk desk;
  @override
  State<_Verification> createState() => _VerificationState();
}

class _VerificationState extends State<_Verification> {
  FilmDesk get desk => widget.desk;
  List<BtTarget> queue = [];
  ProbeBatch? active;
  String status = '整理本机目录…';
  final tried = <String>{};
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      await desk.torrents();
      if (!mounted) return;
      final pending = await Isolate.run(desk.checked!.plan);
      if (!mounted) return;
      setState(() {
        queue = pending.where((entry) => !tried.contains(entry.key)).toList();
        status = '';
      });
    } catch (e) {
      if (mounted) setState(() => status = errorText(e));
    }
  }

  Future<void> run(int count) async {
    final batch = ProbeBatch(desk, (message) {
      if (mounted) setState(() => status = message);
    });
    setState(() => active = batch);
    try {
      await batch.run(queue.take(count));
      tried.addAll(batch.done);
      queue.removeWhere((target) => tried.contains(target.key));
    } catch (e) {
      status = errorText(e);
    } finally {
      if (mounted) setState(() => active = null);
    }
  }

  @override
  void dispose() {
    unawaited(active?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Panel.list(
    '核验 BT 片源',
    [
      Toggle('直接播放已核验版本', desk.profile.directVerifiedBt, (value) {
        setState(() => desk.profile.directVerifiedBt = value);
        unawaited(desk.profile.save());
      }),
      if (active != null) const LinearProgressIndicator(minHeight: 2),
      if (status.isNotEmpty) Hint(status),
      Section('待核验 · ${queue.length} 项'),
      if (desk.checked case final verified?)
        Hint('已核验 ${verified.activeFilms().length} 部 · 优先升级 ${queue.where((t) => t.upgrade).length} 个版本'),
      for (final row in queue.take(32))
        ActionRow(
          row.title.title,
          detail: sentence(['${row.title.year}', qualityName(row.tier), if (row.upgrade) '原片升级']),
        ),
    ],
    footer: active != null
        ? FilledButton(onPressed: active!.cancel, child: const Text('停止核验'))
        : Row(
            children: [
              for (final n in [8, 32])
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: FilledButton(
                      onPressed: queue.isEmpty ? null : () => run(n),
                      child: Text('联网核验 $n 项'),
                    ),
                  ),
                ),
            ],
          ),
  );
}
