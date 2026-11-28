# Reproducing the build

This manual covers the host build from a clean clone. Device deployment is a
separate step and is not required for the v0.1.0 acceptance.

## 0. Clean clone

```sh
git clone <repo> ruby-metal-shim
cd ruby-metal-shim
git status --short        # expected: empty
```

## 1. Toolchain check

```sh
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-path
python3 --version
command -v spirv-as spirv-val
```

Xcode 16.x is the tested toolchain. Deployment target is iOS 15.0.

## 2. Environment

```sh
export VULKAN_INCLUDE=/path/to/vulkan/headers   # contains vulkan/vulkan.h
export SPIRV_TOOLS=/path/to/spirv-tools/bin
```

## 3. Build the shim

```sh
./scripts/build-shim.sh --framework
./scripts/build-shim.sh
```

Expected:

```text
out/Metal.framework/Metal        arm64 dynamic library, ad-hoc signed
out/RubyMetal.bundle/RubyMetal   arm64 bundle, ad-hoc signed
```

Checks:

```sh
file out/Metal.framework/Metal out/RubyMetal.bundle/RubyMetal
otool -L out/Metal.framework/Metal
codesign -dv out/Metal.framework 2>&1 | head
```

## 4. Build the example containers

```sh
./scripts/build-container.sh
```

Each shader is compiled by Apple's `metal` compiler, extracted to AIR
modules, translated to SPIR-V, validated with `spirv-val`, and packed:

```text
out/cube3d_p7sp.bin  out/blur_p7sp.bin  out/loopblur_p7sp.bin
```

`spirv-val` must accept every module; the script fails otherwise.

## 5. Build the examples

```sh
./scripts/build-examples.sh
```

Expected: `out/p37cube`, `out/p37blur`, `out/p37uikit`, all arm64 and
ad-hoc signed. They resolve `@executable_path/Metal.framework/Metal`.

## 6. Privacy and binary scan

```sh
./scripts/sanitize-check.sh
```

Expected: no internal paths, no proxy strings, no committed binaries or
Apple-derived shader artifacts.

## 7. Device run (separate bring-up step)

A device with a working iOS bring-up and the ruby-mesa PanVK ICD is
required. This is not part of the host acceptance and is not guaranteed.

```sh
export P37_ICD=/path/to/libvulkan_panfrost.dylib
export P37_LIB=/path/to/cube3d_p7sp.bin
./p37cube x 2
```

Expected probe output is the `PASS p37cube` line. Pixel and present
verification are documented in the project bring-up records and remain
outside this repository.

## Reproducibility boundary

Binaries are not byte-reproducible across Xcode/SDK versions. The v0.1.0
acceptance is: clean clone compiles both shim targets and all examples,
every generated SPIR-V module passes `spirv-val`, and the privacy/binary
scan is clean. No device-side guarantee is implied.