#!/bin/bash
# Downloads every engine input (list approved 2026-11-07) into downloads/ and records SHA-256s.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DL="$ROOT/downloads"; mkdir -p "$DL"
URLS=(
  https://media.codeweavers.com/pub/crossover/source/crossover-sources-26.3.0.tar.gz
  https://dl.winehq.org/wine/wine-mono/10.4.1/wine-mono-10.4.1-x86.tar.xz
  https://dl.winehq.org/wine/wine-gecko/2.47.4/wine-gecko-2.47.4-x86.tar.xz
  https://dl.winehq.org/wine/wine-gecko/2.47.4/wine-gecko-2.47.4-x86_64.tar.xz
  https://github.com/KhronosGroup/MoltenVK/releases/download/v1.4.2/MoltenVK-macos.tar
  https://github.com/3Shain/dxmt/releases/download/v0.80/dxmt-v0.80-builtin.tar.gz
  https://github.com/dttdrv/mullion/releases/download/v0.5/mullion-v0.5.tar.gz
  https://github.com/Gcenx/DXVK-macOS/releases/download/v1.10.3-20230507-repack/dxvk-macOS-async-v1.10.3-20230507-repack-builtin.tar.gz
  https://github.com/HansKristian-Work/vkd3d-proton/releases/download/v3.1/vkd3d-proton-3.1.tar.zst
  https://github.com/libsdl-org/SDL/releases/download/release-2.32.10/SDL2-2.32.10.tar.gz
  https://www.gnupg.org/ftp/gcrypt/gnutls/v3.8/gnutls-3.8.13.tar.xz
  https://ftp.gnu.org/gnu/nettle/nettle-3.10.2.tar.gz
  https://ftp.gnu.org/gnu/gmp/gmp-6.3.0.tar.xz
  https://download-mirror.savannah.gnu.org/releases/freetype/freetype-2.14.3.tar.xz
  https://gstreamer.freedesktop.org/data/pkg/osx/1.28.8/gstreamer-1.0-1.28.8-universal.pkg
  https://gstreamer.freedesktop.org/data/pkg/osx/1.28.8/gstreamer-1.0-devel-1.28.8-universal.pkg
)
fail=0
for u in "${URLS[@]}"; do
  f="$DL/${u##*/}"
  if [ -s "$f" ] && [ ! -e "$f.part" ]; then echo "have  ${u##*/}"; continue; fi
  echo "get   ${u##*/}"
  touch "$f.part"
  if curl -fL --retry 3 --retry-delay 5 -C - -o "$f" "$u" -s -S; then rm -f "$f.part"; else echo "FAIL  $u"; fail=1; fi
done
( cd "$DL" && shasum -a 256 $(ls | grep -v -e '\.part$' -e '^SHA256SUMS$') > SHA256SUMS )
echo "done fail=$fail"; exit $fail
