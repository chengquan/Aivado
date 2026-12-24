#!/usr/bin/env python3
# ==============================================================================
# pack_mobilenetv2.py -- "MBV2" blob for MobileNetV2 INT8 on the Aivado convint8 32x32 array
#   with the per-channel requant path (pc_mode). Consumes mobilenetv2_pc.npz (mobilenetv2_pc_ptq.py).
#
#   Everything the board computes is here; nothing is left for the host except argmax:
#     52 convs (stem / pointwise / depthwise) -> run_ci8_pc_r
#     7x7 global average pool                 -> run_pool  (pooling_method=2)
#     FC 1280->1000                           -> run_ci8_pc_r as a 1x1 conv on the 1x1x1280 tensor
#
#   DEPTHWISE MAPPING. The array reduces over Tin, which is exactly what depthwise does not do.
#   A depthwise layer is therefore emitted as C/TOUT independent TOUTxTOUT DIAGONAL convolutions
#   (the extreme case of the block-diagonal trick in pack_resnet20_2img.py): group g gets a
#   32x32x3x3 weight block whose only non-zero entries are blk[j,j] = W[32g+j]. Because the feature
#   layout is channel-group-major, group g's input is simply in_base + g*H*W*TOUT -- no gather.
#   Costs 32x weight inflation on depthwise layers (64KB -> 2.1MB) and 32/1024 MAC utilisation.
#
#   4KB SEGMENT ALIGNMENT IS MANDATORY. With Tout32 + CI8_NARROW the conv weight DMA issues 4KB
#   (128 beat x 32B) bursts; a segment whose start is not 4KB aligned makes a burst cross a 4KB page,
#   the splitter path then wedges the shared fabric and CSR reads hang forever. This is what stalled
#   ResNet-20 at the stem until pack_resnet20_t32.py went from 16B to 4KB segment alignment.
#
#   usage: python3 pack_mobilenetv2.py [npz] [out.bin]
# ==============================================================================
import os, sys, json, struct
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import pack_pc_params as P

TOUT, TIN = 32, 32
ALIGN = 4096
_POS = [a for a in sys.argv[1:] if not a.startswith("--")]   # 位置参数,旗标不算
NPZ = _POS[0] if len(_POS) > 0 else os.path.join(HERE, "mobilenetv2_pc.npz")
OUT = (_POS[1] if len(_POS) > 1 else
       os.path.join(HERE, "mobilenetv2_dw.bin" if ("--dw-taps" in sys.argv) else "mobilenetv2.bin"))


def up(x, m):
    return ((x + m - 1) // m) * m


def pack_conv(Wt, CHIN, Ky, Kx):
    """Weight order the convint8 DMA expects (identical to pack_resnet20_t32.pack_conv)."""
    CO, CI = Wt.shape[0], Wt.shape[1]
    CO_PAD = up(CO, TOUT)
    CI_DT, TIN_DT, CO_DT = up(CHIN, TIN) // TIN, up(TIN, TOUT) // TOUT, CO_PAD // TOUT
    o = np.zeros(CO_DT * CI_DT * Ky * Kx * TOUT * TIN_DT * TOUT, np.int8)
    i = 0
    for cog in range(CO_DT):
        for cig in range(CI_DT):
            for y in range(Ky):
                for xx in range(Kx):
                    for t in range(TOUT):
                        for tio in range(TIN_DT):
                            for lane in range(TOUT):
                                chin = cig * TIN + tio * TOUT + lane
                                gco = cog * TOUT + t
                                if gco < CO and chin < CI:
                                    o[i] = Wt[gco, chin, y, xx]
                                i += 1
    return o


def pack_planes(t, cpad):
    """Feature layout: channel-group-major, TOUT channels interleaved innermost."""
    Cc, Hh, Ww = t.shape
    o = np.zeros((cpad // TOUT) * Hh * Ww * TOUT, np.int8)
    for c in range(Cc):
        base = (c // TOUT) * Hh * Ww
        o[(base * TOUT + (c % TOUT))::TOUT][:Hh * Ww] = t[c].reshape(-1)
    return o


def dw_blocks(Wdw):
    """Depthwise [C,1,KY,KX] -> concatenated per-group TOUTxTOUT diagonal weight segments."""
    C, _, KY, KX = Wdw.shape
    outs = []
    for g0 in range(0, C, TOUT):
        n = min(TOUT, C - g0)
        blk = np.zeros((TOUT, TOUT, KY, KX), np.int8)
        for j in range(n):
            blk[j, j] = Wdw[g0 + j, 0]
        outs.append(pack_conv(blk, TOUT, KY, KX))
    return np.concatenate(outs) if outs else np.zeros(0, np.int8)


def dw_taps(Wdw):
    """Depthwise [C,1,KY,KX] -> per-group TAP layout for the dedicated dw_shell:
       K*K beats per group, each beat = TOUT bytes = one weight per channel for that tap.
       32x smaller than the diagonal blocks (64KB vs 2.1MB for MobileNetV2) because the
       dedicated operator does not need the array's Tin dimension faked out with zeros."""
    C, _, KY, KX = Wdw.shape
    outs = []
    for g0 in range(0, C, TOUT):
        n = min(TOUT, C - g0)
        blk = np.zeros((KY * KX, TOUT), np.int8)
        for ky in range(KY):
            for kx in range(KX):
                for j in range(n):
                    blk[ky * KX + kx, j] = Wdw[g0 + j, 0, ky, kx]
        outs.append(blk.reshape(-1))
    return np.concatenate(outs) if outs else np.zeros(0, np.int8)


STEM_IM2COL = ("--stem-im2col" in sys.argv)   # stem 走 im2col 1x1(见上面的说明)
DW_TAPS = ("--dw-taps" in sys.argv)   # 用 dw_shell 的紧凑 tap 布局代替对角块

def main():
    Z = np.load(NPZ, allow_pickle=True)
    meta = json.loads(str(Z["meta"]))

    segs, names = [], []
    for i, m in enumerate(meta):
        W = Z[f"W{i}"]
        if STEM_IM2COL and i == 0:
            # stem(3x3 s2 p1, cin=3)改写成 cin=27 的 1x1:阵列的 Tin 是通道归约维,
            #   3 个通道补到 32 只有 9.4% 利用率,板上实测这一层 134,504 拍 = 1.35ms。
            #   把 3x3x3=27 个输入值摊平进 Tin 后利用率 84%,阵列拍数 112,896 -> 12,544。
            #   等价性已在 models/stem_im2col.py 里逐位验过。输入侧的 im2col 在
            #   pack_mobilenetv2_x0.py 里做,两边必须用【同一个 (ky,kx,c) 顺序】。
            import stem_im2col as IM2COL
            Wc = IM2COL.im2col_weight(W.astype(np.int8), m["k"])      # [CO, k*k*3, 1, 1]
            seg = pack_conv(Wc, Wc.shape[1], 1, 1)
        elif m["groups"] == 1:
            seg = pack_conv(W.astype(np.int8), m["cin"], m["k"], m["k"])
        else:
            seg = (dw_taps if DW_TAPS else dw_blocks)(W.astype(np.int8))
        segs.append(seg.tobytes()); names.append(m["name"] + ".w")
        segs.append(P.pack_group_rows(Z[f"M{i}"], Z[f"S{i}"], Z[f"B{i}"], m["cout"], tout=TOUT))
        names.append(m["name"] + ".p")

    # head: FC as a 1x1 convolution, CHIN=1280 -> CHOUT=1000 (padded to 1024)
    fc = Z["fc_q"].astype(np.int8)[:, :, None, None]          # [1000,1280,1,1]
    segs.append(pack_conv(fc, fc.shape[1], 1, 1).tobytes()); names.append("fc.w")
    segs.append(P.pack_group_rows(Z["fc_mult"], Z["fc_shift"], Z["fc_bias"],
                                  fc.shape[0], tout=TOUT));   names.append("fc.p")

    # header: magic, nseg, then (off,len) per segment -- offsets 4KB aligned (see banner)
    NSEG = len(segs)
    hdr = 4 * 4 + NSEG * 8
    off = up(hdr, ALIGN)
    table = []
    for s in segs:
        table.append((off, len(s)))
        off = up(off + len(s), ALIGN)

    blob = bytearray()
    # tap 版换 magic:老固件拿到会打印 "[ERR] no MBV2 blob" 停住,而不是静默算错。
    blob += struct.pack("<I", 0x5744324D if DW_TAPS else 0x3256424D)   # "M2DW" / "MBV2"
    blob += struct.pack("<3I", NSEG, len(meta), int(Z["pool_onediv"]))
    for o, l in table:
        blob += struct.pack("<II", o, l)
    for s, (o, l) in zip(segs, table):
        blob += b"\x00" * (o - len(blob))
        blob += s
    blob += b"\x00" * (up(len(blob), ALIGN) - len(blob))

    with open(OUT, "wb") as f:
        f.write(blob)
    dw = sum(len(segs[2 * i]) for i, m in enumerate(meta) if m["groups"] > 1)
    print(f"{OUT}: {len(blob)/1e6:.2f} MB  NSEG={NSEG} ({len(meta)} conv x2 + fc x2)")
    print(f"  depthwise weight segments: {dw/1e6:.2f} MB ({'tap layout' if DW_TAPS else 'diagonal packing'})")
    print(f"  every segment offset is {ALIGN}B aligned: "
          f"{all(o % ALIGN == 0 for o, _ in table)}")

    with open(OUT.replace(".bin", "_segs.json"), "w", encoding="utf-8") as f:
        json.dump([{"name": n, "off": o, "len": l} for n, (o, l) in zip(names, table)], f, indent=1)


if __name__ == "__main__":
    main()
