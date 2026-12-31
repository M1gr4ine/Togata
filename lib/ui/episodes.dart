import 'package:material_ui/material_ui.dart';

import '../catalog/imdb_ratings.dart';
import '../catalog/models.dart';
import '../profile.dart';
import 'imdb.dart';
import 'theme.dart';

String episodeProgressLabel(Viewed last) => last.finished
    ? '${last.episodeLabel}已看完'
    : '看到${last.episodeLabel} · ${clockText(last.position)}';

class LibraryKindSelector extends StatelessWidget {
  const LibraryKindSelector({super.key, required this.series, required this.onChanged});

  final bool series;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    Widget choice(String label, bool value) {
      final selected = value == series;
      return Semantics(
        selected: selected,
        child: TextButton(
          key: ValueKey('kind-$label'),
          onPressed: () {
            if (!selected) onChanged(value);
          },
          style: TextButton.styleFrom(
            foregroundColor: selected ? context.accent : context.muted,
            backgroundColor: selected ? context.accent.withValues(alpha: .12) : Colors.transparent,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            minimumSize: const Size(0, 32),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(label, style: TextStyle(fontWeight: selected ? FontWeight.w600 : FontWeight.normal)),
        ),
      );
    }

    return Row(mainAxisSize: MainAxisSize.min, children: [choice('电视剧', true), choice('电影', false)]);
  }
}

Future<Film?> chooseEpisode(
  BuildContext context,
  Film series,
  List<Film> episodes,
  Profile profile, {
  ImdbRatings? ratings,
  Future<List<Film>> Function()? refresh,
  List<Film>? btEpisodes,
  bool preferBt = false,
  ValueChanged<bool>? onSourceChanged,
  ValueChanged<bool>? onToggle,
}) => showDialog<Film>(
  context: context,
  builder: (context) => Dialog(
    backgroundColor: context.panel,
    insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    constraints: const BoxConstraints(maxWidth: 460, maxHeight: 540),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    child: EpisodePicker._dialog(
      series,
      episodes,
      profile,
      refresh,
      ratings,
      btEpisodes,
      preferBt,
      onSourceChanged,
      onToggle,
    ),
  ),
);

final _numberQuery = RegExp(r'^(?:(?:第|EP?)\s*)?([0-9０-９]+)\s*集?$', caseSensitive: false);
final _numberLabel = RegExp(
  r'^(?:第[0-9０-９]+季\s*)?第?\s*([0-9０-９]+)(?:\s*[-–—－_至到]\s*([0-9０-９]+))?'
  r'(?:\s*(?:\([^)]*\)|（[^）]*）))?\s*(?:集|全?$)',
);
typedef _Episode = ({Film film, String label, String key, int? first, int? last});

class EpisodePicker extends StatefulWidget {
  const EpisodePicker._dialog(
    this.series,
    this.episodes,
    this.profile,
    this.refresh,
    this.ratings,
    this.btEpisodes,
    this.preferBt,
    this.onSourceChanged,
    this.onToggle,
  ) : poster = null,
      chooseSites = null,
      toggle = null;

  const EpisodePicker.desktop(
    this.series,
    this.episodes,
    this.profile, {
    required Widget poster,
    required VoidCallback toggle,
    this.btEpisodes,
    this.chooseSites,
    this.refresh,
    this.ratings,
    super.key,
  }) : poster = poster,
       toggle = toggle,
       preferBt = false,
       onSourceChanged = null,
       onToggle = null;

  final ImdbRatings? ratings;
  final Film series;
  final List<Film> episodes;
  final List<Film>? btEpisodes;
  final Profile profile;
  final Future<List<Film>> Function()? refresh;
  final Widget? poster;
  final VoidCallback? toggle;
  final VoidCallback? chooseSites;
  final bool preferBt;
  final ValueChanged<bool>? onSourceChanged;
  final ValueChanged<bool>? onToggle;

  @override
  State<EpisodePicker> createState() => _EpisodePickerState();
}

class _EpisodePickerState extends State<EpisodePicker> {
  // Keep the search box and refreshed online list when switching playback sources.
  late var _online = _index(widget.episodes);
  late final _bt = _index(widget.btEpisodes!);
  late bool _mobileBt = widget.preferBt;
  bool get _inBt =>
      widget.poster != null ? widget.btEpisodes != null : widget.btEpisodes != null && _mobileBt;
  List<_Episode> get _episodes => _inBt ? _bt : _online;
  var _query = '';
  var _refreshing = false, _failed = false;

  List<_Episode> _index(List<Film> episodes) => episodes.map((film) {
    final label = film.title.replaceFirst('${widget.series.title} · ', '');
    final match = _numberLabel.firstMatch(label);
    final first = match?[1], last = match?[2];
    return (
      film: film,
      label: label,
      key: displayKey(label),
      first: first == null ? null : int.tryParse(displayKey(first)),
      last: last == null ? null : int.tryParse(displayKey(last)),
    );
  }).toList();

  Future<void> _refresh(Future<List<Film>> Function() load) async {
    setState(() {
      _refreshing = true;
      _failed = false;
    });
    try {
      final episodes = await load();
      if (mounted) {
        setState(() {
          _online = _index(episodes);
          if (!_inBt && _online.isEmpty) _query = '';
        });
      }
    } on Exception {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Widget _recent(Viewed last) {
    final episodes = _episodes;
    final index = episodes.indexWhere((item) => item.film.id == last.film.id);
    final label = index < 0 ? last.episodeLabel : episodes[index].label;
    final status = last.finished ? '$label 已看完' : '上次看到 $label · ${clockText(last.position)}';
    if (index < 0) {
      return ActionRow(status, detail: '当前片源暂无这一集。', icon: Icons.history_rounded);
    }
    // Named chapters and multipart episodes follow the active source's order.
    final (target, action, icon) = !last.finished
        ? (episodes[index], '继续观看', Icons.play_arrow_rounded)
        : index + 1 < episodes.length
        ? (episodes[index + 1], '下一集', Icons.skip_next_rounded)
        : (episodes[index], '重新观看', Icons.replay_rounded);
    return ActionRow(
      '$action · ${target.label}',
      detail: last.finished ? status : '上次看到 ${clockText(last.position)}',
      icon: icon,
      chosen: true,
      trailing: const Icon(Icons.chevron_right_rounded, size: 18),
      onTap: () => Navigator.pop(context, target.film),
    );
  }

  Widget _heading(BuildContext context) {
    final series = widget.series;
    final title = Text(series.title, style: headline(24), maxLines: 2, overflow: TextOverflow.ellipsis);
    final metadata = Text(
      sentence([
        ?series.genres.firstOrNull,
        if (series.year > 0) '${series.year}',
        if (_episodes.isNotEmpty) '可选 ${_episodes.length} 集',
      ]),
      style: TextStyle(color: context.muted, fontSize: 13),
    );
    final refresh = widget.refresh;
    final reload = refresh == null || _inBt
        ? null
        : IconButton(
            tooltip: '刷新选集',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _refreshing ? null : () => _refresh(refresh),
          );
    final toggle = widget.toggle;
    if (toggle == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: title),
              ?reload,
              if (widget.onToggle case final onToggle?)
                IconButton(
                  tooltip: widget.profile.saved(series) ? '移出想看' : '加入想看',
                  icon: Icon(
                    widget.profile.saved(series) ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
                  ),
                  onPressed: () => setState(() {
                    onToggle(_inBt);
                  }),
                ),
              IconButton(
                tooltip: '关闭选集',
                icon: const Icon(Icons.close_rounded),
                onPressed: () => Navigator.pop(context),
              ),
            ],
          ),
          metadata,
          if (widget.ratings case final ratings?) ImdbScore(ratings, series, compact: true),
        ],
      );
    }
    final saved = widget.profile.saved(series);
    final label = saved ? '移出想看' : '加入想看';
    return Row(
      children: [
        SizedBox(
          width: 86,
          height: 122,
          child: ClipRRect(borderRadius: BorderRadius.circular(6), child: widget.poster),
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              title,
              const SizedBox(height: 6),
              metadata,
              if (widget.ratings case final ratings?) ImdbScore(ratings, series, compact: true),
              const SizedBox(height: 10),
              Row(
                children: [
                  Tooltip(
                    message: label,
                    child: FilledButton.icon(
                      onPressed: () => setState(toggle),
                      style: FilledButton.styleFrom(
                        backgroundColor: saved ? context.accent.withValues(alpha: .12) : context.ink,
                        foregroundColor: saved ? context.accent : context.ground,
                        minimumSize: const Size(0, 38),
                      ),
                      icon: Icon(saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded, size: 18),
                      label: Text(label),
                    ),
                  ),
                  const Spacer(),
                  ?reload,
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final key = displayKey(_query);
    final digits = _numberQuery.firstMatch(_query.trim())?[1];
    final number = digits == null ? null : int.tryParse(displayKey(digits));
    final visible = key.isEmpty
        ? _episodes
        : _episodes.where((episode) {
            final first = episode.first;
            return number != null
                ? first != null && number >= first && number <= (episode.last ?? first)
                : episode.key.contains(key);
          }).toList();
    final desktop = widget.toggle != null;
    final heading = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _heading(context),
        if (!desktop && widget.btEpisodes != null)
          Row(
            children: [
              for (final (label, bt) in [('在线播放', false), ('BT 片源', true)])
                Expanded(
                  child: TextButton(
                    onPressed: _inBt == bt
                        ? null
                        : () {
                            setState(() => _mobileBt = bt);
                            widget.onSourceChanged?.call(bt);
                          },
                    style: TextButton.styleFrom(
                      foregroundColor: _inBt == bt ? context.accent : context.muted,
                      disabledForegroundColor: context.accent,
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                    ),
                    child: Text(label, textAlign: TextAlign.center),
                  ),
                ),
            ],
          ),
        SizedBox(height: desktop ? 18 : 10),
      ],
    );
    final search = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_episodes.isNotEmpty || _query.isNotEmpty)
          TextField(
            textInputAction: TextInputAction.search,
            decoration: const InputDecoration(prefixIcon: Icon(Icons.search_rounded), hintText: '搜索集号或篇名'),
            onChanged: (value) => setState(() => _query = value),
            onSubmitted: (_) {
              if (visible.length == 1) Navigator.pop(context, visible.single.film);
            },
          ),
        if (!_inBt && _refreshing)
          Semantics(liveRegion: true, child: const Hint('正在刷新选集…'))
        else if (!_inBt && _failed)
          Semantics(liveRegion: true, child: const Hint('刷新失败，请稍后再试。', warning: true)),
        const SizedBox(height: 8),
      ],
    );
    final empty = visible.isEmpty
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Hint(
                _episodes.isNotEmpty
                    ? '没有匹配的剧集。'
                    : _inBt
                    ? '当前 BT 目录暂无分集。'
                    : '没有有效分集，可切换片源后再试。',
              ),
              if (!_inBt && _episodes.isEmpty && widget.chooseSites != null)
                TextButton.icon(
                  onPressed: widget.chooseSites,
                  icon: const Icon(Icons.tune_rounded),
                  label: const Text('选择片源'),
                ),
            ],
          )
        : null;
    Widget row(BuildContext context, int index) {
      final episode = visible[index];
      final viewed = widget.profile.last(episode.film);
      final finished = viewed?.finished == true;
      final resume = viewed?.resume ?? 0;
      return ActionRow(
        episode.label,
        detail: finished
            ? '已看完'
            : resume > 0
            ? '看到 ${clockText(resume)}'
            : '',
        icon: finished ? Icons.check_rounded : Icons.play_arrow_rounded,
        onTap: () => Navigator.pop(context, episode.film),
      );
    }

    final last = key.isEmpty ? widget.profile.lastEpisode(widget.series) : null;
    final results = <Widget>[
      if (last != null) SliverToBoxAdapter(child: _recent(last)),
      if (empty != null)
        SliverToBoxAdapter(child: empty)
      else
        SliverList.builder(itemCount: visible.length, itemBuilder: row),
    ];
    if (!desktop) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: CustomScrollView(
          shrinkWrap: true,
          slivers: [
            SliverToBoxAdapter(child: heading),
            PinnedHeaderSliver(
              child: ColoredBox(color: context.panel, child: search),
            ),
            ...results,
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(30, 0, 30, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          heading,
          search,
          Flexible(child: CustomScrollView(key: ValueKey(key), slivers: results)),
        ],
      ),
    );
  }
}
