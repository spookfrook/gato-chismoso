#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-1.0.0-alpha.2}"
APP="$ROOT/dist/Gato Chismoso.app"
ZIP="$ROOT/dist/Gato-Chismoso-$VERSION-macos-universal.zip"
CHECKSUM="$ZIP.sha256"

BUILD_NUMBER="${GATO_BUILD_NUMBER:-}"
if [[ -z "$BUILD_NUMBER" && "$VERSION" =~ alpha\.([0-9]+)$ ]]; then
  BUILD_NUMBER="${BASH_REMATCH[1]}"
fi
if [[ -z "$BUILD_NUMBER" ]]; then
  BUILD_NUMBER="$(date -u +%Y%m%d%H%M)"
fi

GATO_ARCHES="${GATO_ARCHES:-arm64 x86_64}" \
GATO_RELEASE_VERSION="$VERSION" \
GATO_BUILD_NUMBER="$BUILD_NUMBER" \
  "$ROOT/scripts/build-app.sh" >/dev/null
rm -f "$ZIP" "$CHECKSUM"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
(
  cd "$(dirname "$ZIP")"
  shasum -a 256 "$(basename "$ZIP")" > "$(basename "$CHECKSUM")"
)

echo "$ZIP"
echo "$CHECKSUM"
