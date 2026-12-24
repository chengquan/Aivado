#!/usr/bin/env python3
# int4_format.py -- W4A16 INT4 F2W pack format (INLINE scale layout) + HW-faithful unpack.
#   Proven byte-exact vs reshape_f2w(dequant) so the RTL just implements unpack.
#
# INLINE layout (keeps the shared s_dma_wt UNCHANGED -- it reads one contiguous stream/chout-group):
#   per output-group go (chout//TOUT), per input-group ig (chin//128):
#     [1 scale-beat: 16 FP16 lane-scales for (go,ig)] [32 INT4 weight-beats: chins ig*128..+127]
#   -> ng*33 beats/chout-group (ng=chin/128). Weight_Win(driver)=ng*33, WT_line_stride=ng*33*32.
#   Weight-beat b (0..31) = chins ig*128+4b..+3 x 16 lanes; INT4 element i -> nibble i (bits[4i:4i+4]);
#   signed -8..7. Quant: symmetric per (out-channel, in-group-128), scale=max/7 FP16.
#   The HW dequant: latch scale-beat, then expand each weight-beat 1->4 FP16 (int4->fp16 * scale[lane]).
import numpy as np

TOUT = 16
G    = 128
BEATS_PER_GROUP = 1 + (G // (TOUT // 4))    # 1 scale + 32 weight = 33  (TOUT//4=4 pix/beat -> 32 beats/128)

def _ceil(a, b): return ((a + b - 1) // b) * b

def quant_int4(Wt):
    W = np.asarray(Wt, np.float32); chin, chout = W.shape
    assert chin % G == 0, f"chin {chin} not multiple of G {G}"
    ng = chin // G
    Wg = W.reshape(ng, G, chout)
    scale = (np.abs(Wg).max(axis=1) / 7.0).astype(np.float16)      # [ng,chout] FP16
    s32 = scale.astype(np.float32); s32[s32 == 0] = 1.0
    q = np.round(Wg / s32[:, None, :]).clip(-8, 7).astype(np.int8).reshape(chin, chout)
    Wdq = (q.reshape(ng, G, chout).astype(np.float32) * s32[:, None, :]).reshape(chin, chout).astype(np.float16)
    return q, scale, Wdq

def pack_int4(Wt):
    # -> (bytes uint8[]  INLINE stream,  meta dict). One contiguous blob for the whole matrix.
    q, scale, Wdq = quant_int4(Wt)
    chin, chout = q.shape; ng = chin // G
    chin_pad, cout_pad = _ceil(chin, TOUT), _ceil(chout, TOUT); ngo = cout_pad // TOUT
    qp = np.zeros((chin_pad, cout_pad), np.int8); qp[:chin, :chout] = q
    sp = np.zeros((ng, cout_pad), np.float16);    sp[:, :chout] = scale
    parts = []
    for go in range(ngo):
        qfg = qp[:, go*TOUT:(go+1)*TOUT]                          # [chin, TOUT] (chin, lane)
        wn  = (qfg.astype(np.int8) & 0x0f).reshape(-1)            # nibbles, order (chin,lane); beats=4chin
        wb  = (wn[0::2] | (wn[1::2] << 4)).astype(np.uint8).reshape(ng, G * TOUT // 2)   # [ng, 1024]
        sb  = np.ascontiguousarray(sp[:, go*TOUT:(go+1)*TOUT], np.float16).view(np.uint8).reshape(ng, TOUT*2)  # [ng,32]
        parts.append(np.concatenate([sb, wb], axis=1).reshape(-1))   # [ng, 1056] -> flat
    body = np.concatenate(parts)
    meta = dict(chin=chin, chout=chout, ng=ng, weight_win=ng*BEATS_PER_GROUP,
                wt_line_stride=ng*BEATS_PER_GROUP*(TOUT*2), nbytes=int(body.nbytes))
    return body, meta, Wdq

def unpack_int4_hw(body, chin, chout):
    # HW-FAITHFUL reconstruct of the FP16 F2W stream (== reshape_f2w(Wdq)) from the INLINE blob.
    ng = chin // G; chin_pad, cout_pad = _ceil(chin, TOUT), _ceil(chout, TOUT); ngo = cout_pad // TOUT
    b = np.asarray(body, np.uint8).reshape(ngo, ng, BEATS_PER_GROUP, TOUT*2)   # [go, ig, beat, 32B]
    out = np.zeros((ngo, chin_pad, TOUT), np.float16)                          # [go, chin, lane] F2W
    for go in range(ngo):
        for ig in range(ng):
            sc = b[go, ig, 0].view(np.float16).astype(np.float32)              # [TOUT] lane-scales
            wb = b[go, ig, 1:].reshape(-1)                                     # 1024 bytes = 2048 nib
            nib = np.empty(wb.size*2, np.int8); nib[0::2] = wb & 0x0f; nib[1::2] = (wb >> 4) & 0x0f
            nib = nib.astype(np.int8); nib[nib >= 8] -= 16                     # [chin_in_grp*TOUT] (chin,lane)
            q = nib.reshape(G, TOUT).astype(np.float32)
            out[go, ig*G:(ig+1)*G, :] = (q * sc[None, :]).astype(np.float16)
    return out.reshape(-1, TOUT).view(np.uint16)                              # == reshape_f2w(Wdq)

def reshape_f2w(Wt):
    Wt = np.ascontiguousarray(Wt, np.float16); chin, chout = Wt.shape
    cout_pad, chin_pad = _ceil(chout, TOUT), _ceil(chin, TOUT)
    Wp = np.zeros((chin_pad, cout_pad), np.float16); Wp[:chin, :chout] = Wt
    return Wp.reshape(chin_pad, cout_pad // TOUT, TOUT).transpose(1, 0, 2).reshape(-1, TOUT).view(np.uint16)

if __name__ == "__main__":
    from st_load import SafeTensors
    import os
    HERE = os.path.dirname(os.path.abspath(__file__))
    st = SafeTensors(os.path.join(HERE, "qwen", "model.safetensors"))
    names = ["model.layers.0.self_attn.q_proj.weight", "model.layers.0.self_attn.k_proj.weight",
             "model.layers.0.self_attn.o_proj.weight", "model.layers.0.mlp.gate_proj.weight",
             "model.layers.0.mlp.down_proj.weight", "model.embed_tokens.weight"]
    print(f"=== INT4 INLINE F2W contract (G={G}, TOUT={TOUT}, {BEATS_PER_GROUP} beats/group) ===")
    allok = True
    for n in names:
        W = st.get(n, np.float16).T
        body, meta, Wdq = pack_int4(W)
        recon = unpack_int4_hw(body, W.shape[0], W.shape[1])
        ok = np.array_equal(recon, reshape_f2w(Wdq)); allok &= ok
        print(f"  {n:48s} {str(W.shape):14s} bytes={meta['nbytes']:>9d} "
              f"Wwin={meta['weight_win']:>5d} stride={meta['wt_line_stride']:>7d}  "
              f"unpack==reshape_f2w(Wdq): {'PASS' if ok else 'FAIL'}")
    print("=== CONTRACT", "PASS ✅" if allok else "FAIL ❌")
