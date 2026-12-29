import 'package:material_ui/material_ui.dart';

import '../catalog/bt.dart';
import '../profile.dart';
import 'theme.dart';

const networkModeHint = Hint('默认跟随系统。自动择优在系统线路和可用直连间选线。自动择优和直连均可能让站点看到你的直连出口 IP。');
const networkGroupHint = Hint('全部自动择优涵盖普通 HLS 和 BT 播放，保留单站设置和固定直连。手动改分组线路会覆盖组内的单站设置。');
const networkReadingHint = Hint('「刷新读数」只更新已有的连接耗时。保存自动择优或直连后，可用「测试直连」检查域名解析、建连和 TLS 握手，不下载影片。');
const networkHlsHint = Hint('未列出的 HTTPS 播放域名用本规则，已列出的用下方规则。自动择优按分片下载速度选线，手机可预取下一段。');

class BtPlaybackAutoControl extends StatelessWidget {
  const BtPlaybackAutoControl(this.value, this.onChanged, {super.key});

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => ActionRow(
    'BT 播放择优',
    detail: '符合条件的 V1 磁力在等待片头时提早补找节点，卡住时优先重连曾供片的节点。保存后对下次播放生效。',
    onTap: onChanged == null ? null : () => onChanged!(!value),
    trailing: Switch(value: value, onChanged: onChanged),
  );
}

/// Both settings pages edit a draft. Nothing here changes a running transfer.
class BtNetworkControls extends StatelessWidget {
  const BtNetworkControls(this.value, this.onChanged, {required this.saving, super.key});

  final BtNetwork value;
  final ValueChanged<BtNetwork> onChanged;
  final bool saving;

  @override
  Widget build(BuildContext context) {
    final active = [value.listen, value.upnp, value.holepunch, value.webSeed].where((v) => v).length;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: Text('BT 播放', style: headline(19)),
      subtitle: Text(active == 0 ? '入站、端口映射、打洞和 WebSeed 均已关闭' : '已开启 $active 项，核验时均停用'),
      children: [
        const Hint('保存后对下次播放生效。入站、映射和打洞仅用于 V1。不会修改系统 VPN 或代理。'),
        IgnorePointer(
          ignoring: saving,
          child: Column(
            children: [
              Toggle(
                '入站监听',
                value.listen,
                (on) => onChanged(value.copyWith(listen: on)),
                detail: '播放时开放 BT 端口，允许其他节点主动连接，可能增加上传流量。',
              ),
              ActionRow(
                'UPnP 端口映射',
                detail: value.listen ? '向路由器申请临时端口映射，外部节点可能直接连入。' : '需先开启入站监听。关闭监听也会关闭映射。',
                onTap: value.listen ? () => onChanged(value.copyWith(upnp: !value.upnp)) : null,
                trailing: Switch(
                  value: value.upnp,
                  onChanged: value.listen ? (on) => onChanged(value.copyWith(upnp: on)) : null,
                ),
              ),
              Toggle(
                'NAT 打洞',
                value.holepunch,
                (on) => onChanged(value.copyWith(holepunch: on)),
                detail: '借助其他节点尝试直连，参与的节点会获知你的网络地址。',
              ),
              Toggle(
                'WebSeed 文件镜像',
                value.webSeed,
                (on) => onChanged(value.copyWith(webSeed: on)),
                detail: '从种子、磁力或本次指定的 HTTP(S) 文件源补充分片。文件源能看到你的 IP 和请求的文件。HTTP 不加密。',
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Kept inside the consent sheet. Neither the editor nor its value is restored.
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
