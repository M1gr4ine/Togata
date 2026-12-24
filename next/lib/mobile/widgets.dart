import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../ui/theme.dart';
import 'library.dart';

class MobilePoster extends StatelessWidget {
  const MobilePoster(this.library, this.film, this.onTap, {super.key});
  final MobileLibrary library;
  final Film film;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(7),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: SizedBox(width: double.infinity, child: _Cover(library, film)),
          ),
        ),
        const SizedBox(height: 7),
        Text(
          film.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 2),
        Text(
          [if (film.year > 0) '${film.year}', if (film.genres.isNotEmpty) film.genres.first].join(' · '),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: context.muted, fontSize: 11),
        ),
      ],
    ),
  );
}

class _Cover extends StatefulWidget {
  const _Cover(this.library, this.film);
  final MobileLibrary library;
  final Film film;
  @override
  State<_Cover> createState() => _CoverState();
}

class _CoverState extends State<_Cover> {
  List<String> choices = const [];
  int current = 0;
  int routeRevision = -1;
  Future<ImageProvider>? pending;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _load();
  }

  @override
  void didUpdateWidget(_Cover oldWidget) {
    super.didUpdateWidget(oldWidget);
    _load();
  }

  void _load() {
    final next = widget.library.coverCandidates(widget.film);
    final revision = widget.library.coverRouteRevision;
    if (listEquals(choices, next) && routeRevision == revision) return;
    choices = next;
    routeRevision = revision;
    current = 0;
    _select();
  }

  void _select() {
    pending = null;
    if (current >= choices.length) return;
    final path = choices[current];
    if (publicWeb(path) != null) {
      pending = Future.sync(() => widget.library.net.coverView(path)).then((bytes) => MemoryImage(bytes));
    } else {
      final file = p.isAbsolute(path) ? path : widget.library.paths.asset(path);
      pending = Future.value(FileImage(File(file)));
    }
  }

  void _advance(int failed) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || current != failed) return;
      setState(() {
        current++;
        _select();
      });
    });
  }

  Widget _empty(BuildContext context) => ColoredBox(
    color: context.ink.withValues(alpha: .07),
    child: Center(
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Text(
          widget.film.title,
          textAlign: TextAlign.center,
          maxLines: 4,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: context.muted),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final index = current;
    return FutureBuilder<ImageProvider>(
      future: pending,
      builder: (context, value) {
        if (value.hasError) {
          _advance(index);
          return _empty(context);
        }
        if (!value.hasData) return _empty(context);
        return Image(
          image: value.requireData,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) {
            _advance(index);
            return _empty(context);
          },
        );
      },
    );
  }
}

class MobileDetail extends StatelessWidget {
  const MobileDetail(this.library, this.film, {this.torrent, super.key});
  final MobileLibrary library;
  final Film film;
  final BtTitle? torrent;
  Future<void> _play(BuildContext context, MovieSource source) async {
    try {
      final opened = await library.openVideo(film, source);
      if (context.mounted && !opened) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('无法打开该线路，请检查系统播放器。')));
      }
    } catch (e) {
      if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('打开失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('影片详情')),
    body: SafeArea(
      child: ListenableBuilder(
        listenable: library,
        builder: (context, _) {
          final routes = film.sources.where((source) => library.playableUrl(film, source) != null).toList();
          return ListView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 110,
                    height: 165,
                    child: ClipRRect(borderRadius: BorderRadius.circular(6), child: _Cover(library, film)),
                  ),
                  const SizedBox(width: 18),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(film.title, style: headline(25)),
                        if (film.originalTitle.isNotEmpty)
                          Text(film.originalTitle, style: TextStyle(color: context.muted)),
                        const SizedBox(height: 10),
                        Text(
                          [
                            if (film.year > 0) '${film.year}',
                            if (film.region.isNotEmpty) film.region,
                            ...film.genres.take(2),
                          ].join(' · '),
                        ),
                        const SizedBox(height: 15),
                        OutlinedButton.icon(
                          onPressed: () async {
                            try {
                              await library.toggle(film);
                            } catch (e) {
                              if (context.mounted)
                                ScaffoldMessenger.of(context)
                                    .showSnackBar(SnackBar(content: Text('保存失败：$e')));
                            }
                          },
                          icon: Icon(library.profile.saved(film) ? Icons.bookmark : Icons.bookmark_border),
                          label: Text(library.profile.saved(film) ? '已加入想看' : '加入想看'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (film.description.isNotEmpty) ...[
                const SizedBox(height: 24),
                Text('简介', style: headline(21)),
                const SizedBox(height: 8),
                Text(film.description),
              ],
              const SizedBox(height: 24),
              if (torrent != null || film.id.startsWith('bt-film:')) ...[
                Text('BT 目录', style: headline(21)),
                const SizedBox(height: 8),
                Text('仅供浏览，暂不支持 BT 播放或核验。', style: TextStyle(color: context.muted)),
                if (torrent != null)
                  for (final listing in torrent!.listings.take(20))
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(listing.provider),
                      subtitle: Text(listing.quality),
                    ),
              ] else ...[
                Text('播放线路', style: headline(21)),
                const SizedBox(height: 8),
                if (routes.isEmpty)
                  Text('当前没有可交给系统播放器的直连视频。在线片源核验暂不可用。', style: TextStyle(color: context.muted))
                else ...[
                  Text('将使用设备上的系统播放器打开，播放进度不会回传。', style: TextStyle(color: context.muted, fontSize: 12)),
                  for (final route in routes)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(route.label.isEmpty ? '打开视频' : route.label),
                      subtitle: Text(
                        [
                          if (route.quality.isNotEmpty) route.quality,
                          if (route.provider.isNotEmpty) route.provider,
                        ].join(' · '),
                      ),
                      trailing: const Icon(Icons.play_circle_outline),
                      onTap: () => _play(context, route),
                    ),
                ],
              ],
            ],
          );
        },
      ),
    ),
  );
}
