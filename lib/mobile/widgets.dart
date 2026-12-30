import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture, defaultTargetPlatform;
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../profile.dart' show Frame, HistorySource;
import '../ui/bt_versions_panel.dart' show btPlaybackNotice;
import '../ui/episode_bt.dart';
import '../ui/imdb.dart';
import '../ui/theme.dart';
import 'downloads.dart';
import 'library.dart';
import 'media.dart';
import 'player.dart';
import 'quality.dart';
import 'sources.dart';

class MobilePoster extends StatelessWidget {
  const MobilePoster(
    this.library,
    this.film,
    this.onTap, {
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
    final grades = bt?.tiers ?? mobileQuality(library).grades(film);
    final pinned = library.profile.filterTier;
    final label = bt == null ? '' : '标称 ';
    final progress = library.profile.last(film)?.fraction ?? 0;
    final scale = math.min(1.3, MediaQuery.textScalerOf(context).scale(1));
    final minutes = film.durationSeconds > 0 ? (film.durationSeconds / 60).round() : 0;
    final metadata = film.isSeries
        ? film.credit
        : [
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
                              '$label${qualityName(grades.contains(pinned) ? pinned : grades.first)}',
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
      final revision = generation, index = current;
      try {
        final cover = widget.library.net.coverView(
          path,
          width: decodeWidth,
          stillNeeded: () => mounted && generation == revision && current == index,
        );
        pending = cover is Uint8List
            ? SynchronousFuture(sized(MemoryImage(cover)))
            : cover.then((bytes) => sized(MemoryImage(bytes)));
      } catch (error, stack) {
        pending = Future.error(error, stack);
      }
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

  Widget _empty(BuildContext context) =>
      widget.placeholder ??
      ColoredBox(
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

class _MobileSynopsis extends StatefulWidget {
  const _MobileSynopsis(this.text, {super.key});
  final String text;

  @override
  State<_MobileSynopsis> createState() => _MobileSynopsisState();
}

class _MobileSynopsisState extends State<_MobileSynopsis> {
  static const previewLines = 4;
  bool expanded = false;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final style = DefaultTextStyle.of(context).style.copyWith(
        color: context.ink.withValues(alpha: .86),
        height: MediaQuery.maybeLineHeightScaleFactorOverrideOf(context) ?? 1.6,
        fontWeight: MediaQuery.boldTextOf(context) ? FontWeight.bold : null,
        letterSpacing: MediaQuery.maybeLetterSpacingOverrideOf(context),
        wordSpacing: MediaQuery.maybeWordSpacingOverrideOf(context),
      );
      final layout = TextPainter(
        text: TextSpan(text: widget.text, style: style),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        locale: Localizations.localeOf(context),
      )..layout(maxWidth: bounds.maxWidth);
      final lines = layout.computeLineMetrics();
      final fullHeight = layout.height;
      layout.dispose();

      final canExpand = lines.length > previewLines + 1;
      final duration = MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : Duration(milliseconds: expanded ? 240 : 200);

      void toggle() {
        if (expanded) {
          Scrollable.ensureVisible(
            context,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
            duration: duration,
            curve: Curves.easeOut,
          );
        }
        setState(() => expanded = !expanded);
      }

      Widget body = Text(widget.text, style: style);
      if (canExpand) {
        final previewHeight = lines.take(previewLines).fold(0.0, (sum, line) => sum + line.height);
        body = TweenAnimationBuilder<double>(
          tween: Tween(end: expanded ? 1.0 : 0.0),
          duration: duration,
          curve: Curves.easeOut,
          builder: (context, progress, child) {
            if (progress == 1) return SelectionArea(child: child!);
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: expanded ? null : toggle,
              child: ShaderMask(
                blendMode: BlendMode.dstIn,
                shaderCallback: (rect) => LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const [.75, 1],
                  colors: [
                    Colors.white,
                    Colors.white.withValues(alpha: .25 + .75 * progress),
                  ],
                ).createShader(rect),
                child: SizedBox(
                  height: previewHeight + (fullHeight - previewHeight) * progress,
                  width: double.infinity,
                  child: Text(
                    widget.text,
                    style: style,
                    maxLines: progress == 0 ? previewLines : null,
                    overflow: TextOverflow.clip,
                  ),
                ),
              ),
            );
          },
          child: body,
        );
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Text('简介', style: headline(21)),
          ),
          body,
          if (canExpand)
            Semantics(
              expanded: expanded,
              child: TextButton.icon(
                onPressed: toggle,
                style: TextButton.styleFrom(
                  foregroundColor: context.accent,
                  padding: const EdgeInsetsDirectional.only(end: 12),
                  minimumSize: const Size(0, 48),
                ),
                iconAlignment: IconAlignment.end,
                icon: AnimatedRotation(
                  turns: expanded ? .5 : 0,
                  duration: duration,
                  curve: Curves.easeOut,
                  child: const Icon(Icons.expand_more_rounded, size: 18),
                ),
                label: Text(expanded ? '收起' : '展开全文', style: const TextStyle(fontWeight: FontWeight.w500)),
              ),
            ),
        ],
      );
    },
  );
}

class MobileDetail extends StatefulWidget {
  const MobileDetail(this.library, this.film, {this.torrent, this.frame, super.key});
  final MobileLibrary library;
  final Film film;
  final BtTitle? torrent;
  final Frame? frame;

  @override
  State<MobileDetail> createState() => _MobileDetailState();
}

class _MobileDetailState extends State<MobileDetail> {
  MobileLibrary get library => widget.library;
  Film get film => widget.film;
  BtTitle? get torrent => widget.torrent;
  MobileQuality get quality => mobileQuality(library);
  final _btSection = GlobalKey();
  final List<MovieSource> found = [];
  StreamSubscription<OnlineUpdate>? _search;
  bool looking = false, btLooking = false, btOpened = false;
  int revision = 0, btRevision = 0;
  BtVersionSource? btSource;
  List<BtOption> options = const [];
  String sourceStatus = '', btStatus = '';
  final _versionUpdates = ValueNotifier(0);

  void _updateVersions(VoidCallback change) {
    setState(change);
    _versionUpdates.value++;
  }

  @override
  void dispose() {
    revision++;
    btRevision++;
    _versionUpdates.dispose();
    _search?.cancel();
    if (looking) unawaited(cancelMobileProbes().catchError((Object _) {}));
    super.dispose();
  }

  List<MovieSource> get routes => mobileRoutes(library, film, [...film.sources, ...found]);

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
    if (!mounted) return;
    // A directory lookup for a saved version may finish after the app is hidden.
    if (versions.isNotEmpty &&
        (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
            ModalRoute.isCurrentOf(context) != true))
      return;
    final frame = widget.frame;
    await playMobile(
      context,
      library,
      film,
      sources,
      index: index,
      versions: versions,
      positionMs: frame == null ? null : (frame.position * 1000).round(),
      previousDurationMs: frame == null ? null : (frame.duration * 1000).round(),
    );
  }

  Future<void> _lookupSources({bool forDownload = false, HistorySource? resume}) async {
    final active = library.enabled;
    final custom = library.profile.custom;
    final target = forDownload ? 0 : library.profile.filterTier;
    final rules = library.catalog.enabledRules(active, custom: custom);
    if (rules.isEmpty) {
      _updateVersions(() => sourceStatus = '请先勾选片源，再查找线路。');
      return;
    }
    final current = ++revision;
    await _search?.cancel();
    if (!mounted || current != revision) return;
    _updateVersions(() {
      looking = true;
      sourceStatus = '正在查找和核验线路…';
      if (!forDownload) found.clear();
    });
    final previousCount = found.length;
    final updates = film.indexed
        ? library.catalog.resolve(film, enabled: active, custom: custom, targetHeight: target)
        : library.catalog.searchOnline(
            film.title,
            exact: film,
            enabled: active,
            custom: custom,
            targetHeight: target,
          );
    final failures = <String, Set<String>>{};
    var fallbackStatus = previousCount > 0 ? '没有找到更多线路。' : '没有找到可播放线路，请更换片源重试。';
    _search = updates.listen(
      (update) {
        if (!mounted || current != revision) return;
        if (update.issue case final issue?) {
          failures.putIfAbsent(issue, () => <String>{}).add(update.name);
        }
        final items = update.film?.sources ?? const <MovieSource>[];
        if (update.film case final movie?) quality.observe(movie);
        _updateVersions(() {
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
        fallbackStatus = '查找失败，请稍后重试。';
      },
      onDone: () {
        if (!mounted || current != revision) return;
        _search = null;
        final previousRoute = resume == null ? null : routes.where(resume.matchesRoute).firstOrNull;
        _updateVersions(() {
          looking = false;
          if (found.length == previousCount) {
            sourceStatus = failures.isEmpty
                ? fallbackStatus
                : failures.entries.map((entry) => '${entry.value.join('、')}：${entry.key}').join('\n');
          } else if (resume != null && previousRoute == null) {
            sourceStatus = '上次的线路不可用，请重新选择播放线路。';
          }
        });
        if (previousRoute != null && ModalRoute.isCurrentOf(context) == true) {
          unawaited(_startPlayer([previousRoute]));
        }
      },
    );
  }

  Future<void> _findBt({HistorySource? resume}) async {
    if (btLooking) return;
    final current = ++btRevision;
    _updateVersions(() {
      btLooking = true;
      btStatus = resume == null ? '正在查找 BT 版本…' : '正在查找上次的 BT 版本…';
      if (resume == null) options = const [];
    });

    BtOption? originalOption() =>
        resume == null ? null : options.where((item) => item.fingerprint == resume.fingerprint).firstOrNull;

    var option = originalOption();
    try {
      if (option == null) {
        final catalog = await library.torrents();
        if (!mounted || current != btRevision) return;
        btOpened = true;
        final original = resume == null ? null : library.profile.last(film)?.film;
        final title =
            (original == null ? null : catalog.titleForBookmark(original)) ??
            torrent ??
            catalog.directoryMatch(film) ??
            catalog.match(film);
        if (title == null) {
          setState(() => btStatus = resume == null ? '没有找到这部影片的 BT 目录。' : '上次的 BT 版本不可用，请重新选择版本。');
          return;
        }
        final next = await catalog.versions(title);
        if (!mounted || current != btRevision) return;
        options = next.where((item) => cleanMagnet(item.magnet) != null).toList();
        option = originalOption();
      }
      btStatus = '';
      if (resume == null && options.isEmpty) btStatus = '没有找到可播放的 BT 版本。';
      if (resume != null && option == null) btStatus = '上次的 BT 版本不可用，请重新选择版本。';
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
      return;
    } finally {
      if (mounted && current == btRevision) _updateVersions(() => btLooking = false);
    }
    if (resume == null || !mounted || ModalRoute.isCurrentOf(context) != true) return;
    if (option != null) await _playBt(option, fromHistory: true);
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

  Future<void> _playBt(BtOption option, {bool fromHistory = false}) async {
    final singleVersion = film.isEpisode || fromHistory;
    final versions = singleVersion
        ? [option]
        : options.where((item) => btSource == null || btSource!.includes(item.provider)).toList();
    final sources = [
      for (final version in versions)
        MovieSource(provider: 'BT', url: version.magnet, label: version.name, tier: version.tier),
    ];
    await _startPlayer(sources, index: versions.indexOf(option), versions: versions);
  }

  Future<void> _findEpisodeBt() async {
    final option = await chooseEpisodeBt(context, film, library.torrents);
    if (mounted && option != null) await _playBt(option);
  }

  Future<void> _resumeEpisodeBt(HistorySource previous) async {
    setState(() {
      btLooking = true;
      btStatus = '正在查找上次的 BT 版本…';
    });
    BtOption? option;
    try {
      final catalog = await library.torrents();
      if (!mounted) return;
      final versions = await catalog.episodeVersions(film, reference: previous.episodeRef);
      option = versions.where((item) => item.fingerprint == previous.fingerprint).firstOrNull;
    } on Exception {
      if (mounted) setState(() => btStatus = '暂时无法查找上次的 BT 版本，请稍后重试。');
      return;
    } finally {
      if (mounted) setState(() => btLooking = false);
    }
    if (!mounted || ModalRoute.isCurrentOf(context) != true) return;
    if (option == null) {
      setState(() => btStatus = '上次的 BT 版本不可用，请重新选择版本。');
      return;
    }
    setState(() => btStatus = '');
    await _playBt(option);
  }

  Future<void> _download(List<MovieSource> routes, {required bool bt}) async {
    if (library.downloads.active) return showMobileDownloadStatus(context, library);

    List<MovieSource> sources() => mobileRoutes(library, film, [
      ...film.sources,
      ...found,
    ], all: true).where((source) => !isMobileLocalMovie(source)).toList();

    final online = !bt && !film.personal;
    if (bt && options.isEmpty) {
      unawaited(_findBt());
    } else if (online && !looking && routes.isEmpty && sources().isEmpty && library.enabled.isNotEmpty) {
      unawaited(_lookupSources(forDownload: true));
    }

    final choice = await showModalBottomSheet<MobileDownloadChoice>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheet) => ListenableBuilder(
        listenable: _versionUpdates,
        builder: (sheet, _) => mobileDownloadVersions(
          sheet,
          sources: sources(),
          versions: options,
          looking: looking,
          btLooking: btLooking,
          hasSites: library.enabled.isNotEmpty,
          onlineStatus: online ? sourceStatus : '',
          btStatus: btStatus,
          findOnline: online
              ? () async {
                  if (library.enabled.isEmpty) {
                    final saved = await chooseMobileSources(sheet, library);
                    if (saved != true || !sheet.mounted || !mounted || library.enabled.isEmpty) return;
                  }
                  await _lookupSources(forDownload: true);
                }
              : null,
          findBt: film.personal || film.isEpisode ? null : _findBt,
        ),
      ),
    );
    if (!mounted || choice == null) return;
    await startMobileDownload(
      context,
      library,
      film,
      choice.source,
      version: choice.version,
      chooseQuality: true,
    );
  }

  Future<void> _resumeLast() async {
    final previous = library.profile.resumeSource(film);
    if (previous == null) {
      if (torrent != null || film.id.startsWith('bt-film:')) {
        await _openBt();
      } else {
        setState(() => btStatus = '上次的 BT 版本不可用，请重新选择版本。');
      }
      return;
    }
    if (!previous.bt) {
      final source = [...film.sources, ...found]
          .where((route) => previous.matchesRoute(route) && library.internalUrl(film, route) != null)
          .firstOrNull;
      if (source == null) {
        if (film.isEpisode) {
          await _lookupSources(resume: previous);
        } else {
          setState(() => sourceStatus = '上次的线路不可用，请重新选择播放线路。');
        }
        return;
      }
      await _startPlayer([source]);
      return;
    }
    if (film.isEpisode) {
      await _resumeEpisodeBt(previous);
      return;
    }
    final source = film.sources
        .where((route) => previous.matchesRoute(route) && library.internalUrl(film, route) != null)
        .firstOrNull;
    if (source != null) {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          scrollable: true,
          title: const Text('确认 BT 播放'),
          content: const Text('将连接 BT 节点，其他节点可看到你的 IP，可能上传分片并消耗流量。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('开始播放')),
          ],
        ),
      );
      if (accepted == true && mounted) await _startPlayer([source]);
      return;
    }
    await _findBt(resume: previous);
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

  Widget _tools(List<MovieSource> routes, {required bool bt}) {
    final saved = library.profile.saved(film);
    final external = bt
        ? null
        : routes.where((route) => library.playableUrl(film, route) != null).firstOrNull;
    final available = bt || options.isNotEmpty || routes.any((route) => !isMobileLocalMovie(route));
    final line = context.ink.withValues(alpha: context.night ? .08 : .10);
    final divider = VerticalDivider(width: 1, thickness: 1, indent: 12, endIndent: 12, color: line);

    Widget tool(IconData icon, String label, VoidCallback? action, {bool accent = false, bool wide = false}) {
      final symbol = Icon(icon, size: 19, color: accent ? context.accent : null);
      final text = Text(label, textAlign: TextAlign.center);
      return TextButton(
        style: TextButton.styleFrom(
          foregroundColor: context.ink.withValues(alpha: .88),
          minimumSize: Size(0, wide ? 48 : 60),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
          shape: const RoundedRectangleBorder(),
          textStyle: const TextStyle(
            fontFamily: bodyFont,
            fontSize: 12,
            height: 1.25,
            fontWeight: FontWeight.w500,
          ),
        ),
        onPressed: action,
        child: wide
            ? Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  symbol,
                  const SizedBox(width: 8),
                  Flexible(child: text),
                ],
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [symbol, const SizedBox(height: 5), text],
              ),
      );
    }

    final download = ListenableBuilder(
      listenable: library.downloads,
      builder: (context, _) {
        if (library.downloads.active) {
          return tool(
            Icons.downloading_rounded,
            '下载进度',
            () => showMobileDownloadStatus(context, library),
            accent: true,
          );
        }
        if (!available && routes.isNotEmpty) {
          return tool(Icons.download_done_rounded, '已在本机', null);
        }
        final canChoose = !btLooking && (available || !film.personal && !looking);
        return tool(Icons.download_outlined, '下载', canChoose ? () => _download(routes, bt: bt) : null);
      },
    );
    final bookmark = Semantics(
      selected: saved,
      child: tool(
        saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
        saved ? '已加入想看' : '加入想看',
        () => _toggle(context),
        accent: saved,
      ),
    );
    return Material(
      color: context.night ? context.panel : const Color(0xffebe7dd),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: line),
      ),
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (context, bounds) {
          final split = bounds.maxWidth / 3 < MediaQuery.textScalerOf(context).scale(12) * 5 + 10;
          final system = external == null
              ? null
              : tool(
                  Icons.open_in_new_rounded,
                  defaultTargetPlatform == TargetPlatform.iOS ? '外部播放' : '系统播放器',
                  () => _systemPlay(context, external),
                  wide: split,
                );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (system != null && split) ...[system, Divider(height: 1, color: line)],
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (system != null && !split) ...[Expanded(child: system), divider],
                    Expanded(child: download),
                    divider,
                    Expanded(child: bookmark),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: ListenableBuilder(
      listenable: Listenable.merge([library, quality]),
      builder: (context, _) {
        final routes = this.routes;
        final description = film.description.trim().replaceAll(RegExp(r'\n(?:[ \t\r]*\n)+'), '\n');
        final bt = torrent != null || film.id.startsWith('bt-film:');
        final history = library.profile.last(film);
        final hasResume = history != null && history.resume > 0;
        final continuing = widget.frame == null && hasResume;
        final historySource = continuing ? library.profile.resumeSource(film) : null;
        final historyBt = history?.film.id.startsWith('bt-film:') == true;
        final resumeLast = continuing && (historySource != null || historyBt || bt);
        final VoidCallback? primary;
        if (resumeLast) {
          primary = btLooking || film.isEpisode && looking ? null : _resumeLast;
        } else if (bt) {
          primary = btLooking ? null : _openBt;
        } else {
          primary = () => _startPlayer(routes);
        }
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
                    MobileWarmCandidate(
                      library: library,
                      film: film,
                      source: bt ? null : routes.firstOrNull,
                      child: Text(film.title, style: headline(28)),
                    ),
                    if (widget.frame case final frame?)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          '留影位置 · ${mobileTime((frame.position * 1000).round())}',
                          style: TextStyle(color: context.accent, fontWeight: FontWeight.w600),
                        ),
                      ),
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
                    const SizedBox(height: 6),
                    ImdbScore(library.catalog.ratings, film),
                    const SizedBox(height: 20),
                    if (resumeLast || bt || routes.isNotEmpty) ...[
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(0, 48),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            textStyle: const TextStyle(
                              fontFamily: bodyFont,
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          onPressed: primary,
                          icon: const Icon(Icons.play_arrow_rounded, size: 20),
                          label: Text(hasResume ? '继续播放' : '播放'),
                        ),
                      ),
                      const SizedBox(height: 10),
                    ],
                    _tools(routes, bt: bt),
                    if (historySource?.bt == true && !film.personal)
                      Text('继续播放将连接 BT 节点，可能公开 IP 并上传分片。', style: TextStyle(color: context.muted)),
                    if (description.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      _MobileSynopsis(description, key: ValueKey(film.id)),
                    ],
                    const SizedBox(height: 26),
                    if (!bt) ...[
                      Text('播放线路', style: headline(21)),
                      if (library.profile.locked)
                        TextButton(
                          onPressed: () => showMobileQuality(context, library),
                          child: Text('已固定 ${qualityName(library.profile.tier)} · 调整画质'),
                        ),
                      const SizedBox(height: 8),
                      if (routes.isEmpty)
                        Text('当前没有已核验的播放线路。', style: TextStyle(color: context.muted))
                      else ...[
                        for (final (index, route) in routes.indexed)
                          ActionRow(
                            route.label.isEmpty ? '打开视频' : route.label,
                            detail: [
                              if (route.quality.isNotEmpty) '实测 ${route.quality}',
                              if (route.provider.isNotEmpty) route.provider,
                            ].join(' · '),
                            icon: Icons.play_circle_outline_rounded,
                            onTap: () => _startPlayer(routes, index: index),
                          ),
                      ],
                      Wrap(
                        children: [
                          TextButton(onPressed: looking ? null : _lookupSources, child: const Text('查找线路')),
                          TextButton(
                            onPressed: () async {
                              final saved = await chooseMobileSources(context, library);
                              if (saved == true && mounted && library.enabled.isNotEmpty)
                                await _lookupSources();
                            },
                            child: const Text('选择片源'),
                          ),
                        ],
                      ),
                      if (sourceStatus.isNotEmpty) Text(sourceStatus, style: TextStyle(color: context.muted)),
                    ],
                    if (film.isEpisode) ...[
                      const SizedBox(height: 22),
                      TextButton(onPressed: btLooking ? null : _findEpisodeBt, child: const Text('查找 BT 版本')),
                      if (btStatus.isNotEmpty) Text(btStatus, style: TextStyle(color: context.muted)),
                    ] else ...[
                      const SizedBox(height: 22),
                      Text('BT 版本', key: _btSection, style: headline(21)),
                      if (bt && torrent != null && torrent!.tiers.isNotEmpty)
                        Text(
                          '目录标称 ${torrent!.tiers.map(qualityName).join(' / ')}',
                          style: TextStyle(color: context.muted),
                        ),
                      TextButton(
                        onPressed: btLooking ? null : _findBt,
                        child: Text(btOpened ? '重新查找 BT 版本' : '查看 BT 版本'),
                      ),
                      if (btStatus.isNotEmpty) Text(btStatus, style: TextStyle(color: context.muted)),
                      if (btOpened && options.isNotEmpty) ...[
                        Text(btPlaybackNotice, style: TextStyle(color: context.muted)),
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
                            onTap: btLooking ? null : () => _playBt(option),
                          ),
                      ],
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
