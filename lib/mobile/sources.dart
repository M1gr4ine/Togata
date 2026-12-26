import 'dart:convert';
import 'dart:isolate';

import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import 'imports.dart' show pickMobileText;
import 'library.dart';

List<SourceRule> mobileSourceRules(String data) {
  if (data.length > 4000000) throw const FormatException('片源配置过大。');
  // Imported stations must be ordinary public MacCMS APIs. A bundled
  // directory or an executable plugin cannot be installed from a config.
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
Future<void> chooseMobileSources(BuildContext context, MobileLibrary library) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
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
  late Set<String> selected = {
    ...widget.library.enabled,
    if (widget.library.profile.online &&
        widget.library.profile.selectedSites != null &&
        widget.library.profile.useArchive)
      archiveProviderId,
  };
  bool saving = false;
  bool edited = false;
  String error = '';

  Future<void> edit([SourceRule? previous]) async {
    if (previous == null && custom.length >= siteLimit) {
      setState(() => error = '最多保存 40 个自定义片源，请先移除不用的站点。');
      return;
    }
    final rule = await showDialog<SourceRule>(
      context: context,
      builder: (_) => _EditSource(previous, {
        for (final row in [...rules, ...custom])
          if (row != previous) row.id,
      }),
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
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted)
        setState(() {
          saving = false;
          error = e is FormatException ? e.message : '保存失败，请检查可用空间后重试。';
        });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !saving,
    child: SizedBox(
      height: MediaQuery.sizeOf(context).height * .8,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 12, 4),
            child: Row(
              children: [
                const Expanded(
                  child: Text('选择片源', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                ),
                TextButton(onPressed: saving ? null : () => Navigator.pop(context), child: const Text('取消')),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              children: [
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 20),
                  child: Text('保存后会向勾选的普通站点请求最新片目。查找未编目影片的线路时会发送片名，已编目影片会发送编号。新增、编辑和删除都在保存后生效。'),
                ),
                Wrap(
                  children: [
                    TextButton(
                      onPressed: saving
                          ? null
                          : () => setState(() => selected = widget.library.catalog.recommended.toSet()),
                      child: const Text('推荐'),
                    ),
                    TextButton(
                      onPressed: saving ? null : () => setState(selected.clear),
                      child: const Text('清空'),
                    ),
                    TextButton(onPressed: saving ? null : () => edit(), child: const Text('新增片源')),
                    TextButton(onPressed: saving ? null : importConfig, child: const Text('导入配置')),
                  ],
                ),
                if (pending.isNotEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 20, vertical: 6),
                    child: Text('请核对站名和域名。只导入已勾选的新站点，每次最多读取 40 个有效片源。'),
                  ),
                for (final rule in custom)
                  CheckboxListTile(
                    controlAffinity: ListTileControlAffinity.leading,
                    value: selected.contains(rule.id),
                    title: Text(rule.name),
                    subtitle: Text(
                      '${pending.contains(rule.id) ? '待导入' : '自定义'} · ${Uri.parse(rule.url).host}',
                    ),
                    onChanged: saving ? null : (value) => check(rule.id, value),
                    secondary: PopupMenuButton<String>(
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
                  ),
                for (final rule in rules)
                  CheckboxListTile(
                    value: selected.contains(rule.id),
                    title: Text(rule.name),
                    subtitle: Text(
                      rule.isStation ? '外网片库 · ${Uri.parse(rule.url).host}' : Uri.parse(rule.url).host,
                    ),
                    onChanged: saving ? null : (value) => check(rule.id, value),
                  ),
                CheckboxListTile(
                  value: selected.contains(archiveProviderId),
                  title: const Text('互联网档案馆'),
                  onChanged: saving ? null : (value) => check(archiveProviderId, value),
                ),
              ],
            ),
          ),
          if (error.isNotEmpty) Padding(padding: const EdgeInsets.all(12), child: Text(error)),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
            child: FilledButton(onPressed: saving ? null : save, child: const Text('保存')),
          ),
        ],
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
          {'name': name.text, 'url': address.text, 'featureOnly': widget.previous?.featureOnly == true},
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
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.previous == null ? '新增片源' : '编辑片源'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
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
        const SizedBox(height: 12),
        const Text('支持公开的苹果 CMS 视频接口。请勿填写密钥或口令。'),
        if (error.isNotEmpty) Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
      ],
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      FilledButton(onPressed: submit, child: Text(widget.previous == null ? '添加并选择' : '完成')),
    ],
  );
}
