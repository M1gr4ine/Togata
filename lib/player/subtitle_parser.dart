import 'dart:convert';

typedef TimedCaption = ({int start, int end, String text});

/// File cues from [parseCaptions] are ordered by start, but may overlap.
final class CaptionTimeline {
  CaptionTimeline(this.cues) {
    var latest = 0;
    _prefixEnd = [for (final cue in cues) latest = cue.end > latest ? cue.end : latest];
  }

  final List<TimedCaption> cues;
  late final List<int> _prefixEnd;

  int _first(int at) {
    var low = 0, high = cues.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (_prefixEnd[mid] <= at) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  /// Playback needs a mutable list to merge with previously displayed lines.
  List<TimedCaption> active(int at) {
    final result = <TimedCaption>[];
    for (var i = _first(at); i < cues.length; i++) {
      final cue = cues[i];
      if (cue.start > at) break;
      if (cue.end > at) result.add(cue);
    }
    return result;
  }

  /// Translation only needs the first line or a short lookahead.
  Iterable<TimedCaption> remaining(int at, {int? ahead}) {
    final tail = cues.skip(_first(at));
    final window = ahead == null ? tail : tail.takeWhile((cue) => cue.start <= at + ahead);
    return window.where((cue) => cue.end > at);
  }
}

const maxCaptionBytes = 2 * 1024 * 1024;
const captionFormats = 'SRT、WebVTT、ASS 或 SSA';

final _cueTime = RegExp(r'^(?:(\d{1,3}):)?(\d{2}):(\d{2})[,.](\d{3})$');
final _assTime = RegExp(r'^(\d{1,3}):(\d{2}):(\d{2})\.(\d{1,3})$');
final _tags = RegExp(r'<[^<>\n]{1,512}>');
final _assTags = RegExp(r'\{([^{}\n]*)\}');
final _drawingMode = RegExp(r'\\p(\d+)');
final _eventSection = RegExp(r'^\[events\]\s*$', caseSensitive: false, multiLine: true);

int? _milliseconds(String value, RegExp pattern) {
  final m = pattern.firstMatch(value.trim());
  if (m == null) return null;
  final hours = int.parse(m[1] ?? '0'), minutes = int.parse(m[2]!), seconds = int.parse(m[3]!);
  if (minutes > 59 || seconds > 59) return null;
  return ((hours * 60 + minutes) * 60 + seconds) * 1000 + int.parse(m[4]!.padRight(3, '0'));
}

/// Only plain dialogue goes to the renderer or translation service. In
/// particular, drawing commands in ASS are coordinates, not spoken text.
String _assText(String line) {
  final plain = StringBuffer();
  var from = 0, drawing = false;
  for (final tag in _assTags.allMatches(line)) {
    if (!drawing) plain.write(line.substring(from, tag.start));
    for (final mode in _drawingMode.allMatches(tag[1]!)) {
      drawing = mode[1] != '0';
    }
    from = tag.end;
  }
  if (!drawing) plain.write(line.substring(from));
  return plain.toString().replaceAll(r'\N', '\n').replaceAll(r'\n', '\n').replaceAll(r'\h', ' ').trim();
}

Iterable<TimedCaption> _assEvents(List<String> rows) sync* {
  var inEvents = false;
  // ASS Layer and SSA Marked occupy the same slot in the standard layout.
  var startIndex = 1, endIndex = 2, textIndex = 9;
  for (final raw in rows) {
    final row = raw.trim();
    if (row.startsWith('[')) {
      inEvents = row.toLowerCase() == '[events]';
      continue;
    }
    if (!inEvents || row.isEmpty || row.startsWith(';')) continue;
    final colon = row.indexOf(':');
    if (colon < 0) continue;
    final key = row.substring(0, colon).trim().toLowerCase();
    if (key == 'format') {
      final fields = row.substring(colon + 1).toLowerCase().split(',').map((s) => s.trim()).toList();
      startIndex = fields.indexOf('start');
      endIndex = fields.indexOf('end');
      textIndex = fields.last == 'text' && fields.length <= 32 ? fields.length - 1 : -1;
      continue;
    }
    if (key != 'dialogue' || startIndex < 0 || endIndex < 0 || textIndex < 2) continue;
    final fields = <String>[];
    var from = colon + 1;
    // Split only the metadata columns. Commas in the dialogue are literal.
    while (fields.length < textIndex) {
      final comma = row.indexOf(',', from);
      if (comma < 0) break;
      fields.add(row.substring(from, comma));
      from = comma + 1;
    }
    if (fields.length != textIndex) continue;
    final start = _milliseconds(fields[startIndex], _assTime);
    final end = _milliseconds(fields[endIndex], _assTime);
    if (start == null || end == null || end <= start) continue;
    yield (start: start, end: end, text: _assText(row.substring(from)));
  }
}

Iterable<TimedCaption> _timedText(List<String> rows) sync* {
  final setting = RegExp(r'\s');
  final metadata = RegExp(r'^(?:NOTE(?:\s|$)|STYLE$|REGION$)');
  final webVtt = rows.first.trimLeft().startsWith('WEBVTT');
  for (var i = 0; i < rows.length; i++) {
    final row = rows[i].trim();
    if (webVtt && metadata.hasMatch(row)) {
      while (i + 1 < rows.length && rows[i + 1].trim().isNotEmpty) {
        i++;
      }
      continue;
    }
    final arrow = row.indexOf('-->');
    if (arrow < 0) continue;
    final start = _milliseconds(row.substring(0, arrow), _cueTime);
    final end = _milliseconds(row.substring(arrow + 3).trim().split(setting).first, _cueTime);
    if (start == null || end == null || end <= start) continue;
    final lines = <String>[];
    while (i + 1 < rows.length && rows[i + 1].trim().isNotEmpty) {
      final next = rows[i + 1];
      final arrow = next.indexOf('-->');
      if (arrow >= 0 && _milliseconds(next.substring(0, arrow), _cueTime) != null) break;
      final line = rows[++i].replaceAll(_tags, '').trim();
      if (line.isNotEmpty) lines.add(line);
    }
    final value = lines
        .join('\n')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .trim();
    yield (start: start, end: end, text: value);
  }
}

/// Bounded, plain-text cues on the media timeline in milliseconds.
List<TimedCaption> parseCaptions(String input) {
  if (input.length > maxCaptionBytes ||
      input.contains('\x00') ||
      utf8.encode(input).length > maxCaptionBytes) {
    throw const FormatException('字幕文件过大或不是文本。');
  }
  final text = input.replaceAll('\r\n', '\n').replaceAll('\r', '\n').replaceFirst('\ufeff', '');
  final rows = const LineSplitter().convert(text);
  final result = <TimedCaption>[];
  if (rows.isNotEmpty) {
    final parsed = _eventSection.hasMatch(text) ? _assEvents(rows) : _timedText(rows);
    for (final cue in parsed) {
      // The translation service has a tighter 640-character limit. Longer
      // dialogue stays readable locally without being included in requests.
      if (cue.text.isEmpty) continue;
      if (cue.text.length > 4096) throw const FormatException('单条字幕超过 4096 字，请拆分后再导入。');
      if (result.length == 50000) throw const FormatException('字幕条数过多。');
      result.add(cue);
    }
  }
  if (result.isEmpty) throw const FormatException('没有找到有效的 $captionFormats 字幕。');
  result.sort((a, b) => a.start.compareTo(b.start));
  return List.unmodifiable(result);
}
