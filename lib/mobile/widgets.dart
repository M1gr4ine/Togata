import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture, defaultTargetPlatform;
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../profile.dart' show Frame, HistorySource;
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
    final quality = mobileQuality(library);
    final observed = bt != null ? quality.btGrades(bt!) : quality.grades(film);
    final grades = observed.isNotEmpty ? observed : bt?.tiers ?? const <int>[];
    final pinned = library.profile.filterTier;
    final label = bt == null
        ? ''
        : observed.isNotEmpty
        ? '实测 '
        : '标称 ';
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
                              '$label${qualityName(observed.contains(pinned) ? pinned : grades.first)}',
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

  @override
  void initState() {
    super.initState();
    // Local directory only. Never contact a directory site or peers on entry.
    if (!film.isEpisode &&
        (torrent != null ||
            film.id.startsWith('bt-film:') ||
            !film.personal && film.durationSeconds >= 3600)) {
      unawaited(_loadMeasurements());
    }
  }

  Future<void> _loadMeasurements() async {
    try {
      await quality.load();
    } catch (_) {
      // Ordinary playback remains available without the optional BT index.
    }
  }

  @override
  void dispose() {
    revision++;
    btRevision++;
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

  Future<void> _findSources({bool download = false, HistorySource? resume}) async {
    final active = library.enabled;
    final custom = library.profile.custom;
    final target = library.profile.filterTier;
    final rules = library.catalog.enabledRules(active, custom: custom);
    if (rules.isEmpty) {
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
        ? library.catalog.resolve(film, enabled: active, custom: custom, targetHeight: target)
        : library.catalog.searchOnline(
            film.title,
            exact: film,
            enabled: active,
            custom: custom,
            targetHeight: target,
          );
    final failures = <String, Set<String>>{};
    var fallbackStatus = '没有找到可播放线路，请更换片源重试。';
    _search = updates.listen(
      (update) {
        if (!mounted || current != revision) return;
        if (update.issue case final issue?) {
          failures.putIfAbsent(issue, () => <String>{}).add(update.name);
        }
        final items = update.film?.sources ?? const <MovieSource>[];
        if (update.film case final movie?) quality.observe(movie);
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
        fallbackStatus = '查找失败，请稍后重试。';
      },
      onDone: () {
        if (!mounted || current != revision) return;
        final previousRoute = resume == null ? null : routes.where(resume.matchesRoute).firstOrNull;
        setState(() {
          looking = false;
          if (found.isEmpty) {
            sourceStatus = failures.isEmpty
                ? fallbackStatus
                : failures.entries.map((entry) => '${entry.value.join('、')}：${entry.key}').join('\n');
          } else if (resume != null && previousRoute == null) {
            sourceStatus = '上次的线路不可用，请重新选择播放线路。';
          }
        });
        if (ModalRoute.isCurrentOf(context) == true) {
          if (previousRoute != null) {
            unawaited(_startPlayer([previousRoute]));
          } else if (download && found.isNotEmpty) {
            unawaited(_download(routes, const [], bt: false));
          }
        }
      },
    );
  }

  Future<void> _findBt({HistorySource? resume}) async {
    if (btLooking) return;
    final current = ++btRevision;
    setState(() {
      btLooking = true;
      btStatus = resume == null ? '正在查找 BT 版本…' : '正在查找上次的 BT 版本…';
      if (resume == null) options = const [];
    });

    BtOption? originalOption() =>
        resume == null ? null : options.where((item) => item.fingerprint == resume.fingerprint).firstOrNull;

    BtEdition? edition;
    var option = originalOption();
    try {
      final catalog = await quality.load();
      if (!mounted || current != btRevision) return;
      if (resume != null) {
        edition =
            quality.editions(film, title: torrent).where(resume.matchesEdition).firstOrNull ??
            library.profile.resolveBtHistory(film, catalog);
        if (edition != null && !resume.matchesEdition(edition)) edition = null;
      }
      if (edition == null && option == null) {
        btOpened = true;
        final title =
            torrent ??
            catalog.titleForBookmark(film) ??
            quality.checked?.titleFor(film) ??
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
      if (resume != null && edition == null && option == null) btStatus = '上次的 BT 版本不可用，请重新选择版本。';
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
      if (mounted && current == btRevision) setState(() => btLooking = false);
    }
    if (resume == null || !mounted || ModalRoute.isCurrentOf(context) != true) return;
    if (edition != null) return _openMeasured(edition);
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

  Future<bool> _consent({required bool measured}) async {
    if (measured && library.profile.directVerifiedBt) return true;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: Text(measured ? '播放已核验 BT 版本' : '确认 BT 播放'),
        content: const Text('将连接 BT 节点，其他节点可看到你的 IP，可能上传分片并消耗流量。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
          if (measured)
            TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('以后直接播放已核验版本')),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(measured ? '仅这一次' : '开始播放'),
          ),
        ],
      ),
    );
    if (accepted == null || !mounted) return false;
    if (accepted) {
      try {
        await quality.setDirect(true);
      } catch (_) {
        if (mounted) setState(() => btStatus = '无法保存偏好，请重试。');
        return false;
      }
    }
    return mounted;
  }

  Future<void> _openMeasured(BtEdition edition, {bool download = false}) async {
    if (btLooking) return;
    if (!download && !await _consent(measured: true)) return;
    if (!mounted) return;
    final current = ++btRevision;
    setState(() {
      btLooking = true;
      btStatus = '正在核对已实测版本…';
    });
    try {
      final option = await quality.resolve(edition);
      if (!mounted || current != btRevision) return;
      if (option == null) {
        setState(() => btStatus = '记录已过期或版本已改变，请重新选择。');
        return;
      }
      if (!quality.editions(film, title: torrent).any((row) => row.matches(option)) &&
          library.profile.resolveBtHistory(film, quality.catalog!)?.matches(option) != true) {
        setState(() => btStatus = '没有匹配的实测记录，请重新选择。');
        return;
      }
      final source = edition.route.copyWith(url: option.magnet, label: option.name);
      setState(() {
        btLooking = false;
        btStatus = '';
      });
      if (ModalRoute.isCurrentOf(context) == true &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        if (download) {
          await startMobileDownload(context, library, film, source, version: option);
        } else {
          await _startPlayer([source], versions: [option]);
        }
      }
    } catch (_) {
      if (mounted && current == btRevision) setState(() => btStatus = '暂时无法核对目录版本，请重试。');
    } finally {
      if (mounted && current == btRevision) setState(() => btLooking = false);
    }
  }

  Future<void> _playBt(BtOption option, {bool fromHistory = false}) async {
    final singleVersion = film.isEpisode || fromHistory;
    if (!singleVersion) {
      final checked = quality.editions(film, title: torrent).where((row) => row.matches(option)).firstOrNull;
      if (checked != null) return _openMeasured(checked);
    }
    if (!await _consent(measured: false) || !mounted) return;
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

  Future<void> _download(List<MovieSource> routes, List<BtEdition> editions, {required bool bt}) async {
    if (library.downloads.active) return showMobileDownloadStatus(context, library);
    if (bt && options.isEmpty && editions.isEmpty) {
      await _openBt();
      if (!mounted) return;
    }
    final choices = <(String, String, Future<void> Function())>[
      for (final (index, source) in routes.indexed)
        if (!isMobileLocalMovie(source))
          (
            source.label.isEmpty
                ? (source.provider.isEmpty ? '线路 ${index + 1}' : source.provider)
                : source.label,
            [
              source.quality,
              publicWeb(source.url)?.host ?? '',
            ].where((value) => value.isNotEmpty).join(' · '),
            () => startMobileDownload(context, library, film, source),
          ),
      for (final edition in editions)
        (
          '${edition.listing.provider} · 实测 ${edition.route.quality}',
          'BT',
          () => _openMeasured(edition, download: true),
        ),
      for (final option in options.where(
        (option) =>
            (btSource == null || btSource!.includes(option.provider)) &&
            !editions.any((edition) => edition.matches(option)),
      ))
        (
          option.name,
          option.details,
          () => startMobileDownload(
            context,
            library,
            film,
            MovieSource(provider: 'BT', url: option.magnet, label: option.name, tier: option.tier),
            version: option,
          ),
        ),
    ];
    if (choices.isEmpty) return;
    if (choices.length == 1) return choices.single.$3();
    final selected = await showModalBottomSheet<int>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text('选择下载线路', style: headline(20)),
            ),
            for (final (index, (title, detail, _)) in choices.indexed)
              ActionRow(
                title,
                detail: detail,
                icon: Icons.download_outlined,
                onTap: () => Navigator.pop(sheet, index),
              ),
          ],
        ),
      ),
    );
    if (mounted && selected != null) await choices[selected].$3();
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
          await _findSources(resume: previous);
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
      if (await _consent(measured: false) && mounted) await _startPlayer([source]);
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

  @override
  Widget build(BuildContext context) => Scaffold(
    body: ListenableBuilder(
      listenable: Listenable.merge([library, quality]),
      builder: (context, _) {
        final routes = this.routes;
        final systemRoutes = routes.where((source) => library.playableUrl(film, source) != null).toList();
        final bt = torrent != null || film.id.startsWith('bt-film:');
        final editions = film.isEpisode ? const <BtEdition>[] : quality.editions(film, title: torrent);
        final preferred = editions
            .where((e) => !library.profile.locked || e.measurement.tier == library.profile.tier)
            .firstOrNull;
        final history = library.profile.last(film);
        final hasResume = history != null && history.resume > 0;
        final continuing = widget.frame == null && hasResume;
        final historySource = continuing ? library.profile.resumeSource(film) : null;
        final historyBt = history?.film.id.startsWith('bt-film:') == true;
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
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        if (continuing && (historySource != null || historyBt || bt))
                          FilledButton.icon(
                            onPressed: btLooking || film.isEpisode && looking ? null : _resumeLast,
                            icon: const Icon(Icons.play_arrow_rounded),
                            label: const Text('继续播放'),
                          )
                        else if ((bt || routes.isEmpty) && preferred != null)
                          FilledButton.icon(
                            onPressed: btLooking ? null : () => _openMeasured(preferred),
                            icon: const Icon(Icons.play_arrow_rounded),
                            label: Text('播放 BT · 实测 ${preferred.route.quality}'),
                          )
                        else if (bt)
                          FilledButton.icon(
                            onPressed: btLooking ? null : _openBt,
                            icon: const Icon(Icons.play_arrow_rounded),
                            label: Text(hasResume ? '继续播放' : '播放'),
                          ),
                        if (routes.isNotEmpty && !bt && !(continuing && (historySource != null || historyBt)))
                          FilledButton.icon(
                            onPressed: () => _startPlayer(routes),
                            icon: const Icon(Icons.play_arrow_rounded),
                            label: Text(hasResume ? '继续播放' : '播放'),
                          ),
                        if (routes.isEmpty && !bt)
                          FilledButton.icon(
                            onPressed: looking ? null : _findSources,
                            icon: const Icon(Icons.search),
                            label: const Text('查找播放线路'),
                          ),
                        ListenableBuilder(
                          listenable: library.downloads,
                          builder: (context, _) {
                            final active = library.downloads.active;
                            final available =
                                bt ||
                                editions.isNotEmpty ||
                                options.isNotEmpty ||
                                routes.any((route) => !isMobileLocalMovie(route));
                            VoidCallback? download;
                            if (active || available && !btLooking) {
                              download = () => _download(routes, editions, bt: bt);
                            } else if (routes.isEmpty && !film.personal && !looking && !btLooking) {
                              download = () => _findSources(download: true);
                            }
                            return OutlinedButton.icon(
                              onPressed: download,
                              icon: Icon(active ? Icons.downloading_rounded : Icons.download_outlined),
                              label: Text(
                                active
                                    ? '下载进度'
                                    : !available && routes.isNotEmpty
                                    ? '已在本机'
                                    : '下载',
                              ),
                            );
                          },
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
                          TextButton(onPressed: looking ? null : _findSources, child: const Text('查找线路')),
                          TextButton(
                            onPressed: () => chooseMobileSources(context, library),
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
                      for (final edition in editions)
                        ActionRow(
                          '${edition.listing.provider} · 实测 ${edition.route.quality}',
                          detail:
                              '${edition.measurement.width} × ${edition.measurement.height} · '
                              '${(edition.measurement.seconds / 60).round()} 分钟 · 已核验',
                          icon: Icons.play_circle_outline_rounded,
                          onTap: btLooking ? null : () => _openMeasured(edition),
                        ),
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
                            detail: [
                              option.details,
                              if (editions.where((row) => row.matches(option)).firstOrNull
                                  case final edition?)
                                '实测 ${edition.route.quality}',
                            ].join(' · '),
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
