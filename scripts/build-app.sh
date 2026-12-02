#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
ARCHES="${GATO_ARCHES:-$(uname -m)}"
APP="$ROOT/dist/Gato Chismoso.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
ICON_SOURCE="$ROOT/assets/identidad-2026-11/dock.png"
ICONSET="$ROOT/.build/GatoChismoso.iconset"
RELEASE_DIR="$ROOT/.build/release"
BINARY="$RELEASE_DIR/gato-chismoso"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$ROOT/Support/Info.plist")"

read -r -a ARCH_LIST <<< "$ARCHES"
mkdir -p "$RELEASE_DIR"
ARCH_BINARIES=()

for arch in "${ARCH_LIST[@]}"; do
  case "$arch" in
    arm64|x86_64) ;;
    *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
  esac

  arch_binary="$RELEASE_DIR/gato-chismoso-$arch"
  swiftc \
    -parse-as-library \
    -sdk "$SDK" \
    -target "$arch-apple-macos13.0" \
    -O \
    -whole-module-optimization \
    -framework AppKit \
    -framework AVFoundation \
    -framework CoreAudio \
    -framework CoreGraphics \
    -framework CoreMedia \
    -framework ScreenCaptureKit \
    -framework Security \
    -framework SwiftUI \
    -framework UserNotifications \
    "$ROOT"/Sources/GatoChismosoCore/*.swift \
    "$ROOT"/Sources/GatoChismoso/*.swift \
    -o "$arch_binary"
  ARCH_BINARIES+=("$arch_binary")
done

if [[ ${#ARCH_BINARIES[@]} -eq 1 ]]; then
  cp "${ARCH_BINARIES[0]}" "$BINARY"
else
  lipo -create "${ARCH_BINARIES[@]}" -output "$BINARY"
fi

rm -rf "$APP"
mkdir -p "$MACOS" "$RESOURCES"
cp "$BINARY" "$MACOS/gato-chismoso"
cp "$ROOT/Support/Info.plist" "$CONTENTS/Info.plist"
if [[ -n "${GATO_RELEASE_VERSION:-}" ]]; then
  if /usr/libexec/PlistBuddy -c 'Print :GatoReleaseVersion' "$CONTENTS/Info.plist" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c "Set :GatoReleaseVersion $GATO_RELEASE_VERSION" "$CONTENTS/Info.plist"
  else
    /usr/libexec/PlistBuddy -c "Add :GatoReleaseVersion string $GATO_RELEASE_VERSION" "$CONTENTS/Info.plist"
  fi
fi
if [[ -n "${GATO_BUILD_NUMBER:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $GATO_BUILD_NUMBER" "$CONTENTS/Info.plist"
fi
sips -z 256 256 "$ROOT/assets/identidad-2026-11/personaje.png" --out "$RESOURCES/gato-chismoso-icon.png" >/dev/null

rm -rf "$ICONSET"
mkdir -p "$ICONSET"
sips -z 16 16 "$ICON_SOURCE" --out "$ICONSET/icon_16x16.png" >/dev/null
sips -z 32 32 "$ICON_SOURCE" --out "$ICONSET/icon_16x16@2x.png" >/dev/null
sips -z 32 32 "$ICON_SOURCE" --out "$ICONSET/icon_32x32.png" >/dev/null
sips -z 64 64 "$ICON_SOURCE" --out "$ICONSET/icon_32x32@2x.png" >/dev/null
sips -z 128 128 "$ICON_SOURCE" --out "$ICONSET/icon_128x128.png" >/dev/null
sips -z 256 256 "$ICON_SOURCE" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
sips -z 256 256 "$ICON_SOURCE" --out "$ICONSET/icon_256x256.png" >/dev/null
sips -z 512 512 "$ICON_SOURCE" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
sips -z 512 512 "$ICON_SOURCE" --out "$ICONSET/icon_512x512.png" >/dev/null
cp "$ICON_SOURCE" "$ICONSET/icon_512x512@2x.png"
iconutil -c icns "$ICONSET" -o "$RESOURCES/AppIcon.icns"

xattr -cr "$APP"
if [[ -n "${GATO_SIGN_IDENTITY:-}" ]]; then
  /usr/bin/codesign --force --deep --options runtime --sign "$GATO_SIGN_IDENTITY" "$APP" >/dev/null
else
  /usr/bin/codesign \
    --force \
    --deep \
    --sign - \
    --requirements "=designated => identifier \"$BUNDLE_ID\"" \
    "$APP" >/dev/null
fi

echo "$APP"
