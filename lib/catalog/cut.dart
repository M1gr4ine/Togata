import 'bt.dart' show BtOption, EpisodeRef, btFingerprint;
import 'models.dart';

bool conflictingImdb(Film a, Film b) => a.imdb.isNotEmpty && b.imdb.isNotEmpty && a.imdb != b.imdb;

bool conflictingFilmIds(Film a, Film b) =>
    conflictingImdb(a, b) || (a.isEpisode || b.isEpisode) && a.id != b.id;

enum CutEdition {
  theatrical('院线版'),
  director('导演剪辑版'),
  extended('加长版'),
  finalCut('最终剪辑版'),
  censored('删减版'),
  uncut('未删减版');

  const CutEdition(this.label);
  final String label;
}

final _editions = {
  CutEdition.theatrical: RegExp(r'院[线線]版|公映版|\btheatrical\b'),
  CutEdition.director: RegExp(r"[导導]演剪[辑輯]版|\bdirector[’']?s? cut\b"),
  CutEdition.extended: RegExp(r'(?:加|延)[长長]版|\bextended (?:cut|edition|version)\b'),
  CutEdition.finalCut: RegExp(r'最[终終]剪[辑輯]版|\bfinal cut\b'),
  CutEdition.censored: RegExp(r'(?<![未无無])[删刪][减減]版|\bcensored\b'),
  CutEdition.uncut: RegExp(r'[未无無][删刪][减減]版|\bun(?:cut|censored)\b'),
};

/// Only compare explicit release metadata. Quality, container and HLS resets
/// can all change on a different encode of the same cut.
class PlaybackCut {
  const PlaybackCut({this.edition, this.episode, this.btFile});

  final CutEdition? edition;
  final EpisodeRef? episode;
  final String? btFile;

  factory PlaybackCut.of(MovieSource? route, {BtOption? option}) {
    final path = option?.episodeFile ?? route?.url.split(RegExp(r'[?#]')).first ?? '';
    final file = path.split(RegExp(r'[/\\]')).last;
    final text = '${option?.name ?? route?.label ?? ''} $file'.toLowerCase().replaceAll(
      RegExp(r'[._\s-]+'),
      ' ',
    );
    final matches = _editions.entries.where((e) => e.value.hasMatch(text));
    return PlaybackCut(
      edition: matches.singleOrNull?.key,
      episode: option?.episodeRef,
      btFile:
          option?.fingerprint ?? (route != null && route.provider == 'BT' ? btFingerprint(route.url) : null),
    );
  }

  bool differentEpisode(PlaybackCut other) =>
      episode != null && other.episode != null && episode != other.episode;

  bool conflicts(PlaybackCut other) {
    if (differentEpisode(other)) return true;
    if (btFile != null && btFile == other.btFile) return false;
    if (edition == null || other.edition == null || edition == other.edition) return false;
    // A director's cut can itself be uncut or censored.
    const censorship = {CutEdition.censored, CutEdition.uncut};
    return censorship.contains(edition) == censorship.contains(other.edition);
  }
}
