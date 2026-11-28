#!/bin/bash
# Build the example P7SP shader containers from the in-repo .metal sources.
#
# env: SDK, OUT, SPIRV_TOOLS
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD

SDK=${SDK:-$(xcrun --sdk iphoneos --show-sdk-path)}
OUT=${OUT:-$ROOT/out}
SPIRV_TOOLS=${SPIRV_TOOLS:-}
if [ -z "$SPIRV_TOOLS" ] || [ ! -x "$SPIRV_TOOLS/spirv-as" ]; then
  echo "error: set SPIRV_TOOLS to the directory containing spirv-as/spirv-val" >&2
  exit 2
fi
AS=$SPIRV_TOOLS/spirv-as
VAL=$SPIRV_TOOLS/spirv-val

D=$OUT/.shader-build
rm -rf "$D"
mkdir -p "$D" "$OUT"

build_one() {
  local name=$1 bin=$2
  shift 2
  echo "== $name"
  xcrun --sdk iphoneos metal -c "$ROOT/examples/shaders/$name.metal" -o "$D/$name.air"
  xcrun --sdk iphoneos metallib "$D/$name.air" -o "$D/$name.metallib"
  mkdir -p "$D/mm_$name"
  python3 "$ROOT/tools/metallib_extract.py" "$D/$name.metallib" "$D/mm_$name"
  python3 "$ROOT/tools/air_to_spvasm.py" "$D/$name.spvasm" "$D/mm_$name"/*.ll
  "$AS" --target-env vulkan1.0 -o "$D/$name.spv" "$D/$name.spvasm"
  "$VAL" --target-env vulkan1.1 "$D/$name.spv"
  python3 "$ROOT/tools/make_p7sp.py" "$OUT/$bin" "$@"
  echo "container: $OUT/$bin"
}

build_one cube3d cube3d_p7sp.bin \
  "tex_vs:tex_vs=$D/cube3d.spv" \
  "tex_fs:tex_fs=$D/cube3d.spv" \
  "solid_vs:solid_vs=$D/cube3d.spv" \
  "solid_fs:solid_fs=$D/cube3d.spv"

build_one blur blur_p7sp.bin \
  "blur_vs:blur_vs=$D/blur.spv" \
  "blur_fs:blur_fs=$D/blur.spv"

build_one loopblur loopblur_p7sp.bin \
  "blur_vs:blur_vs=$D/loopblur.spv" \
  "blur_fs:blur_fs=$D/loopblur.spv"

shasum -a 256 "$OUT/cube3d_p7sp.bin" "$OUT/blur_p7sp.bin" "$OUT/loopblur_p7sp.bin"