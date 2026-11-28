#!/usr/bin/env python3
# Extract the AIR modules embedded in an Apple .metallib archive and
# disassemble each one to LLVM IR text for the AIR->SPIR-V translator.
#
# Metallib v1 layout used here: bitcode modules are found by scanning for the
# raw-bitcode magic (0xdec0170b) — each module runs until the next magic (or
# EOF). That is sufficient for Apple's metal/metallib output and avoids
# depending on the header table.
#
# usage: metallib_extract.py foo.metallib outdir
import os
import subprocess
import sys

MAGIC = bytes.fromhex("dec0170b")


def main():
    ml, outdir = sys.argv[1], sys.argv[2]
    data = open(ml, "rb").read()
    offs = [i for i in range(len(data) - 4) if data[i:i + 4] == MAGIC]
    if not offs:
        raise SystemExit("no AIR modules found in %s" % ml)
    os.makedirs(outdir, exist_ok=True)
    lls = []
    for k, o in enumerate(offs):
        end = offs[k + 1] if k + 1 < len(offs) else len(data)
        air = os.path.join(outdir, "m%d.air" % k)
        ll = os.path.join(outdir, "m%d.ll" % k)
        open(air, "wb").write(data[o:end])
        r = subprocess.run(["xcrun", "clang", "-x", "ir", "-S", "-emit-llvm", air,
                            "-o", ll], capture_output=True, text=True)
        if r.returncode:
            raise SystemExit("disassembly failed for module %d: %s" % (k, r.stderr[:300]))
        fn = ""
        for line in open(ll):
            if line.startswith("define "):
                fn = line.split("@")[1].split("(")[0]
                break
        lls.append(ll)
        print("module %d: %d bytes -> %s (%s)" % (k, end - o, ll, fn))
    print(" ".join(lls))


main()