#!/bin/bash
# Builds the Intel (x86_64) libraries the Wine engine loads at run time: gmp, nettle, gnutls, freetype, SDL2.
# Runs under Rosetta so configure's test programs execute. Installs to build/deps with @rpath install names.
set -euo pipefail
REAL="$(cd "$(dirname "$0")/.." && pwd -P)"
# Autotools and Wine break on paths with spaces ("Claude Code"), so build through a space-free link.
ROOT=/tmp/claude/ferrymac-root; mkdir -p /tmp/claude; ln -sfn "$REAL" "$ROOT"
DL="$ROOT/downloads"; SRC="$ROOT/build/src"; P="$ROOT/build/deps"; LOGS="$ROOT/build/logs"
mkdir -p "$SRC" "$P" "$LOGS"
[ "$(arch)" = i386 ] || exec arch -x86_64 /bin/bash "$0" "$@"   # re-run as x86_64 (arch reports i386 for x86_64)

export MACOSX_DEPLOYMENT_TARGET=14.0
export CC="$ROOT/scripts/bin/xclang" CXX="$ROOT/scripts/bin/xclang++"
export CPPFLAGS="-I$P/include" LDFLAGS="-L$P/lib -Wl,-headerpad_max_install_names"
export PKG_CONFIG_PATH="$P/lib/pkgconfig" PKG_CONFIG_LIBDIR="$P/lib/pkgconfig"
export PATH="/opt/homebrew/opt/bison/bin:/opt/homebrew/bin:$PATH"
J=$(getconf _NPROCESSORS_ONLN)
HOST=x86_64-apple-darwin
# libtool reads the command-line limit via `sysctl kern.argmax`; where that's blocked (sandbox) it assumes a tiny
# limit and links one object at a time with -r, which loses data-only objects (gmp: __gmpn_invert_limb_table).
export lt_cv_sys_max_cmd_len=$(( $(getconf ARG_MAX) / 2 ))

step() { # name tarball configure-args...
  local name=$1 tb=$2; shift 2
  if [ -e "$P/.done-$name" ]; then echo "skip  $name"; return; fi
  echo "build $name"
  rm -rf "$SRC/$name"; mkdir -p "$SRC/$name"
  tar -xf "$DL/$tb" -C "$SRC/$name" --strip-components 1
  ( cd "$SRC/$name" && ./configure --prefix="$P" --host=$HOST --enable-shared --disable-static "$@" \
      && make -j"$J" && make install ) > "$LOGS/$name.log" 2>&1 \
    || { echo "FAIL  $name (log: $LOGS/$name.log)"; tail -30 "$LOGS/$name.log"; exit 1; }
  touch "$P/.done-$name"
}

step gmp      gmp-6.3.0.tar.xz        --enable-cxx=no
step nettle   nettle-3.10.2.tar.gz    --disable-documentation --disable-openssl --enable-mini-gmp=no
step gnutls   gnutls-3.8.13.tar.xz    --with-included-libtasn1 --with-included-unistring --without-p11-kit \
                                      --without-idn --without-brotli --without-zstd --without-tpm --without-tpm2 \
                                      --without-leancrypto --disable-doc --disable-tests --disable-cxx --disable-nls \
                                      --disable-guile --disable-tools --disable-manpages
step freetype freetype-2.14.3.tar.xz  --without-harfbuzz --without-brotli --without-png --with-zlib=yes --with-bzip2=yes
step sdl2     SDL2-2.32.10.tar.gz     --disable-video-x11 --disable-video-wayland

# Bare-leaf ids under @rpath so the engine can be moved anywhere; Wine records these as the dlopen names.
for f in "$P"/lib/*.dylib; do
  [ -L "$f" ] && continue
  install_name_tool -id "@rpath/$(basename "$(otool -D "$f" | tail -1)")" "$f"   # keep the soname (libnettle.8, not .8.11)
  for dep in $(otool -L "$f" | awk 'NR>1{print $1}' | grep "^$P/lib/"); do
    install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$f"
  done
  codesign -f -s - "$f" 2>/dev/null
done
# Ids follow the soname link (libnettle.8.dylib -> libnettle.8.11.dylib), which is what dependents record.
for l in "$P"/lib/lib*.dylib; do
  [ -L "$l" ] && [[ "$(basename "$l")" =~ ^lib[A-Za-z0-9_+-]+\.[0-9]+\.dylib$ ]] || continue
  t="$P/lib/$(readlink "$l")"; [ -L "$t" ] && continue
  install_name_tool -id "@rpath/$(basename "$l")" "$t" 2>/dev/null; codesign -f -s - "$t" 2>/dev/null
done
for f in libgmp.10 libnettle.8 libhogweed.6 libgnutls.30 libfreetype.6 libSDL2-2.0.0; do   # one file per lipo call
  a=$(lipo -archs "$P/lib/$f.dylib"); [ "$a" = x86_64 ] || { echo "FAIL  $f.dylib is '$a', not x86_64"; exit 1; }
  echo "  $f.dylib  $a  $(otool -D "$P/lib/$f.dylib" | tail -1)"
done
echo "deps ok"
