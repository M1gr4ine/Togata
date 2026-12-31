import '../catalog/catalog.dart';
import '../catalog/domain_rules.dart';
import '../catalog/protection.dart';
import '../transport.dart' show hlsEarlyEnd, hlsSegmentFailure;
import 'bt_protection.dart';
import 'bt_stats.dart';
import 'engine.dart';

String playbackSource(MovieSource? source, bool bt) {
  if (bt) return 'BT';
  if (source == null) return '等待片源';
  if (_local(source)) return '本地文件';
  if (source.hls) return 'HLS';
  return switch (webUri(source.url)?.scheme) {
    'https' => 'HTTPS',
    'http' => 'HTTP',
    _ => '未知来源',
  };
}

bool _local(MovieSource source) => source.local || source.url.startsWith('imports/');

// Titles and track labels can contain signed links, local paths and torrent identifiers.
final _label = RegExp(r'^[\p{L}\p{N} #·（）()【】「」《》+，。、！？×\-–—_]+$', unicode: true);
final _identifier = RegExp(r'[a-zA-Z0-9_-]{24,}');
final _captionProgress = RegExp(r'^(?:正在通读分句 · |正在翻译 · 已校对 |正在校对 · )\d+ / \d+$');

String playbackCaptionStatus(String text) =>
    _captionProgress.hasMatch(text) ? text : playbackLabel(text.split(RegExp('[：\n]')).first);

String playbackLabel(String text) =>
    text.length <= 100 && _label.hasMatch(text) && !_identifier.hasMatch(text) ? text : '';

class PlaybackDiagnostics {
  const PlaybackDiagnostics({
    required this.source,
    required this.state,
    required this.ready,
    required this.policy,
    this.mode,
    this.bt = false,
    this.peers = const {},
    this.ended = false,
    this.suspended = false,
    this.seekTo,
    this.error = '',
    this.errorCode,
    this.fallbackError,
    this.declaredTier = 0,
    this.edition,
    this.audio = '',
    this.subtitle = '',
    this.captions = '',
    this.film = '',
    this.meta = '',
    this.sourceDetails = '',
    this.btDetails = '',
  });

  final MovieSource? source;
  final PlaybackSnapshot state;
  final bool ready, ended, suspended, bt;
  final Json peers;
  final double? seekTo;
  final String error, audio, subtitle, captions, film, meta, sourceDetails, btDetails;
  final String? errorCode, fallbackError, edition, mode;
  final int declaredTier;
  final NetworkPolicy policy;

  String get kind => playbackSource(source, bt);
  bool get local => !bt && source != null && _local(source!);
  bool get advancing =>
      ready && !state.paused && !state.buffering && !ended && seekTo == null && error.isEmpty;

  String get routeSetting {
    if (bt) return policy.btUnavailable == null ? 'BT 点对点连接' : '已暂停 BT';
    final host = webUri(source!.url)?.host;
    final rule = host == null ? null : policy.action(host);
    if (rule == DomainAction.block) return '已禁止';
    if (policy.fixedProxy != null) return '固定本机 HTTP 代理';
    if (rule == DomainAction.proxy) return '要求系统代理';
    if (policy.protected || rule == DomainAction.system) return '跟随系统';
    return switch (mode) {
      'direct' => '直连',
      'auto' => '自动择优',
      'system' => '跟随系统',
      _ => '未知',
    };
  }

  (String, String) advice({int newDrops = 0}) {
    if (error.isNotEmpty) {
      if (fallbackError case final failure?) {
        final original = error.startsWith(hlsSegmentFailure) ? '原线路分片加载失败' : '原线路提前结束';
        final reason = switch (failure) {
          '备用线路的实测片长或画质不符，请手动选择线路。' => '备用线路的实测片长或画质不符',
          '无法确认备用线路的续播位置。' => '无法确认备用线路的续播位置',
          '备用线路打开超时。' => '备用线路打开超时',
          '备用线路在续播前已结束。' => '备用线路在续播前已结束',
          '已退出前台，自动换线已停止。' => '退出前台后已停止换线',
          '网络或线路设置已更改，请手动选择线路。' => '网络或线路设置已更改',
          _ when errorCode == 'policy-blocked' => '备用线路被网络防护拦截',
          _ => '自动换线失败',
        };
        return (original, '$reason，请手动选择线路。');
      }
      if (errorCode == BtStats.networkChangedCode) return ('切网后已停传', BtStats.networkChanged);
      if (errorCode == 'policy-blocked') return ('网络防护已拦截', '请检查防护记录和线路规则，或换用其他片源。');
      if (bt && policy.btUnavailable != null) return ('已暂停 BT', policy.btUnavailable!);
      if (error.startsWith(hlsSegmentFailure)) {
        return ('HLS 分片加载失败', '已停止播放以免跳过内容。请检查网络，或切换同一剪辑的线路。');
      }
      if (error.startsWith(hlsEarlyEnd) || error == '视频流提前结束。') {
        return ('片源提前结束', '尚未播完，请重试或更换完整的片源。');
      }
      if (error.startsWith('无法输出视频画面') || error.startsWith('无法创建视频纹理') || error.contains('无法渲染视频帧')) {
        return ('画面输出失败', '请重新打开放映，或切换到较低画质，检查视频输出是否恢复。');
      }
      if (error == '没有可用的视频轨。' || error.contains('片长与') || error.contains('没有降档播放')) {
        return ('片源核验未通过', '请核对片长、画质和视频轨，或更换版本。');
      }
      if (errorCode == 'bt-head-timeout') return ('BT 片头超时', BtStats.headerTimeout(peers));
      if (local) return ('本地播放失败', '请检查文件是否可读，再尝试其他编码的版本。');
      if (bt) return ('BT 播放失败', '请查看节点和分片状态，重试或切换版本。');
      return ('播放失败，原因未确定', '请重试或切换线路。若只有这一条失败，可优先检查片源。');
    }
    if (ended) return ('放映结束', '');
    if (suspended) return ('BT 连接已释放', '返回放映画面，点「继续播放」重新连接。');
    if (seekTo != null) return ('正在定位', '等待目标位置出画，定位期间的缓冲不用于判断卡顿。');
    if (!ready) {
      if (bt) return ('准备 BT 播放', peers.isEmpty ? '等待清单和节点信息。' : BtStats.startup(peers));
      return ('正在打开', '等待播放器回传画面和解码信息。');
    }
    if (state.paused) return ('已暂停', '');
    if (state.buffering) {
      if (local) return ('正在读取本地文件', '若长时间没有画面，请检查文件和存储设备。');
      if (bt) {
        final snapshot = BtStats.parse(peers);
        if (snapshot.recovery case final reason?) return (reason, '若持续等待，可切换其他版本。');
        if (peers['peers'] == 0 && snapshot.webSeedCount == 0) {
          return ('当前没有 BT 节点连接', '可等待节点重新连接，或更换版本。');
        }
        return ('正在缓冲', '查看节点速率和分片等待时间，持续卡顿时可尝试其他版本。');
      }
      return ('正在缓冲', '请观察缓冲能否回升。若持续等待，可检查网络或切换线路。');
    }
    if (newDrops > 0 && state.bufferKnown && state.buffer > 0) {
      return ('播放中新增丢帧', '仍有缓冲。若丢帧持续增加，可降低倍速或画质，排查解码和显示负载。');
    }
    return ('播放中', '');
  }
}
