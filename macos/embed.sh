#!/bin/bash
# Run inside the Runner target, before Xcode signs the outer application.
set -euo pipefail
cd "$PROJECT_DIR/.."
resources="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
helper="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/togata-stream"

mkdir -p "$resources/content" "$resources/licenses"
rsync -a --delete content/ "$resources/content/"
cp LICENSE "$resources/licenses/Togata-GPL-3.0.txt"
cp "$FLUTTER_ROOT/LICENSE" "$resources/licenses/Flutter.txt"
cp artifacts/macos-stream/Rust-THIRD-PARTY-NOTICES.txt "$resources/licenses/"
cp artifacts/apple-core/macos/Core-NOTICES.txt "$resources/licenses/"
install -m 755 "artifacts/macos-stream/$TOGATA_RUST_TARGET/release/togata-stream" "$helper"
codesign --force --sign - "$helper"
