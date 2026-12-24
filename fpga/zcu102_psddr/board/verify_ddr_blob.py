#!/usr/bin/env python3
# verify_ddr_blob.py -- verify that a weight blob actually landed in PS-DDR, by comparing MANY points
# against the source file over JTAG.
#
# Why this exists: the SD fast-load path was distrusted because a copy could be wrong while
# the check of the day -- three hardcoded "signature" words -- still passed, because those words happened
# to sit outside the damaged range. Three samples cannot detect regional damage. This samples the whole
# blob on a stride (default 64 points, plus the first and last words, plus both sides of every 64MB
# boundary), so a missing or stale region cannot hide.
#
#   usage: python verify_ddr_blob.py models/qwen_hw.bin [--base 0x0] [--points 64] [--xsct <path>]
#   exit 0 = every sampled word matches; 1 = mismatch (prints the map).
import argparse, os, re, shutil, struct, subprocess, sys, tempfile

#   xsct 位置可覆盖(XSCT= 环境变量,或 --xsct),不写死安装路径(装在别处/别的版本的机器上会找不到);
#     PATH 上有 xsct 时直接用 PATH 的。
_XSCT_FALLBACK = os.environ.get("XSCT_FALLBACK", r"C:\AMDDesignTools\2025.2\Vitis\bin\xsct.bat")
XSCT_DEFAULT = os.environ.get("XSCT", "") or shutil.which("xsct") or _XSCT_FALLBACK


def sample_offsets(size, n):
    """spread n points over the blob, always including the ends and 64MB-boundary neighbours"""
    pts = {0, size - 4}
    for i in range(1, n):
        pts.add((size * i // n) & ~3)
    b = 64 * 1024 * 1024
    k = b
    while k < size:                      # boundaries are where chunked copies tend to go wrong
        pts.add(k)
        pts.add(max(0, k - 4))
        k += b
    return sorted(p for p in pts if 0 <= p <= size - 4)


def main():
    ap = argparse.ArgumentParser(description="verify a weight blob in PS-DDR against its source file")
    ap.add_argument("blob")
    ap.add_argument("--base", default="0x0", help="PS-DDR physical address the blob was loaded to")
    ap.add_argument("--points", type=int, default=64)
    ap.add_argument("--xsct", default=XSCT_DEFAULT)
    a = ap.parse_args()

    size = os.path.getsize(a.blob)
    base = int(a.base, 0)
    offs = sample_offsets(size, a.points)
    with open(a.blob, "rb") as f:
        exp = {}
        for o in offs:
            f.seek(o)
            exp[o] = struct.unpack("<I", f.read(4))[0]
    print(f"{os.path.basename(a.blob)}: {size:,} bytes, sampling {len(offs)} points from 0x{base:X}")

    tcl = tempfile.NamedTemporaryFile("w", suffix=".tcl", delete=False)
    tcl.write("connect\ntargets -set -nocase -filter {name =~ \"*Cortex-A53*#0*\"}\n"
              "configparams force-mem-access 1\n")
    for o in offs:
        tcl.write(f'puts "PT {o} [format 0x%08x [lindex [mrd -value 0x{base + o:X}] 0]]"\n')
    tcl.write("configparams force-mem-access 0\nexit\n")
    tcl.close()

    out = subprocess.run([a.xsct, tcl.name], capture_output=True, text=True).stdout
    os.unlink(tcl.name)
    got = {int(m.group(1)): int(m.group(2), 16) for m in re.finditer(r"^PT (\d+) (0x[0-9a-fA-F]+)", out, re.M)}
    if not got:
        print("no readings came back -- is the board connected and DDR up (FSBL run)?")
        print(out[-600:])
        sys.exit(1)

    bad = [(o, exp[o], got[o]) for o in offs if o in got and got[o] != exp[o]]
    missing = [o for o in offs if o not in got]
    for o, e, g in bad[:20]:
        print(f"  MISMATCH @ {o:>12,} ({o/1048576:8.1f} MB): file {e:#010x}  ddr {g:#010x}")
    if missing:
        print(f"  {len(missing)} points returned nothing")
    ok = len(offs) - len(bad) - len(missing)
    print(f"\n{ok}/{len(offs)} sampled words match")
    if bad:
        lo = min(o for o, _, _ in bad) / 1048576
        hi = max(o for o, _, _ in bad) / 1048576
        print(f"damage spans roughly {lo:.1f} MB .. {hi:.1f} MB")
        print("NOTE: a truncated copy shows up as mismatches only near the END of the blob.")
    sys.exit(1 if (bad or missing) else 0)


if __name__ == "__main__":
    main()
