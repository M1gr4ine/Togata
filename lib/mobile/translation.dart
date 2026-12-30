import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../environment.dart';
import '../player/caption_project.dart';
import '../player/captions.dart' show CaptionLines, automaticText, captionLines, captionRank;
import '../player/engine.dart' show MediaTrack;
import '../player/subtitles.dart';
import '../player/translation.dart';
import '../profile.dart' show atomicWrite;
import '../ui/settings_ui.dart';
import '../ui/theme.dart';
import 'library.dart';

part 'subtitle_session.dart';

typedef MobileCue = TimedCaption;

List<MobileCue> parseMobileCaptions(String input) => parseCaptions(input);

/// Encrypted, app-private API profiles. No key is written as plaintext.
class MobileTranslationStore {
  static const maxProfiles = 20;

  MobileTranslationStore(this.paths, {MethodChannel? channel})
    : channel = channel ?? const MethodChannel('app.togata.next/secrets');
  final Paths paths;
  String get _file => Platform.isIOS ? p.join(paths.profile, 'device', 'translation-api.dat') : paths.secrets;
  final MethodChannel channel;
  List<ApiProfile> profiles = [];
  String currentId = '';
  ApiProfile? get current => profiles.where((item) => item.id == currentId).firstOrNull;

  Future<void> load() async {
    final file = File(_file);
    if (!await file.exists()) {
      profiles = [];
      currentId = '';
      return;
    }
    if (await file.length() > 1024 * 1024) throw const FormatException('翻译配置过大。');
    final encrypted = await file.readAsBytes();
    final plain = await channel.invokeMethod<Uint8List>('decrypt', encrypted);
    if (plain == null) throw const FormatException('无法解密翻译配置。');
    try {
      final data = jsonDecode(utf8.decode(plain));
      if (data is! Map<String, dynamic> ||
          data['Version'] != 2 ||
          data['Profiles'] is! List ||
          data['CurrentId'] is! String) {
        throw const FormatException('翻译配置格式无效。');
      }
      final entries = (data['Profiles'] as List).map((row) {
        if (row is! Map<String, dynamic> || row['Id'] is! String) throw const FormatException('翻译配置格式无效。');
        return ApiProfile.fromJson(row);
      }).toList();
      _validate(entries, data['CurrentId'] as String);
      profiles = entries;
      currentId = data['CurrentId'] as String;
    } finally {
      // Android can deliver a read-only platform message. Wiping a writable
      // buffer is best effort and must not turn a successful read into an error.
      try {
        plain.fillRange(0, plain.length, 0);
      } on UnsupportedError {
        // The engine owns this read-only buffer.
      }
    }
  }

  static void _validate(List<ApiProfile> entries, String selected) {
    if (entries.length > maxProfiles ||
        entries.map((e) => e.id).toSet().length != entries.length ||
        entries.map((e) => e.name.toLowerCase()).toSet().length != entries.length ||
        selected.isNotEmpty && !entries.any((e) => e.id == selected)) {
      throw const FormatException('配置名称、编号或当前项无效（最多 20 项）。');
    }
  }

  Future<void> save(List<ApiProfile> entries, String selected) async {
    _validate(entries, selected);
    final plain = Uint8List.fromList(
      utf8.encode(jsonEncode({'Version': 2, 'Profiles': entries, 'CurrentId': selected})),
    );
    try {
      final encrypted = await channel.invokeMethod<Uint8List>('encrypt', plain);
      if (encrypted == null || encrypted.isEmpty) throw const FormatException('无法加密翻译配置。');
      await atomicWrite(_file, encrypted);
      profiles = List.of(entries);
      currentId = selected;
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }
}

class MobileTranslationSettings extends StatefulWidget {
  const MobileTranslationSettings(this.library, {super.key});
  final MobileLibrary library;
  @override
  State<MobileTranslationSettings> createState() => _MobileTranslationSettingsState();
}

class _MobileTranslationSettingsState extends State<MobileTranslationSettings> {
  late final store = MobileTranslationStore(widget.library.paths);
  bool loading = true, saving = false, readFailed = false;
  String error = '';
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (!loading) setState(() => loading = true);
    try {
      await store.load();
      readFailed = false;
      error = '';
    } catch (_) {
      readFailed = true;
      error = '暂时无法读取加密配置。已保留原文件，请重试。';
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _save(List<ApiProfile> entries, String selected) async {
    if (saving || readFailed) return;
    setState(() {
      saving = true;
      error = '';
    });
    try {
      await store.save(entries, selected);
    } catch (_) {
      error = '保存失败，请检查配置并重试。';
    }
    if (mounted) setState(() => saving = false);
  }

  Future<void> _edit([ApiProfile? item]) async {
    if (loading || saving || readFailed || (item == null && !_canAdd)) return;
    final names = {
      for (final profile in store.profiles)
        if (profile.id != item?.id) profile.name.toLowerCase(),
    };
    final result = await Navigator.of(context)
        .push<ApiProfile>(MaterialPageRoute(builder: (_) => _ApiEditor(item, names)));
    if (!mounted || result == null) return;
    await _save([
      for (final old in store.profiles) old.id == result.id ? result : old,
      if (item == null) result,
    ], store.currentId.isEmpty ? result.id : store.currentId);
  }

  bool get _canAdd =>
      !loading && !saving && !readFailed && store.profiles.length < MobileTranslationStore.maxProfiles;

  Future<void> _manage(ApiProfile item, String action) async {
    switch (action) {
      case 'select':
        await _save(store.profiles, item.id);
      case 'toggle':
        if (!item.enabled && item.key.isEmpty) {
          setState(() => error = '请先编辑配置并填写 API 密钥。');
          return;
        }
        final changed = ApiProfile(
          name: item.name,
          endpoint: item.endpoint,
          model: item.model,
          key: item.key,
          id: item.id,
          enabled: !item.enabled,
        );
        await _save([
          for (final old in store.profiles) old.id == item.id ? changed : old,
        ], store.currentId.isEmpty ? item.id : store.currentId);
      case 'delete':
        final yes = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            scrollable: true,
            title: const Text('删除此 API 配置？'),
            content: Text(item.name),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
              TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('删除')),
            ],
          ),
        );
        if (yes == true && mounted) {
          await _save(
            store.profiles.where((entry) => entry.id != item.id).toList(),
            store.currentId == item.id ? '' : store.currentId,
          );
        }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text('字幕翻译 API', style: headline(22)),
      backgroundColor: context.ground,
    ),
    body: loading
        ? const Center(child: CircularProgressIndicator())
        : SafeArea(
            top: false,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              children: [
                SettingsGroup(
                  children: [
                    SettingsSwitch(
                      '播放时自动预译',
                      detail: '使用当前启用的 API 预译文字字幕',
                      value: widget.library.profile.translateCaptions,
                      onChanged: saving
                          ? null
                          : (value) async {
                              final previous = widget.library.profile.translateCaptions;
                              setState(() => widget.library.profile.translateCaptions = value);
                              try {
                                await widget.library.profile.save();
                              } catch (_) {
                                if (!mounted) return;
                                setState(() {
                                  widget.library.profile.translateCaptions = previous;
                                  error = '保存字幕设置失败。';
                                });
                              }
                            },
                    ),
                  ],
                ),
                const Section('API 配置'),
                if (error.isNotEmpty) Hint(error, warning: true),
                if (readFailed)
                  OutlinedButton.icon(
                    onPressed: _load,
                    icon: const Icon(Icons.refresh),
                    label: const Text('重试读取'),
                  )
                else if (store.profiles.isEmpty)
                  const Hint('尚未配置 API')
                else
                  SettingsGroup(
                    children: [
                      for (final item in store.profiles)
                        ListTile(
                          minTileHeight: 56,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                          title: Text(item.name),
                          subtitle: Text(
                            [
                              if (item.id == store.currentId) '当前',
                              item.enabled ? '已启用' : '已停用',
                              if (item.name != item.vendor) item.vendor,
                              item.model,
                            ].join(' · '),
                          ),
                          selected: item.id == store.currentId,
                          onTap: saving || readFailed ? null : () => _edit(item),
                          trailing: PopupMenuButton<String>(
                            tooltip: '管理 ${item.name}',
                            enabled: !saving && !readFailed,
                            onSelected: (action) => _manage(item, action),
                            itemBuilder: (_) => [
                              if (item.id != store.currentId)
                                const PopupMenuItem(value: 'select', child: Text('设为当前')),
                              PopupMenuItem(value: 'toggle', child: Text(item.enabled ? '停用' : '启用')),
                              const PopupMenuItem(value: 'delete', child: Text('删除')),
                            ],
                          ),
                        ),
                    ],
                  ),
                const SizedBox(height: 12),
                SettingsButton(
                  store.profiles.length >= MobileTranslationStore.maxProfiles
                      ? '已达到 ${MobileTranslationStore.maxProfiles} 个配置上限'
                      : '添加 API 配置',
                  onPressed: _canAdd ? () => _edit() : null,
                ),
              ],
            ),
          ),
  );
}

class _ApiEditor extends StatefulWidget {
  const _ApiEditor(this.item, this.reservedNames);
  final ApiProfile? item;
  final Set<String> reservedNames;
  @override
  State<_ApiEditor> createState() => _ApiEditorState();
}

class _ApiEditorState extends State<_ApiEditor> {
  String _suggestName(Provider? provider) {
    if (provider == null) return '';
    final base = provider.name;
    var suggestion = base;
    for (var n = 2; widget.reservedNames.contains(suggestion.toLowerCase()); n++) {
      suggestion = '$base $n';
    }
    return suggestion;
  }

  late final name = TextEditingController(text: widget.item?.name ?? _suggestName(providers.first));
  late final endpoint = TextEditingController(text: widget.item?.endpoint ?? providers.first.endpoint);
  late final model = TextEditingController(text: widget.item?.model ?? providers.first.models.first);
  final modelFocus = FocusNode();
  final keyInput = TextEditingController();
  late bool enabled = widget.item?.enabled ?? false;
  bool hideKey = true;
  String error = '', message = '';
  List<String> fetched = const [];
  CaptionService? request;
  bool get busy => request != null;

  Uri? get _address {
    try {
      return serviceAddress(endpoint.text.trim());
    } on FormatException {
      return null;
    }
  }

  int get _presetIndex {
    final address = _address;
    return address == null ? -1 : providers.indexWhere((p) => serviceAddress(p.endpoint) == address);
  }

  Provider? get _preset {
    final index = _presetIndex;
    return index < 0 ? null : providers[index];
  }

  void _chooseProvider(int? index) {
    if (index == null) return;
    final next = index < 0 ? null : providers[index];
    final current = _preset;
    if (current == next) return;
    setState(() {
      if (name.text.trim().isEmpty || name.text == _suggestName(current)) name.text = _suggestName(next);
      endpoint.text = next?.endpoint ?? '';
      model.text = next?.models.first ?? '';
      keyInput.clear();
      hideKey = true;
      fetched = const [];
      message = error = '';
    });
  }

  Future<void> _chooseModel() async {
    FocusScope.of(context).unfocus();
    final preset = _preset;
    final models = {
      ...fetched,
      ...?preset?.models,
      if (preset == null && fetched.isEmpty) ...providers.expand((p) => p.models),
    };
    var filter = '';
    final selection = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: context.panel,
      builder: (context) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SafeArea(
          top: false,
          child: SizedBox(
            height: MediaQuery.sizeOf(context).height * .7,
            child: StatefulBuilder(
              builder: (context, update) {
                final matches = models.where((id) => id.toLowerCase().contains(filter)).take(200).toList();
                return ListView(
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(preset?.name ?? '选择模型', style: Theme.of(context).textTheme.titleLarge),
                        ),
                        TextButton(onPressed: () => Navigator.pop(context, ''), child: const Text('手动输入')),
                      ],
                    ),
                    TextField(
                      autocorrect: false,
                      decoration: const InputDecoration(
                        prefixIcon: Icon(Icons.search_rounded),
                        hintText: '筛选模型 ID',
                      ),
                      onChanged: (value) => update(() => filter = value.trim().toLowerCase()),
                    ),
                    if (matches.isEmpty) const ListTile(title: Text('没有匹配的模型，可手动输入模型 ID。')),
                    for (final id in matches)
                      ListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                        title: Text(id),
                        selected: id == model.text.trim(),
                        trailing: id == model.text.trim() ? const Icon(Icons.check_rounded) : null,
                        onTap: () => Navigator.pop(context, id),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
    if (!mounted || selection == null) return;
    if (selection.isEmpty) {
      modelFocus.requestFocus();
      model.selection = TextSelection(baseOffset: 0, extentOffset: model.text.length);
    } else {
      setState(() {
        model.text = selection;
        message = error = '';
      });
    }
  }

  @override
  void dispose() {
    _cancelRequest();
    name.dispose();
    endpoint.dispose();
    model.dispose();
    modelFocus.dispose();
    keyInput.dispose();
    super.dispose();
  }

  ApiProfile _value({bool discovery = false, bool testing = false}) {
    final old = widget.item;
    final address = serviceAddress(endpoint.text.trim());
    final savedKey = old != null && address == old.address ? old.key : '';
    final key = keyInput.text.isEmpty ? savedKey : keyInput.text.trim();
    if ((enabled || testing) && key.isEmpty && old != null && old.address != address) {
      throw const FormatException('更换服务地址后，请重新填写 API 密钥。');
    }
    if (testing && key.isEmpty) throw const FormatException('请先填写 API 密钥。');
    return ApiProfile(
      name: testing && name.text.trim().isEmpty ? address.host : name.text.trim(),
      endpoint: endpoint.text.trim(),
      model: discovery ? 'list-models' : model.text.trim(),
      key: key,
      enabled: enabled,
      id: old?.id,
    );
  }

  void _cancelRequest() {
    request?.close();
    request = null;
    message = '';
  }

  Future<void> _request({required bool discovery}) async {
    if (busy) return;
    FocusScope.of(context).unfocus();
    final ApiProfile profile;
    try {
      profile = _value(discovery: discovery, testing: true);
    } on FormatException catch (e) {
      setState(() {
        message = '';
        error = e.message;
      });
      return;
    }
    CaptionService? client;
    try {
      client = request = CaptionService(profile);
      setState(() {
        error = '';
        message = discovery ? '正在获取模型…' : '正在测试连接…';
      });
      if (discovery) {
        final models = await client.models();
        if (!mounted || client != request) return;
        fetched = models;
        message = '已获取 ${models.length} 个模型';
      } else {
        await client.translate(const ['What time does the movie start?']);
        if (!mounted || client != request) return;
        message = '连接成功，已验证示例字幕翻译。';
      }
    } catch (_) {
      if (!mounted || client != request) return;
      message = '';
      // The server, network stack and model output are untrusted. Never
      // display a raw response, URL, exception or authorization header.
      error = discovery ? '获取模型失败，请核对地址和密钥，或手动输入模型 ID。' : '连接测试失败，请检查地址、密钥和模型权限。';
    } finally {
      if (mounted && client == request) {
        client?.close();
        setState(() => request = null);
      }
    }
    if (mounted && discovery && error.isEmpty) await _chooseModel();
  }

  void _finish() {
    if (busy) return;
    try {
      if (widget.reservedNames.contains(name.text.trim().toLowerCase())) {
        throw const FormatException('配置名称已存在，请换个名称。');
      }
      Navigator.pop(context, _value());
    } on FormatException catch (e) {
      setState(() {
        message = '';
        error = e.message;
      });
    }
  }

  Widget _formGroup(List<Widget> fields) => SettingsGroup(
    children: [
      Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: fields),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.item == null ? '添加 API 配置' : '编辑 API 配置', style: headline(22)),
      backgroundColor: context.ground,
    ),
    body: SafeArea(
      top: false,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        children: [
          const Section('服务'),
          _formGroup([
            DropdownButtonFormField<int>(
              initialValue: _presetIndex,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '服务商预设'),
              items: [
                for (final (i, provider) in providers.indexed)
                  DropdownMenuItem(value: i, child: Text(provider.name)),
                const DropdownMenuItem(value: -1, child: Text('自定义')),
              ],
              onChanged: busy ? null : _chooseProvider,
            ),
            const SizedBox(height: 10),
            TextField(
              controller: name,
              enabled: !busy,
              decoration: const InputDecoration(labelText: '配置名称'),
              onChanged: (_) {
                if (error.isNotEmpty) setState(() => error = '');
              },
            ),
            TextField(
              controller: endpoint,
              enabled: !busy,
              decoration: const InputDecoration(labelText: 'HTTPS 服务地址'),
              keyboardType: TextInputType.url,
              autocorrect: false,
              onChanged: (_) => setState(() {
                keyInput.clear();
                fetched = const [];
                message = error = '';
              }),
            ),
          ]),
          const Section('密钥'),
          _formGroup([
            TextField(
              controller: keyInput,
              enabled: !busy,
              decoration: InputDecoration(
                labelText: 'API 密钥',
                helperText: widget.item == null
                    ? null
                    : widget.item!.address == _address
                    ? '留空保留现有密钥'
                    : '地址已更改，请重新填写密钥',
                helperMaxLines: 3,
                suffixIcon: IconButton(
                  tooltip: hideKey ? '显示输入的密钥' : '隐藏密钥',
                  onPressed: busy ? null : () => setState(() => hideKey = !hideKey),
                  icon: Icon(hideKey ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                ),
              ),
              obscureText: hideKey,
              onChanged: (_) => setState(() {
                fetched = const [];
                message = error = '';
              }),
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
            ),
          ]),
          const Section('模型'),
          _formGroup([
            TextField(
              controller: model,
              enabled: !busy,
              focusNode: modelFocus,
              onChanged: (_) => setState(() => message = error = ''),
              decoration: InputDecoration(
                labelText: '模型 ID',
                suffixIcon: IconButton(
                  tooltip: '选择模型',
                  onPressed: busy ? null : _chooseModel,
                  icon: const Icon(Icons.expand_more),
                ),
              ),
              autocorrect: false,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                TextButton(
                  onPressed: busy ? null : () => _request(discovery: true),
                  child: const Text('获取模型'),
                ),
                TextButton(
                  onPressed: busy ? null : () => _request(discovery: false),
                  child: const Text('测试连接'),
                ),
                if (busy) TextButton(onPressed: () => setState(_cancelRequest), child: const Text('取消请求')),
              ],
            ),
            if (message.isNotEmpty) Hint(message),
          ]),
          const SizedBox(height: 16),
          SettingsGroup(
            children: [
              SettingsSwitch(
                '启用此 API',
                value: enabled,
                onChanged: busy ? null : (value) => setState(() => enabled = value),
              ),
            ],
          ),
          if (error.isNotEmpty) Hint(error, warning: true),
          const SizedBox(height: 16),
          SettingsButton('保存', onPressed: busy ? null : _finish),
        ],
      ),
    ),
  );
}
