#!/bin/sh
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
APP_DIR="$ROOT_DIR/build/NotchMe.app"
CONTENTS_DIR="$APP_DIR/Contents"
DEV_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
ARM_BINARY="$ROOT_DIR/build/NotchMe-arm64"
INTEL_BINARY="$ROOT_DIR/build/NotchMe-x86_64"

cd "$ROOT_DIR"
for ARCH in arm64 x86_64; do
    DEVELOPER_DIR="$DEV_DIR" xcodebuild -quiet \
        -scheme NotchMe \
        -configuration Release \
        -destination "platform=macOS,arch=$ARCH" \
        -derivedDataPath "$ROOT_DIR/build/DerivedData-$ARCH" \
        build
    cp "$ROOT_DIR/build/DerivedData-$ARCH/Build/Products/Release/NotchMe" "$ROOT_DIR/build/NotchMe-$ARCH"
done

rm -rf "$APP_DIR"
mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources"
/usr/bin/lipo -create "$ARM_BINARY" "$INTEL_BINARY" -output "$CONTENTS_DIR/MacOS/NotchMe"
cp Packaging/Info.plist "$CONTENTS_DIR/Info.plist"
cp Packaging/AppIcon.icns "$CONTENTS_DIR/Resources/AppIcon.icns"

# Bind the bundle metadata and a stable bundle identifier into the final
# universal app signature. Without this, macOS can show Accessibility enabled
# for the app while AXIsProcessTrusted() still reports false.
/usr/bin/codesign --force --deep --sign - --identifier dev.notchme.app "$APP_DIR"

echo "Created $APP_DIR"
