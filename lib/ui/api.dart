import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../player/translation.dart';
import 'theme.dart';

Future<void> showApiSettings(BuildContext context, Vault vault) {
  vault.load();
  return centeredPanel<void>(context, (ctx) => _ApiList(vault), width: 794, maxHeight: 540, hideOnPush: true);
}

class _ApiList extends StatefulWidget {
  const _ApiList(this.vault);
  final Vault vault;
  @override
  State<_ApiList> createState() => _ApiListState();
}

class _ApiListState extends State<_ApiList> {
  Vault get vault => widget.vault;
  String term = '', error = '';
  bool saving = false;

  Future<void> _store(List<ApiProfile> profiles, String selected) async {
    setState(() => saving = true);
    try {
      await vault.save(profiles, selected);
      error = '';
    } catch (e) {
      error = errorText(e);
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<void> _edit([ApiProfile? item]) async {
    final saved = await centeredPanel<ApiProfile>(
      context,
      (ctx) => _ApiEditor(item),
      width: 526,
      maxHeight: 718,
    );
    if (!mounted || saved == null) return;
    await _store([saved, ...vault.profiles.where((p) => p.id != saved.id)], saved.id);
  }

  Future<void> _remove(ApiProfile item) async {
    if (!await confirm(context, '删除「${item.name}」？', '删除保存在这台电脑上的配置和密钥。', '删除') || !mounted) return;
    await _store(
      vault.profiles.where((p) => p.id != item.id).toList(),
      item.id == vault.currentId ? '' : vault.currentId,
    );
  }

  @override
  Widget build(BuildContext context) => Panel.list(
    '字幕翻译 API',
    [
      Hint(
        Platform.isMacOS
            ? '翻译配置在本机加密保存，加密密钥由 macOS 钥匙串保管。未启用 API 时显示原字幕。'
            : '密钥由当前 Windows 账户加密保存在本机。未启用 API 时显示原字幕。',
      ),
      if (vault.profiles.isNotEmpty)
        TextField(
          onChanged: (input) => setState(() => term = input.toLowerCase().trim()),
          decoration: const InputDecoration(hintText: '搜索名称、供应商或模型', prefixIcon: Icon(Icons.search_rounded)),
        ),
      Section('配置 · ${vault.profiles.length} / 20'),
      if (vault.profiles.isEmpty) const Hint('还没有配置。可以先选服务商和模型，浏览预设不会联网。'),
      for (final item in vault.profiles.where(
        (item) => [item.name, item.vendor, item.model].any((s) => s.toLowerCase().contains(term)),
      ))
        Column(
          children: [
            ActionRow(
              item.name,
              detail: sentence([item.enabled ? '已启用' : '未启用', item.vendor, item.model, item.mask]),
              chosen: item.id == vault.currentId,
              onTap: () => _edit(item),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (item.id == vault.currentId)
                  const Hint('默认配置')
                else
                  TextButton(
                    onPressed: saving ? null : () => _store(vault.profiles, item.id),
                    child: const Text('设为默认'),
                  ),
                TextButton(onPressed: saving ? null : () => _edit(item), child: const Text('编辑')),
                TextButton(onPressed: saving ? null : () => _remove(item), child: const Text('删除')),
              ],
            ),
          ],
        ),
      if (error.isNotEmpty) Hint(error, warning: true),
    ],
    footer: FilledButton(
      onPressed: saving || vault.profiles.length >= 20 ? null : _edit,
      child: const Text('新建配置'),
    ),
  );
}

class _ApiEditor extends StatefulWidget {
  const _ApiEditor(this.entry);
  final ApiProfile? entry;
  @override
  State<_ApiEditor> createState() => _ApiEditorState();
}

class _ApiEditorState extends State<_ApiEditor> {
  late final TextEditingController name, address, model;
  final secret = TextEditingController();
  final _providerAnchor = GlobalKey(), _modelAnchor = GlobalKey();
  bool busy = false, enabled = false, failed = false;
  String result = '';
  List<String> fetched = [];
  CaptionService? task;
  Provider? preset;

  @override
  void initState() {
    super.initState();
    final profile = widget.entry;
    preset = profile == null ? providers.first : profile.preset;
    enabled = profile?.enabled ?? false;
    name = TextEditingController(text: profile?.name ?? '');
    address = TextEditingController(text: profile?.endpoint ?? preset!.endpoint);
    model = TextEditingController(text: profile?.model ?? preset!.models.first);
  }

  @override
  void dispose() {
    task?.close();
    for (final field in [name, address, model, secret]) field.dispose();
    super.dispose();
  }

  ApiProfile _value({bool discovering = false}) {
    final old = widget.entry;
    final endpoint = address.text.trim();
    final same = old != null && serviceAddress(endpoint) == old.address;
    final key = secret.text.isNotEmpty
        ? secret.text
        : same
        ? old.key
        : '';
    if (key.isEmpty) throw const FormatException('请填写 API 密钥。更换服务地址后需重新输入。');
    final label = name.text.trim();
    return ApiProfile(
      id: old?.id,
      name: label.isNotEmpty ? label : preset?.name ?? serviceAddress(endpoint).host,
      endpoint: endpoint,
      model: discovering ? 'list-models' : model.text.trim(),
      key: key,
      enabled: enabled,
    );
  }

  Future<void> _provider() async {
    final choice = await anchoredPanel<String>(
      context,
      (ctx) => Panel.list('模型供应商', [
        for (final item in providers)
          ActionRow(
            item.name,
            detail: Uri.parse(item.endpoint).host,
            chosen: item == preset,
            onTap: () => Navigator.pop(ctx, item.name),
          ),
        ActionRow(
          '自定义地址',
          detail: 'OpenAI 兼容接口',
          chosen: preset == null,
          onTap: () => Navigator.pop(ctx, ''),
        ),
      ]),
      anchor: _providerAnchor,
      width: 430,
      maxHeight: 320,
    );
    if (choice == null || !mounted) return;
    setState(() {
      final selected = providers.where((p) => p.name == choice).firstOrNull;
      if (selected != preset) secret.clear();
      preset = selected;
      address.text = selected?.endpoint ?? '';
      model.text = selected?.models.first ?? '';
      fetched = [];
      result = '';
    });
  }

  Future<void> _models() async {
    final models = {...fetched, ...?preset?.models};
    String filter = '';
    final selected = await anchoredPanel<String>(
      context,
      (ctx) => StatefulBuilder(
        builder: (ctx, set) {
          final visible = models.where((s) => s.toLowerCase().contains(filter)).take(200).toList();
          return Panel(
            '选择模型',
            header: Padding(
              padding: const EdgeInsets.fromLTRB(28, 0, 28, 12),
              child: TextField(
                onChanged: (term) => set(() => filter = term.trim().toLowerCase()),
                decoration: const InputDecoration(hintText: '筛选模型 ID'),
              ),
            ),
            body: ListView.builder(
              shrinkWrap: true,
              padding: const EdgeInsets.symmetric(horizontal: 28),
              itemCount: visible.length,
              itemBuilder: (ctx, i) => ActionRow(
                visible[i],
                chosen: model.text == visible[i],
                onTap: () => Navigator.pop(ctx, visible[i]),
              ),
            ),
            footer: TextButton(onPressed: () => Navigator.pop(ctx, ''), child: const Text('自定义模型…')),
          );
        },
      ),
      anchor: _modelAnchor,
      width: 430,
      maxHeight: 350,
    );
    if (selected != null && mounted) setState(() => model.text = selected);
  }

  Future<void> _request(bool discovery) async {
    setState(() {
      busy = true;
      failed = false;
      result = discovery ? '正在获取模型…' : '正在翻译示例台词…';
    });
    try {
      final service = task = CaptionService(_value(discovering: discovery));
      if (discovery) {
        fetched = await service.models();
        result = '获取到 ${fetched.length} 个模型。';
        if (mounted) await _models();
      } else {
        final response = await service.translate(['What time does the movie start?']);
        result = '连接成功：${response.single}';
      }
    } catch (e) {
      failed = true;
      result = e is FormatException
          ? e.message
          : e is ArgumentError
          ? '请检查配置内容。'
          : '翻译服务请求失败：${errorText(e)}';
    } finally {
      task?.close();
      task = null;
      if (mounted) setState(() => busy = false);
    }
  }

  void _save() {
    try {
      Navigator.pop(context, _value());
    } on FormatException catch (e) {
      setState(() {
        failed = true;
        result = e.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) => Panel.list(widget.entry == null ? '新建配置' : '编辑配置', [
    TextField(
      controller: name,
      decoration: const InputDecoration(labelText: '名称', hintText: '例如：电影字幕'),
    ),
    const SizedBox(height: 16),
    ActionRow(preset?.name ?? '自定义地址', key: _providerAnchor, detail: '模型供应商', onTap: busy ? null : _provider),
    const SizedBox(height: 12),
    TextField(
      controller: address,
      enabled: !busy && preset == null,
      keyboardType: TextInputType.url,
      decoration: const InputDecoration(labelText: '服务地址', hintText: 'https://…/v1'),
      onChanged: (_) {
        fetched = [];
        secret.clear();
      },
    ),
    const SizedBox(height: 14),
    TextField(
      controller: model,
      decoration: InputDecoration(
        labelText: '模型 ID',
        suffixIcon: IconButton(
          key: _modelAnchor,
          onPressed: busy ? null : _models,
          tooltip: '选择模型',
          icon: const Icon(Icons.expand_more),
        ),
      ),
    ),
    const SizedBox(height: 14),
    TextField(
      controller: secret,
      enabled: !busy,
      obscureText: true,
      enableSuggestions: false,
      autocorrect: false,
      decoration: InputDecoration(
        labelText: 'API 密钥',
        hintText: widget.entry == null ? '粘贴密钥' : '留空沿用原地址的 ${widget.entry!.mask}',
      ),
    ),
    Row(
      children: [
        TextButton(onPressed: busy ? null : () => _request(true), child: const Text('获取模型')),
        TextButton(onPressed: busy ? null : () => _request(false), child: const Text('测试连接')),
      ],
    ),
    if (result.isNotEmpty) Hint(result, warning: failed),
    const Hint('测试连接会发送一句示例台词，服务商可能计费。获取模型只查询列表。'),
    Toggle('对文字字幕使用 API 翻译', enabled, (on) => setState(() => enabled = on)),
    const Hint('开启后，无中文字幕时可用默认配置自动预译。只发送当前进度附近的文本，不发送音视频、影片地址或整份字幕。服务商可能计费。'),
  ], footer: FilledButton(onPressed: busy ? null : _save, child: const Text('保存并设为默认')));
}
