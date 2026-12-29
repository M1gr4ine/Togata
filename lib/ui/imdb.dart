import 'package:material_ui/material_ui.dart';

import '../catalog/imdb_ratings.dart';
import '../catalog/models.dart';
import 'theme.dart';

const doubanRatingNote = '豆瓣评分来自资料快照或片源标注，可能与当前分数不同。';

class ImdbScore extends StatelessWidget {
  const ImdbScore(this.ratings, this.film, {this.compact = false, super.key});
  final ImdbRatings ratings;
  final Film film;
  final bool compact;

  @override
  Widget build(BuildContext context) => _ImdbView(ratings, film: film, compact: compact);
}

class ImdbUpdate extends StatelessWidget {
  const ImdbUpdate(this.ratings, {this.film, super.key});
  final ImdbRatings ratings;
  final Film? film;

  @override
  Widget build(BuildContext context) => _ImdbView(ratings, film: film);
}

// A detail sheet can stay open while another screen or a background job updates scores.
class _ImdbView extends StatefulWidget {
  const _ImdbView(this.ratings, {this.film, this.compact = false});
  final ImdbRatings ratings;
  final Film? film;
  final bool compact;

  @override
  State<_ImdbView> createState() => _ImdbViewState();
}

class _ImdbViewState extends State<_ImdbView> {
  bool failed = false;
  DateTime? failedAt;

  @override
  void initState() {
    super.initState();
    widget.ratings.addListener(_changed);
  }

  @override
  void didUpdateWidget(_ImdbView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.ratings, widget.ratings)) return;
    oldWidget.ratings.removeListener(_changed);
    widget.ratings.addListener(_changed);
    failed = false;
    failedAt = null;
  }

  @override
  void dispose() {
    widget.ratings.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    setState(() {
      if (widget.ratings.updating || widget.ratings.updated != failedAt) failed = false;
    });
  }

  Future<void> _refresh() async {
    final ratings = widget.ratings;
    if (ratings.updating) return;
    try {
      await ratings.refresh();
    } on Exception {
      if (!mounted || !identical(ratings, widget.ratings)) return;
      setState(() {
        failed = true;
        failedAt = ratings.updated;
      });
    }
  }

  Widget _score(BuildContext context, String source, double? score) {
    final compact = widget.compact;
    final color = score == null ? context.muted : context.ink;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (score != null) ...[
          Icon(Icons.star_rounded, size: 17, color: context.accent),
          const SizedBox(width: 4),
        ],
        Flexible(
          child: Text(
            score == null ? '$source · 暂无评分' : '$source ${score.toStringAsFixed(1)} / 10',
            style: TextStyle(
              color: color,
              height: 1.55,
              fontSize: compact ? 13 : 14,
              fontWeight: score == null ? FontWeight.normal : FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final ratings = widget.ratings;
    final film = widget.film;
    if (film == null) return _updateButton(context);
    return Wrap(
      spacing: widget.compact ? 12 : 18,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (!ratings.available && ratings.canUpdate && !film.personal && !widget.compact)
          _updateButton(context)
        else
          _score(context, film.isEpisode ? 'IMDb 剧集' : 'IMDb', ratings.score(film)),
        Tooltip(
          message: doubanRatingNote,
          child: _score(context, film.isEpisode ? '豆瓣剧集' : '豆瓣', ratings.doubanScore(film)),
        ),
      ],
    );
  }

  Widget _updateButton(BuildContext context) {
    final ratings = widget.ratings;
    if (!ratings.canUpdate) return const SizedBox.shrink();
    final loading = ratings.updating;
    final updated = ratings.updated;
    final date = updated == null ? '' : ' · ${updated.month} 月 ${updated.day} 日';
    return Tooltip(
      message: '下载 IMDb 评分、近期电影编号和豆瓣快照，压缩后合计约 15 MB。仅供个人非商业使用，不上传片名或观看记录。',
      child: TextButton.icon(
        onPressed: loading ? null : _refresh,
        style: TextButton.styleFrom(
          foregroundColor: context.accent,
          minimumSize: const Size(0, 32),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: const EdgeInsets.symmetric(horizontal: 6),
        ),
        icon: loading
            ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
            : Icon(ratings.available ? Icons.refresh_rounded : Icons.download_rounded, size: 17),
        label: Text(
          loading
              ? '正在更新评分…'
              : failed
              ? '评分更新失败，点此重试'
              : ratings.available
              ? '更新评分$date'
              : '下载评分 · 约 15 MB',
        ),
      ),
    );
  }
}
