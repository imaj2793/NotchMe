#!/bin/sh
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
APP_DIR="$ROOT_DIR/build/NotchMe.app"
DMG_PATH="$ROOT_DIR/build/NotchMe-Installer.dmg"
STAGE_DIR="$ROOT_DIR/build/dmg-stage"

if [ ! -d "$APP_DIR" ]; then
  echo "Error: $APP_DIR tidak ditemukan. Jalankan ./Scripts/package-app.sh dulu." >&2
  exit 1
fi

rm -rf "$STAGE_DIR" "$DMG_PATH"
mkdir -p "$STAGE_DIR"
cp -R "$APP_DIR" "$STAGE_DIR/NotchMe.app"
ln -s /Applications "$STAGE_DIR/Applications"

hdiutil create \
  -volname "NotchMe" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH" >/dev/null

rm -rf "$STAGE_DIR"
echo "Created $DMG_PATH"
