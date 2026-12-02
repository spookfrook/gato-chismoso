#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
SOURCES=()
for source in "$ROOT"/Sources/GatoChismoso/*.swift; do
  [[ "$source" == */EntryPoint.swift ]] || SOURCES+=("$source")
done
mkdir -p "$ROOT/.build/tests"
swiftc -parse-as-library -sdk "$SDK" -target "$(uname -m)-apple-macos13.0" \
  -framework AppKit -framework AVFoundation -framework CoreAudio -framework CoreGraphics \
  -framework CoreMedia -framework ScreenCaptureKit -framework Security -framework SwiftUI \
  -framework UserNotifications "$ROOT"/Sources/GatoChismosoCore/*.swift "${SOURCES[@]}" \
  "$ROOT/scripts/workspace-tests.swift" -o "$ROOT/.build/tests/gato-workspace-tests"
"$ROOT/.build/tests/gato-workspace-tests"
