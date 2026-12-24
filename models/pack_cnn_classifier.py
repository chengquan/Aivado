#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""pack_cnn_classifier.py —— 按固件规格(models/fw_specs/<名字>.json,family = cnn_classifier)把 INT8 权重打成
gen_firmware.py 生成的固件要读的 blob,并在电脑上按硬件的整数算法跑一遍,得出 golden 一起打进去。

    python models/pack_cnn_classifier.py <spec.json> <weights.npz> <out.bin>

(`aivado new cnn` 用):老的打包脚本(pack_resnet20.py / pack_resnet20_t32.py)把 ResNet-20 的
  块表、Tout/Tin、段对齐都写死在脚本里;这里全部从规格读:块表 = spec["blocks"],Tout/Tin = spec["hw"],
  blob 的魔数 = spec["blob_magic"],段对齐 = spec["hw"]["seg_align"](默认 4096)。
  算法、权重排布、头部格式逐行照 pack_resnet20_t32.py,所以对 models/fw_specs/resnet20.json +
  models/resnet20_int8.npz 打出来的与 pack_resnet20_t32.py 的输出(入库的 models/resnet20_t32.bin)逐字节相同。
  那几个老脚本仍保留,内容没动。

权重文件(.npz)要有这些键(和 models/train_resnet20_cifar.py 存的一样):
  Xq      int8  [N, C, H, W]   测试图像(已量化),C ≤ 规格 input.cin_pad
  Y       int   [N]            测试图像的标签
  Wfc     int8  [NCLS, FC_CIN] 全连接层
  GSH     int                  GAP 之后右移的位数
  W_stem  int8  [stem.cout, C, k, k]          S_stem  int   stem 的右移位数
  W_<块>_c1 / W_<块>_c2 / W_<块>_dn(有下采样的块)  int8  [cout, cin, 3|1, 3|1]
  S_<块>  int  [3] = c1 / c2 / dn 的右移位数
  <块> = 规格里这个块的 "name";没写就按 ResNet 的叫法 l<段>b<序号>(段从 1 起,遇到下采样的块进下一段)。
"""
import os
import struct
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
try:
    from aivado_i18n import T
except ImportError:
    sys.path.append(os.path.join(os.path.dirname(HERE), "scripts"))
    from aivado_i18n import T

_HELP_EN = """pack_cnn_classifier.py -- pack the INT8 weights of a firmware spec (models/fw_specs/<name>.json, family =
cnn_classifier) into the blob the gen_firmware.py firmware reads, after running the hardware's integer forward on
the PC to get the golden results that go into the same blob.

    python models/pack_cnn_classifier.py <spec.json> <weights.npz> <out.bin>

2026-12-02 (used by `aivado new cnn`): the old packers (pack_resnet20.py / pack_resnet20_t32.py) hard-code the
ResNet-20 block table, Tout/Tin and segment alignment. Here everything comes from the spec: block table =
spec["blocks"], Tout/Tin = spec["hw"], blob magic = spec["blob_magic"], segment alignment = spec["hw"]["seg_align"]
(default 4096). Arithmetic, weight order and header follow pack_resnet20_t32.py line by line, so packing
models/fw_specs/resnet20.json + models/resnet20_int8.npz gives a file byte-identical to pack_resnet20_t32.py's output
(the tracked models/resnet20_t32.bin). The old scripts are unchanged.

The weights file (.npz) needs these keys (as models/train_resnet20_cifar.py saves them):
  Xq      int8  [N, C, H, W]   test images (quantized), C <= spec input.cin_pad
  Y       int   [N]            labels of the test images
  Wfc     int8  [NCLS, FC_CIN] fully connected layer
  GSH     int                  right shift after GAP
  W_stem  int8  [stem.cout, C, k, k]          S_stem  int   right shift of the stem
  W_<blk>_c1 / W_<blk>_c2 / W_<blk>_dn (blocks with downsampling)  int8  [cout, cin, 3|1, 3|1]
  S_<blk> int  [3] = right shifts of c1 / c2 / dn
  <blk> = the block's "name" in the spec; without one, ResNet naming l<stage>b<index> (stage starts at 1 and
  advances at every downsampling block).
"""


def magic_u32(s):                       # "R20B" -> 0x52323042,和 gen_firmware.magic_u32 一样
    b = s.encode("ascii")
    assert len(b) == 4
    return (b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3]


def block_names(blocks):
    """规格的块表 -> npz 里用的块名。"""
    out, stage, idx = [], 1, 0
    for i, b in enumerate(blocks):
        if b.get("downsample") and i > 0:
            stage, idx = stage + 1, 0
        out.append(b.get("name") or "l%db%d" % (stage, idx))
        idx += 1
    return out


def check_spec(m, d):
    """规格和权重文件对得上吗、生成的固件能不能跑这个形状。返回问题列表(空 = 没问题)。"""
    errs = []
    hw, st, blk, head = m["hw"], m["stem"], m["blocks"], m["head"]
    tout = hw["tout"]
    names = block_names(blk)
    need = ["Xq", "Y", "Wfc", "GSH", "W_stem", "S_stem"]
    for nm, b in zip(names, blk):
        need += ["W_%s_c1" % nm, "W_%s_c2" % nm, "S_%s" % nm] + (["W_%s_dn" % nm] if b["downsample"] else [])
    miss = [k for k in need if k not in d.files]
    if miss:
        errs.append(T("权重文件里缺这些键:%s(块名按规格的 name,没写就是 l<段>b<序号>)",
                      "the weights file lacks these keys: %s (block names follow the spec's \"name\", else l<stage>b<index>)")
                    % ", ".join(miss))
        return errs
    N, C, H, W = d["Xq"].shape
    if (H, W) != (m["input"]["h"], m["input"]["w"]):
        errs.append(T("测试图像是 %dx%d,规格 input 写的是 %dx%d", "test images are %dx%d, the spec input says %dx%d")
                    % (H, W, m["input"]["h"], m["input"]["w"]))
    if C > m["input"]["cin_pad"] or C > st["cin"]:
        errs.append(T("测试图像有 %d 个通道,超过规格的 input.cin_pad / stem.cin", "test images have %d channels, more than the spec's input.cin_pad / stem.cin") % C)
    ws = d["W_stem"].shape
    if ws != (st["cout"], C, st["k"], st["k"]):
        errs.append(T("W_stem 的形状是 %s,规格要 %s", "W_stem has shape %s, the spec needs %s") % (ws, (st["cout"], C, st["k"], st["k"])))
    h = (H + 2 * st["p"] - st["k"]) // st["s"] + 1
    c = st["cout"]
    for nm, b in zip(names, blk):
        if b["cin"] != c or b["hin"] != h:
            errs.append(T("块 %s:输入是 %d 通道 %d×%d,规格写的是 cin=%d hin=%d", "block %s: input is %d channels %d×%d, the spec says cin=%d hin=%d")
                        % (nm, c, h, h, b["cin"], b["hin"]))
        if (b["stride"] != 1 or b["cin"] != b["cout"]) and not b["downsample"]:
            errs.append(T("块 %s:步长不是 1 或通道数变了,残差那一路必须有下采样(downsample: true)",
                          "block %s: stride is not 1 or the width changes, so the residual path needs downsample: true") % nm)
        for suf, ci, k in (("c1", b["cin"], 3), ("c2", b["cout"], 3)) + ((("dn", b["cin"], 1),) if b["downsample"] else ()):
            shp = d["W_%s_%s" % (nm, suf)].shape
            if shp != (b["cout"], ci, k, k):
                errs.append(T("W_%s_%s 的形状是 %s,规格要 %s", "W_%s_%s has shape %s, the spec needs %s") % (nm, suf, shp, (b["cout"], ci, k, k)))
        if len(np.atleast_1d(d["S_%s" % nm])) != 3:
            errs.append(T("S_%s 要 3 个数(c1 / c2 / dn 的右移位数)", "S_%s needs 3 numbers (right shifts of c1 / c2 / dn)") % nm)
        h = h // b["stride"]
        c = b["cout"]
    gap, fc = head["gap"], head["fc"]
    if (gap["ch"], gap["h"], gap["w"]) != (c, h, h):
        errs.append(T("head.gap 写的是 %d 通道 %d×%d,最后一块输出的是 %d 通道 %d×%d",
                      "head.gap says %d channels %d×%d, the last block outputs %d channels %d×%d") % (gap["ch"], gap["h"], gap["w"], c, h, h))
    #   生成的固件(gen_firmware.TEMPLATE_CNN)里的写法决定的上限:static int gap[128];GAP 按 Tout 一组读;FC 按 4 字节一读
    if gap["ch"] > 128 or gap["ch"] % tout:
        errs.append(T("GAP 通道数 %d:生成的固件要求 ≤ 128 且是 Tout(%d)的整数倍", "GAP channels %d: the generated firmware needs ≤ 128 and a multiple of Tout (%d)") % (gap["ch"], tout))
    if fc["cin"] != gap["ch"] or fc["cin"] % 4:
        errs.append(T("head.fc.cin = %d:要等于 GAP 通道数且是 4 的倍数", "head.fc.cin = %d: must equal the GAP channels and be a multiple of 4") % fc["cin"])
    if d["Wfc"].shape != (head["ncls"], fc["cin"]):
        errs.append(T("Wfc 的形状是 %s,规格要 %s", "Wfc has shape %s, the spec needs %s") % (d["Wfc"].shape, (head["ncls"], fc["cin"])))
    return errs


def main(argv):
    #   输出被管道 / 重定向时 Windows 默认按 cp1252 编码,中文的帮助一印就是 UnicodeEncodeError。
    for _s in (sys.stdout, sys.stderr):
        try:
            _s.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass
    if len(argv) != 3 or argv[0] in ("-h", "--help"):
        print(T(__doc__, _HELP_EN))
        return 0 if argv[:1] in (["-h"], ["--help"]) else 2
    import json
    SPEC, NPZ, OUT = argv
    try:
        import aivado_io
    except ImportError:
        sys.path.append(os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))
        import aivado_io
    m = aivado_io.load_json_or_exit(SPEC, T("固件规格", "firmware spec"), prefix="pack_cnn_classifier: ")
    if m.get("family") != "cnn_classifier":
        print(T("%s 的 family 是 %r,这个打包脚本只管 cnn_classifier", "%s has family %r; this packer only handles cnn_classifier")
              % (SPEC, m.get("family")), file=sys.stderr)
        return 1
    d = np.load(NPZ)
    errs = check_spec(m, d)
    if errs:
        print(T("规格 %s 和权重 %s 对不上(没有生成 blob):", "spec %s and weights %s do not match (no blob written):") % (SPEC, NPZ), file=sys.stderr)
        for e in errs:
            print("   " + e, file=sys.stderr)
        return 1

    TOUT, TIN = m["hw"]["tout"], m["hw"]["tin"]
    ALIGN = int(m["hw"].get("seg_align", 4096))
    RR = 1                                        # 残差相加之后再 ReLU(生成的固件 run_ci8(..., res, 1))
    st, blk = m["stem"], m["blocks"]
    names = block_names(blk)
    BLOCKS = [(nm, b["cin"], b["cout"], b["stride"], bool(b["downsample"])) for nm, b in zip(names, blk)]
    Xq, Y, Wfc = d["Xq"], d["Y"], d["Wfc"]
    GSH = int(d["GSH"])
    NCLS = Wfc.shape[0]
    N, H, W = Xq.shape[0], Xq.shape[2], Xq.shape[3]

    def gw(k):
        return d["W_%s" % k].astype(np.int64)

    def gs(k):
        return d["S_%s" % k]

    print("npz: N=%d NCLS=%d GSH=%d  spec=%s  Tout=%d Tin=%d align=%d" % (N, NCLS, GSH, os.path.basename(SPEC), TOUT, TIN, ALIGN))

    # ---- 电脑上的整数前向(与 pack_resnet20_t32.py 的 conv 逐行相同)----
    def conv(feat, Wt, Kx, Ky, Sx, Sy, Px, Py, shift, relu, res=None, res_relu=False):
        CI, Hh, Ww = feat.shape
        CO = Wt.shape[0]
        Ho = (Hh + 2 * Py - Ky) // Sy + 1
        Wo = (Ww + 2 * Px - Kx) // Sx + 1
        fp = np.zeros((CI, Hh + 2 * Py, Ww + 2 * Px), np.int64)
        fp[:, Py:Py + Hh, Px:Px + Ww] = feat
        cols = np.empty((CI, Ky, Kx, Ho, Wo), np.int64)
        for ky in range(Ky):
            for kx in range(Kx):
                cols[:, ky, kx] = fp[:, ky:ky + Sy * Ho:Sy, kx:kx + Sx * Wo:Sx]
        acc = (Wt.reshape(CO, CI * Ky * Kx) @ cols.reshape(CI * Ky * Kx, Ho * Wo)).reshape(CO, Ho, Wo)
        bias = (1 << (shift - 1)) if shift > 0 else 0
        o = (acc + bias) >> shift
        if relu:
            o = np.maximum(o, 0)
        o = np.clip(o, -128, 127)
        if res is not None:
            o = np.clip(o + res, -128, 127)
            if res_relu:
                o = np.maximum(o, 0)
            o = np.clip(o, -128, 127)
        return o.astype(np.int64)

    preds = np.zeros(N, np.int32)
    resF = None
    k0, s0, p0 = st["k"], st["s"], st["p"]
    for n in range(N):
        h = conv(Xq[n].astype(np.int64), gw("stem"), k0, k0, s0, s0, p0, p0, int(gs("stem")), relu=bool(st["relu"]))
        for (nm, cin, cout, sd, hd) in BLOCKS:
            sh = gs(nm)
            skip = conv(h, gw(nm + "_dn"), 1, 1, sd, sd, 0, 0, int(sh[2]), relu=False) if hd else h
            a = conv(h, gw(nm + "_c1"), 3, 3, sd, sd, 1, 1, int(sh[0]), relu=True)
            h = conv(a, gw(nm + "_c2"), 3, 3, 1, 1, 1, 1, int(sh[1]), relu=False, res=skip, res_relu=bool(RR))
        if n == 0:
            resF = h.copy()
        Cc = h.shape[0]
        gap = (h.reshape(Cc, -1).sum(axis=1) >> GSH).astype(np.int64)
        preds[n] = int(np.argmax(Wfc.astype(np.int64) @ gap))
    print("host golden: acc=%.1f%% (%d/%d)  preds=%s" % (100.0 * np.mean(preds == Y), int((preds == Y).sum()), N, [int(x) for x in preds[:20]]))

    # ---- 权重排布(与 pack_resnet20_t32.py 的 pack_conv / pack_planes 逐行相同)----
    def pack_conv(Wt, CHIN, Ky, Kx):
        CO = Wt.shape[0]
        CI = Wt.shape[1]
        CO_PAD = ((CO + TOUT - 1) // TOUT) * TOUT
        CI_DT = (CHIN + TIN - 1) // TIN
        TIN_DT = (TIN + TOUT - 1) // TOUT
        CO_DT = (CO_PAD + TOUT - 1) // TOUT
        o = []
        for cog in range(CO_DT):
            for cig in range(CI_DT):
                for y in range(Ky):
                    for xx in range(Kx):
                        for t in range(TOUT):
                            for tio in range(TIN_DT):
                                for lane in range(TOUT):
                                    tin = tio * TOUT + lane
                                    chin = cig * TIN + tin
                                    gco = cog * TOUT + t
                                    o.append(int(Wt[gco, chin, y, xx]) if (gco < CO and chin < CI) else 0)
        return np.array(o, np.int8)

    def pack_planes(t, cpad):
        Cc, Hh, Ww = t.shape
        o = np.zeros((cpad // TOUT) * Hh * Ww * TOUT, np.int8)
        for c in range(Cc):
            for y in range(Hh):
                for w in range(Ww):
                    o[((c // TOUT) * Hh * Ww + y * Ww + w) * TOUT + (c % TOUT)] = int(t[c, y, w])
        return o

    segs = []
    # stem:输入通道补到 stem.cin(规格里的 cin 是补过的;resnet20 = 16)
    Cimg = Xq.shape[1]
    Ws = np.zeros((st["cout"], max(st["cin"], Cimg), k0, k0), np.int8)
    Ws[:, :Cimg] = gw("stem").astype(np.int8)
    segs.append(pack_conv(Ws, st["cin"], k0, k0).tobytes())
    for (nm, cin, cout, sd, hd) in BLOCKS:
        segs.append(pack_conv(gw(nm + "_c1").astype(np.int8), cin, 3, 3).tobytes())
        segs.append(pack_conv(gw(nm + "_c2").astype(np.int8), cout, 3, 3).tobytes())
        if hd:
            segs.append(pack_conv(gw(nm + "_dn").astype(np.int8), cin, 1, 1).tobytes())
    segs.append(np.ascontiguousarray(Wfc, np.int8).tobytes())
    # 测试图像:通道补到 Tout 的整数倍(固件按 ((cin_pad+POUT-1)/POUT)*POUT*H*W 一张算)
    img_c = ((m["input"]["cin_pad"] + TOUT - 1) // TOUT) * TOUT
    segs.append(b"".join(pack_planes(np.pad(Xq[n], ((0, img_c - Cimg), (0, 0), (0, 0))), img_c).tobytes() for n in range(N)))
    segs.append(Y.astype(np.int32).tobytes())
    segs.append(preds.astype(np.int32).tobytes())
    Cpad = ((resF.shape[0] + TOUT - 1) // TOUT) * TOUT
    segs.append(pack_planes(resF.astype(np.int8), Cpad).tobytes())
    NSEG = len(segs)

    # ---- 头:magic, N, NCLS, GSH, stem 右移, 每块 3 个右移, 段表 (off, len)(与生成固件里的 r20_hdr 对应)----
    sh_flat = [int(gs("stem"))]
    for (nm, _, _, _, _) in BLOCKS:
        s = gs(nm)
        sh_flat += [int(s[0]), int(s[1]), int(s[2])]

    def pad(n):
        return (n + ALIGN - 1) // ALIGN * ALIGN

    NHDR = 4 + len(sh_flat)
    hdr_len = 4 * NHDR + NSEG * 8
    off = pad(hdr_len)
    offl = []
    for s in segs:
        offl.append((off, len(s)))
        off = pad(off + len(s))
    blob = struct.pack("<I", magic_u32(m["blob_magic"]))
    blob += struct.pack("<3I", N, NCLS, GSH)
    blob += struct.pack("<%dI" % len(sh_flat), *sh_flat)
    for o, l in offl:
        blob += struct.pack("<II", o, l)
    blob += b"\x00" * (offl[0][0] - len(blob))
    for s, (o, l) in zip(segs, offl):
        blob += s + b"\x00" * (pad(o + l) - (o + l))
    with open(OUT, "wb") as f:
        f.write(blob)
    print("%s: %d B (%s)  %d segs" % (OUT, len(blob), m["blob_magic"], NSEG))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
