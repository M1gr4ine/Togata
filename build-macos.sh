#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

if [[ "$(uname -s)" != Darwin ]]; then
  echo "macOS 构建需要在装有 Xcode 的 Mac 上运行。" >&2
  exit 1
fi

case "$(uname -m)" in
  arm64) target=aarch64-apple-darwin; excluded=x86_64 ;;
  x86_64) target=x86_64-apple-darwin; excluded=arm64 ;;
  *) echo "不支持的 Mac 架构。" >&2; exit 1 ;;
esac

mpv_prefix=${TOGATA_MPV_PREFIX:-$(brew --prefix mpv)}
if [[ ! -f "$mpv_prefix/include/mpv/render.h" || ! -f "$mpv_prefix/lib/libmpv.dylib" ]]; then
  echo "需要 libmpv 2.x 和开发头文件。请安装 Homebrew mpv 或指定 TOGATA_MPV_PREFIX。" >&2
  exit 1
fi
lipo "$mpv_prefix/lib/libmpv.dylib" -verify_arch "$(uname -m)"
python3 - "$mpv_prefix/lib/libmpv.dylib" <<'PY'
import ctypes
import sys

library = ctypes.CDLL(sys.argv[1])
# Dart playback and speech decoding both look these up at runtime.
for symbol in (
    "mpv_client_api_version", "mpv_create", "mpv_initialize", "mpv_terminate_destroy",
    "mpv_set_option_string", "mpv_set_property_string", "mpv_get_property", "mpv_observe_property",
    "mpv_command_ret", "mpv_wait_event", "mpv_set_wakeup_callback", "mpv_free_node_contents", "mpv_error_string",
):
    if not hasattr(library, symbol):
        sys.exit(f"缺少 Dart FFI 所需的 libmpv 符号：{symbol}")
library.mpv_client_api_version.restype = ctypes.c_ulong
if library.mpv_client_api_version() >> 16 != 2:
    sys.exit("需要 libmpv 2.x 接口。")
PY

source tool/apple-version.sh
bash tool/prepare-apple.sh
flutter pub get --enforce-lockfile
mkdir -p macos/Flutter/ephemeral
cat > macos/Flutter/ephemeral/Togata.xcconfig <<EOF
TOGATA_MPV_PREFIX = $mpv_prefix
TOGATA_RUST_TARGET = $target
TOGATA_VERSION = $version
EXCLUDED_ARCHS = $excluded
EOF
for size in 16 32 64 128 256 512 1024; do
  sips -z "$size" "$size" resources/Eri.png \
    --out "macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_$size.png" >/dev/null
done

# Build the Rust archive and helper for the same minimum OS as Runner.
export MACOSX_DEPLOYMENT_TARGET=12.0
bash tool/build-apple-core.sh macos
cargo fetch --locked --manifest-path stream/Cargo.toml
cargo build --release --locked --manifest-path stream/Cargo.toml --target "$target" --target-dir artifacts/macos-stream
python3 tool/rust_notices.py artifacts/macos-stream/Rust-THIRD-PARTY-NOTICES.txt "$target"

flags=(--release --no-pub --target lib/main.dart "--build-name=${version%%-*}")
if [[ -n "${TOGATA_SYNC_ORIGIN:-}" ]]; then
  flags+=("--dart-define=TOGATA_SYNC_ORIGIN=$TOGATA_SYNC_ORIGIN")
fi
flutter build macos "${flags[@]}"
app=build/macos/Build/Products/Release/Togata.app
test "$(/usr/libexec/PlistBuddy -c 'Print :TogataVersion' "$app/Contents/Info.plist")" = "$version"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" = "${version%%-*}"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")" = "${release##*+}"
binary="$app/Contents/MacOS/Togata"
otool -L "$binary" | grep 'libmpv'
test -x "$app/Contents/MacOS/togata-stream"
lipo "$app/Contents/MacOS/togata-stream" -verify_arch "$(uname -m)"
test -s "$app/Contents/Resources/content/discover.json"
test -s "$app/Contents/Resources/content/series.json"
test -s "$app/Contents/Resources/content/stations/bt-series.json"
test -s "$app/Contents/Resources/licenses/Core-NOTICES.txt"
test -s "$app/Contents/Resources/licenses/Rust-THIRD-PARTY-NOTICES.txt"
exports=$(nm -gUj "$binary")
for symbol in listenWindow windowCommand openWebsite protectSettings cacheBudget \
              videoWindow attachVideo detachVideo togata_core_command togata_core_free; do
  if ! grep -Fxq "_$symbol" <<< "$exports"; then
    echo "缺少 Dart FFI 所需符号：$symbol" >&2
    exit 1
  fi
done
codesign --verify --deep --strict "$app"
mkdir -p "$output/Togata.app"
rsync -a --delete "$app/" "$output/Togata.app/"
codesign --verify --deep --strict "$output/Togata.app"
echo "已构建 $output/Togata.app（本机架构，依赖本机 libmpv）。"
