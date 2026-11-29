# ruby-metal-shim

A Metal-on-Vulkan compatibility layer for iOS: a replacement
`Metal.framework` / `MetalPluginName` bundle that implements a practical
subset of the Objective-C Metal API on top of a PanVK-class Vulkan ICD.
The matching shader tooling translates Apple AIR modules and original
`.metal` sources into SPIR-V containers consumed by the shim.

This is a research project. It is not affiliated with Apple, not an
AGX-quality Metal implementation, and not a supported product.

## Status

`v0.1.0` was released on 2026-11-29 (experimental prerelease). It is built
from the P3.7 M5c line (2026-11-26), which passed the probe suite on a Ruby /
MT6877 device:

- `p37cube` / `p37blur`: offscreen + panel-present regression scenes
- `p37uikit`: UIKit window + CAMetalLayer, multi-attachment, IOSurface
  drawable, feedback-loop fetch
- zero-copy IOSurface import when the ICD provides the PanVK import hooks
- standard Apple5/Apple6 profile; TBDR private extensions are not advertised

Not included in v0.1.0:

- the QuartzCore/WindowServer display-takeover work (white-screen writeback
  line), still experimental;
- Apple-derived shader containers or AIR/metallib binaries;
- the injection path (`P37_INJECT`) in default builds. The source is kept
  for reference but requires external Dobby headers/libraries.

## Layout

```text
src/       shim and Vulkan backend (p37_shim.m, p37_vk.c, headers)
shim/      bundle Info.plists and the SweetSurface present bridge
tools/     AIR/metallib extraction, AIR -> SPIR-V, P7SP container packer
examples/  smoke apps and original .metal shaders
scripts/   build-shim.sh, build-container.sh, build-examples.sh
docs/      BUILD, LEGAL, REPRO, PROVENANCE
```

## Quick start (host)

Requirements: macOS with Xcode 16 (iOS SDK), Python 3, Khronos Vulkan
headers, and a SPIRV-Tools build (`spirv-as`, `spirv-val`). See
[docs/BUILD.md](docs/BUILD.md).

```sh
export VULKAN_INCLUDE=/path/to/vulkan/headers
export SPIRV_TOOLS=/path/to/spirv-tools/bin
./scripts/build-shim.sh            # RubyMetal.bundle (plugin path)
./scripts/build-shim.sh --framework
./scripts/build-container.sh       # example P7SP containers
./scripts/build-examples.sh        # p37cube, p37blur, p37uikit
```

Runtime needs a Vulkan ICD built from the ruby-mesa PanVK tree (or a
PanVK build that exports the IOSurface import symbols):

```sh
export P37_ICD=/path/to/libvulkan_panfrost.dylib
```

Device deployment and pixel verification are a separate bring-up step and
are not covered by the host build.

## Releases

[`v0.1.0`](https://github.com/lky005/ruby-metal-shim/releases/tag/v0.1.0)
is an experimental prerelease: ad-hoc-signed `Metal.framework` and
`RubyMetal.bundle` tarballs, the three P7SP containers, SHA256SUMS and the
license files. The assets were built by CI at the tagged commit and were not
run on a device for that release; see the release notes for hashes and the
full disclaimer.

## License

MIT for this project. Third-party build dependencies and trademark notes
are listed in [NOTICE](NOTICE) and [docs/LEGAL.md](docs/LEGAL.md).