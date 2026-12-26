import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/mobile/frames.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/playback_session.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/profile.dart' show Frame;

void main() {
  late Directory tmp;
  late MobileLibrary library;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('togata-frames-');
    library = await MobileLibrary.open(p.absolute('content'), tmp.path);
  });
  tearDownAll(() async {
    await library.shutdown();
    await tmp.delete(recursive: true);
  });

  test('留影拒绝无效名称和已有文件，不调用截图或覆盖内容', () async {
    final film = Film(id: 'frame-boundary', title: '边界样片');
    Frame named(String name) => Frame(name, film.id, film.identity, film.title, 0, 1, 2, DateTime(2001));
    var called = false;
    Future<void> capture(String path) async {
      called = true;
    }

    await expectLater(
      captureMobileFrame(library.paths, named('../outside.png'), capture),
      throwsFormatException,
    );
    expect(called, isFalse);

    final frame = named('Togata-20010101-000000-000.png');
    final file = frame.file(library.paths);
    await file.parent.create(recursive: true);
    await file.writeAsBytes([1, 2, 3]);
    await expectLater(captureMobileFrame(library.paths, frame, capture), throwsA(isA<FileSystemException>()));
    expect(called, isFalse);
    expect(await file.readAsBytes(), [1, 2, 3]);
  });

  testWidgets('留影能找回原片和精确时刻，选线路前不直接开始播放', (tester) async {
    final film = Film(id: 'local-frame-1', title: '本地样片', personal: true, durationSeconds: 200);
    final frame = Frame.capture(film, 72.875, 200);
    library.profile.imports.add(film);
    library.profile.frames.add(frame);
    await tester.pumpWidget(MaterialApp(home: MobileFrames(library)));
    await tester.tap(find.textContaining('本地样片'));
    await tester.pumpAndSettle();
    expect(find.text('原图已移除'), findsOneWidget);
    await tester.tap(find.text('选线路回到这一刻'));
    await tester.pumpAndSettle();
    final detail = tester.widget<MobileDetail>(find.byType(MobileDetail));
    expect(detail.film.id, film.id);
    expect(detail.frame?.position, 72.875);
    expect(detail.frame?.duration, 200);
    expect(find.byType(MobilePlayerPage), findsNothing);
    expect(find.textContaining('留影位置'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_back_rounded));
    await tester.pumpAndSettle();
    library.profile.imports.remove(film);
    await tester.tap(find.text('选线路回到这一刻'));
    await tester.pump();
    expect(find.textContaining('没有找到同一剪辑'), findsOneWidget);
    expect(find.byType(MobileDetail), findsNothing);
  });
}
