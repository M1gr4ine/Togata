use std::collections::{BTreeMap, BTreeSet};
use std::net::SocketAddrV4;
use std::sync::Arc;

use anyhow::{Result, ensure};
use serde::Deserialize;
use url::Url;

use crate::net::{Mode, PolicyBlocked};

#[derive(Clone, Copy, Debug, Deserialize, Eq, Hash, Ord, PartialEq, PartialOrd)]
#[serde(rename_all = "lowercase")]
enum Action {
    System,
    Proxy,
    Block,
}

#[derive(Debug, Deserialize, Eq, Hash, PartialEq)]
#[serde(deny_unknown_fields)]
struct Protection {
    strict: bool,
    rules: BTreeMap<String, Action>,
    #[serde(default)]
    blocked: Vec<String>,
    #[serde(default, deserialize_with = "fixed_proxy")]
    proxy: Option<SocketAddrV4>,
}

fn fixed_proxy<'de, D: serde::Deserializer<'de>>(
    input: D,
) -> Result<Option<SocketAddrV4>, D::Error> {
    let raw = String::deserialize(input)?;
    let address = raw
        .parse::<SocketAddrV4>()
        .ok()
        .filter(|a| a.ip().is_loopback() && a.port() > 0 && a.to_string() == raw)
        .ok_or_else(|| serde::de::Error::custom("固定代理须为本机 IPv4 回环地址和有效端口。"))?;
    Ok(Some(address))
}

fn valid_pattern(pattern: &str) -> bool {
    let domain = pattern.strip_prefix("*.").unwrap_or(pattern);
    let Some((_, tld)) = domain.rsplit_once('.') else {
        return false;
    };
    domain.len() <= 253
        && tld.starts_with(|c: char| c.is_ascii_lowercase())
        && !matches!(
            tld,
            "local" | "localhost" | "localdomain" | "internal" | "lan" | "home" | "arpa" | "onion"
        )
        && domain.split('.').all(|label| {
            (1..=63).contains(&label.len())
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
        })
}

#[derive(Deserialize)]
struct RequestPlan {
    mode: Mode,
    protection: Option<Protection>,
}

// Include the immutable rules in the cache key. A previous direct probe must
// never satisfy a new protected session, even for an identical playlist URL.
#[derive(Clone, Debug, Deserialize, Eq, Hash, PartialEq)]
#[serde(try_from = "RequestPlan")]
pub(crate) struct Plan {
    pub mode: Mode,
    protection: Option<Arc<Protection>>,
}

impl TryFrom<RequestPlan> for Plan {
    type Error = &'static str;

    fn try_from(request: RequestPlan) -> Result<Self, Self::Error> {
        if let Some(protection) = &request.protection {
            if protection.strict && protection.proxy.is_some() {
                return Err("严格防护不能指定固定代理。");
            }
            let blocked = &protection.blocked;
            if protection.rules.len() > 128
                || blocked.len() > 128
                || blocked.iter().map(String::len).sum::<usize>() > 12 * 1024
                || blocked.iter().collect::<BTreeSet<_>>().len() != blocked.len()
                || !protection
                    .rules
                    .keys()
                    .chain(blocked)
                    .all(|p| valid_pattern(p))
            {
                return Err("网络规则格式无效。");
            }
        }
        Ok(Self {
            mode: request.mode,
            protection: request.protection.map(Arc::new),
        })
    }
}

impl From<Mode> for Plan {
    fn from(mode: Mode) -> Self {
        Self {
            mode,
            protection: None,
        }
    }
}

impl Plan {
    pub fn mobile(mode: Mode, protection: Option<&serde_json::Value>) -> Result<Self> {
        let protection = protection
            .cloned()
            .map(serde_json::from_value)
            .transpose()?;
        Self::try_from(RequestPlan { mode, protection }).map_err(|error| anyhow::anyhow!(error))
    }

    pub fn restrict(&self, url: &Url, current: Mode) -> Result<Mode> {
        let Some(policy) = &self.protection else {
            return Ok(current);
        };
        // url::Url has already normalized the DNS name and validated the authority.
        let host = url.host_str().unwrap_or_default().trim_end_matches('.');
        let matches = |pattern: &str| {
            pattern == host || pattern.strip_prefix('*').is_some_and(|s| host.ends_with(s))
        };
        ensure!(
            !policy.blocked.iter().any(|pattern| matches(pattern)),
            PolicyBlocked("来源拦截规则已禁止访问该媒体域名。")
        );
        let strongest = policy
            .rules
            .iter()
            .filter_map(|(pattern, action)| matches(pattern).then_some(*action))
            .max();
        ensure!(
            strongest != Some(Action::Block),
            PolicyBlocked("自定义规则已禁止访问该媒体域名。")
        );
        if let Some(proxy) = policy.proxy {
            let check_system = strongest.is_some()
                || matches!(
                    current,
                    Mode::Fixed {
                        check_system: true,
                        ..
                    }
                );
            return Ok(Mode::Fixed {
                proxy,
                check_system,
            });
        }
        Ok(
            if policy.strict || current == Mode::Proxy || strongest == Some(Action::Proxy) {
                Mode::Proxy
            } else if strongest == Some(Action::System) {
                Mode::System
            } else {
                current
            },
        )
    }

    pub fn at(mut self, url: &Url) -> Result<Self> {
        self.mode = self.restrict(url, self.mode)?;
        Ok(self)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn rules_are_label_bounded_and_cannot_downgrade_an_inherited_restriction() {
        let plan = Plan::mobile(
            Mode::Direct,
            Some(&json!({
                "strict": false,
                "rules": {
                    "*.example.org": "proxy",
                    "cdn.example.org": "system",
                    "video.example.org": "block",
                    "file.example.net": "system"
                }
            })),
        )
        .unwrap();
        let route = |url: &str, mode| plan.restrict(&Url::parse(url).unwrap(), mode);
        assert_eq!(
            route("https://example.org/", Mode::Direct).unwrap(),
            Mode::Direct
        );
        assert_eq!(
            route("https://cdnexample.org/", Mode::Auto).unwrap(),
            Mode::Auto
        );
        assert_eq!(
            route("https://CDN.EXAMPLE.ORG./", Mode::Direct).unwrap(),
            Mode::Proxy
        );
        assert_eq!(
            route("https://a.b.example.org/", Mode::Auto).unwrap(),
            Mode::Proxy
        );
        assert_eq!(
            route("https://file.example.net/", Mode::Auto).unwrap(),
            Mode::System
        );
        assert_eq!(
            route("https://file.example.net/", Mode::Proxy).unwrap(),
            Mode::Proxy
        );
        assert!(
            route("https://video.example.org/", Mode::Proxy)
                .unwrap_err()
                .is::<PolicyBlocked>()
        );
    }

    #[test]
    fn rejects_invalid_fixed_proxies_and_blocklist_snapshots() {
        for proxy in [
            "",
            "127.1:80",
            "127.00.0.1:80",
            "127.0.0.1:080",
            "127.0.0.1:0",
            "127.0.0.1:65536",
            "127.0.0.1:80\n",
            "localhost:80",
            "10.0.0.1:80",
            "[::1]:80",
            "user@127.0.0.1:80",
            "http://127.0.0.1:80",
            "127.0.0.1:80/a.pac",
        ] {
            let policy = json!({"strict": false, "rules": {}, "proxy": proxy});
            assert!(Plan::mobile(Mode::Auto, Some(&policy)).is_err(), "{proxy}");
        }
        let too_many: Vec<_> = (0..129).map(|i| format!("{i}.example")).collect();
        let too_long: Vec<_> = (0..128)
            .map(|i| format!("{i}.{}.{}.example", "a".repeat(63), "b".repeat(32)))
            .collect();
        for blocked in [
            vec!["*.example".to_owned()],
            vec!["localhost.local".to_owned()],
            vec!["127.0.0.1".to_owned()],
            vec!["a.example".to_owned(); 2],
            too_many,
            too_long,
        ] {
            let policy = json!({"strict": false, "rules": {}, "blocked": blocked});
            assert!(Plan::mobile(Mode::Direct, Some(&policy)).is_err());
        }
        for policy in [
            json!({"strict": true, "rules": {}, "proxy": "127.0.0.1:80"}),
            json!({"strict": false, "rules": {}, "proxy": null}),
        ] {
            assert!(Plan::mobile(Mode::System, Some(&policy)).is_err());
        }
    }

    #[test]
    fn independent_blocklist_wins_over_user_rules_and_uses_complete_labels() -> Result<()> {
        for strict in [false, true] {
            let policy = json!({
                "strict": strict, "rules": {"cdn.example.org": "system", "file.example.net": "proxy"},
                "blocked": ["*.example.org", "file.example.net"]
            });
            let plan = Plan::mobile(Mode::Auto, Some(&policy))?;
            for name in ["example.org", "cdnexample.org", "sub.file.example.net"] {
                plan.restrict(&Url::parse(&format!("https://{name}/"))?, Mode::Auto)?;
            }
            for name in ["CDN.Example.Org.", "a.b.example.org", "file.example.net"] {
                let url = Url::parse(&format!("https://{name}/"))?;
                assert!(
                    plan.restrict(&url, Mode::Auto)
                        .unwrap_err()
                        .is::<PolicyBlocked>()
                );
            }
        }
        Ok(())
    }

    #[test]
    fn strict_includes_custom_hosts_and_rejects_invalid_configuration() {
        let policy = json!({"strict": true, "rules": {"site.example.com": "system"}});
        let plan = Plan::mobile(Mode::Direct, Some(&policy)).unwrap();
        for host in ["site.example.com", "unlisted.example.com"] {
            let url = Url::parse(&format!("https://{host}/")).unwrap();
            assert_eq!(plan.restrict(&url, Mode::Auto).unwrap(), Mode::Proxy);
        }
        for invalid in [
            json!({"strict": true, "rules": {"*.": "block"}}),
            json!({"strict": true, "rules": {"a.example.org": "allow"}}),
            json!({"rules": {}}),
        ] {
            assert!(Plan::mobile(Mode::System, Some(&invalid)).is_err());
        }
    }
}
