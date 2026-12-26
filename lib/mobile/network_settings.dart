import 'dart:io';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:material_ui/material_ui.dart';

import '../catalog/web.dart';
import '../profile.dart';
import '../transport.dart';
import '../ui/bt_network.dart';
import '../ui/theme.dart';
import 'library.dart';

Future<void> showMobileNetworkSettings(BuildContext context, MobileLibrary library) =>
    Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => _NetworkSettings(library)));

/// Keep edits local until Save. Do not discard unknown keys from a newer profile.
final class MobileNetworkRules {
  MobileNetworkRules(this.net) : values = {...net.rules};

  final CatalogWeb net;
  final Map<String, int> values;

  bool get changed => !mapEquals(values, net.rules);

  int mode(String key, {String? group}) => values[key] ?? (group == null ? 0 : values['group:$group'] ?? 0);

  void select(String key, int value) {
    if (value < 0 || value > 2) throw RangeError.range(value, 0, 2);
    values[key] = value;
    if (key.startsWith('group:')) {
      for (final host in net.groups[key.substring(6)] ?? const <String>[]) {
        values.remove(host);
      }
    }
  }

  void automatic() {
    for (final group in net.groups.keys) {
      values['group:$group'] = 1;
    }
  }

  void restore() {
    for (final group in net.groups.entries) {
      values.remove('group:${group.key}');
      for (final host in group.value) {
        values.remove(host);
      }
    }
    values.remove(CatalogWeb.hlsRule);
  }

  Future<void> save(MobileLibrary library, {BtNetwork? bt}) async {
    final profile = library.profile;
    final routesChanged = changed;
    final beforeBt = profile.btNetwork;
    if (!routesChanged && (bt == null || bt == beforeBt)) return;
    final before = {...profile.networkRules};
    profile.btNetwork = bt ?? beforeBt;
    profile.networkRules
      ..clear()
      ..addAll(values);
    try {
      await profile.save();
    } catch (_) {
      profile.btNetwork = beforeBt;
      profile.networkRules
        ..clear()
        ..addAll(before);
      if (routesChanged) library.resetNetwork();
      rethrow;
    }
    if (!routesChanged) return;
    library.resetNetwork();
    if (Platform.isAndroid || Platform.isIOS) RustRelay.networkChanged();
  }
}

class _NetworkSettings extends StatefulWidget {
  const _NetworkSettings(this.library);
  final MobileLibrary library;

  @override
  State<_NetworkSettings> createState() => _NetworkSettingsState();
}

class _NetworkSettingsState extends State<_NetworkSettings> {
  static const labels = ['跟随系统', '自动择优', '直连'];
  CatalogWeb get net => widget.library.net;
  late final draft = MobileNetworkRules(net);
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
      await draft.save(widget.library, bt: bt);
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
        for (final (i, name) in labels.indexed)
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
        if (open)
          for (final host in hosts) _host(host, label),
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
                  const Hint('默认跟随系统。自动择优比较实际请求的响应时间。自动择优和直连都可能让站点看到你的直连出口 IP，且不会修改系统 VPN 或代理。'),
                  Wrap(
                    spacing: 8,
                    children: [
                      TextButton.icon(
                        onPressed: saving ? null : () => setState(draft.automatic),
                        icon: const Icon(Icons.bolt_rounded),
                        label: const Text('内置分组自动择优'),
                      ),
                      TextButton(
                        onPressed: saving ? null : () => setState(draft.restore),
                        child: const Text('恢复系统线路'),
                      ),
                    ],
                  ),
                  const Hint('快捷择优保留单站设置。手动选择分组会统一该组的域名。保存后可展开域名查看读数，直连测试只做解析、建连和 TLS 校验。'),
                  for (final entry in net.groups.entries) _group(entry.key, entry.value),
                  const Divider(height: 28),
                  Text('其他 HLS', style: headline(20)),
                  const SizedBox(height: 8),
                  _options(CatalogWeb.hlsRule),
                  const Hint('未列出的 HLS 清单和相关分片使用这条线路。BT 节点传输、外部播放器和翻译 API 不受影响。'),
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
              const Hint('尚未保存。新请求和重新打开的影片会使用新线路。'),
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
