import 'domain_rules.dart';
import 'source_blocklist.dart';

enum NetworkProtection {
  basic('基础防护'),
  strict('严格防护'),
  custom('自定义');

  const NetworkProtection(this.label);
  final String label;
}

enum ProtectionEvent {
  unsafeAddress,
  insecureRedirect,
  blockedDomain,
  proxyRequired,
  btRestricted,
  networkChanged,
  externalRestricted,
  mediaBlocked,
  unsafeSource,
}

final class NetworkInUse implements Exception {
  const NetworkInUse();

  @override
  String toString() => '请先停止网络播放或下载，再更改防护模式和域名规则。';
}

final class NetworkPolicy {
  const NetworkPolicy._(this.mode, this.domains, {this.blocklist = SourceBlocklist.builtin});
  static const basic = NetworkPolicy._(NetworkProtection.basic, {});
  static const strict = NetworkPolicy._(NetworkProtection.strict, {});
  static const custom = NetworkPolicy._(NetworkProtection.custom, {});

  factory NetworkPolicy(
    NetworkProtection mode,
    Map<String, DomainAction> domains, {
    SourceBlocklist blocklist = SourceBlocklist.builtin,
  }) {
    if (domains.length > maxDomainRules) throw const FormatException('网络规则数量超出上限。');
    final rules = <String, DomainAction>{};
    for (final entry in domains.entries) {
      final name = normalizeDomainPattern(entry.key);
      final previous = rules[name];
      if (previous == null || entry.value.index > previous.index) rules[name] = entry.value;
    }
    return NetworkPolicy._(
      mode,
      Map.unmodifiable(rules),
      blocklist: blocklist,
    );
  }

  factory NetworkPolicy.read(Map<String, dynamic> data, {required bool basicProtection}) {
    final mode = (data['strictProtection'] as bool? ?? false)
        ? NetworkProtection.strict
        : basicProtection
        ? NetworkProtection.basic
        : NetworkProtection.custom;
    final rules = data['domainRules'] as Map<String, dynamic>? ?? const {};
    return NetworkPolicy(
      mode,
      {for (final rule in rules.entries) rule.key: DomainAction.values.byName(rule.value as String)},
      blocklist: SourceBlocklist.read(data['sourceBlocklist']),
    );
  }

  final NetworkProtection mode;
  final Map<String, DomainAction> domains;
  final SourceBlocklist blocklist;
  bool get isStrict => mode == NetworkProtection.strict;
  bool get protected => mode != NetworkProtection.custom;

  NetworkPolicy withBlocklist(SourceBlocklist value) =>
      NetworkPolicy._(mode, domains, blocklist: value);
  NetworkPolicy withMode(NetworkProtection value) =>
      NetworkPolicy._(value, domains, blocklist: blocklist);
  NetworkPolicy withDomains(Map<String, DomainAction> rules) =>
      NetworkPolicy(mode, rules, blocklist: blocklist);

  bool sameAs(NetworkPolicy other) => blocklist.version == other.blocklist.version && samePreferences(other);

  bool samePreferences(NetworkPolicy other) =>
      mode == other.mode &&
      domains.length == other.domains.length &&
      domains.entries.every((entry) => other.domains[entry.key] == entry.value);

  DomainAction? action(String host) {
    if (blocklist.blocks(host)) return DomainAction.block;
    final rule = domainRuleFor(domains, host);
    if (isStrict && rule != DomainAction.block) return DomainAction.proxy;
    return rule;
  }

  Map<String, String> get _rules => {for (final rule in domains.entries) rule.key: rule.value.name};

  Map<String, dynamic> toJson() => {
    'basicProtection': protected,
    'strictProtection': isStrict,
    'domainRules': _rules,
    'sourceBlocklist': blocklist.toJson(),
  };

  Map<String, dynamic> get mediaOptions => {
    'protection': {'strict': isStrict, 'rules': _rules, 'blocked': blocklist.blocked},
  };
}
