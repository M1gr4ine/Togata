import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/catalog/catalog.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/sync/merge.dart';
import 'package:togata/ui/cut_change_notice.dart';
import 'package:togata/ui/theme.dart';

void main() {
  final theatrical = MovieSource(
    label: '甲 · 院线版',
    url: 'https://fixture.invalid/main.m3u8?variant=Directors.Cut',
    durationSeconds: 5400,
  );
  final director = MovieSource(
    label: '备用线路',
    url: 'https://fixture.invalid/Example.Director’s.Cut.1080p.mp4',
    durationSeconds: 5400,
  );
  final current = PlaybackCut.of(theatrical), next = PlaybackCut.of(director);

  test('只比较明确的版别，不读签名参数、目录或画质，复合与缺失标注不误判', () {
    expect(current.edition, CutEdition.theatrical);
    expect(next.edition, CutEdition.director);
    expect(current.conflicts(next), isTrue);
    final uncut = PlaybackCut.of(MovieSource(label: '無刪減版'));
    expect(uncut.conflicts(next), isFalse);
    expect(uncut.conflicts(PlaybackCut.of(MovieSource(label: '删减版'))), isTrue);
    for (final label in ['Theatrical 2160p', '4K IMAX HDR', '院线版 / 加长版', '蓝光修复版']) {
      final alternate = MovieSource(
        label: label,
        url: 'https://fixture.invalid/Directors.Cut/index.m3u8',
        discontinuities: 40,
        fps: 25,
      );
      expect(current.conflicts(PlaybackCut.of(alternate)), isFalse, reason: label);
    }
    expect(PlaybackCut.of(MovieSource(label: '導演剪輯版')).edition, CutEdition.director);
  });

  test('同一 BT 文件的实际指纹优先于不同站点的版本标注', () {
    final source = MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'b' * 40}', label: '院线版');
    final saved = HistorySource.fromJson(HistorySource.capture(source)!.toJson())!;
    final relabeled = PlaybackCut.of(source.copyWith(label: '导演剪辑版'));
    expect(saved.cut.conflicts(relabeled), isFalse);
    expect(saved.cut.conflicts(next), isTrue);
  });

  test('两个 BT 剪辑都有断点时，目录改标保留各自文件进度与已看完状态', () async {
    final dir = await (await Directory('_work').create(recursive: true)).createTemp('cut-');
    addTearDown(() => dir.delete(recursive: true));
    final paths = Paths(dir.path, dir.path);
    final film = Film(id: 'film:test', title: '合成样片', year: 2026, origin: 'Community', indexed: true);
    final x = MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'a' * 40}', label: '院线版');
    final y = MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'b' * 40}', label: '导演剪辑版');
    final renamed = y.copyWith(label: '院线版');
    final profile = Profile(paths)
      ..record(film, 121, 5400, source: HistorySource.capture(x))
      ..record(film, 42, 5400, source: HistorySource.capture(y));
    expect(profile.last(film)!.resumeFor(PlaybackCut.of(renamed))?.position, 42);
    profile.record(film, 58, 5400, source: HistorySource.capture(renamed));
    await profile.save();
    final restored = Profile.read(paths);
    expect(restored.history.single.resumeFor(PlaybackCut.of(x))?.position, 121);
    expect(restored.history.single.resumeFor(PlaybackCut.of(renamed))?.position, 58);
    restored.record(film, 5400, 5400, finished: true, source: HistorySource.capture(renamed));
    expect(restored.history.single.resumeFor(PlaybackCut.of(renamed))?.position, 0);
    expect(restored.history.single.resumeFor(PlaybackCut.of(x))?.position, 121);
  });

  test('同片长的片目合并时不混入冲突版本的字幕', () {
    final base = Film(
      id: 'film:a',
      title: '样片',
      durationSeconds: 5400,
      sources: [theatrical],
      subtitles: [Caption(label: '院线字幕', url: 'a.srt')],
    );
    final other = base.copyWith(
      sources: [director],
      subtitles: [Caption(label: '导演字幕', url: 'b.srt')],
    );
    final compatible = base.copyWith(
      subtitles: [Caption(label: '英文字幕', url: 'c.srt')],
    );
    expect(mergeFilmGroup([base, other, compatible]).subtitles.map((s) => s.url), ['a.srt', 'c.srt']);
  });

  test('合并同名同年线路不会清空或混用冲突 IMDb，缺少编号时仍能合并', () {
    final a = Film(id: 'film:a', title: '样片', year: 2026, imdb: 'tt1111111', sources: [theatrical]);
    final b = a.copyWith(id: 'film:b', imdb: 'tt2222222', sources: [director]);
    final unknown = b.copyWith(imdb: '');
    final results = mergeFilms([a, b]);
    expect(results.map((film) => film.imdb), [a.imdb, b.imdb]);
    expect(results.map((film) => film.sources.single.url), [theatrical.url, director.url]);
    expect(mergeFilmGroup([a, b]).sources.single.url, theatrical.url);
    expect(mergeDuringPlayback(a, b).sources.single.url, theatrical.url);
    expect(mergeFilms([a, unknown]).single.sources, hasLength(2));
    expect(mergeDuringPlayback(unknown, a).imdb, a.imdb);
  });

  test('同一磁力的分集文件按集号和剪辑标记区分', () {
    PlaybackCut episode(int number, String edition) => PlaybackCut.of(
      null,
      option: BtOption(
        name: '合成剧集',
        provider: 'BT',
        quality: '1080p',
        magnet: 'magnet:?xt=urn:btih:${'a' * 40}',
        episodeFile: 'Sample.S01E0$number.$edition.mkv',
        episodeRef: (imdb: 'tt1234567', season: 1, episode: number),
      ),
    );
    final first = episode(1, 'Theatrical');
    expect(first.conflicts(episode(1, '1080p')), isFalse);
    expect(first.conflicts(episode(1, 'Extended.Cut')), isTrue);
    expect(first.conflicts(episode(2, 'Theatrical')), isTrue);
  });

  test('同集普通与 BT 片源互换保留各剪辑断点，换集或换文件不能误认原来源', () {
    final episode = Film(id: 'episode:show.1', title: '剧集 · 第1集');
    final profile = Profile(Paths('.', '.'));
    BtOption option(int n) => BtOption(
      name: 'Fixture.S01E0$n.Theatrical.mkv',
      episodeFile: 'Fixture.S01E0$n.Theatrical.mkv',
      episodeRef: (imdb: 'tt1234567', season: 1, episode: n),
      provider: 'BT',
      quality: '1080p',
      magnet: 'magnet:?xt=urn:btih:${'a' * 40}',
    );
    final route = MovieSource(provider: 'BT', url: option(1).magnet);
    final bt = HistorySource.capture(route, option: option(1))!;
    expect(bt.matchesPlayback(route, option: option(1)), isTrue);
    expect(bt.matchesPlayback(route, option: option(2)), isFalse);
    profile.record(episode, 165, 1800, source: HistorySource.capture(director));
    profile.record(episode, 230, 1800, source: bt);
    final entry = profile.history.single;
    expect(entry.resumeFor(current)?.position, 230);
    expect(entry.resumeFor(next)?.position, 165);
    expect(entry.resumeFor(PlaybackCut.of(route, option: option(2))), isNull);
    expect(profile.last(episode.copyWith(id: 'episode:show.2')), isNull);
    profile.record(episode, 255, 1800, source: HistorySource.capture(director));
    expect(profile.history.single.resumeFor(bt.cut)?.position, 230);
  });

  test('本机重开可找回同名不同版各自的断点，历史保持一行且不保留地址或文件名', () async {
    final root = await Directory('_work').create(recursive: true);
    final dir = await root.createTemp('cut-');
    addTearDown(() => dir.delete(recursive: true));
    final paths = Paths(dir.path, dir.path);
    final film = Film(id: 'film:test', title: '合成样片', year: 2026, origin: 'Community', indexed: true);
    final profile = Profile(paths)..record(film, 121, 5400, source: HistorySource.capture(theatrical));
    expect(profile.last(film)!.resumeFor(next), isNull);
    profile.record(film, 42, 5400, source: HistorySource.capture(director));
    await profile.save();
    final json = await File(paths.library).readAsString();
    expect(json, isNot(contains('fixture.invalid')));
    expect(json, isNot(contains('Example')));
    final restored = Profile.read(paths);
    final entry = restored.history.single;
    expect(entry.resumeFor(current)?.position, 121);
    expect(entry.resumeFor(next)?.position, 42);
    expect(entry.resumeFor(const PlaybackCut())?.position, 42);
    restored.removeRecord(film);
    expect(restored.last(film), isNull);
  });

  test('同名同年但编号冲突的影片不共用进度，剧集按集隔离', () {
    final profile = Profile(Paths('.', '.'));
    final a = Film(id: 'film:a', title: '合成样片', year: 2026, imdb: 'tt1111111');
    final b = a.copyWith(id: 'film:b', imdb: 'tt2222222');
    profile.record(a, 61, 5400);
    expect(profile.last(b), isNull);
    profile.record(b, 77, 5400);
    expect(profile.history, hasLength(1));
    expect(profile.last(a), isNull);
    expect(profile.last(b)?.resume, 77);
    final episode = Film(id: 'episode:show.1', title: '样片', identity: 'show');
    profile.record(episode, 23, 1200);
    expect(profile.last(episode.copyWith(id: 'episode:show.2', identity: 'show')), isNull);
  });

  test('同步主进度不推送或猜测剪辑，只有同一片目可保留本机其他剪辑', () {
    final film = Film(id: 'film:a', title: '合成样片', year: 2026, imdb: 'tt1111111', indexed: true);
    for (final sameCard in [true, false]) {
      final local = Profile(Paths('.', '.'))
        ..record(film, 121, 5400, source: HistorySource.capture(theatrical))
        ..record(film, 42, 5400, source: HistorySource.capture(director));
      final exported = SyncMerge(local).preview().remoteData;
      expect(exported, isNot(contains('theatrical')));
      expect(exported, isNot(contains('director')));
      final remoteFilm = sameCard ? film : film.copyWith(id: 'film:b', imdb: 'tt2222222');
      final remote = Profile(Paths('.', '.'))..record(remoteFilm, 250, 5400);
      SyncMerge(local, remote: SyncMerge(remote).preview().remoteData).preview().after.restore(local);
      final merged = local.history.single;
      expect(merged.source, isNull);
      expect(merged.resume, 250);
      expect(merged.otherCuts[CutEdition.theatrical]?.position, sameCard ? 121 : null);
    }
  });

  testWidgets('窄屏大字显示版别、片长和字幕影响', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: SizedBox(
              width: 240,
              child: SingleChildScrollView(
                child: CutChangeNotice(current: current, next: next, currentSeconds: 5400, nextSeconds: 5400),
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text('院线版 · 1:30:00'), findsOneWidget);
    expect(find.text('导演剪辑版 · 1:30:00'), findsOneWidget);
    expect(find.textContaining('字幕延迟归零'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
