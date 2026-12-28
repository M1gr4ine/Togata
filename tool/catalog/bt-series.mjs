// node tool/catalog/bt-series.mjs aliases.json titles.json [more-titles.json ...]
// aliases: [site hostname, station ID, station title, alternate titles separated by "/"]
// titles: [IMDb series ID, first year, last year or 0, local title]
// Only the station key, IMDb ID and season are needed by the client.
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';

const read = path => JSON.parse(readFileSync(path, 'utf8').replace(/^\uFEFF/, ''));
const shows = read('content/series.json');
const sources = new Map(read('content/sources.json').map(({url}) =>
  [new URL(url).hostname, createHash('sha256').update(url).digest('hex').slice(0, 24).toUpperCase()]));
const key = text => text.normalize('NFKC').toLowerCase().replace(/[^\p{L}\p{N}]/gu, '');
const numbers = '零一二三四五六七八九';
function season(text) {
  if (/^\d+$/.test(text)) return Number(text);
  if (!text.includes('十')) return numbers.indexOf(text);
  const [tens, ones] = text.split('十');
  return (tens ? numbers.indexOf(tens) : 1) * 10 + numbers.indexOf(ones);
}

const names = new Map();
const aliases = new Map();
for (const [host, id, title, other] of read(process.argv[2])) {
  aliases.set(host + '/' + id, { title, other });
}
for (const path of process.argv.slice(3)) {
  for (const [id, start, end, name] of read(path)) {
    if (!/^tt\d{7,10}$/.test(id) || start < 1888 || !name) continue;
    const title = key(name.replace(/[(（](?:\d{4}年)?(?:电视剧|電視劇|影集|电视连续剧|英国电视剧|美国电视剧)[)）]$/, ''));
    if (!names.has(title)) names.set(title, new Map());
    const matches = names.get(title);
    if (!matches.has(id)) matches.set(id, {id, start, end});
  }
}
const first = new Map();
const cards = shows.map(show => {
  const {year, genres, sites} = show;
  const clean = show.title.replace(/(?:[（(]?(?:粤语|国语|普通话|英语|日语|韩语)版?[)）]?)$/u, '').trim();
  const suffix = /第([一二三四五六七八九十\d]+)季$/.exec(clean);
  const title = key(suffix ? clean.slice(0, suffix.index) : clean);
  const part = suffix ? season(suffix[1]) : 1;
  const group = genres[0] + '|' + title;
  const provider = sources.get(sites[0].host);
  if (!provider) throw Error('站点未注册');
  let matches = [...(names.get(title)?.values() ?? [])].filter(record => record.start === year);
  if (!matches.length && part === 1) {
    const byAlias = new Map();
    for (const {host, id} of sites) {
      const row = aliases.get(host + '/' + id);
      if (!row || key(row.title) !== key(show.title)) continue;
      for (const alias of row.other.split(/\s*\/\s*/)) {
        const normalized = key(alias.replace(/\s*(?:第[一1]季|Season\s+1|S01)$/i, ''));
        if (normalized.length < 4) continue;
        for (const [imdb, record] of names.get(normalized) ?? []) {
          if (record.start === year) byAlias.set(imdb, record);
        }
      }
    }
    matches = [...byAlias.values()];
  }
  if (matches.length === 1 && part === 1 && title.length >= 2) {
    if (!first.has(group)) first.set(group, new Map());
    first.get(group).set(matches[0].id, matches[0]);
  }
  return {group, year, part, genre: genres[0], site: provider + '-' + sites[0].id};
});

const entries = [];
const counts = new Map();
for (const {group, year, part, genre, site} of cards) {
  const records = first.get(group);
  if (!records || part < 1 || part > 999) continue;
  const matching = [...records.values()].filter(({start, end}) =>
    part === 1 ? start === year : start <= year && (!end || year <= end) && year - start <= part * 4);
  if (matching.length !== 1) continue;
  entries.push([site, matching[0].id, part]);
  counts.set(genre, (counts.get(genre) ?? 0) + 1);
}
if (counts.size !== 6 || new Set(entries.map(row => row[0])).size !== entries.length) {
  throw Error('电视剧编号映射不完整或重复');
}
console.log(entries.length, Object.fromEntries(counts));
writeFileSync('content/stations/bt-series.json', '[\n' + entries.map(row => JSON.stringify(row)).join(',\n') + '\n]\n');
