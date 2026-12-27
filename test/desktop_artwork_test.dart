import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/artwork.dart';
import 'package:togata/ui/theme.dart';

class _Desk extends Fake implements FilmDesk {
  _Desk(this.catalog, this.net, this.profile);
  @override
  final Catalog catalog;
  @override
  final CatalogWeb net;
  @override
  final Profile profile;
  @override
  Paths get paths => profile.paths;
  @override
  Set<String> get enabled => profile.enabled;
}

void main() {
  testWidgets('普通搜索合并 BT 历史后复用缓存海报，仍遵守在线图片限制', (tester) async {
    final directory = Film(id: 'online:one', title: '同一影片', year: 2024, indexed: true, origin: 'Community');
    final history = directory.copyWith(id: 'bt-film:one', imdb: 'tt1234567');
    final movie = mergeFilms([directory, history], query: '同一影片').single;
    expect(movie.id, directory.id);
    const url = 'https://images.metahub.space/poster/medium/tt1234567/img';
    final requests = <String>[];
    final temp = (await tester.runAsync(() => Directory.systemTemp.createTemp('togata-artwork-')))!;
    addTearDown(() => temp.delete(recursive: true));
    final catalog = (await tester.runAsync(() => Catalog.open(p.absolute('content'))))!;
    final net = CatalogWeb(
      {},
      p.join(temp.path, 'posters'),
      transport: (uri, _, _) async {
        requests.add(uri.toString());
        final bytes = await File('content/images/charge-poster.jpg').readAsBytes();
        return (status: 200, headers: {'cache-control': 'max-age=60'}, bytes: bytes);
      },
    );
    addTearDown(net.dispose);
    await tester.runAsync(() => net.cover(url));

    Future<void> show({bool setup = true, bool offline = false}) async {
      final profile = Profile(Paths(p.absolute('.'), temp.path, offlineCovers: offline));
      if (setup) profile.selectedSites = {'fixture'};
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Scaffold(body: Artwork(_Desk(catalog, net, profile), movie)),
        ),
      );
    }

    await show(setup: false);
    expect(find.byType(Image), findsNothing);
    await show();
    final image = tester.widget<Image>(find.byType(Image)).image as ResizeImage;
    expect(image.imageProvider, isA<MemoryImage>());
    await show(offline: true);
    expect(find.byType(Image), findsNothing);
    expect(requests, [url]);
  });
}
