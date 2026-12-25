import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../environment.dart';
import '../player/subtitles.dart';
import '../player/translation.dart';
import '../profile.dart' show atomicWrite;
import 'library.dart';

/// Encrypted, app-private API profiles. No key is written as plaintext.
class MobileTranslationStore {
  static const maxProfiles = 20;

  MobileTranslationStore(this.paths, {MethodChannel? channel})
    : channel = channel ?? const MethodChannel('app.togata.next/secrets');
  final Paths paths;
  String get _file => Platform.isIOS ? p.join(paths.profile, 'device', 'translation-api.dat') : paths.secrets;
  final MethodChannel channel;
  List<ApiProfile> profiles = [];
  String currentId = '';
  ApiProfile? get current => profiles.where((item) => item.id == currentId).firstOrNull;

  Future<void> load() async {
    final file = File(_file);
    if (!await file.exists()) {
      profiles = [];
      currentId = '';
      return;
    }
    if (await file.length() > 1024 * 1024) throw const FormatException('翻译配置过大。');
    final encrypted = await file.readAsBytes();
    final plain = await channel.invokeMethod<Uint8List>('decrypt', encrypted);
    if (plain == null) throw const FormatException('无法解密翻译配置。');
    try {
      final data = jsonDecode(utf8.decode(plain));
      if (data is! Map<String, dynamic> ||
          data['Version'] != 2 ||
          data['Profiles'] is! List ||
          data['CurrentId'] is! String) {
        throw const FormatException('翻译配置格式无效。');
      }
      final entries = (data['Profiles'] as List).map((row) {
        if (row is! Map<String, dynamic> || row['Id'] is! String) throw const FormatException('翻译配置格式无效。');
        return ApiProfile.fromJson(row);
      }).toList();
      _validate(entries, data['CurrentId'] as String);
      profiles = entries;
      currentId = data['CurrentId'] as String;
    } finally {
      // Android can deliver a read-only platform message. Wiping a writable
      // buffer is best effort and must not turn a successful read into an error.
      try {
        plain.fillRange(0, plain.length, 0);
      } on UnsupportedError {
        // The engine owns this read-only buffer.
      }
    }
  }

  static void _validate(List<ApiProfile> entries, String selected) {
    if (entries.length > maxProfiles ||
        entries.map((e) => e.id).toSet().length != entries.length ||
        entries.map((e) => e.name.toLowerCase()).toSet().length != entries.length ||
        selected.isNotEmpty && !entries.any((e) => e.id == selected)) {
      throw const FormatException('配置名称、编号或当前项无效（最多 20 项）。');
    }
  }

  Future<void> save(List<ApiProfile> entries, String selected) async {
    _validate(entries, selected);
    final plain = Uint8List.fromList(
      utf8.encode(jsonEncode({'Version': 2, 'Profiles': entries, 'CurrentId': selected})),
    );
    try {
      final encrypted = await channel.invokeMethod<Uint8List>('encrypt', plain);
      if (encrypted == null || encrypted.isEmpty) throw const FormatException('无法加密翻译配置。');
      await atomicWrite(_file, encrypted);
      profiles = List.of(entries);
      currentId = selected;
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }
}

typedef MobileCue = ({int start, int end, String text});

/// Parses bounded SRT or WebVTT text into millisecond cues.
List<MobileCue> parseMobileCaptions(String input) {
  if (input.length > 2 * 1024 * 1024 || input.contains('\x00')) throw const FormatException('字幕文件过大或不是文本。');
  final text = input.replaceAll('\r\n', '\n').replaceAll('\r', '\n').replaceFirst('\ufeff', '');
  final stamp = RegExp(r'(?:(\d{1,3}):)?(\d{2}):(\d{2})[,.](\d{3})');
  int? time(String value) {
    final m = stamp.firstMatch(value);
    if (m == null) return null;
    final h = int.parse(m[1] ?? '0'), min = int.parse(m[2]!), sec = int.parse(m[3]!);
    if (min > 59 || sec > 59) return null;
    return ((h * 60 + min) * 60 + sec) * 1000 + int.parse(m[4]!);
  }

  final rows = text.split('\n');
  final result = <MobileCue>[];
  for (var i = 0; i < rows.length; i++) {
    final line = rows[i];
    if (!line.contains('-->')) continue;
    final pieces = line.split('-->');
    if (pieces.length != 2) continue;
    final start = time(pieces[0]), end = time(pieces[1]);
    if (start == null || end == null || end <= start) continue;
    final lines = <String>[];
    while (i + 1 < rows.length && rows[i + 1].trim().isNotEmpty && !rows[i + 1].contains('-->')) {
      lines.add(rows[++i].replaceAll(RegExp(r'<[^>]*>'), '').trim());
    }
    final value = lines.where((line) => line.isNotEmpty).join('\n').trim();
    if (value.isNotEmpty && value.length <= 640) result.add((start: start, end: end, text: value));
    if (result.length > 50000) throw const FormatException('字幕条数过多。');
  }
  if (result.isEmpty) throw const FormatException('没有找到有效的 SRT 或 VTT 字幕。');
  result.sort((a, b) => a.start.compareTo(b.start));
  return List.unmodifiable(result);
}

bool _chinese(Caption c) => RegExp(
  r'(^|[^a-z])(zh|zho|chi|cmn|chinese)([^a-z]|$)|中文|简体|繁体|中字',
  caseSensitive: false,
).hasMatch('${c.language} ${c.label}');
bool _automatic(Caption c) {
  final s = '${c.language} ${c.label}';
  if (_chinese(c) || RegExp(r'歌词|歌詞|歌曲|lyrics?|songs?|forced|commentary', caseSensitive: false).hasMatch(s))
    return false;
  return RegExp(
    r'(^|[^a-z])(en|eng|english|ja|jpn|ko|kor|fr|fra|de|deu|es|spa|ru|rus)([^a-z]|$)|英文|英语|日语|日文|韩语|韩文|法语|德语|俄语',
    caseSensitive: false,
  ).hasMatch(s);
}

bool _englishExternal(String label, List<MobileCue> cues) {
  if (_chinese(Caption(label: label)) ||
      RegExp(r'歌词|歌詞|歌曲|lyrics?|songs?|forced|commentary', caseSensitive: false).hasMatch(label)) {
    return false;
  }
  if (RegExp(r'(^|[^a-z])(en|eng|english)([^a-z]|$)|英文|英语', caseSensitive: false).hasMatch(label)) {
    return true;
  }
  if (RegExp(
    r'(^|[^a-z])(ja|jpn|ko|kor|fr|fra|de|deu|es|spa|ru|rus)([^a-z]|$)|日文|日语|韩文|韩语|法语|德语|俄语',
    caseSensitive: false,
  ).hasMatch(label)) {
    return false;
  }
  final sample = cues.take(80).map((cue) => cue.text).join(' ').toLowerCase();
  if (RegExp(r'[\u3400-\u9fff\u3040-\u30ff\uac00-\ud7af]').hasMatch(sample)) return false;
  final words = RegExp(r"\b[a-z]+(?:'[a-z]+)?\b").allMatches(sample).map((m) => m.group(0)!).toList();
  if (words.length < 10) return false;
  const common = {
    'the',
    'and',
    'you',
    'your',
    'that',
    'this',
    'have',
    'are',
    'was',
    'what',
    'with',
    'for',
    'not',
    'but',
    'from',
    'they',
    'will',
    'can',
    'about',
    'would',
    'just',
    'there',
    'when',
    'how',
    'where',
    'why',
    'i',
    'we',
    'he',
    'she',
    'it',
    'to',
    'of',
    'is',
    'in',
    'a',
  };
  return words.where(common.contains).length >= 3 && words.where(common.contains).toSet().length >= 2;
}

class MobileCaptions extends ChangeNotifier {
  MobileCaptions(
    this.library,
    this.film, {
    MobileTranslationStore? store,
    CaptionService Function(ApiProfile)? service,
  }) : _store = store ?? MobileTranslationStore(library.paths),
       _service = service ?? CaptionService.new;
  final MobileLibrary library;
  final Film film;
  final MobileTranslationStore _store;
  final CaptionService Function(ApiProfile) _service;
  final List<Caption> _tracks = [];
  final Map<Caption, String> _external = {};
  final Map<MobileCue, String> _translated = {};
  List<MobileCue> _cues = [];
  List<int> _prefixEnd = [];
  Caption? selectedTrack;
  List<Caption> get tracks => List.unmodifiable(_tracks);
  bool translating = false;
  String text = '', status = '';
  int _position = 0, _epoch = 0;
  bool _disposed = false, _busy = false, _failed = false;
  ApiProfile? _api;
  CaptionService? _active;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> initialize() async {
    final epoch = ++_epoch;
    _tracks
      ..clear()
      ..addAll(film.subtitles);
    var configurationFailed = false;
    try {
      await _store.load();
    } catch (_) {
      configurationFailed = true;
    }
    if (_disposed || epoch != _epoch) return;
    final chinese = _tracks.where(_chinese).firstOrNull;
    final foreign = _tracks.where(_automatic).firstOrNull;
    final choice = chinese ?? foreign ?? _tracks.firstOrNull;
    if (choice == null) {
      if (configurationFailed) status = '读取翻译配置失败';
      _notify();
      return;
    }
    final useApi =
        !configurationFailed &&
        chinese == null &&
        foreign == choice &&
        library.profile.translateCaptions &&
        _store.current?.enabled == true;
    await select(choice, translate: useApi);
    if (!_disposed && selectedTrack == choice && configurationFailed && status.isEmpty) {
      status = '读取翻译配置失败，显示原文';
      _notify();
    }
  }

  Future<String> _read(Caption track) async {
    if (_external.containsKey(track)) return _external[track]!;
    String path;
    if (webUri(track.url) != null) {
      path = await captionSource(track, library.paths, library.net.fetch);
    } else {
      final root = Directory(library.paths.content).resolveSymbolicLinksSync();
      final raw = p.isAbsolute(track.url) ? p.normalize(track.url) : library.paths.asset(track.url);
      path = await File(raw).resolveSymbolicLinks();
      if (!p.isWithin(root, path)) throw const FormatException('字幕不在随附片库中。');
      if (!{'.srt', '.vtt'}.contains(p.extension(path).toLowerCase()))
        throw const FormatException('只支持 SRT 或 VTT 字幕。');
    }
    final file = File(path);
    if (await file.length() > 2 * 1024 * 1024) throw const FormatException('字幕文件过大。');
    return utf8.decode(await file.readAsBytes());
  }

  Future<void> select(Caption? track, {bool translate = false}) async {
    final epoch = ++_epoch;
    _active?.close();
    _active = null;
    _busy = false;
    _failed = false;
    selectedTrack = track;
    _cues = [];
    _prefixEnd = [];
    _translated.clear();
    text = '';
    translating = false;
    status = '';
    _notify();
    if (track == null) return;
    try {
      if (!_tracks.contains(track)) throw const FormatException('字幕轨不存在。');
      if (translate) {
        try {
          await _store.load();
          _api = _store.current;
        } catch (_) {
          _api = null;
        }
        if (_disposed || epoch != _epoch) return;
        if (_api == null || _api!.key.isEmpty) {
          status = '未配置翻译 API，显示原文';
          translate = false;
        }
      }
      final source = await _read(track);
      final cues = parseMobileCaptions(source);
      if (_disposed || epoch != _epoch) return;
      _cues = cues;
      var latest = 0;
      _prefixEnd = [for (final cue in cues) latest = cue.end > latest ? cue.end : latest];
      translating = translate;
      if (translating) status = '正在准备预译';
      _paint();
      _notify();
      if (translating) unawaited(_work(epoch));
    } catch (_) {
      if (_disposed || epoch != _epoch) return;
      status = '字幕加载失败，请选择其他 SRT 或 VTT 字幕';
      _notify();
    }
  }

  Future<void> addExternal(String label, String source, {String language = ''}) async {
    if (_disposed) return;
    final cues = parseMobileCaptions(source);
    final epoch = ++_epoch;
    _active?.close();
    _active = null;
    _busy = false;
    final inferred = language.isEmpty && _englishExternal(label, cues) ? 'en' : language;
    final track = Caption(label: label, language: inferred, url: 'memory:${_external.length}');
    _external[track] = source;
    _tracks.add(track);
    _notify();
    var automatic = false;
    if (library.profile.translateCaptions && _automatic(track)) {
      try {
        await _store.load();
        automatic = _store.current?.enabled == true;
      } catch (_) {
        // Configuration errors preserve the original subtitles.
      }
    }
    if (!_disposed && epoch == _epoch) await select(track, translate: automatic);
  }

  void update(int positionMs) {
    if (_disposed) return;
    final nextPosition = positionMs < 0 ? 0 : positionMs;
    if ((_position - nextPosition).abs() > 3000 && _busy) {
      _epoch++;
      _active?.close();
      _active = null;
      _busy = false;
    }
    _position = nextPosition;
    _paint();
    if (translating && !_busy && !_failed) unawaited(_work(_epoch));
  }

  int _firstPotential() {
    var low = 0, high = _prefixEnd.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (_prefixEnd[middle] <= _position) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  void _paint() {
    final lines = <String>[];
    for (var i = _firstPotential(); i < _cues.length && _cues[i].start <= _position; i++) {
      final cue = _cues[i];
      if (cue.end <= _position) continue;
      final value = translating ? (_translated[cue] ?? '') : cue.text;
      if (value.isNotEmpty) lines.add(value);
    }
    final next = lines.join('\n');
    if (next != text) {
      text = next;
      _notify();
    }
  }

  Future<void> prepare() async {
    if (selectedTrack == null) {
      status = '请先选择字幕';
      _notify();
      return;
    }
    if (!translating) {
      await select(selectedTrack, translate: true);
      return;
    }
    _failed = false;
    await _work(_epoch);
  }

  Future<void> _work(int epoch) async {
    if (_busy || _disposed || !translating || _api == null) return;
    final batch = <MobileCue>[];
    for (var i = _firstPotential(); i < _cues.length && _cues[i].start <= _position + 20000; i++) {
      final cue = _cues[i];
      if (cue.end <= _position || _translated.containsKey(cue)) continue;
      batch.add(cue);
      if (batch.length == 8) break;
    }
    if (batch.isEmpty) return;
    _busy = true;
    final client = _service(_api!);
    _active = client;
    try {
      final translated = await client.translate(batch.map((cue) => cue.text).toList());
      if (_disposed || epoch != _epoch) return;
      if (translated.length != batch.length) throw const FormatException('翻译结果数量不符。');
      for (var i = 0; i < batch.length; i++) {
        _translated[batch[i]] = translated[i];
      }
      status = '已预译 ${_translated.length} 条字幕';
      _paint();
      _notify();
    } catch (_) {
      if (_disposed || epoch != _epoch) return;
      _failed = true;
      translating = false;
      status = '字幕预译失败，已显示原文；可手动重试预译';
      _paint();
      _notify();
    } finally {
      client.close();
      if (epoch == _epoch) {
        _busy = false;
        _active = null;
        if (!_disposed && translating && !_failed) unawaited(_work(epoch));
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _epoch++;
    _active?.close();
    _active = null;
    super.dispose();
  }
}

class MobileTranslationSettings extends StatefulWidget {
  const MobileTranslationSettings(this.library, {super.key});
  final MobileLibrary library;
  @override
  State<MobileTranslationSettings> createState() => _MobileTranslationSettingsState();
}

class _MobileTranslationSettingsState extends State<MobileTranslationSettings> {
  late final store = MobileTranslationStore(widget.library.paths);
  bool loading = true, saving = false, readFailed = false;
  String error = '';
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (!loading) setState(() => loading = true);
    try {
      await store.load();
      readFailed = false;
      error = '';
    } catch (_) {
      readFailed = true;
      error = '暂时无法读取加密配置。已保留原文件，请重试。';
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _save(List<ApiProfile> entries, String selected) async {
    if (saving || readFailed) return;
    setState(() {
      saving = true;
      error = '';
    });
    try {
      await store.save(entries, selected);
    } catch (_) {
      error = '保存失败，请检查配置并重试。';
    }
    if (mounted) setState(() => saving = false);
  }

  Future<void> _edit([ApiProfile? item]) async {
    if (loading || saving || readFailed || (item == null && !_canAdd)) return;
    final names = {
      for (final profile in store.profiles)
        if (profile.id != item?.id) profile.name.toLowerCase(),
    };
    final result = await Navigator.of(context)
        .push<ApiProfile>(MaterialPageRoute(builder: (_) => _ApiEditor(item, names)));
    if (!mounted || result == null) return;
    await _save([
      for (final old in store.profiles) old.id == result.id ? result : old,
      if (item == null) result,
    ], store.currentId.isEmpty ? result.id : store.currentId);
  }

  bool get _canAdd =>
      !loading && !saving && !readFailed && store.profiles.length < MobileTranslationStore.maxProfiles;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('字幕 API 预译'),
      actions: [
        if (store.profiles.isNotEmpty)
          IconButton(
            tooltip: '添加 API 配置',
            onPressed: _canAdd ? () => _edit() : null,
            icon: const Icon(Icons.add),
          ),
      ],
    ),
    body: loading
        ? const Center(child: CircularProgressIndicator())
        : ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
            children: [
              const Text('启用后，外语字幕文本会发送给所选 API 服务商，可能产生费用。请先确认服务商的隐私政策。密钥仅加密保存在此设备的应用资料中。'),
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('播放时自动预译'),
                subtitle: const Text('需要启用当前 API；关闭后仍可手动选择预译。'),
                value: widget.library.profile.translateCaptions,
                onChanged: saving
                    ? null
                    : (value) async {
                        final previous = widget.library.profile.translateCaptions;
                        setState(() => widget.library.profile.translateCaptions = value);
                        try {
                          await widget.library.profile.save();
                        } catch (_) {
                          if (!mounted) return;
                          setState(() {
                            widget.library.profile.translateCaptions = previous;
                            error = '保存字幕设置失败。';
                          });
                        }
                      },
              ),
              if (error.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ),
              if (readFailed)
                OutlinedButton.icon(
                  onPressed: _load,
                  icon: const Icon(Icons.refresh),
                  label: const Text('重试读取'),
                ),
              const Divider(),
              if (store.profiles.isEmpty && !readFailed)
                const ListTile(title: Text('尚未配置 API'), subtitle: Text('添加配置不会自动发送请求。')),
              for (final item in store.profiles)
                ListTile(
                  title: Row(
                    children: [
                      Expanded(child: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
                      if (item.id == store.currentId)
                        Text(
                          '当前',
                          style: TextStyle(color: Theme.of(context).colorScheme.primary, fontSize: 13),
                        ),
                    ],
                  ),
                  subtitle: Text(
                    '${item.enabled ? '已启用' : '未启用'} · ${item.name == item.vendor ? '' : '${item.vendor} · '}${item.model}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: saving || readFailed ? null : () => _edit(item),
                  trailing: PopupMenuButton<String>(
                    enabled: !saving && !readFailed,
                    onSelected: (action) async {
                      if (action == 'select') await _save(store.profiles, item.id);
                      if (action == 'toggle') {
                        if (!item.enabled && item.key.isEmpty) {
                          setState(() => error = '请先编辑配置并填写 API 密钥。');
                          return;
                        }
                        final changed = ApiProfile(
                          name: item.name,
                          endpoint: item.endpoint,
                          model: item.model,
                          key: item.key,
                          id: item.id,
                          enabled: !item.enabled,
                        );
                        await _save([
                          for (final old in store.profiles) old.id == item.id ? changed : old,
                        ], store.currentId.isEmpty ? item.id : store.currentId);
                      }
                      if (action == 'delete') {
                        final yes = await showDialog<bool>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                            title: const Text('删除此 API 配置？'),
                            content: Text(item.name),
                            actions: [
                              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
                              TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('删除')),
                            ],
                          ),
                        );
                        if (yes == true)
                          await _save(
                            store.profiles.where((entry) => entry.id != item.id).toList(),
                            store.currentId == item.id ? '' : store.currentId,
                          );
                      }
                    },
                    itemBuilder: (_) => [
                      if (item.id != store.currentId)
                        const PopupMenuItem(value: 'select', child: Text('设为当前')),
                      PopupMenuItem(value: 'toggle', child: Text(item.enabled ? '停用' : '启用')),
                      const PopupMenuItem(value: 'delete', child: Text('删除')),
                    ],
                  ),
                ),
              const SizedBox(height: 10),
              FilledButton.icon(
                onPressed: _canAdd ? () => _edit() : null,
                icon: const Icon(Icons.add),
                label: Text(
                  store.profiles.length >= MobileTranslationStore.maxProfiles
                      ? '已达到 ${MobileTranslationStore.maxProfiles} 个配置上限'
                      : '添加 API 配置',
                ),
              ),
            ],
          ),
  );
}

class _ApiEditor extends StatefulWidget {
  const _ApiEditor(this.item, this.reservedNames);
  final ApiProfile? item;
  final Set<String> reservedNames;
  @override
  State<_ApiEditor> createState() => _ApiEditorState();
}

class _ApiEditorState extends State<_ApiEditor> {
  String _suggestName(Provider? provider) {
    if (provider == null) return '';
    final base = provider.name;
    var suggestion = base;
    for (var n = 2; widget.reservedNames.contains(suggestion.toLowerCase()); n++) {
      suggestion = '$base $n';
    }
    return suggestion;
  }

  late final name = TextEditingController(text: widget.item?.name ?? _suggestName(providers.first));
  late final endpoint = TextEditingController(text: widget.item?.endpoint ?? providers.first.endpoint);
  late final model = TextEditingController(text: widget.item?.model ?? providers.first.models.first);
  final modelFocus = FocusNode();
  final keyInput = TextEditingController();
  late bool enabled = widget.item?.enabled ?? false;
  String error = '';

  Uri? get _address {
    try {
      return serviceAddress(endpoint.text.trim());
    } on FormatException {
      return null;
    }
  }

  int get _presetIndex {
    final address = _address;
    return address == null ? -1 : providers.indexWhere((p) => serviceAddress(p.endpoint) == address);
  }

  Provider? get _preset {
    final index = _presetIndex;
    return index < 0 ? null : providers[index];
  }

  void _chooseProvider(int? index) {
    if (index == null) return;
    final next = index < 0 ? null : providers[index];
    final current = _preset;
    if (current == next) return;
    setState(() {
      if (name.text.trim().isEmpty || name.text == _suggestName(current)) name.text = _suggestName(next);
      endpoint.text = next?.endpoint ?? '';
      model.text = next?.models.first ?? '';
      keyInput.clear();
      error = '';
    });
  }

  Future<void> _chooseModel() async {
    FocusScope.of(context).unfocus();
    final preset = _preset;
    final models = preset?.models ?? providers.expand((p) => p.models).toSet().toList();
    var filter = '';
    final selection = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SafeArea(
          top: false,
          child: SizedBox(
            height: MediaQuery.sizeOf(context).height * .7,
            child: StatefulBuilder(
              builder: (context, update) {
                final matches = models.where((id) => id.toLowerCase().contains(filter)).toList();
                return ListView(
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(preset?.name ?? '选择模型', style: Theme.of(context).textTheme.titleLarge),
                        ),
                        TextButton(onPressed: () => Navigator.pop(context, ''), child: const Text('手动输入')),
                      ],
                    ),
                    TextField(
                      autocorrect: false,
                      decoration: const InputDecoration(
                        prefixIcon: Icon(Icons.search_rounded),
                        hintText: '筛选模型 ID',
                      ),
                      onChanged: (value) => update(() => filter = value.trim().toLowerCase()),
                    ),
                    if (matches.isEmpty) const ListTile(title: Text('没有匹配的预设，可手动输入模型 ID。')),
                    for (final id in matches)
                      ListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                        title: Text(id),
                        selected: id == model.text.trim(),
                        trailing: id == model.text.trim() ? const Icon(Icons.check_rounded) : null,
                        onTap: () => Navigator.pop(context, id),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
    if (!mounted || selection == null) return;
    if (selection.isEmpty) {
      modelFocus.requestFocus();
      model.selection = TextSelection(baseOffset: 0, extentOffset: model.text.length);
    } else {
      model.text = selection;
    }
  }

  @override
  void dispose() {
    name.dispose();
    endpoint.dispose();
    model.dispose();
    modelFocus.dispose();
    keyInput.dispose();
    super.dispose();
  }

  void _finish() {
    try {
      if (widget.reservedNames.contains(name.text.trim().toLowerCase())) {
        throw const FormatException('配置名称已存在，请换个名称。');
      }
      final old = widget.item;
      final address = serviceAddress(endpoint.text.trim());
      final savedKey = old != null && address == old.address ? old.key : '';
      final key = keyInput.text.isEmpty ? savedKey : keyInput.text.trim();
      if (enabled && key.isEmpty && old != null && old.address != address) {
        throw const FormatException('更换服务地址后，请重新填写 API 密钥。');
      }
      final item = ApiProfile(
        name: name.text.trim(),
        endpoint: endpoint.text.trim(),
        model: model.text.trim(),
        key: key,
        enabled: enabled,
        id: widget.item?.id,
      );
      Navigator.pop(context, item);
    } on FormatException catch (e) {
      setState(() => error = e.message.toString());
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.item == null ? '添加 API 配置' : '编辑 API 配置')),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text('选择预设只会填写地址和模型，不会联网。也可手动输入兼容的服务地址和模型。'),
        const SizedBox(height: 12),
        DropdownButtonFormField<int>(
          initialValue: _presetIndex,
          isExpanded: true,
          decoration: const InputDecoration(labelText: '服务商预设'),
          items: [
            for (final (i, provider) in providers.indexed)
              DropdownMenuItem(value: i, child: Text(provider.name)),
            const DropdownMenuItem(value: -1, child: Text('自定义')),
          ],
          onChanged: _chooseProvider,
        ),
        TextField(
          controller: name,
          decoration: const InputDecoration(labelText: '配置名称'),
          onChanged: (_) {
            if (error.isNotEmpty) setState(() => error = '');
          },
        ),
        TextField(
          controller: endpoint,
          decoration: const InputDecoration(labelText: 'HTTPS 服务地址'),
          keyboardType: TextInputType.url,
          autocorrect: false,
          onChanged: (_) => setState(() {
            keyInput.clear();
            error = '';
          }),
        ),
        TextField(
          controller: model,
          focusNode: modelFocus,
          decoration: InputDecoration(
            labelText: '模型 ID',
            suffixIcon: IconButton(
              tooltip: '选择模型',
              onPressed: _chooseModel,
              icon: const Icon(Icons.expand_more),
            ),
          ),
          autocorrect: false,
        ),
        TextField(
          controller: keyInput,
          decoration: InputDecoration(
            labelText: 'API 密钥',
            helperText: widget.item == null
                ? null
                : widget.item!.address == _address
                ? '留空保留现有密钥'
                : '地址已更改，请重新填写密钥',
          ),
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('启用此 API'),
          value: enabled,
          onChanged: (value) => setState(() => enabled = value),
        ),
        if (error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ),
        const SizedBox(height: 16),
        FilledButton(onPressed: _finish, child: const Text('保存')),
      ],
    ),
  );
}
