enum DomainAction { system, proxy, block }

const maxDomainRules = 128;

final _localNames = RegExp(
  r'\.(?:localhost|local|localdomain|internal|home|lan|arpa|onion)$',
  caseSensitive: false,
);
final _nonPrintableAscii = RegExp(r'[^\x20-\x7e]');
final _domainPattern = RegExp(
  r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$',
);

bool localDomainName(String host) => _localNames.hasMatch(host);

String normalizeDomainPattern(String input) {
  if (_nonPrintableAscii.hasMatch(input)) {
    throw const FormatException('请使用 ASCII 域名，不含换行等控制字符。国际化域名请填写 Punycode。');
  }
  final name = input.trim().toLowerCase();
  final pattern = name.endsWith('.') ? name.substring(0, name.length - 1) : name;
  final bare = pattern.startsWith('*.') ? pattern.substring(2) : pattern;
  if (bare.length > 253 || !_domainPattern.hasMatch(bare) || localDomainName(bare)) {
    throw const FormatException('请填写公网域名或以 *. 开头的子域名规则，不含网址、端口或路径。');
  }
  return pattern;
}

DomainAction? domainRuleFor(Map<String, DomainAction> rules, String host) {
  if (rules.isEmpty) return null;
  final key = host.toLowerCase();
  final name = key.endsWith('.') ? key.substring(0, key.length - 1) : key;
  var result = rules[name];
  for (var dot = name.indexOf('.'); dot >= 0; dot = name.indexOf('.', dot + 1)) {
    final action = rules['*${name.substring(dot)}'];
    if (action != null && (result == null || action.index > result.index)) result = action;
  }
  return result;
}
