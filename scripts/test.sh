#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=27.0
export CARGO_TARGET_DIR="$PWD/target"
mkdir -p target/screens target/checks
cargo fmt --check
cargo test --locked
cargo build --locked --release --lib
swift=(xcrun swiftc -swift-version 6 -target arm64-apple-macosx27.0 -warnings-as-errors -O -whole-module-optimization -import-objc-header bridge/MyPaste.h)
lib=(target/release/libmypaste_core.a -lsqlite3)
xcrun swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 -warnings-as-errors -O tests/Receiver.swift -o target/checks/check-receiver
"${swift[@]}" mac/History.swift mac/Clipboard.swift mac/ImageFiles.swift mac/Platform.swift mac/Bindings.swift mac/Rich.swift tests/Integration.swift "${lib[@]}" -o target/checks/clipboard
target/checks/clipboard
"${swift[@]}" -D PANEL_TEST mac/*.swift tests/PanelTest.swift tests/Advanced.swift tests/OnboardingTest.swift tests/RichAppearanceTest.swift "${lib[@]}" -o target/checks/panel
python3 tests/WebFixture.py
