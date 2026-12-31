import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/profile.dart';

void main() {
  late Directory folder;
  late MobileLibrary library;

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('togata-mobile-records-');
    library = await MobileLibrary.open(p.absolute('content'), folder.path);
  });

  tearDown(() async {
    await library.shutdown();
    await folder.delete(recursive: true);
  });

  test('单条历史及留影标记删除持久化，清空标记保留原图和其他资料', () async {
    final first = Film(
      id: 'record:first', title: '第一部', personal: true,
      sources: [MovieSource(url: 'https://example.org/first.mp4')],
    );
    final second = Film(
      id: 'record:second', title: '第二部', personal: true,
      sources: [MovieSource(url: 'https://example.org/second.mp4')],
    );
    library.profile.record(first, 30, 600);
    library.profile.record(second, 60, 600);
    library.profile.toggle(first);
    library.profile.imports.add(first);
    final one = Frame(
      'Togata-20010101-000000-001.png',
      first.id,
      first.identity,
      first.title,
      0,
      30,
      600,
      DateTime(2001),
    );
    final two = Frame(
      'Togata-20010101-000000-002.png',
      second.id,
      second.identity,
      second.title,
      0,
      60,
      600,
      DateTime(2001),
    );
    final three = Frame(
      'Togata-20010101-000000-003.png',
      second.id,
      second.identity,
      second.title,
      0,
      70,
      600,
      DateTime(2001),
    );
    library.profile.frames.addAll([one, two, three]);
    await Directory(library.paths.frames).create(recursive: true);
    for (final frame in [one, two, three]) {
      await frame.file(library.paths).writeAsBytes([1, 2, 3]);
    }
    await library.profile.save();

    var notifications = 0;
    library.addListener(() => notifications++);
    await library.removeHistory(first);
    final removedSecond = library.profile.history.single;
    await library.removeFrame(one);
    expect(library.profile.last(first), isNull);
    expect(library.profile.last(second), isNotNull);
    expect(library.profile.frames, [two, three]);
    expect(notifications, 2);
    await library.shutdown();
    library = await MobileLibrary.open(p.absolute('content'), folder.path);
    expect(library.profile.last(first), isNull);
    expect(library.profile.last(second), isNotNull);
    expect(library.profile.frames.map((frame) => frame.name), [two.name, three.name]);
    await library.clearFrames();
    await library.shutdown();
    library = await MobileLibrary.open(p.absolute('content'), folder.path);
    expect(library.profile.frames, isEmpty);
    expect(library.profile.last(second), isNotNull);
    expect(library.profile.saved(first), isTrue);
    expect(library.profile.imports.map((film) => film.id), contains(first.id));
    for (final frame in [one, two, three]) {
      expect(await frame.file(library.paths).readAsBytes(), [1, 2, 3]);
    }
    await library.removeHistory(second);
    expect(await library.restoreHistory(removedSecond), isTrue);
    expect(library.profile.last(second)?.updated, removedSecond.updated);
    await library.removeHistory(second);
    await library.remember(second, 90000, 600000);
    expect(await library.restoreHistory(removedSecond), isFalse);
    expect(library.profile.last(second)?.position, 90);
  });

  test('撤销删除时同名同年已有另一影片，不能写入重复的同步记录', () async {
    final first = Film(id: 'film:one', title: '合成样片', year: 2026, imdb: 'tt1111111');
    final other = first.copyWith(id: 'film:two', imdb: 'tt2222222');
    library.profile.record(first, 60, 1800);
    final removed = library.profile.history.single;
    await library.removeHistory(first);
    await library.remember(other, 90000, 1800000);
    expect(library.profile.last(first), isNull);
    expect(await library.restoreHistory(removed), isFalse);
    expect(library.profile.history.single.film.id, other.id);
    expect(library.profile.last(other)?.position, 90);
  });

  test('清除封面缓存保留同目录其他内容和截图', () async {
    final cache = Directory(library.paths.cache);
    await cache.create(recursive: true);
    final cover = File(p.join(cache.path, '${'a' * 64}.poster'));
    final other = File(p.join(cache.path, 'other.cache'));
    final screenshot = File(p.join(library.paths.frames, 'Togata-20010101-000000-001.png'));
    await screenshot.parent.create(recursive: true);
    await cover.writeAsBytes(List.filled(41, 1));
    await other.writeAsString('other');
    await screenshot.writeAsBytes([1, 2, 3]);
    expect(await library.coverCacheBytes(), 41);
    await library.clearCoverCache();
    expect(await library.coverCacheBytes(), 0);
    expect(await cover.exists(), isFalse);
    expect(await other.readAsString(), 'other');
    expect(await screenshot.readAsBytes(), [1, 2, 3]);
  });

  test('记录保存失败恢复已删除内容，且不覆盖期间新观看进度', () async {
    final film = Film(id: 'record:failure', title: '测试', indexed: true);
    final other = Film(id: 'record:other', title: '另一部', indexed: true);
    final frame = Frame('Togata-20010101-000000-005.png', film.id, film.identity, film.title, 0, 30, 600, DateTime(2001));
    library.profile.record(film, 30, 600);
    library.profile.record(other, 60, 600);
    library.profile.frames.add(frame);
    final target = Directory(library.paths.library);
    await target.create();

    await expectLater(library.removeHistory(film), throwsA(isA<FileSystemException>()));
    expect(library.profile.last(film)?.position, 30);
    await expectLater(library.clearProgress(), throwsA(isA<FileSystemException>()));
    expect(library.profile.history, hasLength(2));
    await expectLater(library.removeFrame(frame), throwsA(isA<FileSystemException>()));
    expect(library.profile.frames, [frame]);
    await expectLater(library.clearFrames(), throwsA(isA<FileSystemException>()));
    expect(library.profile.frames, [frame]);

    final pending = library.removeHistory(film);
    library.profile.record(film, 90, 600);
    await expectLater(pending, throwsA(isA<FileSystemException>()));
    expect(library.profile.last(film)?.position, 90);

    final old = library.profile.last(film)!;
    library.profile.removeRecord(film);
    final restoring = library.restoreHistory(old);
    library.profile.record(film, 120, 600);
    await expectLater(restoring, throwsA(isA<FileSystemException>()));
    expect(library.profile.last(film)?.position, 120);
  });
}
