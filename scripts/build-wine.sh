#!/bin/bash
# Builds CodeWeavers' open-source Wine 11.0 (CrossOver 26.3 tree) for Intel/Rosetta, WoW64 (32- and 64-bit apps),
# then assembles engine/: Wine (with its own vkd3d) + Intel libs + MoltenVK + GStreamer + Mono + Gecko + DXMT + DXVK.
set -euo pipefail
REAL="$(cd "$(dirname "$0")/.." && pwd -P)"
ROOT=/tmp/claude/ferrymac-root; mkdir -p /tmp/claude; ln -sfn "$REAL" "$ROOT"
DL="$ROOT/downloads"; P="$ROOT/build/deps"; SRC="$ROOT/build/src/cx/wine"; OBJ="$ROOT/build/wine-obj"
E="$ROOT/engine"; LOGS="$ROOT/build/logs"; GST="$ROOT/build/gst"
mkdir -p "$OBJ" "$LOGS"
[ "$(arch)" = i386 ] || exec arch -x86_64 /bin/bash "$0" "$@"
J=$(getconf _NPROCESSORS_ONLN)
export MACOSX_DEPLOYMENT_TARGET=14.0 CC="$ROOT/scripts/bin/xclang" CXX="$ROOT/scripts/bin/xclang++"
export PATH="/opt/homebrew/opt/bison/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
log() { echo "$(date +%H:%M:%S) $*"; }

# --- GStreamer: unpack the official universal packages (never installed system-wide) ---
GF="$GST/GStreamer.framework/Versions/1.0"
if [ ! -d "$GF/lib" ]; then
  log "unpack gstreamer"
  rm -rf "$GST" "$GST.x"; mkdir -p "$GF"
  for pkg in gstreamer-1.0-1.28.8-universal.pkg gstreamer-1.0-devel-1.28.8-universal.pkg; do
    rm -rf "$GST.x"; pkgutil --expand-full "$DL/$pkg" "$GST.x"
    # each sub-package's Payload is relative to GStreamer.framework/Versions/1.0 (lib/, include/, etc/)
    for pay in "$GST.x"/*.pkg/Payload; do ditto "$pay" "$GF"; done
  done
  rm -rf "$GST.x"
  [ -d "$GF/lib" ] || { echo "GStreamer layout not recognised:"; find "$GST" -maxdepth 4 -type d | head -20; exit 1; }
fi
GST_PC="$GF/lib/pkgconfig"
gpc() { PKG_CONFIG_LIBDIR="$GST_PC" pkg-config --define-variable=prefix="$GF" "$@"; }

# --- MoltenVK (Khronos release, universal) next to the other libs so configure records @rpath/libMoltenVK.dylib ---
if [ ! -e "$P/lib/libMoltenVK.dylib" ]; then
  tar -xf "$DL/MoltenVK-macos.tar" -C "$ROOT/build" MoltenVK/MoltenVK/dynamic/dylib/macOS
  cp "$ROOT/build/MoltenVK/MoltenVK/dynamic/dylib/macOS/libMoltenVK.dylib" "$P/lib/"
fi

# --- configure + build ---
if [ ! -e "$OBJ/.configured" ]; then
  log "configure wine"
  (cd "$OBJ" && "$SRC/configure" --prefix="$E" \
     --enable-archs=i386,x86_64 --disable-tests --disable-winebth_sys \
     --with-coreaudio --with-cups --with-freetype --with-gnutls --with-gstreamer --with-ffmpeg --with-mingw \
     --with-opencl --with-pcap --with-pcsclite --with-pthread --with-sdl --with-vulkan \
     --without-alsa --without-capi --without-dbus --without-fontconfig --without-gettextpo --without-gphoto \
     --without-gssapi --without-inotify --without-krb5 --without-netapi --without-oss --without-pulse \
     --without-sane --without-udev --without-usb --without-v4l2 --without-wayland --without-x \
     CPPFLAGS="-I$P/include" LDFLAGS="-L$P/lib -Wl,-headerpad_max_install_names" \
     PKG_CONFIG_LIBDIR="$P/lib/pkgconfig" \
     FREETYPE_CFLAGS="-I$P/include/freetype2" FREETYPE_LIBS="-L$P/lib -lfreetype" \
     GNUTLS_CFLAGS="-I$P/include" GNUTLS_LIBS="-L$P/lib -lgnutls" \
     SDL2_CFLAGS="-I$P/include/SDL2 -D_THREAD_SAFE" SDL2_LIBS="-L$P/lib -lSDL2" \
     GSTREAMER_CFLAGS="$(gpc --cflags gstreamer-1.0 gstreamer-video-1.0 gstreamer-audio-1.0 gstreamer-tag-1.0)" \
     GSTREAMER_LIBS="$(gpc --libs gstreamer-1.0 gstreamer-video-1.0 gstreamer-audio-1.0 gstreamer-tag-1.0)" \
     FFMPEG_CFLAGS="$(gpc --cflags libavutil libavformat libavcodec)" \
     FFMPEG_LIBS="$(gpc --libs libavutil libavformat libavcodec)" \
  ) > "$LOGS/wine-configure.log" 2>&1 || { tail -40 "$LOGS/wine-configure.log"; exit 1; }
  # OpenGL is auto-detected: on macOS it goes through winemac's CGL, and --with-opengl would demand EGL (X11/Wayland only).
  if grep -q "OpenGL and Direct3D won't be supported" "$LOGS/wine-configure.log"; then echo "configure: OpenGL missing"; exit 1; fi
  grep -E "^configure: (WARNING|error)|won't be supported" "$LOGS/wine-configure.log" | head -30 || true
  touch "$OBJ/.configured"
fi
# Game Mode: macOS only offers it to processes whose Info.plist opts in. Games run inside the wine loader, whose
# Info.plist is embedded from loader/wine_info.plist (source .in for future configures, the generated copy for this one).
for pl in "$SRC/loader/wine_info.plist.in" "$OBJ/loader/wine_info.plist"; do
  [ -f "$pl" ] || continue
  plutil -replace LSApplicationCategoryType -string public.app-category.games "$pl"
  plutil -replace LSSupportsGameMode -bool YES "$pl"    # macOS 26+
  plutil -replace GCSupportsGameMode -bool YES "$pl"    # macOS 14-25
done
# Ferry's own engine fixes. The marker test keeps a re-run from patching twice.
grep -q chromium_needs_in_process_gpu "$SRC/dlls/kernelbase/process.c" ||
  patch -d "$SRC" -p1 < "$ROOT/patches/chromium-in-process-gpu.patch" || { echo "FAIL: chromium-in-process-gpu.patch"; exit 1; }
grep -q ferry_fwd_compat_default "$SRC/dlls/winemac.drv/opengl.c" ||
  patch -d "$SRC" -p1 < "$ROOT/patches/gl-forward-compatible-default.patch" || { echo "FAIL: gl-forward-compatible-default.patch"; exit 1; }
# sfnt2fon (a build-time font tool) links our freetype by @rpath; give it the build's lib folder so it runs mid-build.
grep -q ferry_retina_keeps_original_mode "$SRC/dlls/winemac.drv/display.c" ||
  patch -d "$SRC" -p1 < "$ROOT/patches/retina-keeps-original-mode.patch" || { echo "FAIL: retina-keeps-original-mode.patch"; exit 1; }
grep -q ferry_desktop_size "$SRC/dlls/win32u/sysparams.c" ||
  patch -d "$SRC" -p1 < "$ROOT/patches/desktop-size.patch" || { echo "FAIL: desktop-size.patch"; exit 1; }
grep -q ferry_metal_linear_scaling "$SRC/dlls/winemac.drv/cocoa_window.m" ||
  patch -d "$SRC" -p1 < "$ROOT/patches/metal-linear-scaling.patch" || { echo "FAIL: metal-linear-scaling.patch"; exit 1; }
grep -q ferry_fullscreen_exact_raw "$SRC/dlls/win32u/sysparams.c" ||
  patch -d "$SRC" -p1 < "$ROOT/patches/fullscreen-exact.patch" || { echo "FAIL: fullscreen-exact.patch"; exit 1; }
grep -q ferry_client_view_exact "$SRC/dlls/winemac.drv/window.c" ||
  patch -d "$SRC" -p1 < "$ROOT/patches/client-view-exact.patch" || { echo "FAIL: client-view-exact.patch"; exit 1; }
grep -q ferry_offer_nv12 "$SRC/dlls/winegstreamer/video_decoder.c" ||
  patch -d "$SRC" -p1 < "$ROOT/patches/mf-nv12-switch.patch" || { echo "FAIL: mf-nv12-switch.patch"; exit 1; }
grep -q ferry_both_hands "$SRC/dlls/winemac.drv/mouse.c" ||
  patch -d "$SRC" -p1 < "$ROOT/patches/both-hands-click.patch" || { echo "FAIL: both-hands-click.patch"; exit 1; }
grep -q ferryUpdateCursorDecoupling "$SRC/dlls/winemac.drv/cocoa_app.m" || \
  patch -d "$SRC" -p1 < "$ROOT/patches/mouse-decouple.patch" || { echo "FAIL: mouse-decouple.patch"; exit 1; }
grep -q "no_move" "$SRC/dlls/winemac.drv/mouse.c" || \
  patch -d "$SRC" -p1 < "$ROOT/patches/mouse-click-no-move.patch" || { echo "FAIL: mouse-click-no-move.patch"; exit 1; }
grep -q ferryWarpPending "$SRC/dlls/winemac.drv/cocoa_app.m" || \
  patch -d "$SRC" -p1 < "$ROOT/patches/mouse-decouple-warp-jump.patch" || { echo "FAIL: mouse-decouple-warp-jump.patch"; exit 1; }
grep -q FERRY_COMMAND_BOTH "$SRC/dlls/winemac.drv/mouse.c" || \
  patch -d "$SRC" -p1 < "$ROOT/patches/command-both-click.patch" || { echo "FAIL: command-both-click.patch"; exit 1; }
grep -q FERRY_ALLOW_TEARING "$SRC/dlls/winemac.drv/cocoa_main.m" || \
  patch -d "$SRC" -p1 < "$ROOT/patches/force-vsync.patch" || { echo "FAIL: force-vsync.patch"; exit 1; }
grep -q ferry_app_hidden "$SRC/dlls/winemac.drv/cocoa_main.m" || \
  patch -d "$SRC" -p1 < "$ROOT/patches/vsync-hidden.patch" || { echo "FAIL: vsync-hidden.patch"; exit 1; }
grep -q 'enum { PENDING = 4 }' "$SRC/dlls/winecoreaudio.drv/coreaudio_cocoa.h" || \
  patch -d "$SRC" -p1 < "$ROOT/patches/mic-permission-no-wait.patch" || { echo "FAIL: mic-permission-no-wait.patch"; exit 1; }
make -C "$OBJ" tools/sfnt2fon/sfnt2fon > "$LOGS/wine-tools.log" 2>&1 || { tail -20 "$LOGS/wine-tools.log"; exit 1; }
install_name_tool -add_rpath "$P/lib" "$OBJ/tools/sfnt2fon/sfnt2fon" 2>/dev/null || true
codesign -f -s - "$OBJ/tools/sfnt2fon/sfnt2fon" 2>/dev/null || true
log "make wine (-j$J)"
make -C "$OBJ" -j"$J" > "$LOGS/wine-make.log" 2>&1 || { grep -m20 -E "error:|Error " "$LOGS/wine-make.log"; tail -20 "$LOGS/wine-make.log"; exit 1; }
log "install wine"
rm -rf "$E"; make -C "$OBJ" install > "$LOGS/wine-install.log" 2>&1 || { tail -20 "$LOGS/wine-install.log"; exit 1; }

# --- runtime libraries into engine/lib64 ---
L="$E/lib64"; mkdir -p "$L"
cp -a "$P"/lib/*.dylib "$L/"
# GStreamer keeps its own lib/ + libexec/ layout: its plugins find libraries at @loader_path/../lib.
G="$E/lib64/gstreamer"; mkdir -p "$G/lib" "$G/libexec"
rsync -a --exclude '*.a' --exclude 'pkgconfig' --exclude '*.la' "$GF/lib/" "$G/lib/"
rsync -a "$GF/libexec/" "$G/libexec/"
"$ROOT/scripts/trim-gstreamer.sh" "$G"
# Ferry runs this once ahead of any game to build the plugin registry (Engine.prepareMedia); rpath @executable_path/../lib.
mkdir -p "$G/bin"; cp "$GF/bin/gst-inspect-1.0" "$G/bin/"
cp "$ROOT/build/MoltenVK/MoltenVK/dynamic/dylib/macOS/MoltenVK_icd.json" "$L/"
# Wine dlopens Vulkan as "libvulkan.1.dylib" (SONAME_LIBVULKAN). MoltenVK exports the whole Vulkan API, so it serves
# directly. Without this every process logs a dlerror long enough to overflow Wine's debug buffer, and Wine abort()s
# (ntdll/unix/debug.c append_output): bottle setup spins forever in rundll32 and every game crashes on every layer.
ln -sf libMoltenVK.dylib "$L/libvulkan.1.dylib"

# Wine's unix modules find their libraries relative to themselves, so engine/ can live anywhere (inside Ferry.app).
for f in "$E"/lib/wine/x86_64-unix/*.so; do
  install_name_tool -add_rpath @loader_path/../../../lib64 -add_rpath @loader_path/../../../lib64/gstreamer/lib "$f" 2>/dev/null || true
done
for f in "$E"/bin/wine "$E"/bin/wineserver; do
  [ -L "$f" ] && continue
  install_name_tool -add_rpath @executable_path/../lib64 -add_rpath @executable_path/../lib64/gstreamer/lib "$f" 2>/dev/null || true
done

# --- Mono (.NET) and Gecko (web views): Wine looks for these exact folders ---
mkdir -p "$E/share/wine/mono" "$E/share/wine/gecko"
tar -xJf "$DL/wine-mono-10.4.1-x86.tar.xz" -C "$E/share/wine/mono"
tar -xJf "$DL/wine-gecko-2.47.4-x86.tar.xz" -C "$E/share/wine/gecko"
tar -xJf "$DL/wine-gecko-2.47.4-x86_64.tar.xz" -C "$E/share/wine/gecko"

# --- graphics layers, each in its own folder so a launch can pick one ---
for layer in dxmt dxvk mullion; do rm -rf "$E/lib/$layer"; mkdir -p "$E/lib/$layer"; done
tar -xzf "$DL/dxmt-v0.80-builtin.tar.gz" -C "$E/lib/dxmt" --strip-components 1
# Mullion (github.com/dttdrv/mullion, LGPL): DXMT fork adding Direct3D 12 on Metal. Its winemetal.so finds Wine's
# ntdll.so/winemac.so through @loader_path, so it needs no rpath. aarch64 builds are left out: the engine is x86_64.
tar -xzf "$DL/mullion-v0.5.tar.gz" -C "$E/lib/mullion" --strip-components 1
tar -xzf "$DL/dxvk-macOS-async-v1.10.3-20230507-repack-builtin.tar.gz" -C "$E/lib/dxvk" --strip-components 1
for f in "$E"/lib/dxmt/x86_64-unix/*.so; do install_name_tool -add_rpath @loader_path/../../../lib64 "$f" 2>/dev/null || true; done
codesign -f -s - "$E"/bin/wine "$E"/bin/wineserver "$E"/lib/wine/x86_64-unix/*.so "$E"/lib/dxmt/x86_64-unix/*.so "$E"/lib/mullion/x86_64-unix/*.so "$L"/*.dylib 2>/dev/null || true

# Layer variants. Wine searches its own lib/wine before WINEDLLPATH, so each layer gets an APFS clone of bin/ and
# lib/wine/ (shared disk blocks, ~0 extra space) with the layer's DLLs written over Wine's built-ins.
# lib64 and share are symlinks back to the engine; bin is cloned because Wine locates itself by its real path.
for layer in dxmt dxvk mullion; do
  V="$E/variants/$layer"; rm -rf "$V"; mkdir -p "$V/lib"
  cp -c -R "$E/bin" "$V/bin"; cp -c -R "$E/lib/wine" "$V/lib/wine"
  ln -s ../../lib64 "$V/lib64"; ln -s ../../share "$V/share"
  for arch in i386-windows x86_64-windows x86_64-unix; do
    [ -d "$E/lib/$layer/$arch" ] && cp -f "$E/lib/$layer/$arch"/* "$V/lib/wine/$arch/"
  done
done

"$E/bin/wine" --version
[ -e "$L/libvulkan.1.dylib" ] || { echo "FAIL  lib64/libvulkan.1.dylib missing"; exit 1; }
[ -x "$G/bin/gst-inspect-1.0" ] || { echo "FAIL  gst-inspect-1.0 missing"; exit 1; }
# bin/wine is a small launcher; the loader every Windows process runs in is lib/wine/x86_64-unix/wine.
for f in "$E/lib/wine/x86_64-unix/wine" "$E"/variants/*/lib/wine/x86_64-unix/wine; do   # Game Mode opt-in in every copy
  grep -qa "<key>LSSupportsGameMode</key>" "$f" || { echo "FAIL  no Game Mode key in $f"; exit 1; }   # embedded XML
done
for layer in dxmt dxvk mullion; do cmp -s "$E/lib/$layer/x86_64-windows/d3d11.dll" "$E/variants/$layer/lib/wine/x86_64-windows/d3d11.dll" && echo "variant $layer: d3d11 swapped"; done
du -sh "$E"
log "engine ok"
