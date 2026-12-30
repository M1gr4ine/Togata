import 'package:material_ui/material_ui.dart';

import '../desktop.dart';
import '../environment.dart';
import '../mobile/translation.dart' show MobileTranslationStore;
import '../player/translation.dart' show Vault;
import '../ui/settings_ui.dart';
import '../ui/theme.dart';
import 'api.dart';
import 'codec.dart';
import 'files.dart';

Future<void> showPortableSettings(BuildContext context, Paths paths, {Desktop? desktop}) async {
  final screen = _Settings(paths, desktop);
  if (desktop != null) {
    await centeredPanel<void>(context, (_) => screen, width: 598, maxHeight: 660);
  } else {
    await Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => screen));
  }
}

enum _Step { home, export, unlock, preview, done }

class _Settings extends StatefulWidget {
  const _Settings(this.paths, this.desktop);
  final Paths paths;
  final Desktop? desktop;

  @override
  State<_Settings> createState() => _SettingsState();
}

class _SettingsState extends State<_Settings> {
  late final files = PortableFiles(desktop: widget.desktop != null);
  final password = TextEditingController(), repeat = TextEditingController();
  final selected = <int>{};
  PortableApi? api;
  ApiSelection? selection;
  _Step step = _Step.home;
  bool includeKeys = false, busy = false;
  String envelope = '', error = '', outcome = '';

  PortableApi _store() {
    final desktop = widget.desktop;
    return desktop == null
        ? PortableApi.mobile(MobileTranslationStore(widget.paths))
        : PortableApi.desktop(Vault(widget.paths, desktop.protect));
  }

  void _clear() {
    password.clear();
    repeat.clear();
    api?.cancel();
    api = null;
    selection = null;
    selected.clear();
    includeKeys = false;
    envelope = '';
    error = '';
  }

  @override
  void dispose() {
    api?.cancel();
    password.dispose();
    repeat.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() work) async {
    if (busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      busy = true;
      error = '';
    });
    try {
      await work();
    } on FormatException catch (e) {
      if (!mounted) return;
      if (step == _Step.preview) {
        _clear();
        step = _Step.home;
      }
      error = e.message;
    } catch (_) {
      error = '迁移未完成，请重试。';
    } finally {
      if (mounted) {
        password.clear();
        repeat.clear();
        setState(() => busy = false);
      }
    }
  }

  Future<void> _choose() async {
    final source = _store();
    final available = await source.forExport();
    if (!mounted) return;
    api = source;
    selection = available;
    step = _Step.export;
  }

  Future<void> _read() async {
    final data = await files.read();
    if (!mounted || data == null) return;
    api = _store();
    envelope = data;
    step = _Step.unlock;
  }

  void _finish(String text) {
    _clear();
    outcome = text;
    step = _Step.done;
  }

  Future<void> _submit() async {
    if (step == _Step.preview) {
      await api!.confirm(selection!, selected, includeKeys: includeKeys);
      if (mounted) {
        _finish('已导入 ${selected.length} 个配置。');
      }
      return;
    }
    final secret = password.text;
    if (!PortableCodec.validPassphrase(secret)) {
      throw const FormatException('口令至少需 8 个字符，不能包含换行，最长 1024 字节。');
    }
    if (step == _Step.unlock) {
      final preview = await api!.preview(envelope, secret);
      if (!mounted) return;
      envelope = '';
      selection = preview;
      step = _Step.preview;
      return;
    }
    if (secret != repeat.text) throw const FormatException('两次输入的口令不同，请重新输入。');
    final sealed = await api!.export(selection!, selected, secret, includeKeys: includeKeys);
    if (!mounted) return;
    password.clear();
    repeat.clear();
    final saved = await files.write(sealed);
    if (!mounted) return;
    if (!saved) {
      error = '已取消保存。';
      return;
    }
    _finish(files.desktop ? '加密配置已复制到剪贴板。' : '加密文件已保存。');
  }

  Widget _field(TextEditingController controller, String label) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: TextField(
      controller: controller,
      enabled: !busy,
      obscureText: true,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      keyboardType: TextInputType.visiblePassword,
      decoration: InputDecoration(labelText: label),
    ),
  );

  List<Widget> _choices(ApiSelection list) {
    final exporting = step == _Step.export;
    final full = list.capacity == 0;
    return [
      if (list.skipped > 0) Hint(exporting ? '已跳过 ${list.skipped} 个不适合迁移的配置。' : '已跳过 ${list.skipped} 个相同配置。'),
      if (list.rows.isEmpty)
        Hint(exporting ? '没有可导出的配置。' : '没有需要新增的配置。')
      else if (full)
        const Hint('本机已有 20 个配置，无法新增。', warning: true)
      else ...[
        Section(exporting ? '选择要导出的配置' : '选择要导入的配置 · 还可添加 ${list.capacity} 个'),
        SettingsGroup(
          children: [
            for (final (index, row) in list.rows.indexed)
              CheckboxListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(row.renamed ? '${row.name} · 已改名' : row.name),
                subtitle: Text(
                  '${row.endpoint}\n${row.model} · ${row.keyOnly
                      ? "仅密钥不同"
                      : row.hasKey
                      ? "有密钥"
                      : "无密钥"}',
                ),
                value: selected.contains(index),
                onChanged: busy || (!selected.contains(index) && selected.length >= list.capacity)
                    ? null
                    : (checked) => setState(() {
                        if (checked == true) {
                          selected.add(index);
                        } else {
                          selected.remove(index);
                        }
                        // A changed set of credentials needs fresh consent.
                        includeKeys = false;
                      }),
              ),
          ],
        ),
        if (selected.any((i) => list.rows[i].hasKey))
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: SettingsGroup(
              children: [
                SettingsSwitch(
                  exporting ? '同时导出所选配置的密钥' : '同时导入所选配置的密钥',
                  detail: exporting ? '持有迁移内容和口令的人可以使用这些密钥。' : '',
                  value: includeKeys,
                  onChanged: busy ? null : (value) => setState(() => includeKeys = value),
                ),
              ],
            ),
          ),
        if (!includeKeys && selected.any((i) => list.rows[i].keyOnly))
          const Hint('勾选的配置中有仅密钥不同的项目，请取消勾选或选择同时导入密钥。', warning: true),
        if (exporting) ...[
          const Section('加密口令'),
          _field(password, '迁移口令（至少 8 个字符）'),
          _field(repeat, '再次输入口令'),
          const Hint('口令无法找回，请与加密内容分开传递。'),
        ] else ...[
          const Hint('新配置默认停用，现有的默认配置保持原样。'),
        ],
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final desktop = files.desktop;
    final canSubmit =
        step == _Step.unlock ||
        selected.isNotEmpty && (includeKeys || !selected.any((i) => selection!.rows[i].keyOnly));
    final title = switch (step) {
      _Step.home => '迁移翻译 API',
      _Step.export => '加密导出',
      _Step.unlock => '解锁迁移文件',
      _Step.preview => '预览导入',
      _Step.done => '迁移结果',
    };
    final content = [
      if (step == _Step.home)
        SettingsGroup(
          children: [
            SettingsRow(
              '导出本机配置',
              detail: desktop ? '加密所选配置并复制' : '加密所选配置并保存为文件',
              icon: Icons.upload_file_outlined,
              onTap: () => _run(_choose),
            ),
            SettingsRow(
              desktop ? '从剪贴板导入' : '选择迁移文件',
              detail: '输入迁移口令，核对配置后导入',
              icon: Icons.file_download_outlined,
              onTap: () => _run(_read),
            ),
          ],
        )
      else if (step == _Step.unlock) ...[
        const Hint('请输入导出时设置的口令。解锁后可预览并选择要导入的配置。'),
        _field(password, '迁移口令'),
      ] else if (step == _Step.done)
        SettingsGroup(children: [SettingsRow(outcome, icon: Icons.check_circle_outline)])
      else
        ..._choices(selection!),
      if (error.isNotEmpty) Hint(error, warning: true),
    ];
    final actions = [
      if (busy)
        const LinearProgressIndicator()
      else if (step == _Step.done)
        SettingsButton('完成', onPressed: () => Navigator.pop(context))
      else if (step != _Step.home) ...[
        if (step == _Step.unlock || selection!.rows.isNotEmpty && selection!.capacity > 0)
          SettingsButton(switch (step) {
            _Step.unlock => '解锁并预览',
            _Step.export => desktop ? '加密并复制' : '加密并保存',
            _ => '确认导入 ${selected.length} 个配置',
          }, onPressed: canSubmit ? () => _run(_submit) : null),
        TextButton(
          onPressed: () => setState(() {
            _clear();
            step = _Step.home;
          }),
          child: const Text('取消'),
        ),
      ],
    ];

    return PopScope(
      canPop: !busy,
      child: AbsorbPointer(
        absorbing: busy,
        child: KeyedSubtree(
          key: ValueKey(step),
          child: desktop
              ? Panel.list(title, [...content, const SizedBox(height: 16), ...actions])
              : Scaffold(
                  appBar: AppBar(
                    title: Text(title, style: headline(22), overflow: TextOverflow.ellipsis),
                    backgroundColor: context.ground,
                    surfaceTintColor: Colors.transparent,
                  ),
                  body: SafeArea(
                    top: false,
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 680),
                        child: ListView(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                          children: [...content, const SizedBox(height: 16), ...actions],
                        ),
                      ),
                    ),
                  ),
                ),
        ),
      ),
    );
  }
}
