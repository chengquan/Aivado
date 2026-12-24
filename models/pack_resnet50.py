#!/usr/bin/env python3
# ==============================================================================
# pack_resnet50.py -- "R50B" weight blob + firmware spec for ResNet-50 INT8 on the convint8
#   per-channel path (pc_mode). Consumes resnet50_pc.npz (resnet50_pc_ptq.py).
#
#   Everything the board computes is here; nothing is left for the host except argmax:
#     53 convs (stem, 16 bottlenecks x 3, 4 downsample shortcuts) -> run_ci8_pcr
#     3x3 stride-2 max pool, 7x7 global average pool            -> run_pool
#     FC 2048->1000                                             -> run_ci8_pcr as a 1x1 conv
#
#   STEM: the 7x7 stride-2 conv has 3 input channels; the array reduces over Tin, so it would run
#   at 3/Tin utilisation and need 49 reduction steps. It is rewritten as a 1x1 conv over the
#   im2col'd input (cin = 7*7*3 = 147), exactly as MobileNetV2's stem (models/stem_im2col.py);
#   pack_resnet50_x0.py does the matching im2col on the image with the same (ky,kx,c) order.
#
#   4KB SEGMENT ALIGNMENT IS MANDATORY (see pack_mobilenetv2.py): a conv weight DMA burst must not
#   cross a 4KB page.
#
#   Also writes the firmware spec models/fw_specs/<name>.json (segment numbers come from this
#   packing, so the two cannot drift) and <blob>_segs.json.
#
#   usage: python3 pack_resnet50.py [--tin 64|32] [--wt-cache BYTES] [--dat-buf BYTES] [--name N]
#     --tin 64 (default, name "resnet50")   the DSE's choice: the 64x32 array of the VGG-16 bit
#         (zcu102_cnn_pso_p64.bit, 1MB weight cache), which has the three per-channel fixes: no workaround.
#         It formerly ran on the t64_bigwt bit (removed 2026-12-09), which lacked the fixes and needed
#         64KB strips plus two firmware flags (see TIERS below and docs/ResNet-50-上板.md).
#     --tin 32 (name "resnet50_t32")        the 32x32 CNN bit (zcu102_cnn_pso_p32.bit, 256KB
#         weight cache, 128KB activation buffer), which has the fixes: no workaround at all.
#   data : AIVADO_MODEL_DIR (default: this directory) holds resnet50_pc.npz; the blob goes there.
# ==============================================================================
import argparse
import json
import os
import struct
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import pack_pc_params as P
import stem_im2col as IM2COL

DATA = os.environ.get("AIVADO_MODEL_DIR", HERE)
ALIGN = 4096
TOUT = 32
BUILD = "-DPROF -DCYC_PER_MS=100000 -DUART_BIT_DIV=99 -DNRUN=2"
#   per tier: spec / blob name, weight cache, activation bytes one call may read, firmware flags.
#   Both tiers now run on bits WITH I8_PC_GRP_FROM_DAT / I8_PC_PARAM_INTERLOCK / I8_DAT_ADDR (the 64x32 one is
#   zcu102_cnn_pso_p64.bit), so neither needs a workaround. The 64x32 tier used to run
#   on the VGG-16 bit, which lacks the three fixes, with -DONE_GROUP_MAX_STEPS=1 -DFC_CHUNK=32 -DNO_BIT_SELFTEST and
#   64 KB strips (docs/ResNet-50-上板.md section 3); the firmware template still accepts those flags.
TIERS = {
    64: dict(name="resnet50", wt_cache=1048576, dat_buf=131072, build=BUILD),
    32: dict(name="resnet50_t32", wt_cache=262144, dat_buf=131072, build=BUILD),
}
MAGIC = 0x42303552          # bytes "R50B" in memory order
MAGIC_W4 = 0x42343552       # bytes "R54B": INT4 weights (--w4), so an INT8 firmware never reads an INT4 blob


def up(x, m):
    return ((x + m - 1) // m) * m


def pack_conv(Wt, tin):
    """Weight order the convint8 DMA expects: [out group][in group][ky][kx][out lane][tin/tout][in lane]
       (the same order as pack_mobilenetv2.pack_conv, vectorised; verify_pack_resnet50.py checks it
       against that loop)."""
    CO, CI, KY, KX = Wt.shape
    co_pad, ci_pad = up(CO, TOUT), up(CI, tin)
    w = np.zeros((co_pad, ci_pad, KY, KX), np.int8)
    w[:CO, :CI] = Wt
    w = w.reshape(co_pad // TOUT, TOUT, ci_pad // tin, tin // TOUT, TOUT, KY, KX)
    return np.ascontiguousarray(w.transpose(0, 2, 5, 6, 1, 3, 4)).reshape(-1)


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser()
    ap.add_argument("--tin", type=int, default=64, choices=(64, 32))
    ap.add_argument("--wt-cache", type=int, default=None, help="weight buffer of the bit, bytes (default: the tier's)")
    ap.add_argument("--dat-buf", type=int, default=None,
                    help="activation bytes one call may read (default: the tier's)")
    ap.add_argument("--name", default=None, help="spec / blob name (default: resnet50 for --tin 64, resnet50_t32 for 32)")
    ap.add_argument("--w4", action="store_true",
                    help="INT4 weights (resnet50_pc_w4.npz from resnet50_pc_ptq.py W4=1): every weight segment two per byte, "
                         "low nibble first; magic R54B; spec wt_dw 4; name gets _w4; for the CONV_WT_FMT_SET=16'h0001 bit")
    a = ap.parse_args()
    tier = TIERS[a.tin]
    name = a.name or (tier["name"] + ("_w4" if a.w4 else ""))
    a.wt_cache = a.wt_cache or tier["wt_cache"]
    a.dat_buf = a.dat_buf or tier["dat_buf"]
    out = os.path.join(DATA, name + ".bin")

    Z = np.load(os.path.join(DATA, "resnet50_pc_w4.npz" if a.w4 else "resnet50_pc.npz"), allow_pickle=True)
    wbits = int(Z["wbits"]) if "wbits" in Z.files else 8
    if wbits != (4 if a.w4 else 8):
        raise SystemExit("npz has %d-bit weights but --w4 is %s" % (wbits, a.w4))
    if a.w4:
        import w4_gptq

    def wt_bytes(Wt):
        st = pack_conv(Wt, a.tin)
        return w4_gptq.pack_nibbles(st).tobytes() if a.w4 else st.tobytes()
    meta = json.loads(str(Z["meta"]))

    segs, names, layers = [], [], []
    hw = {}                                    # op index -> output spatial size
    for i, m in enumerate(meta):
        hin = 224 if m["src"] < 0 else hw[m["src"]]
        hout = (hin + 2 * m["pad"] - m["k"]) // m["stride"] + 1
        hw[i] = hout
        if m["type"] == "pool":
            cin = meta[m["src"]]["cout"]
            meta[i]["cout"] = cin
            layers.append(dict(n=m["name"], type="pool", cin=cin, cout=cin, k=m["k"], s=m["stride"], p=m["pad"],
                               hin=hin, hout=hout, relu=0, src=m["src"], res=-1, res_relu=0, wseg=-1, pseg=-1))
            continue
        W = Z["W%d" % i].astype(np.int8)
        k, s, p, cin = m["k"], m["stride"], m["pad"], m["cin"]
        if m["src"] < 0:                       # stem -> 1x1 over the im2col'd image
            W = IM2COL.im2col_weight(W, k)
            cin, hin, k, s, p = W.shape[1], hout, 1, 1, 0
        segs.append(wt_bytes(W))
        names.append(m["name"] + ".w")
        segs.append(P.pack_group_rows(Z["M%d" % i], Z["S%d" % i], Z["B%d" % i], m["cout"], tout=TOUT))
        names.append(m["name"] + ".p")
        layers.append(dict(n=m["name"], type="conv", cin=cin, cout=m["cout"], k=k, s=s, p=p, hin=hin, hout=hout,
                           relu=int(m["relu"]), src=m["src"],
                           res=-1 if m["res_from"] is None else m["res_from"], res_relu=int(m["res_relu"]),
                           wseg=len(segs) - 2, pseg=len(segs) - 1))

    fc = Z["fc_q"].astype(np.int8)[:, :, None, None]           # [1000,2048,1,1]
    segs.append(wt_bytes(fc))
    names.append("fc.w")
    segs.append(P.pack_group_rows(Z["fc_mult"], Z["fc_shift"], Z["fc_bias"], fc.shape[0], tout=TOUT))
    names.append("fc.p")

    # header: magic, nseg, nlayer, pool_onediv, then (off,len) per segment; offsets 4KB aligned
    nseg = len(segs)
    off = up(4 * 4 + nseg * 8, ALIGN)
    table = []
    for sg in segs:
        table.append((off, len(sg)))
        off = up(off + len(sg), ALIGN)
    blob = bytearray(struct.pack("<4I", MAGIC_W4 if a.w4 else MAGIC, nseg, len(meta), int(Z["pool_onediv"])))
    for o, l in table:
        blob += struct.pack("<II", o, l)
    for sg, (o, l) in zip(segs, table):
        blob += b"\x00" * (o - len(blob))
        blob += sg
    blob += b"\x00" * (up(len(blob), ALIGN) - len(blob))
    with open(out, "wb") as f:
        f.write(blob)
    with open(out.replace(".bin", "_segs.json"), "w", encoding="utf-8") as f:
        json.dump([{"name": n, "off": o, "len": l} for n, (o, l) in zip(names, table)], f, indent=1)
    print("%s: %.2f MB, %d segments (%d convs x2 + fc x2), every offset %dB aligned: %s"
          % (out, len(blob) / 1e6, nseg, (nseg - 2) // 2, ALIGN, all(o % ALIGN == 0 for o, _ in table)))

    # ---- firmware spec (models/gen_model.py input). The blob sits ABOVE the buffers: it is 26MB,
    #      and at the usual 0x81000000 it would cover the bare-metal stack at 0x81FFFFF0.
    #      Not AT 0x84000000 either: that word is SIM_EXIT_ADDR (sdk/baremetal/bm.h), which
    #      finish_to_loader() writes when a run ends -- the blob's magic would be gone for the next run.
    spec = {
        "name": "ResNet-50 (ImageNet, %s per-channel, convint8 %dx%d + pool), stem as im2col 1x1"
                % ("INT4-weight (W4A8, GPTQ)" if a.w4 else "INT8", a.tin, TOUT),
        "family": "cnn_resnet",
        "blob_magic": "R54B" if a.w4 else "R50B",
        "banner": "ResNet-50 W4A8 all-accelerator" if a.w4 else "ResNet-50 INT8 all-accelerator",
        "hw": {"tin": a.tin, "tout": TOUT, "wt_dw": 4 if a.w4 else 8, "wt_cache_bytes": a.wt_cache, "dat_buf_bytes": a.dat_buf,
               "blob_base": "0x84100000",
               "buffers": {"H0": "0x82000000", "H1": "0x82400000", "R": "0x82800000",
                           "POOL": "0x82C00000", "LOGIT": "0x82C10000"}},
        "input": {"h": 224, "w": 224, "x0": "0x83000000", "n_images": 2, "stem_im2col": {"k": 7, "s": 2, "p": 3}},
        "layers": layers,
        "head": {"gap": {"k": int(Z["pool_k"]), "ch": int(fc.shape[1]), "onediv": int(Z["pool_onediv"])},
                 "fc": {"cin": int(fc.shape[1]), "cout": int(fc.shape[0]), "wseg": nseg - 2, "pseg": nseg - 1},
                 "ncls": int(fc.shape[0])},
        "op_specs": ["ops/resnet50.json"],
        "build": tier["build"],
    }
    sp = os.path.join(HERE, "fw_specs", name + ".json")
    with open(sp, "w", encoding="utf-8", newline="\n") as f:
        json.dump(spec, f, indent=1, ensure_ascii=False)
        f.write("\n")
    print("%s: %d layers" % (sp, len(layers)))


if __name__ == "__main__":
    main()
