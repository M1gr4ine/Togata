import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../ui/theme.dart';
import 'library.dart';
import 'media.dart';
import 'translation.dart';

Future<void> playMobile(
  BuildContext context,
  MobileLibrary library,
  Film film,
  List<MovieSource> routes, {
  int index = 0,
}) async {
  if (index < 0 || index >= routes.length || library.internalUrl(film, routes[index]) == null) {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('该线路不适合在本机播放。')));
    return;
  }
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => MobilePlayerPage(library: library, film: film, routes: routes, index: index),
    ),
  );
}

String mobileTime(int millis) {
  final t = Duration(milliseconds: millis);
  String two(int n) => n.toString().padLeft(2, '0');
  return [if (t.inHours > 0) '${t.inHours}', two(t.inMinutes % 60), two(t.inSeconds % 60)].join(':');
}

class MobilePlayerPage extends StatefulWidget {
  const MobilePlayerPage({
    required this.library,
    required this.film,
    required this.routes,
    this.index = 0,
    super.key,
  });
  final MobileLibrary library;
  final Film film;
  final List<MovieSource> routes;
  final int index;
  @override
  State<MobilePlayerPage> createState() => _MobilePlayerPageState();
}

class _MobilePlayerPageState extends State<MobilePlayerPage> with WidgetsBindingObserver {
  static const bridge = MethodChannel('app.togata/player');
  late final captions = MobileCaptions(widget.library, widget.film);
  late int index = widget.index;
  MovieSource get route => widget.routes[index];
  int? texture;
  Timer? ticker, hide;
  int epoch = 0, position = 0, duration = 0, buffered = 0, savedAt = 0;
  bool controls = true, playing = false, buffering = true, ended = false, started = false;
  bool embedded = false, busy = false, landscape = false, menu = false;
  int? preview;
  double drag = 0, speed = 1, aspect = 16 / 9;
  String error = '', stats = '', embeddedText = '';
  List<Map> audioTracks = const [], textTracks = const [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    position = ((widget.library.profile.last(widget.film)?.resume ?? 0) * 1000).round();
    captions.update(position);
    unawaited(captions.initialize());
    unawaited(_open(index));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      if (texture != null) unawaited(_call('pause'));
      _save();
    }
    if (state == AppLifecycleState.resumed) unawaited(_poll());
  }

  void _save() {
    if (!started || position < 1000 && !ended) return;
    savedAt = position;
    unawaited(
      widget.library.remember(widget.film, position, duration, finished: ended).catchError((Object _) {
        if (mounted) _message('无法保存观看进度。');
      }),
    );
  }

  Future<void> _close(int id) async {
    try {
      await bridge.invokeMethod<void>('close', {'textureId': id});
    } on PlatformException {
      // A newer session may already own the renderer.
    }
  }

  @override
  void dispose() {
    ++epoch;
    ticker?.cancel();
    hide?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _save();
    captions.dispose();
    final id = texture;
    if (id != null) unawaited(_close(id));
    unawaited(SystemChrome.setPreferredOrientations([]));
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    super.dispose();
  }

  void _message(String text) {
    if (mounted)
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _open(int next) async {
    final revision = ++epoch;
    final url = widget.library.internalUrl(widget.film, widget.routes[next]);
    if (url == null) {
      setState(() => error = '请重新选择可用的播放线路。');
      return;
    }
    ticker?.cancel();
    hide?.cancel();
    final old = texture;
    if (old != null) {
      _save();
      unawaited(_close(old));
    }
    setState(() {
      if (ended) position = 0;
      index = next;
      texture = null;
      busy = false;
      error = stats = embeddedText = '';
      playing = ended = started = embedded = false;
      audioTracks = textTracks = const [];
      buffering = controls = true;
      buffered = 0;
      preview = null;
    });
    try {
      final id = await bridge.invokeMethod<int>('open', {
        'url': url,
        'positionMs': position,
        'speed': speed,
        'hls': route.hls,
      });
      if (id == null) throw const FormatException();
      if (!mounted || epoch != revision) {
        await _close(id);
        return;
      }
      setState(() => texture = id);
      ticker = Timer.periodic(const Duration(milliseconds: 240), (_) => _poll());
      await _poll();
    } catch (e) {
      if (!mounted || revision != epoch) return;
      setState(() => error = e is PlatformException ? e.message ?? '播放失败' : '无法启动内置播放器。');
    }
  }

  Future<void> _poll() async {
    final id = texture;
    if (busy || id == null || !mounted) return;
    busy = true;
    final revision = epoch;
    try {
      final state = await bridge.invokeMapMethod<String, dynamic>('state', {'textureId': id});
      if (!mounted || revision != epoch || state == null) return;
      final wasPlaying = playing, wasEnded = ended;
      setState(() {
        error = state['error'] ?? '';
        stats = state['btStats'] ?? '';
        embeddedText = state['subtitle'] ?? '';
        audioTracks = (state['audioTracks'] as List? ?? []).cast<Map>();
        textTracks = (state['textTracks'] as List? ?? []).cast<Map>();
        aspect = (state['aspect'] as num? ?? 16 / 9).toDouble().clamp(.1, 10.0);
        playing = state['playing'] == true;
        ended = state['ended'] == true;
        buffering = state['buffering'] == true;
        duration = state['durationMs'] ?? 0;
        buffered = state['bufferedMs'] ?? 0;
        if (playing || ended) started = true;
        if (error.isEmpty && (started || duration > 0 && !buffering))
          position = state['positionMs'] ?? position;
        if (error.isNotEmpty || ended || !playing && !buffering) controls = true;
      });
      captions.update(position);
      if (error.isNotEmpty) ticker?.cancel();
      if (playing && !wasPlaying) _show();
      if (ended && !wasEnded || !playing && wasPlaying || (position - savedAt).abs() > 10000) _save();
    } on PlatformException catch (e) {
      if (mounted && epoch == revision) {
        ticker?.cancel();
        setState(() {
          error = e.message ?? '播放中断，请重试。';
          controls = true;
        });
      }
    } finally {
      if (epoch == revision) busy = false;
    }
  }

  Future<void> _call(String name, [Map<String, Object> args = const {}]) async {
    final id = texture;
    if (id == null) return;
    try {
      await bridge.invokeMethod<void>(name, {'textureId': id, ...args});
      if (mounted && id == texture) await _poll();
    } on PlatformException catch (e) {
      if (mounted && id == texture) _message(e.message ?? '播放器操作失败。');
    }
  }

  void _show() {
    if (!mounted) return;
    if (!controls) setState(() => controls = true);
    hide?.cancel();
    hide = Timer(const Duration(seconds: 3), () {
      if (mounted && !menu && playing && preview == null && error.isEmpty) setState(() => controls = false);
    });
  }

  void _seek(int value) {
    if (duration < 1) return;
    setState(() {
      position = value.clamp(0, duration);
      preview = null;
    });
    captions.update(position);
    _show();
    unawaited(_call('seek', {'positionMs': position}));
  }

  void _toggle() {
    _show();
    unawaited(_call(playing ? 'pause' : 'play'));
  }

  Future<T?> _sheet<T>(String title, List<Widget> children) async {
    menu = true;
    hide?.cancel();
    final value = await showModalBottomSheet<T>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: context.panel,
      builder: (context) => SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .68),
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 18),
            children: [
              Text(title, style: headline(22)),
              const SizedBox(height: 16),
              ...children,
            ],
          ),
        ),
      ),
    );
    menu = false;
    _show();
    return value;
  }

  Future<void> _rate() async {
    menu = true;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) {
          void change(double delta) {
            setState(() => speed = (speed + delta).clamp(.5, 3));
            update(() {});
            unawaited(_call('speed', {'speed': speed}));
          }

          return Dialog(
            backgroundColor: context.panel,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 12, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(child: Text('播放速度', style: headline(20))),
                      IconButton(
                        tooltip: '关闭',
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      IconButton(
                        tooltip: '减速',
                        onPressed: speed > .5 ? () => change(-.25) : null,
                        icon: const Icon(Icons.remove),
                      ),
                      Flexible(child: Text(speedText, style: headline(21))),
                      IconButton(
                        tooltip: '加速',
                        onPressed: speed < 3 ? () => change(.25) : null,
                        icon: const Icon(Icons.add),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    menu = false;
    _show();
  }

  String get speedText => '${speed == speed.truncateToDouble() ? speed.toInt() : speed}×';

  Future<void> _routes() async {
    final next = await _sheet<int>('画质与线路', [
      for (final (i, source) in widget.routes.indexed)
        ActionRow(
          source.label.isEmpty ? '线路 ${i + 1}' : source.label,
          detail: [
            source.provider,
            if (source.hls) 'HLS',
            source.quality,
          ].where((v) => v.isNotEmpty).join(' · '),
          chosen: i == index,
          onTap: () => Navigator.pop(context, i),
        ),
    ]);
    if (mounted && next != null && next != index) await _open(next);
  }

  Future<void> _audio() async {
    final id = await _sheet<String>('音轨', [
      for (final track in audioTracks)
        ActionRow(
          track['label'],
          chosen: track['selected'] == true,
          onTap: () => Navigator.pop(context, track['id']),
        ),
    ]);
    if (mounted && id != null) await _call('audio', {'id': id});
  }

  Future<void> _subtitles() async {
    final choice = await _sheet<String>('字幕', [
      ActionRow(
        '关闭字幕',
        chosen: !embedded && captions.selectedTrack == null,
        onTap: () => Navigator.pop(context, 'off'),
      ),
      for (final (i, track) in captions.tracks.indexed)
        ActionRow(
          track.label.isNotEmpty ? track.label : '字幕 ${i + 1}',
          detail: track.language,
          chosen: track == captions.selectedTrack && !captions.translating,
          onTap: () => Navigator.pop(context, 'file:$i'),
        ),
      for (final track in textTracks)
        ActionRow(
          track['label'],
          detail: '内封字幕',
          chosen: embedded && track['selected'] == true,
          onTap: () => Navigator.pop(context, 'native:${track['id']}'),
        ),
      ActionRow(
        '打开外挂字幕',
        detail: 'SRT / WebVTT · UTF-8',
        icon: Icons.folder_open,
        onTap: () => Navigator.pop(context, 'pick'),
      ),
      ActionRow(
        '提前预译',
        detail: captions.status.isEmpty ? '需在「我的」启用翻译 API，支持随附及外挂文本字幕' : captions.status,
        chosen: captions.translating,
        onTap: () => Navigator.pop(context, 'translate'),
      ),
    ]);
    if (!mounted || choice == null) return;
    if (choice == 'translate') {
      await captions.prepare();
      if (mounted && captions.status.isNotEmpty) _message(captions.status);
      return;
    }
    if (choice.startsWith('native:')) {
      await captions.select(null);
      if (!mounted) return;
      setState(() {
        embedded = true;
        embeddedText = '';
      });
      await _call('subtitle', {'id': choice.substring(7)});
      return;
    }
    try {
      if (choice == 'pick') {
        final file = await mobileMedia.invokeMapMethod<String, dynamic>('subtitleFile');
        if (!mounted || file == null) return;
        final text = utf8.decode(file['data'] as Uint8List);
        await captions.addExternal(file['name'] as String, text);
      } else {
        await captions.select(choice == 'off' ? null : captions.tracks[int.parse(choice.substring(5))]);
      }
      if (!mounted) return;
      setState(() => embedded = false);
      await _call('subtitle', {'id': ''});
    } catch (_) {
      _message('读取字幕失败，请选择 UTF-8 编码的 SRT 或 VTT。');
    }
  }

  Widget _button(String label, IconData icon, VoidCallback? tap) => IconButton(
    tooltip: label,
    onPressed: tap,
    icon: Icon(icon, size: 23),
    style: IconButton.styleFrom(
      foregroundColor: Colors.white,
      disabledForegroundColor: Colors.white38,
      minimumSize: const Size.square(45),
      padding: const EdgeInsets.all(6),
    ),
  );

  void _rotate() {
    final wide = MediaQuery.orientationOf(context) == Orientation.landscape;
    landscape = !wide;
    unawaited(
      SystemChrome.setPreferredOrientations(
        landscape
            ? [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
            : [DeviceOrientation.portraitUp],
      ),
    );
    unawaited(
      SystemChrome.setEnabledSystemUIMode(landscape ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge),
    );
    _show();
  }

  Widget _bar() {
    final value = (preview ?? position).clamp(0, duration);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              Text(mobileTime(value), style: const TextStyle(color: Colors.white, fontSize: 12)),
              Expanded(
                child: Slider(
                  value: value.toDouble(),
                  max: duration > 0 ? duration.toDouble() : 1,
                  activeColor: flame,
                  inactiveColor: Colors.white24,
                  secondaryTrackValue: buffered.clamp(0, duration).toDouble(),
                  secondaryActiveColor: Colors.white54,
                  onChanged: duration <= 0 ? null : (v) => setState(() => preview = v.round()),
                  onChangeEnd: (v) => _seek(v.round()),
                ),
              ),
              Text(mobileTime(duration), style: const TextStyle(color: Colors.white70, fontSize: 12)),
            ],
          ),
        ),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: [
            _button('音轨', Icons.graphic_eq, audioTracks.isEmpty ? null : _audio),
            _button(
              '字幕',
              captions.selectedTrack == null && !embedded
                  ? Icons.closed_caption_outlined
                  : Icons.closed_caption,
              _subtitles,
            ),
            _button('画质与线路', Icons.tune_rounded, _routes),
            TextButton(
              onPressed: _rate,
              style: TextButton.styleFrom(
                foregroundColor: Colors.white,
                minimumSize: const Size(52, 46),
                padding: const EdgeInsets.all(6),
              ),
              child: Text(speedText, style: const TextStyle(fontSize: 15)),
            ),
            _button(
              '切换横竖屏',
              MediaQuery.orientationOf(context) == Orientation.portrait
                  ? Icons.fullscreen
                  : Icons.fullscreen_exit,
              _rotate,
            ),
          ],
        ),
      ],
    );
  }

  Widget _center() {
    if (error.isNotEmpty)
      return SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                error,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 10,
                children: [
                  TextButton(onPressed: () => _open(index), child: const Text('重试')),
                  if (widget.routes.length > 1) TextButton(onPressed: _routes, child: const Text('切换线路')),
                ],
              ),
            ],
          ),
        ),
      );
    if (buffering)
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox.square(
            dimension: 28,
            child: CircularProgressIndicator(color: flame, strokeWidth: 2),
          ),
          const SizedBox(height: 12),
          Flexible(
            child: Text(
              stats.isEmpty ? '正在缓冲' : stats,
              style: const TextStyle(color: Colors.white, fontSize: 12),
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      );
    if (preview != null) return Text(mobileTime(preview!), style: headline(30, color: Colors.white));
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _button('后退 10 秒', Icons.replay_10, () => _seek(position - 10000)),
        const SizedBox(width: 20),
        IconButton(
          tooltip: ended
              ? '重新播放'
              : playing
              ? '暂停'
              : '播放',
          style: IconButton.styleFrom(
            backgroundColor: paper,
            foregroundColor: background,
            minimumSize: const Size.square(56),
            shape: const CircleBorder(),
          ),
          onPressed: _toggle,
          icon: Icon(
            ended
                ? Icons.replay
                : playing
                ? Icons.pause_rounded
                : Icons.play_arrow_rounded,
            size: 33,
          ),
        ),
        const SizedBox(width: 20),
        _button('前进 10 秒', Icons.forward_10, () => _seek(position + 10000)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final show = controls || !playing || buffering || error.isNotEmpty;
    final width = MediaQuery.sizeOf(context).width;
    return Scaffold(
      backgroundColor: Colors.black,
      body: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (texture != null)
              Center(
                child: AspectRatio(
                  aspectRatio: aspect,
                  child: RepaintBoundary(child: Texture(textureId: texture!)),
                ),
              ),
            GestureDetector(
              key: const ValueKey('player-surface'),
              behavior: HitTestBehavior.opaque,
              onTap: () {
                if (controls && playing) {
                  setState(() => controls = false);
                } else {
                  _show();
                }
              },
              onDoubleTapDown: (d) => drag = d.localPosition.dx,
              onDoubleTap: () {
                if (drag < width / 3) {
                  _seek(position - 10000);
                } else if (drag > width * 2 / 3) {
                  _seek(position + 10000);
                } else {
                  _toggle();
                }
              },
              onHorizontalDragStart: duration <= 0
                  ? null
                  : (_) {
                      _show();
                      drag = position.toDouble();
                    },
              onHorizontalDragUpdate: duration <= 0
                  ? null
                  : (d) {
                      drag += d.delta.dx / width * duration.clamp(1, 120000);
                      setState(() => preview = drag.round().clamp(0, duration));
                    },
              onHorizontalDragEnd: (_) {
                if (preview != null) _seek(preview!);
              },
              onHorizontalDragCancel: () => setState(() => preview = null),
            ),
            IgnorePointer(
              ignoring: !show,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 180),
                opacity: show ? 1 : 0,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    IgnorePointer(
                      child: DecoratedBox(
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Colors.black87, Colors.transparent, Colors.transparent, Colors.black87],
                            stops: [0, .25, .64, 1],
                          ),
                        ),
                      ),
                    ),
                    SafeArea(
                      child: Column(
                        children: [
                          Row(
                            children: [
                              _button('返回', Icons.arrow_back_rounded, () => Navigator.maybePop(context)),
                              Expanded(
                                child: Text(
                                  widget.film.title,
                                  style: headline(21, color: Colors.white),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              Flexible(
                                child: Text(
                                  [
                                    route.provider,
                                    route.quality,
                                    if (route.hls) 'HLS',
                                  ].where((e) => e.isNotEmpty).join(' · '),
                                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const SizedBox(width: 14),
                            ],
                          ),
                          Expanded(child: Center(child: _center())),
                          _bar(),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            IgnorePointer(
              child: SafeArea(
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(20, 0, 20, show ? 102 : 24),
                    child: ListenableBuilder(
                      listenable: captions,
                      builder: (context, _) {
                        final line = embedded ? embeddedText : captions.text;
                        if (line.isEmpty || error.isNotEmpty || preview != null)
                          return const SizedBox.shrink();
                        return Text(
                          line,
                          textAlign: TextAlign.center,
                          maxLines: 4,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: width > 600 ? 22 : 17,
                            height: 1.36,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                            shadows: const [
                              Shadow(color: Colors.black, blurRadius: 5),
                              Shadow(color: Colors.black, blurRadius: 3),
                            ],
                            backgroundColor: Colors.black.withValues(alpha: .38),
                          ),
                        );
                      },
                    ),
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
