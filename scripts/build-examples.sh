#!/bin/bash
# Build the smoke apps against out/Metal.framework.
#
# env: SDK, OUT, SWFB_W/H/STRIDE/OFF_X/OFF_Y (p37uikit window)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD

SDK=${SDK:-$(xcrun --sdk iphoneos --show-sdk-path)}
OUT=${OUT:-$ROOT/out}
if [ ! -f "$OUT/Metal.framework/Metal" ]; then
  echo "error: build the framework first: ./scripts/build-shim.sh --framework" >&2
  exit 2
fi

METAL_LIB=$OUT/Metal.framework/Metal
CFLAGS=(-target arm64-apple-ios15.0 -isysroot "$SDK" -fobjc-arc -O2
        -I"$ROOT/src" -I"$ROOT/shim")

SWFB_W=${SWFB_W:-540}
SWFB_H=${SWFB_H:-1200}
SWFB_STRIDE=${SWFB_STRIDE:-2176}
SWFB_OFF_X=${SWFB_OFF_X:-292}
SWFB_OFF_Y=${SWFB_OFF_Y:-618}

link_fix() {
  install_name_tool -change @rpath/Metal.framework/Metal \
    @executable_path/Metal.framework/Metal "$1"
  codesign --force --sign - "$1"
}

xcrun --sdk iphoneos clang "${CFLAGS[@]}" -o "$OUT/p37cube" "$ROOT/examples/p37cube.m" \
  "$METAL_LIB" \
  -framework Foundation -framework IOKit \
  -framework CoreFoundation -framework IOSurface -framework CoreGraphics \
  -Wl,-platform_version,ios,15.0,18.0
link_fix "$OUT/p37cube"

xcrun --sdk iphoneos clang "${CFLAGS[@]}" -o "$OUT/p37blur" "$ROOT/examples/p37blur.m" \
  "$METAL_LIB" \
  -framework Foundation -framework IOKit \
  -framework CoreFoundation -framework IOSurface -framework CoreGraphics \
  -Wl,-platform_version,ios,15.0,18.0
link_fix "$OUT/p37blur"

xcrun --sdk iphoneos clang "${CFLAGS[@]}" \
  -DSWFB_W="$SWFB_W" -DSWFB_H="$SWFB_H" -DSWFB_STRIDE="$SWFB_STRIDE" \
  -DSWFB_OFF_X="$SWFB_OFF_X" -DSWFB_OFF_Y="$SWFB_OFF_Y" \
  -o "$OUT/p37uikit" "$ROOT/examples/p37uikit.m" \
  "$METAL_LIB" \
  -framework Foundation -framework UIKit -framework QuartzCore \
  -framework IOKit -framework CoreFoundation -framework IOSurface \
  -framework CoreGraphics -Wl,-platform_version,ios,15.0,18.0
link_fix "$OUT/p37uikit"

file "$OUT/p37cube" "$OUT/p37blur" "$OUT/p37uikit"
otool -L "$OUT/p37cube" | grep -i metal