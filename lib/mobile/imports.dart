import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../player/bt_protection.dart';
import '../ui/bt_network.dart';
import '../ui/bt_versions_panel.dart' show mobileBtBackgroundNotice;
import '../ui/settings_ui.dart';
import '../ui/theme.dart';
import 'library.dart';
import 'player.dart';

Future<void> showMobileImports(BuildContext context, MobileLibrary library) =>
    Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => _Imports(library)));

Future<String?> pickMobileText(MobileLibrary library, {required bool sources}) async {
  final doc = await library.channel.invokeMapMethod<String, String>('pickImport', {
    'kind': sources ? 'sources' : 'playlist',
  });
  if (doc == null) return null;
  final data = doc['data'];
  if (data == null || data.contains('\x00') || utf8.encode(data).length > 4000000) {
    throw const FormatException('请选择不超过 4 MB 的 UTF-8 文本。');
  }
  return data.startsWith('\ufeff') ? data.substring(1) : data;
}

/// No basePath: a playlist cannot grant permission to read adjacent files.
List<Film> mobilePlaylist(String data) {
  final films = importPlaylist(data);
  return [
    for (final film in films)
      if (mobileVideoLink(film.sources.single.url)) film.copyWith(title: _title(film.title, '网络影片')),
  ];
}

String _title(String text, String fallback) {
  final clean = text.replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]'), '').trim();
  return clean.isEmpty ? fallback : trimLength(clean, 250);
}

class _Imports extends StatefulWidget {
  const _Imports(this.library);
  final MobileLibrary library;

  @override
  State<_Imports> createState() => _ImportsState();
}

class _ImportsState extends State<_Imports> {
  MobileLibrary get library => widget.library;
  final link = TextEditingController();
  bool busy = false;
  String status = '';

  @override
  void dispose() {
    link.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (busy) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      busy = true;
      status = '';
    });
    try {
      await action();
    } on PlatformException catch (error) {
      status = error.code == 'busy' ? '请先完成上一次文件选择。' : '请选择格式和大小符合要求的文件，并检查可用空间。';
    } on FormatException {
      status = '无法识别，请检查文件格式或播放地址。';
    } catch (_) {
      status = '无法完成操作，请检查文件权限和可用空间。';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _openLink({required bool save}) async {
    final value = link.text.trim();
    if (value.toLowerCase().startsWith('magnet:')) {
      final id = btMagnetId(value);
      if (id == null) {
        status = '磁力链接的种子标识无效。';
        return;
      }
      if (save) {
        status = '磁力链接仅用于播放，请点「播放」。';
        return;
      }
      await _playBt(id, '磁力影片', value, local: false);
      return;
    }
    if (!mobileVideoLink(value)) {
      status = '请输入公网 HTTPS 视频直链、M3U8 网址或有效磁力链接。';
      return;
    }
    final film = importMovie(value);
    final movie = film.copyWith(title: _title(film.title, '网络影片'));
    if (save) {
      await _add([movie]);
      if (mounted) link.clear();
    } else {
      await playMobile(context, library, movie, movie.sources);
    }
  }

  Future<void> _playBt(String id, String title, String input, {required bool local}) async {
    if (library.profile.btRestriction() case final reason?) {
      status = reason;
      return;
    }
    List<String>? mirrors = const [];
    final consent = await showDialog<List<String>>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: const Text('确认 BT 播放'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('将连接 BT 节点，其他节点可看到你的 IP，可能上传分片并消耗流量。$mobileBtBackgroundNotice'),
            if (library.profile.effectiveBtNetwork.webSeed) BtMirrorField((urls) => mirrors = urls),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
          FilledButton(
            onPressed: () {
              if (mirrors != null) Navigator.pop(dialog, mirrors);
            },
            child: const Text('开始播放'),
          ),
        ],
      ),
    );
    if (consent == null || !mounted) return;
    final film = Film(id: id, title: title, personal: true, indexed: true, origin: 'Personal');
    final option = BtOption(
      name: title,
      provider: local ? '本机' : '磁力',
      quality: '',
      magnet: input,
      webSeedUrls: consent,
    );
    if (!local) link.clear();
    await playMobile(
      context,
      library,
      film,
      [MovieSource(provider: 'BT', url: option.magnet, label: option.provider)],
      versions: [option],
    );
  }

  Future<void> _add(List<Film> films) async {
    final count = await library.addMobileImports(films);
    status = count == 0 ? '影片已在个人片库中。' : '已添加 $count 部影片到个人片库。';
  }

  Future<void> _playlist() async {
    final text = await pickMobileText(library, sources: false);
    if (text == null || !mounted) return;
    final films = await Isolate.run(() => mobilePlaylist(text));
    if (!mounted) return;
    if (films.isEmpty) {
      status = '未找到可用的 HTTPS 视频直链。本机文件请单独选择。';
      return;
    }
    final hosts = films.map((film) => Uri.parse(film.sources.single.url).host).toSet();
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('导入 ${films.length} 部影片？'),
        scrollable: true,
        content: Text('来自 ${hosts.take(4).join('、')}${hosts.length > 4 ? ' 等站点' : ''}。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('导入')),
        ],
      ),
    );
    if (accepted == true && mounted) await _add(films);
  }

  Future<void> _local({required bool torrent}) async {
    final owner = library;
    final doc = await owner.channel.invokeMapMethod<String, String>('pickImport', {
      'kind': torrent ? 'torrent' : 'video',
    });
    if (doc == null) return;
    final ref = 'imports/${doc['key']}';
    final path = owner.importedMediaPath(ref, torrent: torrent);
    if (path == null) throw const FormatException();
    var retained = false;
    try {
      if (!mounted) return;
      final title = _title(p.posix.basenameWithoutExtension(doc['name'] ?? ''), torrent ? '本机种子' : '本机影片');
      if (torrent) {
        // Re-selecting the same document should resume even though its private copy has a new name.
        final id = await sha256.bind(File(path).openRead()).single;
        if (mounted) await _playBt('bt-file:$id', title, ref, local: true);
      } else {
        final film = Film(
          id: 'personal:${stableId(ref)}',
          title: title,
          personal: true,
          origin: 'Personal',
          sources: [MovieSource(label: '本机视频', url: ref)],
        );
        await _add([film]);
        retained = true;
      }
    } finally {
      // A torrent is a transient input. Never persist the chosen URI or an absolute sandbox path.
      if (!retained && owner.importedMediaPath(ref, torrent: torrent) == path) await File(path).delete();
    }
  }

  Future<void> _remove(Film film) async {
    final local = film.sources.any((s) => s.url.startsWith('imports/'));
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('从个人片库移除？'),
        content: Text(local ? '将删除应用内的视频副本，原文件仍保留。' : '仅移除片库中的影片记录。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('移除')),
        ],
      ),
    );
    if (confirmed == true && mounted) await library.removeMobileImport(film);
  }

  @override
  Widget build(BuildContext context) {
    final movies = library.profile.imports.toList();
    return Scaffold(
      appBar: AppBar(
        title: Text('打开与导入', style: headline(22)),
        backgroundColor: context.ground,
      ),
      bottomNavigationBar: status.isNotEmpty || (busy && ModalRoute.isCurrentOf(context) == true)
          ? SafeArea(
              top: false,
              minimum: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: status.isNotEmpty
                  ? Semantics(liveRegion: true, child: Hint(status))
                  : const LinearProgressIndicator(),
            )
          : null,
      body: SafeArea(
        top: false,
        child: ListView.builder(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
          itemCount: movies.length + 1,
          itemBuilder: (context, index) {
            if (index > 0) {
              final movie = movies[index - 1];
              return Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: SettingsGroup(
                  children: [
                    ListTile(
                      minTileHeight: 56,
                      title: Text(movie.title),
                      subtitle: Text(movie.sources.firstOrNull?.label ?? '暂无线路'),
                      leading: const Icon(Icons.play_circle_outline),
                      trailing: IconButton(
                        tooltip: '从片库移除',
                        onPressed: busy ? null : () => _run(() => _remove(movie)),
                        icon: const Icon(Icons.delete_outline),
                      ),
                      onTap: busy
                          ? null
                          : () => _run(() => playMobile(context, library, movie, movie.sources)),
                    ),
                  ],
                ),
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Section('链接直开'),
                SettingsGroup(
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          TextField(
                            controller: link,
                            enabled: !busy,
                            minLines: 1,
                            maxLines: 3,
                            autocorrect: false,
                            enableSuggestions: false,
                            enableIMEPersonalizedLearning: false,
                            keyboardType: TextInputType.url,
                            decoration: const InputDecoration(
                              labelText: '播放地址',
                              hintText: '粘贴磁力链接或公网 HTTPS 视频地址',
                              helperText: '仅支持磁力链接和公网 HTTPS 视频地址',
                              helperMaxLines: 2,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 10,
                            runSpacing: 6,
                            children: [
                              SettingsButton(
                                '播放',
                                onPressed: busy ? null : () => _run(() => _openLink(save: false)),
                              ),
                              OutlinedButton(
                                style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                                onPressed: busy ? null : () => _run(() => _openLink(save: true)),
                                child: const Text('保存视频网址'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const Section('本地导入'),
                SettingsGroup(
                  children: [
                    ListTile(
                      minTileHeight: 56,
                      leading: const Icon(Icons.video_file_outlined),
                      title: const Text('添加本机视频'),
                      onTap: busy ? null : () => _run(() => _local(torrent: false)),
                    ),
                    ListTile(
                      minTileHeight: 56,
                      leading: const Icon(Icons.file_open_outlined),
                      title: const Text('打开种子文件'),
                      onTap: busy ? null : () => _run(() => _local(torrent: true)),
                    ),
                    ListTile(
                      minTileHeight: 56,
                      leading: const Icon(Icons.playlist_add),
                      title: const Text('导入片单'),
                      subtitle: const Text('支持 M3U、JSON、TXT 片单，仅允许公网 HTTPS 链接'),
                      onTap: busy ? null : () => _run(_playlist),
                    ),
                  ],
                ),
                Section('个人片库 · ${movies.length}'),
                if (movies.isEmpty) const Hint('添加的视频和保存的网址会出现在这里。'),
              ],
            );
          },
        ),
      ),
    );
  }
}
