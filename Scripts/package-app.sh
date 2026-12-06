#!/bin/sh
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
APP_DIR="$ROOT_DIR/build/NotchMe.app"
CONTENTS_DIR="$APP_DIR/Contents"

cd "$ROOT_DIR"
swift build -c release

rm -rf "$APP_DIR"
mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources"
cp .build/release/NotchMe "$CONTENTS_DIR/MacOS/NotchMe"
cp Packaging/Info.plist "$CONTENTS_DIR/Info.plist"

echo "Created $APP_DIR"
