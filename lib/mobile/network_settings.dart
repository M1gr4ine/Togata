import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../catalog/network_rules.dart';
import '../catalog/web.dart';
import '../profile.dart';
import '../transport.dart';
import '../ui/bt_network.dart';
import '../ui/theme.dart';
import 'library.dart';

Future<void> showMobileNetworkSettings(BuildContext context, MobileLibrary library) =>
    Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => _NetworkSettings(library)));

class _NetworkSettings extends StatefulWidget {
  const _NetworkSettings(this.library);
  final MobileLibrary library;

  @override
  State<_NetworkSettings> createState() => _NetworkSettingsState();
}

class _NetworkSettingsState extends State<_NetworkSettings> {
  CatalogWeb get net => widget.library.net;
  late final draft = NetworkRuleDraft(net);
  late BtNetwork bt = widget.library.profile.btNetwork;
  final expanded = <String>{};
  final failures = <String, String>{};
  String? testing, saveError;
  bool saving = false;

  Future<void> _save() async {
    setState(() {
      saving = true;
      saveError = null;
    });
    try {
      if (await draft.save(widget.library, bt: bt) && (Platform.isAndroid || Platform.isIOS)) {
        RustRelay.networkChanged();
      }
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        saving = false;
        saveError = '线路保存失败，请检查可用空间后重试。';
      });
    }
  }

  Future<void> _test(String host) async {
    setState(() {
      testing = host;
      failures.remove(host);
    });
    try {
      await net.testDirect(host);
    } on TlsException {
      failures[host] = 'TLS 校验失败，未采用此地址。';
    } catch (_) {
      failures[host] = '直连测试失败，请检查网络和域名解析。';
    } finally {
      if (mounted) setState(() => testing = null);
    }
  }

  Widget _options(String key, {String? group}) {
    final mode = draft.mode(key, group: group);
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final (i, name) in networkModeLabels.indexed)
          ChoiceChip(
            key: ValueKey('$key/$i'),
            showCheckmark: false,
            label: Text(name),
            selected: i == mode,
            onSelected: saving ? null : (_) => setState(() => draft.select(key, i)),
          ),
        if (group != null && draft.values.containsKey(key))
          TextButton(
            onPressed: saving ? null : () => setState(() => draft.values.remove(key)),
            child: const Text('用分组'),
          ),
      ],
    );
  }

  Widget _host(String host, String group) => Padding(
    padding: const EdgeInsets.only(top: 8, bottom: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(host, style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 5),
        _options(host, group: group),
        Hint('已生效 · ${net.reading(host)}'),
        if (failures[host] case final message?) Hint(message, warning: true),
        if (net.canTestDirect(host) && draft.mode(host, group: group) != 0)
          OutlinedButton(
            onPressed: saving || testing != null ? null : () => _test(host),
            child: Text(testing == host ? '测试中…' : '测试直连'),
          ),
      ],
    ),
  );

  Widget _group(String label, List<String> hosts) {
    final open = expanded.contains(label);
    final overridden = hosts.where(draft.values.containsKey).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 28),
        Text(label, style: headline(20)),
        const SizedBox(height: 8),
        _options('group:$label'),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => setState(() {
              if (!expanded.remove(label)) expanded.add(label);
            }),
            icon: Icon(open ? Icons.expand_less : Icons.expand_more),
            label: Text(
              [
                if (open) '收起域名' else '逐个域名设置 · ${hosts.length}',
                if (overridden > 0) '$overridden 项单独设置',
              ].join(' · '),
            ),
          ),
        ),
        if (open) ...[
          networkReadingHint,
          for (final host in hosts) _host(host, label),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !saving,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('网络加速'),
        actions: [
          IconButton(
            tooltip: '刷新读数',
            onPressed: () => setState(() {}),
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: ListenableBuilder(
              listenable: widget.library,
              builder: (context, _) => ListView(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                children: [
                  networkModeHint,
                  networkGroupHint,
                  Wrap(
                    spacing: 8,
                    children: [
                      TextButton.icon(
                        onPressed: saving ? null : () => setState(() {
                          draft.automatic();
                          bt = bt.copyWith(autoPlayback: true);
                        }),
                        icon: const Icon(Icons.bolt_rounded),
                        label: const Text('全部自动择优'),
                      ),
                      TextButton(
                        onPressed: saving ? null : () => setState(() {
                          draft.restore();
                          bt = bt.copyWith(autoPlayback: false);
                        }),
                        child: const Text('恢复系统线路'),
                      ),
                    ],
                  ),
                  const Divider(height: 28),
                  Text('普通 HLS 播放', style: headline(20)),
                  const SizedBox(height: 8),
                  _options(CatalogWeb.hlsRule),
                  networkHlsHint,
                  BtPlaybackAutoControl(
                    bt.autoPlayback,
                    saving ? null : (value) => setState(() => bt = bt.copyWith(autoPlayback: value)),
                  ),
                  for (final entry in net.groups.entries) _group(entry.key, entry.value),
                  const SizedBox(height: 12),
                  BtNetworkControls(bt, (value) => setState(() => bt = value), saving: saving),
                ],
              ),
            ),
          ),
        ),
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(20, 6, 20, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (saveError != null)
              Hint(saveError!, warning: true)
            else if (draft.changed || bt != widget.library.profile.btNetwork)
              const Hint('尚未保存。保存后，新请求和重新打开的影片会使用新设置。'),
            SizedBox(
              width: 480,
              child: FilledButton(
                onPressed: saving || testing != null ? null : _save,
                child: Text(saving ? '正在保存…' : '保存线路规则'),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
