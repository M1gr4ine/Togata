import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../ui/theme.dart';
import 'library.dart';
import 'widgets.dart';

class MobileApp extends StatelessWidget {
  const MobileApp({required this.library, super.key});
  final MobileLibrary library;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: library,
    builder: (context, _) => MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Togata',
      theme: magazineTheme(library.profile.light),
      home: _MobileHome(library),
    ),
  );
}

class _MobileHome extends StatefulWidget {
  const _MobileHome(this.library);
  final MobileLibrary library;
  @override
  State<_MobileHome> createState() => _MobileHomeState();
}

class _MobileHomeState extends State<_MobileHome> {
  MobileLibrary get library => widget.library;
  final search = TextEditingController();
  Timer? debounce;
  int tab = 0, page = 1;
  bool btMode = false, btLoading = false;
  BtCatalog? bt;
  String query = '', scope = '精选', genre = '', region = '', period = '', error = '';
  List<Film> films = const [];
  List<BtTitle> torrents = const [];
  static const pageSize = 24;
  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    debounce?.cancel();
    search.dispose();
    super.dispose();
  }

  void _refresh() {
    if (btMode) {
      torrents = bt?.browse(BtFilter(query: query, genre: genre, region: region, period: period)) ?? [];
    } else {
      films = library.browse(scope: scope, query: query, genre: genre, region: region, period: period);
    }
    final count = btMode ? torrents.length : films.length;
    page = page.clamp(1, (count / pageSize).ceil().clamp(1, 999999));
  }

  void _change(VoidCallback action) => setState(() {
    action();
    page = 1;
    _refresh();
  });
  Future<void> _switchBt(bool value) async {
    _change(() => btMode = value);
    if (!value || bt != null || btLoading) return;
    setState(() {
      btLoading = true;
      error = '';
    });
    try {
      final loaded = await library.torrents();
      if (mounted)
        setState(() {
          bt = loaded;
          btLoading = false;
          _refresh();
        });
    } catch (e) {
      if (mounted)
        setState(() {
          btLoading = false;
          error = 'BT 目录加载失败：$e';
        });
    }
  }

  void _detail(Film film, {BtTitle? torrent}) =>
      Navigator.of(context)
          .push(MaterialPageRoute<void>(builder: (_) => MobileDetail(library, film, torrent: torrent)));
  Future<void> _action(Future<void> Function() action) async {
    try {
      await action();
      if (mounted) setState(_refresh);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('保存失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Togata', style: TextStyle(fontFamily: displayFont, fontSize: 28)),
      actions: [
        IconButton(tooltip: '搜索片库', onPressed: () => setState(() => tab = 1), icon: const Icon(Icons.search)),
      ],
    ),
    body: SafeArea(
      child: switch (tab) {
        0 => _discovery(),
        1 => _library(),
        2 => _saved(),
        _ => _settings(),
      },
    ),
    bottomNavigationBar: NavigationBar(
      selectedIndex: tab,
      onDestinationSelected: (v) => setState(() => tab = v),
      destinations: const [
        NavigationDestination(
          icon: Icon(Icons.explore_outlined),
          selectedIcon: Icon(Icons.explore),
          label: '发现',
        ),
        NavigationDestination(
          icon: Icon(Icons.video_library_outlined),
          selectedIcon: Icon(Icons.video_library),
          label: '片库',
        ),
        NavigationDestination(
          icon: Icon(Icons.bookmark_border),
          selectedIcon: Icon(Icons.bookmark),
          label: '想看',
        ),
        NavigationDestination(
          icon: Icon(Icons.person_outline),
          selectedIcon: Icon(Icons.person),
          label: '我的',
        ),
      ],
    ),
  );
  Widget _discovery() => ListView(
    padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
    children: [
      Text('电影刊物', style: headline(34)),
      const SizedBox(height: 8),
      Text('为下一场电影，留一点时间。', style: TextStyle(color: context.muted)),
      const SizedBox(height: 26),
      Row(
        children: [
          Expanded(child: Text('本期放映', style: headline(23))),
          TextButton(onPressed: () => setState(() => tab = 1), child: const Text('浏览片库')),
        ],
      ),
      const SizedBox(height: 12),
      _shelf(library.catalog.spotlight.take(12).toList()),
      const SizedBox(height: 26),
      Text('精选电影', style: headline(23)),
      const SizedBox(height: 12),
      _shelf(library.catalog.featured.take(18).toList()),
    ],
  );
  Widget _shelf(List<Film> items) => SizedBox(
    height: 218,
    child: ListView.separated(
      scrollDirection: Axis.horizontal,
      itemCount: items.length,
      separatorBuilder: (_, _) => const SizedBox(width: 12),
      itemBuilder: (context, index) =>
          SizedBox(width: 112, child: MobilePoster(library, items[index], () => _detail(items[index]))),
    ),
  );
  Widget _pick(String label, String selected, Map<String, String> choices, ValueChanged<String> select) =>
      PopupMenuButton<String>(
        tooltip: label,
        onSelected: (v) => _change(() => select(v)),
        itemBuilder: (_) => [
          for (final entry in choices.entries) PopupMenuItem(value: entry.key, child: Text(entry.value)),
        ],
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 9),
          child: Text(
            '$label  ${choices[selected] ?? selected}  ▾',
            style: TextStyle(color: selected.isEmpty ? context.ink : context.accent, fontSize: 12),
          ),
        ),
      );
  Future<void> _jump(int pages) async {
    final value = await showDialog<int>(
      context: context,
      builder: (_) => _PageJump(page: page, pages: pages),
    );
    if (value != null && mounted) setState(() => page = value);
  }

  Widget _pagination(int pages) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      IconButton(
        tooltip: '上一页',
        visualDensity: VisualDensity.compact,
        onPressed: page > 1 ? () => setState(() => page--) : null,
        icon: const Icon(Icons.chevron_left),
      ),
      TextButton(onPressed: () => _jump(pages), child: Text('$page / $pages')),
      IconButton(
        tooltip: '下一页',
        visualDensity: VisualDensity.compact,
        onPressed: page < pages ? () => setState(() => page++) : null,
        icon: const Icon(Icons.chevron_right),
      ),
    ],
  );

  Widget _library() {
    final count = btMode ? torrents.length : films.length;
    final pages = (count / pageSize).ceil(), start = (page - 1) * pageSize;
    final visible = (count - start).clamp(0, pageSize);
    return CustomScrollView(
      key: ValueKey('library-$btMode-$page'),
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(child: Text('片库', style: headline(28))),
                    Text('$count 部', style: TextStyle(color: context.muted)),
                    if (pages > 1) _pagination(pages),
                  ],
                ),
                const SizedBox(height: 12),
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('普通片库')),
                    ButtonSegment(value: true, label: Text('BT 目录')),
                  ],
                  selected: {btMode},
                  onSelectionChanged: (selection) => _switchBt(selection.single),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: search,
                  decoration: InputDecoration(
                    hintText: btMode ? '搜索 BT 片名、原名或年份' : '搜索片名、原名、导演或年份',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: IconButton(
                      tooltip: '清除搜索',
                      icon: const Icon(Icons.close),
                      onPressed: () {
                        debounce?.cancel();
                        search.clear();
                        _change(() => query = '');
                      },
                    ),
                  ),
                  onChanged: (value) {
                    debounce?.cancel();
                    debounce = Timer(const Duration(milliseconds: 220), () {
                      if (mounted) _change(() => query = value.trim());
                    });
                  },
                ),
                const SizedBox(height: 7),
                Wrap(
                  spacing: 1,
                  children: [
                    if (!btMode)
                      _pick('范围', scope, const {
                        '精选': '精选',
                        '随附片库': '随附片库',
                        '典藏': '典藏',
                        '外网': '外网',
                      }, (v) => scope = v),
                    _pick('类型', genre, const {
                      '': '全部',
                      '剧情': '剧情',
                      '动作': '动作',
                      '科幻': '科幻',
                      '喜剧': '喜剧',
                      '纪录': '纪录',
                      '动画': '动画',
                      '悬疑': '悬疑',
                      '爱情': '爱情',
                      '恐怖': '恐怖',
                    }, (v) => genre = v),
                    _pick('地区', region, const {
                      '': '不限',
                      '华语': '华语',
                      '日本': '日本',
                      '韩国': '韩国',
                      '美国': '美国',
                      '英国': '英国',
                      '欧美': '欧美',
                      '其他': '其他',
                    }, (v) => region = v),
                    _pick('年份', period, const {
                      '': '不限',
                      '近两年': '近两年',
                      '2020 年代': '2020 年代',
                      '2010 年代': '2010 年代',
                      '2000 年代': '2000 年代',
                      '90 年代': '90 年代',
                      '更早': '更早',
                    }, (v) => period = v),
                    TextButton(
                      onPressed: genre.isEmpty && region.isEmpty && period.isEmpty
                          ? null
                          : () => _change(() {
                              genre = region = period = '';
                            }),
                      child: const Text('清除筛选'),
                    ),
                  ],
                ),
                if (btMode)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text('BT 仅供浏览目录，暂不支持播放和核验。', style: TextStyle(color: context.muted, fontSize: 12)),
                  ),
                if (error.isNotEmpty && btMode) Text(error, style: TextStyle(color: context.accent)),
                if (btLoading && btMode) const LinearProgressIndicator(),
                if (count == 0 && !btLoading)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 40),
                    child: Center(
                      child: Text('没有找到符合条件的电影', style: TextStyle(color: context.muted)),
                    ),
                  ),
              ],
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          sliver: SliverLayoutBuilder(
            builder: (context, constraints) {
              final columns = (constraints.crossAxisExtent / 125).floor().clamp(2, 5);
              return SliverGrid.builder(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  mainAxisSpacing: 14,
                  crossAxisSpacing: 12,
                  childAspectRatio: .55,
                ),
                itemCount: visible,
                itemBuilder: (context, index) {
                  if (btMode) {
                    final title = torrents[start + index];
                    return MobilePoster(library, title.film, () => _detail(title.film, torrent: title));
                  }
                  final film = films[start + index];
                  return MobilePoster(library, film, () => _detail(film));
                },
              );
            },
          ),
        ),
        if (pages > 1)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 18),
              child: Center(child: _pagination(pages)),
            ),
          ),
      ],
    );
  }

  Widget _saved() => ListenableBuilder(
    listenable: library,
    builder: (context, _) {
      final items = library.profile.watchlist;
      return CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 22),
              child: Text('想看', style: headline(28)),
            ),
          ),
          if (items.isEmpty) const SliverFillRemaining(child: Center(child: Text('还没有加入想看的电影'))),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            sliver: SliverGrid.builder(
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 165,
                mainAxisSpacing: 14,
                crossAxisSpacing: 12,
                childAspectRatio: .55,
              ),
              itemCount: items.length,
              itemBuilder: (context, index) =>
                  MobilePoster(library, items[index], () => _detail(items[index])),
            ),
          ),
        ],
      );
    },
  );
  Widget _settings() => ListenableBuilder(
    listenable: library,
    builder: (context, _) => ListView(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 28),
      children: [
        Text('我的', style: headline(28)),
        const SizedBox(height: 18),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('浅色外观'),
          value: library.profile.light,
          onChanged: (v) => _action(() => library.setLight(v)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('在线海报'),
          subtitle: const Text('允许加载片库中的在线封面，可能产生网络流量。'),
          value: library.coversEnabled,
          onChanged: (v) => _action(() => library.setCovers(v)),
        ),
        if (library.coversEnabled) ...[
          const SizedBox(height: 8),
          Text('海报线路', style: headline(18)),
          const SizedBox(height: 8),
          SegmentedButton<int>(
            segments: const [
              ButtonSegment(value: 0, label: Text('默认')),
              ButtonSegment(value: 1, label: Text('自动择优')),
              ButtonSegment(value: 2, label: Text('直连')),
            ],
            selected: {library.coverRoute},
            onSelectionChanged: (selection) => _action(() => library.setCoverRoute(selection.single)),
          ),
          const SizedBox(height: 8),
          Text('自动择优和直连可能让海报站点看到你的直连出口 IP。', style: TextStyle(color: context.muted, fontSize: 12)),
        ],
        const Divider(height: 32),
        Row(
          children: [
            Expanded(child: Text('打开记录', style: headline(23))),
            if (library.opened.isNotEmpty)
              TextButton(onPressed: () => _action(library.clearOpened), child: const Text('清空')),
          ],
        ),
        Text('系统播放器不回传进度，以下是打开记录。', style: TextStyle(color: context.muted, fontSize: 12)),
        if (library.opened.isEmpty)
          const Padding(padding: EdgeInsets.symmetric(vertical: 24), child: Text('暂无打开记录')),
        for (final film in library.opened)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(film.title),
            subtitle: Text(film.year > 0 ? '${film.year}' : '已打开'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _detail(film),
          ),
        if (library.profile.history.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text('已有观看记录', style: headline(22)),
          for (final view in library.profile.history)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(view.film.title),
              onTap: () => _detail(view.film),
            ),
        ],
        const SizedBox(height: 20),
        Text('BT 目录仅浏览。系统播放器是否支持具体格式取决于设备。', style: TextStyle(color: context.muted, fontSize: 12)),
      ],
    ),
  );
}

class _PageJump extends StatefulWidget {
  const _PageJump({required this.page, required this.pages});
  final int page, pages;

  @override
  State<_PageJump> createState() => _PageJumpState();
}

class _PageJumpState extends State<_PageJump> {
  late final input = TextEditingController(text: '${widget.page}');

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('跳转页码'),
    content: TextField(
      key: const ValueKey('page-input'),
      controller: input,
      autofocus: true,
      keyboardType: TextInputType.number,
      decoration: InputDecoration(labelText: '1 – ${widget.pages}'),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      TextButton(
        onPressed: () {
          final next = int.tryParse(input.text);
          if (next != null && next >= 1 && next <= widget.pages) Navigator.pop(context, next);
        },
        child: const Text('跳转'),
      ),
    ],
  );
}
