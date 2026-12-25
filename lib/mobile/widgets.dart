import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture, defaultTargetPlatform;
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../ui/theme.dart';
import 'library.dart';
import 'media.dart';
import 'player.dart';
import 'sources.dart';

class MobilePoster extends StatelessWidget {
  const MobilePoster(this.library, this.film, this.onTap, {
    this.wide = false,
    this.compact = false,
    this.bt,
    super.key,
  });
  final MobileLibrary library;
  final Film film;
  final VoidCallback onTap;
  final bool wide;
  final bool compact;
  final BtTitle? bt;

  @override
  Widget build(BuildContext context) {
    final grades = bt?.tiers ?? verifiedGrades(film);
    final progress = library.profile.last(film)?.fraction ?? 0;
    final scale = math.min(1.3, MediaQuery.textScalerOf(context).scale(1));
    final minutes = film.durationSeconds > 0 ? (film.durationSeconds / 60).round() : 0;
    final metadata = [
      if (film.year > 0) '${film.year}',
      if (minutes > 0 && (!compact || film.genres.isEmpty)) '$minutes 分钟',
      if (film.genres.isNotEmpty) film.genres.first,
    ].join(' · ');
    return Semantics(
      button: true,
      label: film.title,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(5),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    MobileCover(library, film, wide: wide),
                    if (grades.isNotEmpty)
                      Positioned(
                        top: 6,
                        left: 6,
                        right: 6,
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                            decoration: BoxDecoration(
                              color: const Color(0xe6191919),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              '${bt == null ? '' : '标称 '}${qualityName(grades.first)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                height: 1.1,
                                fontWeight: FontWeight.w600,
                              ),
                              textScaler: TextScaler.linear(scale),
                            ),
                          ),
                        ),
                      ),
                    if (progress > 0)
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: LinearProgressIndicator(
                          value: progress,
                          minHeight: 3,
                          color: flame,
                          backgroundColor: Colors.white24,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            SizedBox(
              height: 50,
              child: MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
                child: Padding(
                  padding: const EdgeInsets.only(top: 7),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        film.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, height: 1.2),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        metadata,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: context.muted, fontSize: 11, height: 1.15),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Uses the same approved cover candidates as the rest of the mobile library.
class MobileCover extends StatefulWidget {
  const MobileCover(this.library, this.film, {this.wide = false, this.placeholder, super.key});
  final MobileLibrary library;
  final Film film;
  final bool wide;
  final Widget? placeholder;

  @override
  State<MobileCover> createState() => _MobileCoverState();
}

class _MobileCoverState extends State<MobileCover> {
  Object? signature;
  List<String> choices = const [];
  int current = 0, generation = 0, decodeWidth = 0;
  Future<ImageProvider>? pending;

  void _configure(double width, double deviceScale) {
    final physical = ((width.isFinite && width > 0 ? width : 280) * deviceScale / 64).ceil() * 64;
    final size = physical.clamp(64, 1600);
    final film = widget.film;
    final nextSignature = (
      widget.library,
      film.id,
      film.poster,
      film.backdrop,
      film.imdb,
      widget.wide,
      widget.library.coversEnabled,
      widget.library.coverRouteRevision,
      size,
    );
    if (signature == nextSignature) return;
    signature = nextSignature;
    generation++;
    decodeWidth = size;
    final available = widget.library.coverCandidates(film);
    choices = [
      if (widget.wide && available.contains(film.backdrop)) film.backdrop,
      ...available,
    ].toSet().toList();
    current = 0;
    _select();
  }

  void _select() {
    pending = null;
    if (current >= choices.length) return;
    final path = choices[current];
    ImageProvider sized(ImageProvider image) => ResizeImage.resizeIfNeeded(decodeWidth, null, image);
    if (publicWeb(path) != null) {
      pending = Future.sync(() => widget.library.net.coverView(path, width: decodeWidth))
          .then((bytes) => sized(MemoryImage(bytes)));
    } else {
      final file = p.isAbsolute(path) ? path : widget.library.paths.asset(path);
      pending = SynchronousFuture(sized(FileImage(File(file))));
    }
  }

  void _advance(int revision, int failed) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != revision || current != failed) return;
      setState(() {
        current++;
        _select();
      });
    });
  }

  Widget _empty(BuildContext context) => widget.placeholder ?? ColoredBox(
    color: context.ink.withValues(alpha: .07),
    child: Center(
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Text(
          widget.film.title,
          textAlign: TextAlign.center,
          maxLines: 4,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: context.muted, fontSize: 13),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: LayoutBuilder(
      builder: (context, box) => ListenableBuilder(
        listenable: widget.library,
        builder: (context, _) {
          _configure(box.maxWidth, MediaQuery.devicePixelRatioOf(context));
          final revision = generation, index = current;
          return FutureBuilder<ImageProvider>(
            key: ValueKey((revision, index)),
            future: pending,
            builder: (context, value) {
              if (value.hasError) {
                _advance(revision, index);
                return _empty(context);
              }
              if (!value.hasData) return _empty(context);
              return Image(
                image: value.requireData,
                fit: BoxFit.cover,
                width: double.infinity,
                height: double.infinity,
                filterQuality: FilterQuality.low,
                excludeFromSemantics: true,
                errorBuilder: (_, _, _) {
                  _advance(revision, index);
                  return _empty(context);
                },
              );
            },
          );
        },
      ),
    ),
  );
}

class MobileDetail extends StatefulWidget {
  const MobileDetail(this.library, this.film, {this.torrent, super.key});
  final MobileLibrary library;
  final Film film;
  final BtTitle? torrent;

  @override
  State<MobileDetail> createState() => _MobileDetailState();
}

class _MobileDetailState extends State<MobileDetail> {
  MobileLibrary get library => widget.library;
  Film get film => widget.film;
  BtTitle? get torrent => widget.torrent;
  final _btSection = GlobalKey();
  final List<MovieSource> found = [];
  StreamSubscription<OnlineUpdate>? _search;
  bool looking = false, btLooking = false, btOpened = false, btConsented = false;
  int revision = 0, btRevision = 0;
  BtVersionSource? btSource;
  List<BtOption> options = const [];
  String sourceStatus = '', btStatus = '';

  @override
  void dispose() {
    revision++;
    btRevision++;
    _search?.cancel();
    if (looking) unawaited(cancelMobileProbes().catchError((Object _) {}));
    super.dispose();
  }

  List<MovieSource> get routes {
    final seen = <String>{};
    return [
      ...film.sources,
      ...found,
    ].where((source) => library.internalUrl(film, source) != null && seen.add(source.url)).toList();
  }

  Future<void> _stopLookup() async {
    if (!looking && !btLooking) return;
    final cancelProbe = looking;
    revision++;
    btRevision++;
    setState(() {
      looking = false;
      if (btLooking) btStatus = '查找已停止。';
      btLooking = false;
    });
    await _search?.cancel();
    if (cancelProbe) {
      try {
        await cancelMobileProbes();
      } catch (_) {}
    }
  }

  Future<void> _startPlayer(
    List<MovieSource> sources, {
    int index = 0,
    List<BtOption> versions = const [],
  }) async {
    await _stopLookup();
    if (mounted) await playMobile(context, library, film, sources, index: index, versions: versions);
  }

  Future<void> _findSources() async {
    final active = library.enabled;
    final rules = library.catalog.enabledRules(active).where((rule) => !rule.isStation);
    if (rules.isEmpty && !active.contains(archiveProviderId)) {
      setState(() => sourceStatus = '请先勾选片源，再查找线路。');
      return;
    }
    final current = ++revision;
    await _search?.cancel();
    if (!mounted || current != revision) return;
    setState(() {
      looking = true;
      sourceStatus = '正在查找和核验线路…';
      found.clear();
    });
    final updates = film.indexed
        ? library.catalog.resolve(film, enabled: active)
        : library.catalog.searchOnline(film.title, exact: film, enabled: active);
    String? failure;
    _search = updates.listen(
      (update) {
        if (!mounted || current != revision) return;
        if (update.issue != null) failure ??= '${update.name}：${update.issue}';
        final items = update.film?.sources ?? const <MovieSource>[];
        setState(() {
          for (final source in items) {
            if (source.verified &&
                library.internalUrl(film, source) != null &&
                !found.any((old) => old.url == source.url))
              found.add(source);
          }
          if (found.isNotEmpty) sourceStatus = '已找到 ${found.length} 条可播放线路';
        });
      },
      onError: (Object _) {
        failure ??= '查找失败，请稍后重试。';
      },
      onDone: () {
        if (mounted && current == revision)
          setState(() {
            looking = false;
            if (found.isEmpty) sourceStatus = failure ?? '没有找到可播放线路，请更换片源重试。';
          });
      },
    );
  }

  Future<void> _findBt() async {
    if (btLooking) return;
    final current = ++btRevision;
    setState(() {
      btLooking = true;
      btOpened = true;
      btStatus = '正在查找 BT 版本…';
      options = const [];
    });
    try {
      final catalog = await library.torrents();
      if (!mounted || current != btRevision) return;
      final title = torrent ?? catalog.titleForBookmark(film) ?? catalog.match(film);
      if (title == null) {
        if (mounted && current == btRevision) setState(() => btStatus = '没有找到这部影片的 BT 目录。');
        return;
      }
      final next = await catalog.versions(title);
      if (mounted && current == btRevision)
        setState(() {
          options = next.where((option) => cleanMagnet(option.magnet) != null).toList();
          btStatus = options.isEmpty ? '没有找到可播放的 BT 版本。' : '';
        });
    } on Exception catch (error) {
      if (mounted && current == btRevision) {
        final reason = switch (error) {
          TimeoutException() => '连接超时，请检查网络后重试。',
          FileSystemException() => '无法读取本机 BT 目录。',
          HttpException() => error.message,
          SocketException() || TlsException() => '连不上目录站，请检查网络或 VPN 线路。',
          _ => '请稍后重试。',
        };
        setState(() => btStatus = 'BT 版本查找失败：$reason');
      }
    } finally {
      if (mounted && current == btRevision) setState(() => btLooking = false);
    }
  }

  Future<void> _openBt() async {
    await _findBt();
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _btSection.currentContext;
      if (mounted && target != null)
        unawaited(Scrollable.ensureVisible(target, duration: const Duration(milliseconds: 220)));
    });
  }

  Future<void> _playBt(BtOption option) async {
    if (!btConsented) {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('确认 BT 播放'),
          content: const Text('开始后会连接公开 P2P 网络，其他节点可看到你的 IP，播放时可能上传已接收的分片，并产生流量。只播放有权分享的内容。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('开始播放')),
          ],
        ),
      );
      if (accepted != true || !mounted) return;
      btConsented = true;
    }
    final versions = options.where((item) => btSource == null || btSource!.includes(item.provider)).toList();
    final sources = [
      for (final version in versions)
        MovieSource(
          provider: 'BT',
          url: version.magnet,
          label: version.name,
          tier: version.tier,
        ),
    ];
    await _startPlayer(sources, index: versions.indexOf(option), versions: versions);
  }

  Future<void> _systemPlay(BuildContext context, MovieSource source) async {
    try {
      await _stopLookup();
      if (!context.mounted) return;
      String? player;
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        player = await showModalBottomSheet<String>(
          context: context,
          useSafeArea: true,
          builder: (sheet) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (publicWeb(source.url) != null)
                  for (final name in ['Infuse', 'VLC'])
                    ListTile(
                      title: Text(name),
                      leading: const Icon(Icons.play_circle_outline),
                      onTap: () => Navigator.pop(sheet, name),
                    ),
                ListTile(
                  title: const Text('系统分享'),
                  leading: const Icon(Icons.ios_share),
                  onTap: () => Navigator.pop(sheet, 'share'),
                ),
              ],
            ),
          ),
        );
        if (player == null || !context.mounted) return;
      }
      final opened = await library.openVideo(film, source, player: player);
      if (context.mounted && !opened && player != 'share') {
        final message = player == null ? '无法打开该线路，请检查系统播放器。' : '无法打开 $player，请检查是否已安装。';
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
      }
    } catch (_) {
      if (context.mounted)
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('打开失败，请检查系统播放器。')));
    }
  }

  Future<void> _toggle(BuildContext context) async {
    try {
      await library.toggle(film);
    } catch (e) {
      if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('保存失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: ListenableBuilder(
      listenable: library,
      builder: (context, _) {
        final routes = this.routes;
        final systemRoutes = routes.where((source) => library.playableUrl(film, source) != null).toList();
        final bt = torrent != null || film.id.startsWith('bt-film:');
        final saved = library.profile.saved(film);
        final minutes = film.durationSeconds > 0 ? (film.durationSeconds / 60).round() : 0;
        return CustomScrollView(
          slivers: [
            SliverAppBar(
              pinned: true,
              expandedHeight: (MediaQuery.sizeOf(context).height * .34).clamp(168.0, 260.0),
              backgroundColor: context.ground,
              foregroundColor: Colors.white,
              leading: Center(
                child: IconButton(
                  style: IconButton.styleFrom(
                    backgroundColor: Colors.black54,
                    foregroundColor: Colors.white,
                    shape: const CircleBorder(),
                    minimumSize: const Size.square(44),
                  ),
                  tooltip: '返回',
                  onPressed: () => Navigator.maybePop(context),
                  icon: const Icon(Icons.arrow_back_rounded),
                ),
              ),
              flexibleSpace: FlexibleSpaceBar(
                background: Stack(
                  fit: StackFit.expand,
                  children: [
                    MobileCover(library, film, wide: true),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.black.withValues(alpha: .4), Colors.transparent, context.ground],
                          stops: const [0, .45, 1],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(
                20,
                4,
                20,
                32,
              ).add(MediaQuery.paddingOf(context).copyWith(top: 0)),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(film.title, style: headline(28)),
                    if (film.originalTitle.isNotEmpty && film.originalTitle != film.title) ...[
                      const SizedBox(height: 5),
                      Text(film.originalTitle, style: TextStyle(color: context.muted, fontSize: 14)),
                    ],
                    const SizedBox(height: 10),
                    Text(
                      [
                        if (film.year > 0) '${film.year}',
                        if (minutes > 0) '$minutes 分钟',
                        if (film.region.isNotEmpty) film.region,
                        ...film.genres.take(3),
                      ].join(' · '),
                      style: TextStyle(color: context.muted, fontSize: 13, height: 1.45),
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        if (bt)
                          FilledButton.icon(
                            onPressed: btLooking ? null : _openBt,
                            icon: const Icon(Icons.play_arrow_rounded),
                            label: Text((library.profile.last(film)?.resume ?? 0) > 0 ? '继续播放' : '播放'),
                          ),
                        if (routes.isNotEmpty && !bt)
                          FilledButton.icon(
                            onPressed: () => _startPlayer(routes),
                            icon: const Icon(Icons.play_arrow_rounded),
                            label: Text((library.profile.last(film)?.resume ?? 0) > 0 ? '继续播放' : '播放'),
                          ),
                        if (routes.isEmpty && !bt)
                          FilledButton.icon(
                            onPressed: looking ? null : _findSources,
                            icon: const Icon(Icons.search),
                            label: const Text('查找播放线路'),
                          ),
                        if (systemRoutes.isNotEmpty && !bt)
                          TextButton.icon(
                            onPressed: () => _systemPlay(context, systemRoutes.first),
                            icon: const Icon(Icons.open_in_new),
                            label: Text(defaultTargetPlatform == TargetPlatform.iOS ? '外部播放' : '系统播放器'),
                          ),
                        OutlinedButton.icon(
                          onPressed: () => _toggle(context),
                          icon: Icon(saved ? Icons.bookmark : Icons.bookmark_border),
                          label: Text(saved ? '已加入想看' : '加入想看'),
                        ),
                      ],
                    ),
                    if (film.description.isNotEmpty) ...[
                      const SizedBox(height: 26),
                      Text('简介', style: headline(21)),
                      const SizedBox(height: 9),
                      Text(film.description, style: const TextStyle(height: 1.6)),
                    ],
                    const SizedBox(height: 26),
                    if (!bt) ...[
                      Text('播放线路', style: headline(21)),
                      const SizedBox(height: 8),
                      if (routes.isEmpty)
                        Text('当前没有已核验的播放线路。', style: TextStyle(color: context.muted))
                      else ...[
                        for (final (index, route) in routes.indexed)
                          ActionRow(
                            route.label.isEmpty ? '打开视频' : route.label,
                            detail: [
                              if (route.quality.isNotEmpty) route.quality,
                              if (route.provider.isNotEmpty) route.provider,
                            ].join(' · '),
                            icon: Icons.play_circle_outline_rounded,
                            onTap: () => _startPlayer(routes, index: index),
                          ),
                      ],
                      if (sourceStatus.isNotEmpty) Text(sourceStatus, style: TextStyle(color: context.muted)),
                      Wrap(
                        children: [
                          TextButton(onPressed: looking ? null : _findSources, child: const Text('查找线路')),
                          TextButton(
                            onPressed: () => chooseMobileSources(context, library),
                            child: const Text('选择片源'),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 22),
                    Text('BT 版本', key: _btSection, style: headline(21)),
                    TextButton(
                      onPressed: btLooking ? null : _findBt,
                      child: Text(btOpened ? '重新查找 BT 版本' : '查看 BT 版本'),
                    ),
                    if (btStatus.isNotEmpty) Text(btStatus, style: TextStyle(color: context.muted)),
                    if (btOpened && options.isNotEmpty) ...[
                      Wrap(
                        spacing: 5,
                        children: [
                          for (final (value, label) in <(BtVersionSource?, String)>[
                            (null, '全部'),
                            (BtVersionSource.yts, 'YTS'),
                            (BtVersionSource.russian, '俄站'),
                          ])
                            ChoiceChip(
                              label: Text(label),
                              selected: btSource == value,
                              onSelected: (_) => setState(() => btSource = value),
                            ),
                        ],
                      ),
                      if (!options.any((option) => btSource == null || btSource!.includes(option.provider)))
                        Text('该来源没有可用版本。', style: TextStyle(color: context.muted)),
                      for (final option in options.where(
                        (option) => btSource == null || btSource!.includes(option.provider),
                      ))
                        ActionRow(
                          option.name,
                          detail: option.details,
                          icon: Icons.play_circle_outline_rounded,
                          onTap: () => _playBt(option),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        );
      },
    ),
  );
}
