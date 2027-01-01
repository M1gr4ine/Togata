#!/bin/bash
# Run only on the disposable Apple CI runner, using synthetic local data.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${GITHUB_ACTIONS:-}" == true && "$PREVIOUS_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
source tool/apple-version.sh
work=$(mktemp -d "$RUNNER_TEMP/togata-upgrade.XXXXXX")

seed() {
  mkdir -p "$profile"
  test ! -e "$profile/library.json"
  cat > "$profile/library.json" <<'EOF'
{"online":false,"selectedSites":[],"showChineseSubtitles":false,"watchlist":[{"id":"probe:1","title":"Probe","indexed":true}],"history":[{"movie":{"id":"probe:1","title":"Probe","indexed":true},"position":123,"duration":1200,"updated":"2026-12-28T00:00:00Z"}]}
EOF
}

verify() {
  python3 - "$profile/library.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8') as f:
    data = json.load(f)
assert data['showChineseSubtitles'] is False and data['selectedSites'] == []
assert any(item['id'] == 'probe:1' for item in data['watchlist'])
assert any(row['movie']['id'] == 'probe:1' and row['position'] == 123 for row in data['history'])
PY
}

case "$1" in
  macos)
    base="https://github.com/M1gr4ine/Togata/releases/download/$PREVIOUS_TAG"
    (
      cd "$work"
      for f in SHA256SUMS.txt Togata-macOS.zip; do
        curl -fsSL --retry 3 -o "$f" "$base/$f"
      done
      grep '  Togata-macOS\.zip$' SHA256SUMS.txt | shasum -a 256 -c -
      ditto -x -k Togata-macOS.zip .
      codesign --verify --deep --strict Togata.app
    )
    profile="$work/profile"
    seed
    bash macos/smoke.sh "$work/Togata.app" "$profile"
    verify
    mv "$profile/timing.log" "$work/previous.log"
    bash macos/smoke.sh "$output/Togata.app" "$profile"
    verify
    ;;
  ios)
    bash _work/previous/build-ios.sh simulator
    device=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
print(next(d["udid"] for runtime, devices in json.load(sys.stdin)["devices"].items()
           if ".iOS-" in runtime for d in devices if d["name"].startswith("iPhone")))
')
    xcrun simctl bootstatus "$device" -b
    # The preceding XCTest job may have installed the host on this CI simulator.
    xcrun simctl uninstall "$device" app.togata || true
    previous=_work/previous/build/ios/iphonesimulator/Runner.app
    for app in "$previous" build/ios/iphonesimulator/Runner.app; do
      xcrun simctl install "$device" "$app"
      profile="$(xcrun simctl get_app_container "$device" app.togata data)/Library/Application Support/profile"
      if [[ "$app" == "$previous" ]]; then seed; fi
      test ! -e "$profile/library.lock"
      xcrun simctl launch "$device" app.togata
      for ((i=0; i<120; ++i)); do
        if [[ -f "$profile/library.lock" ]]; then break; fi
        sleep 0.5
      done
      test -f "$profile/library.lock"
      sleep 3
      # The lock file can outlive a failed launch. Require a live library.
      python3 - "$profile/library.lock" <<'PY'
import fcntl, sys
with open(sys.argv[1], 'r+b') as f:
    try:
        fcntl.lockf(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except (BlockingIOError, PermissionError):
        pass
    else:
        raise SystemExit('应用未持有片库锁')
PY
      xcrun simctl terminate "$device" app.togata
      verify
      mv "$profile/library.lock" "$work/$(basename "$(dirname "$app")")-$RANDOM.lock"
    done
    ;;
  *) exit 2 ;;
esac
echo "$1 升级检查通过，$PREVIOUS_TAG → ${version}，保留想看、播放位置、字幕偏好和片源设置。"
