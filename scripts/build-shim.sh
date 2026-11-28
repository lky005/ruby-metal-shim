#!/bin/bash
# Build the RubyMetal bundle (default) or the legacy Metal.framework.
#
# env: SDK, OUT, VULKAN_INCLUDE
# usage: build-shim.sh [--plugin|--framework]
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD

MODE=plugin
for arg in "$@"; do
  case "$arg" in
    --plugin) MODE=plugin ;;
    --framework) MODE=framework ;;
    -h|--help) echo "usage: $0 [--plugin|--framework]"; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

SDK=${SDK:-$(xcrun --sdk iphoneos --show-sdk-path)}
OUT=${OUT:-$ROOT/out}
VULKAN_INCLUDE=${VULKAN_INCLUDE:-}
if [ -z "$VULKAN_INCLUDE" ]; then
  echo "error: set VULKAN_INCLUDE to the directory containing vulkan/vulkan.h" >&2
  exit 2
fi
if [ ! -d "$VULKAN_INCLUDE/vulkan" ]; then
  echo "error: $VULKAN_INCLUDE/vulkan not found" >&2
  exit 2
fi

CFLAGS=(-target arm64-apple-ios15.0 -isysroot "$SDK" -fobjc-arc -O2
        -I"$ROOT/src" -I"$VULKAN_INCLUDE")
mkdir -p "$OUT"

if [ "$MODE" = framework ]; then
  rm -rf "$OUT/Metal.framework"
  mkdir -p "$OUT/Metal.framework"
  cp "$ROOT/shim/Metal-Info.plist" "$OUT/Metal.framework/Info.plist"
  xcrun --sdk iphoneos clang "${CFLAGS[@]}" -dynamiclib \
    -install_name @rpath/Metal.framework/Metal \
    -o "$OUT/Metal.framework/Metal" \
    "$ROOT/src/p37_shim.m" "$ROOT/src/p37_vk.c" \
    -framework Foundation -framework IOSurface -framework CoreGraphics
  codesign --force --sign - "$OUT/Metal.framework/Metal"
  echo "built: $OUT/Metal.framework/Metal"
  file "$OUT/Metal.framework/Metal"
else
  rm -rf "$OUT/RubyMetal.bundle"
  mkdir -p "$OUT/RubyMetal.bundle"
  cp "$ROOT/shim/Info.plist" "$OUT/RubyMetal.bundle/Info.plist"
  xcrun --sdk iphoneos clang "${CFLAGS[@]}" -DP37_PLUGIN=1 -bundle \
    -o "$OUT/RubyMetal.bundle/RubyMetal" \
    "$ROOT/src/p37_shim.m" "$ROOT/src/p37_vk.c" \
    -framework Foundation -framework IOSurface -framework CoreGraphics \
    -framework Metal -framework IOKit
  codesign --force --sign - --timestamp=none "$OUT/RubyMetal.bundle/RubyMetal"
  codesign --force --sign - --timestamp=none "$OUT/RubyMetal.bundle"
  echo "built: $OUT/RubyMetal.bundle/RubyMetal"
  file "$OUT/RubyMetal.bundle/RubyMetal"
fi