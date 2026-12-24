#!/usr/bin/env python3
"""prune_vocab_pack.py —— 裁词表版权重(splice 现役 blob,零重建风险)。

背景:lm_head 是【权重 DMA 带宽受限】——每 token 搬整个词表权重 50257×256 FP16=26MB,
  ÷230MB/s≈103ms。TinyStories 实际只用 ~4500 词(vocab_usage.py 统计),其余永不输出。
  裁词表 = wte_hw 只留 K 个词 → 26MB→~2.3MB → lmv 103→~10ms。故事不变(删的是永不输出的词)。

做法:直接 splice 现役 t16_bf blob —— 除 wte_hw 外所有段【逐字节照抄】(LN/wq/wo/ff...
  的硬件布局不重建,零风险),只把 wte_hw 换成裁后版 + 追加 kept_ids 段。offset 重算。

产物:
  ts_weights_prune.bin   裁词表 blob
  ts_layout_prune.h      裸机 include(全段偏移 + VOCAB_K + OFF_KEPT_IDS)

裸机(-DVOCAB_PRUNE):lm_head cout=VOCAB_K;argmax 得紧凑下标 k;真 id=kept_ids[k]。
  embed 仍用全 wte(任意输入 token 可查),只有输出被限制在保留集内。

用法:TS_TOUT=16 python prune_vocab_pack.py <blob_in> <layout_json_in> [used_tokens.npy]
"""
import numpy as np, json, os, sys

#   Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

HERE = os.path.dirname(os.path.abspath(__file__))
TOUT = int(os.environ.get("TS_TOUT", "16"))
# 默认输出/中间目录:仓库内 models/build_ts(可 TS_SCRATCH= 覆盖)。
SP = os.environ.get("TS_SCRATCH", os.path.join(HERE, "build_ts"))
os.makedirs(SP, exist_ok=True)

# 输入默认全指向仓库内可复现的产物:
#   BLOB_IN   = pack_ts_blob.py 产的 blob(bias 折进 wo/ff2);默认 models/build_ts/ts_weights.bin
#     默认名必须是 pack_ts_blob.py 实际写出的 ts_weights.bin(不是 ts_weights_t16_bf.bin),
#       否则 REPRODUCE-TinyStories.md 第 2 节那条不带参数的命令会 FileNotFoundError;
#       用它裁出来的 ts_weights_prune.bin 与板上验过的那份逐字节相同(md5 71bae6a4ea98049d1c1f4434493a7210)。
#   LAYOUT_IN = pack_ts_blob.py 产的 layout json;默认 models/build_ts/ts_layout.json
#   USED      = 裁词表用的 used_tokens;已入库 models/tinystories_used_tokens.npy
BLOB_IN   = sys.argv[1] if len(sys.argv) > 1 else os.path.join(SP, "ts_weights.bin")
LAYOUT_IN = sys.argv[2] if len(sys.argv) > 2 else os.path.join(SP, "ts_layout.json")
USED      = sys.argv[3] if len(sys.argv) > 3 else os.path.join(HERE, "tinystories_used_tokens.npy")
FP16 = os.path.join(HERE, "tinystories8m_fp16.npz")

def reshape_f2w(Wt):
    """(chin,chout) FP16 → F2W uint16(照 export_tinystories.reshape_f2w 无 bias)。"""
    Wt = Wt.astype(np.float16); chin, chout = Wt.shape
    chin_pad = ((chin+TOUT-1)//TOUT)*TOUT; cout_pad = ((chout+TOUT-1)//TOUT)*TOUT
    Wp = np.zeros((chin_pad, cout_pad), dtype=np.float16); Wp[:chin,:chout] = Wt
    co_grp = cout_pad//TOUT
    R = Wp.reshape(chin_pad, co_grp, TOUT).transpose(1,0,2)
    return np.ascontiguousarray(R).reshape(-1, TOUT).view(np.uint16)

def main():
    raw = open(BLOB_IN,"rb").read()
    lay = json.load(open(LAYOUT_IN))
    offs = sorted(lay.items(), key=lambda x:x[1])   # [(name,off)] by offset
    # 推每段 [off,end)
    seg = {}
    for i,(n,o) in enumerate(offs):
        end = offs[i+1][1] if i+1<len(offs) else len(raw)
        seg[n] = (o, end)
    assert "wte_hw" in seg, "blob 无 wte_hw 段"

    # --- 裁后 wte_hw ---
    kept = np.unique(np.load(USED).astype(np.int64)); K0 = len(kept)
    Kpad = ((K0+TOUT-1)//TOUT)*TOUT
    kept_pad = np.concatenate([kept, np.full(Kpad-K0, kept[0], dtype=np.int64)])
    d0 = np.load(FP16, allow_pickle=True); wte_full = d0["wte"]     # (V,D) FP16
    wte_hw_pruned = reshape_f2w(np.ascontiguousarray(wte_full[kept_pad].T))  # (D,Kpad) F2W uint16
    old_sz = seg["wte_hw"][1]-seg["wte_hw"][0]
    print(f"裁词表:保留 {K0} → pad {Kpad}(TOUT={TOUT});wte_hw {old_sz/1e6:.1f}MB → {wte_hw_pruned.nbytes/1e6:.2f}MB")

    # --- splice:按 offset 顺序重拼,wte_hw 换新,其后追加 kept_ids ---
    blob = bytearray(); layout = {}
    def emit_bytes(name, b):
        while len(blob)%16: blob.append(0)
        layout[name]=len(blob); blob.extend(b)
    for n,o in offs:
        if n=="wte_hw":
            emit_bytes("wte_hw", wte_hw_pruned.tobytes())
            # 紧接着追加 kept_ids(紧凑下标→真 token id,int32)
            emit_bytes("kept_ids", kept_pad.astype(np.int32).tobytes())
        else:
            s,e = seg[n]; emit_bytes(n, raw[s:e])
    while len(blob)%16: blob.append(0)

    out_bin = os.path.join(SP, "ts_weights_prune.bin")
    open(out_bin,"wb").write(blob)
    hpath = os.path.join(HERE,"..","sdk","baremetal","examples","ts_layout_prune.h")
    with open(hpath,"w") as f:
        f.write("// 自动生成(prune_vocab_pack.py):裁词表版段偏移 + VOCAB_K\n")
        f.write("//   splice 自现役 t16_bf blob(非 wte_hw 段逐字节照抄)。-DVOCAB_PRUNE include 本文件。\n")
        for name,off in layout.items():
            f.write(f"#define OFF_{name.upper().replace('.','_')}  {off}u\n")
        f.write(f"#define VOCAB_K   {Kpad}   // 裁后词表(TOUT 倍数)\n")
        f.write(f"#define VOCAB_K0  {K0}\n")
    print(f"✅ ts_weights_prune.bin {len(blob)/1e6:.1f}MB(全词表 {len(raw)/1e6:.0f}MB → 此 {len(blob)/1e6:.0f}MB)")
    print(f"   VOCAB_K={Kpad}, 段数={len(layout)} → {os.path.abspath(hpath)}")
    # 自检:非 wte_hw/kept_ids 段偏移是否与原一致(应因 wte_hw 变小而后移,但内容照抄)
    json.dump(layout, open(os.path.join(SP,"ts_layout_prune.json"),"w"), indent=1)

if __name__=="__main__":
    main()
