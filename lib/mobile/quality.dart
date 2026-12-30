import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../grade_index.dart';
import '../profile.dart';
import '../transport.dart';
import '../ui/settings_ui.dart';
import '../ui/theme.dart';
import 'library.dart';

final _quality = Expando<MobileQuality>();

MobileQuality mobileQuality(MobileLibrary library) => _quality[library] ??= MobileQuality(library);

class MobileQuality extends ChangeNotifier {
  MobileQuality(this.library);
  final MobileLibrary library;
  Profile get profile => library.profile;
  late final _ordinary = GradeIndex(
    activeSources: (film) => library.catalog.activeSources(film, enabled: library.enabled),
    rememberEnabled: () => profile.remember,
  );

  // Reuse the desktop's short-lived, provider-scoped observations. Never
  // serialize a resolved URL in the mobile profile or the local BT journal.
  void observe(Film film) {
    if (!profile.remember || film.personal || film.indexed) return;
    final previous = _ordinary.revision;
    for (final source in film.sources) {
      if (source.verified && source.knownSize && source.provider != 'BT') _ordinary.observe(source);
    }
    if (_ordinary.revision == previous) return;
    _ordinary.remember(film);
    notifyListeners();
  }

  Iterable<Film> verifiedFilms() => _ordinary.recent();

  List<int> grades(Film film) {
    final direct = film.sources.any((s) => s.provider == 'BT')
        ? film.copyWith(sources: film.sources.where((s) => s.provider != 'BT').toList())
        : film;
    return {
      ...library.catalog.grades(direct, enabled: library.enabled),
      ..._ordinary.sampledGrades(film),
    }.toList()..sort((x, y) => y - x);
  }

  Future<void> choose(int? tier) async {
    if (tier != null && !qualityModes.contains(tier)) throw ArgumentError.value(tier);
    final before = (profile.tier, profile.qualityPicked);
    profile.tier = tier ?? 1080;
    profile.qualityPicked = tier != null;
    try {
      await profile.save();
    } catch (_) {
      profile.tier = before.$1;
      profile.qualityPicked = before.$2;
      rethrow;
    } finally {
      notifyListeners();
    }
  }

  // Older mobile profiles also carry the desktop's warmup=true default.
  // Require a separate local opt-in before spending any mobile data.
  String get _optIn => p.join(profile.paths.profile, 'mobile-warmup');
  late bool _allowed = _readOptIn();
  bool _readOptIn() {
    try {
      final file = File(_optIn);
      return file.existsSync() && file.lengthSync() == 1 && file.readAsBytesSync().single == 1;
    } on IOException {
      return false;
    }
  }

  bool get warmup => profile.warmup && _allowed;
  Future<void> setWarmup(bool enabled) async {
    final before = profile.warmup;
    if (!enabled) _cancelWarm();
    profile.warmup = enabled;
    try {
      await profile.save();
      await atomicWrite(_optIn, [enabled ? 1 : 0]);
      _allowed = enabled;
    } catch (_) {
      profile.warmup = before;
      rethrow;
    } finally {
      notifyListeners();
    }
  }

  DateTime? _lastRequest;
  Object? _owner;
  Timer? _delay;
  MobileWarmRequest? _request;

  void cancelWarm(Object owner) {
    if (_owner == owner) _cancelWarm();
  }

  void _cancelWarm() {
    _delay?.cancel();
    _request?.close();
    _request = null;
    _owner = null;
  }

  void schedule(Object owner, Film film, MovieSource? source) {
    cancelWarm(owner);
    if (!warmup || !allowsWarmup(library, film, source)) return;
    _cancelWarm();
    _owner = owner;
    _delay = Timer(const Duration(milliseconds: 850), () async {
      if (!allowsWarmup(library, film, source) || !warmup) return;
      final now = DateTime.now();
      if (_lastRequest != null && now.difference(_lastRequest!) < const Duration(seconds: 30)) return;
      _lastRequest = now;
      final job = _request = MobileWarmRequest();
      try {
        await job.read(source!);
      } catch (_) {
        // A speculative connection never changes a route's measured grade.
      } finally {
        if (identical(_request, job)) _cancelWarm();
      }
    });
  }
}

bool allowsWarmup(MobileLibrary library, Film film, MovieSource? source) {
  if (source == null ||
      source.local ||
      source.provider == 'BT' ||
      film.personal ||
      film.id.startsWith('bt-film:') ||
      !library.profile.warmup ||
      publicWeb(source.url)?.scheme != 'https' ||
      (!source.verified && !source.knownSize) ||
      !library.enabled.contains(source.provider) ||
      library.profile.locked && !sourceHasGrade(source, library.profile.tier))
    return false;
  return library.internalUrl(film, source) == source.url;
}

/// Read a bounded prefix through Rust so playback can reuse its connection
/// pool. Redirects and secondary resources are never followed by Dart.
class MobileWarmRequest {
  RustRelay? _relay;
  HttpClient? _client;
  static const limit = 128 * 1024;
  Future<void> read(MovieSource source) async {
    if (source.provider == 'BT' || publicWeb(source.url)?.scheme != 'https') return;
    final relay = _relay = RustRelay.open(source.url, hls: source.hls, vodOnly: source.hls);
    try {
      await readLoopback(relay.uri, hls: source.hls).timeout(const Duration(seconds: 5));
    } finally {
      close();
    }
  }

  Future<void> readLoopback(Uri uri, {required bool hls}) async {
    if (uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        !uri.hasPort ||
        uri.port < 1024 ||
        uri.port > 65535 ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        !RegExp(r'^/[a-f0-9]{48}/0(?:\.(?:mp4|m4v|mov|mkv|webm|avi|ogv|ts|m3u8))?$').hasMatch(uri.path) ||
        hls != uri.path.endsWith('.m3u8'))
      throw const FormatException('预读地址无效。');
    final client = _client = HttpClient()..findProxy = (_) => 'DIRECT';
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    if (!hls) request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${limit - 1}');
    final response = await request.close();
    if (response.statusCode != (hls ? 200 : 206) || response.contentLength > limit) return;
    var bytes = 0;
    await for (final chunk in response) {
      bytes += chunk.length;
      if (bytes >= limit) break;
    }
  }

  void close() {
    _client?.close(force: true);
    _client = null;
    _relay?.close();
    _relay = null;
  }
}

List<MovieSource> mobileRoutes(
  MobileLibrary library,
  Film film,
  Iterable<MovieSource> sources, {
  bool all = false,
}) {
  final profile = library.profile;
  final seen = <String>{};
  return rankSources(
    sources.where(
      (s) =>
          s.provider != 'BT' &&
          library.internalUrl(film, s) != null &&
          (all ||
              !profile.locked ||
              film.personal ||
              sourceHasGrade(s, profile.tier) && sameCut(film.durationSeconds, s.durationSeconds)) &&
          seen.add(s.url),
    ),
    preferredTier: profile.tier,
  );
}

class MobileWarmCandidate extends StatefulWidget {
  const MobileWarmCandidate({
    super.key,
    required this.library,
    required this.film,
    required this.source,
    required this.child,
  });
  final MobileLibrary library;
  final Film film;
  final MovieSource? source;
  final Widget child;
  @override
  State<MobileWarmCandidate> createState() => _MobileWarmCandidateState();
}

class _MobileWarmCandidateState extends State<MobileWarmCandidate> with WidgetsBindingObserver {
  MobileQuality get quality => mobileQuality(widget.library);
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    quality.addListener(_update);
    widget.library.addListener(_update);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.valuesOf(context).enabled && ModalRoute.isCurrentOf(context) == true;
    _update();
  }

  @override
  void didUpdateWidget(MobileWarmCandidate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.library != widget.library) {
      mobileQuality(oldWidget.library)
        ..cancelWarm(this)
        ..removeListener(_update);
      oldWidget.library.removeListener(_update);
      quality.addListener(_update);
      widget.library.addListener(_update);
    }
    if (oldWidget.source != widget.source ||
        oldWidget.film != widget.film ||
        oldWidget.library != widget.library)
      _update();
  }

  void _update() {
    if (_visible && WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      quality.schedule(this, widget.film, widget.source);
    } else {
      quality.cancelWarm(this);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _update();

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    quality
      ..cancelWarm(this)
      ..removeListener(_update);
    widget.library.removeListener(_update);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

Future<void> showMobileQuality(BuildContext context, MobileLibrary library) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      backgroundColor: context.ground,
      builder: (_) => _QualitySheet(mobileQuality(library)),
    );

class _QualitySheet extends StatefulWidget {
  const _QualitySheet(this.quality);
  final MobileQuality quality;
  @override
  State<_QualitySheet> createState() => _QualitySheetState();
}

class _QualitySheetState extends State<_QualitySheet> {
  MobileQuality get quality => widget.quality;
  bool saving = false;
  bool failed = false;

  Future<void> _save(Future<void> Function() action) async {
    if (saving) return;
    setState(() {
      saving = true;
      failed = false;
    });
    try {
      await action();
    } catch (_) {
      failed = true;
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final profile = quality.profile;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('首选画质', style: headline(22)),
                TextButton(
                  onPressed: saving || !profile.qualityPicked
                      ? null
                      : () => _save(() => quality.choose(null)),
                  child: const Text('恢复默认匹配'),
                ),
              ],
            ),
            if (!profile.qualityPicked) const Hint('默认优先 1080p，显示各档影片。'),
            SettingsGroup(
              children: [
                for (final tier in [0, 2160, 1440, 1080, 720])
                  Semantics(
                    checked: profile.qualityPicked && profile.tier == tier,
                    inMutuallyExclusiveGroup: true,
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                      ),
                      minTileHeight: 48,
                      title: Text(tier == 0 ? '自动' : qualityName(tier)),
                      trailing: profile.qualityPicked && profile.tier == tier
                          ? Icon(Icons.check_rounded, color: context.accent)
                          : null,
                      enabled: !saving,
                      onTap: saving
                          ? null
                          : () => _save(() => quality.choose(tier)),
                    ),
                  ),
              ],
            ),
            if (failed) const Hint('保存失败，请重试。', warning: true),
          ],
        ),
      ),
    );
  }
}
