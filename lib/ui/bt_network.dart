import 'package:material_ui/material_ui.dart';

import '../catalog/bt.dart';
import '../profile.dart';
import 'settings_ui.dart';
import 'theme.dart';

/// Both settings pages edit a draft. Nothing here changes a running transfer.
class BtConnectionOptions extends StatelessWidget {
  const BtConnectionOptions(this.value, this.onChanged, {super.key});

  final BtNetwork value;
  final ValueChanged<BtNetwork> onChanged;

  static int enabledCount(BtNetwork value) =>
      [value.listen, value.upnp, value.holepunch, value.webSeed].where((v) => v).length;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      const Hint('保存后对下次播放生效。入站、映射和打洞仅用于 V1。不会修改系统 VPN 或代理。'),
      SettingsGroup(
        children: [
          SettingsSwitch(
            '入站监听',
            value: value.listen,
            onChanged: (on) => onChanged(value.copyWith(listen: on)),
            detail: '播放时开放 BT 端口，允许其他节点主动连接，可能增加上传流量。',
          ),
          SettingsSwitch(
            'UPnP 端口映射',
            value: value.upnp,
            onChanged: value.listen ? (on) => onChanged(value.copyWith(upnp: on)) : null,
            detail: value.listen ? '向路由器申请临时端口映射，外部节点可能直接连入。' : '需先开启入站监听。关闭监听也会关闭映射。',
          ),
          SettingsSwitch(
            'NAT 打洞',
            value: value.holepunch,
            onChanged: (on) => onChanged(value.copyWith(holepunch: on)),
            detail: '借助其他节点尝试直连，参与的节点会获知你的网络地址。',
          ),
          SettingsSwitch(
            'WebSeed 文件镜像',
            value: value.webSeed,
            onChanged: (on) => onChanged(value.copyWith(webSeed: on)),
            detail: '从种子、磁力或本次指定的 HTTP(S) 文件源补充分片。文件源能看到你的 IP 和请求的文件。HTTP 不加密。',
          ),
        ],
      ),
    ],
  );
}

/// Scoped to a single selection. Neither the editor nor its value is restored.
class BtMirrorField extends StatefulWidget {
  const BtMirrorField(this.onChanged, {super.key});

  final ValueChanged<List<String>?> onChanged;

  @override
  State<BtMirrorField> createState() => _BtMirrorFieldState();
}

class _BtMirrorFieldState extends State<BtMirrorField> {
  String? error;

  void _edit(String text) {
    try {
      final urls = btFileMirrors(text);
      if (error != null) setState(() => error = null);
      widget.onChanged(urls);
    } on FormatException catch (e) {
      setState(() => error = e.message);
      widget.onChanged(null);
    }
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 16),
    child: TextField(
      minLines: 1,
      maxLines: 4,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      keyboardType: TextInputType.multiline,
      onChanged: _edit,
      decoration: InputDecoration(
        labelText: '本次文件镜像（可选）',
        hintText: '每行一条 HTTP(S) 直链',
        errorText: error,
        errorMaxLines: 4,
      ),
    ),
  );
}
