#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

if [[ "$(uname -s)" != Darwin ]]; then
  echo "iOS 构建需要在装有 Xcode 的 Mac 上运行。" >&2
  exit 1
fi
case "${1:-device}" in
  simulator) platform=iphonesimulator; flags=(--debug --simulator) ;;
  device) platform=iphoneos; flags=(--release --no-codesign) ;;
  *) echo "用法：bash build-ios.sh [simulator|device]" >&2; exit 1 ;;
esac
if [[ -n "${TOGATA_SYNC_ORIGIN:-}" ]]; then
  flags+=("--dart-define=TOGATA_SYNC_ORIGIN=$TOGATA_SYNC_ORIGIN")
fi

bash tool/prepare-apple.sh
flutter pub get --enforce-lockfile
mkdir -p ios/Flutter/ephemeral
echo "ARCHS[sdk=iphonesimulator*] = $(uname -m)" > ios/Flutter/ephemeral/Togata.xcconfig
sips -z 1024 1024 resources/Eri.png \
  --out ios/Runner/Assets.xcassets/AppIcon.appiconset/Togata.png >/dev/null
# Match Runner's deployment target when compiling Rust and its C dependencies.
IPHONEOS_DEPLOYMENT_TARGET=15.0 bash tool/build-apple-core.sh "$platform"
licenses=artifacts/apple-core/ios/licenses
mkdir -p "$licenses"
flutter_root=$(python3 -c 'import pathlib,shutil; print(pathlib.Path(shutil.which("flutter")).resolve().parents[1])')
cp "$flutter_root/LICENSE" "$licenses/Flutter.txt"
cp "artifacts/apple-core/$platform/Core-NOTICES.txt" "$licenses/"
cp native/win-x64/licenses/libmpv/{LGPL-2.1,FFmpeg-COPYING.LGPLv3,mpv-Copyright}.txt "$licenses/"
cat > "$licenses/MPVKit.txt" <<'EOF'
MPVKit 1.1.1 — MPVKit (non-GPL) product, libmpv and FFmpeg.
Package, build instructions and component sources:
https://github.com/mpvkit/MPVKit/tree/1.1.1
https://github.com/mpvkit/MPVKit/blob/1.1.1/Package.swift
EOF

flutter build ios --no-pub --target lib/main_ios.dart "${flags[@]}"
app="build/ios/$platform/Runner.app"
test -s "$app/content/discover.json"
test -s "$app/content/series.json"
test -s "$app/content/stations/bt-series.json"
test -s "$app/licenses/Core-NOTICES.txt"
arch=arm64
if [[ "$platform" == iphonesimulator ]]; then arch=$(uname -m); fi
exports=$(nm -gUj -arch "$arch" "$app/Runner")
for symbol in togata_core_command togata_core_free; do
  if ! grep -Fxq "_$symbol" <<< "$exports"; then
    echo "缺少 Dart FFI 所需符号：$symbol" >&2
    exit 1
  fi
done

# MPVKit can supply libmpv statically or as a linked, embedded framework.
# Check definitions, not undefined references in the Runner symbol table.
mpv_exports=$exports
linked=$(otool -L "$app/Runner")
while read -r image _; do
  case "$image" in
    @rpath/*[Mm][Pp][Vv]*.framework/*) file="$app/Frameworks/${image#@rpath/}" ;;
    @executable_path/Frameworks/*[Mm][Pp][Vv]*.framework/*) file="$app/${image#@executable_path/}" ;;
    *) continue ;;
  esac
  definitions=$(nm -gUj -arch "$arch" "$file")
  mpv_exports+=$'\n'"$definitions"
done <<< "$linked"
for symbol in mpv_client_api_version mpv_create mpv_initialize mpv_terminate_destroy \
              mpv_set_option_string mpv_set_property_string mpv_get_property mpv_observe_property \
              mpv_command_ret mpv_wait_event mpv_set_wakeup_callback mpv_free_node_contents mpv_error_string; do
  if ! grep -Fxq "_$symbol" <<< "$mpv_exports"; then
    echo "缺少 Dart FFI 所需的 libmpv 符号：$symbol" >&2
    exit 1
  fi
done

if [[ "$platform" == iphonesimulator ]]; then
  echo "已构建模拟器应用 $app"
  exit 0
fi
mkdir -p outputs
stage=$(mktemp -d artifacts/apple-core/ios/package.XXXXXXXX)
mkdir "$stage/Payload"
ditto "$app" "$stage/Payload/Runner.app"
ditto -c -k --keepParent "$stage/Payload" "$stage/Togata-iOS.ipa"
mv "$stage/Togata-iOS.ipa" outputs/Togata-iOS.ipa
rm -r "$stage/Payload"
rmdir "$stage"
echo "已构建 outputs/Togata-iOS.ipa（未签名，不能直接装到真机）。"
