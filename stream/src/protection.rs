use std::collections::BTreeMap;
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
            if protection.rules.len() > 128
                || !protection.rules.keys().all(|pattern| {
                    let domain = pattern.strip_prefix("*.").unwrap_or(pattern);
                    domain.len() <= 253
                        && domain.contains('.')
                        && domain.split('.').all(|label| {
                            (1..=63).contains(&label.len())
                                && !label.starts_with('-')
                                && !label.ends_with('-')
                                && label.bytes().all(|c| {
                                    c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-'
                                })
                        })
                })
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
        let mut strongest = policy.rules.get(host).copied();
        for (pattern, action) in &policy.rules {
            if let Some(suffix) = pattern.strip_prefix('*')
                && host.ends_with(suffix)
            {
                strongest = strongest.max(Some(*action));
            }
        }
        ensure!(
            strongest != Some(Action::Block),
            PolicyBlocked("自定义规则已禁止访问该媒体域名。")
        );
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
