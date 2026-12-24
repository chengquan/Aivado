#!/usr/bin/env python3
# cmp_layer_sums.py -- compare the per-layer full-byte checksums a -DTRACE_LAYER -DDUMP_SUM
#   firmware printed on the board with the integer reference's.
#
#     python3 models/resnet50_ref.py --sum 0 > ref0.txt        (one file per image the run used)
#     python3 models/resnet50_ref.py --sum 1 > ref1.txt
#     python  models/cmp_layer_sums.py <board log> ref0.txt ref1.txt
#
#   Board lines look like "L12 256->128 k1 ... ok sum=0x1234abcd"; reference lines like
#   "L12 l2b0_c1 sum=0x1234abcd". The board log holds one pass over the layers per image, in order.
#   Exit 0 only when every layer of every image matches and the layer count is the reference's.
import re
import sys


def sums(path, enc="utf-8"):
    out = []
    for ln in open(path, encoding=enc, errors="replace"):
        m = re.match(r"^L(\d+)\b(.*?)sum=0x([0-9a-fA-F]{8})", ln.strip())
        if m:
            out.append((int(m.group(1)), m.group(2).strip(), int(m.group(3), 16)))
    return out


def main():
    if len(sys.argv) < 3:
        sys.exit("usage: cmp_layer_sums.py <board log> <ref image 0> [<ref image 1> ...]")
    board = sums(sys.argv[1])
    bad = 0
    pos = 0
    for n, rp in enumerate(sys.argv[2:]):
        ref = sums(rp)
        got = board[pos:pos + len(ref)]
        pos += len(ref)
        if len(got) != len(ref):
            print("image %d: the board log has %d layer lines, the reference %d" % (n, len(got), len(ref)))
            bad += 1
        miss = [(r, g) for r, g in zip(ref, got) if r[0] != g[0] or r[2] != g[2]]
        for r, g in miss[:8]:
            print("image %d L%d %s: board 0x%08x (line L%d) != reference 0x%08x" % (n, r[0], r[1], g[2], g[0], r[2]))
        print("image %d: %d/%d layers byte-identical (full-byte sum32)%s"
              % (n, len(got) - len(miss) if len(got) == len(ref) else sum(1 for r, g in zip(ref, got) if r[2] == g[2]),
                 len(ref), "" if not miss else "   first mismatch: L%d %s" % (miss[0][0][0], miss[0][0][1])))
        bad += len(miss)
    if pos < len(board):
        print("note: %d more layer lines in the board log than references given" % (len(board) - pos))
    print("===== %s =====" % ("PASS" if bad == 0 else "FAIL"))
    sys.exit(0 if bad == 0 else 1)


if __name__ == "__main__":
    main()
