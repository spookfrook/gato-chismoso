#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-1.0.0-alpha.1}"
APP="$ROOT/dist/Gato Chismoso.app"
ZIP="$ROOT/dist/Gato-Chismoso-$VERSION-macos-universal.zip"
CHECKSUM="$ZIP.sha256"

GATO_ARCHES="${GATO_ARCHES:-arm64 x86_64}" "$ROOT/scripts/build-app.sh" >/dev/null
rm -f "$ZIP" "$CHECKSUM"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
(
  cd "$(dirname "$ZIP")"
  shasum -a 256 "$(basename "$ZIP")" > "$(basename "$CHECKSUM")"
)

echo "$ZIP"
echo "$CHECKSUM"
