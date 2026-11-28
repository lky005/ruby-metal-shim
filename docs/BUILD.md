# Building ruby-metal-shim

## Host requirements

- macOS with Xcode 16 or later (iPhoneOS SDK, `xcrun clang`, `xcrun metal`,
  `xcrun metallib`). Deployment target is iOS 15.0; the smoke apps are built
  for arm64.
- Python 3.
- Khronos Vulkan headers (`vulkan/vulkan.h`). Point `VULKAN_INCLUDE` at the
  directory that contains the `vulkan/` folder.
- SPIRV-Tools binaries `spirv-as` and `spirv-val`. Point `SPIRV_TOOLS` at the
  directory that contains them.
- Runtime only: a Vulkan ICD built from the ruby-mesa PanVK tree (or another
  PanVK build exporting `panvk_buffer_from_iosurface`,
  `panvk_iosurface_cpu_map`, `panvk_iosurface_sync_for_cpu`). The ICD path is
  supplied at runtime with `P37_ICD`; the shim never hardcodes one.

Optional: Dobby headers and `libdobby.a` if you build the `P37_INJECT`
variant. Default builds do not enable it.

## 1. Shim

```sh
export VULKAN_INCLUDE=/path/to/vulkan/headers
export SDK=$(xcrun --sdk iphoneos --show-sdk-path)   # optional override
export OUT=$PWD/out

./scripts/build-shim.sh                # RubyMetal.bundle (MetalPluginName)
./scripts/build-shim.sh --framework    # Metal.framework replacement
```

Outputs:

- `out/RubyMetal.bundle/RubyMetal` — `P37_PLUGIN` build for the
  MetalPluginName slot.
- `out/Metal.framework/Metal` — legacy standalone framework used by the
  examples (`@rpath/Metal.framework/Metal`).

Both are ad-hoc signed. The plugin build links the system `Metal` framework
for descriptor classes; the framework build self-implements them.

## 2. Example shader containers

```sh
export SPIRV_TOOLS=/path/to/spirv-tools/bin
./scripts/build-container.sh
```

Pipeline per shader: `.metal` -> `.air` -> `.metallib` (Xcode) -> AIR modules
(`tools/metallib_extract.py`) -> SPIR-V assembler source
(`tools/air_to_spvasm.py`) -> `spirv-as` -> `spirv-val` -> P7SP container
(`tools/make_p7sp.py`).

Outputs in `out/`: `cube3d_p7sp.bin`, `blur_p7sp.bin`, `loopblur_p7sp.bin`.
Only containers generated from the in-repo `.metal` sources are produced;
Apple-derived containers are deliberately not part of this repository.

## 3. Examples

```sh
./scripts/build-examples.sh
```

Outputs: `out/p37cube`, `out/p37blur`, `out/p37uikit`. They load the
framework from `out/Metal.framework` via `@executable_path` and the shader
container from the current directory (override with `P37_LIB=...`).

`p37uikit` defaults to a 540x1200 window at the Ruby panel offset. Override
at build time with `SWFB_W`, `SWFB_H`, `SWFB_STRIDE`, `SWFB_OFF_X`,
`SWFB_OFF_Y`.

## Runtime environment

| Variable | Meaning |
|---|---|
| `P37_ICD` | Path to the PanVK Vulkan ICD dylib (required) |
| `P37_LIB` | Shader container path (default `./<scene>_p7sp.bin`) |
| `P37_NO_ZEROCOPY` | Set to 1 to force the CPU import path |
| `P37_DUMP` | Frame dump path for the smoke apps (PPM) |
| `P37_SWEET` | Set to any value to skip panel present |

## Reproducibility

The shim binaries and containers depend on the Xcode toolchain and SDK.
Byte-identical builds across Xcode versions are not expected. The
acceptance level for this repository is: clean clone compiles, `spirv-val`
accepts every generated module, and the privacy/binary scan is clean.

## Troubleshooting

- `vulkan/vulkan.h` not found: set `VULKAN_INCLUDE`.
- `spirv-as` not found: set `SPIRV_TOOLS`.
- `P37_ICD must point at a Vulkan ICD dylib`: export `P37_ICD`.
- Device import failures: the stock upstream PanVK ICD does not export the
  IOSurface import hooks; use the ruby-mesa PanVK build or set
  `P37_NO_ZEROCOPY=1` where the shim supports the CPU path.