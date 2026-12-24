import 'engine.dart';

class BtStats {
  BtStats(this.bytes);
  final int bytes;
  final _samples = <({int time, int bytes})>[];
  int? _stall;
  int _millis = 0;
  int stalls = 0;
  double? received;

  void sample(int now, int payload) {
    final last = _samples.lastOrNull;
    if (last != null && (payload < last.bytes || now < last.time)) _samples.clear();
    _samples.add((time: now, bytes: payload));
    while (_samples.length > 1 && (_samples[1].time <= now - 10000 || _samples.first.time < now - 11000)) {
      _samples.removeAt(0);
    }
    final first = _samples.first;
    final elapsed = now - first.time;
    received = elapsed >= 9000 ? (payload - first.bytes) / elapsed / 1000 : null;
  }

  double? demand(PlaybackSnapshot state) =>
      state.duration > 0 ? bytes * state.speed / state.duration / 1000000 : null;

  void observe(int now, PlaybackSnapshot state, {required bool positioning}) {
    final waiting = state.buffering && !state.paused && !positioning;
    if (waiting && _stall == null) {
      _stall = now;
      ++stalls;
    } else if (!waiting && _stall != null) {
      _millis += now - _stall!;
      _stall = null;
    }
  }

  double seconds(int now) => (_millis + now - (_stall ?? now)) / 1000;

  String reason(PlaybackSnapshot state, Json stats, {required bool positioning}) {
    if (!positioning) {
      if (state.paused) return '已暂停';
      if (!state.buffering) return '当前未在缓冲';
    }
    if (stats['peers'] == 0) return '等待节点连接，可在「画质」换源';
    final wait = stats['waitSeconds'] as num;
    if (wait >= 1)
      return '正在等待 ${(stats["pieceBytes"] / 1048576).toStringAsFixed(2)} MiB 分片，已等 ${wait.toStringAsFixed(0)} 秒';
    if (positioning) return '目标位置尚未确认';
    final requiredRate = demand(state);
    if (received != null && requiredRate != null && received! < requiredRate * .8) {
      return '近 10 秒接收低于全片平均需求';
    }
    return '正在补足 ${state.recovery.toStringAsFixed(1)} 秒缓冲';
  }
}
