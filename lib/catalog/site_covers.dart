// The bundled directory and recent arrivals share this fixed mapping.
// A provider response cannot register a new image host.
const siteCoverHosts = {
  'suoniapi.com': 'snzypic.vip',
  'caiji.shandianzy.vip': 'shandianpic.vip',
  'cj.yayazy.net': 'pic.yayazy.info',
  'api.ffzyapi.com': 'web.feifeiacc.vip',
  'www.mdzyapi.com': 'www.mdzypic.com',
  'api.ukuapi88.com': 'img.ukuapi88.com',
  'api.yyzy-tv.vip': 'pic3.yzzyimg.online',
  'api.dyttcj.com': 'img.dytt-tupian.com',
};

final _jpg = RegExp(r'^/upload/vod/[0-9]{8}-[0-9]{1,3}/[a-f0-9]{32}\.jpg$');
final _jpgOrWebp = RegExp(r'^/upload/vod/[0-9]{8}-[0-9]{1,3}/[a-f0-9]{32}\.(?:jpg|webp)$');
final _dated = RegExp(r'^/upload/vod/[0-9]{4}-[0-9]{2}-[0-9]{2}/[a-zA-Z0-9]{18}\.jpg$');

bool isSiteCover(String url, {String? expectedHost}) {
  if (url.length > 160 || !url.startsWith('https://')) return false;
  final start = url.indexOf('/', 8);
  if (start < 0) return false;
  final host = url.substring(8, start);
  if (!siteCoverHosts.containsValue(host) || expectedHost != null && expectedHost != host) return false;
  final pattern = switch (host) {
    'pic3.yzzyimg.online' => _dated,
    'www.mdzypic.com' || 'img.ukuapi88.com' => _jpgOrWebp,
    _ => _jpg,
  };
  return pattern.hasMatch(url.substring(start));
}
