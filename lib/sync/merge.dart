import 'dart:convert';

import '../catalog/catalog.dart';
import '../profile.dart';
import 'transport.dart';

const staleLocal = SyncFailure('本机记录已变化，请重新同步。');
const _invalid = SyncFailure('文件不是有效的 Togata 同步记录，未应用任何内容。');
const _rollback = SyncFailure('同步文件已被删除、替换或回退。请恢复原文件，或改用新的文件名。');
const _maxRows = 12000;
const _maxBytes = 1024 * 1024;
const _preferences = {'light': '外观', 'subtitles': '自动选择字幕', 'quality': '首选画质'};
final _id = RegExp(
  r'^(?:(?:archive|commons|feature|modern|recent|nasa|docs|world|online|bt-film|film|maccms|episode):)?[a-zA-Z0-9_-][a-zA-Z0-9_.-]{0,119}(?::[0-9]{1,16})?$',
);
final _unsafe = RegExp(
  r'[/\\@%=]|[\u202a-\u202e\u2066-\u2069]|(?:magnet|file|https?|data|token|password|authorization|api[_-]?key)\s*[:：]|www\.|(?:^|\s)(?:bearer\s+|sk-[a-z0-9_-]{12,})',
  caseSensitive: false,
);
final _rowKey = RegExp(r'^[wh]:[0-9A-F]{24}$');

// A remote object cannot provide source URLs, provider settings or asset paths.
typedef _Movie = ({String id, String title, int year, int seconds});
typedef _Progress = ({_Movie movie, double position, double duration, int at, bool finished});
typedef _Rows = Map<String, Object?>;

Film _film(_Movie movie) => Film(
  id: movie.id,
  title: movie.title,
  year: movie.year,
  durationSeconds: movie.seconds,
  indexed: true,
  origin: 'Community',
);

bool _safe(_Movie item) =>
    _id.hasMatch(item.id) &&
    !_unsafe.hasMatch(item.id) &&
    isSearchTerm(item.title) &&
    !_unsafe.hasMatch(item.title) &&
    (item.year == 0 || item.year >= 1880 && item.year <= 2200) &&
    item.seconds >= 0 &&
    item.seconds <= 604800;

bool _valid(_Progress item) =>
    item.position.isFinite &&
    item.position >= 0 &&
    item.position <= 604800 &&
    item.duration.isFinite &&
    item.duration >= 0 &&
    item.duration <= 604800 &&
    (item.finished || item.position >= 1) &&
    item.at >= 0 &&
    item.at <= DateTime.now().add(const Duration(days: 2)).microsecondsSinceEpoch;

String _key(String group, Film film) => '$group:' + stableId(film.identity);

_Movie? _shareable(Film film) {
  if (film.personal ||
      film.origin == 'Personal' ||
      film.id.startsWith('imports/') ||
      film.sources.any(
        (source) =>
            source.url.startsWith('imports/') ||
            source.url.startsWith('file:') ||
            source.url.startsWith('content:') ||
            isLocalPath(source.url),
      )) {
    return null;
  }
  final movie = (id: film.id, title: film.title, year: film.year, seconds: film.durationSeconds);
  if (!_safe(movie) || film.identity != _film(movie).identity) return null;
  return movie;
}

_Movie? _movie(Object? value) => switch (value) {
  _Progress p => p.movie,
  _Movie m => m,
  _ => null,
};

Object? _encode(Object? value) {
  if (value is (int, bool)) return [value.$1, value.$2];
  final m = _movie(value);
  if (m == null) return value;
  return [
    m.id,
    m.title,
    m.year,
    m.seconds,
    if (value is _Progress) ...[value.position, value.duration, value.at, value.finished],
  ];
}

Object? _decode(String key, Object? value) {
  if (key == 'quality') {
    if (value case [int tier, bool picked]) {
      if (qualityModes.contains(tier) && (picked || tier != 0 && tier != 720)) return (tier, picked);
    }
  }
  if ((key == 'light' || key == 'subtitles') && value is bool) return value;
  if (!_rowKey.hasMatch(key)) throw _invalid;
  if (value == null) return null; // Tombstone. Never retain deleted titles.
  if (value is! List || value.length != (key.startsWith('h:') ? 8 : 4)) throw _invalid;
  final m = (
    id: value[0] as String,
    title: value[1] as String,
    year: value[2] as int,
    seconds: value[3] as int,
  );
  if (!_safe(m) || _key(key[0], _film(m)) != key) throw _invalid;
  if (value.length == 4) return m;
  final progress = (
    movie: m,
    position: (value[4] as num).toDouble(),
    duration: (value[5] as num).toDouble(),
    at: value[6] as int,
    finished: value[7] as bool,
  );
  if (!_valid(progress)) throw _invalid;
  return progress;
}

String _bounded(String data) {
  if (data.length > _maxBytes || utf8.encode(data).length > _maxBytes) throw oversizedSync;
  return data;
}

final class _Document {
  _Document(this.epoch, this.revision, this.rows, [this.hidden = const {}]);
  final int epoch, revision;
  final _Rows rows;
  // Device-only videos count toward the 300-entry local history. Items that
  // did not fit locally are not implicit deletions on the next sync.
  final Set<String> hidden;

  String encode({required bool local}) => _bounded(
    jsonEncode({
      'format': local ? 'togata.sync.base.1' : 'togata.sync.1',
      'epoch': epoch,
      'revision': revision,
      'rows': {for (final e in rows.entries) e.key: _encode(e.value)},
      if (local) 'hidden': hidden.toList(),
    }),
  );

  static _Document? parse(String? source, {required bool local}) {
    if (source == null) return null;
    try {
      final data = jsonDecode(_bounded(source)) as JsonMap;
      final epoch = data['epoch'] as int, version = data['revision'] as int;
      final raw = data['rows'] as JsonMap;
      if (epoch <= 0 ||
          version <= 0 ||
          version > 1000000000 ||
          raw.length > _maxRows ||
          !_preferences.keys.every(raw.containsKey))
        throw _invalid;
      final rows = {for (final e in raw.entries) e.key: _decode(e.key, e.value)};
      final hidden = local ? (data['hidden'] as List).cast<String>().toSet() : const <String>{};
      if (hidden.any((key) => rows[key] is! _Progress) || rows.values.whereType<_Progress>().length > 300)
        throw _invalid;
      final doc = _Document(epoch, version, rows, hidden);
      // Accept only our canonical format. Reject duplicate JSON keys, extra
      // fields, local checkpoints on the server and swapped file types.
      if (doc.encode(local: local) != source) throw _invalid;
      return doc;
    } catch (_) {
      throw _invalid;
    }
  }
}

final class SyncSnapshot {
  SyncSnapshot.capture(Profile p)
    : this(List.of(p.watchlist), List.of(p.history), p.light, p.showChineseSubtitles, (
        p.tier,
        p.qualityPicked,
      ));

  SyncSnapshot(this._saved, this._viewed, this._light, this._subtitles, this._quality);
  final List<Film> _saved;
  final List<Viewed> _viewed;
  final bool _light, _subtitles;
  final (int, bool) _quality;

  bool matches(Profile p) =>
      p.remember &&
      p.light == _light &&
      p.showChineseSubtitles == _subtitles &&
      (p.tier, p.qualityPicked) == _quality &&
      _saved.length == p.watchlist.length &&
      _viewed.length == p.history.length &&
      _saved.indexed.every((e) => identical(e.$2, p.watchlist[e.$1])) &&
      _viewed.indexed.every((e) => identical(e.$2, p.history[e.$1]));

  void restore(Profile p) {
    p.replaceSyncedLists(_saved, _viewed);
    p.light = _light;
    p.showChineseSubtitles = _subtitles;
    p.tier = _quality.$1;
    p.qualityPicked = _quality.$2;
  }
}

String _label(String key, Object? item) {
  if (item == null) return '无记录';
  if (item is _Progress) {
    final seconds = item.position.round();
    final stamp = DateTime.fromMicrosecondsSinceEpoch(item.at).toString().substring(0, 16);
    final at = item.finished ? '已看完' : '${seconds ~/ 60} 分 ${seconds % 60} 秒';
    return '$at · $stamp';
  }
  if (item is (int, bool))
    return !item.$2
        ? '默认匹配'
        : item.$1 == 0
        ? '自动'
        : '${item.$1}p';
  if (key == 'light') return item == true ? '浅色' : '深色';
  if (item is bool) return item ? '开启' : '关闭';
  return '已加入';
}

final class SyncChange {
  SyncChange(
    this.key,
    this.name,
    this.local,
    this.remote,
    this.conflict,
    this.upload,
    this.download,
    this.deletion,
  );
  final String key, name, local, remote;
  final bool conflict, upload, download, deletion;
}

final class SyncPlan {
  SyncPlan._(this.before, this.after, this._document, this.changes, this.skipped, this.creating);
  final SyncSnapshot before, after;
  final _Document _document;
  final List<SyncChange> changes;
  final int skipped;
  final bool creating;
  int get hidden => _document.hidden.length;
  bool get uploads => creating || changes.any((c) => c.upload);
  bool get downloads => changes.any((c) => c.download);
  bool get needsReview => changes.any((c) => c.conflict || c.deletion);
  String get remoteData => _document.encode(local: false);
  String get checkpoint => _document.encode(local: true);
}

bool _samePlayback(_Progress a, _Progress b) =>
    a.position == b.position && a.duration == b.duration && a.finished == b.finished;

_Progress _initialProgress(_Progress here, _Progress there) {
  final keepLocal = here.finished != there.finished
      ? here.finished
      : here.position != there.position
      ? here.position > there.position
      : here.at > there.at;
  final best = keepLocal ? here : there;
  final latest = here.at > there.at ? here.at : there.at;
  // The furthest bookmark and the last episode watched can come from
  // different devices, e.g. after a rewatch before the first pairing.
  if (best.at == latest || _film(best.movie).parentSeriesId == null) return best;
  return (
    movie: best.movie,
    position: best.position,
    duration: best.duration,
    at: latest,
    finished: best.finished,
  );
}

// A title may be represented by a local bundled card or by an online search
// hit on another device. Membership and progress belong to the identity, not
// to a particular provider's copy of the card.
bool _same(Object? a, Object? b) {
  if (a is _Movie && b is _Movie) return true;
  if (a is _Progress && b is _Progress) {
    return a.at == b.at && _samePlayback(a, b);
  }
  return a == b;
}

final class SyncMerge {
  SyncMerge(this._profile, {String? remote, String? checkpoint})
    : _before = SyncSnapshot.capture(_profile),
      _remote = _Document.parse(remote, local: false),
      _base = _Document.parse(checkpoint, local: true) {
    final base = _base, server = _remote;
    final (tier, picked) = _before._quality;
    if (!qualityModes.contains(tier) || !picked && (tier == 0 || tier == 720)) {
      throw const SyncFailure('请先在本机重新选择首选画质。');
    }
    if (!_profile.remember) throw const SyncFailure('记住观看进度已关闭，同步已暂停。');
    if (base != null &&
        (server == null ||
            base.epoch != server.epoch ||
            base.revision > server.revision ||
            !base.rows.keys.every(server.rows.containsKey) ||
            base.revision == server.revision && base.encode(local: false) != remote)) {
      throw _rollback;
    }

    _local.addAll({'light': _before._light, 'subtitles': _before._subtitles, 'quality': _before._quality});
    for (final film in _before._saved) {
      final m = _shareable(film);
      if (m == null) {
        _privateSaved.add(film);
      } else {
        _add(_key('w', film), m, film);
      }
    }
    for (final v in _before._viewed) {
      final m = _shareable(v.film);
      if (m != null) {
        final value = (
          movie: m,
          position: v.position,
          duration: v.duration,
          at: v.updated.microsecondsSinceEpoch,
          finished: v.finished,
        );
        if (_valid(value)) {
          final k = _key('h', v.film);
          _add(k, value, v.film);
          _viewed[k] = v;
          continue;
        }
      }
      _privateHistory.add(v);
    }
    if (base != null) {
      // Profile.record may already have dropped an old synced film to make
      // room for a private one before we see the save. Preserve it remotely.
      final full = _before._viewed.length == 300;
      final oldest = full ? _before._viewed.last.updated.microsecondsSinceEpoch : 0;
      final cleared =
          _before._viewed.isEmpty &&
          base.rows.entries.any((e) => e.value is _Progress && !base.hidden.contains(e.key));
      for (final e in base.rows.entries) {
        final value = e.value;
        if (!cleared && value is _Progress && (base.hidden.contains(e.key) || full && value.at <= oldest)) {
          _local.putIfAbsent(e.key, () => value);
        }
      }
    }
    // A malformed or non-shareable local item is never interpreted as a
    // deletion, nor may an incoming identifier shadow a private item.
    for (final film in [..._privateSaved, ..._privateHistory.map((v) => v.film)]) {
      _reservedIds.add(film.id);
      _reservedIdentities.add(film.identity);
    }
    final known = <String, String>{};
    for (final rows in [_local, base?.rows, server?.rows]) {
      if (rows == null) continue;
      for (final movie in rows.values.map(_movie).whereType<_Movie>()) {
        final identity = _film(movie).identity;
        if (known.putIfAbsent(movie.id, () => identity) != identity) throw _invalid;
        if (_reservedIds.contains(movie.id) || _reservedIdentities.contains(identity)) {
          throw const SyncFailure('共享记录与本机专属影片重名，已停止合并以保留本机记录。');
        }
      }
    }
  }

  final Profile _profile;
  final SyncSnapshot _before;
  final _Document? _remote, _base;
  final _local = <String, Object?>{};
  final _films = <String, Film>{};
  final _viewed = <String, Viewed>{};
  final _privateSaved = <Film>{};
  final _privateHistory = <Viewed>[];
  final _reservedIds = <String>{}, _reservedIdentities = <String>{};

  void _add(String key, Object value, Film film) {
    if (_local.containsKey(key)) throw const SyncFailure('本机片库有重复的影片记录，请整理后重新同步。');
    _local[key] = value;
    _films[key] = film;
  }

  Film _resolve(String key, _Movie movie) {
    final local = _films[key];
    if (local != null) return local;
    final restored = _profile.restore(_film(movie));
    if (_key(key[0], restored) != key || _shareable(restored) == null) throw _invalid;
    return restored;
  }

  String checkpointForPull(SyncPlan plan) {
    // Use the remote revision and rows. Local changes keep their pending status.
    final server = _remote!;
    final hidden = plan._document.hidden.where((key) => server.rows[key] is _Progress).toSet();
    return _Document(server.epoch, server.revision, server.rows, hidden).encode(local: true);
  }

  SyncPlan preview({Map<String, bool> preferLocal = const {}}) {
    if (!_before.matches(_profile)) throw staleLocal;
    final server = _remote?.rows ?? const <String, Object?>{};
    final base = _base?.rows ?? const <String, Object?>{};
    final merged = <String, Object?>{};
    final conflicts = <String>{};
    for (final key in {...server.keys, ..._local.keys}) {
      final here = _local[key], there = server[key];
      if (!server.containsKey(key)) {
        merged[key] = here;
      } else if (_same(here, there) || _same(here, base[key])) {
        merged[key] = there;
      } else if (_base == null && here is _Progress && there is _Progress) {
        merged[key] = _initialProgress(here, there);
      } else if (base.containsKey(key) && _same(there, base[key])) {
        merged[key] = here;
      } else {
        conflicts.add(key);
        // A tombstone on an unpaired device wins by default. When two devices
        // both watched the same film, suggest the latest viewing, even a rewind.
        final newer = here is _Progress && there is _Progress && here.at > there.at;
        merged[key] = (preferLocal[key] ?? newer) ? here : there;
      }
    }
    if (merged.length > _maxRows) throw oversizedSync;
    final progress = merged.entries.where((e) => e.value is _Progress).map((e) => e.key).toList()
      ..sort((a, b) {
        final delta = (merged[b] as _Progress).at.compareTo((merged[a] as _Progress).at);
        return delta == 0 ? a.compareTo(b) : delta;
      });
    for (final key in progress.skip(300)) {
      merged[key] = null;
    }
    final capacity = 300 - _privateHistory.length;
    final hidden = progress.take(300).skip(capacity).toSet();
    final saved = <Film>[];
    final viewed = [..._privateHistory];
    final changes = <SyncChange>[];
    for (final e in merged.entries) {
      final key = e.key, value = e.value, here = _local[key], there = server[key];
      if (value is _Movie && !_films.containsKey(key)) saved.add(_resolve(key, value));
      if (value is _Progress && !hidden.contains(key)) {
        final local = _viewed[key];
        // Pairing can advance just the viewing time on either device. The
        // source and edition bookmarks still belong to the local playhead.
        final sameCard = local != null && local.film.id == value.movie.id;
        final timestampOnly =
            sameCard && local.film.parentSeriesId != null && here is _Progress && _samePlayback(here, value);
        viewed.add(
          local != null && _same(here, value)
              ? local
              : Viewed(
                  _resolve(key, value.movie),
                  value.position,
                  value.duration,
                  DateTime.fromMicrosecondsSinceEpoch(value.at),
                  value.finished,
                  source: timestampOnly ? local.source : null,
                  // Remote progress has no edition. Keep separate local bookmarks only for this exact card.
                  otherCuts: sameCard && (timestampOnly || local.source?.episodeRef == null)
                      ? local.otherCuts
                      : const {},
                ),
        );
      }
      final upload = !_same(value, there) || !server.containsKey(key);
      final previous = _viewed.containsKey(key)
          ? here
          : key.startsWith('h:')
          ? null
          : here;
      final destination = hidden.contains(key) ? null : value;
      final download = !_same(previous, destination);
      if (!upload && !download && !conflicts.contains(key)) continue;
      final title = (_movie(here) ?? _movie(there) ?? _movie(base[key]))?.title;
      final name = _preferences[key] ?? (key.startsWith('w:') ? '想看 · $title' : '进度 · $title');
      changes.add(
        SyncChange(
          key,
          name,
          _label(key, here),
          _label(key, there),
          conflicts.contains(key),
          upload,
          download,
          value == null || download && destination == null,
        ),
      );
    }
    saved.addAll(_before._saved.where((f) => _privateSaved.contains(f) || merged[_key('w', f)] != null));
    viewed.sort((a, b) => b.updated.compareTo(a.updated));
    final after = SyncSnapshot(
      saved,
      viewed,
      merged['light'] as bool,
      merged['subtitles'] as bool,
      merged['quality'] as (int, bool),
    );
    final upload = changes.any((c) => c.upload);
    final doc = _Document(
      _remote?.epoch ?? DateTime.now().microsecondsSinceEpoch,
      (_remote?.revision ?? 0) + (upload ? 1 : 0),
      merged,
      hidden,
    );
    if (doc.revision > 1000000000) throw oversizedSync;
    doc.encode(local: true);
    return SyncPlan._(
      _before,
      after,
      doc,
      List.unmodifiable(changes),
      _privateSaved.length + _privateHistory.length,
      _remote == null,
    );
  }
}
