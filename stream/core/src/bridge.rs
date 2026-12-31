use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};

use anyhow::{Context, Result};
use serde_json::{Value, json};
use togata_stream::mobile::{self, Relay};

#[path = "portable.rs"]
mod portable;

// The tokenized loopback URL is also the handle. A stale close cannot stop a
// replacement listener, even when the OS has already recycled the port.
static RELAYS: LazyLock<Mutex<HashMap<String, Relay>>> = LazyLock::new(Default::default);

pub fn command(data: &Value) -> Option<Result<Value>> {
    match data["op"].as_str()? {
        "portableSeal" | "portableOpen" => Some(portable::command(data)),
        "vpnRoutes" => {
            let routed = data["address"]
                .as_str()
                .and_then(|text| text.parse().ok())
                .is_some_and(mobile::vpn_routes);
            Some(Ok(json!({"routed":routed})))
        }
        "systemProxy" => Some(
            mobile::system_proxy(data["origin"].as_str().unwrap_or_default())
                .map(|proxy| json!({"proxy": proxy})),
        ),
        "networkChanged" => {
            mobile::network_changed();
            if data["routesOnly"] != true {
                crate::peer_pool::network_changed();
            }
            Some(Ok(json!({})))
        }
        "relayOpen" => Some(open(data)),
        "relayPrefetch" => Some(prefetch(data)),
        "relayPlaybackIssue" | "relaySeek" => Some(playback(data)),
        "relayProbeIssue" => {
            let relays = RELAYS.lock().unwrap();
            let issue = data["url"].as_str().and_then(|url| relays.get(url)).and_then(Relay::probe_issue);
            Some(Ok(json!({"issue":issue})))
        }
        "relayClose" => Some(close(data)),
        _ => None,
    }
}

fn open(data: &Value) -> Result<Value> {
    let url = data["url"].as_str().context("缺少中继地址")?;
    let hls = data["hls"].as_bool().context("缺少中继类型")?;
    let _runtime = crate::RUNTIME.enter();
    let mode = match data.get("mode") {
        None => "system",
        Some(value) => value.as_str().context("媒体线路格式无效")?,
    };
    let relay = mobile::open_with_policy(
        url,
        hls,
        data["vodOnly"] == true,
        mode,
        data.get("protection"),
    )?;
    let reply = json!({"url": relay.url});
    RELAYS.lock().unwrap().insert(relay.url.clone(), relay);
    Ok(reply)
}

fn prefetch(data: &Value) -> Result<Value> {
    let url = data["url"].as_str().context("缺少中继会话")?;
    let enabled = data["enabled"].as_bool().context("缺少预取状态")?;
    let relays = RELAYS.lock().unwrap();
    let relay = relays.get(url).context("中继会话已结束")?;
    relay.set_prefetch(enabled);
    Ok(json!({}))
}

fn playback(data: &Value) -> Result<Value> {
    let url = data["url"].as_str().context("缺少中继会话")?;
    let relays = RELAYS.lock().unwrap();
    let relay = relays.get(url).context("中继会话已结束")?;
    if data["op"] == "relaySeek" {
        relay.seek();
    } else if let Some(seconds) = data.get("seconds") {
        relay.buffer(
            seconds.as_f64().context("缺少剩余缓冲时长")?,
            data["speed"].as_f64().context("缺少播放倍速")?,
        )?;
    }
    let mut result = json!({"failed": relay.playback_failed()});
    if relay.policy_blocked() {
        result["policyBlocked"] = json!(true);
    }
    Ok(result)
}

fn close(data: &Value) -> Result<Value> {
    let url = data["url"].as_str().context("缺少中继会话")?;
    let relay = RELAYS.lock().unwrap().remove(url);
    if relay.is_some_and(|relay| relay.had_policy_block()) {
        return Ok(json!({"policyBlocked": true}));
    }
    Ok(json!({}))
}

#[test]
fn route_check_fails_closed_for_missing_or_non_synthetic_addresses() {
    for address in ["localhost", "127.0.0.1", "192.168.1.1", "::1", "8.8.8.8", ""] {
        let result = command(&json!({"op":"vpnRoutes", "address":address})).unwrap().unwrap();
        assert_eq!(result, json!({"routed":false}));
    }
}

#[test]
fn replacement_relay_survives_stale_close() {
    let request =
        br#"{"op":"relayOpen","url":"https://media.example.org/movie?secret=1","hls":true}"#;
    let first = crate::command(request).unwrap();
    let next = crate::command(request).unwrap();
    let url = next["url"].as_str().unwrap();
    assert!(url.starts_with("http://127.0.0.1:") && url.ends_with(".m3u8"));
    assert!(!url.contains("secret"));
    let stop = |session: &Value| {
        let request = json!({"op":"relayClose","url":session["url"]});
        crate::command(request.to_string().as_bytes()).unwrap();
    };
    stop(&first);
    stop(&first);
    assert!(RELAYS.lock().unwrap().contains_key(url));
    let change = |session: &Value, enabled| {
        let request = json!({"op":"relayPrefetch","url":session["url"],"enabled":enabled});
        crate::command(request.to_string().as_bytes())
    };
    assert!(change(&first, true).is_err());
    change(&next, true).unwrap();
    change(&next, false).unwrap();
    for op in ["relayPlaybackIssue", "relaySeek"] {
        let request = |session: &Value| {
            crate::command(json!({"op":op,"url":session["url"]}).to_string().as_bytes())
        };
        assert!(request(&first).is_err());
        assert_eq!(request(&next).unwrap(), json!({"failed":false}));
    }
    stop(&next);
    assert!(!RELAYS.lock().unwrap().contains_key(url));
}
