import 'engine.dart';

class BtSnapshot {
  const BtSnapshot({
    this.stage,
    this.discovery,
    this.peers = 0,
    this.discovered,
    this.connecting,
    this.handshakes,
    this.observedTcp,
    this.observedHandshake,
    this.received = 0,
    this.payload = 0,
    this.rate = 0,
    this.verifiedPieces = 0,
    this.tcpConnections,
    this.handshakeEof,
    this.handshakePartial,
    this.handshakeTimeout,
    this.handshakeRejected,
    this.negotiationAttempts,
    this.negotiatedHandshakes,
    this.handshakeNoData,
    this.headerReady,
  });

  factory BtSnapshot.parse(Json data) => BtSnapshot(
    stage: data['stage'] as String?,
    discovery: data['discovery'] as String?,
    peers: _countOrZero(data['peers']),
    discovered: _optionalCount(data['discovered']),
    connecting: _optionalCount(data['connecting']),
    handshakes: _optionalCount(data['handshakes']),
    observedTcp: data['observedTcp'] is bool ? data['observedTcp'] as bool : null,
    observedHandshake: data['observedHandshake'] is bool ? data['observedHandshake'] as bool : null,
    received: _countOrZero(data['received']),
    payload: _countOrZero(data['payload']),
    rate: _countOrZero(data['rate']),
    verifiedPieces: _countOrZero(data['verifiedPieces']),
    tcpConnections: _optionalCount(data['tcpConnections']),
    handshakeEof: _optionalCount(data['handshakeEof']),
    handshakePartial: _optionalCount(data['handshakePartial']),
    handshakeTimeout: _optionalCount(data['handshakeTimeout']),
    handshakeRejected: _optionalCount(data['handshakeRejected']),
    negotiationAttempts: _optionalCount(data['negotiationAttempts']),
    negotiatedHandshakes: _optionalCount(data['negotiatedHandshakes']),
    handshakeNoData: _optionalCount(data['handshakeNoData']),
    headerReady: data['headerReady'] is bool ? data['headerReady'] as bool : null,
  );

  static int? _optionalCount(Object? value) => switch (value) {
    final int n when n >= 0 => n,
    final num n when n >= 0 && n == n.toInt() => n.toInt(),
    _ => null,
  };

  static int _countOrZero(Object? value) => _optionalCount(value) ?? 0;

  final String? stage;
  final String? discovery;
  final int peers;
  final int? discovered;
  final int? connecting;
  final int? handshakes;
  final bool? observedTcp;
  final bool? observedHandshake;
  final int received;
  final int payload;
  final int rate;
  final int verifiedPieces;
  final int? tcpConnections;
  final int? handshakeEof;
  final int? handshakePartial;
  final int? handshakeTimeout;
  final int? handshakeRejected;
  final int? negotiationAttempts;
  final int? negotiatedHandshakes;
  final int? handshakeNoData;
  final bool? headerReady;

  bool get inMetadataStage => stage == 'metadata' || stage == 'manifest';

  /// True only when actual header bytes were read and matched container format.
  bool get isHeaderReady => !inMetadataStage && headerReady == true;

  bool get hasVerifiedNonHeader => !inMetadataStage && !isHeaderReady && verifiedPieces > 0;

  int get validVideoHandshakes {
    if (inMetadataStage) return 0;
    var count = handshakes ?? 0;
    if ((negotiatedHandshakes ?? 0) > count) count = negotiatedHandshakes!;
    if ((handshakeNoData ?? 0) > count) count = handshakeNoData!;
    return count;
  }

  bool get hasValidHandshake => !inMetadataStage && (validVideoHandshakes > 0 || observedHandshake == true);

  bool get hasShortDisconnect => hasValidHandshake && peers == 0 && payload == 0 && !isHeaderReady;

  int get eofCount => inMetadataStage ? 0 : (handshakeEof ?? 0);
  int get partialCount => inMetadataStage ? 0 : (handshakePartial ?? 0);
  int get timeoutCount => inMetadataStage ? 0 : (handshakeTimeout ?? 0);
  int get rejectedCount => inMetadataStage ? 0 : (handshakeRejected ?? 0);

  bool get hasHandshakeFailure => eofCount > 0 || partialCount > 0 || timeoutCount > 0 || rejectedCount > 0;

  int get handshakeFailureKinds =>
      (eofCount > 0 ? 1 : 0) + (partialCount > 0 ? 1 : 0) + (timeoutCount > 0 ? 1 : 0) + (rejectedCount > 0 ? 1 : 0);

  bool get hasTcpConnection =>
      !inMetadataStage &&
      ((tcpConnections != null && tcpConnections! > 0) ||
          observedTcp == true ||
          peers > 0 ||
          hasValidHandshake ||
          hasHandshakeFailure ||
          (negotiationAttempts != null && negotiationAttempts! > 0));

  bool get explicitZeroTcp =>
      !inMetadataStage &&
      !hasTcpConnection &&
      ((tcpConnections != null && tcpConnections == 0) || (tcpConnections == null && observedTcp == false));

  Iterable<(String, int)> get _handshakeFailures => [
    ('零回包', eofCount),
    ('部分握手', partialCount),
    ('握手超时', timeoutCount),
    ('校验拒绝', rejectedCount),
  ].where((entry) => entry.$2 > 0);

  String get failureBreakdownText => _handshakeFailures.map((entry) => '${entry.$1} ${entry.$2} 次').join('、');

  String get failureCompactText => _handshakeFailures.map((entry) => '${entry.$1} ${entry.$2}').join(' · ');

  String get protocolLine {
    if (inMetadataStage) return '';
    final parts = <String>[
      if (tcpConnections != null && tcpConnections! > 0) 'TCP $tcpConnections',
      if (validVideoHandshakes > 0)
        (negotiatedHandshakes ?? 0) > 0
            ? '有效握手 $validVideoHandshakes（协商 $negotiatedHandshakes）'
            : '有效握手 $validVideoHandshakes'
      else if ((negotiationAttempts ?? 0) > 0)
        '协商尝试 $negotiationAttempts',
      if ((handshakeNoData ?? 0) > 0) '短连无数据 $handshakeNoData',
      ..._handshakeFailures.map((entry) => '${entry.$1} ${entry.$2}'),
      if (headerReady == true) '片头已就绪' else if (headerReady == false && verifiedPieces > 0) '片头未到',
    ];
    return parts.join('   ·   ');
  }
}

class BtStats {
  BtStats(this.bytes);

  static BtSnapshot parse(Json data) => BtSnapshot.parse(data);

  static String startup(Json data) {
    final s = BtSnapshot.parse(data);
    if (s.stage == 'manifest') return '正在核验种子清单';
    if (s.discovery == 'https' && s.peers == 0 && s.payload == 0 && !s.isHeaderReady) {
      return '正在通过 HTTPS 补充查找节点';
    }
    if (s.stage == 'metadata') {
      return s.peers > 0 ? '已连接节点，正在获取种子清单' : '等待种子清单';
    }
    if (s.isHeaderReady) return '片头已到，等待出画';
    if (s.hasVerifiedNonHeader) return '已校验分片，仍在等待正片片头';
    if (s.payload > 0) return '正在接收并校验正片片头';
    if (s.peers > 0) return '已连接节点，等待正片数据';
    if (s.hasShortDisconnect) return '曾完成 BT 握手但已断开，正在重连节点';
    if (s.hasHandshakeFailure) {
      if (s.handshakeFailureKinds >= 2) return '部分节点握手未完成，正在尝试其他节点';
      if (s.eofCount > 0) return '节点连接无回包即断开，正在尝试其他节点';
      if (s.partialCount > 0) return '节点握手未传完即断开，正在尝试其他节点';
      if (s.timeoutCount > 0) return '节点握手超时，正在尝试其他节点';
      return '节点握手校验未通过，正在尝试其他节点';
    }
    if (s.discovery == 'unavailable') return '补充查找失败，继续等待 BT 节点';
    if (s.discovery == 'empty') return '未找到补充节点，继续等待 BT 节点';
    if ((s.negotiationAttempts ?? 0) > 0 && (s.connecting ?? 0) > 0) {
      return '正在与 BT 节点协商握手';
    }
    if (s.stage == 'video') return '等待可连接的 BT 节点';
    return '正在连接 BT 节点';
  }

  static String mobileStartup(Json data) {
    final s = BtSnapshot.parse(data);
    if (s.stage == 'manifest') return '正在核对 BT 清单';
    if (s.discovery == 'https' && s.peers == 0 && s.payload == 0 && !s.isHeaderReady) {
      return '正在通过 HTTPS 补充查找节点';
    }
    if (s.stage == 'metadata') {
      if (s.peers > 0) return '正在获取 BT 清单 · 已连接 ${s.peers} 个节点';
      if (s.discovery == 'unavailable') return 'HTTPS 查找失败 · 正在等待 BT 节点';
      if (s.discovery == 'empty') return '没有可用节点，可切换版本或继续等待';
      if ((s.discovered ?? 0) > 0) return '发现 ${s.discovered} 个节点 · 正在连接';
      return '正在获取 BT 清单';
    }
    if (s.isHeaderReady) return '已读到正片片头 · 正在准备画面';
    if (s.hasVerifiedNonHeader) {
      final tail = s.peers > 0 ? '${s.peers} 个节点' : '等待补齐片头';
      return '已校验 ${s.verifiedPieces} 片非片头数据 · $tail';
    }
    if (s.payload > 0) return '正在接收并校验正片片头 · ${s.peers} 个节点';
    if (s.peers > 0) return '正在等待片头 · ${s.peers} 个节点';
    if (s.hasShortDisconnect) {
      final count = s.validVideoHandshakes;
      return count > 0 ? '已完成 $count 次 BT 握手但连接断开 · 继续重连' : '已完成 BT 握手但连接断开 · 继续重连';
    }
    if (s.hasHandshakeFailure) {
      return '连接未完成握手（${s.failureCompactText}） · 继续尝试';
    }
    if (s.discovery == 'unavailable') return 'HTTPS 查找失败 · 正在等待 BT 节点';
    if (s.discovery == 'empty') return '没有可用节点，可切换版本或继续等待';
    if ((s.discovered ?? 0) > 0) {
      return (s.negotiationAttempts ?? 0) > 0 ? '发现 ${s.discovered} 个节点 · 正在协商连接' : '发现 ${s.discovered} 个节点 · 正在连接';
    }
    return '正在等待片头 · 0 个节点';
  }

  static String desktopSummary(Json data, String Function(num bytes) formatBytes) {
    final s = BtSnapshot.parse(data);
    final connection = '连接中 ${s.connecting ?? 0}';
    final note = s.protocolLine;
    return [
      '发现 ${s.discovered ?? 0}   ·   $connection   ·   当前连接 ${s.peers}',
      '已收 ${formatBytes(s.received)}   ·   ${formatBytes(s.rate)}/s   ·   已校验 ${s.verifiedPieces} 片',
      if (note.isNotEmpty) note,
    ].join('\n');
  }

  static String headerTimeout(Json data) {
    final s = BtSnapshot.parse(data);
    final neg = (s.negotiationAttempts ?? 0) > 0 ? '（含 ${s.negotiationAttempts} 次协议协商尝试）' : '';
    final String detail;
    final String advice;
    if (s.inMetadataStage) {
      detail = '仍在等待或核验种子清单，尚未进入正片传输';
      advice = s.discovery == 'unavailable' ? '补充查找也失败了，可检查网络、VPN 或代理线路，或尝试其他版本。' : '请尝试同片的其他版本。';
    } else if (s.isHeaderReady) {
      detail = '已读到匹配封装的正片片头，但启动播放超时';
      advice = '请重试或尝试同片的其他版本。';
    } else if (s.hasVerifiedNonHeader) {
      detail = '已有 ${s.verifiedPieces} 片通过校验，尚未读到完整正片片头，仍缺少片头所需的分片';
      advice = '节点已在传输其他分片，并非网络不通；请尝试同片的其他版本。';
    } else if (s.payload > 0) {
      detail = '已收到正片数据，尚无完整分片通过校验';
      advice = '请尝试同片的其他版本。';
    } else if (s.peers > 0) {
      final dropped = (s.handshakeNoData ?? 0) > 0 ? '（另有 ${s.handshakeNoData} 次握手后未发数据即断开）' : '';
      detail = '已连上 ${s.peers} 个节点$dropped，未收到正片数据';
      advice = '节点可能缺少片头分片或暂未响应请求，请尝试同片的其他版本。';
    } else if (s.hasShortDisconnect) {
      final base = switch ((s.negotiatedHandshakes ?? 0, s.handshakeNoData ?? 0, s.validVideoHandshakes)) {
        (final int negotiated, _, final int total) when negotiated > 0 =>
          '曾与节点完成协议协商及 BT 握手（累计 $total 次），连接已断开，未收到正片数据',
        (_, final int noData, _) when noData > 0 => '曾与节点完成 BT 握手，未收到正片数据连接已断开（短连 $noData 次）',
        (_, _, final int total) when total > 0 => '曾与节点完成 $total 次 BT 握手，连接已断开，未收到正片数据',
        _ => '曾与节点完成 BT 握手，连接已断开，未收到正片数据',
      };
      final extra = s.hasHandshakeFailure ? '；另有连接出现${s.failureBreakdownText}' : '';
      detail = '$base$extra';
      advice = '已完成有效握手但节点很快断开，不能据此归因 VPN，请尝试同片的其他版本。';
    } else if (s.hasTcpConnection) {
      if (s.handshakeFailureKinds >= 2) {
        detail = '曾建立 TCP 连接$neg，但未完成有效 BT 握手（${s.failureBreakdownText}）';
        advice = '握手在不同阶段中断，无法单凭此现象归因 VPN 或节点策略，请尝试同片的其他版本。';
      } else if (s.eofCount > 0) {
        detail = '曾建立 TCP 连接$neg，但在收到首个握手字节前连接即关闭（零回包 ${s.eofCount} 次）';
        advice = '零回包可能源于对端空闲关闭或中间链路中断，无法单凭此现象归因 VPN 或节点策略，请尝试同片的其他版本。';
      } else if (s.partialCount > 0) {
        detail = '曾建立 TCP 连接$neg，收到部分握手字节但不足一帧即断开（部分握手 ${s.partialCount} 次）';
        advice = '握手帧未传完即中断，请尝试同片的其他版本。';
      } else if (s.timeoutCount > 0) {
        detail = '曾建立 TCP 连接$neg，等待节点完成 BT 握手超时（握手超时 ${s.timeoutCount} 次）';
        advice = '对端未在时限内完成握手，请尝试同片的其他版本。';
      } else if (s.rejectedCount > 0) {
        detail = '曾建立 TCP 连接$neg，握手因协议格式或种子身份不符被拒绝（校验拒绝 ${s.rejectedCount} 次）';
        advice = '对端响应不匹配当前协议或种子标识，请尝试同片的其他版本。';
      } else {
        detail = '曾建立 TCP 连接$neg，未观察到 BT 握手成功';
        advice = '无法单凭握手未完成归因 VPN 或节点策略，请尝试同片的其他版本。';
      }
    } else if ((s.discovered ?? 0) > 0 && s.explicitZeroTcp) {
      detail = '已发现节点，未观察到 TCP 连通';
      advice = s.discovery == 'unavailable'
          ? '补充查找也失败了，可检查 VPN 或代理线路。'
          : '候选节点可能已离线，也可检查当前网络或 VPN 是否允许 BT 出站，或试试同片其他版本。';
    } else if ((s.discovered ?? 0) > 0) {
      detail = '发现了节点，超时时没有可用连接';
      advice = s.discovery == 'unavailable' ? '补充查找也失败了，可检查 VPN 或代理线路。' : '请尝试同片的其他版本。';
    } else if (s.discovered == 0) {
      detail = '未发现节点，可能缺少做种或网络限制了节点查找';
      advice = s.discovery == 'unavailable' ? '补充查找也失败了，可检查 VPN 或代理线路。' : '可检查网络或 VPN 是否限制节点查找，或试试同片其他版本。';
    } else {
      detail = '未取得已校验的正片片头';
      advice = '请尝试同片的其他版本。';
    }
    return 'BT 片头超时。$detail。$advice';
  }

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

  double? demand(PlaybackSnapshot state) => state.duration > 0 ? bytes * state.speed / state.duration / 1000000 : null;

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
