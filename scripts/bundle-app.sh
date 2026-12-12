#!/bin/bash
# Builds "Ferry for Mac.app" (the public build of Ferry, own bundle id and folders): the SwiftUI app + `ferry` CLI (Contents/SharedSupport/bin), with the engine cloned into
# Contents/SharedSupport/engine. The CLI lives in SharedSupport/bin, apart from the app binary.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$ROOT"
[ -x engine/bin/wine ] || { echo "engine/ missing: run scripts/build-wine.sh first"; exit 1; }
swift build -c release --product FerryApp
swift build -c release --product ferry
BIN="$(swift build -c release --show-bin-path)"
APP="$ROOT/build/Ferry for Mac.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/SharedSupport/bin"
cp "$BIN/FerryApp" "$APP/Contents/MacOS/Ferry for Mac"
cp "$BIN/ferry" "$APP/Contents/SharedSupport/bin/ferry"
# DirectX 12 pipeline cache (PsoCache.swift): Ferry's d3d12.dll and its warm-up helper, built with llvm-mingw.
[ -f build/pso/d3d12.dll ] && [ -f build/pso/ferrywarm.exe ] || scripts/build-pso.sh
mkdir -p "$APP/Contents/SharedSupport/pso"
cp build/pso/d3d12.dll build/pso/ferrywarm.exe "$APP/Contents/SharedSupport/pso/"
scripts/build-vkcache.sh
mkdir -p "$APP/Contents/SharedSupport/vkcache"
cp build/vkcache/libferryvk.dylib "$APP/Contents/SharedSupport/vkcache/"
cp -c -R engine "$APP/Contents/SharedSupport/engine"   # APFS clone: instant, no extra disk
[ -f build/AppIcon.icns ] || swift scripts/make-icon.swift build
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Ferry for Mac</string>
  <key>CFBundleDisplayName</key><string>Ferry for Mac</string>
  <key>CFBundleIdentifier</key><string>com.treadle.ferryformac</string>
  <key>CFBundleExecutable</key><string>Ferry for Mac</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.6</string>
  <key>CFBundleVersion</key><string>7</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Windows games ask for the microphone for voice chat. Without access they still run and their voice chat records silence.</string>
</dict></plist>
PLIST
# Publishing: drop GStreamer's GPL plugins and the libraries only they use (games don't encode video;
# AC-3/DTS decode through FFmpeg's LGPL decoders), and ship every component's licence (licenses/NOTICES.md).
GST="$APP/Contents/SharedSupport/engine/lib64/gstreamer/lib"
rm -f "$GST"/gstreamer-1.0/libgst{x264,x265,a52dec,dtsdec}.dylib "$GST"/lib{a52,dca,x264,x265}*.dylib
rm -rf "$APP/Contents/Resources/Licenses"; rsync -a --exclude .claude --exclude .DS_Store licenses/ "$APP/Contents/Resources/Licenses/"
# Privacy: compilers bake the build folder (a home path, so the builder's user name) into debug info.
# Strip debug info from every shipped file that holds one, then refuse to finish if any is left.
# The engine copy inside the app is a clone, so engine/ itself is never changed.
PESTRIP=$(command -v x86_64-w64-mingw32-strip || ls tools/llvm-mingw-*/bin/x86_64-w64-mingw32-strip 2>/dev/null | head -1)
LC_ALL=C grep -rl -a -F "/Users/" "$APP" | while IFS= read -r f; do
  case "$(file -b "$f")" in
    Mach-O*) strip -S "$f" 2>/dev/null && { [[ "$f" == *.so || "$f" == *.dylib ]] && codesign -f -s - "$f" 2>/dev/null; true; } ;;
    PE32*) [ -n "$PESTRIP" ] && "$PESTRIP" --strip-debug "$f" ;;
  esac
done
# Wine's .a import libraries are for compiling against Wine, never loaded by a game, and hold build paths.
find "$APP/Contents/SharedSupport/engine" -path "*/lib/wine/*" -name "*.a" -delete
# Allowed: upstream CI machines baked into official binaries (GitHub's "runner", GStreamer's builder).
LEAKS=$(LC_ALL=C grep -rl -a "/Users/[A-Za-z0-9._-]\{1,\}/" "$APP" | while IFS= read -r f; do
  LC_ALL=C grep -a -o "/Users/[A-Za-z0-9._-]*/" "$f" | grep -v -x -e "/Users/runner/" -e "/Users/nirbheek/" -q && echo "$f"; done || true)
[ -z "$LEAKS" ] || { echo "home paths still in the app:"; echo "$LEAKS" | sed "s|$APP/||"; exit 1; }
# Stable designated requirement so any future macOS permission grant survives rebuilds.
codesign -f -s - -r='designated => identifier "com.treadle.ferryformac"' "$APP/Contents/SharedSupport/bin/ferry" "$APP"
file -b "$APP/Contents/MacOS/Ferry for Mac" | grep -q "Mach-O" && [ "$(md5 -q "$APP/Contents/MacOS/Ferry for Mac")" != "$(md5 -q "$APP/Contents/SharedSupport/bin/ferry")" ] || { echo "app binary was overwritten"; exit 1; }
echo "$APP"
