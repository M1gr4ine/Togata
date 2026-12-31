import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../desk.dart';
import '../downloads.dart' show downloadTiers;
import '../player/bt_protection.dart';
import '../player/ticket.dart';
import 'bt_network.dart';
import 'bt_versions_panel.dart';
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
]);

Iterable<Widget> downloadVersionRows(BuildContext context, Film film, MovieSource source, int index) sync* {
  final label = source.label.isEmpty ? source.provider : source.label;
  final name = label.isEmpty ? '线路 ${index + 1}' : label;
  final host = Uri.parse(source.url).host;
  final tiers = <int>{
    if (source.knownSize) source.tier,
    if (source.hls) ...source.measuredTiers.where(downloadTiers.contains),
    if (source.hls) ...source.availableTiers.where(downloadTiers.contains),
  };
  if (tiers.isEmpty) tiers.add(0);
  for (final tier in tiers.toList()..sort((a, b) => b.compareTo(a))) {
    final quality = tier > 0 ? qualityName(tier) : (source.hls ? 'HLS' : '原片');
    final detail = tier == 0 || source.knownSize && tier == source.tier
        ? sourceDetail(source)
        : source.measuredTiers.contains(tier)
        ? 'HLS · 已实测'
        : 'HLS · 播放列表标称';
    yield ActionRow(
      sentence([quality, name]),
      detail: sentence([host, detail]),
      trailing: const Icon(Icons.download_outlined),
      onTap: () {
        final route = source.hls ? source.copyWith(targetHeight: tier) : source;
        Navigator.pop(context, Ticket(film, route: route));
      },
    );
  }
}

const _peerNote = '将连接 BT 节点，可能公开 IP 并上传分片。';

Future<Ticket?> _restricted(BuildContext context, String reason) =>
    centeredPanel<Ticket>(context, (_) => Panel.list('BT 传输已暂停', [Hint(reason)]));

Future<Ticket?> chooseEpisodeTorrent(
  BuildContext context,
  FilmDesk desk,
  Film episode, {
  bool switching = false,
  double? position,
}) async {
  if (desk.profile.btRestriction() case final reason?) return _restricted(context, reason);
  final option = await chooseEpisodeBt(context, episode, desk.torrents, desktop: true);
  if (option == null || !context.mounted) return null;
  if (switching && !await confirm(context, '确认切换', '切换后将从本集开头播放。', '确认切换')) return null;
  final previous = desk.profile.resumeSource(episode);
  final resume = previous != null && previous.bt && previous.fingerprint == option.fingerprint;
  return Ticket(episode, bt: option, position: switching ? 0 : position ?? (resume ? null : 0));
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
}) {
  if (desk.profile.btRestriction() case final reason?) return _restricted(context, reason);
  return sideSheet<Ticket>(
    context,
    (ctx) => _Versions(desk, movie, title, query, filter, position, switching, downloading, exclude),
  );
}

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
  List<String>? mirrors = const [];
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
    mirrors = const [];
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
        tiers: widget.filter.tiers,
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
      final upgrade = match == null && filter.upgrades && movie != null ? widget.title : null;
      results[source] = next.where((option) {
        if (match == null &&
            (upgrade == null ? !filter.acceptsTier(option.tier) : !filter.allows(upgrade, option.tier))) {
          return false;
        }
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
        final magnet = cleanMagnet(input, webSeed: desk.profile.effectiveBtNetwork.webSeed);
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
          title = widget.title ?? (film == null ? null : desk.bookmark(film) ?? catalog.directoryMatch(film));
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
      if (direct.length == 1 && {'本机', '磁力'}.contains(direct.first.provider))
        await _selectVersion(direct.first, imported: true);
    } catch (e) {
      if (mounted && id == request) message = errorText(e);
    } finally {
      if (mounted && id == request) setState(() => opening = false);
    }
  }

  Future<void> _selectVersion(BtOption option, {bool imported = false}) async {
    // A pasted magnet or a dropped file skips the version list entirely.
    if (widget.downloading || widget.switching || imported) {
      List<String>? input = const [];
      final action = widget.downloading
          ? '开始下载'
          : widget.switching
          ? '确认切换'
          : '开始 BT 播放';
      final answer = await sideSheet<List<String>>(
        context,
        (ctx) => Panel.list(
          widget.downloading
              ? '确认 BT 下载'
              : widget.switching
              ? '确认切换'
              : '确认 BT 播放',
          [
            Section(option.name),
            Hint(btOptionDetail(option)),
            if (widget.switching) const Hint('站点标称的版本可能是不同剪辑，切换后从头播放。', warning: true),
            Hint(widget.downloading ? btDownloadNotice : _peerNote),
            if (desk.profile.effectiveBtNetwork.webSeed) BtMirrorField((urls) => input = urls),
          ],
          footer: FilledButton(
            onPressed: () {
              if (input != null) Navigator.pop(ctx, input);
            },
            child: Text(action),
          ),
        ),
      );
      if (answer == null || !mounted) return;
      option = option.withMirrors(answer);
    } else {
      final urls = mirrors;
      if (urls == null) return;
      if (urls.isNotEmpty) option = option.withMirrors(urls);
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
        listing: listing,
        position: widget.switching || movie == null && option.fromDirectory ? 0 : widget.position,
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
    return btVersionsPanel(
      film: widget.movie,
      downloading: widget.downloading,
      query: TextField(
        controller: search,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
        decoration: const InputDecoration(hintText: '原名 年份、磁力或目录详情链接'),
        onChanged: (_) => setState(_reset),
        onSubmitted: (_) => _load(),
      ),
      controls: isDirect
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
      busy: busy,
      onSearch: _load,
      messages: [
        if (!widget.switching &&
            !widget.downloading &&
            submitted != null &&
            desk.profile.effectiveBtNetwork.webSeed)
          BtMirrorField((urls) => mirrors = urls, key: ValueKey(request)),
        if (message.isNotEmpty) Hint(message, warning: true),
        for (final failure in failures) Hint(failure, warning: true),
        if (submitted != null && !busy && choices.isEmpty && failures.isEmpty && message.isEmpty)
          Hint(!isDirect && selected != null ? '${selected!.label} 没有符合条件的版本。' : '未找到其他版本，试试英文原名和年份。'),
      ],
      options: choices,
      onSelect: _selectVersion,
    );
  }
}
