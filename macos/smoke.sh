#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source tool/apple-version.sh
app="${1:-$output/Togata.app}/Contents/MacOS/Togata"
test -x "$app"
mkdir -p _work/macos-port
work=$(mktemp -d "$PWD/_work/macos-port/smoke.XXXXXX")
movie="$work/本机样片.mp4"
profile="${2:-$work/测试资料}"
test ! -e "$profile/timing.log"

# This path exercises Finder-style startup without opening the online catalogue.
ffmpeg -v error -nostdin -f lavfi -i testsrc2=size=320x240:rate=24 \
  -t 8 -an -c:v mpeg4 -pix_fmt yuv420p "$movie"
"$app" --diagnostics --offline-covers --profile "$profile" "$movie" >"$work/runner.log" 2>&1 &
runner=$!

stop_runner() {
  if kill -0 "$runner" 2>/dev/null; then
    kill -TERM "$runner"
    for ((i=0; i<20; ++i)); do
      if ! kill -0 "$runner" 2>/dev/null; then break; fi
      sleep 0.1
    done
    if kill -0 "$runner" 2>/dev/null; then
      kill -KILL "$runner"
      echo "测试进程没有正常退出。" >&2
      return 1
    fi
  fi
}
trap stop_runner EXIT

for ((i=0; i<180; ++i)); do
  if ! kill -0 "$runner" 2>/dev/null; then break; fi
  if [[ -f "$profile/timing.log" ]] &&
      grep -Fq 'player started 320x240' "$profile/timing.log" &&
      grep -Fq 'Togata: Flutter received video texture' "$work/runner.log"; then
    stop_runner
    trap - EXIT
    echo "通过：Togata.app 打开本机样片，libmpv 解码，Flutter 取得视频纹理。"
    rm -r -- "$work"
    exit 0
  fi
  sleep 0.25
done

echo "未确认解码和 Flutter 取帧。测试现场：$work" >&2
cat "$work/runner.log" >&2
if [[ -f "$profile/timing.log" ]]; then cat "$profile/timing.log" >&2; fi
exit 1
