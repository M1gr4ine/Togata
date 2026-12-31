import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../catalog/catalog.dart';
import '../desk.dart';
import '../desktop.dart';
import '../player/bt_stats.dart';
import '../player/captions.dart';
import '../player/engine.dart' show Engine, PlaybackSnapshot;
import '../player/playback_diagnostics.dart';
import '../player/screening.dart';
import '../player/ticket.dart';
import '../player/translation.dart';
import '../sync/settings.dart' show syncPlayback;
import '../worker.dart';
import 'api.dart';
import 'buffering_label.dart';
import 'cut_change_notice.dart';
import 'download.dart';
import 'playback_info.dart';
import 'subtitle_controls.dart';
import 'theme.dart';
import 'versions.dart';

part 'player_panels.dart';

class PlayerView extends StatefulWidget {
  const PlayerView({
    required this.desk,
    required this.desktop,
    required this.ticket,
    this.networkRevision,
    required this.leave,
    required this.exit,
    required this.open,
    required this.changeMovie,
    required this.download,
    this.createEngine,
    super.key,
  });

  final FilmDesk desk;
  final Desktop desktop;
  final Ticket ticket;
  final int? networkRevision;
  final Future<void> Function() leave, exit, open;
  final Future<void> Function(Ticket) changeMovie;
  final Future<String> Function(Ticket) download;
  final Future<Engine> Function()? createEngine;
  @override
  State<PlayerView> createState() => PlayerViewState();
}

class PlayerViewState extends State<PlayerView> {
  late final Screening session;
  Desktop get window => widget.desktop;
  FilmDesk get desk => widget.desk;
  bool controls = true, panel = false, remaining = false, exiting = false;
  Timer? _fade, _toast;
  String note = '';
  double? dragging;
  final _chrome = GlobalKey();
  final _backButton = GlobalKey();
  final _infoButton = GlobalKey(), _audioButton = GlobalKey(), _subtitleButton = GlobalKey();
  final _speedButton = GlobalKey(), _qualityButton = GlobalKey();

  @override
  void initState() {
    super.initState();
    session = Screening(
      desk,
      window,
      widget.ticket,
      notify,
      createEngine: widget.createEngine,
      onPlaybackSaved: syncPlayback,
    );
    session.addListener(_update);
    unawaited(session.start(networkRevision: widget.networkRevision));
  }

  void _update() {
    if (!mounted || exiting) return;
    if (!session.playing || session.state.buffering || session.seeking) {
      _fade?.cancel();
      _fade = null;
      controls = true;
    } else if (controls && _fade == null) {
      _scheduleFade();
    }
    if (controls || panel) setState(() {});
  }

  void notify(String text) {
    if (!mounted || exiting) return;
    _toast?.cancel();
    setState(() {
      note = text;
      controls = true;
    });
    _toast = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => note = '');
    });
    _scheduleFade();
  }

  void _scheduleFade() {
    _fade?.cancel();
    _fade = Timer(const Duration(milliseconds: 3100), () {
      _fade = null;
      if (!mounted ||
          exiting ||
          panel ||
          dragging != null ||
          !session.playing ||
          session.seeking ||
          session.state.buffering)
        return;
      setState(() => controls = false);
    });
  }

  void _reveal() {
    if (!controls) setState(() => controls = true);
    _scheduleFade();
  }

  void windowChanged() {
    if (mounted) setState(() {});
  }

  Future<void> replace(Ticket ticket, [int? networkRevision]) =>
      session.play(ticket, networkRevision: networkRevision);

  Future<void> importMovie() => _overlay(widget.open);
  Future<void> addSubtitle(String path) async {
    if (!session.ready) throw StateError('请等待影片打开后添加字幕。');
    await session.captions!.add(path);
    notify('已载入字幕');
  }

  Future<void> finish() async {
    exiting = true;
    _fade?.cancel();
    _toast?.cancel();
    session.removeListener(_update);
    try {
      await session.finish();
    } catch (e) {
      exiting = false;
      if (mounted)
        setState(() {
          session.ready = false;
          session.error = '放映已停止，关闭时出错：${errorText(e)}';
        });
      rethrow;
    }
  }

  @override
  void dispose() {
    _fade?.cancel();
    _toast?.cancel();
    session.removeListener(_update);
    session.dispose();
    super.dispose();
  }

  Future<void> _overlay(Future<void> Function() display) async {
    if (panel || exiting) return;
    setState(() {
      controls = true;
      panel = true;
      session.choosing = true;
    });
    try {
      await display();
    } finally {
      if (mounted && !exiting) {
        setState(() {
          panel = false;
          session.choosing = dragging != null;
        });
        _scheduleFade();
      }
    }
  }

  Future<void> _menu(GlobalKey button, WidgetBuilder builder, {double width = 430}) => _overlay(
    () => anchoredPanel<void>(
      context,
      builder,
      anchor: button,
      width: width,
      controlBar: button != _infoButton,
    ),
  );

  Future<void> _downloadCurrent() async {
    if (desk.downloads.active) {
      await _overlay(() => showDownloads(context, desk, window));
      return;
    }
    final source = session.source;
    if (session.bt && session.film.isEpisode) return;
    final route = source != null && source.hls && session.tier > 0
        ? source.copyWith(targetHeight: session.tier)
        : source;
    final ticket = Ticket(session.film, route: route, bt: session.torrent);
    if (ticket.torrent) {
      var agreed = false;
      await _overlay(() async {
        agreed = await confirm(context, '下载 BT 版本', btDownloadNotice, '开始下载');
      });
      if (!mounted || exiting || !agreed) return;
    }
    await widget.download(ticket);
  }

  bool keyboard(KeyEvent event) {
    if (exiting || panel) return false;
    final key = event.logicalKey;
    if (event is KeyRepeatEvent &&
        !{
          LogicalKeyboardKey.arrowLeft,
          LogicalKeyboardKey.arrowRight,
          LogicalKeyboardKey.arrowUp,
          LogicalKeyboardKey.arrowDown,
          LogicalKeyboardKey.comma,
          LogicalKeyboardKey.period,
        }.contains(key))
      return true;
    if (key == LogicalKeyboardKey.escape) {
      if (window.mini) {
        window.miniPlayer(false);
      } else if (window.full) {
        window.fullscreen();
      } else {
        widget.leave();
      }
      return true;
    }
    _reveal();
    final s = session.state;
    if (window.mini &&
        (key == LogicalKeyboardKey.keyF ||
            key == LogicalKeyboardKey.f11 ||
            key == LogicalKeyboardKey.keyI ||
            key == LogicalKeyboardKey.keyC)) {
      window.miniPlayer(false);
    } else if (key == LogicalKeyboardKey.keyF || key == LogicalKeyboardKey.f11) {
      window.fullscreen();
    } else if (key == LogicalKeyboardKey.keyI) {
      _info();
    } else if (!session.ready)
      return false;
    else if (key == LogicalKeyboardKey.space || key == LogicalKeyboardKey.keyK) {
      session.toggle();
    } else if (key == LogicalKeyboardKey.keyJ || key == LogicalKeyboardKey.arrowLeft) {
      session.seekBy(-10);
    } else if (key == LogicalKeyboardKey.keyL || key == LogicalKeyboardKey.arrowRight) {
      session.seekBy(10);
    } else if (key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.arrowDown) {
      session.volume(s.volume + (key == LogicalKeyboardKey.arrowUp ? 5 : -5));
    } else if (key == LogicalKeyboardKey.keyM) {
      session.mute();
    } else if (key == LogicalKeyboardKey.keyC) {
      _captionMenu();
    } else if (key == LogicalKeyboardKey.keyS) {
      session.screenshot();
    } else if (key == LogicalKeyboardKey.comma || key == LogicalKeyboardKey.period) {
      session.rate(session.speed + (key == LogicalKeyboardKey.period ? .25 : -.25));
    } else {
      return false;
    }
    return true;
  }

  Widget _header(bool narrow) {
    final film = session.film;
    final s = session.state;
    final saved = desk.profile.saved(film);
    final status = sentence([
      if (session.bt) 'BT',
      if (session.tier > 0) qualityName(session.tier),
      if (session.ready && s.decoder.isNotEmpty) s.decoder == 'no' ? '软解' : '硬解',
    ]);
    return ColoredBox(
      color: context.ground,
      child: Row(
        children: [
          const SizedBox(width: 12),
          IconButton(
            key: _backButton,
            onPressed: widget.leave,
            tooltip: '返回片库',
            icon: const Icon(Icons.arrow_back_rounded, size: 27),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart: (_) => window.drag(),
              onDoubleTap: window.maximize,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        note.isEmpty ? film.title : note,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: note.isEmpty ? headline(25) : TextStyle(color: context.accent, fontSize: 14),
                      ),
                    ),
                    if (note.isEmpty && !narrow && film.year > 0)
                      Padding(
                        padding: const EdgeInsets.only(left: 15),
                        child: Text(
                          sentence(['${film.year}', film.region]),
                          style: TextStyle(color: context.muted),
                        ),
                      ),
                    if (session.seeking || session.state.buffering)
                      Flexible(
                        child: Padding(
                          padding: const EdgeInsets.only(left: 16),
                          child: !session.seeking && session.source!.hls && !session.source!.local
                              ? BufferingLabel(
                                  seconds: s.buffer / s.speed,
                                  style: TextStyle(color: context.accent),
                                )
                              : Text(
                                  session.rates != null && session.stats.isNotEmpty
                                      ? session.rates!.reason(s, session.stats, positioning: session.seeking)
                                      : session.seeking
                                      ? '正在定位…'
                                      : '正在缓冲…',
                                  style: TextStyle(color: context.accent),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (!window.full)
            IconButton(
              onPressed: session.ready && !session.finished ? () => window.miniPlayer(true) : null,
              tooltip: '小窗播放',
              icon: const Icon(Icons.picture_in_picture_alt_rounded),
            ),
          TextButton.icon(
            key: _infoButton,
            onPressed: _info,
            icon: const Icon(Icons.center_focus_weak_rounded, size: 21),
            label: Text(status.isEmpty ? '播放信息' : status),
          ),
          AnimatedBuilder(
            animation: desk.downloads,
            builder: (context, child) {
              final active = desk.downloads.active;
              final source = session.source;
              final supported = session.bt
                  ? session.torrent != null && !session.film.isEpisode
                  : source != null && canDownloadSource(source);
              final label = source?.local == true
                  ? '已在本机'
                  : source != null && !supported
                  ? '该线路不支持下载'
                  : '下载当前线路';
              return IconButton(
                onPressed: active || session.ready && supported ? _downloadCurrent : null,
                tooltip: active ? '下载进度' : label,
                icon: Icon(active ? Icons.downloading_rounded : Icons.download_outlined),
              );
            },
          ),
          const SizedBox(width: 10),
          TextButton.icon(
            onPressed: () {
              setState(() => desk.profile.toggle(film));
              unawaited(desk.profile.save());
            },
            icon: Icon(
              saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
              color: saved ? context.accent : context.ink,
            ),
            label: Text(saved ? '已收藏' : '想看'),
          ),
          if (!desk.paths.macOS) ...[
            const SizedBox(height: 19, child: VerticalDivider(width: 27)),
            WindowButtons(window, widget.exit),
          ],
          const SizedBox(width: 8),
        ],
      ),
    );
  }

  Widget _bottom(bool narrow) {
    final s = session.state;
    final enabled = session.ready;
    final playing = session.playing;
    final time = dragging ?? session.at;
    final timeWidth = s.duration >= 36000
        ? 86.0
        : s.duration >= 3600
        ? 74.0
        : 54.0;
    return ColoredBox(
      color: context.ground,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 1, 20, 8),
        child: Column(
          children: [
            Row(
              children: [
                SizedBox(
                  width: timeWidth,
                  child: Text(
                    clockText(time),
                    style: const TextStyle(fontFamily: 'Segoe UI', fontWeight: FontWeight.w600, fontSize: 15),
                  ),
                ),
                const SizedBox(width: 15),
                Expanded(
                  child: PlayerTimeline(
                    position: time,
                    duration: s.duration,
                    buffer: s.position + s.buffer,
                    enabled: session.canSeek && !session.finished,
                    change: (value) => setState(() {
                      dragging = value;
                      session.choosing = value != null || panel;
                    }),
                    jump: (value) {
                      setState(() {
                        dragging = null;
                        session.choosing = panel;
                      });
                      session.seek(value);
                    },
                  ),
                ),
                const SizedBox(width: 10),
                SizedBox(
                  width: timeWidth + 25,
                  child: TextButton(
                    onPressed: () => setState(() => remaining = !remaining),
                    child: Text(
                      remaining ? '−${clockText(math.max(0, s.duration - time))}' : clockText(s.duration),
                      style: TextStyle(color: context.muted, fontFamily: 'Segoe UI', fontSize: 15),
                    ),
                  ),
                ),
              ],
            ),
            Expanded(
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          onPressed: enabled ? session.mute : null,
                          tooltip: '静音 · M',
                          icon: Icon(
                            s.muted || s.volume == 0 ? Icons.volume_off_outlined : Icons.volume_up_outlined,
                            size: 25,
                          ),
                        ),
                        SizedBox(
                          width: narrow ? 74 : 104,
                          child: Slider(
                            value: s.volume.clamp(0, 100).toDouble(),
                            min: 0,
                            max: 100,
                            onChanged: enabled ? session.volume : null,
                            label: '${s.volume.round()}',
                          ),
                        ),
                        const SizedBox(height: 20, child: VerticalDivider(width: 22)),
                        IconButton(
                          key: _audioButton,
                          onPressed: enabled ? _audio : null,
                          tooltip: '音轨',
                          icon: const Icon(Icons.graphic_eq_rounded),
                        ),
                        IconButton(
                          key: _subtitleButton,
                          onPressed: enabled ? _captionMenu : null,
                          tooltip: '字幕与翻译 · C',
                          icon: Icon(
                            Icons.closed_caption_outlined,
                            size: 25,
                            color: enabled && session.captions?.mode != CaptionMode.original
                                ? context.accent
                                : null,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        onPressed: session.canSeek ? () => session.seekBy(-10) : null,
                        tooltip: '后退 10 秒 · J',
                        icon: const Icon(Icons.replay_10_rounded, size: 30),
                      ),
                      const SizedBox(width: 12),
                      IconButton.filled(
                        onPressed: enabled ? session.toggle : null,
                        icon: Icon(
                          session.finished
                              ? Icons.replay_rounded
                              : playing
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          size: 34,
                        ),
                        style: IconButton.styleFrom(
                          shape: const CircleBorder(),
                          backgroundColor: context.ink,
                          foregroundColor: context.ground,
                          fixedSize: const Size.square(50),
                        ),
                        tooltip: playing ? '暂停 · 空格' : '播放 · 空格',
                      ),
                      const SizedBox(width: 12),
                      IconButton(
                        onPressed: session.canSeek ? () => session.seekBy(10) : null,
                        tooltip: '前进 10 秒 · L',
                        icon: const Icon(Icons.forward_10_rounded, size: 30),
                      ),
                    ],
                  ),
                  Align(
                    alignment: Alignment.centerRight,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextButton(
                          key: _qualityButton,
                          onPressed: _quality,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text('画质'),
                              if (!narrow) const Icon(Icons.keyboard_arrow_up_rounded, size: 18),
                            ],
                          ),
                        ),
                        TextButton(
                          key: _speedButton,
                          onPressed: enabled ? _speed : null,
                          child: Text(rateText(session.speed)),
                        ),
                        const SizedBox(height: 20, child: VerticalDivider(width: 18)),
                        IconButton(
                          onPressed: enabled ? session.screenshot : null,
                          tooltip: '保存原画 · S',
                          icon: const Icon(Icons.photo_camera_outlined, size: 24),
                        ),
                        IconButton(
                          onPressed: window.fullscreen,
                          tooltip: window.full ? '退出全屏 · Esc' : '全屏 · F',
                          icon: Icon(
                            window.full ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
                            size: 28,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _miniBar() => ColoredBox(
    color: context.ground,
    child: Column(
      children: [
        LinearProgressIndicator(
          minHeight: 2,
          value: session.state.duration > 0 ? (session.at / session.state.duration).clamp(0, 1) : 0,
          color: flame,
          backgroundColor: context.line,
        ),
        Expanded(
          child: Row(
            children: [
              IconButton(
                onPressed: session.ready ? session.toggle : null,
                tooltip: session.playing ? '暂停' : '播放',
                icon: Icon(session.playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
              ),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (_) => window.drag(),
                  onDoubleTap: () => window.miniPlayer(false),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      note.isEmpty ? session.film.title : note,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
              IconButton(
                onPressed: widget.leave,
                tooltip: '返回片库',
                icon: const Icon(Icons.video_library_outlined, size: 18),
              ),
              IconButton(
                onPressed: () => window.miniPlayer(false),
                tooltip: '还原窗口',
                icon: const Icon(Icons.open_in_full_rounded, size: 18),
              ),
              IconButton(
                onPressed: widget.exit,
                tooltip: '关闭 Togata',
                style: IconButton.styleFrom(hoverColor: const Color(0xffdc4328)),
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _status() {
    final failed = session.error.isNotEmpty;
    final offerRetry = session.offerBtRetry;
    final retry = session.retryTicket;
    final resume = failed && session.hadFrame && retry.route?.hls == true && (retry.position ?? 0) > 0;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 74),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!session.finished && !failed && !offerRetry)
                  const SizedBox.square(dimension: 30, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(height: 16),
                Text(
                  failed
                      ? session.hadFrame
                            ? '播放中断'
                            : '这条线路没有打开'
                      : session.finished
                      ? '放映结束'
                      : offerRetry
                      ? '暂未找到节点'
                      : session.progress.isEmpty
                      ? '准备放映'
                      : session.progress,
                  style: headline(27, color: paper),
                  textAlign: TextAlign.center,
                ),
                if (offerRetry)
                  const Padding(
                    padding: EdgeInsets.only(top: 13),
                    child: Text('仍在查找节点，可继续等待或切换线路。', style: TextStyle(color: paper)),
                  ),
                if (failed)
                  Padding(
                    padding: const EdgeInsets.only(top: 13),
                    child: Text(
                      resume ? '${session.error} 点「重试」将从 ${clockText(retry.position!)} 继续。' : session.error,
                      style: const TextStyle(color: flame),
                      textAlign: TextAlign.center,
                    ),
                  ),
                if (session.bt && session.stats.isNotEmpty) ...[
                  BtScheduleHintLine(session.stats),
                  Padding(
                    padding: const EdgeInsets.only(top: 14),
                    child: Text(
                      BtStats.desktopSummary(session.stats, readableBytes, includePriority: false),
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: paper, height: 1.7),
                    ),
                  ),
                ],
                const SizedBox(height: 23),
                Wrap(
                  spacing: 9,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    if (failed || session.finished || offerRetry)
                      FilledButton(
                        onPressed: () => session.finished ? session.toggle() : replace(retry),
                        child: Text(session.finished ? '再看一次' : session.btNetworkChanged ? '确认网络并重连' : '重试'),
                      ),
                    if (session.original case final original?)
                      FilledButton(onPressed: () => replace(original), child: const Text('返回原直连')),
                    FilledButton(onPressed: _quality, child: const Text('切换线路')),
                    FilledButton(onPressed: widget.leave, child: const Text('返回片库')),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    key: _chrome,
    backgroundColor: Colors.black,
    body: LayoutBuilder(
      builder: (ctx, box) {
        final size = box.biggest;
        final narrow = size.width < 990;
        final scale = MediaQuery.devicePixelRatioOf(context);
        final filmVisible = session.ready && !session.finished && !exiting;
        final mini = window.mini || size.width < 700 || size.height < 400;
        final header = mini ? 0.0 : 65.0, bottom = mini ? 42.0 : playerBarHeight;
        if (filmVisible) {
          // In a maximized window only the controls fit the work area. The
          // picture stays at the same scale when entering/exiting fullscreen.
          final view = Offset.zero & (size * scale);
          final frame = window.full || mini ? view : window.monitorFrame ?? view;
          final bottomMask = (controls ? bottom * scale : 0) + frame.bottom - view.bottom;
          if (!frame.isEmpty) session.captions!.viewport(frame.width, frame.height, bottomMask, 0);
          window.showVideo(
            frame,
            top: ((controls ? header * scale : 0) - frame.top).round(),
            bottom: bottomMask.round(),
            right: (frame.right - view.right).round(),
          );
        } else {
          window.showVideo(Rect.zero);
        }
        return MouseRegion(
          cursor: controls ? SystemMouseCursors.basic : SystemMouseCursors.none,
          onHover: (_) => _reveal(),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (filmVisible && desk.paths.macOS) Texture(textureId: window.video),
              if (filmVisible)
                Listener(
                  onPointerSignal: (event) {
                    if (event is PointerScrollEvent) {
                      _reveal();
                      session.volume(session.state.volume - event.scrollDelta.dy.sign * 5);
                    }
                  },
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      _reveal();
                      session.toggle();
                    },
                    onPanStart: mini ? (_) => window.drag() : null,
                    onDoubleTap: mini ? () => window.miniPlayer(false) : window.fullscreen,
                    onSecondaryTap: mini ? null : _quickMenu,
                  ),
                ),
              if (!filmVisible && !mini) _status(),
              if (!filmVisible && mini)
                Center(
                  child: Text(
                    session.finished
                        ? '放映结束'
                        : session.error.isNotEmpty
                        ? '播放中断，请还原窗口查看'
                        : '准备放映',
                    style: const TextStyle(color: paper),
                  ),
                ),
              if (mini && controls)
                Positioned(bottom: 0, left: 0, right: 0, height: bottom, child: _miniBar()),
              if (!mini && controls) ...[
                Positioned(top: 0, left: 0, right: 0, height: header, child: _header(narrow)),
                Positioned(bottom: 0, left: 0, right: 0, height: bottom, child: _bottom(narrow)),
              ],
            ],
          ),
        );
      },
    ),
  );
}

String rateText(double rate) => '${rate.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '')}×';

class PlayerTimeline extends StatefulWidget {
  const PlayerTimeline({
    super.key,
    required this.enabled,
    required this.position,
    required this.buffer,
    required this.duration,
    required this.change,
    required this.jump,
  });
  final double position, buffer, duration;
  final bool enabled;
  final void Function(double?) change;
  final ValueChanged<double> jump;
  @override
  State<PlayerTimeline> createState() => _TimelineState();
}

class _TimelineState extends State<PlayerTimeline> {
  double? hover;
  int? pointer;
  @override
  Widget build(BuildContext context) => SizedBox(
    height: 38,
    child: LayoutBuilder(
      builder: (context, box) {
        final width = math.max(0.0, box.maxWidth - 12);
        double at(double x) => width == 0 ? 0 : ((x - 6) / width).clamp(0, 1) * widget.duration;
        double fraction(double v) => widget.duration <= 0 ? 0 : (v / widget.duration).clamp(0, 1).toDouble();
        final ratio = fraction(widget.position);
        final x = width * ratio;
        const y = 16.5;
        return MouseRegion(
          cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onHover: (event) {
            if (widget.enabled) setState(() => hover = event.localPosition.dx);
          },
          onExit: (_) => setState(() => hover = null),
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (event) {
              if (!widget.enabled || pointer != null || event.buttons != kPrimaryButton) return;
              pointer = event.pointer;
              widget.change(at(event.localPosition.dx));
            },
            onPointerMove: (event) {
              if (widget.enabled && pointer == event.pointer) {
                setState(() => hover = event.localPosition.dx);
                widget.change(at(event.localPosition.dx));
              }
            },
            onPointerCancel: (event) {
              if (pointer == event.pointer) {
                pointer = null;
                widget.change(null);
              }
            },
            onPointerUp: (event) {
              if (pointer == event.pointer) {
                pointer = null;
                if (widget.enabled) {
                  widget.jump(at(event.localPosition.dx));
                } else {
                  widget.change(null);
                }
              }
            },
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  key: const ValueKey('player-timeline-track'),
                  left: 6,
                  top: y,
                  width: width,
                  height: 4,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: ColoredBox(
                      color: context.ink.withValues(alpha: .15),
                      child: Stack(
                        children: [
                          FractionallySizedBox(
                            widthFactor: fraction(widget.buffer),
                            heightFactor: 1,
                            child: ColoredBox(color: context.muted.withValues(alpha: .45)),
                          ),
                          FractionallySizedBox(
                            widthFactor: ratio,
                            heightFactor: 1,
                            child: ColoredBox(color: context.accent),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Positioned(
                  key: const ValueKey('player-timeline-thumb'),
                  left: x + 4,
                  top: y - 6,
                  child: Container(
                    width: 4,
                    height: 16,
                    decoration: BoxDecoration(color: context.accent, borderRadius: BorderRadius.circular(2)),
                  ),
                ),
                if (hover != null)
                  Positioned(
                    key: const ValueKey('player-timeline-preview'),
                    left: (hover! - 34).clamp(0, math.max(0, box.maxWidth - 68)).toDouble(),
                    top: 0,
                    width: 68,
                    child: Text(
                      clockText(at(hover!)),
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontFamily: 'Segoe UI', fontSize: 12, height: 1),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    ),
  );
}
