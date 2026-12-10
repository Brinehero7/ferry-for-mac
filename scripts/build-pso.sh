#!/bin/sh
# Builds Ferry's DirectX 12 pipeline pre-cache (pso/ferry_d3d12.c) as a 64-bit Windows d3d12.dll, plus its probe.
# Needs llvm-mingw in tools/ (scripts don't download it).
set -eu
cd "$(dirname "$0")/.."
CC=$(ls -d tools/llvm-mingw-*/bin 2>/dev/null | head -1)/x86_64-w64-mingw32-clang
[ -x "$CC" ] || { echo "llvm-mingw not found in tools/" >&2; exit 1; }
mkdir -p build/pso
"$CC" -O2 -Wall -Wextra -Wno-unused-parameter -shared -static-libgcc -o build/pso/d3d12.dll \
    pso/ferry_d3d12.c pso/d3d12.def -ldxguid -luuid
"$CC" -O2 -Wall -o build/pso/psoprobe.exe pso/psoprobe.c -ld3d12 -ld3dcompiler_47 -ldxguid -luuid
"$CC" -O2 -Wall -municode -o build/pso/ferrywarm.exe pso/ferrywarm.c -ldxguid -luuid
echo "built build/pso/d3d12.dll build/pso/psoprobe.exe build/pso/ferrywarm.exe"
