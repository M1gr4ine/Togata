import 'package:flutter/foundation.dart' show mapEquals;
import 'package:material_ui/material_ui.dart';

import '../catalog/domain_rules.dart';
import '../catalog/protection.dart';
import '../source_updates.dart';
import 'settings_ui.dart';
import 'theme.dart';

Future<Map<String, DomainAction>?> editDomainRules(
  BuildContext context,
  NetworkPolicy policy, {
  required bool desktop,
  SourceUpdates? sourceUpdates,
}) {
  Widget page(BuildContext context) => sourceUpdates == null
      ? _DomainAccessEditor(policy, desktop)
      : ListenableBuilder(
          listenable: sourceUpdates,
          builder: (_, _) => _DomainAccessEditor(policy.withBlocklist(sourceUpdates.value), desktop),
        );
  if (desktop) return sideSheet<Map<String, DomainAction>>(context, page);
  return Navigator.of(context).push<Map<String, DomainAction>>(MaterialPageRoute(builder: page));
}

extension on DomainAction {
  String get label => switch (this) {
    DomainAction.block => '禁止访问',
    DomainAction.proxy => '仅系统代理',
    DomainAction.system => '跟随系统',
  };
}

Widget _domainField(
  TextEditingController controller, {
  required String label,
  bool autofocus = false,
  ValueChanged<String>? onChanged,
}) => TextField(
  controller: controller,
  autofocus: autofocus,
  keyboardType: TextInputType.url,
  textInputAction: TextInputAction.done,
  autocorrect: false,
  enableSuggestions: false,
  enableIMEPersonalizedLearning: false,
  // Preserve pasted newlines for validation. A single-line field silently removes them.
  minLines: 1,
  maxLines: 2,
  onChanged: onChanged,
  decoration: InputDecoration(labelText: label, hintText: 'cdn.example.org'),
);

class _DomainAccessEditor extends StatefulWidget {
  const _DomainAccessEditor(this.policy, this.desktop);
  final NetworkPolicy policy;
  final bool desktop;

  @override
  State<_DomainAccessEditor> createState() => _DomainAccessEditorState();
}

class _DomainAccessEditorState extends State<_DomainAccessEditor> {
  late final _draft = Map<String, DomainAction>.of(widget.policy.domains);
  final _preview = TextEditingController();
  MapEntry<String, DomainAction>? _lastDeleted;

  @override
  void dispose() {
    _preview.dispose();
    super.dispose();
  }

  Widget _previewResult(NetworkPolicy policy, String raw) {
    if (raw.isEmpty) return const SizedBox.shrink();
    try {
      final host = normalizeDomainPattern(raw);
      if (host.startsWith('*.')) return const Hint('请输入具体域名，不含 *。', warning: true);
      final action = policy.action(host);
      if (policy.blocklist.blocks(host)) return const Hint('来源拦截规则 · 禁止访问');
      if (policy.fixedProxy != null && action != DomainAction.block) {
        return Hint(action == null ? '仅使用固定代理' : '系统出口必须与固定代理一致');
      }
      if (action == null) return const Hint('未匹配自定义规则');
      final title = policy.isStrict && action == DomainAction.proxy ? '严格防护' : '草稿匹配结果';
      return Hint('$title · ${action.label}');
    } on FormatException catch (e) {
      return Hint(e.message, warning: true);
    }
  }

  Future<void> _openRuleDialog([String? editKey]) async {
    final result = await showDialog<({String key, DomainAction action})>(
      context: context,
      builder: (context) => _RuleEditorDialog(_draft, editKey, strict: widget.policy.isStrict),
    );
    if (!mounted || result == null) return;
    setState(() {
      if (editKey != null && editKey != result.key) _draft.remove(editKey);
      _draft[result.key] = result.action;
      _lastDeleted = null;
    });
  }

  Widget _ruleTile(NetworkPolicy policy, MapEntry<String, DomainAction> entry) {
    final effective = policy.action(entry.key)!;
    return SettingsRow(
      entry.key,
      value: entry.value.label,
      detail: switch (effective) {
        _ when policy.blocklist.blocks(entry.key) => '来源拦截规则已禁止访问',
        _ when effective == entry.value => '',
        DomainAction.proxy when policy.isStrict => '严格防护下按「${effective.label}」处理',
        _ => '与更严格的规则重叠，按「${effective.label}」处理',
      },
      onTap: () => _openRuleDialog(entry.key),
      trailing: IconButton(
        tooltip: '删除 ${entry.key}',
        icon: const Icon(Icons.delete_outline_rounded),
        onPressed: () => setState(() {
          _draft.remove(entry.key);
          _lastDeleted = entry;
        }),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    const title = '自定义网络规则';
    final policy = widget.policy.withDomains(_draft);
    final entries = policy.domains.entries.toList();
    final body = ListView.builder(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: widget.desktop
          ? const EdgeInsets.fromLTRB(30, 0, 30, 24)
          : const EdgeInsets.fromLTRB(16, 8, 16, 24),
      itemCount: entries.length + 1,
      itemBuilder: (context, index) {
        if (index > 0) return _ruleTile(policy, entries[index - 1]);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (policy.isStrict)
              const Hint('严格防护下，除禁止访问的域名外，其他域名只能通过系统代理访问。')
            else if (policy.fixedProxy != null)
              const Hint('要求跟随系统或仅使用系统代理时，系统出口必须与固定代理一致。来源拦截规则始终优先。')
            else
              const Hint('规则适用于所有防护模式。多条规则匹配时取最严，已有防护不会降低。'),
            const SizedBox(height: 10),
            _domainField(_preview, label: '本地匹配预览'),
            ValueListenableBuilder(
              valueListenable: _preview,
              builder: (_, value, _) => _previewResult(policy, value.text),
            ),
            const SizedBox(height: 12),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('规则 · ${entries.length}/$maxDomainRules', style: headline(18)),
                TextButton.icon(
                  icon: const Icon(Icons.add_rounded),
                  label: const Text('添加规则'),
                  onPressed: entries.length < maxDomainRules ? _openRuleDialog : null,
                ),
              ],
            ),
            if (entries.isEmpty)
              const Hint('尚未添加规则。可填写 example.org 或 *.example.org。')
            else
              const Hint('点按域名可修改规则。'),
          ],
        );
      },
    );
    final footer = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_lastDeleted case final deleted?)
          Row(
            children: [
              Expanded(child: Text('已删除 ${deleted.key}', maxLines: 1, overflow: TextOverflow.ellipsis)),
              TextButton(
                onPressed: () => setState(() {
                  _draft[deleted.key] = deleted.value;
                  _lastDeleted = null;
                }),
                child: const Text('撤销'),
              ),
            ],
          ),
        const Hint('返回后点「保存线路规则」生效。'),
        SettingsButton(
          '应用到草稿',
          onPressed: mapEquals(_draft, widget.policy.domains)
              ? null
              : () => Navigator.pop(context, Map<String, DomainAction>.unmodifiable(_draft)),
        ),
      ],
    );
    if (widget.desktop) return Panel(title, body: body, footer: footer);
    return Scaffold(
      appBar: AppBar(
        title: Text(title, style: headline(22)),
        backgroundColor: context.ground,
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 680), child: body),
        ),
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(16, 6, 16, 10),
        child: footer,
      ),
    );
  }
}

class _RuleEditorDialog extends StatefulWidget {
  const _RuleEditorDialog(this.draft, this.editKey, {required this.strict});
  final Map<String, DomainAction> draft;
  final String? editKey;
  final bool strict;

  @override
  State<_RuleEditorDialog> createState() => _RuleEditorDialogState();
}

class _RuleEditorDialogState extends State<_RuleEditorDialog> {
  late final _controller = TextEditingController(text: widget.editKey);
  late DomainAction _action = widget.draft[widget.editKey] ?? DomainAction.block;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final raw = _controller.text;
    String? normalized, error;
    if (raw.isNotEmpty) {
      try {
        final key = normalizeDomainPattern(raw);
        if (key != widget.editKey && widget.draft.containsKey(key)) {
          error = '这条规则已存在，请直接编辑原规则。';
        } else {
          normalized = key;
        }
      } on FormatException catch (e) {
        error = e.message;
      }
    }

    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: Text(widget.editKey == null ? '添加规则' : '编辑规则'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _domainField(
              _controller,
              label: '域名',
              autofocus: widget.editKey == null,
              onChanged: (_) => setState(() {}),
            ),
            if (error != null)
              Hint(error, warning: true)
            else if (normalized != null && raw != normalized)
              Hint('将使用 $normalized')
            else
              const Hint('*.example.org 匹配所有子域，不含 example.org 本身。'),
            for (final option in DomainAction.values.reversed)
              ListTile(
                contentPadding: EdgeInsets.zero,
                selected: _action == option,
                title: Text(option.label),
                subtitle: switch (option) {
                  DomainAction.block => null,
                  DomainAction.proxy => const Text('没有可用的系统代理时停止请求'),
                  DomainAction.system => Text(widget.strict ? '严格防护下仍需系统代理' : '由系统选线，可能直连'),
                },
                leading: Icon(_action == option ? Icons.radio_button_checked : Icons.radio_button_unchecked),
                onTap: () => setState(() => _action = option),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          onPressed: normalized == null
              ? null
              : () => Navigator.pop(context, (key: normalized!, action: _action)),
          child: Text(widget.editKey == null ? '添加' : '完成'),
        ),
      ],
    );
  }
}
