import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../grade_index.dart';
import '../profile.dart';
import '../transport.dart';
import '../ui/theme.dart';
import 'library.dart';
import 'media.dart';

final _quality = Expando<MobileQuality>();

MobileQuality mobileQuality(MobileLibrary library) => _quality[library] ??= MobileQuality(library);

/// The same directory and 30-day acceptance rules back the posters, detail
/// page and batch queue. Neither a saved magnet nor its label grants consent.
class MobileQuality extends ChangeNotifier {
  MobileQuality(this.library);
  final MobileLibrary library;
  Profile get profile => library.profile;
  BtCatalog? catalog;
  BtVerifiedIndex? _index;
  final _byListing = <String, List<BtMeasurement>>{};
  DateTime? _expiry;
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

  Iterable<Film> get recent => _ordinary.recent();

  Future<BtCatalog> load() async {
    final data = catalog ?? await library.torrents();
    if (catalog != data) {
      catalog = data;
      refresh();
    }
    return data;
  }

  void refresh() {
    _rebuild();
    notifyListeners();
  }

  void _rebuild() {
    _byListing.clear();
    _index = catalog?.verifiedIndex(additional: profile.measurements, blocked: profile.blocked);
    _expiry = _index?.nextExpiry;
    for (final row in _index?.records ?? const <BtMeasurement>[]) {
      _byListing.putIfAbsent(row.url, () => []).add(row);
    }
  }

  BtVerifiedIndex? get checked {
    if (_expiry?.isAfter(DateTime.now()) == false) _rebuild();
    return _index;
  }

  List<BtEdition> editions(Film film, {BtTitle? title}) {
    final index = checked;
    if (index == null || film.personal) return const [];
    final bookmark = title ?? catalog?.titleForBookmark(film);
    final now = DateTime.now();
    final rows = bookmark == null
        ? index.forFilm(film, now: now)
        : [
            for (final listing in bookmark.listings)
              for (final row in _byListing[listing.url] ?? const <BtMeasurement>[])
                if (row.valid(listing, now) && sameCut(row.seconds, film.durationSeconds))
                  BtEdition(listing, row),
          ];
    final result = rows.where((e) => !profile.blocked.contains(e.measurement.fingerprint)).toList();
    result.sort((a, b) {
      final x = a.measurement.tier, y = b.measurement.tier;
      if (x == y) return b.measurement.checkedAt.compareTo(a.measurement.checkedAt);
      return x == profile.tier
          ? -1
          : y == profile.tier
          ? 1
          : y - x;
    });
    return result;
  }

  List<int> btGrades(BtTitle title, {bool russian = false, bool upgrades = false}) {
    final now = DateTime.now();
    return {
      for (final listing in title.listings)
        if (!russian || listing.provider != 'YTS')
          for (final row in _byListing[listing.url] ?? const <BtMeasurement>[])
            if (row.fresh(now) &&
                !profile.blocked.contains(row.fingerprint) &&
                (!upgrades || title.upgrade(row.tier, russian: russian)))
              row.tier,
    }.toList()..sort((x, y) => y - x);
  }

  List<int> grades(Film film) {
    final direct = film.sources.any((s) => s.provider == 'BT')
        ? film.copyWith(sources: film.sources.where((s) => s.provider != 'BT').toList())
        : film;
    return {
      ...library.catalog.grades(direct, enabled: library.enabled),
      ..._ordinary.sampledGrades(film),
      for (final e in editions(film)) e.measurement.tier,
    }.toList()..sort((x, y) => y - x);
  }

  Future<BtOption?> resolve(BtEdition edition) async {
    final data = await load();
    final row = edition.measurement;
    bool valid() =>
        !profile.blocked.contains(row.fingerprint) &&
        row.valid(edition.listing, DateTime.now()) &&
        data.verifiedIndex(additional: profile.measurements, blocked: profile.blocked).records.contains(row);
    if (!valid()) return null;
    final rows = await data.directory(edition.listing.url, expected: edition.listing);
    if (!valid()) return null;
    final option = rows.where(edition.matches).firstOrNull;
    if (option != null) return option;
    profile.blocked.add(row.fingerprint);
    profile.measurements.removeWhere((item) => item.fingerprint == row.fingerprint);
    refresh();
    await profile.save();
    return null;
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

  Future<void> setDirect(bool enabled) async {
    final before = profile.directVerifiedBt;
    profile.directVerifiedBt = enabled;
    try {
      await profile.save();
    } catch (_) {
      profile.directVerifiedBt = before;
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
      !library.profile.online ||
      library.enabled.isEmpty ||
      !library.profile.warmup ||
      publicWeb(source.url)?.scheme != 'https' ||
      (!source.verified && !source.knownSize) ||
      (!const {'Studio', 'Classics'}.contains(source.provider) &&
          !library.enabled.contains(source.provider)) ||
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

List<MovieSource> mobileRoutes(MobileLibrary library, Film film, Iterable<MovieSource> sources) {
  final profile = library.profile;
  final seen = <String>{};
  return rankSources(
    sources.where(
      (s) =>
          s.provider != 'BT' &&
          library.internalUrl(film, s) != null &&
          (!profile.locked ||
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

Future<void> showMobileQuality(BuildContext context, MobileLibrary library) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  backgroundColor: context.panel,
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
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('首选画质', style: headline(23)),
            const SizedBox(height: 8),
            const Text('默认优先 1080p，显示所有影片。固定画质后，普通片库只列出有这档实测画质的影片。自动模式优先选择更高清的线路。'),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final tier in [0, 2160, 1440, 1080, 720])
                  ChoiceChip(
                    label: Text(tier == 0 ? '自动' : qualityName(tier)),
                    selected: profile.qualityPicked && profile.tier == tier,
                    onSelected: saving ? null : (_) => _save(() => quality.choose(tier)),
                  ),
              ],
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: saving ? null : () => _save(() => quality.choose(null)),
                child: const Text('恢复默认匹配'),
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('候选预读'),
              subtitle: const Text('在推荐或详情停留时，通过本机中继预读一条普通线路的片头或清单。会消耗流量，每 30 秒至多一次，不连接 BT。'),
              value: quality.warmup,
              onChanged: saving ? null : (value) => _save(() => quality.setWarmup(value)),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('直接播放已核验版本'),
              subtitle: const Text('仅在主动点播且版本匹配时跳过 BT 确认，有效期 30 天。节点可见你的 IP，可能上传分片并消耗流量。'),
              value: profile.directVerifiedBt,
              onChanged: saving ? null : (value) => _save(() => quality.setDirect(value)),
            ),
            if (failed) const Text('保存失败，请重试。'),
            ActionRow(
              '核验 BT 片源',
              detail: '查看待核验版本，手动开始静音试播',
              icon: Icons.fact_check_outlined,
              onTap: saving ? null : () => showMobileVerification(context, quality.library),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> showMobileVerification(BuildContext context, MobileLibrary library) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      backgroundColor: context.panel,
      builder: (_) => _VerificationSheet(mobileQuality(library)),
    );

Future<List<BtTarget>> _plan(BtVerifiedIndex index, List<(Film, int)> grades) =>
    Isolate.run(() => index.plan(grades: grades));

class _VerificationSheet extends StatefulWidget {
  const _VerificationSheet(this.quality);
  final MobileQuality quality;
  @override
  State<_VerificationSheet> createState() => _VerificationSheetState();
}

class _VerificationSheetState extends State<_VerificationSheet> with WidgetsBindingObserver {
  MobileQuality get quality => widget.quality;
  List<BtTarget> queue = [];
  MobileBtBatch? batch;
  String status = '整理本机目录…';
  bool failed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  Future<void> _load() async {
    try {
      final library = quality.library;
      await quality.load();
      if (!mounted) return;
      final enabled = library.enabled;
      final grades = [
        for (final film in library.catalog.publicFilms(enabled))
          for (final tier in library.catalog.grades(film, enabled: enabled)) (film, tier),
      ];
      final targets = await _plan(quality.checked!, grades);
      if (!mounted) return;
      setState(() {
        queue = targets;
        status = '';
      });
    } catch (_) {
      if (mounted)
        setState(() {
          failed = true;
          status = 'BT 目录加载失败。';
        });
    }
  }

  Future<void> _run(int count) async {
    if (batch != null || queue.isEmpty || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed)
      return;
    final library = quality.library;
    final active = MobileBtBatch(
      catalog: quality.catalog!,
      profile: quality.profile,
      folder: library.btCache,
      createTransfer: library.createBtTransfer,
      onProgress: (text) {
        if (mounted) setState(() => status = text);
      },
    );
    setState(() => batch = active);
    try {
      await active.run(queue.take(count));
      queue.removeWhere((row) => active.done.contains(row.key));
    } finally {
      quality.refresh();
      if (mounted) setState(() => batch = null);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) batch?.cancel();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    batch?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    onPopInvokedWithResult: (popped, _) {
      if (popped) batch?.cancel();
    },
    child: SafeArea(
      top: false,
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * .8,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                children: [
                  Text('核验 BT 片源', style: headline(23)),
                  const SizedBox(height: 10),
                  const Text('点下方按钮才会联网。静音试播会向节点公开 IP，向 Tracker 发送种子标识，并可能上传分片。只核验有权分享的内容。'),
                  const SizedBox(height: 8),
                  const Text('单项接收限额 64 MiB，另有网络开销。连续 6 项未通过会暂停。关闭面板或退到后台即可停止。'),
                  const SizedBox(height: 14),
                  Text(
                    '待核验 ${queue.length} 项 · 已核验 ${quality.checked?.records.length ?? 0} 个版本',
                    style: TextStyle(color: context.muted),
                  ),
                  if (failed)
                    TextButton(
                      onPressed: () {
                        setState(() {
                          failed = false;
                          status = '整理本机目录…';
                        });
                        _load();
                      },
                      child: const Text('重试'),
                    ),
                  const SizedBox(height: 12),
                  for (final row in queue.take(32))
                    ActionRow(
                      row.title.title,
                      detail:
                          '${row.title.year} · 标称 ${qualityName(row.tier)}${row.upgrade ? ' · 原片升级' : ''}',
                    ),
                ],
              ),
            ),
            if (batch case final active?)
              LinearProgressIndicator(value: active.total == 0 ? null : active.done.length / active.total),
            if (status.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                child: Text(status, maxLines: 3, overflow: TextOverflow.ellipsis),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
              child: batch != null
                  ? FilledButton(onPressed: batch!.cancel, child: const Text('停止核验'))
                  : Wrap(
                      alignment: WrapAlignment.spaceEvenly,
                      spacing: 4,
                      children: [
                        for (final count in [1, 8, 32])
                          if (count == 1 || queue.length >= count)
                            FilledButton(
                              onPressed: queue.isEmpty ? null : () => _run(count),
                              child: Text('联网核验 $count 项'),
                            ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    ),
  );
}
