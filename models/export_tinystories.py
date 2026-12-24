#!/usr/bin/env python3
"""export_tinystories.py —— 导出 pre-trained TinyStories-8M 为硬件可用的 FP16 权重 blob。

  源:roneneldan/TinyStories-8M(GPT-Neo,d=256,8层,16头×16,FFN=1024,GELU,学习位置编码)。
  目标:FP16 权重 + tokenizer,按本仓库 matrix 加速器布局(Tout=8 组打包),存 npz 供
        host 参考(export_tinystories.py --host)和裸机推理(打成 bin)共用。

  硬件映射:
    - LN(ln_1/ln_2/ln_f)→ 硬件 LayerNorm(γ/β)
    - q/k/v/out/ffn 投影 → matrix MVM(proj 类型,权重按 f2w 布局)
    - GELU(FFN1 后)→ 硬件 s_GELU post-fusion
    - 残差 → 硬件 ResAdd
    - 位置编码 wpe → CPU 查表相加
  注意力 local/global:token≤window(256)时等价全注意力,统一处理。

  用法:
    export_tinystories.py            # 导出 tinystories8m_fp16.npz
    export_tinystories.py --host     # 用导出的 FP16 权重跑 host 前向,对齐 PyTorch
"""
import numpy as np, os, sys, argparse, json

#   Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

HERE  = os.path.dirname(os.path.abspath(__file__))
SP    = os.environ.get("TS_SCRATCH", os.path.join(HERE, "build_ts"))   # same default as pack_ts_blob.py
os.environ.setdefault("HF_HOME", os.path.join(SP, "hf_cache"))
NPZ   = os.path.join(HERE, "tinystories8m_fp16.npz")
MODEL = "roneneldan/TinyStories-8M"

D, NL, NH, FFN = 256, 8, 16, 1024
HD = D // NH   # 16

def load_hf():
    from transformers import AutoModelForCausalLM, AutoTokenizer
    tok = AutoTokenizer.from_pretrained(MODEL)
    model = AutoModelForCausalLM.from_pretrained(MODEL).eval()
    return tok, model

def export():
    import torch
    tok, model = load_hf()
    sd = model.state_dict()
    def g(name): return sd[name].detach().numpy().astype(np.float16)
    W = {}
    W["wte"] = g("transformer.wte.weight")           # (V, D)
    W["wpe"] = g("transformer.wpe.weight")[:512]     # (512, D) 只留 512 位置(够用)
    W["lnf_g"] = g("transformer.ln_f.weight"); W["lnf_b"] = g("transformer.ln_f.bias")
    for l in range(NL):
        p = f"transformer.h.{l}."
        W[f"l{l}.ln1_g"] = g(p+"ln_1.weight"); W[f"l{l}.ln1_b"] = g(p+"ln_1.bias")
        W[f"l{l}.ln2_g"] = g(p+"ln_2.weight"); W[f"l{l}.ln2_b"] = g(p+"ln_2.bias")
        # HF Linear 权重是 (out,in);matmul 用 x@W^T。我们存成 (in,out) 方便 x@W。
        W[f"l{l}.wq"] = g(p+"attn.attention.q_proj.weight").T
        W[f"l{l}.wk"] = g(p+"attn.attention.k_proj.weight").T
        W[f"l{l}.wv"] = g(p+"attn.attention.v_proj.weight").T
        W[f"l{l}.wo"] = g(p+"attn.attention.out_proj.weight").T
        W[f"l{l}.wo_b"] = g(p+"attn.attention.out_proj.bias")
        W[f"l{l}.ff1"] = g(p+"mlp.c_fc.weight").T      # (D, FFN)
        W[f"l{l}.ff1_b"] = g(p+"mlp.c_fc.bias")
        W[f"l{l}.ff2"] = g(p+"mlp.c_proj.weight").T    # (FFN, D)
        W[f"l{l}.ff2_b"] = g(p+"mlp.c_proj.bias")
    meta = dict(D=D, NL=NL, NH=NH, HD=HD, FFN=FFN, V=W["wte"].shape[0], eps=1e-5)
    np.savez(NPZ, meta=json.dumps(meta), **W)
    # tokenizer:存 vocab + merges 路径(host 用 HF tokenizer;裸机用预分好的 token id)
    tok.save_pretrained(os.path.join(HERE, "tinystories8m_tok"))
    print(f"✅ FP16 权重 -> {NPZ}  ({sum(v.nbytes for v in W.values())/1e6:.0f}MB, {len(W)} 张量)")
    print(f"   tokenizer -> {os.path.join(HERE,'tinystories8m_tok')}")
    print(f"   meta: {meta}")

# ---------------- 离线 reshape:权重排成硬件 MAC 流序(F2W 布局)----------------
#   权重不能裸机在线重排(违背加速器意义)。照 acc_mvm_verify.c 的 F2W 布局离线排好:
#     一块权重 W[chin][chout](chin=reduction,chout=输出);硬件存 mem[chin*(cout_pad/8)+chin_idx]
#     的第 (chout%8) 个 FP16 lane。每 8 个输出通道打包进一个 16 字节(8×FP16)槽。
#   numpy 向量化实现(等价 verify 逐元素 wt_put,快得多)。返回 uint16 数组(硬件字节序)。
#   TOUT 由环境变量 TS_TOUT 配(默认 8);改阵列档时 export/pack/裸机三方必须同值(否则布局全错)。
TOUT = int(os.environ.get("TS_TOUT", "8"))
def reshape_f2w(Wt, bias=None):
    """Wt: (chin, chout) FP16 → 硬件 F2W 流序 uint16。
       ★bias≠None 时折进权重:reduction 加一行 = bias(裸机输入第 chin 维补恒 1)。
       硬件地址 = (chout//8)*chin_total + chin,lane = chout%8。"""
    chin, chout = Wt.shape
    if bias is not None:
        # 折 bias:reduction 从 chin → chin+1(第 chin 行 = bias),pad 到 8 的倍数
        chin_b = chin + 1
        Wt2 = np.zeros((chin_b, chout), dtype=np.float16)
        Wt2[:chin] = Wt; Wt2[chin] = bias
        Wt = Wt2; chin = chin_b
    cout_pad = ((chout + TOUT - 1)//TOUT)*TOUT
    chin_pad = ((chin + TOUT - 1)//TOUT)*TOUT     # reduction 也 pad 到 8 倍(硬件按组扫)
    Wp = np.zeros((chin_pad, cout_pad), dtype=np.float16)
    Wp[:Wt.shape[0], :chout] = Wt
    co_grp = cout_pad // TOUT
    R = Wp.reshape(chin_pad, co_grp, TOUT).transpose(1, 0, 2)   # (co_grp, chin_pad, 8)
    return R.reshape(-1, TOUT).view(np.uint16)

def export_hw_blob():
    """把 FP16 权重按 F2W 硬件流序排好,打成裸机可直读的 bin(零拷贝,加速器 DMA 直读)。"""
    d = np.load(NPZ, allow_pickle=True); meta = json.loads(str(d["meta"]))
    W = {k: d[k] for k in d.files if k != "meta"}
    D, NL, FFN = meta["D"], meta["NL"], meta["FFN"]
    blob = {}
    for l in range(NL):
        # FFN1:-DFFN1_HW_BIAS 时【不折 bias】(cin=256 单块,去+1陷阱),bias 由硬件 BN 融合加
        #   (matrix s_GELU 加 bias_dat,见 RTL commit)。ff1_b 另存 hwbn 布局(每输出组1像素=TOUT FP16)。
        #   默认仍折 bias(兼容老 blob)。环境变量 TS_FFN1_HWBIAS=1 切不折。
        if os.environ.get("TS_FFN1_HWBIAS","0")=="1":
            blob[f"l{l}.ff1.hw"]   = reshape_f2w(W[f"l{l}.ff1"])                    # 不折 bias → cin=256
            # ff1_b hwbn 布局:1024 个 FP16,每 TOUT 一组=1 像素。co 组 g 的 bias 像素=g*TOUT..+TOUT。
            #   硬件 F2W 像素内 lane=co%TOUT,组=co/TOUT → 直接连续 [FFN] FP16 即可(g*TOUT+lane 连续)。
            blob[f"l{l}.ff1_bhw"]  = W[f"l{l}.ff1_b"].astype(np.float16).view(np.uint16)
        else:
            # FFN1 折 bias 进权重(GPT-Neo: GELU(x·W+b),bias 在 GELU 前 → 折进让硬件 GELU 作用在 W·x+b)。
            blob[f"l{l}.ff1.hw"] = reshape_f2w(W[f"l{l}.ff1"], bias=W[f"l{l}.ff1_b"])
        # WO/FF2 也折 bias(分段计时实锤:裸机 CPU bias 循环占 fwd ~50%/380ms;
        #   照 FF1 同招,裸机输入补恒 1 通道(cin=D+1/FFN+1),CPU bias 循环+cache 乒乓一并消失)。
        blob[f"l{l}.wo.hw"]  = reshape_f2w(W[f"l{l}.wo"],  bias=W[f"l{l}.wo_b"])
        blob[f"l{l}.ff2.hw"] = reshape_f2w(W[f"l{l}.ff2"], bias=W[f"l{l}.ff2_b"])
        for nm, cin, cout in [("wq",D,D),("wk",D,D),("wv",D,D)]:
            blob[f"l{l}.{nm}.hw"] = reshape_f2w(W[f"l{l}.{nm}"])
    # lm_head = xf @ wte.T:reduction=D,输出=V=词表。MVM 约定 Wt=(chin,chout)=(D,V)=wte.T。
    #   F2W reshape 后加速器 DMA 直读(与投影同路径),把 CPU 那 1287 万次点积搬进硬件。
    #   argmax 仍留 CPU(只是比大小,不慢)。raw wte 保留给 embed 查表用。
    blob["wte.hw"] = reshape_f2w(np.ascontiguousarray(W["wte"].T))   # (D, V) → F2W 流序
    # bias/LN/embedding 不需 F2W reshape(逐元素或查表),原样 FP16 存
    for k in W:
        if not any(k.endswith(s) for s in [".wq",".wk",".wv",".wo",".ff1",".ff2"]):
            blob[k] = W[k].view(np.uint16) if W[k].dtype==np.float16 else W[k]
    out = os.path.join(HERE, "tinystories8m_hw.npz")
    np.savez(out, meta=json.dumps(meta), **blob)
    tot = sum(v.nbytes for v in blob.values())
    print(f"✅ 硬件流序权重 blob -> {out}  ({tot/1e6:.0f}MB)")
    print(f"   投影/FFN 已按 F2W MAC 流序排(裸机 DMA 直读,零在线重排)")
    # 自检:reshape 后再 de-map 应还原
    _verify_reshape(W["l0.wq"])
    return out

def _verify_reshape(Wt):
    hw = reshape_f2w(Wt).view(np.float16)   # (co_grp*chin, 8)
    chin, chout = Wt.shape
    cout_pad = ((chout+TOUT-1)//TOUT)*TOUT; co_grp = cout_pad//TOUT
    hw = hw.reshape(co_grp, chin, TOUT)
    # de-map:Wt[ci][co] == hw[co//8][ci][co%8]
    ok = all(Wt[ci,co]==hw[co//TOUT,ci,co%TOUT] for ci in range(0,chin,37) for co in range(chout))
    print(f"   reshape 自检(de-map 还原): {'PASS' if ok else 'FAIL'}")

# ---------------- host 前向(纯 numpy FP16 权重),对齐 PyTorch ----------------
def gelu_new(x):
    return 0.5*x*(1.0+np.tanh(np.sqrt(2/np.pi)*(x+0.044715*x**3)))
def softmax(x,ax=-1):
    x=x-x.max(ax,keepdims=True); e=np.exp(x); return e/e.sum(ax,keepdims=True)
def layernorm(x,g,b,eps=1e-5):
    mu=x.mean(-1,keepdims=True); var=x.var(-1,keepdims=True)
    return (x-mu)/np.sqrt(var+eps)*g+b

def host_forward(W, meta, ids):
    D,NL,NH,HD,FFN = meta["D"],meta["NL"],meta["NH"],meta["HD"],meta["FFN"]
    T=len(ids)
    x = W["wte"][ids].astype(np.float32) + W["wpe"][:T].astype(np.float32)
    for l in range(NL):
        ln1 = layernorm(x, W[f"l{l}.ln1_g"], W[f"l{l}.ln1_b"])
        q = ln1@W[f"l{l}.wq"]; k = ln1@W[f"l{l}.wk"]; v = ln1@W[f"l{l}.wv"]
        q=q.reshape(T,NH,HD).transpose(1,0,2); k=k.reshape(T,NH,HD).transpose(1,0,2); v=v.reshape(T,NH,HD).transpose(1,0,2)
        att=(q@k.transpose(0,2,1))          # GPT-Neo 不缩放(无 /√HD,缩放吸进权重)
        mask=np.triu(np.ones((T,T)),1).astype(bool); att=np.where(mask,-1e9,att)
        att=softmax(att,-1)
        o=(att@v).transpose(1,0,2).reshape(T,D)
        o=o@W[f"l{l}.wo"]+W[f"l{l}.wo_b"]
        x=x+o
        ln2=layernorm(x,W[f"l{l}.ln2_g"],W[f"l{l}.ln2_b"])
        h=gelu_new(ln2@W[f"l{l}.ff1"]+W[f"l{l}.ff1_b"])
        h=h@W[f"l{l}.ff2"]+W[f"l{l}.ff2_b"]
        x=x+h
    xf=layernorm(x,W["lnf_g"],W["lnf_b"])
    logits=xf@W["wte"].T.astype(np.float32)    # lm_head 共享 wte
    return logits

def host_check():
    import torch
    d=np.load(NPZ, allow_pickle=True); meta=json.loads(str(d["meta"]))
    W={k:d[k] for k in d.files if k!="meta"}
    from transformers import AutoModelForCausalLM, AutoTokenizer
    tok=AutoTokenizer.from_pretrained(os.path.join(HERE,"tinystories8m_tok"))
    ref=AutoModelForCausalLM.from_pretrained(MODEL).eval()
    prompt="Once upon a time, there was a little cat."
    ids=tok(prompt).input_ids
    my=host_forward(W,meta,np.array(ids))
    with torch.no_grad():
        rl=ref(torch.tensor([ids])).logits[0].numpy()
    # 对齐:最后一个 token 的 top-5 预测
    print("=== host(FP16 numpy) vs PyTorch 对齐 ===")
    print(f"  logits 最大绝对差 = {np.abs(my-rl).max():.3f}")
    my_top=my[-1].argsort()[-5:][::-1]; rl_top=rl[-1].argsort()[-5:][::-1]
    print(f"  host  next-token top5: {[tok.decode([i]) for i in my_top]}")
    print(f"  torch next-token top5: {[tok.decode([i]) for i in rl_top]}")
    print(f"  top1 一致: {my_top[0]==rl_top[0]}")

if __name__=="__main__":
    ap=argparse.ArgumentParser()
    ap.add_argument("--host",action="store_true")
    ap.add_argument("--hwblob",action="store_true")
    a=ap.parse_args()
    if a.host: host_check()
    elif a.hwblob: export_hw_blob()
    else: export()
