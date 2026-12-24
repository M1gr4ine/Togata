#![cfg(not(feature = "fixture"))]

use std::process::{Command, Stdio};

#[test]
fn production_process_rejects_fixture_arguments_before_opening_a_source() {
    for (option, value) in [
        ("--fixture", "not-a-sample-directory"),
        ("--fixture-range", "http://127.0.0.1:12345/range.mp4"),
    ] {
        let result = Command::new(env!("CARGO_BIN_EXE_togata-stream"))
            .args([option, value])
            .stdin(Stdio::null())
            .output()
            .unwrap();
        assert!(!result.status.success());
        assert!(result.stdout.is_empty());
        assert!(String::from_utf8_lossy(&result.stderr).contains("不支持的媒体进程启动参数"));
    }
}
