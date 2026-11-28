# Provenance

v0.1.0 is based on the P3.7 M5c line (2026-11-26). The M5c line is a
superset of the M0-M5a work, including the zero-copy IOSurface import from
M2b-3d2 and the constant/text/alpha fixes. The later v12 display-writeback
line (2026-11-27) is deliberately excluded: it is WIP (white-screen and
swipe black blocks unresolved) and contains device-specific QuartzCore
address hooks.

## Source baseline hashes

| File | SHA-256 | Note |
|---|---|---|
| src/p37_shim.m (baseline) | `e0d0413959aa020cb82cb7ee90ff27cb1d4d7adbf1fbe29ea1acdf21396d440e` | M5c bundle source |
| src/p37_shim.m (this repo) | `fc65831c5ed18db96630bdeeae1ed378b0c52253ac2e0bea8cfc4fd9745628fd` | only change: `P37_ICD` is required (no hardcoded device path) |
| src/p37_vk.c | `f080037aa4235dba8ec909b722f157bdb49e637812acc60a77db04667073f01a` | unchanged |
| src/p37_vk.h | `ccd648f7da86ddb824e546b2df92c42e84a9b2e8a0dc12223f5d8c5313105981` | unchanged |
| src/p37_ext.h | `0c1db7b12da0b6353d24489e28f746706ea0489c3bce8d8345f63402d34cf73a` | unchanged |

## Excluded v12 file

| File | SHA-256 | Why excluded |
|---|---|---|
| p37_shim.m (v12f) | `631b01c7a221acfe128f56de4efc3dbb6c3ce29ec7ee44e3ff63980a7b9ed8a0` | +5,961 changed lines of display/writeback hooks; WIP |

## Bundled support files

| File | SHA-256 |
|---|---|
| shim/Info.plist | `e01ba252dd5e03ee67af67b2429688648b1e929682c6263754cbd428e5d87b6d` |
| shim/sweetfb_bridge.h | `c581ef352e970aad4b5f0065dabd406496f37847ac4b1c0d0b57618356ce071f` |
| tools/air_to_spvasm.py | `5bd4e4097d1c1b128f39aec1f11a0e3adfc3a3c7c78acc9087d0270d0ee70d64` |
| tools/metallib_extract.py | `435dda1b61eeaaf570dee40c994f009d72e1974ded11988dae5ed93fb35d6c4f` |
| tools/make_p7sp.py | `444d0736876dbbfd38c962b55e6e3b606bd9d0922e86f65ddba19b3e8fcc2c94` |
| examples/p37cube.m | `05a8a50ddd0731973f900cbdaaea8f9505a34a270e6fd4aad04f3efc5a1a0fd5` |
| examples/p37blur.m | `84cc4359b5d5838bf41ba729a27069a644a5eabe2e4e291ff23717780160c057` |
| examples/p37uikit.m | `af340c410ba9969b19709bd3aef6f82d5a96b9f73b2aac0f03124189983b149b` |
| examples/shaders/cube3d.metal | `c373972423bff909d48c1ac78b4862b376790d4528775ffabd79d774543ea713` |
| examples/shaders/blur.metal | `8fb609c42adfa855477d8fd5e97027f3bee8d11b142c075ceee6c4386da155d6` |
| examples/shaders/loopblur.metal | `dbb5ecae2d7f4f1127b0ef36c204424ed9ece3bcb8a36c81ec8051d752613350` |

## Sanitization

- The only functional source edit is the `P37_ICD` requirement. A missing or
  empty variable now fails device creation with a clear message instead of
  falling back to a device-specific path.
- No internal host paths, proxies, user names, serials or private artifact
  locations are present. Images, AIR/metallib files, containers and binaries
  are not committed.
- The optional `P37_INJECT` source is retained; default builds do not define
  it and do not link Dobby.