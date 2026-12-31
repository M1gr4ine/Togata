import 'engine.dart';

class BtSnapshot {
  const BtSnapshot({
    this.stage,
    this.discovery,
    this.discoveryIssues,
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
    this.utpConnections = 0,
    this.webSeedCount = 0,
    this.webSeedBytes = 0,
    this.webSeedVerifiedBytes,
    this.webSeedRoute,
    this.recovery,
    this.webSeedRate = 0,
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
    discoveryIssues: _issueLabels(data['discoveryIssues']),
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
    utpConnections: _countOrZero(data['utpConnections']),
    webSeedCount: _countOrZero(data['webSeedCount']),
    webSeedBytes: _countOrZero(data['webSeedBytes']),
    webSeedVerifiedBytes: _optionalCount(data['webSeedVerifiedBytes']),
    webSeedRoute: switch (data['webSeedRoute']) {
      'direct' => '系统直连',
      'systemProxy' => '系统代理',
      'tunnel' => 'VPN 隧道',
      _ => null,
    },
    recovery: switch (data['recovery']) {
      'searching' => '正在重新查找节点',
      'reconnecting' => '正在重连供片节点',
      'waiting' => '等待节点恢复供片',
      _ => null,
    },
    webSeedRate: _countOrZero(data['webSeedRate']),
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

  // Never echo tracker messages, addresses or unknown codes to the player.
  static String? _issueLabels(Object? codes) {
    if (codes is! List) return null;
    const labels = {
      'dns': '域名解析失败',
      'route': '线路不可用',
      'connect': '连接失败',
      'tls': 'TLS 握手失败',
      'timeout': '请求超时',
      'http': 'HTTP 响应异常',
      'encoding': '不支持的响应编码',
      'body': '读取响应失败',
      'rejected': '服务器拒绝查找',
      'malformed': '节点列表格式异常',
      'network': '网络已切换',
      'other': '其他错误',
    };
    final issues = {for (final code in codes) if (labels[code] case final label?) label};
    return issues.isEmpty ? null : issues.join('、');
  }

  final String? stage;
  final String? discovery;
  final String? discoveryIssues;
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
  final int utpConnections;
  final int webSeedCount;
  final int webSeedBytes;
  final int? webSeedVerifiedBytes;
  final String? webSeedRoute;
  final String? recovery;
  final int webSeedRate;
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

  int get incomingBytes => payload + webSeedBytes;

  bool get lookupFailed => discovery == 'unavailable' || discovery == 'exhausted';

  bool get canRetryDiscovery =>
      discovery == 'exhausted' &&
      discovered == 0 &&
      peers == 0 &&
      (connecting ?? 0) == 0 &&
      !hasTcpConnection &&
      utpConnections == 0 &&
      incomingBytes == 0 &&
      webSeedCount == 0 &&
      !hasVerifiedNonHeader &&
      !isHeaderReady;

  String? get lookupProgress {
    if (peers > 0 || webSeedCount > 0 || incomingBytes > 0 || isHeaderReady || hasVerifiedNonHeader) return null;
    if (lookupFailed && discoveryIssues != null && (discovered ?? 0) == 0) {
      if (hasTcpConnection || utpConnections > 0 || (connecting ?? 0) > 0) return null;
      final label = discovery == 'exhausted' ? '两次 HTTPS 查找失败' : 'HTTPS 查找失败';
      return '$label（$discoveryIssues） · 仍在找节点，可切换版本';
    }
    return switch (discovery) {
      'https' => '正在通过 HTTPS 补充查找节点',
      'retryPending' => '首次 HTTPS 查找失败 · 稍后自动重查',
      'retrying' => '正在通过 HTTPS 重新查找节点',
      'exhausted' when (discovered ?? 0) == 0 => '两次 HTTPS 查找失败 · 仍在找节点，可切换版本',
      _ => null,
    };
  }

  bool get hasShortDisconnect => hasValidHandshake && peers == 0 && incomingBytes == 0 && !isHeaderReady;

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
          (utpConnections == 0 &&
              (peers > 0 || hasValidHandshake || hasHandshakeFailure || (negotiationAttempts ?? 0) > 0)));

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
      if (utpConnections > 0) 'uTP $utpConnections',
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

  static const networkChangedCode = 'bt-network-changed';
  static const networkChanged = '网络已变化，BT 传输已停止。请确认网络后手动重连。';

  static BtSnapshot parse(Json data) => BtSnapshot.parse(data);

  static String startup(Json data) {
    if (data['failureCode'] == networkChangedCode) return networkChanged;
    final s = BtSnapshot.parse(data);
    if (s.stage == 'manifest') return '正在核验种子清单';
    if (s.lookupProgress case final progress?) return progress;
    if (s.stage == 'metadata') {
      return s.peers > 0 ? '已连接节点，正在获取种子清单' : '等待种子清单';
    }
    if (s.isHeaderReady) return '片头已到，等待出画';
    if (s.hasVerifiedNonHeader) return '已校验分片，仍在等待正片片头';
    if (s.webSeedBytes > 0) return '已收到镜像数据，正在校验正片片头';
    if (s.webSeedCount > 0 && s.peers == 0) return '正在请求镜像并查找 BT 节点';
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
    if (data['failureCode'] == networkChangedCode) return networkChanged;
    final s = BtSnapshot.parse(data);
    if (s.stage == 'manifest') return '正在核对 BT 清单';
    if (s.lookupProgress case final progress?) return progress;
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
    if (s.webSeedBytes > 0) return '已收到镜像数据 · 正在校验片头';
    if (s.webSeedCount > 0 && s.peers == 0) return '正在请求镜像并查找 BT 节点';
    if (s.payload > 0) {
      if (s.peers == 0) return '已收到部分数据 · 等待节点重新连接';
      final speed = s.rate < 1048576
          ? '${(s.rate / 1024).toStringAsFixed(0)} KiB/s'
          : '${(s.rate / 1048576).toStringAsFixed(2)} MiB/s';
      return '等待完整片头 · ${s.peers} 个节点 · $speed';
    }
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

  static String? scheduleHint(Json data) {
    if (data['failureCode'] != null || data['failure'] != null || data['recovery'] != null) return null;
    final count = data['priorityPeers'];
    if (count is! int || count < 1 || count > 2) return null;
    if (data['stage'] == 'video' && data['headerReady'] == false && count == 2) {
      return '优先读取片头 · 2 个节点';
    }
    final wait = data['waitSeconds'];
    if (data['stage'] != 'decode' ||
        data['headerReady'] != true ||
        wait is! num ||
        !wait.isFinite ||
        wait < 1.5) {
      return null;
    }
    return '优先读取当前分片 · $count 个节点 · 已等 ${wait.floor()} 秒';
  }

  static String desktopSummary(
    Json data,
    String Function(num bytes) formatBytes, {
    bool includePriority = true,
  }) {
    if (data['failureCode'] == networkChangedCode) return networkChanged;
    final s = BtSnapshot.parse(data);
    final connections = [
      if (s.discovered != null) '发现 ${s.discovered}',
      if (s.connecting != null) '连接中 ${s.connecting}',
      '当前连接 ${BtSnapshot._optionalCount(data['peers']) ?? '未知'}',
    ];
    final traffic = [
      if (BtSnapshot._optionalCount(data['received']) case final bytes?) '已收 ${formatBytes(bytes)}',
      if (BtSnapshot._optionalCount(data['rate']) case final rate?) '节点 ${formatBytes(rate)}/s' else '节点速率未知',
      if (BtSnapshot._optionalCount(data['verifiedPieces']) case final count?) '已校验 $count 片',
    ];
    final note = s.protocolLine;
    final mirrorError = switch (data['webSeedLastError']) {
      'dnsBlocked' => '解析结果含非公网地址，已阻止访问',
      'connection' => '连接失败',
      'timeout' => '请求超时',
      'http' => '服务器未返回部分内容',
      'range' => '文件范围或长度不符',
      'hash' => '分片校验失败',
      _ => null,
    };
    final inbound = switch (data['inbound']) {
      'ipv4' => 'IPv4',
      'ipv6' => 'IPv6',
      'dual' => 'IPv4 和 IPv6',
      'failed' => '监听失败',
      _ => null,
    };
    final mapping = switch (data['portMapping']) {
      'pending' => '申请中',
      'mapped' => '已映射',
      'failed' => '不可用',
      'closed' => '已关闭',
      _ => null,
    };
    final ports = [if (inbound != null) '入站 $inbound', if (mapping != null) '端口映射 $mapping'];
    return [
      connections.join('   ·   '),
      if (includePriority)
        if (scheduleHint(data) case final hint?) hint,
      if (data['startupPeers'] case final int added when added > 0) '起播时补充了 $added 个候选节点',
      if (data['pieceBytes'] case final int size when size > 0 && !s.isHeaderReady && s.stage == 'video')
        '分片大小 ${formatBytes(size)}',
      if (s.lookupFailed && s.discoveryIssues != null) 'HTTPS 查找失败 · ${s.discoveryIssues}',
      if (s.recovery case final recovery?) recovery,
      traffic.join('   ·   '),
      if (s.webSeedCount > 0)
        [
          '镜像 ${s.webSeedCount} 个',
          if (BtSnapshot._optionalCount(data['webSeedBytes']) case final bytes?) '镜像接收 ${formatBytes(bytes)}',
          if (BtSnapshot._optionalCount(data['webSeedRate']) case final rate?) '${formatBytes(rate)}/s',
        ].join('   ·   '),
      if (s.webSeedCount > 0 && s.webSeedVerifiedBytes != null)
        '镜像已校验 ${formatBytes(s.webSeedVerifiedBytes!)}',
      if (s.webSeedCount > 0 && s.webSeedRoute != null) '镜像上次成功路径 · ${s.webSeedRoute}',
      if (s.webSeedCount > 0 && mirrorError != null) '镜像上次失败原因 · $mirrorError',
      if (ports.isNotEmpty) ports.join('   ·   '),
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
      if (s.discovered == 0 && s.peers == 0 && s.lookupFailed && s.discoveryIssues != null) {
        advice = 'HTTPS 查找失败（${s.discoveryIssues}），请切换版本或更换网络后重试。';
      } else {
        advice = s.lookupFailed ? '补充查找也失败了，可检查网络、VPN 或代理线路，或尝试其他版本。' : '请尝试同片的其他版本。';
      }
    } else if (s.isHeaderReady) {
      detail = '已读到匹配封装的正片片头，但启动播放超时';
      advice = '请重试或尝试同片的其他版本。';
    } else if (s.hasVerifiedNonHeader) {
      detail = '已有 ${s.verifiedPieces} 片通过校验，尚未读到完整正片片头，仍缺少片头所需的分片';
      advice = '已收到其他分片，并非网络不通。请稍后重试或尝试同片的其他版本。';
    } else if (s.webSeedBytes > 0) {
      detail = '已收到镜像数据，尚无完整片头分片通过校验';
      advice = '请确认镜像与种子指向同一版本，或尝试其他片源。';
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
    } else if (s.hasTcpConnection || s.utpConnections > 0) {
      final transport = s.utpConnections == 0 ? 'TCP' : (s.hasTcpConnection ? 'TCP 和 uTP' : 'uTP');
      if (s.handshakeFailureKinds >= 2) {
        detail = '曾建立 $transport 连接$neg，但未完成有效 BT 握手（${s.failureBreakdownText}）';
        advice = '握手在不同阶段中断，无法单凭此现象归因 VPN 或节点策略，请尝试同片的其他版本。';
      } else if (s.eofCount > 0) {
        detail = '曾建立 $transport 连接$neg，但在收到首个握手字节前连接即关闭（零回包 ${s.eofCount} 次）';
        advice = '零回包可能源于对端空闲关闭或中间链路中断，无法单凭此现象归因 VPN 或节点策略，请尝试同片的其他版本。';
      } else if (s.partialCount > 0) {
        detail = '曾建立 $transport 连接$neg，收到部分握手字节但不足一帧即断开（部分握手 ${s.partialCount} 次）';
        advice = '握手帧未传完即中断，请尝试同片的其他版本。';
      } else if (s.timeoutCount > 0) {
        detail = '曾建立 $transport 连接$neg，等待节点完成 BT 握手超时（握手超时 ${s.timeoutCount} 次）';
        advice = '对端未在时限内完成握手，请尝试同片的其他版本。';
      } else if (s.rejectedCount > 0) {
        detail = '曾建立 $transport 连接$neg，握手因协议格式或种子身份不符被拒绝（校验拒绝 ${s.rejectedCount} 次）';
        advice = '对端响应不匹配当前协议或种子标识，请尝试同片的其他版本。';
      } else {
        detail = '曾建立 $transport 连接$neg，未观察到 BT 握手成功';
        advice = '无法单凭握手未完成归因 VPN 或节点策略，请尝试同片的其他版本。';
      }
    } else if ((s.discovered ?? 0) > 0 && s.explicitZeroTcp) {
      detail = '已发现节点，未观察到 TCP 连通';
      advice = s.lookupFailed
          ? '补充查找也失败了，可检查 VPN 或代理线路。'
          : '候选节点可能已离线，也可检查当前网络或 VPN 是否允许 BT 出站，或试试同片其他版本。';
    } else if ((s.discovered ?? 0) > 0) {
      detail = '发现了节点，超时时没有可用连接';
      advice = s.lookupFailed ? '补充查找也失败了，可检查 VPN 或代理线路。' : '请尝试同片的其他版本。';
    } else if (s.discovered == 0 && s.lookupFailed && s.discoveryIssues != null) {
      detail = '未发现节点，HTTPS 查找失败（${s.discoveryIssues}）';
      advice = '请切换版本或更换网络后重试。';
    } else if (s.discovered == 0) {
      detail = '未发现节点，可能缺少做种或网络限制了节点查找';
      advice = s.lookupFailed ? '补充查找也失败了，可检查 VPN 或代理线路。' : '可检查网络或 VPN 是否限制节点查找，或试试同片其他版本。';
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
    if (stats['failureCode'] == networkChangedCode) return networkChanged;
    if (!positioning) {
      if (state.paused) return '已暂停';
      if (!state.buffering) return '当前未在缓冲';
    }
    final snapshot = BtSnapshot.parse(stats);
    if (snapshot.recovery case final message?) return message;
    if (stats['peers'] == 0) {
      if (snapshot.webSeedRate > 0) return '镜像正在补齐分片';
      if (snapshot.webSeedCount > 0) return '等待镜像或 BT 节点补齐分片';
      return '等待节点连接，可在「画质」换源';
    }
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
