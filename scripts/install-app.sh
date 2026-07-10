#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="$ROOT/dist/Gato Chismoso.app"
DESTINATION="/Applications/Gato Chismoso.app"

"$ROOT/scripts/build-app.sh" >/dev/null
if pgrep -f "$DESTINATION/Contents/MacOS/gato-chismoso" >/dev/null 2>&1; then
  echo "Gato Chismoso esta abierta. Sal de la app antes de instalar para no interrumpir una grabacion." >&2
  exit 1
fi
rm -rf "$DESTINATION"
ditto "$SOURCE" "$DESTINATION"
xattr -cr "$DESTINATION"
codesign --verify --deep --strict "$DESTINATION"
open "$DESTINATION"
echo "$DESTINATION"
