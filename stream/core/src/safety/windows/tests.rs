use super::*;
use crate::tests::test_transfer;
use librqbit::storage::TorrentStorage;
use serde_json::{Value, json};

fn reported(failure: ScanFailure) -> Value {
    let mut state = json!({"url":"previous", "peers":2, "connecting":1, "rate":500});
    let original = anyhow::Error::new(failure).context("outer failure");
    crate::record_failure(&mut state, &original, false);
    assert!(state["url"].is_null());
    assert_eq!(state["peers"], 0);
    assert_eq!(state["connecting"], 0);
    assert_eq!(state["rate"], 0);
    state
}

#[test]
fn failed_apis_preserve_their_own_code_and_never_consume_a_verdict() {
    for (stage, hr, hex) in [
        ("initialize", 0x80070057u32 as i32, "0x80070057"),
        ("session", 0x80004005u32 as i32, "0x80004005"),
        ("session", 1, "0x00000001"),
    ] {
        let state = reported(check_handle(stage, "系统防护", hr, false).unwrap_err());
        assert_eq!(state["failureCode"], UNAVAILABLE);
        assert_eq!(state["scanStage"], stage);
        assert_eq!(state["scanHresult"], hex);
        assert!(state["failure"].as_str().unwrap().contains(hex));
        assert!(state.get("scanResult").is_none());
    }
    check_handle("initialize", "", 0, false).unwrap();
    let null = reported(check_handle("initialize", "初始化失败", 0, true).unwrap_err());
    assert_eq!(null["scanHresult"], "0x00000000");
    assert!(null["failure"].as_str().unwrap().contains("未返回有效句柄"));
    for stage in ["load", "entry"] {
        let state = reported(ScanFailure::win32(stage, "系统防护", 126));
        assert_eq!(state["scanWin32"], "0x0000007E");
        assert!(state.get("scanHresult").is_none());
    }
    for target in [Subject::Readiness, Subject::Manifest, Subject::Media] {
        let state = reported(
            target
                .check(0x80070005u32 as i32, AMSI_RESULT_DETECTED)
                .unwrap_err(),
        );
        assert_eq!(state["failureCode"], UNAVAILABLE);
        assert_eq!(state["scanHresult"], "0x80070005");
        assert!(state.get("scanResult").is_none());
    }
}

#[test]
fn self_check_is_not_a_verdict_on_the_movie_and_only_two_results_pass() {
    let check = reported(
        Subject::Readiness
            .check(0, AMSI_RESULT_DETECTED)
            .unwrap_err(),
    );
    assert_eq!(check["failureCode"], UNAVAILABLE);
    assert_eq!(check["scanStage"], "readiness");
    assert_eq!(check["scanResult"], "0x00008000");
    for subject in [Subject::Manifest, Subject::Media] {
        subject.check(0, AMSI_RESULT_CLEAN).unwrap();
        subject.check(0, AMSI_RESULT_NOT_DETECTED).unwrap();
        for value in [
            -1, 2, 0x3fff, 0x4000, 0x4fff, 0x5000, 0x7fff, 0x8000, 0x8001,
        ] {
            let state = reported(subject.check(0, value).unwrap_err());
            assert_eq!(state["scanStage"], subject.stage());
            assert_eq!(state["scanResult"], format!("0x{value:08X}"));
            let message = state["failure"].as_str().unwrap();
            assert!(message.contains(&format!("AMSI_RESULT 0x{value:08X}")));
            assert_eq!(message.contains("策略"), (0x4000..=0x4fff).contains(&value));
            assert_eq!(
                state["failureCode"],
                if value >= 0x8000 {
                    "bt-scan-threat"
                } else {
                    "bt-scan-blocked"
                }
            );
        }
    }
}

#[tokio::test]
async fn first_piece_failure_survives_a_closed_stream_and_prevents_further_writes()
-> anyhow::Result<()> {
    let transfer = test_transfer();
    let id = "local-scan-failure";
    *transfer.state.lock().unwrap() = json!({
        "stream": id, "url":"previous", "failureCode":"bt-head-timeout"
    });
    let folder = tempfile::tempdir()?;
    let cache = crate::storage::SelectedStorage {
        folder: folder.path().to_owned(),
        video: 0,
        name: "synthetic.mp4".into(),
        safety: std::sync::Arc::new(MediaSafety::new()?),
        declined: transfer.scan_declined.clone(),
    }
    .create_cache(vec![32])?;
    let blocked = &transfer.scan_declined;
    blocked.record(Subject::Media.check(0, AMSI_RESULT_DETECTED).unwrap_err());
    blocked.record(Subject::Media.check(-1, 0).unwrap_err());
    let first = tokio::time::timeout(std::time::Duration::from_secs(1), blocked.wait()).await?;
    assert_eq!(first.code, "bt-scan-threat");
    assert!(cache.pwrite_all(0, 0, b"test").is_err());
    assert!(cache.pread_exact(0, 0, &mut [0; 4]).is_err());

    crate::OPEN.lock().unwrap().insert(id.into(), transfer);
    let send = |op| crate::command(json!({"op":op,"stream":id}).to_string().as_bytes());
    let state = send("btStats")?;
    assert_eq!(state["failureCode"], "bt-scan-threat");
    assert_eq!(state["scanResult"], "0x00008000");
    assert!(state.get("scanHresult").is_none());
    assert!(state["url"].is_null());
    let keep = crate::tests::ffi(json!({"op":"btKeep", "stream":id}));
    assert_eq!(keep["code"], state["failureCode"]);
    assert_eq!(keep["error"], state["failure"]);
    assert_eq!(keep["scanResult"], state["scanResult"]);
    let closed = send("btClose")?;
    assert_eq!(closed["failure"], state["failure"]);
    assert_eq!(closed["failureCode"], state["failureCode"]);
    assert_eq!(send("btClose")?, json!({}));
    Ok(())
}
