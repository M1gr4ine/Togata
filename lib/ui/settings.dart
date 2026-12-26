import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../desk.dart';
import '../desktop.dart';
import '../environment.dart';
import '../grade_index.dart';
import '../player/translation.dart';
import '../portable/settings.dart' show showPortableSettings;
import '../profile.dart';
import '../sync/settings.dart' show showSyncSettings;
import '../update.dart';
import 'api.dart';
import 'bt_network.dart';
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
  late bool archive;
  bool saving = false;
  String problem = '';
  bool get first => prefs.selectedSites == null;

  @override
  void initState() {
    super.initState();
    rules = [...widget.additions, ...desk.catalog.rules, ...prefs.custom];
    active = {...prefs.selectedSites ?? desk.catalog.recommended, ...widget.additions.map((r) => r.id)};
    archive = prefs.selectedSites != null && prefs.useArchive;
  }

  Future<void> _apply() async {
    setState(() => saving = true);
    try {
      final selected = {
        for (final rule in rules)
          if (active.contains(rule.id)) rule.id,
      };
      await desk.saveSources(selected, archive, [
        ...prefs.custom,
        ...widget.additions.where((rule) => selected.contains(rule.id)),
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
    final count = active.length + (archive ? 1 : 0);
    final panel = Panel.list(
      widget.additions.isNotEmpty
          ? '确认导入片源'
          : first
          ? '先选几个片源'
          : '选择片源',
      [
        if (widget.additions.isNotEmpty)
          const Hint('只导入勾选的新片源。保存后，搜索时会向选中的站点发送片名。')
        else
          const Hint('同时搜索所选站点，合并同年同名电影，播放前核对画质。'),
        Row(
          children: [
            TextButton(
              onPressed: () => setState(() {
                active = desk.catalog.recommended;
                archive = false;
              }),
              child: const Text('推荐'),
            ),
            TextButton(
              onPressed: () =>
                  setState(() => active.addAll(rules.where((r) => r.isStation).map((r) => r.id))),
              child: const Text('加上外网'),
            ),
            TextButton(
              onPressed: () => setState(() {
                active = rules.map((item) => item.id).toSet();
                archive = true;
              }),
              child: const Text('全选'),
            ),
            TextButton(
              onPressed: () => setState(() {
                active.clear();
                archive = false;
              }),
              child: const Text('清空'),
            ),
          ],
        ),
        for (final rule in rules) ...[
          if (widget.additions.isNotEmpty && rule == rules.first) const Section('待导入'),
          if (widget.additions.isNotEmpty && rule == desk.catalog.rules.first) const Section('已有片源'),
          if (rule.isStation && rule == rules.where((entry) => entry.isStation).first)
            const Section('外网高清与字幕'),
          ActionRow(
            rule.name,
            chosen: active.contains(rule.id),
            detail: sentence([
              Uri.parse(rule.url).host,
              if (desk.catalog.directoryCount(rule) > 0) '${desk.catalog.directoryCount(rule)} 部已编目',
            ]),
            trailing: active.contains(rule.id)
                ? Icon(Icons.check_rounded, color: context.accent, size: 20)
                : const SizedBox.shrink(),
            onTap: () => setState(() {
              if (!active.remove(rule.id)) active.add(rule.id);
              problem = '';
            }),
          ),
        ],
        ActionRow(
          '互联网档案馆 · 搜索',
          detail: 'archive.org',
          chosen: archive,
          onTap: () => setState(() => archive = !archive),
        ),
        const Hint('启用片源后会自动检查上新。在线搜索、封面和预读也会产生网络请求。清空后只查随附片库，远程影片仍需联网。'),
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
                      archive = false;
                      _apply();
                    },
              child: const Text('只用随附片库'),
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: FilledButton(
              onPressed: saving ? null : _apply,
              child: Text(
                saving
                    ? '保存中…'
                    : count == 0
                    ? '只用随附片库'
                    : '${first ? '开始使用' : '保存选择'}    ·    $count 个来源',
              ),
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

class Settings extends StatefulWidget {
  const Settings(this.desk, this.desktop, {required this.onAppearance, required this.quit, super.key});
  final FilmDesk desk;
  final Desktop desktop;
  final ValueChanged<bool> onAppearance;
  final Future<void> Function() quit;
  @override
  State<Settings> createState() => _SettingsState();
}

class _SettingsState extends State<Settings> {
  FilmDesk get desk => widget.desk;
  Profile get prefs => desk.profile;
  late final update = desk.paths.macOS
      ? AppleUpdate('Togata-macOS.zip', currentVersion: desktopVersion)
      : WindowsUpdate(desk.paths);
  int tab = 0;
  bool busy = false, ok = false;
  double? download;
  String result = '';
  String? version;

  @override
  void dispose() {
    if (busy) update.cancel();
    super.dispose();
  }

  Future<void> _act(Future<void> Function() work, {String success = ''}) async {
    if (busy) return;
    setState(() {
      result = '';
      busy = true;
      ok = false;
    });
    try {
      await work();
      ok = true;
      if (success.isNotEmpty) result = success;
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
              decoration: const InputDecoration(labelText: 'HTTPS API 地址'),
            ),
            const Hint('支持公开的苹果 CMS 视频接口。不会执行脚本或插件。'),
            if (error.isNotEmpty) Hint(error, warning: true),
          ],
          footer: FilledButton(
            onPressed: () {
              final row = importRules(
                jsonEncode([
                  {'name': name.trim(), 'url': address.trim()},
                ]),
              ).firstOrNull;
              if (row == null) {
                set(() => error = '请填写名称和有效的 HTTPS 片源地址。');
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
      version = await update.check();
      result = version == null ? '没有更高的稳定版本。' : '找到 $version · ${readableBytes(update.downloadSize)}';
    } else if (updater is AppleUpdate) {
      Desktop.openWebsite(updater.releasePage.toString());
    } else if (updater is WindowsUpdate) {
      try {
        final folder = await updater.download((received, total) {
          if (mounted) setState(() => download = received / total);
        });
        result = '已校验并解压到 $folder。新版继续使用当前资料目录：${desk.paths.profile}';
      } finally {
        download = null;
      }
    }
  }

  Future<void> _importTogata2() async {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData == null) throw const FileSystemException('找不到 2.0 的本机资料目录。');
    final previous = Paths(desk.paths.installation, p.join(localAppData, 'Togata'));
    if (previous.sameProfile(desk.paths)) throw StateError('当前已经在使用这个资料目录。');
    await _importPrevious(previous, 'Togata 2.0');
  }

  Future<void> _importPrevious(Paths previous, String label) async {
    final kind = await sideSheet<String>(
      context,
      (ctx) => Panel.list('从 $label 导入', [
        const Hint('三个部分可以单独迁移。原目录和旧版程序不会被改动。'),
        ActionRow(
          '合并片库与历史',
          detail: '想看、进度、搜索词、本机片单、留影和 BT 核验记录。进度保留时间较新的一份。',
          onTap: () => Navigator.pop(ctx, 'library'),
        ),
        ActionRow(
          '使用旧版设置',
          detail: '替换新版的外观、画质、字幕、片源选择、自定义源、线路与播放偏好。',
          onTap: () => Navigator.pop(ctx, 'settings'),
        ),
        ActionRow(
          '复制翻译 API 配置',
          detail: '在当前 Windows 账户下读取并加密保存。不替换当前默认项，不会发送请求。',
          onTap: () => Navigator.pop(ctx, 'api'),
        ),
      ]),
    );
    if (kind == null || !mounted) return;
    if (kind == 'api') {
      if (!await confirm(context, '复制旧版翻译配置和密钥？', '只复制本机账户可解密的配置。旧版默认项不会自动启用。', '复制')) return;
      final previousVault = Vault(previous, widget.desktop.protect)..load();
      if (previousVault.profiles.isEmpty) throw const FormatException('没有可复制的旧版翻译配置。');
      final current = Vault(desk.paths, widget.desktop.protect)..load();
      final count = await current.merge(previousVault);
      result = '已复制 $count 套配置，当前默认项不变。';
      return;
    }
    if (!await File(previous.library).exists()) throw const FormatException('没有找到旧版片库。');
    final old = Profile.read(previous)..bind(desk.catalog);
    if (!mounted) return;
    if (kind == 'settings') {
      if (!await confirm(
        context,
        '使用 $label 的设置？',
        '将替换新版偏好，包括 ${old.custom.length} 个自定义源和 BT 播放确认选项。不合并密钥。',
        '使用旧版设置',
      ))
        return;
      await desk.cancelWarmup();
      desk.net.cancelCovers();
      await desk.catalog.prepareDirectory(old.enabled);
      await prefs.importSettings(old);
      desk.net.resetConnections();
      desk.refreshSources();
      widget.onAppearance(old.light);
      result = '已应用旧版设置。';
      return;
    }
    if (!await confirm(
      context,
      '合并旧版收藏和进度？',
      '旧版有 ${old.watchlist.length} 部想看、${old.history.length} 条观看记录、${old.frames.length} 张留影。不会替换设置或复制 API 密钥。',
      '合并',
    ))
      return;
    final skipped = await prefs.mergeLibrary(old);
    desk.invalidateBt();
    result = skipped == 0 ? '已合并，旧版数据保持不变。' : '已合并，跳过 $skipped 张缺失、同名或超过 128 MiB 的留影。';
  }

  List<Widget> _projection() => [
    Toggle(
      '电影刊物 · 浅色',
      prefs.light,
      (light) => setState(() => widget.onAppearance(light)),
      detail: '${desktopModifier}1 深色，${desktopModifier}2 浅色。',
    ),
    ActionRow(
      '首选画质',
      detail: !prefs.qualityPicked
          ? '默认优先 1080p，显示所有影片。'
          : prefs.locked
          ? '只显示已核实的 ${qualityName(prefs.tier)} 影片。'
          : '自动匹配，显示所有影片。',
      onTap: () => Navigator.pop(context, 'quality'),
    ),
    ActionRow('按画质找片', detail: '查看各档位片单，核对更多影片。', onTap: () => Navigator.pop(context, 'quality')),
    Toggle('提前准备片头', prefs.warmup, (on) {
      _set(() => prefs.warmup = on);
      if (!on) unawaited(desk.cancelWarmup());
    }, detail: '停在海报上时，预读一部影片的片头或前两个分片。'),
    const Section('字幕与翻译'),
    Toggle(
      '自动选择字幕',
      prefs.showChineseSubtitles,
      (on) => _set(() => prefs.showChineseSubtitles = on),
      detail: '简体中文优先，其次是其他中文和 CC。',
    ),
    Toggle(
      '文字字幕自动翻译',
      prefs.translateCaptions,
      (on) => _set(() => prefs.translateCaptions = on),
      detail: '没有中文字幕时，用已启用的默认 API 预译内封、随片或外挂的外语文字字幕。',
    ),
    ActionRow(
      '字幕翻译 API',
      detail: '配置或管理服务商、模型和密钥。',
      onTap: () => _act(() => showApiSettings(context, Vault(desk.paths, widget.desktop.protect))),
    ),
    ActionRow('随机放映', detail: '从想看里抽一部 · ${desktopModifier}R', onTap: () => Navigator.pop(context, 'random')),
  ];

  List<Widget> _sources() => [
    ActionRow(
      '网络加速',
      detail: '选择片源、海报和视频线路，查看各站连接耗时。',
      onTap: () => sideSheet<void>(context, (ctx) => _NetworkPanel(desk)),
    ),
    ActionRow('搜索片源', detail: '已选 ${desk.enabled.length} 个来源', onTap: () => Navigator.pop(context, 'sites')),
    const Hint('实时站点按片名查找，已编目站点只接收匹配的影片编号。精选海报按需联网加载。'),
    const Section('自定义来源'),
    Row(
      children: [
        TextButton.icon(onPressed: _addSource, icon: const Icon(Icons.add), label: const Text('添加片源')),
        TextButton(onPressed: () => Navigator.pop(context, 'import'), child: const Text('导入片源配置')),
      ],
    ),
    for (final rule in prefs.custom)
      ActionRow(
        rule.name,
        detail: Uri.parse(rule.url).host,
        trailing: TextButton(
          onPressed: busy
              ? null
              : () => _act(
                  () => desk.saveSources(
                    {...prefs.enabled}..remove(rule.id),
                    prefs.archive,
                    [...prefs.custom]..remove(rule),
                  ),
                ),
          child: const Text('移除'),
        ),
      ),
  ];

  List<Widget> _privacy() => [
    ActionRow(
      '跨设备同步',
      detail: '观看进度、想看和偏好。默认关闭，使用自己的存储空间。',
      icon: Icons.sync_rounded,
      onTap: () => _act(() async {
        await showSyncSettings(context, prefs);
      }),
    ),
    ActionRow(
      '迁移翻译 API',
      detail: '用口令保护配置，导入前核对服务地址。',
      icon: Icons.key_rounded,
      onTap: () => _act(() => showPortableSettings(context, desk.paths, desktop: widget.desktop)),
    ),
    Toggle(
      '记住观看进度',
      prefs.remember,
      (on) => _set(() {
        prefs.remember = on;
        if (!on) desk.clearOnline();
      }),
      detail: '下次提前 5 秒续播，同时记录最近搜索和留影时刻。',
    ),
    ActionRow(
      '清空观看与搜索记录',
      detail: '保留电影、截图原件和想看。',
      onTap: () => _act(() async {
        if (!await confirm(context, '清空观看与搜索记录？', '会移除进度、留影时间标记和搜索词。', '清空')) return;
        prefs.clearRecords();
        desk.clearOnline();
        await prefs.save();
        result = '记录已清空。';
      }),
    ),
    ActionRow(
      '我的留影',
      detail: '共 ${prefs.frames.length} 个时间标记，最多保留 500 个。',
      onTap: () => Navigator.pop(context, 'history'),
    ),
    ActionRow(
      '清理封面缓存',
      detail: '精选封面最多 96 MiB，保留 7 天。第三方搜索结果不写入磁盘。',
      onTap: () => _act(() async {
        await desk.net.clearCovers();
        PaintingBinding.instance.imageCache.clear();
      }, success: '封面缓存已清理。'),
    ),
    if (!desk.paths.macOS) ...[
      ActionRow('从 Togata 2.0 导入', detail: '分别选择片库与历史、放映设置或加密 API 配置。', onTap: () => _act(_importTogata2)),
      if (Profile.previousNext(desk.paths, Platform.environment['LOCALAPPDATA']) case final previous?)
        ActionRow(
          '从 Next 测试版导入',
          detail: '把之前存在本机的测试版资料按项导入，不改旧目录。',
          onTap: () => _act(() => _importPrevious(previous, 'Next 测试版')),
        ),
    ],
    const Section('本机数据目录'),
    SelectableText(desk.paths.profile),
    if (desk.paths.linkedProfile) const Hint('当前版本引用上面的资料目录。清理旧程序前，请确认没有删掉它正在使用的资料。'),
    const Hint('手动添加的链接可能含访问参数，请勿公开个人资料文件。'),
  ];

  String get _updateLabel {
    if (busy) return '取消';
    if (version == null) return '检查更新';
    final updater = update;
    if (updater is AppleUpdate) return '查看 $version 发布页';
    if (updater is WindowsUpdate && updater.preparedDirectory != null) return '重启并更新';
    return '更新到 $version';
  }

  List<Widget> _about() => [
    Section('Togata ${update.currentVersion}'),
    Hint(
      desk.paths.macOS
          ? 'macOS    /    Flutter、Rust、libmpv 与 VideoToolbox'
          : 'Windows x64    /    Flutter、Rust、libmpv 与 D3D11',
    ),
    if (download != null) LinearProgressIndicator(value: download),
    if (update.notes.isNotEmpty) Hint(update.notes),
    FilledButton(onPressed: busy ? update.cancel : () => _act(_update), child: Text(_updateLabel)),
    Hint(
      desk.paths.macOS
          ? '只检查 macOS 正式版。到发布页手动下载，退出 Togata 后替换应用。'
          : '只检查正式发布的 Windows x64 便携版。新版解压到当前目录旁，继续引用原资料目录，不搬动或删除资料。',
    ),
    const Section('电影按键'),
    Hint(
      '${desktopModifier}K 或 / 搜索 · ${desktopModifier}B BT 片库 · ${desktopModifier}O 打开\n空格 暂停 · J / L 跳 10 秒 · ↑ / ↓ 音量 · M 静音\nF 全屏 · S 留影 · C 字幕 · I 信息 · , / . 倍速',
    ),
    const Section('内容与许可'),
    for (final name in ['CREDITS.md', 'CATALOG-CREDITS.md', 'fonts/OFL.txt'])
      ActionRow(
        switch (name) {
          'CREDITS.md' => '影片署名',
          'CATALOG-CREDITS.md' => '片库与海报来源',
          _ => '得意黑字体许可',
        },
        onTap: () => _act(() async {
          final text = await File(desk.paths.asset(name)).readAsString();
          if (mounted) await sideSheet<void>(context, (ctx) => Panel.list('内容与许可', [SelectableText(text)]));
        }),
      ),
    Hint(
      desk.paths.macOS
          ? '应用随附许可位于 Togata.app/Contents/Resources/licenses。libmpv 由本机安装提供。'
          : '播放器和其他依赖的许可位于程序目录内的 licenses 文件夹。',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    const tabs = ['放映', '片源', '存储与隐私', '关于'];
    return Panel.list('片源与设置', [
      Row(
        children: [
          for (final (i, label) in tabs.indexed)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Pill(label, i == tab, () {
                if (!busy)
                  setState(() {
                    tab = i;
                    result = '';
                  });
              }),
            ),
        ],
      ),
      const SizedBox(height: 18),
      if (result.isNotEmpty) Hint(result, warning: !ok),
      ...switch (tab) {
        0 => _projection(),
        1 => _sources(),
        2 => _privacy(),
        _ => _about(),
      },
    ]);
  }
}

class _NetworkPanel extends StatefulWidget {
  const _NetworkPanel(this.desk);
  final FilmDesk desk;
  @override
  State<_NetworkPanel> createState() => _NetworkPanelState();
}

class _NetworkPanelState extends State<_NetworkPanel> {
  late final rules = {...widget.desk.profile.networkRules};
  late BtNetwork bt = widget.desk.profile.btNetwork;
  final expanded = <String>{};
  static const names = ['跟随系统', '自动择优', '直连'];
  final failures = <String, String>{};
  String? testing;
  bool saving = false;
  String? saveError;

  Future<void> _test(String host) async {
    setState(() {
      testing = host;
      failures.remove(host);
    });
    try {
      await widget.desk.net.testDirect(host);
    } on TlsException {
      failures[host] = 'TLS 握手失败，未采用此地址。';
    } catch (e) {
      failures[host] = errorText(e);
    } finally {
      if (mounted) setState(() => testing = null);
    }
  }

  Future<void> _save() async {
    setState(() => saving = true);
    try {
      await widget.desk.saveNetworkRules({...rules}, bt: bt);
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted)
        setState(() {
          saving = false;
          saveError = errorText(e);
        });
    }
  }

  Widget _row(String key, String label, {String? group}) {
    final current = rules[key] ?? (group == null ? 0 : rules['group:$group'] ?? 0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 14, bottom: 8),
          child: Text(
            label,
            style: group == null ? headline(19) : const TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final (i, value) in names.indexed)
              Pill(
                value,
                current == i,
                () => setState(() {
                  rules[key] = i;
                  if (group == null && key != CatalogWeb.hlsRule) {
                    for (final host in widget.desk.net.groups[label]!) rules.remove(host);
                  }
                }),
              ),
            if (group != null && rules.containsKey(key))
              TextButton(onPressed: () => setState(() => rules.remove(key)), child: const Text('用分组')),
            if (group != null && current != 0 && widget.desk.net.canTestDirect(key))
              TextButton(
                onPressed: testing == null && !saving ? () => _test(key) : null,
                child: Text(testing == key ? '测试中…' : '测试直连'),
              ),
          ],
        ),
        if (group != null) Hint('已生效 · ' + widget.desk.net.reading(key)),
        if (failures.containsKey(key)) Hint(failures[key]!, warning: true),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Panel.list(
    '网络加速',
    [
      const Hint('默认跟随系统。自动择优比较正常请求的响应耗时，直连只走直连。两种模式都可能让站点看到你的直连出口 IP。保存后对新请求生效。'),
      Wrap(
        spacing: 6,
        children: [
          TextButton.icon(
            onPressed: () => setState(() {
              for (final group in widget.desk.net.groups.keys) {
                rules['group:$group'] = 1;
              }
            }),
            icon: const Icon(Icons.bolt_rounded),
            label: const Text('内置分组自动择优'),
          ),
          TextButton(
            onPressed: () => setState(() {
              for (final group in widget.desk.net.groups.entries) {
                rules.remove('group:${group.key}');
                for (final host in group.value) rules.remove(host);
              }
              rules.remove(CatalogWeb.hlsRule);
            }),
            child: const Text('恢复系统线路'),
          ),
          TextButton.icon(
            onPressed: () => setState(() {}),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('刷新读数'),
          ),
        ],
      ),
      const Hint('快捷择优保留单独设置的域名。保存后可展开片源、BT 目录或海报，测试直连只建立加密连接。'),
      for (final group in widget.desk.net.groups.entries) ...[
        _row('group:${group.key}', group.key),
        TextButton(
          onPressed: () => setState(() {
            if (!expanded.remove(group.key)) expanded.add(group.key);
          }),
          child: Text(expanded.contains(group.key) ? '收起域名' : '逐个域名设置 · ${group.value.length}'),
        ),
        if (expanded.contains(group.key))
          for (final host in group.value) _row(host, host, group: group.key),
      ],
      _row(CatalogWeb.hlsRule, '其他 HLS'),
      const Hint('适用于未列出域名的播放清单，包括自定义来源。后续分片和字幕沿用清单线路。'),
      BtNetworkControls(bt, (value) => setState(() => bt = value), saving: saving),
    ],
    footer: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (saveError != null) Hint(saveError!, warning: true),
        FilledButton(
          onPressed: saving || testing != null ? null : _save,
          child: Text(saving ? '正在保存…' : '保存线路规则'),
        ),
      ],
    ),
  );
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
    final updates = desk.index.survey(desk.catalog, desk.enabled, profile.custom, automatic: false);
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
      const Hint('默认优先 1080p，显示所有影片。固定档位后，只展示有这档实测画质的电影。'),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final tier in [0, 2160, 1440, 1080, 720])
            Pill(
              tier == 0 ? '自动' : qualityName(tier),
              profile.qualityPicked && profile.tier == tier,
              () => _choose(tier),
            ),
        ],
      ),
      TextButton(onPressed: () => _choose(1080, locked: false), child: const Text('恢复默认匹配')),
      const Section('按画质找片'),
      for (final tier in [2160, 1440, 1080, 720])
        ActionRow(
          qualityName(tier),
          detail: '${counts[tier]?.length ?? 0} 部已核实',
          onTap: () => widget.browse(tier),
        ),
      if (status.isNotEmpty) Hint(status),
      if (desk.catalog.enabledRules(desk.enabled, custom: profile.custom).any((r) => !r.isStation))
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
