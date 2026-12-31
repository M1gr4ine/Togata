import '../catalog/protection.dart';
import '../profile.dart';
import '../worker.dart';

const strictBtNotice = '严格防护已暂停 BT 播放和下载，包括磁力链接和本机种子。可选择在线线路或本机视频。';
const savingNetworkNotice = '正在保存网络设置，请稍后重试。';

extension BtProtection on Profile {
  String? btRestriction() {
    if (savingNetwork) return savingNetworkNotice;
    if (!strictProtection) return null;
    recordProtection(ProtectionEvent.btRestricted);
    return strictBtNotice;
  }

  void requireBtAllowed() {
    if (btRestriction() case final reason?) throw WorkerProblem(reason);
  }
}
