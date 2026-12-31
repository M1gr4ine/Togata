import '../catalog/protection.dart';
import '../profile.dart';
import '../worker.dart';

const strictBtNotice = '严格防护已暂停 BT 播放和下载，包括磁力链接和本机种子。可选择在线线路或本机视频。';
const fixedProxyBtNotice = '固定代理无法接管 BT 连接，已暂停 BT 播放和下载。可选择在线线路或本机视频。';
const savingNetworkNotice = '正在保存网络设置，请稍后重试。';

extension PolicyBtRestriction on NetworkPolicy {
  String? get btUnavailable => isStrict
      ? strictBtNotice
      : fixedProxy == null
      ? null
      : fixedProxyBtNotice;
}

extension MediaProtection on Profile {
  NetworkPolicy get mediaPolicy {
    if (changingNetwork) throw const WorkerProblem(savingNetworkNotice, 'policy-blocked');
    return networkPolicy;
  }

  String? btRestriction() {
    if (changingNetwork) return savingNetworkNotice;
    final reason = networkPolicy.btUnavailable;
    if (reason != null) recordProtection(ProtectionEvent.btRestricted);
    return reason;
  }

  void requireBtAllowed() {
    if (btRestriction() case final reason?) throw WorkerProblem(reason);
  }
}
