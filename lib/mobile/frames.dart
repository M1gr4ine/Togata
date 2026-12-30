import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../profile.dart' show Frame;
import '../ui/settings_ui.dart';
import '../ui/theme.dart';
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
      appBar: AppBar(
        title: Text('我的留影', style: headline(22)),
        backgroundColor: context.ground,
        actions: [Padding(padding: const EdgeInsets.only(right: 16), child: Hint('${items.length} 张'))],
      ),
      body: SafeArea(
        child: items.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.photo_library_outlined, size: 38, color: context.muted),
                      const SizedBox(height: 12),
                      const Hint('播放时点「留影」，在这里查看画面和时间标记。'),
                    ],
                  ),
                ),
              )
            : LayoutBuilder(
                builder: (context, bounds) {
                  final textSize = MediaQuery.textScalerOf(context).scale(14);
                  final columns = textSize > 19 && bounds.maxWidth < 480
                      ? 1
                      : (bounds.maxWidth / 260).ceil().clamp(2, 6);
                  final width = (bounds.maxWidth - 32 - 8 * (columns - 1)) / columns;
                  return GridView.builder(
                    padding: const EdgeInsets.all(16),
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: columns,
                      mainAxisSpacing: 16,
                      crossAxisSpacing: 8,
                      mainAxisExtent: width * 9 / 16 + textSize * 3 + 6,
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
                                child: SettingsButton(
                                  '选线路回到这一刻',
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
                            Text(frame.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                            Text(_time(frame), style: TextStyle(fontSize: 12, color: context.muted)),
                          ],
                        ),
                      );
                    },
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

  String _label(Frame frame) => '${frame.title} · ${_time(frame)}';

  String _time(Frame frame) {
    final seconds = frame.position.floor();
    String two(int value) => value.toString().padLeft(2, '0');
    final time = '${two(seconds ~/ 3600)}:${two(seconds ~/ 60 % 60)}:${two(seconds % 60)}';
    return time;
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
