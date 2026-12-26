import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../transport.dart';
import '../ui/theme.dart';
import '../worker.dart';
import 'android_mpv.dart';
import 'library.dart';
import 'media.dart';
import 'translation.dart';

Future<void> playMobile(
  BuildContext context,
  MobileLibrary library,
  Film film,
  List<MovieSource> routes, {
  int index = 0,
  List<BtOption> versions = const [],
}) async {
  if (index < 0 || index >= routes.length || library.internalUrl(film, routes[index]) == null) {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('该线路不适合在本机播放。')));
    return;
  }
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => MobilePlayerPage(
        library: library,
        film: film,
        routes: routes,
        index: index,
        versions: versions,
      ),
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
    this.versions = const [],
    super.key,
  });
  final MobileLibrary library;
  final Film film;
  final List<MovieSource> routes;
  final List<BtOption> versions;
  final int index;
  @override
  State<MobilePlayerPage> createState() => _MobilePlayerPageState();
}

class _MobilePlayerPageState extends State<MobilePlayerPage> with WidgetsBindingObserver {
  static const bridge = MethodChannel('app.togata/player');
  static final android = Platform.isAndroid ? AndroidMpv() : null;
  late final captions = MobileCaptions(widget.library, widget.film);
  late int index = widget.index;
  MovieSource get route => widget.routes[index];
  int? texture;
  RustRelay? relay;
  MediaTransport? transfer;
  String? stream;
  Timer? ticker, hide, clearHint;
  int epoch = 0, position = 0, duration = 0, buffered = 0, savedAt = 0;
  bool controls = true, playing = false, buffering = true, ended = false, started = false;
  bool embedded = false, busy = false, fill = false, menu = false;
  bool landscape = false, forcedLandscape = false, holding = false, leftSide = false;
  int? preview;
  double? brightness, volume;
  double drag = 0, speed = 1, aspect = 16 / 9;
  String error = '', stats = '', embeddedText = '', hint = '';
  List<Map> audioTracks = const [], textTracks = const [];
  bool get ready => texture != null && (started || !buffering) && error.isEmpty;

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
  void didChangeDependencies() {
    super.didChangeDependencies();
    final wide = MediaQuery.orientationOf(context) == Orientation.landscape;
    if (wide != landscape) {
      landscape = wide;
      _applyBars(landscape);
    }
  }

  void _applyBars(bool immersive) {
    if (Platform.isIOS) {
      unawaited(SystemChrome.setEnabledSystemUIMode(immersive ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge));
      return;
    }
    unawaited(widget.library.channel.invokeMethod<void>('playerFullscreen', immersive));
  }

  void _forceLandscape(bool enabled) {
    setState(() => forcedLandscape = enabled);
    unawaited(SystemChrome.setPreferredOrientations(
      enabled ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight] : const [],
    ));
    _show();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      _stopHold();
      if (texture != null) unawaited(_call('pause'));
      _save();
    }
    if (state == AppLifecycleState.paused && route.provider == 'BT') {
      ++epoch;
      ticker?.cancel();
      final id = texture;
      if (id != null) unawaited(_close(id));
      _closeSource();
      setState(() {
        texture = null;
        playing = buffering = false;
        controls = true;
        error = '退到后台已停止 BT，点重试继续播放。';
      });
    }
    if (state == AppLifecycleState.resumed) {
      if (landscape) _applyBars(true);
      unawaited(_poll());
    }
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
    if (android case final player?) return player.close(id);
    try {
      await bridge.invokeMethod<void>('close', {'textureId': id});
    } on PlatformException {
      // A newer session may already own the renderer.
    }
  }

  void _closeSource() {
    relay?.close();
    relay = null;
    unawaited(transfer?.dispose());
    transfer = null;
    stream = null;
  }

  @override
  void dispose() {
    ++epoch;
    ticker?.cancel();
    hide?.cancel();
    clearHint?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _save();
    captions.dispose();
    _closeSource();
    final id = texture;
    if (id != null) unawaited(_close(id));
    if (landscape) _applyBars(false);
    if (forcedLandscape) unawaited(SystemChrome.setPreferredOrientations(const []));
    super.dispose();
  }

  void _message(String text) {
    if (mounted)
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _open(int next, {int? seekTo}) async {
    final revision = ++epoch;
    final url = widget.library.internalUrl(widget.film, widget.routes[next]);
    if (url == null) {
      setState(() => error = '请重新选择可用的播放线路。');
      return;
    }
    ticker?.cancel();
    hide?.cancel();
    final old = texture;
    _closeSource();
    final version = widget.versions.isEmpty ? null : widget.versions[next];
    if (old != null) {
      _save();
      unawaited(_close(old));
    }
    setState(() {
      if (ended) position = seekTo ?? 0;
      if (next != index && version != null) position = duration = 0;
      index = next;
      texture = null;
      busy = false;
      error = embeddedText = '';
      stats = version?.hasManifest == true ? '正在获取 BT 清单' : '';
      playing = ended = started = embedded = false;
      holding = false;
      hint = '';
      audioTracks = textTracks = const [];
      buffering = controls = true;
      buffered = 0;
      preview = null;
    });
    try {
      Uint8List? metadata;
      if (version != null && version.hasManifest) {
        final catalog = await widget.library.torrents();
        if (!mounted || epoch != revision) return;
        try {
          metadata = await catalog.manifest(version).timeout(const Duration(seconds: 4));
        } on IOException catch (e) {
          widget.library.paths.log('bt manifest ${e.runtimeType}; using peer metadata');
        } on TimeoutException {
          widget.library.paths.log('bt manifest timeout; using peer metadata');
        }
        if (!mounted || epoch != revision) return;
      }
      var address = url;
      var torrentBytes = 0;
      if (route.provider == 'BT') {
        final bt = transfer = widget.library.createBtTransfer();
        bt.events.listen((event) {
          if (!mounted || revision != epoch) return;
          final label = switch (event) {
            {'stage': 'manifest'} => '正在核对 BT 清单',
            {'peers': 0, 'discovery': 'https'} => '正在通过 HTTPS 补充查找节点',
            {'peers': 0, 'discovery': 'unavailable'} => 'HTTPS 查找失败 · 正在等待 BT 节点',
            {'peers': 0, 'discovery': 'empty'} => '没有可用节点，可切换版本或继续等待',
            {'peers': 0, 'discovered': final int peers} when peers > 0 => '发现 $peers 个节点 · 正在连接',
            {'stage': 'metadata', 'peers': final int peers} when peers > 0 => '正在获取 BT 清单 · 已连接 $peers 个节点',
            {'stage': 'metadata'} => '正在获取 BT 清单',
            _ => '正在等待片头 · ${event['peers']} 个节点',
          };
          setState(() => stats = label);
        });
        final opened = await bt.call('btOpen', {
          'input': url,
          'folder': widget.library.btCache,
          'directory': version?.fromDirectory ?? false,
          if (metadata != null) 'metadata': base64Encode(metadata),
        });
        if (!mounted || epoch != revision) return;
        stream = opened['stream'];
        address = opened['url'];
        if (android != null) torrentBytes = opened['bytes'] as int;
      } else if ((Platform.isAndroid || Platform.isIOS) && publicWeb(url)?.scheme == 'https') {
        final nextRelay = relay = RustRelay.open(url, hls: route.hls);
        address = nextRelay.uri.toString();
      }
      final options = <String, Object>{
        'url': address,
        if (transfer != null) 'bt': true,
        'positionMs': position,
        'speed': speed,
        if (volume != null) 'volume': volume!,
        if (brightness != null) 'brightness': brightness!,
        'hls': route.hls,
      };
      final id = android == null
          ? await bridge.invokeMethod<int>('open', options)
          : await android!.open(options, transport: transfer, stream: stream, torrentBytes: torrentBytes);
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
      _closeSource();
      setState(() {
        error = switch (e) {
          WorkerProblem() => e.message,
          PlatformException() => e.message ?? '播放失败',
          FormatException() when version != null => 'BT 清单格式异常，请换个版本。',
          _ => '无法启动内置播放器。',
        };
      });
    }
  }

  Future<void> _poll() async {
    final id = texture;
    if (busy || id == null || !mounted) return;
    busy = true;
    final revision = epoch;
    try {
      final state = android == null
          ? await bridge.invokeMapMethod<String, dynamic>('state', {'textureId': id})
          : android!.state(id);
      if (!mounted || revision != epoch || state == null) return;
      if (transfer case final bt?) {
        if (state['interruptTicket'] case final int ticket) {
          await bt.call('btSeek', {'stream': stream, 'ticket': ticket});
          if (!mounted || revision != epoch) return;
        }
        final info = await bt.call('btStats', {'stream': stream});
        if (!mounted || revision != epoch) return;
        if (info['failure'] case final String message) throw PlatformException(code: 'bt', message: message);
        state['btStats'] = '${info['peers']} 个节点 · ${((info['rate'] ?? 0) / 1048576).toStringAsFixed(2)} MiB/s';
      }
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
        if (error.isNotEmpty || ended || wasPlaying && !playing && !buffering) controls = true;
      });
      captions.update(position);
      if (error.isNotEmpty) {
        _failPlayback(error);
        return;
      }
      if (ended && transfer != null) {
        ticker?.cancel();
        _closeSource();
      }
      if (playing && !wasPlaying && controls) _show();
      if (ended && !wasEnded || !playing && wasPlaying || (position - savedAt).abs() > 10000) _save();
    } on WorkerProblem catch (e) {
      if (mounted && epoch == revision) _failPlayback(e.message);
    } on PlatformException catch (e) {
      if (mounted && epoch == revision) {
        _failPlayback(e.message ?? '播放中断，请重试。');
      }
    } finally {
      if (epoch == revision) busy = false;
    }
  }

  void _failPlayback(String message) {
    ticker?.cancel();
    if (texture != null) {
      _save();
      unawaited(_close(texture!));
      texture = null;
    }
    _closeSource();
    setState(() {
      playing = buffering = false;
      error = message;
      controls = true;
    });
  }

  Future<void> _call(String name, [Map<String, Object> args = const {}]) async {
    final id = texture;
    if (id == null) return;
    try {
      if (name == 'seek' && Platform.isIOS && transfer != null) {
        final arm = await transfer!.call('btSeekArm', {'stream': stream});
        if (!mounted || id != texture) return;
        if (arm['ticket'] case final int ticket) args = {...args, 'ticket': ticket};
      }
      if (android case final player?) {
        await player.control(id, name, args);
      } else {
        await bridge.invokeMethod<void>(name, {'textureId': id, ...args});
      }
      if (mounted && id == texture) await _poll();
    } on WorkerProblem catch (e) {
      if (mounted && id == texture) _failPlayback(e.message);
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
    if (ended && route.provider == 'BT') {
      unawaited(_open(index, seekTo: value.clamp(0, duration)));
      return;
    }
    setState(() {
      position = value.clamp(0, duration);
      preview = null;
    });
    captions.update(position);
    if (controls) _show();
    unawaited(_call('seek', {'positionMs': position}));
  }

  void _toggle() {
    _show();
    if (ended && route.provider == 'BT') {
      unawaited(_open(index));
      return;
    }
    unawaited(_call(playing ? 'pause' : 'play'));
  }

  void _stopHold() {
    if (!holding) return;
    setState(() => holding = false);
    unawaited(_call('speed', {'speed': speed}));
  }

  Future<void> _adjustLevel(bool screen, double delta) async {
    final id = texture;
    if (id == null) return;
    try {
      final level = !screen && android != null
          ? await android!.adjustVolume(id, delta)
          : (await bridge.invokeMethod<double>(screen ? 'brightness' : 'volume', {
              'textureId': id,
              'delta': delta,
            }))!;
      if (!mounted || id != texture) return;
      setState(() {
        if (screen) {
          brightness = level;
        } else {
          volume = level;
        }
        hint = '${screen ? '亮度' : '音量'}  ${(level * 100).round()}%';
      });
      clearHint?.cancel();
      clearHint = Timer(const Duration(milliseconds: 650), () => setState(() => hint = ''));
    } on PlatformException catch (e) {
      if (mounted && id == texture) _message(e.message ?? '调节失败。');
    }
  }

  double _sideWidth(Size size) => (size.width * .56).clamp(230, 320);

  Future<T?> _sheet<T>(String title, List<Widget> children) async {
    _stopHold();
    hide?.cancel();
    setState(() => menu = true);
    final value = await showGeneralDialog<T>(
      context: context,
      barrierLabel: '关闭',
      barrierDismissible: true,
      barrierColor: const Color(0x44000000),
      transitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (context, animation, _) {
        final size = MediaQuery.sizeOf(context);
        final side = size.width > size.height;
        return Align(
          alignment: side ? Alignment.centerRight : Alignment.bottomCenter,
          child: SlideTransition(
            position: Tween(
              begin: side ? const Offset(.12, 0) : const Offset(0, .12),
              end: Offset.zero,
            ).animate(animation.drive(CurveTween(curve: Curves.easeOutCubic))),
            child: Theme(
              data: magazineTheme(false),
              child: Material(
                color: const Color(0xf2111110),
                child: SafeArea(
                  left: !side,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: side ? _sideWidth(size) : size.width,
                      maxHeight: side ? size.height : size.height * .68,
                    ),
                    child: Column(
                      mainAxisSize: side ? MainAxisSize.max : MainAxisSize.min,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 5, 6, 4),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  title,
                                  style: headline(19, color: paper),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              _button('关闭', Icons.close_rounded, () => Navigator.pop(context)),
                            ],
                          ),
                        ),
                        Flexible(
                          child: ListView(
                            shrinkWrap: true,
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                            children: children,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    if (!mounted) return null;
    if (landscape) _applyBars(true);
    setState(() => menu = false);
    _show();
    return value;
  }

  Future<void> _rate() async {
    await _sheet<void>('播放速度', [
      StatefulBuilder(
        builder: (context, update) {
          void change(double next) {
            setState(() => speed = next);
            update(() {});
            unawaited(_call('speed', {'speed': speed}));
          }

          return Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _button('减速', Icons.remove, speed > .5 ? () => change(speed - .25) : null),
                  Flexible(child: Text(_speedText(speed), style: headline(21, color: paper))),
                  _button('加速', Icons.add, speed < 3 ? () => change(speed + .25) : null),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                alignment: WrapAlignment.center,
                children: [
                  for (final rate in [.5, 1.0, 1.5, 2.0])
                    _label(_speedText(rate), () => change(rate), active: rate == speed),
                ],
              ),
            ],
          );
        },
      ),
    ]);
  }

  Future<void> _picture() async {
    void skip(int delta) {
      Navigator.pop(context);
      _seek(position + delta);
    }

    final selected = await _sheet<bool>('画面', [
      ActionRow('原比例', chosen: !fill, onTap: () => Navigator.pop(context, false)),
      ActionRow('铺满裁切', chosen: fill, onTap: () => Navigator.pop(context, true)),
      if (duration > 0)
        Row(
          children: [
            const SizedBox(width: 14),
            const Expanded(child: Text('快速定位', style: TextStyle(color: paper))),
            _button('后退 10 秒', Icons.replay_10_rounded, () => skip(-10000)),
            _button('前进 10 秒', Icons.forward_10_rounded, () => skip(10000)),
          ],
        ),
    ]);
    if (selected != null) setState(() => fill = selected);
  }

  String _speedText(double rate) => '${rate == rate.toInt() ? rate.toInt() : rate}×';

  Future<void> _routes() async {
    final revision = epoch;
    final next = await _sheet<int>('画质与线路', [
      _MobileRoutePicker(widget.library, widget.film, choices, index),
    ]);
    if (!mounted || next == null || next == index || revision != epoch) return;
    final source = choices.routes[next];
    final bt = source.provider == 'BT';
    final trusted = source.verified && source.measured && widget.library.profile.directVerifiedBt;
    final consent = bt && !btConsented && !trusted;
    final reference = duration > 0 ? (duration / 1000).round() : route.durationSeconds;
    final unknownBt = bt && (!source.measured || source.durationSeconds <= 0);
    final restart =
        !ended &&
        position > 0 &&
        (unknownBt ||
            source.durationSeconds > 0 && !sameRendition(reference, source.durationSeconds) ||
            source.durationSeconds > 0 && position >= source.durationSeconds * 1000);
    if (restart || consent) {
      final accepted = await _confirmSwitch(restart: restart, consent: consent);
      if (!mounted || !accepted || revision != epoch) return;
      if (consent) btConsented = true;
    }
    await _open(next, restart: restart);
  }

  Future<bool> _confirmSwitch({required bool restart, required bool consent}) async =>
      await _sheet<bool>(restart ? '从头播放新版本？' : '确认 BT 播放', [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          child: Text(
            [
              if (restart) '两个版本的剪辑可能不同，切换后会从头播放。',
              if (consent) 'BT 会向其他节点公开你的 IP，可能上传分片并产生流量。请只播放有权分享的内容。',
            ].join('\n'),
            style: const TextStyle(color: paper, height: 1.5),
          ),
        ),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            _label('取消', () => Navigator.pop(context, false)),
            _label('切换版本', () => Navigator.pop(context, true), active: true),
          ],
        ),
      ]) ==
      true;

  void _updateDetails(Message state) {
    final width = state['width'] ?? 0, height = state['height'] ?? 0;
    final recovery = state['recovery'] as num? ?? 0;
    final seconds = ((buffered - position).clamp(0, duration) / 1000).toStringAsFixed(1);
    details.value = [
      route.provider == 'BT'
          ? 'BT'
          : route.local || route.url.startsWith('imports/')
          ? '本地文件'
          : route.hls
          ? 'HLS'
          : 'HTTPS',
      if (width > 0 && height > 0) '实测 $width × $height',
      if (duration > 0) '片长 ${mobileTime(duration)}   ·   ${_speedText(speed)}',
      '已缓冲 $seconds 秒${recovery > 0 ? '   ·   恢复目标 ${recovery.toStringAsFixed(1)} 秒' : ''}',
      if (transfer != null) mobileTransferDetails(btInfo, duration, holding ? 2 : speed),
    ].join('\n');
  }

  Future<void> _info() => _sheet<void>('播放信息', [
    Padding(
      padding: const EdgeInsets.all(10),
      child: ValueListenableBuilder(
        valueListenable: details,
        builder: (_, text, _) => Text(
          text.isEmpty ? '等待读数' : text,
          style: const TextStyle(color: paper, fontSize: 14, height: 1.8),
        ),
      ),
    ),
  ]);

  Future<void> _capture() async {
    final id = texture, revision = epoch;
    if (id == null || capturing || ended || buffering || preview != null || seekingTo != null) return;
    final library = widget.library;
    final frame = Frame.capture(widget.film, position / 1000, duration / 1000);
    setState(() => capturing = true);
    try {
      await captureMobileFrame(library.paths, frame, (path) async {
        if (!mounted || revision != epoch || !foreground || buffering || ended) {
          throw const FileSystemException();
        }
        await _control(id, 'capture', {'path': path});
      });
      if (library.profile.remember) {
        library.profile.mark(frame);
        try {
          await library.profile.save();
        } on Exception {
          _message('已保存原画，留影记录保存失败。');
          return;
        }
      }
      _message('原画已保存 · ${frame.name}');
    } on Exception {
      if (mounted && revision == epoch) _message('未能保存留影，请在画面就绪后重试。');
    } finally {
      if (mounted) setState(() => capturing = false);
    }
  }

  Future<void> _audio() async {
    final revision = epoch;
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

  Widget _button(String label, IconData icon, VoidCallback? tap, {Color color = paper, double size = 22}) {
    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        enabled: tap != null,
        child: InkWell(
          onTap: tap,
          child: SizedBox.square(
            dimension: 44,
            child: Icon(icon, size: size, color: tap == null ? paper.withValues(alpha: .3) : color),
          ),
        ),
      ),
    );
  }

  Widget _label(String text, VoidCallback tap, {bool active = false}) => InkWell(
    onTap: tap,
    child: ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 44, maxWidth: 60, minHeight: 44),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7),
        child: Center(
          widthFactor: 1,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              text,
              style: TextStyle(color: active ? flame : paper, fontWeight: FontWeight.w600, fontSize: 14),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _header(bool compact) => DecoratedBox(
    decoration: const BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xa6000000), Colors.transparent],
      ),
    ),
    child: SafeArea(
      bottom: false,
      minimum: const EdgeInsets.symmetric(horizontal: 6),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          children: [
            _button('返回', Icons.arrow_back_rounded, () => Navigator.maybePop(context)),
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      widget.film.title,
                      style: headline(17, color: paper),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (route.provider == 'BT') ...[
                    const SizedBox(width: 8),
                    const Text('BT', style: TextStyle(color: flame, fontSize: 10, fontWeight: FontWeight.w700)),
                  ],
                ],
              ),
            ),
            if (compact && ready && audioTracks.isNotEmpty) _button('音轨', Icons.graphic_eq_rounded, _audio),
            if (ready) _label('画面', _picture, active: fill),
          ],
        ),
      ),
    ),
  );

  Widget _timeline(int value) => SizedBox(
    height: 32,
    child: SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackShape: const RoundedRectSliderTrackShape(),
        trackHeight: 2.5,
        activeTrackColor: flame,
        inactiveTrackColor: paper.withValues(alpha: .26),
        secondaryActiveTrackColor: paper.withValues(alpha: .5),
        thumbColor: flame,
        thumbShape: const _TimelineThumb(),
        overlayColor: flame.withValues(alpha: .12),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
      ),
      child: Slider(
        value: value.toDouble(),
        max: duration.toDouble(),
        secondaryTrackValue: buffered.clamp(0, duration).toDouble(),
        onChangeStart: (_) => hide?.cancel(),
        onChanged: (v) => setState(() => preview = v.round()),
        onChangeEnd: (v) => _seek(v.round()),
        semanticFormatterCallback: (v) => mobileTime(v.round()),
      ),
    ),
  );

  Widget _bar(bool compact) {
    final value = (preview ?? position).clamp(0, duration);
    const timeStyle = TextStyle(
      color: paper,
      fontSize: 12,
      fontWeight: FontWeight.w600,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.transparent, Color(0xb8000000)],
        ),
      ),
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.symmetric(horizontal: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (ready && duration > 0) _timeline(value),
            Row(
              children: [
                if (ready)
                  _button(
                    ended ? '重新播放' : playing ? '暂停' : '播放',
                    ended ? Icons.replay_rounded : playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    _toggle,
                    size: 28,
                  ),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: ready && duration > 0
                        ? FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text.rich(
                              TextSpan(
                                text: mobileTime(value),
                                style: timeStyle,
                                children: [
                                  TextSpan(
                                    text: ' / ${mobileTime(duration)}',
                                    style: TextStyle(color: paper.withValues(alpha: .72)),
                                  ),
                                ],
                              ),
                            ),
                          )
                        : null,
                  ),
                ),
                if (ready) ...[
                  ListenableBuilder(
                    listenable: subtitleChanges,
                    builder: (_, _) => _button(
                      '字幕',
                      Icons.closed_caption_outlined,
                      _subtitles,
                      color: captions.selectedTrack != null || embedded || speech.active ? flame : paper,
                    ),
                  ),
                  if (!compact && audioTracks.isNotEmpty) _button('音轨', Icons.graphic_eq_rounded, _audio),
                ],
                if (error.isEmpty && (ready || choices.routes.length > 1 || route.provider == 'BT'))
                  _label(
                    route.provider == 'BT'
                        ? '版本'
                        : route.quality.isEmpty
                        ? '画质'
                        : route.quality,
                    _routes,
                  ),
                if (ready) _label(_speedText(speed), _rate),
                if (!landscape && !forcedLandscape)
                  _button('全屏', Icons.fullscreen_rounded, () => _forceLandscape(true), size: 25),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _status() {
    final failed = error.isNotEmpty;
    final notice = preview != null
        ? '${mobileTime(preview!)}  /  ${mobileTime(duration)}'
        : holding ? '2×  快进中' : hint;
    if (notice.isNotEmpty && !failed) {
      return DecoratedBox(
        decoration: BoxDecoration(color: const Color(0xbb111110), borderRadius: BorderRadius.circular(5)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
          child: Text(notice, style: headline(18, color: paper)),
        ),
      );
    }
    if (!failed && !buffering && !ended) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 8),
      child: SingleChildScrollView(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (buffering && !failed) ...[
                const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(color: flame, strokeWidth: 2),
                ),
                const SizedBox(height: 10),
              ],
              Text(
                failed ? '这条线路没有打开' : ended ? '放映结束' : started ? '正在缓冲' : '准备放映',
                textAlign: TextAlign.center,
                style: headline(19, color: paper),
              ),
              if (failed || stats.isNotEmpty) ...[
                const SizedBox(height: 7),
                Text(
                  failed ? error : stats,
                  style: TextStyle(color: failed ? flame : paper.withValues(alpha: .72), fontSize: 13, height: 1.5),
                  textAlign: TextAlign.center,
                ),
              ],
              if (failed) ...[
                const SizedBox(height: 15),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 8,
                  children: [
                    FilledButton(
                      onPressed: () => _open(index),
                      style: FilledButton.styleFrom(backgroundColor: paper, foregroundColor: background),
                      child: const Text('重试'),
                    ),
                    if (widget.routes.length > 1)
                      TextButton(
                        onPressed: _routes,
                        style: TextButton.styleFrom(foregroundColor: paper),
                        child: const Text('切换线路'),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _caption(bool show) {
    final media = MediaQuery.of(context);
    final letterbox = fill ? 0.0 : (media.size.height - media.size.width / aspect) / 2;
    final pictureInset = letterbox - media.padding.bottom + 12;
    final toolbarInset = show ? 80.0 : 16.0;
    return SafeArea(
      top: false,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            0,
            20 + (menu && landscape ? _sideWidth(media.size) : 0),
            pictureInset > toolbarInset ? pictureInset : toolbarInset,
          ),
          child: ListenableBuilder(
            listenable: subtitleChanges,
            builder: (context, _) {
              if (embeddedTrack?.image == true || restoreTrack != null) return const SizedBox.shrink();
              final line = speech.active ? speech.text : captions.text;
              if (line.isEmpty || error.isNotEmpty || preview != null || seekingTo != null || !started) {
                return const SizedBox.shrink();
              }
              return Text(
                line,
                textAlign: TextAlign.center,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: landscape ? 20 : 17,
                  height: 1.36,
                  fontWeight: FontWeight.w600,
                  color: paper,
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
    );
  }

  Widget _surface(Size size) {
    final canSeek = ready && duration > 0;
    return Listener(
      onPointerCancel: (_) {
        _stopHold();
        if (preview != null) {
          setState(() => preview = null);
          if (controls) _show();
        }
      },
      child: GestureDetector(
        key: const ValueKey('player-surface'),
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        onTap: () {
          if (controls && started) {
            hide?.cancel();
            setState(() => controls = false);
          } else {
            _show();
          }
        },
        onDoubleTap: ready ? _toggle : null,
        onLongPressStart: (_) {
          if (!playing) return;
          setState(() => holding = true);
          unawaited(_call('speed', {'speed': 2.0}));
        },
        onLongPressEnd: (_) => _stopHold(),
        onHorizontalDragStart: canSeek
            ? (_) {
                hide?.cancel();
                drag = position.toDouble();
              }
            : null,
        onHorizontalDragUpdate: canSeek
            ? (d) {
                drag += d.delta.dx / size.width * duration.clamp(1, 120000);
                setState(() => preview = drag.round().clamp(0, duration));
              }
            : null,
        onHorizontalDragEnd: (_) {
          if (preview != null) _seek(preview!);
        },
        onVerticalDragStart: ready ? (d) => leftSide = d.localPosition.dx < size.width / 2 : null,
        onVerticalDragUpdate: ready
            ? (d) => _adjustLevel(leftSide, -d.delta.dy / (size.height * .7))
            : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final compact = media.size.width - media.padding.horizontal < 370;
    final show = !menu && (controls || !started || error.isNotEmpty);
    return PopScope<void>(
      canPop: !forcedLandscape,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && forcedLandscape) _forceLandscape(false);
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle.light,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (texture != null && error.isEmpty)
                FittedBox(
                  fit: fill ? BoxFit.cover : BoxFit.contain,
                  clipBehavior: Clip.hardEdge,
                  child: SizedBox(
                    width: 1000 * aspect,
                    height: 1000,
                    child: RepaintBoundary(child: Texture(textureId: texture!)),
                  ),
                ),
              _surface(media.size),
              IgnorePointer(child: _caption(show)),
              Column(
                children: [
                  if (show) _header(compact),
                  Expanded(
                    child: Center(
                      child: IgnorePointer(ignoring: error.isEmpty, child: _status()),
                    ),
                  ),
                  if (show) _bar(compact),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TimelineThumb extends SliderComponentShape {
  const _TimelineThumb();

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) => const Size(3, 11);

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    if (enableAnimation.value == 0) return;
    context.canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromCenter(center: center, width: 3, height: 11), const Radius.circular(2)),
      Paint()..color = flame,
    );
  }
}
