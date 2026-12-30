import 'dart:convert';
import 'dart:isolate';

import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../ui/settings_ui.dart';
import '../ui/theme.dart';
import 'imports.dart' show pickMobileText;
import 'library.dart';

List<SourceRule> mobileSourceRules(String data) {
  if (data.length > 4000000) throw const FormatException('片源配置过大。');
  // Imported sources must be ordinary public MacCMS APIs.
  final raw = jsonDecode(data);
  final rows = raw is JsonMap ? raw['sources'] ?? raw['sites'] : raw;
  if (rows is! List) throw const FormatException('请选择 JSON 片源配置。');
  final candidates = rows
      .take(200)
      .whereType<JsonMap>()
      .where((row) => row['kind'] == null || row['kind'] == 'vod');
  final rules = importRules(jsonEncode(candidates.toList()));
  return rules.where((rule) {
    if (rule.directoryOnly || RegExp(r'[\u202a-\u202e\u2066-\u2069]').hasMatch(rule.name)) return false;
    final uri = Uri.parse(rule.url);
    return !uri.queryParameters.keys.any(
      (key) => const {
        'key',
        'apikey',
        'token',
        'password',
        'secret',
        'authorization',
        'accesstoken',
      }.contains(key.toLowerCase().replaceAll(RegExp('[-_]'), '')),
    );
  }).toList();
}

Future<List<SourceRule>> _readRules(String data) => Isolate.run(() => mobileSourceRules(data));

/// Only explicit confirmation changes the selected providers; opening does no lookup.
Future<bool?> chooseMobileSources(
  BuildContext context,
  MobileLibrary library,
) => showModalBottomSheet<bool>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  backgroundColor: context.ground,
  builder: (_) => _SourceChoices(library),
);

class _SourceChoices extends StatefulWidget {
  const _SourceChoices(this.library);
  final MobileLibrary library;
  @override
  State<_SourceChoices> createState() => _SourceChoicesState();
}

class _SourceChoicesState extends State<_SourceChoices> {
  late final List<SourceRule> rules = widget.library.catalog.rules;
  late final List<SourceRule> custom = widget.library.profile.custom.toList();
  final pending = <String>{};
  late Set<String> selected = widget.library.enabled.toSet();
  bool saving = false;
  bool edited = false;
  String error = '';

  Future<void> edit([SourceRule? previous]) async {
    if (previous == null && custom.length >= siteLimit) {
      setState(() => error = '最多保存 40 个自定义片源，请先移除不用的站点。');
      return;
    }
    final rule = await Navigator.of(context).push<SourceRule>(
      MaterialPageRoute(
        builder: (_) => _EditSource(previous, {
          for (final row in [...rules, ...custom])
            if (row != previous) row.id,
        }),
      ),
    );
    if (rule == null || !mounted) return;
    setState(() {
      edited = true;
      error = '';
      if (previous == null) {
        custom.insert(0, rule);
        selected.add(rule.id);
      } else {
        custom[custom.indexOf(previous)] = rule;
        if (selected.remove(previous.id)) selected.add(rule.id);
        if (pending.remove(previous.id)) pending.add(rule.id);
      }
    });
  }

  Future<void> importConfig() async {
    setState(() {
      saving = true;
      error = '';
    });
    try {
      final text = await pickMobileText(widget.library, sources: true);
      if (text == null || !mounted) return;
      final parsed = await _readRules(text);
      if (!mounted) return;
      final known = {...rules, ...custom}.map((r) => r.id).toSet();
      final additions = parsed.where((rule) => known.add(rule.id)).toList();
      if (additions.isEmpty) {
        error = '没有新的可用片源。请检查站点是否重复，接口是否为公开的 HTTPS 地址。';
        return;
      }
      pending.addAll(additions.map((rule) => rule.id));
      custom.insertAll(0, additions);
      edited = true;
    } catch (_) {
      error = '请选择不超过 4 MB 的 UTF-8 JSON 片源配置。';
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  void remove(SourceRule rule) {
    setState(() {
      custom.remove(rule);
      selected.remove(rule.id);
      pending.remove(rule.id);
      edited = true;
      error = '';
    });
  }

  void check(String id, bool? value) {
    setState(() {
      if (value == true) {
        selected.add(id);
      } else {
        selected.remove(id);
      }
      error = '';
    });
  }

  void selectAll(bool value) {
    setState(() {
      selected = value ? {for (final rule in [...custom, ...rules]) rule.id} : {};
      error = '';
    });
  }

  Future<void> save() async {
    setState(() {
      saving = true;
      error = '';
    });
    try {
      if (edited) {
        final confirmed = custom.where((rule) => !pending.contains(rule.id) || selected.contains(rule.id));
        await widget.library.saveMobileSources(selected, confirmed.toList());
      } else {
        await widget.library.setSources(selected);
      }
      // The sheet can be dragged away before its exit animation disposes this state.
      if (mounted && ModalRoute.isCurrentOf(context) == true) Navigator.pop(context, true);
    } catch (e) {
      error = e is FormatException ? e.message : '保存失败，请检查可用空间后重试。';
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Widget _sourceRow(SourceRule rule, {bool managed = false}) => Row(
    key: ValueKey(rule.id),
    children: [
      Expanded(
        child: CheckboxListTile(
          controlAffinity: ListTileControlAffinity.leading,
          value: selected.contains(rule.id),
          title: Text(rule.name),
          subtitle: Text('${pending.contains(rule.id) ? '待导入 · ' : ''}${Uri.parse(rule.url).host}'),
          onChanged: saving ? null : (value) => check(rule.id, value),
        ),
      ),
      if (managed)
        PopupMenuButton<String>(
          tooltip: '管理${rule.name}',
          enabled: !saving,
          onSelected: (action) {
            if (action == 'edit') {
              edit(rule);
            } else {
              remove(rule);
            }
          },
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'edit', child: Text('编辑')),
            PopupMenuItem(value: 'delete', child: Text('删除')),
          ],
        ),
    ],
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !saving,
    child: FractionallySizedBox(
      heightFactor: .8,
      child: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text('选择片源', style: headline(22)),
                      TextButton(
                        onPressed: saving ? null : () => Navigator.pop(context),
                        child: const Text('取消'),
                      ),
                    ],
                  ),
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '已选 ${selected.length} / ${custom.length + rules.length}',
                        style: TextStyle(color: context.muted),
                      ),
                      Wrap(
                        children: [
                          TextButton(
                            onPressed: saving ? null : () => selectAll(true),
                            child: const Text('全选'),
                          ),
                          TextButton(
                            onPressed: saving ? null : () => selectAll(false),
                            child: const Text('清空'),
                          ),
                        ],
                      ),
                    ],
                  ),
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text('自定义片源', style: headline(18)),
                      Wrap(
                        children: [
                          TextButton(
                            onPressed: saving ? null : () => edit(),
                            child: const Text('新增片源'),
                          ),
                          TextButton(
                            onPressed: saving ? null : importConfig,
                            child: const Text('导入配置'),
                          ),
                        ],
                      ),
                    ],
                  ),
                  if (custom.isNotEmpty)
                    SettingsGroup(children: [for (final rule in custom) _sourceRow(rule, managed: true)]),
                  const Section('内置片源'),
                  SettingsGroup(children: [for (final rule in rules) _sourceRow(rule)]),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (error.isNotEmpty) Hint(error, warning: true),
                  SettingsButton('保存', onPressed: saving ? null : save),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _EditSource extends StatefulWidget {
  const _EditSource(this.previous, this.used);
  final SourceRule? previous;
  final Set<String> used;

  @override
  State<_EditSource> createState() => _EditSourceState();
}

class _EditSourceState extends State<_EditSource> {
  late final name = TextEditingController(text: widget.previous?.name);
  late final address = TextEditingController(text: widget.previous?.url);
  String error = '';

  @override
  void dispose() {
    name.dispose();
    address.dispose();
    super.dispose();
  }

  void submit() {
    SourceRule? rule;
    try {
      rule = mobileSourceRules(
        jsonEncode([
          {
            'name': name.text,
            'url': address.text,
            'featureOnly': widget.previous?.featureOnly == true,
          },
        ]),
      ).firstOrNull;
    } on FormatException {
      rule = null;
    }
    if (rule == null) {
      setState(() => error = '请填写名称和公开的 HTTPS 接口地址，请勿附带密钥。');
    } else if (widget.used.contains(rule.id)) {
      setState(() => error = '该地址已在片源列表里。');
    } else {
      Navigator.pop(context, rule);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(
        widget.previous == null ? '新增片源' : '编辑片源',
        style: headline(22),
      ),
    ),
    body: SafeArea(
      top: false,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              TextField(
                controller: name,
                maxLength: 50,
                decoration: const InputDecoration(labelText: '片源名称'),
              ),
              TextField(
                controller: address,
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(labelText: 'HTTPS API 地址'),
              ),
              if (error.isNotEmpty) Hint(error, warning: true),
              const SizedBox(height: 16),
              SettingsButton(
                widget.previous == null ? '添加并选择' : '完成',
                onPressed: submit,
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
