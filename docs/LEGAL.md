# Legal notes

This project is an independent interoperability effort. It reimplements a
subset of the Metal Objective-C API so that existing Metal client code can
run on a Vulkan PanVK-class driver. It is not affiliated with, endorsed by,
or sponsored by Apple Inc. "Apple", "iOS", "Metal" and related names are
trademarks of Apple Inc.; they are used here only to describe compatibility.

## What this repository contains

- Original Objective-C/C source for the shim, Vulkan backend, probes and
  example applications.
- Original `.metal` example shaders and tooling that translates AIR LLVM IR
  into SPIR-V.
- Generated P7SP containers are not committed; they are reproduced locally
  from the in-repo shaders.

## What it does not contain

- Apple SDK headers, Apple framework binaries, Apple AIR or `.metallib`
  files, or shader containers derived from Apple system libraries.
- Apple private binaries or reverse-engineered listings. Private selector
  and class names appear only as descriptive interoperability facts.

## Build-time dependencies

- Xcode / iPhoneOS SDK: used to compile against Apple's public SDK headers
  and frameworks. Nothing from the SDK is redistributed.
- Khronos Vulkan-Headers: Apache-2.0. Not bundled.
- SPIRV-Tools (`spirv-as`, `spirv-val`): Apache-2.0. Not bundled.
- Dobby (optional `P37_INJECT` builds): Apache-2.0. Not bundled; default
  builds do not include or link it.

## Runtime dependencies

- A Vulkan ICD built from the ruby-mesa PanVK tree. The ICD is a separate
  work with its own license (MIT for the project patches; upstream Mesa and
  Vulkan components keep their licenses).

## Patents and export control

No patent license is granted beyond the MIT grant for this project's code.
The repository contains no encryption or export-controlled material.

## Warranty

The software is provided "as is", without warranty of any kind. Running
this on a device can crash, hang or destabilize the system; you are
responsible for your own hardware and data.