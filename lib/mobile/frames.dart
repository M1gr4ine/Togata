import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../profile.dart' show Frame;
import 'library.dart';
import 'widgets.dart';

/// Screenshots are private files on this device. Only display names validated
/// by Frame, even when a legacy library has been manually edited.
class MobileFrames extends StatelessWidget {
  const MobileFrames(this.library, {super.key});

  final MobileLibrary library;

  @override
  Widget build(BuildContext context) {
    final items = library.profile.frames.where((frame) => frame.valid).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('我的留影')),
      body: SafeArea(
        child: items.isEmpty
            ? const Center(child: Text('在播放时留影，画面和时间标记会出现在这里。'))
            : GridView.builder(
                padding: const EdgeInsets.all(16),
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 360,
                  mainAxisSpacing: 16,
                  crossAxisSpacing: 12,
                  childAspectRatio: 1.24,
                ),
                itemCount: items.length,
                itemBuilder: (context, index) {
                  final frame = items[index];
                  final label = _label(frame);
                  return InkWell(
                    onTap: () => Navigator.push<void>(
                      context,
                      MaterialPageRoute<void>(
                        builder: (detail) => Scaffold(
                          appBar: AppBar(title: Text(label, overflow: TextOverflow.ellipsis)),
                          body: Center(
                            child: InteractiveViewer(maxScale: 6, child: _image(frame, thumbnail: false)),
                          ),
                          bottomNavigationBar: SafeArea(
                            minimum: const EdgeInsets.all(12),
                            child: FilledButton.icon(
                              icon: const Icon(Icons.play_arrow_rounded),
                              label: const Text('选线路回到这一刻'),
                              onPressed: () => _returnToFilm(detail, frame),
                            ),
                          ),
                        ),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: _image(frame, thumbnail: true),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
                      ],
                    ),
                  );
                },
              ),
      ),
    );
  }

  void _returnToFilm(BuildContext context, Frame frame) {
    final profile = library.profile;
    final film = frame.find([
      ...profile.imports,
      ...profile.history.map((item) => item.film),
      ...library.opened,
      ...profile.watchlist,
      ...library.catalog.films,
      ...library.catalog.browse(
        filter: const CatalogFilter(scope: '外网'),
        enabled: library.enabled,
      ),
    ]);
    if (film == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('片库中没有找到同一剪辑，请重新导入或启用原片源。')));
      return;
    }
    // Use the usual route picker. Looking at a frame never starts a transfer.
    Navigator.push<void>(
      context,
      MaterialPageRoute<void>(builder: (_) => MobileDetail(library, film, frame: frame)),
    );
  }

  String _label(Frame frame) {
    final seconds = frame.position.floor();
    String two(int value) => value.toString().padLeft(2, '0');
    final time = '${two(seconds ~/ 3600)}:${two(seconds ~/ 60 % 60)}:${two(seconds % 60)}';
    return '${frame.title} · $time';
  }

  Widget _image(Frame frame, {required bool thumbnail}) {
    const missing = Center(child: Text('原图已移除'));
    final file = frame.file(library.paths);
    if (FileSystemEntity.typeSync(file.path, followLinks: false) != FileSystemEntityType.file ||
        FileSystemEntity.typeSync(file.parent.path, followLinks: false) != FileSystemEntityType.directory) {
      return missing;
    }
    return Image.file(
      file,
      fit: thumbnail ? BoxFit.cover : BoxFit.contain,
      cacheWidth: thumbnail ? 600 : null,
      errorBuilder: (context, error, stack) => missing,
    );
  }
}
