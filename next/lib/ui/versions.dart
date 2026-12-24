import 'dart:async';
import 'dart:isolate';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../desk.dart';
import '../player/bt_probe.dart';
import '../player/ticket.dart';
import 'artwork.dart';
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

const _peerNote = 'P2P 连接会向节点公开 IP，也可能上传已接收的分片。请只播放有权分享的内容。临时文件可能占用整部影片的空间，退出播放后清理。';

Future<bool> confirmEdition(BuildContext context, FilmDesk desk, BtEdition edition) async {
  if (desk.profile.directVerifiedBt) return true;
  final selection = await sideSheet<bool>(
    context,
    (ctx) => Panel.list('播放已核验 BT 版本', [
      Section(edition.measurement.title),
      Hint(sourceDetail(edition.route)),
      const Hint(_peerNote),
      ActionRow('仅这一次', icon: Icons.play_arrow_rounded, onTap: () => Navigator.pop(ctx, false)),
      ActionRow('以后直接播放已核验版本', detail: '可以在「核验 BT 片源」里关闭。', onTap: () => Navigator.pop(ctx, true)),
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
  String? exclude,
}) => sideSheet<Ticket>(
  context,
  (ctx) => _Versions(desk, movie, title, query, filter, position, switching, exclude),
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
    this.exclude,
  );
  final FilmDesk desk;
  final Film? movie;
  final BtTitle? title;
  final String query;
  final BtFilter filter;
  final double? position;
  final bool switching;
  final String? exclude;
  @override
  State<_Versions> createState() => _VersionsState();
}

class _VersionsState extends State<_Versions> {
  late final TextEditingController search;
  BtTitle? title;
  List<BtOption> choices = [];
  String message = '';
  bool busy = false, russian = false;
  int request = 0;
  FilmDesk get desk => widget.desk;

  @override
  void initState() {
    super.initState();
    final film = widget.movie;
    final name = film == null
        ? ''
        : film.originalTitle.isEmpty
        ? film.title
        : film.originalTitle;
    final term = film != null && film.year > 0 ? '$name ${film.year}' : name;
    search = TextEditingController(text: widget.query.isEmpty ? term : widget.query);
    russian = widget.filter.russian;
    if (widget.title != null || film != null || looksLikeBtInput(widget.query)) _load(initial: true);
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Future<void> _load({bool initial = false}) async {
    final id = ++request;
    final input = search.text.trim();
    setState(() {
      busy = true;
      choices = [];
      message = '';
      title = null;
    });
    try {
      final catalog = await desk.torrents();
      if (!mounted || id != request) return;
      List<BtOption> next;
      final magnet = cleanMagnet(input);
      final movie = widget.movie;
      if (magnet != null) {
        next = [BtOption(name: movie?.title ?? '磁力影片', provider: '磁力', quality: '', magnet: input)];
      } else if (input.toLowerCase().startsWith('magnet:')) {
        throw const FormatException('磁力链接里没有有效的 BTIH 标识。');
      } else if (p.isAbsolute(input) && input.toLowerCase().endsWith('.torrent')) {
        next = [
          BtOption(name: p.basenameWithoutExtension(input), provider: '本机', quality: '', magnet: input),
        ];
      } else if (btDirectoryHost(input).isNotEmpty) {
        next = await catalog.directory(input);
      } else {
        if (initial)
          title = widget.title ?? (movie == null ? null : desk.bookmark(movie) ?? catalog.match(movie));
        if (title != null) {
          next = await catalog.versions(title!, filter: widget.filter);
        } else {
          if (!isSearchTerm(input)) throw const FormatException('请输入片名和年份、磁力链接或目录详情链接。');
          final parsed = splitTitle(input);
          next = await catalog.findVersions(parsed.title, parsed.year, russian: russian);
        }
      }
      if (!mounted || id != request) return;
      setState(() {
        choices = next
            .where((option) => widget.exclude == null || option.fingerprint != widget.exclude)
            .toList();
        if (choices.isEmpty) message = '未找到其他版本。试试英文原名和年份。';
      });
      if (choices.length == 1 && {'本机', '磁力'}.contains(choices.first.provider)) await _confirm(choices.first);
    } catch (e) {
      if (mounted && id == request) setState(() => message = errorText(e));
    } finally {
      if (mounted && id == request) setState(() => busy = false);
    }
  }

  String _option(BtOption option) => sentence([
    option.provider,
    if (option.quality.isNotEmpty) '标称 ${option.quality}',
    option.size ?? '',
    if (option.seeds != null) '站报做种 ${option.seeds}',
  ]);

  BtEdition? _verified(BtOption option) {
    final film = widget.movie;
    return film == null ? null : desk.editions(film).where((e) => e.matches(option)).firstOrNull;
  }

  Future<void> _confirm(BtOption option) async {
    final measured = _verified(option);
    if (measured != null) {
      if (!await confirmEdition(context, desk, measured) || !mounted) return;
    } else {
      final answer = await sideSheet<bool>(
        context,
        (ctx) => Panel.list(
          widget.switching ? '确认切换' : '确认 BT 播放',
          [
            Section(option.name),
            Hint(_option(option)),
            if (widget.switching) const Hint('站点标称的版本可能是不同剪辑，切换后从头播放。', warning: true),
            const Hint(_peerNote),
            const Hint('多文件种子优先选择正片。系统防护未放行时将停止播放。'),
          ],
          footer: FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(widget.switching ? '确认切换' : '开始 BT 播放'),
          ),
        ),
      );
      if (answer != true || !mounted) return;
    }
    final magnet = cleanMagnet(option.magnet);
    final movie =
        widget.movie ??
        title?.film ??
        Film(
          title: option.name,
          id: magnet == null
              ? 'bt-file:${stableId(option.magnet.toUpperCase())}'
              : 'bt-magnet:${magnet.split(':').last}',
          indexed: true,
          personal: true,
          origin: 'Personal',
        );
    final listing = title == null ? null : desk.bt!.listingFor(title!, option);
    Navigator.pop(
      context,
      Ticket(
        movie,
        bt: option,
        edition: measured,
        listing: listing,
        position: measured == null && widget.switching ? 0 : widget.position,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Panel.list('BT 片源', [
    if (widget.movie != null) ...[Section(widget.movie!.title), Hint(meta(widget.movie!))],
    TextField(
      controller: search,
      decoration: const InputDecoration(hintText: '原名 年份、磁力或目录详情链接'),
      onSubmitted: (_) => _load(),
    ),
    const SizedBox(height: 8),
    Row(
      children: [
        Pill('YTS', !russian, () => setState(() => russian = false)),
        const SizedBox(width: 6),
        Pill('俄站', russian, () => setState(() => russian = true)),
        const Spacer(),
        FilledButton(onPressed: busy ? null : () => _load(), child: const Text('查找版本')),
      ],
    ),
    const SizedBox(height: 14),
    if (busy) const LinearProgressIndicator(minHeight: 2),
    if (message.isNotEmpty) Hint(message, warning: true),
    if (choices.isNotEmpty) const Hint('标称画质和做种数来自站点。开播后按 I 看实际尺寸。'),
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
      final grades = [
        for (final movie in desk.catalog.publicFilms(desk.enabled))
          for (final tier in desk.catalog.grades(movie, enabled: desk.enabled)) (movie, tier),
      ];
      final pending = await _plan(desk.checked!, grades);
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
      }, detail: '仅跳过同一版本的再次确认。实测记录保留 30 天。'),
      const Hint(_peerNote),
      const Hint('联网核验会静音试播。每项最多接收 64 MiB 节点数据，另有网络开销。连续 6 项未通过后暂停。关闭面板即可停止。'),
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

Future<List<BtTarget>> _plan(BtVerifiedIndex index, List<(Film, int)> grades) =>
    Isolate.run(() => index.plan(grades: grades));
