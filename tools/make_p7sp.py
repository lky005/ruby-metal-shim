#!/usr/bin/env python3
# Pack SPIR-V blobs into the P7SP container understood by the Metal shim.
# usage: make_spv_lib.py out.bin spec [spec ...]
#   spec = name:entry=file   (entry defaults to name)
#   stage = 0 (vertex) when the metal name ends in _vs, else 1 (fragment)
import struct
import sys

out = sys.argv[1]
ents = []
for spec in sys.argv[2:]:
    lhs, path = spec.split("=", 1)
    if ":" in lhs:
        name, entry = lhs.split(":", 1)
    else:
        name, entry = lhs, lhs
    data = open(path, "rb").read()
    if len(data) % 4:
        raise SystemExit("not SPIR-V (size %d): %s" % (len(data), path))
    stage = 0 if name.endswith("_vs") else 1
    ents.append((name.encode(), entry.encode(), stage, data))

with open(out, "wb") as f:
    f.write(struct.pack("<II", 0x50533750, len(ents)))
    for name, entry, stage, data in ents:
        f.write(struct.pack("<I", len(name)))
        f.write(name)
        f.write(struct.pack("<I", len(entry)))
        f.write(entry)
        f.write(struct.pack("<II", stage, len(data)))
        f.write(data)
print("wrote %s: %d entries" % (out, len(ents)))