use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};

use anyhow::{Context, Result};
use serde_json::{Value, json};
use togata_stream::mobile::{self, Relay};

// The tokenized loopback URL is also the handle. A stale close cannot stop a
// replacement listener, even when the OS has already recycled the port.
static RELAYS: LazyLock<Mutex<HashMap<String, Relay>>> = LazyLock::new(Default::default);

pub fn command(data: &Value) -> Option<Result<Value>> {
    match data["op"].as_str()? {
        "relayOpen" => Some(open(data)),
        "relayClose" => Some(close(data)),
        _ => None,
    }
}

fn open(data: &Value) -> Result<Value> {
    let url = data["url"].as_str().context("缺少中继地址")?;
    let hls = data["hls"].as_bool().context("缺少中继类型")?;
    let _runtime = crate::RUNTIME.enter();
    let relay = mobile::open(url, hls, data["vodOnly"] == true)?;
    let reply = json!({"url": relay.url});
    RELAYS.lock().unwrap().insert(relay.url.clone(), relay);
    Ok(reply)
}

fn close(data: &Value) -> Result<Value> {
    let url = data["url"].as_str().context("缺少中继会话")?;
    RELAYS.lock().unwrap().remove(url);
    Ok(json!({}))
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
    stop(&next);
    assert!(!RELAYS.lock().unwrap().contains_key(url));
}
