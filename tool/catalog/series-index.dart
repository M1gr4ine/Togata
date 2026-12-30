import 'dart:convert';
import 'dart:io';

import 'package:togata/catalog/imports.dart';
import 'package:togata/catalog/models.dart';
import 'package:togata/catalog/online.dart';
import 'package:togata/catalog/site_covers.dart';
import 'package:togata/catalog/web.dart';

const hosts = ['api.ffzyapi.com', 'www.mdzyapi.com'];

List<SourceRule> seriesRules() {
  final rules = importRules(File('content/sources.json').readAsStringSync());
  return [for (final host in hosts) rules.singleWhere((rule) => Uri.parse(rule.url).host == host)];
}

final class SeriesBuilder {
  final _byKey = <String, List<JsonMap>>{};
  final _ordered = <JsonMap>[];
  final _ids = <(String, int)>{};
  final _counts = <String, int>{};
  int _blocked = 0;
  int _empty = 0;

  void add(SourceRule rule, JsonMap row, Iterable<String> labels, String poster) {
    final host = Uri.parse(rule.url).host;
    final id = int.parse('${row['vod_id']}');
    if (!_ids.add((host, id))) throw StateError('重复站内编号 $host $id');
    final kind = seriesCategories[row['type_name']]!;
    final title = plainText(row['vod_name'] as String);
    if (!seriesEligible(rule, row) || !isSearchTerm(title)) {
      _blocked++;
      return;
    }
    final names = labels.toList();
    if (names.isEmpty) _empty++;
    final Object episodes = names.indexed.every((e) => e.$2 == '第${e.$1 + 1}集') ? names.length : names;
    final year = seriesYear(row);
    final listing = <String, Object?>{
      'host': host,
      'id': id,
      if (isSiteCover(poster, expectedHost: siteCoverHosts[host])) 'poster': poster,
    };
    // Only combine versions with the same episode list. Preserve separate cuts and dubs.
    final key = jsonEncode([kind, displayKey(title), year, episodes]);
    final versions = _byKey.putIfAbsent(key, () => []);
    if (year > 0 && versions.isNotEmpty && versions.every((v) => v['host'] != host)) {
      versions.add(listing);
      return;
    }
    final region = switch (kind) {
      '国产剧' => '中国大陆',
      '港剧' => '香港',
      '台剧' => '台湾',
      '日剧' => '日本',
      '韩剧' => '韩国',
      _ =>
        plainText(jsonText(row['vod_area']), limit: 60)
            .replaceAll(RegExp(r'\b(?:United States|USA|US)\b', caseSensitive: false), '美国')
            .replaceAll(RegExp(r'\b(?:United Kingdom|UK)\b', caseSensitive: false), '英国')
            .replaceAll(RegExp(r'[,，/、\s]+'), '、'),
    };
    final tags = jsonText(row['vod_class'])
        .split(RegExp(r'[,，/、]'))
        .map((s) => s.trim())
        .where(RegExp(r'^[\u3400-\u9fff]{1,8}$').hasMatch);
    final sites = versions.isEmpty ? versions : <JsonMap>[];
    sites.add(listing);
    _ordered.add({
      'title': title,
      'year': year,
      'region': region,
      'genres': {kind, ...tags.take(4)}.toList(),
      'episodes': episodes,
      'sites': sites,
    });
    _counts.update(kind, (n) => n + 1, ifAbsent: () => 1);
  }

  void write(File file) {
    final groups = {for (final kind in seriesCategories.values) kind: <JsonMap>[]};
    for (final row in _ordered) {
      groups[(row['genres'] as List).first]!.add(row);
    }
    _ordered.clear();
    for (var index = 0; groups.values.any((group) => index < group.length); index++) {
      for (final group in groups.values) {
        if (index < group.length) _ordered.add(group[index]);
      }
    }
    final catalog = SeriesDirectory(_ordered, seriesRules());
    final enabled = seriesRules().map((rule) => rule.id).toSet();
    final cards = catalog.cards(TitleQuery(''), enabled).length;
    if (cards != _ordered.length || _counts.length != seriesCategories.length) throw StateError('目录不完整');
    final text = '[\n${_ordered.map((row) => '  ${jsonEncode(row)}').join(',\n')}\n]\n';
    if (utf8.encode(text).length > 16777216) throw StateError('目录过大');
    file.writeAsStringSync(text);
    print('${_ids.length} 条原始记录，排除 $_blocked 条，$_empty 条暂无可用分集。$cards 张卡片，$_counts');
  }
}

Future<void> main() async {
  final catalog = SeriesBuilder();
  final web = CatalogWeb({}, '_work/series-catalog');
  try {
    for (final source in seriesRules()) {
      Future<JsonMap> get(Map<String, String> params) async {
        final uri = Uri.parse(source.url).replace(queryParameters: params);
        final data = jsonDecode(utf8.decode(await web.fetch(uri, 8388608))) as JsonMap;
        if ('${data['code']}' != '1') throw FormatException('${source.name} 接口未返回列表');
        return data;
      }

      final classes = ((await get({'ac': 'list', 'pg': '1'}))['class'] as List).cast<JsonMap>();
      for (final kind in seriesCategories.keys) {
        final type = classes.singleWhere((row) => row['type_name'] == kind)['type_id'];
        int pages = 1, total = 0, got = 0;
        for (var page = 1; page <= pages; page++) {
          final data = await get({'ac': 'detail', 't': '$type', 'pg': '$page', 'pagesize': '100'});
          if (page == 1) {
            pages = int.parse('${data['pagecount']}');
            total = int.parse('${data['total']}');
          }
          if (pages < 1 ||
              pages > 300 ||
              '${data['page']}' != '$page' ||
              '${data['total']}' != '$total' ||
              '${data['pagecount']}' != '$pages')
            throw StateError('目录分页变化，请重新采集');
          for (final row in (data['list'] as List).cast<JsonMap>()) {
            if (row['type_name'] != kind) throw StateError('站点分类不符');
            final labels = seriesRoutes(source, row).keys;
            catalog.add(source, row, labels, jsonText(row['vod_pic']));
            got++;
          }
        }
        if (got != total) throw StateError('$kind 分页不完整');
        print('${source.name} $kind $got');
      }
    }
    catalog.write(File('content/series.json'));
  } finally {
    web.dispose();
  }
}
