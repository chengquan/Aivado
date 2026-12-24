#!/usr/bin/env python3
# ==============================================================================
# verify_pack_resnet50.py -- unpack the ResNet-50 blob and the packed images back into weights,
#   requant params and inputs, rerun the integer forward from THOSE FILES ONLY (driven by the
#   firmware spec, not by the npz), and compare the logits with the golden the npz-driven reference
#   wrote. A packing-order, alignment, param-row, im2col or border-row mistake shows up here,
#   off-board, where a numpy diff is cheap.
#
#   Also checks pack_resnet50.pack_conv (vectorised) against the element-by-element loop of
#   pack_mobilenetv2.py for Tin = 32 and 64.
#
#   usage: python3 verify_pack_resnet50.py [--name resnet50 | resnet50_t32]
#   data : AIVADO_MODEL_DIR (default: this directory).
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
import pack_resnet50 as K
import resnet50_ref as R

TOUT = 32


def up(x, m):
    return ((x + m - 1) // m) * m


def pack_conv_loop(Wt, tin):
    """pack_mobilenetv2.pack_conv, kept as the spec of the order."""
    CO, CI, Ky, Kx = Wt.shape
    CO_PAD = up(CO, TOUT)
    CI_DT, TIN_DT, CO_DT = up(CI, tin) // tin, tin // TOUT, CO_PAD // TOUT
    o = np.zeros(CO_DT * CI_DT * Ky * Kx * TOUT * TIN_DT * TOUT, np.int8)
    i = 0
    for cog in range(CO_DT):
        for cig in range(CI_DT):
            for y in range(Ky):
                for xx in range(Kx):
                    for t in range(TOUT):
                        for tio in range(TIN_DT):
                            for lane in range(TOUT):
                                chin = cig * tin + tio * TOUT + lane
                                gco = cog * TOUT + t
                                if gco < CO and chin < CI:
                                    o[i] = Wt[gco, chin, y, xx]
                                i += 1
    return o


def unpack_conv(buf, CO, CI, KY, KX, tin):
    co_pad, ci_pad = up(CO, TOUT), up(CI, tin)
    a = np.frombuffer(buf, np.int8)
    assert a.size == co_pad * ci_pad * KY * KX, (a.size, co_pad, ci_pad, KY, KX)
    w = a.reshape(co_pad // TOUT, ci_pad // tin, KY, KX, TOUT, tin // TOUT, TOUT).transpose(0, 4, 1, 5, 6, 2, 3)
    return w.reshape(co_pad, ci_pad, KY, KX)[:CO, :CI].astype(np.int64)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", default="resnet50")
    a = ap.parse_args()

    rng = np.random.default_rng(0)
    for tin in (32, 64):
        for shp in ((40, 70, 3, 3), (64, 147, 1, 1), (33, 3, 1, 1)):
            W = rng.integers(-127, 128, size=shp).astype(np.int8)
            v, l = K.pack_conv(W, tin), pack_conv_loop(W, tin)
            assert np.array_equal(v, l), ("pack_conv order", tin, shp)
            assert np.array_equal(unpack_conv(v.tobytes(), shp[0], shp[1], shp[2], shp[3], tin), W)
    print("pack_conv (vectorised) == element loop, Tin 32 and 64: OK")

    spec = json.load(open(os.path.join(HERE, "fw_specs", a.name + ".json"), encoding="utf-8"))
    tin = spec["hw"]["tin"]
    blob = open(os.path.join(R.DATA, a.name + ".bin"), "rb").read()
    magic, nseg, nlay, onediv = struct.unpack_from("<4I", blob, 0)
    assert magic == K.MAGIC and nlay == len(spec["layers"]), (hex(magic), nlay)
    tab = [struct.unpack_from("<II", blob, 16 + 8 * i) for i in range(nseg)]
    assert all(o % 4096 == 0 for o, _ in tab)

    def seg(i):
        o, l = tab[i]
        return blob[o:o + l]

    Z, meta = {"pool_onediv": onediv, "in_scale": 0.0}, []
    for i, l in enumerate(spec["layers"]):
        if l["type"] == "pool":
            meta.append(dict(name=l["n"], type="pool", k=l["k"], stride=l["s"], pad=l["p"], src=l["src"]))
            continue
        Z["W%d" % i] = unpack_conv(seg(l["wseg"]), l["cout"], l["cin"], l["k"], l["k"], tin)
        Z["M%d" % i], Z["S%d" % i], Z["B%d" % i] = P.unpack_group_rows(seg(l["pseg"]), l["cout"], tout=TOUT)
        meta.append(dict(name=l["n"], type="conv", k=l["k"], stride=l["s"], pad=l["p"], relu=bool(l["relu"]),
                         src=l["src"], res_from=None if l["res"] < 0 else l["res"], res_relu=bool(l["res_relu"])))
    fc = spec["head"]["fc"]
    Z["fc_q"] = unpack_conv(seg(fc["wseg"]), fc["cout"], fc["cin"], 1, 1, tin)[:, :, 0, 0]
    Z["fc_mult"], Z["fc_shift"], Z["fc_bias"] = P.unpack_group_rows(seg(fc["pseg"]), fc["cout"], tout=TOUT)

    # the packed images: groups of 32, H+2 rows per group, real rows 1..H
    l0 = spec["layers"][0]
    H, C = l0["hin"], l0["cin"]
    ng = up(C, tin) // TOUT
    gs = (H + 2) * H * TOUT
    x0 = np.frombuffer(open(os.path.join(R.DATA, a.name + "_x0.bin"), "rb").read(), np.int8)
    gold = np.frombuffer(open(os.path.join(R.DATA, a.name + "_gold.bin"), "rb").read(), np.int8)
    nimg = x0.size // (ng * gs)
    assert nimg * ng * gs == x0.size and gold.size == nimg * fc["cout"]
    ok = True
    for n in range(nimg):
        g = x0[n * ng * gs:(n + 1) * ng * gs].reshape(ng, H + 2, H, TOUT)
        assert not g[:, 0].any() and not g[:, H + 1].any(), "border rows of the packed image must be zero"
        h0 = g[:, 1:H + 1].transpose(0, 3, 1, 2).reshape(ng * TOUT, H, H)[:C].astype(np.int64)
        lg = R.forward(None, Z, meta, h0=h0)
        same = np.array_equal(lg.astype(np.int8), gold[n * fc["cout"]:(n + 1) * fc["cout"]])
        ok &= same
        print("image %d: logits from blob+x0 %s golden (pred %d)" % (n, "==" if same else "!=", int(lg.argmax())))
    print("===== verify_pack_resnet50 %s =====" % ("PASS" if ok else "FAIL"))
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
