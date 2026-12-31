import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../catalog/protection.dart';
import '../desk.dart';
import '../desktop.dart';
import '../grade_index.dart';
import '../player/translation.dart';
import '../portable/settings.dart' show showPortableSettings;
import '../profile.dart';
import '../sync/settings.dart' show showSyncSettings;
import '../update.dart';
import 'api.dart';
import 'network_settings.dart';
import 'settings_ui.dart';
import 'source_protection_hint.dart';
import 'theme.dart';

Future<bool?> showSites(BuildContext context, FilmDesk desk, {List<SourceRule> additions = const []}) =>
    sideSheet<bool>(context, (context) => _Sites(desk, additions));

class _Sites extends StatefulWidget {
  const _Sites(this.desk, this.additions);
  final FilmDesk desk;
  final List<SourceRule> additions;
  @override
  State<_Sites> createState() => _SitesState();
}

class _SitesState extends State<_Sites> {
  FilmDesk get desk => widget.desk;
  Profile get prefs => desk.profile;
  late final List<SourceRule> rules;
  late Set<String> active;
  bool saving = false;
  String problem = '';
  bool get first => prefs.selectedSites == null;

  @override
  void initState() {
    super.initState();
    rules = [...widget.additions, ...desk.catalog.rules, ...prefs.custom];
    active = {...?prefs.selectedSites, ...widget.additions.map((r) => r.id)};
  }

  void _selectAll(bool value) {
    setState(() {
      active = value ? rules.map((rule) => rule.id).toSet() : {};
      problem = '';
    });
  }

  Future<void> _apply() async {
    setState(() => saving = true);
    try {
      await desk.saveSources(active, [
        ...prefs.custom,
        ...widget.additions.where((rule) => active.contains(rule.id)),
      ]);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted)
        setState(() {
          problem = errorText(e);
          saving = false;
        });
    }
  }

  @override
  Widget build(BuildContext context) {
    final count = active.length;
    final panel = Panel.list(
      widget.additions.isNotEmpty
          ? '确认导入片源'
          : first
          ? '先选几个片源'
          : '选择片源',
      [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('已选 $count / ${rules.length}', style: TextStyle(color: context.muted)),
            const SizedBox(width: 14),
            TextButton(onPressed: () => _selectAll(true), child: const Text('全选')),
            TextButton(onPressed: () => _selectAll(false), child: const Text('清空')),
          ],
        ),
        if (widget.additions.isNotEmpty) SourceProtectionHint(pending: widget.additions.length),
        for (final rule in rules) ...[
          if (widget.additions.isNotEmpty && rule == rules.first) const Section('待导入'),
          if (widget.additions.isNotEmpty && rule == desk.catalog.rules.first) const Section('已有片源'),
          SettingsRow(
            rule.name,
            detail: sentence([
              Uri.parse(rule.url).host,
              if (desk.catalog.directoryCount(rule) > 0) '${desk.catalog.directoryCount(rule)} 部已编目',
            ]),
            trailing: Semantics(
              checked: active.contains(rule.id),
              child: active.contains(rule.id)
                  ? Icon(Icons.check_rounded, color: context.accent, size: 20)
                  : Icon(Icons.circle_outlined, color: context.muted, size: 18),
            ),
            onTap: () => setState(() {
              if (!active.remove(rule.id)) active.add(rule.id);
              problem = '';
            }),
          ),
        ],
      ],
      header: problem.isEmpty
          ? null
          : Padding(padding: const EdgeInsets.symmetric(horizontal: 30), child: Hint(problem, warning: true)),
      footer: Row(
        children: [
          if (first && count > 0) ...[
            TextButton(
              onPressed: saving
                  ? null
                  : () {
                      active.clear();
                      _apply();
                    },
              child: const Text('不启用在线片源'),
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: SettingsButton(
              saving
                  ? '保存中…'
                  : count == 0
                  ? '不启用在线片源'
                  : '${first ? '开始使用' : '保存选择'}    ·    $count 个来源',
              onPressed: saving ? null : _apply,
            ),
          ),
        ],
      ),
    );
    return PopScope(
      canPop: !saving,
      child: AbsorbPointer(absorbing: saving, child: panel),
    );
  }
}

PackageUpdate desktopUpdater(FilmDesk desk, {UpdateRequest? request}) => desk.paths.macOS
    ? AppleUpdate('Togata-macOS.zip', currentVersion: desktopVersion, request: request)
    : WindowsUpdate(desk.paths, request: request);

class Settings extends StatefulWidget {
  const Settings(this.desk, this.desktop, {required this.quit, this.readyUpdate, super.key});
  final FilmDesk desk;
  final Desktop desktop;
  final PackageUpdate? readyUpdate;
  final Future<void> Function() quit;
  @override
  State<Settings> createState() => _SettingsState();
}

class _SettingsState extends State<Settings> {
  FilmDesk get desk => widget.desk;
  Profile get prefs => desk.profile;
  late PackageUpdate update = widget.readyUpdate ?? desktopUpdater(desk);
  int tab = 0;
  bool busy = false, ok = false, savingChannel = false;
  double? download;
  String result = '';
  String? version;

  @override
  void initState() {
    super.initState();
    if (widget.readyUpdate != null) {
      tab = 3;
      version = update.version;
      unawaited(_act(_update));
    }
  }

  @override
  void dispose() {
    if (busy) update.cancel();
    super.dispose();
  }

  Future<void> _act(Future<void> Function() work) async {
    if (busy) return;
    setState(() {
      result = '';
      busy = true;
      ok = false;
    });
    try {
      await work();
      ok = true;
    } catch (e) {
      result = errorText(e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void _set(VoidCallback change) {
    setState(change);
    unawaited(prefs.save());
  }

  Future<void> _addSource() async {
    String name = '', address = '', error = '';
    final rule = await sideSheet<SourceRule>(
      context,
      (ctx) => StatefulBuilder(
        builder: (ctx, set) => Panel.list(
          '添加片源',
          [
            TextField(
              onChanged: (value) => name = value,
              decoration: const InputDecoration(labelText: '片源名称'),
            ),
            const SizedBox(height: 16),
            TextField(
              onChanged: (value) => address = value,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(labelText: 'HTTPS API 地址'),
            ),
            const SourceProtectionHint(),
            if (error.isNotEmpty) Hint(error, warning: true),
          ],
          footer: FilledButton(
            onPressed: () {
              final row = importRules(
                jsonEncode([
                  {'name': name.trim(), 'url': address.trim()},
                ]),
                onUnsafe: () => prefs.recordProtection(ProtectionEvent.unsafeSource),
              ).firstOrNull;
              if (row == null) {
                set(() => error = '请填写名称和公开的 HTTPS 接口地址，请勿附带密钥。');
              } else if ([...desk.catalog.rules, ...prefs.custom].any((r) => row.id == r.id)) {
                set(() => error = '该地址已在来源列表里。');
              } else {
                Navigator.pop(ctx, row);
              }
            },
            child: const Text('添加并选择'),
          ),
        ),
      ),
    );
    if (rule == null || !mounted) return;
    await showSites(context, desk, additions: [rule]);
    if (mounted) setState(() {});
  }

  Future<void> _update() async {
    final updater = update;
    if (updater is WindowsUpdate && updater.preparedDirectory != null) {
      await prefs.settle();
      await updater.launch();
      await widget.quit();
      return;
    }
    if (version == null) {
      version = await updater.check(includeBeta: prefs.betaUpdates);
      result = version == null
          ? (prefs.betaUpdates ? '没有更高的版本。' : '没有更高的稳定版本。')
          : '找到 $version · ${readableBytes(updater.downloadSize)}';
    } else if (updater is AppleUpdate) {
      Desktop.openWebsite(updater.releasePage.toString());
    } else if (updater is WindowsUpdate) {
      try {
        download = 0;
        final folder = await updater.download((received, total) {
          if (mounted) setState(() => download = received / total);
        });
        result = '已校验并解压到 $folder。新版继续使用当前资料目录：${desk.paths.profile}';
      } finally {
        download = null;
      }
    }
  }

  Future<void> _changeUpdateChannel(bool beta) => _act(() async {
    setState(() => savingChannel = true);
    try {
      await prefs.setBetaUpdates(beta);
      version = null;
      update = desktopUpdater(desk);
    } finally {
      savingChannel = false;
    }
  });

  List<Widget> _projection() => [
    SettingsGroup(
      children: [
        SettingsSwitch(
          '提前准备片头',
          value: prefs.effectiveWarmup,
          onChanged: prefs.basicProtection
              ? null
              : (on) {
                  _set(() => prefs.warmup = on);
                  if (!on) {
                    unawaited(desk.cancelWarmup());
                    unawaited(desk.cancelSurvey());
                  }
                },
          detail: prefs.basicProtection
              ? '${prefs.networkPolicy.mode.label}已暂停预读。如需开启，请在「片源 → 网络加速」中切换到自定义。'
              : '停在海报上时，预读一部影片的片头。HLS 最多预读前两个分片。',
        ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('关闭窗口时', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
              const SizedBox(height: 10),
              SegmentedButton<WindowCloseAction>(
                showSelectedIcon: false,
                expandedInsets: EdgeInsets.zero,
                style: SegmentedButton.styleFrom(
                  selectedBackgroundColor: context.ink,
                  selectedForegroundColor: context.ground,
                  side: BorderSide(color: context.line),
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                segments: [
                  const ButtonSegment(value: WindowCloseAction.ask, label: Text('每次询问')),
                  ButtonSegment(
                    value: WindowCloseAction.tray,
                    label: Text(desk.paths.macOS ? '收至菜单栏' : '收至托盘'),
                  ),
                  const ButtonSegment(value: WindowCloseAction.quit, label: Text('直接退出')),
                ],
                selected: {prefs.closeAction},
                onSelectionChanged: busy ? null : (values) => _act(() => prefs.setCloseAction(values.single)),
              ),
            ],
          ),
        ),
      ],
    ),
    const Section('字幕与翻译'),
    SettingsGroup(
      children: [
        SettingsSwitch(
          '自动选择字幕',
          value: prefs.showChineseSubtitles,
          onChanged: (on) => _set(() => prefs.showChineseSubtitles = on),
        ),
        SettingsSwitch(
          '文字字幕自动翻译',
          value: prefs.translateCaptions,
          onChanged: (on) => _set(() => prefs.translateCaptions = on),
        ),
        SettingsRow(
          '字幕翻译 API',
          value: '服务商、模型和密钥',
          icon: Icons.translate,
          onTap: () => _act(() => showApiSettings(context, Vault(desk.paths, widget.desktop.protect))),
        ),
      ],
    ),
  ];

  List<Widget> _sources() => [
    SettingsGroup(
      children: [
        SettingsRow(
          '网络加速',
          value: prefs.basicProtection
              ? prefs.networkPolicy.mode.label
              : networkSummary(desk.net, prefs.effectiveBtNetwork),
          icon: Icons.route_outlined,
          onTap: () async {
            await sideSheet<void>(
              context,
              (_) => NetworkSettings(
                net: desk.net,
                profile: prefs,
                desktop: true,
                sourceUpdates: desk.sourceUpdates,
                save: (draft, bt, policy) => desk.saveNetworkRules({...draft.values}, bt: bt, policy: policy),
              ),
            );
            if (mounted) setState(() {});
          },
        ),
        SettingsRow(
          '搜索片源',
          icon: Icons.public,
          value: '已启用 ${desk.enabled.length} 个',
          onTap: () => Navigator.pop(context, 'sites'),
        ),
      ],
    ),
    const Section('自定义来源'),
    SettingsGroup(
      children: [
        SettingsRow('添加片源', icon: Icons.add_rounded, onTap: _addSource),
        SettingsRow('导入片源配置', icon: Icons.file_open_outlined, onTap: () => Navigator.pop(context, 'import')),
        for (final rule in prefs.custom)
          SettingsRow(
            rule.name,
            detail: Uri.parse(rule.url).host,
            trailing: TextButton(
              onPressed: busy
                  ? null
                  : () async {
                      if (await confirm(context, '移除「${rule.name}」？', '将从本机的自定义片源和已选来源中移除。', '移除') &&
                          mounted) {
                        await _act(
                          () => desk.saveSources(
                            {...prefs.enabled}..remove(rule.id),
                            [...prefs.custom]..remove(rule),
                          ),
                        );
                      }
                    },
              child: const Text('移除'),
            ),
          ),
      ],
    ),
  ];

  Future<void> _clearData() async {
    bool records = false, covers = false;
    final confirmed = await centeredPanel<bool>(
      context,
      (ctx) => StatefulBuilder(
        builder: (ctx, set) => Panel.list(
          '选择清理内容',
          [
            SettingsGroup(
              children: [
                CheckboxListTile(
                  title: const Text('观看与搜索记录'),
                  subtitle: const Text('包括观看进度、最近搜索和留影时间标记。'),
                  value: records,
                  onChanged: (value) => set(() => records = value!),
                ),
                CheckboxListTile(
                  title: const Text('封面缓存'),
                  subtitle: const Text('浏览片库时会重新加载封面。'),
                  value: covers,
                  onChanged: (value) => set(() => covers = value!),
                ),
              ],
            ),
            const Hint('保留影片、想看和截图原件。'),
          ],
          footer: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: records || covers ? () => Navigator.pop(ctx, true) : null,
                child: const Text('清理所选'),
              ),
            ],
          ),
        ),
      ),
    );
    if (confirmed != true) return;
    if (covers) {
      await desk.net.clearCovers();
      PaintingBinding.instance.imageCache.clear();
    }
    if (records) {
      prefs.clearRecords();
      desk.clearOnline();
      await prefs.save();
    }
    result = '已清理所选内容。';
  }

  List<Widget> _privacy() => [
    SettingsGroup(
      children: [
        SettingsRow(
          '跨设备同步',
          icon: Icons.sync_rounded,
          onTap: () => _act(() => showSyncSettings(context, prefs, desktop: widget.desktop)),
        ),
        SettingsRow(
          '迁移翻译 API',
          value: '加密导入与导出',
          icon: Icons.key_rounded,
          onTap: () => _act(() => showPortableSettings(context, desk.paths, desktop: widget.desktop)),
        ),
      ],
    ),
    const Section('本机数据'),
    SettingsGroup(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('本机数据目录', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              SelectableText(desk.paths.profile, style: TextStyle(color: context.muted, fontSize: 13)),
            ],
          ),
        ),
        SettingsRow('清理记录与缓存', icon: Icons.delete_outline_rounded, onTap: () => _act(_clearData)),
      ],
    ),
  ];

  String get _updateLabel {
    if (savingChannel) return '正在保存更新渠道';
    if (busy) return '取消';
    if (version == null) return '检查更新';
    final updater = update;
    if (updater is AppleUpdate) return '查看 $version 发布页';
    if (updater is WindowsUpdate && updater.preparedDirectory != null) return '重启并更新';
    return '更新到 $version';
  }

  List<Widget> _about() => [
    SettingsGroup(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Togata ${update.currentVersion}', style: headline(22)),
              Hint(
                desk.paths.macOS
                    ? 'macOS    /    Flutter、Rust、libmpv 与 VideoToolbox'
                    : 'Windows x64    /    Flutter、Rust、libmpv 与 D3D11',
              ),
              const Section('更新渠道'),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('稳定版')),
                  ButtonSegment(value: true, label: Text('Beta')),
                ],
                selected: {prefs.betaUpdates},
                onSelectionChanged: busy ? null : (values) => _changeUpdateChannel(values.single),
              ),
              const Hint('Beta 可能不稳定。切回稳定版后，只会提示更高的稳定版本。'),
              if (download != null) LinearProgressIndicator(value: download),
              SettingsButton(
                _updateLabel,
                onPressed: savingChannel ? null : (busy ? update.cancel : () => _act(_update)),
              ),
              if (update.notes.isNotEmpty) Hint(update.notes),
            ],
          ),
        ),
      ],
    ),
    const Section('电影按键'),
    Hint(
      '${desktopModifier}K 或 / 搜索 · ${desktopModifier}B 片库 · ${desktopModifier}O 打开\n空格 暂停 · J / L 跳 10 秒 · ↑ / ↓ 音量 · M 静音\nF 全屏 · S 留影 · C 字幕 · I 信息 · , / . 倍速',
    ),
    const Section('内容与许可'),
    SettingsGroup(
      children: [
        for (final name in ['CREDITS.md', 'CATALOG-CREDITS.md', 'fonts/OFL.txt'])
          SettingsRow(
            switch (name) {
              'CREDITS.md' => '影片署名',
              'CATALOG-CREDITS.md' => '片库与海报来源',
              _ => '得意黑字体许可',
            },
            onTap: () => _act(() async {
              final text = await File(desk.paths.asset(name)).readAsString();
              if (mounted)
                await sideSheet<void>(context, (ctx) => Panel.list('内容与许可', [SelectableText(text)]));
            }),
          ),
      ],
    ),
  ];

  @override
  Widget build(BuildContext context) {
    const tabs = ['放映', '片源', '存储与隐私', '关于'];
    final panel = Panel.list(
      '片源与设置',
      [
        if (result.isNotEmpty) Hint(result, warning: !ok),
        ...switch (tab) {
          0 => _projection(),
          1 => _sources(),
          2 => _privacy(),
          _ => _about(),
        },
      ],
      header: Padding(
        padding: const EdgeInsets.fromLTRB(30, 0, 30, 10),
        child: SegmentedButton<int>(
          showSelectedIcon: false,
          expandedInsets: EdgeInsets.zero,
          style: SegmentedButton.styleFrom(
            selectedBackgroundColor: context.ink,
            selectedForegroundColor: context.ground,
            side: BorderSide(color: context.line),
            padding: const EdgeInsets.symmetric(horizontal: 4),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
          segments: [for (final (i, label) in tabs.indexed) ButtonSegment(value: i, label: Text(label))],
          selected: {tab},
          onSelectionChanged: busy
              ? null
              : (selection) => setState(() {
                  tab = selection.single;
                  result = '';
                }),
        ),
      ),
      onBack: () {
        if (!savingChannel) Navigator.pop(context);
      },
    );
    return PopScope(canPop: !savingChannel, child: panel);
  }
}

class QualityPanel extends StatefulWidget {
  const QualityPanel(this.desk, {required this.browse, super.key});
  final FilmDesk desk;
  final Future<void> Function(int) browse;
  @override
  State<QualityPanel> createState() => _QualityPanelState();
}

class _QualityPanelState extends State<QualityPanel> {
  FilmDesk get desk => widget.desk;
  Profile get profile => desk.profile;
  StreamSubscription<GradeProgress>? _active;
  bool running = false;
  int checked = 0, passed = 0;
  String status = '';

  void _choose(int grade, {bool locked = true}) {
    setState(() {
      profile.tier = grade;
      profile.qualityPicked = locked;
    });
    unawaited(profile.save());
  }

  void _sample() {
    setState(() {
      running = true;
      checked = passed = 0;
      status = '正在核对已选片源…';
    });
    final updates = desk.index.survey(desk.catalog, desk.enabled, profile.custom);
    _active = updates.listen(
      (row) {
        setState(() {
          checked = row.checked;
          passed = row.matched;
          status = row.checked == 0 ? '当前没有待核对的片目。${row.note}' : '已核对 $checked 部，确认 $passed 部。${row.note}';
        });
      },
      onDone: () => setState(() => running = false),
      onError: (Object e) => setState(() {
        running = false;
        status = errorText(e);
      }),
      cancelOnError: true,
    );
  }

  @override
  void dispose() {
    _active?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final counts = desk.gradeShelves();
    return Panel.list('首选画质', [
      if (!profile.qualityPicked) const Hint('默认优先 1080p，显示各档影片。'),
      SettingsGroup(
        children: [
          for (final tier in [0, 2160, 1440, 1080, 720])
            SettingsRow(
              tier == 0 ? '自动' : qualityName(tier),
              trailing: Icon(
                profile.qualityPicked && profile.tier == tier
                    ? Icons.check_circle_rounded
                    : Icons.circle_outlined,
                color: profile.qualityPicked && profile.tier == tier ? context.accent : context.muted,
                size: 19,
              ),
              onTap: () => _choose(tier),
            ),
        ],
      ),
      TextButton(onPressed: () => _choose(1080, locked: false), child: const Text('恢复默认匹配')),
      const Section('按画质找片'),
      SettingsGroup(
        children: [
          for (final tier in [2160, 1440, 1080, 720])
            SettingsRow(
              qualityName(tier),
              value: '${counts[tier]?.length ?? 0} 部在线影片',
              onTap: () => widget.browse(tier),
            ),
        ],
      ),
      if (status.isNotEmpty) Hint(status),
      if (desk.catalog.enabledRules(desk.enabled, custom: profile.custom).isNotEmpty)
        TextButton(
          onPressed: running
              ? () {
                  _active?.cancel();
                  setState(() {
                    status = '已停止，确认 $passed 部。';
                    running = false;
                  });
                }
              : _sample,
          child: Text(running ? '停止' : '再核对一批影片'),
        ),
    ]);
  }
}
