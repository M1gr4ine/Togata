#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

platform=${1:?需要 macos、iphoneos 或 iphonesimulator}
case "$platform:$(uname -m)" in
  macos:arm64) target=aarch64-apple-darwin ;;
  macos:x86_64) target=x86_64-apple-darwin ;;
  iphoneos:*) target=aarch64-apple-ios ;;
  iphonesimulator:arm64) target=aarch64-apple-ios-sim ;;
  iphonesimulator:x86_64) target=x86_64-apple-ios ;;
  *) echo "不支持的 Apple 构建目标：$platform" >&2; exit 1 ;;
esac

manifest=platform/apple/bt/Cargo.toml
dest="artifacts/apple-bt/$platform"
cache=artifacts/apple-bt/cargo
mkdir -p "$dest"
rustup target add "$target"
cargo fetch --locked --manifest-path "$manifest"
cargo build --locked --release --target "$target" --target-dir "$cache" --manifest-path "$manifest"
cp "$cache/$target/release/libtogata_bt.a" "$dest/"
python3 tool/rust_notices.py "$dest/BT-NOTICES.txt" "$target" bt
