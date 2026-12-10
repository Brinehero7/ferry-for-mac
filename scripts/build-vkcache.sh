#!/bin/sh
# Builds Ferry's Vulkan pipeline cache (vkcache/ferry_vkcache.c) as build/vkcache/libferryvk.dylib, x86_64 + arm64.
set -e
cd "$(dirname "$0")/.."
mkdir -p build/vkcache
clang -O2 -Wall -Wextra -arch x86_64 -arch arm64 -dynamiclib -install_name @rpath/libferryvk.dylib \
    -o build/vkcache/libferryvk.dylib vkcache/ferry_vkcache.c
echo "built build/vkcache/libferryvk.dylib"
