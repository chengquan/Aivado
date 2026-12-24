#!/usr/bin/env python3
# ==============================================================================
# verify_pack_mobilenetv2.py -- unpack mobilenetv2.bin back into weights/requant params and rerun
#   the integer forward from the BLOB ONLY, then compare against mobilenetv2_ref.py driven by the
#   npz. Any packing-order, alignment, diagonal-block or param-row bug shows up here, off-board.
#
#   This is the same gate Gemma went through ("verify_pack 从 blob 反解对拍再上板"): it must be
#   exact before anyone programs a board, because on-board mismatches are far more expensive to
#   localise than a numpy diff.
#
#   usage: python3 verify_pack_mobilenetv2.py [n_images]
# ==============================================================================
import os, sys, json, struct
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import pack_pc_params as P
import mobilenetv2_ref as R

TOUT, TIN = 32, 32
# blob 路径必须能从命令行给:写死成 mobilenetv2.bin 时,拿它去"验" mobilenetv2_dw.bin
#   会【完全空转】—— 曾这样被骗过两次:它对着一个根本没改的文件报 PASS。
#   用法:python3 verify_pack_mobilenetv2.py [n_img] [blob 路径]
BIN = os.path.join(HERE, "mobilenetv2.bin")
NPZ = os.path.join(HERE, "mobilenetv2_pc.npz")


def up(x, m): return ((x + m - 1) // m) * m


def unpack_conv(buf, CO, CI, CHIN, KY, KX):
    """Inverse of pack_mobilenetv2.pack_conv."""
    CO_PAD = up(CO, TOUT)
    CI_DT, TIN_DT, CO_DT = up(CHIN, TIN) // TIN, up(TIN, TOUT) // TOUT, CO_PAD // TOUT
    a = np.frombuffer(buf, np.int8)
    W = np.zeros((CO, CI, KY, KX), np.int8)
    i = 0
    for cog in range(CO_DT):
        for cig in range(CI_DT):
            for y in range(KY):
                for xx in range(KX):
                    for t in range(TOUT):
                        for tio in range(TIN_DT):
                            for lane in range(TOUT):
                                chin = cig * TIN + tio * TOUT + lane
                                gco = cog * TOUT + t
                                if gco < CO and chin < CI:
                                    W[gco, chin, y, xx] = a[i]
                                i += 1
    return W


def main():
    n_img = int(sys.argv[1]) if len(sys.argv) > 1 else 3
    bin_path = sys.argv[2] if len(sys.argv) > 2 else BIN
    print("verifying blob:", os.path.basename(bin_path))
    Z = np.load(NPZ, allow_pickle=True)
    meta = json.loads(str(Z["meta"]))
    blob = open(bin_path, "rb").read()

    magic, nseg, nconv, onediv = struct.unpack_from("<4I", blob, 0)
    assert magic in (0x3256424D, 0x5744324D), f"bad magic {magic:#x}"   # MBV2 / M2DW(tap 布局)
    assert nconv == len(meta) and onediv == int(Z["pool_onediv"])
    table = [struct.unpack_from("<II", blob, 16 + 8 * i) for i in range(nseg)]
    print(f"blob: {len(blob)/1e6:.2f} MB  nseg={nseg}  nconv={nconv}  pool_onediv={onediv}")

    # ---- rebuild every tensor from the blob alone ----
    B = {}
    nbad = 0
    DW_TAPS = (magic == 0x5744324D)   # "M2DW" = tap 布局
    for i, m in enumerate(meta):
        wo, wl = table[2 * i]
        po, pl = table[2 * i + 1]
        if m["groups"] == 1 and i == 0 and wl == TOUT * TOUT:
            # stem im2col 版:L0 被改写成 cin=27 的 1x1(段长 32*32=1024,而不是 3x3x3 的 9216)。
            #   这里把它【解回 3x3x3】再和 npz 比 —— 必须验到原始权重,否则这道闸对 im2col 就是空转的。
            import stem_im2col as IM2COL
            flat = unpack_conv(blob[wo:wo + wl], m["cout"], 27, 27, 1, 1)   # [CO,27,1,1]
            K = m["k"]
            W = np.zeros((m["cout"], m["cin"], K, K), np.int8)
            for ky in range(K):
                for kx in range(K):
                    for c in range(m["cin"]):
                        W[:, c, ky, kx] = flat[:, (ky * K + kx) * m["cin"] + c, 0, 0]
        elif m["groups"] == 1:
            W = unpack_conv(blob[wo:wo + wl], m["cout"], m["cin"], m["cin"], m["k"], m["k"])
        elif DW_TAPS:                            # depthwise: tap layout (dw_shell)
            C, K = m["cout"], m["k"]
            W = np.zeros((C, 1, K, K), np.int8)
            per = K * K * TOUT                   # 每组 K*K 拍 × TOUT 字节
            for gi, g0 in enumerate(range(0, C, TOUT)):
                blk = np.frombuffer(blob[wo + gi*per: wo + (gi+1)*per],
                                    np.int8).reshape(K*K, TOUT)
                n = min(TOUT, C - g0)
                for ky in range(K):
                    for kx in range(K):
                        for j in range(n):
                            W[g0 + j, 0, ky, kx] = blk[ky*K + kx, j]
        else:                                    # depthwise: per-group diagonal blocks
            C, K = m["cout"], m["k"]
            W = np.zeros((C, 1, K, K), np.int8)
            per = up(TOUT, TOUT) // TOUT * (up(TOUT, TIN) // TIN) * K * K * TOUT * TOUT
            for gi, g0 in enumerate(range(0, C, TOUT)):
                blk = unpack_conv(blob[wo + gi * per: wo + (gi + 1) * per], TOUT, TOUT, TOUT, K, K)
                n = min(TOUT, C - g0)
                for j in range(n):
                    W[g0 + j, 0] = blk[j, j]
                    off = blk[j].copy(); off[j] = 0
                    nbad += int((off != 0).sum())          # off-diagonal must be exactly zero
        B[f"W{i}"] = W
        mu, sh, bi = P.unpack_group_rows(blob[po:po + pl], m["cout"], tout=TOUT)
        B[f"M{i}"], B[f"S{i}"], B[f"B{i}"] = mu, sh, bi

    fo, fl = table[2 * len(meta)]
    po, pl = table[2 * len(meta) + 1]
    fcq = unpack_conv(blob[fo:fo + fl], Z["fc_q"].shape[0], Z["fc_q"].shape[1],
                      Z["fc_q"].shape[1], 1, 1)[:, :, 0, 0]
    fm, fs, fb = P.unpack_group_rows(blob[po:po + pl], Z["fc_q"].shape[0], tout=TOUT)
    B.update(fc_q=fcq, fc_mult=fm, fc_shift=fs, fc_bias=fb,
             pool_k=Z["pool_k"], pool_onediv=Z["pool_onediv"], in_scale=Z["in_scale"])
    print(f"off-diagonal entries in depthwise blocks (must be 0): {nbad}")

    # ---- tensor-level diff against the npz ----
    diffs = 0
    for k in list(B):
        if k in Z.files:
            a, b = np.asarray(B[k]).astype(np.int64), np.asarray(Z[k]).astype(np.int64)
            if a.shape != b.shape or not np.array_equal(a, b):
                diffs += 1
                print(f"  MISMATCH {k}: blob{a.shape} vs npz{b.shape}")
    print(f"tensors rebuilt from blob vs npz: {'ALL EQUAL' if diffs == 0 else str(diffs)+' DIFFER'}")

    # ---- end-to-end: forward from blob-derived tensors == forward from npz ----
    import torch, torchvision
    from torchvision import transforms
    tf = transforms.Compose([transforms.Resize(256), transforms.CenterCrop(224),
                             transforms.ToTensor(),
                             transforms.Normalize([0.485, 0.456, 0.406], [0.229, 0.224, 0.225])])
    ds = torchvision.datasets.ImageFolder(os.path.join(HERE, "imagenette2-320", "val"), tf)
    ok = 0
    for n in range(n_img):
        x = ds[n][0].numpy()
        lb = R.forward(x, B, meta)
        lz = R.forward(x, Z, meta)
        same = np.array_equal(lb, lz)
        ok += same
        print(f"  img{n}: argmax blob={int(lb.argmax())} npz={int(lz.argmax())}  "
              f"logits {'byte-exact' if same else 'DIFFER'}")
    print(f"\n{'PASS' if ok == n_img and diffs == 0 and nbad == 0 else 'FAIL'}: "
          f"{ok}/{n_img} images byte-exact from the blob")
    return 0 if (ok == n_img and diffs == 0 and nbad == 0) else 1


if __name__ == "__main__":
    sys.exit(main())
