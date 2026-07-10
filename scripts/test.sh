#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
ARCH="${GATO_TEST_ARCH:-$(uname -m)}"
OUT="$ROOT/.build/tests/gato-chismoso-tests"

mkdir -p "$(dirname "$OUT")"

swiftc \
  -sdk "$SDK" \
  -target "$ARCH-apple-macos13.0" \
  -framework AVFoundation \
  -framework CoreAudio \
  -framework CoreGraphics \
  -framework CoreMedia \
  -framework ScreenCaptureKit \
  -framework Security \
  "$ROOT"/Sources/GatoChismosoCore/*.swift \
  "$ROOT/Tests/GatoChismosoCoreTests/main.swift" \
  -o "$OUT"

"$OUT"
