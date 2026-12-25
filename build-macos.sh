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
if library.mpv_client_api_version() >> 16 != 2:
    sys.exit("需要 libmpv 2.x 接口。")
PY

bash tool/prepare-apple.sh
flutter pub get --enforce-lockfile
mkdir -p macos/Flutter/ephemeral
cat > macos/Flutter/ephemeral/Togata.xcconfig <<EOF
TOGATA_MPV_PREFIX = $mpv_prefix
TOGATA_RUST_TARGET = $target
EXCLUDED_ARCHS = $excluded
EOF
for size in 16 32 64 128 256 512 1024; do
  sips -z "$size" "$size" resources/Eri.png \
    --out "macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_$size.png" >/dev/null
done

bash tool/build-apple-core.sh macos
cargo fetch --locked --manifest-path stream/Cargo.toml
cargo build --release --locked --manifest-path stream/Cargo.toml --target "$target" --target-dir artifacts/macos-stream
python3 tool/rust_notices.py artifacts/macos-stream/Rust-THIRD-PARTY-NOTICES.txt "$target"

flutter build macos --release --no-pub --target lib/main.dart
app=build/macos/Build/Products/Release/Togata.app
binary="$app/Contents/MacOS/Togata"
otool -L "$binary" | grep 'libmpv'
test -x "$app/Contents/MacOS/togata-stream"
test -s "$app/Contents/Resources/content/films.json"
exports=$(nm -gUj "$binary")
for symbol in listenWindow windowCommand openWebsite protectSettings cacheBudget \
              videoWindow attachVideo detachVideo togata_core_command togata_core_free; do
  if ! grep -Fxq "_$symbol" <<< "$exports"; then
    echo "缺少 Dart FFI 所需符号：$symbol" >&2
    exit 1
  fi
done
codesign --verify --deep --strict "$app"
mkdir -p outputs/Togata.app
rsync -a --delete "$app/" outputs/Togata.app/
codesign --verify --deep --strict outputs/Togata.app
echo "已构建 outputs/Togata.app（本机架构，依赖本机 libmpv）。"
