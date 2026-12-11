#!/bin/bash
# Packs build/Ferry for Mac.app (from scripts/bundle-app.sh) into build/Ferry-for-Mac-<version>.dmg
# with an Applications link, the MIT licence and the Terms of Use, and prints its SHA-256.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$ROOT"
APP="build/Ferry for Mac.app"
[ -d "$APP" ] || { echo "build the app first: scripts/bundle-app.sh"; exit 1; }
V=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
STAGE="build/dmg-stage"; OUT="build/Ferry-for-Mac-$V.dmg"
rm -rf "$STAGE"; mkdir -p "$STAGE"
cp -c -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp LICENSE "$STAGE/LICENSE.txt"
cp TERMS.md "$STAGE/Terms of Use.md"
rm -f "$OUT"
hdiutil create -volname "Ferry for Mac $V" -srcfolder "$STAGE" -fs APFS -format ULFO -ov "$OUT" >/dev/null
shasum -a 256 "$OUT"
