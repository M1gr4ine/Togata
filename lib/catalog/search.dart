part of 'models.dart';

final _folds = <int, int>{
  for (var i = 0; i < _hanPairs.length; i += 2) _hanPairs.codeUnitAt(i): _hanPairs.codeUnitAt(i + 1),
  for (final row in ['aàáâãäåā', 'cçč', 'eèéêëē', 'iìíîïī', 'nñ', 'oòóôõöō', 'uùúûüū', 'yýÿ'])
    for (final letter in row.codeUnits.skip(1)) letter: row.codeUnitAt(0),
};

// Only fold keys used for discovery. Saved identities and playback checks
// still use displayKey, including the original spelling and script.
String foldSearchKey(String key) {
  List<int>? changed;
  for (var i = 0; i < key.length; i++) {
    final unit = key.codeUnitAt(i);
    if (unit < 128) continue;
    final replacement = _folds[unit];
    if (replacement != null) (changed ??= key.codeUnits.toList())[i] = replacement;
  }
  return changed == null ? key : String.fromCharCodes(changed);
}

final _aliasSeparator = RegExp(r'[,，/、|]');
final _spaces = RegExp(r'\s+');
final _longName = RegExp(r'^(?:[\u4e00-\u9fff]{4,}|[a-z]{6,})$');

// Translations that aren't a spelling variation. Expand whole phrases only.
const _translations = [
  ['链锯人', '电锯人', 'chainsawman'],
];

String searchTitleKeys(Iterable<String> names, {Iterable<String> normalized = const []}) {
  final keys = <String>{};
  void add(String key) {
    keys.add(key);
    if (key.contains('剧场版')) keys.add(key.replaceAll('剧场版', ''));
  }

  void expand(String source) {
    final key = foldSearchKey(source);
    add(key);
    for (final group in _translations) {
      final match = group.where(key.contains).firstOrNull;
      if (match == null) continue;
      for (final alias in group) {
        if (alias != match) add(key.replaceAll(match, alias));
      }
    }
  }

  normalized.forEach(expand);
  for (final name in names) {
    if (name.isEmpty) continue;
    expand(displayKey(name));
    if (_aliasSeparator.hasMatch(name)) name.split(_aliasSeparator).map(displayKey).forEach(expand);
  }
  return (keys..remove('')).join('|');
}

final class TitleQuery {
  TitleQuery(String title) : key = foldSearchKey(displayKey(title)) {
    final parts = title.trim().split(_spaces).map((s) => foldSearchKey(displayKey(s))).toList();
    words = parts.length > 1 && parts.every((part) => part.length >= 2) ? parts : const [];
    // A single substitution, insertion or deletion leaves one half intact.
    // For separated words any one whole word is sufficient to find candidates.
    anchors = [
      if (fuzzy) ...[
        key.substring(0, key.length ~/ 2),
        key.substring(key.length ~/ 2),
      ] else if (words.isEmpty)
        key,
      if (words.isNotEmpty) words.reduce((a, b) => a.length >= b.length ? a : b),
    ];
  }

  final String key;
  late final bool fuzzy = _longName.hasMatch(key);
  late final List<String> words, anchors;

  bool matches(String names) =>
      names.contains(key) ||
      words.isNotEmpty && words.every(names.contains) ||
      fuzzy && names.split('|').any(_oneEdit);

  int rank(String names) {
    if (names.split('|').contains(key)) return 0;
    if (names.contains(key)) return 1;
    if (words.isNotEmpty && words.every(names.contains)) return 2;
    return 3;
  }

  List<T> ranked<T>(Iterable<T> items, int Function(T) relevance) {
    final groups = List.generate(4, (_) => <T>[]);
    for (final item in items) {
      groups[relevance(item)].add(item);
    }
    return [for (final group in groups) ...group];
  }

  bool _oneEdit(String name) {
    if ((name.length - key.length).abs() > 1 || !_longName.hasMatch(name)) return false;
    var left = 0, right = 0;
    var changed = false;
    while (left < key.length && right < name.length) {
      if (key.codeUnitAt(left) == name.codeUnitAt(right)) {
        left++;
        right++;
      } else {
        if (changed) return false;
        changed = true;
        if (key.length >= name.length) left++;
        if (name.length >= key.length) right++;
      }
    }
    return true;
  }
}
