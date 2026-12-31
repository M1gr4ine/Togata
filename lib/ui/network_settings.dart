import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../catalog/network_rules.dart';
import '../catalog/protection.dart';
import '../catalog/web.dart';
import '../profile.dart';
import '../source_updates.dart';
import 'bt_network.dart';
import 'domain_rules.dart';
import 'network_exit.dart';
import 'protection_history.dart';
import 'protection_selector.dart';
import 'settings_ui.dart';
import 'source_blocklist.dart';
import 'theme.dart';

String networkSummary(CatalogWeb net, BtNetwork bt) {
  if (net.policy.fixedProxy != null) return '自定义 · 固定代理';
  final modes = {
    net.rules[CatalogWeb.hlsRule] ?? 0,
    for (final label in net.groups.keys) net.rules['group:$label'] ?? 0,
  };
  if (modes.length != 1 || net.groups.values.expand((hosts) => hosts).any(net.rules.containsKey)) {
    return '自定义';
  }
  if (bt != BtNetwork(autoPlayback: modes.single == 1)) return '自定义';
  return '自定义 · ${networkModeLabels[modes.single]}';
}

class NetworkSettings extends StatefulWidget {
  const NetworkSettings({
    required this.net,
    required this.profile,
    required this.desktop,
    required this.save,
    required this.sourceUpdates,
    this.changes,
    super.key,
  });
  final CatalogWeb net;
  final Profile profile;
  final bool desktop;
  final Listenable? changes;
  final SourceUpdates sourceUpdates;
  final Future<void> Function(NetworkRuleDraft, BtNetwork, NetworkPolicy) save;

  @override
  State<NetworkSettings> createState() => _NetworkSettingsState();
}

class _NetworkSettingsState extends State<NetworkSettings> {
  CatalogWeb get net => widget.net;
  final anchors = <String, GlobalKey>{};
  final shortcuts = FocusNode();
  Key? _anchor(String rule) => widget.desktop ? anchors.putIfAbsent(rule, GlobalKey.new) : null;
  late final draft = NetworkRuleDraft(net);
  late BtNetwork bt = widget.profile.btNetwork;
  late NetworkPolicy policy = widget.profile.networkPolicy;
  final testing = ValueNotifier<String?>(null);
  late final readings = Listenable.merge([widget.changes, testing]);
  final failures = <String, String>{};
  String? saveError;
  bool saving = false;
  bool get changed =>
      draft.changed ||
      bt != widget.profile.btNetwork ||
      !policy.samePreferences(widget.profile.networkPolicy);

  @override
  void dispose() {
    shortcuts.dispose();
    testing.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      saving = true;
      saveError = null;
    });
    try {
      await widget.save(draft, bt, policy);
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        saving = false;
        saveError = switch (e) {
          NetworkInUse() => e.toString(),
          _ => widget.desktop ? errorText(e) : '线路保存失败，请检查可用空间后重试。',
        };
      });
    }
  }

  Future<void> _test(String host) async {
    failures.remove(host);
    testing.value = host;
    try {
      await net.testDirect(host);
    } on TlsException {
      failures[host] = 'TLS 校验失败，未采用此地址。';
    } catch (e) {
      failures[host] = widget.desktop ? errorText(e) : '直连测试失败，请检查网络和域名解析。';
    } finally {
      if (mounted) testing.value = null;
    }
  }

  void _automatic() {
    setState(() {
      draft.automatic();
      bt = bt.copyWith(autoPlayback: true);
    });
  }

  Future<void> _restore() async {
    final restore = await _confirmChange(
      context,
      '恢复系统线路？',
      '将清除单站设置和固定直连，关闭 BT 播放择优。切网选项和 BT 进阶设置不变。',
      '恢复',
    );
    if (restore && mounted) {
      setState(() {
        draft.restore();
        bt = bt.copyWith(autoPlayback: false);
      });
    }
  }

  Future<void> _detail(String title, {List<String>? hosts}) async {
    Widget page(BuildContext context) => StatefulBuilder(
      builder: (context, update) {
        final refresh = hosts == null
            ? null
            : IconButton(
                tooltip: '刷新读数',
                onPressed: () => update(() {}),
                icon: const Icon(Icons.refresh_rounded),
              );
        final content = hosts == null
            ? ListView(
                padding: widget.desktop ? const EdgeInsets.fromLTRB(30, 0, 30, 24) : const EdgeInsets.all(16),
                children: [BtConnectionOptions(bt, (v) => update(() => bt = v))],
              )
            : ListenableBuilder(
                listenable: readings,
                builder: (context, _) => _group(context, update, title, hosts, refresh),
              );
        const note = Hint('返回「网络加速」后统一保存');
        if (widget.desktop) {
          return Panel(title, body: content, footer: changed ? note : null);
        }
        return Scaffold(
          appBar: AppBar(
            title: Text(title, style: headline(22)),
            backgroundColor: context.ground,
            actions: [?refresh],
          ),
          bottomNavigationBar: changed
              ? const SafeArea(top: false, minimum: EdgeInsets.symmetric(horizontal: 16), child: note)
              : null,
          body: SafeArea(
            top: false,
            child: Center(
              child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 680), child: content),
            ),
          ),
        );
      },
    );
    if (widget.desktop) {
      await sideSheet<void>(context, page);
      if (mounted) shortcuts.requestFocus();
    } else {
      await Navigator.of(context).push<void>(MaterialPageRoute(builder: page));
    }
    if (mounted) setState(() {});
  }

  Widget _group(BuildContext context, StateSetter update, String label, List<String> hosts, Widget? refresh) {
    final key = 'group:$label';
    final mode = draft.mode(key);
    final count = hosts.where(draft.values.containsKey).length;
    Future<void> select(int next) async {
      if (count > 0) {
        final replace = await _confirmChange(
          context,
          '统一使用「${networkModeLabels[next]}」？',
          '将清除「$label」中的 $count 项单站设置，所有域名都跟随分组。',
          '统一线路',
        );
        if (!replace || !context.mounted) return;
      }
      update(() => draft.select(key, next));
    }

    return ListView(
      padding: widget.desktop
          ? const EdgeInsets.fromLTRB(30, 0, 30, 24)
          : const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('分组线路', style: headline(18)),
            if (widget.desktop) ?refresh,
          ],
        ),
        const SizedBox(height: 10),
        SegmentedButton<int>(
          direction: MediaQuery.textScalerOf(context).scale(14) >= 18 ? Axis.vertical : Axis.horizontal,
          showSelectedIcon: false,
          style: _segmentStyle(context),
          segments: [
            for (final (i, name) in networkModeLabels.indexed) ButtonSegment(value: i, label: Text(name)),
          ],
          selected: {mode},
          onSelectionChanged: (modes) => select(modes.single),
        ),
        const SizedBox(height: 18),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('域名 · ${hosts.length}', style: headline(18)),
            if (count > 0) TextButton(onPressed: () => select(mode), child: Text('清除 $count 项单站设置')),
          ],
        ),
        const Hint('刷新只更新已有读数。保存自动择优或直连后，可测试域名解析、建连和 TLS 握手。'),
        for (final host in hosts) ...[const Divider(height: 16), _host(context, update, host, label)],
      ],
    );
  }

  Widget _host(BuildContext context, StateSetter update, String host, String group) {
    final mode = draft.values[host];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          key: _anchor(host),
          onTap: () => _chooseMode(context, update, host, host, group: group),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                Text(host, style: const TextStyle(fontWeight: FontWeight.w600)),
                Chip(
                  label: Text(mode == null ? '跟随分组' : networkModeLabels[mode]),
                  avatar: Icon(
                    Icons.expand_more_rounded,
                    size: 16,
                    color: mode == null ? context.muted : context.accent,
                  ),
                  side: BorderSide.none,
                  backgroundColor: mode == null ? context.panel : context.accent.withValues(alpha: .12),
                  labelStyle: TextStyle(color: mode == null ? context.muted : context.accent, fontSize: 13),
                ),
              ],
            ),
          ),
        ),
        Hint('已生效 · ${net.reading(host)}'),
        if (failures[host] case final message?) Hint(message, warning: true),
        if (policy.action(host) == null && net.canTestDirect(host) && draft.mode(host, group: group) != 0)
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton(
              onPressed: testing.value == null ? () => _test(host) : null,
              child: Text(testing.value == host ? '测试中…' : '测试直连'),
            ),
          ),
      ],
    );
  }

  Future<void> _chooseMode(
    BuildContext context,
    StateSetter update,
    String title,
    String key, {
    String? group,
  }) {
    final selected = group == null ? draft.mode(key) : draft.values[key];
    List<Widget> options(BuildContext sheet) {
      Widget option(int? mode, String name, String detail) => ListTile(
        key: ValueKey('$key/$mode'),
        title: Text(name),
        subtitle: Text(detail),
        selected: selected == mode,
        trailing: selected == mode ? const Icon(Icons.check_rounded) : null,
        onTap: () {
          update(() {
            if (mode == null) {
              draft.values.remove(key);
            } else {
              draft.select(key, mode);
            }
          });
          Navigator.pop(sheet);
        },
      );

      return [
        if (group == null)
          const Hint('仅用于未列出的 HTTPS 播放域名。', padding: EdgeInsets.symmetric(horizontal: 16))
        else
          option(null, '跟随分组', '$group · ${networkModeLabels[draft.mode('group:$group')]}'),
        option(0, networkModeLabels[0], '使用系统当前的网络线路'),
        option(
          1,
          networkModeLabels[1],
          group == null ? (widget.desktop ? '按分片下载速度选线' : '按分片下载速度选线，可预取下一段') : '在系统线路与可用直连之间择优',
        ),
        option(2, networkModeLabels[2], '直接连接站点，不使用系统代理'),
        const Hint(_ipNotice, padding: EdgeInsets.fromLTRB(16, 8, 16, 0)),
      ];
    }

    if (widget.desktop) {
      return anchoredPanel<void>(
        context,
        (sheet) => Panel.list(title, options(sheet)),
        anchor: anchors[key]!,
        width: 380,
      ).then((_) {
        if (mounted && group == null) shortcuts.requestFocus();
      });
    }
    return showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: context.panel,
      builder: (sheet) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Text(title, style: headline(21)),
              ),
              ...options(sheet),
            ],
          ),
        ),
      ),
    );
  }

  Widget _presets() => LayoutBuilder(
    builder: (context, constraints) {
      final wide = constraints.maxWidth >= 20 * MediaQuery.textScalerOf(context).scale(14);
      final width = wide ? (constraints.maxWidth - 10) / 2 : constraints.maxWidth;
      return Wrap(
        spacing: 10,
        runSpacing: 8,
        children: [
          for (final (title, icon, action) in [
            ('全部自动择优', Icons.bolt_rounded, _automatic),
            ('恢复系统线路', Icons.restart_alt_rounded, _restore),
          ])
            SizedBox(
              width: width,
              child: TextButton.icon(
                onPressed: saving ? null : action,
                icon: Icon(icon, size: 18),
                label: Text(title),
                style: TextButton.styleFrom(
                  backgroundColor: context.ink.withValues(alpha: .07),
                  minimumSize: const Size(0, 48),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                ),
              ),
            ),
        ],
      );
    },
  );

  ButtonStyle _segmentStyle(BuildContext context) => SegmentedButton.styleFrom(
    minimumSize: const Size(0, 48),
    padding: const EdgeInsets.symmetric(horizontal: 4),
    selectedBackgroundColor: context.ink,
    selectedForegroundColor: context.ground,
    side: BorderSide(color: context.line),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
  );

  Future<void> _editRules() async {
    final rules = await editDomainRules(
      context,
      policy,
      desktop: widget.desktop,
      sourceUpdates: widget.sourceUpdates,
    );
    if (!mounted) return;
    if (widget.desktop) shortcuts.requestFocus();
    if (rules != null) setState(() => policy = policy.withDomains(rules));
  }

  Widget _overview() {
    final active = BtConnectionOptions.enabledCount(bt);
    return ListView(
      padding: widget.desktop
          ? const EdgeInsets.fromLTRB(30, 0, 30, 16)
          : const EdgeInsets.fromLTRB(16, 8, 16, 16),
      children: [
        ProtectionSelector(
          value: policy.mode,
          fixedProxy: policy.fixedProxy != null,
          onChanged: saving ? null : (mode) => setState(() => policy = policy.withMode(mode)),
        ),
        if (!policy.fixedRouting) ...[
          _presets(),
          if (draft.values.containsValue(2) ||
              net.groups.values.expand((hosts) => hosts).any(draft.values.containsKey))
            const Hint('全部自动择优会保留固定直连和单站设置。'),
          const Section('播放'),
          SettingsGroup(
            children: [
              SettingsRow(
                '普通 HLS 播放',
                key: _anchor(CatalogWeb.hlsRule),
                value: networkModeLabels[draft.mode(CatalogWeb.hlsRule)],
                onTap: saving ? null : () => _chooseMode(context, setState, '普通 HLS 播放', CatalogWeb.hlsRule),
              ),
              SettingsSwitch(
                'BT 播放择优',
                detail: 'V1 磁力提前找节点，卡顿时优先重连',
                value: bt.autoPlayback,
                onChanged: saving ? null : (v) => setState(() => bt = bt.copyWith(autoPlayback: v)),
              ),
            ],
          ),
          const Section('目录与资源'),
          SettingsGroup(
            children: [
              for (final group in net.groups.entries)
                SettingsRow(
                  group.key,
                  value: networkModeLabels[draft.mode('group:${group.key}')],
                  onTap: saving ? null : () => _detail(group.key, hosts: group.value),
                  detail: switch (group.value.where(draft.values.containsKey).length) {
                    0 => '',
                    final count => '$count 项单站设置',
                  },
                ),
            ],
          ),
          const SizedBox(height: 16),
          SettingsGroup(
            children: [
              SettingsSwitch(
                '切网后继续 BT 传输',
                detail: '默认关闭。开启后可在新网络上继续连接，其他节点能看到新的出口 IP。仅对新传输生效。',
                value: bt.allowNetworkChange,
                onChanged: saving ? null : (v) => setState(() => bt = bt.copyWith(allowNetworkChange: v)),
              ),
              SettingsRow(
                'BT 进阶设置',
                value: active == 0 ? '全部关闭' : '已开启 $active 项',
                onTap: saving ? null : () => _detail('BT 进阶设置'),
              ),
            ],
          ),
        ],
        if (!policy.protected)
          NetworkExitEditor(
            proxy: policy.proxy,
            onChanged: saving ? null : (value) => setState(() => policy = policy.withProxy(value)),
          )
        else if (policy.proxy != null)
          const Hint('固定代理仅在自定义模式生效。'),
        const Section('防护管理'),
        SettingsGroup(
          children: [
            SettingsRow(
              '自定义网络规则',
              value: policy.domains.isEmpty ? '未添加' : '${policy.domains.length} 条',
              detail: policy.isStrict
                  ? '严格防护下，未禁止的域名也只能使用系统代理。'
                  : policy.fixedProxy != null
                  ? '要求跟随系统或仅使用系统代理时，系统出口必须与固定代理一致。'
                  : '适用于所有模式。可禁止访问、仅用系统代理或跟随系统。',
              onTap: saving ? null : _editRules,
            ),
            SettingsRow(
              '本地防护记录',
              detail: '只保留拦截原因、时间和次数，可以清空或关闭。',
              onTap: saving
                  ? null
                  : () async {
                      await showProtectionHistory(
                        context,
                        widget.profile.protectionLog,
                        desktop: widget.desktop,
                      );
                      if (mounted && widget.desktop) shortcuts.requestFocus();
                    },
            ),
          ],
        ),
        const SizedBox(height: 12),
        ListenableBuilder(
          listenable: widget.sourceUpdates,
          builder: (context, _) => SourceBlocklistSection(
            value: widget.sourceUpdates.value,
            onCheck: widget.sourceUpdates.check,
            onAutoUpdate: widget.sourceUpdates.setAutomatic,
            pendingChanges: changed || saving,
          ),
        ),
      ],
    );
  }

  bool get canSave => changed && !saving && testing.value == null;

  Widget _footer() {
    return SafeArea(
      top: false,
      minimum: widget.desktop ? EdgeInsets.zero : const EdgeInsets.fromLTRB(16, 6, 16, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (saveError != null)
            Hint(saveError!, warning: true)
          else if (testing.value != null)
            const Hint('正在测试直连，完成后可保存。')
          else if (!policy.fixedRouting && draft.values.values.any((mode) => mode != 0))
            const Hint(_ipNotice)
          else if (changed)
            const Hint('保存后仅对新请求和新连接生效'),
          SizedBox(
            width: 648,
            child: SettingsButton(saving ? '正在保存…' : '保存线路规则', onPressed: canSave ? _save : null),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final footer = ListenableBuilder(listenable: readings, builder: (context, _) => _footer());
    final pending = changed && !saving ? const Hint('尚未保存', padding: EdgeInsets.only(right: 16)) : null;
    return PopScope(
      canPop: !saving,
      child: widget.desktop
          ? CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.keyS, control: true): () {
                  if (canSave) _save();
                },
                const SingleActivator(LogicalKeyboardKey.keyS, meta: true): () {
                  if (canSave) _save();
                },
              },
              child: Focus(
                focusNode: shortcuts,
                autofocus: true,
                child: Panel(
                  '网络加速',
                  body: _overview(),
                  footer: footer,
                  onBack: () => Navigator.maybePop(context),
                ),
              ),
            )
          : Scaffold(
              appBar: AppBar(
                title: Text('网络加速', style: headline(24)),
                backgroundColor: context.ground,
                actions: [?pending],
              ),
              body: SafeArea(
                top: false,
                child: Center(
                  child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 680), child: _overview()),
                ),
              ),
              bottomNavigationBar: footer,
            ),
    );
  }
}

const _ipNotice = '自动择优和直连可能暴露你的直连出口 IP';

Future<bool> _confirmChange(BuildContext context, String title, String detail, String action) async =>
    await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(detail),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: Text(action)),
        ],
      ),
    ) ==
    true;
