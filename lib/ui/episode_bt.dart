import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import 'bt_versions_panel.dart';
import 'theme.dart';

Future<BtOption?> chooseEpisodeBt(
  BuildContext context,
  Film episode,
  Future<BtCatalog> Function() load, {
  bool desktop = false,
}) {
  final picker = _EpisodeVersions(episode, load, desktop);
  return desktop
      ? sideSheet<BtOption>(context, (_) => picker)
      : showDialog<BtOption>(context: context, builder: (_) => picker);
}

class _EpisodeVersions extends StatefulWidget {
  const _EpisodeVersions(this.film, this.load, this.desktop);

  final Film film;
  final Future<BtCatalog> Function() load;
  final bool desktop;

  @override
  State<_EpisodeVersions> createState() => _EpisodeVersionsState();
}

class _EpisodeVersionsState extends State<_EpisodeVersions> {
  final imdb = TextEditingController();
  final season = TextEditingController();
  final episode = TextEditingController();
  bool busy = true;
  String hint = '正在读取剧集编号…';
  List<BtOption> versions = const [];

  @override
  void initState() {
    super.initState();
    unawaited(_search(initial: true));
  }

  @override
  void dispose() {
    imdb.dispose();
    season.dispose();
    episode.dispose();
    super.dispose();
  }

  Future<void> _search({bool initial = false}) async {
    setState(() {
      busy = true;
      versions = const [];
      hint = '正在查找本集 BT 版本…';
    });
    try {
      final catalog = await widget.load();
      if (!mounted) return;
      if (initial) {
        final ref = catalog.episodeRef(widget.film);
        if (ref == null) {
          hint = '未自动匹配。填写整部剧的 IMDb 编号及对应的季、集后查找。';
          return;
        }
        imdb.text = ref.imdb;
        season.text = '${ref.season}';
        episode.text = '${ref.episode}';
      }
      final ref = (
        imdb: imdb.text.trim().toLowerCase(),
        season: int.tryParse(season.text) ?? 0,
        episode: int.tryParse(episode.text) ?? 0,
      );
      final results = await catalog.episodeVersions(widget.film, reference: ref);
      if (!mounted) return;
      versions = results;
      hint = results.isEmpty ? '没有明确标注本季本集的版本。可核对编号或换用普通片源。' : '共 ${results.length} 个候选版本，画质和做种数由站点标注。';
    } on FormatException {
      hint = '请核对 IMDb 编号（tt 开头）、季号、集号或稍后重试。';
    } on Exception {
      hint = '暂时无法查询 BT 目录，请稍后重试。';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget field(String label, TextEditingController controller, int width) => Expanded(
      flex: width,
      child: TextField(
        controller: controller,
        enabled: !busy,
        keyboardType: controller == imdb ? TextInputType.text : TextInputType.number,
        decoration: InputDecoration(labelText: label, isDense: true),
        onChanged: (_) {
          if (versions.isNotEmpty)
            setState(() {
              versions = const [];
              hint = '编号已修改，请重新查找。';
            });
        },
        onSubmitted: (_) => _search(),
      ),
    );
    final query = Row(
      children: [
        field('IMDb 编号', imdb, 5),
        const SizedBox(width: 6),
        field('季', season, 2),
        const SizedBox(width: 6),
        field('集', episode, 2),
        if (!widget.desktop)
          IconButton(
            tooltip: '查找本集',
            onPressed: busy ? null : _search,
            icon: const Icon(Icons.search_rounded),
          ),
      ],
    );
    if (widget.desktop) {
      return btVersionsPanel(
        film: widget.film,
        query: query,
        controls: Semantics(
          liveRegion: true,
          child: Hint(versions.isEmpty ? hint : '共 ${versions.length} 个候选版本'),
        ),
        busy: busy,
        onSearch: _search,
        options: versions,
        onSelect: (version) => Navigator.pop(context, version),
      );
    }
    return Dialog(
      backgroundColor: context.panel,
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      constraints: const BoxConstraints(maxWidth: 560, maxHeight: 560),
      child: ListView.builder(
        shrinkWrap: true,
        padding: const EdgeInsets.all(16),
        itemCount: versions.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.film.title,
                        style: headline(21),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭 BT 版本',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                query,
                const SizedBox(height: 12),
                Semantics(liveRegion: true, child: Hint(hint)),
                const Hint(mobileBtPlaybackNotice),
                const SizedBox(height: 6),
              ],
            );
          }
          final version = versions[index - 1];
          return ActionRow(
            version.name,
            icon: Icons.video_file_outlined,
            detail: sentence([
              version.provider,
              version.quality,
              ?version.size,
              if (version.seeds != null) '${version.seeds} 人做种',
            ]),
            onTap: () => Navigator.pop(context, version),
          );
        },
      ),
    );
  }
}
