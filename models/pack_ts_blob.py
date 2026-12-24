#!/usr/bin/env python3
"""pack_ts_blob.py —— 把 TinyStories-8M 硬件流序权重打成裸机 bin + 生成一层 host golden。

  产物(存 scratchpad,tb/上板用):
    ts_weights.bin   权重 blob(WT_BLOB_BASE 灌);连续段布局,裸机按累加偏移取。
    ts_layout.h      裸机 include:每层每权重段的偏移(WT_BLOB_BASE 相对)。
    ts_input.bin     测试输入激活(第 0 层输入 x,硬件 feature 布局)@A_ACT0。
    ts_golden.bin    host 参考的第 0 层输出(硬件 feature 布局),tb 逐算子对齐用。

  段布局(每层,连续):ln1(g|b) ln2(g|b) wq wk wv wo wo_b ff1(折bias) ff1_b(未用) ff2 ff2_b。
  权重已是 F2W uint16 流序(export --hwblob);此处只连续拼接 + 记偏移。
"""
import numpy as np, os, struct, json, sys
HERE = os.path.dirname(os.path.abspath(__file__))
# 产物目录:仓库内 models/build_ts(可 TS_SCRATCH= 覆盖)。
SP   = os.environ.get("TS_SCRATCH", os.path.join(HERE, "build_ts"))
os.makedirs(SP, exist_ok=True)
sys.path.insert(0, HERE)
import export_tinystories as E

#   Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

HW  = os.path.join(HERE, "tinystories8m_hw.npz")
D, NL, NH, HD, FFN = 256, 8, 16, 16, 1024
TOUT = int(os.environ.get("TS_TOUT", "8"))   # 阵列档:export/pack/裸机三方同值(TS_TOUT 环境变量)
T_TEST = 16       # 测试序列长(小,仿真快)

def pad16(n): return (n + 15) & ~15

def ln_pack(g, b):
    """LN gamma/bias 硬件布局(照 tb_soc_layernorm.v:826-828):
       addr = (seg*CHIN_DT + ch/8)*16 + (ch%8)*2,seg0=gamma seg1=bias。
       即每 seg 是 CHIN_DT 个 (8 lane) 槽,通道组打包(和 feature 布局同款)。"""
    D_ = g.shape[0]; cg = (D_ + TOUT - 1)//TOUT
    buf = np.zeros((2*cg, TOUT), dtype=np.float16)   # seg0=gamma(cg槽) + seg1=bias(cg槽)
    for c in range(D_):
        buf[c//TOUT, c%TOUT]      = g[c]              # gamma seg
        buf[cg + c//TOUT, c%TOUT] = b[c]              # bias seg
    return buf.view(np.uint16).reshape(-1)

def build():
    d = np.load(HW, allow_pickle=True); meta = json.loads(str(d["meta"]))
    W = {k: d[k] for k in d.files if k != "meta"}
    # 陷阱门禁:hw.npz 若是陈旧/TS_FFN1_HWBIAS(不折bias)版,FF1 cin_pad=256(错),
    #   硬件按折bias的 272 组读→FF1 错位→板上乱码(恒输出句号)。折bias版 FF1 cin_pad 应=272。
    #   pack 直接用 hw.npz 不重算,故在此断言,逼你先 export_tinystories.py --hwblob(默认折bias)重生成。
    FFN = int(meta.get("FFN", 1024))
    ff1_cin_pad = W["l0.ff1.hw"].size // FFN
    if ff1_cin_pad != 272:
        raise SystemExit(
            f"★hw.npz 的 FF1 cin_pad={ff1_cin_pad}(应=272,折bias后 257→272)。\n"
            f"  多半是陈旧 hw.npz 或误用 TS_FFN1_HWBIAS=1(不折bias,cin=256)生成。\n"
            f"  修:rm {HW} && (unset TS_FFN1_HWBIAS) TS_TOUT=16 python export_tinystories.py --hwblob\n"
            f"  然后重跑本脚本。(cin_pad 错会让板上推理乱码=恒输出句号,host 前向却正常)")
    # 原始 FP16 权重(host 用)另存
    d0 = np.load(os.path.join(HERE, "tinystories8m_fp16.npz"), allow_pickle=True)
    Wf = {k: d0[k] for k in d0.files if k != "meta"}

    blob = bytearray(); layout = {}
    def emit(name, arr_u16):
        off = len(blob)
        blob.extend(arr_u16.tobytes())
        while len(blob) % 16: blob.append(0)
        layout[name] = off
        return off
    for l in range(NL):
        emit(f"l{l}.ln1", ln_pack(Wf[f"l{l}.ln1_g"], Wf[f"l{l}.ln1_b"]))
        emit(f"l{l}.ln2", ln_pack(Wf[f"l{l}.ln2_g"], Wf[f"l{l}.ln2_b"]))
        emit(f"l{l}.wq",  W[f"l{l}.wq.hw"])
        emit(f"l{l}.wk",  W[f"l{l}.wk.hw"])
        emit(f"l{l}.wv",  W[f"l{l}.wv.hw"])
        emit(f"l{l}.wo",  W[f"l{l}.wo.hw"])
        emit(f"l{l}.wo_b", Wf[f"l{l}.wo_b"].view(np.uint16))
        emit(f"l{l}.ff1", W[f"l{l}.ff1.hw"])     # 折 bias(默认) / 不折(TS_FFN1_HWBIAS,cin=256)
        # TS_FFN1_HWBIAS:ff1 不折 bias,另存 ff1_bhw 段(1024 FP16 连续,硬件 BN 读)。
        #   裸机 ts_block 的 ff1_b 参数 → 这个段(硬件在 GELU 前流水线上加,见 RTL s_bias_rdma)。
        if os.environ.get("TS_FFN1_HWBIAS","0")=="1":
            emit(f"l{l}.ff1_b", W[f"l{l}.ff1_bhw"])   # OFF_L*_FF1_B → hwbn bias 段
        emit(f"l{l}.ff2", W[f"l{l}.ff2.hw"])
        emit(f"l{l}.ff2_b", Wf[f"l{l}.ff2_b"].view(np.uint16))
    # lm_head = wte(共享),LN_f
    emit("lnf", ln_pack(Wf["lnf_g"], Wf["lnf_b"]))
    # wte/wpe 原样 FP16 行主序(embed CPU 查表用):
    emit("wte", Wf["wte"].reshape(-1).view(np.uint16))   # (V, D) row-major
    emit("wpe", Wf["wpe"][:512].reshape(-1).view(np.uint16))  # (512, D)
    # lm_head 硬件版:wte.T 的 F2W 流序(加速器 DMA 直读,把 CPU 点积搬进硬件)
    emit("wte_hw", W["wte.hw"])   # (D, V) F2W:reduction=D, 输出=V
    # vocab 文本表:每个 token id → UTF-8 字节串,裸机直接查表打印英文(不用 host 转)。
    #   布局:先 V 个 uint32 偏移(相对文本区起点),再连续的字节串(每个 \0 结尾)。
    #   裸机:text_base + off[id] 即该 token 的 C 字符串,直接 uart_puts。
    from transformers import AutoTokenizer
    _tok = AutoTokenizer.from_pretrained(os.path.join(HERE, "tinystories8m_tok"))
    V = meta["V"]
    strs = []
    for i in range(V):
        s = _tok.decode([i]).encode("utf-8")
        # 过滤打印:换非 ASCII 可见的字节为 '?'(串口只安全打 ASCII);GPT-Neo 词大多纯 ASCII
        s = bytes(b if 32 <= b < 127 else (ord('?') if b >= 128 else b) for b in s)
        strs.append(s + b"\x00")
    offs = np.zeros(V, dtype=np.uint32)
    acc = V * 4   # 偏移相对"文本区起点";前 V*4 字节是偏移表本身
    for i, s in enumerate(strs):
        offs[i] = acc; acc += len(s)
    voc = offs.tobytes() + b"".join(strs)
    emit("vocab_txt", np.frombuffer(voc, dtype=np.uint16) if len(voc) % 2 == 0
                      else np.frombuffer(voc + b"\x00", dtype=np.uint16))
    with open(os.path.join(SP, "ts_weights.bin"), "wb") as f: f.write(blob)
    with open(os.path.join(SP, "ts_layout.json"), "w") as f: json.dump(layout, f, indent=1)
    # 自动生成裸机 include:段名 → OFF_ 宏(大写,点变下划线)。写到 examples/ 供 acc_tinystories.c include。
    hpath = os.path.join(HERE, "..", "sdk", "baremetal", "examples", "ts_layout.h")
    with open(hpath, "w") as f:
        f.write("// 自动生成(pack_ts_blob.py):全段偏移(WT_BLOB_BASE 相对)\n")
        for name, off in layout.items():
            f.write(f"#define OFF_{name.upper().replace('.','_')}  {off}u\n")
    print(f"✅ ts_weights.bin  {len(blob)/1e6:.1f}MB, {len(layout)} 段 → {os.path.abspath(hpath)}")

    # ---- 测试输入 + host 一层 golden ----
    rng = np.random.default_rng(42)
    ids = rng.integers(0, meta["V"], T_TEST)
    # host: 嵌入 + 第 0 层 block(用 export 的 host_forward 逻辑,单层)
    x = Wf["wte"][ids].astype(np.float32) + Wf["wpe"][:T_TEST].astype(np.float32)
    x0 = x.copy()
    out = _host_block0(Wf, x0, T_TEST)
    # 存输入(第0层输入 x)与输出(第0层 block 输出),硬件 feature 布局 FP16
    _save_feat(os.path.join(SP, "ts_input.bin"),  x,   T_TEST)
    _save_feat(os.path.join(SP, "ts_golden.bin"), out, T_TEST)
    np.save(os.path.join(SP, "ts_ids.npy"), ids)
    print(f"✅ ts_input.bin / ts_golden.bin  (T={T_TEST}, 硬件 feature 布局)")
    print(f"   host 第0层输出范围: [{out.min():.3f}, {out.max():.3f}]")

def _host_block0(W, x, T):
    from export_tinystories import gelu_new, softmax, layernorm
    l = 0
    ln1 = layernorm(x, W[f"l{l}.ln1_g"], W[f"l{l}.ln1_b"])
    q = ln1@W[f"l{l}.wq"]; k = ln1@W[f"l{l}.wk"]; v = ln1@W[f"l{l}.wv"]
    q=q.reshape(T,NH,HD).transpose(1,0,2); k=k.reshape(T,NH,HD).transpose(1,0,2); v=v.reshape(T,NH,HD).transpose(1,0,2)
    att=q@k.transpose(0,2,1)              # GPT-Neo 不缩放
    mask=np.triu(np.ones((T,T)),1).astype(bool); att=np.where(mask,-1e9,att)
    att=softmax(att,-1)
    o=(att@v).transpose(1,0,2).reshape(T,D)
    o=o@W[f"l{l}.wo"]+W[f"l{l}.wo_b"]
    x=x+o
    ln2=layernorm(x,W[f"l{l}.ln2_g"],W[f"l{l}.ln2_b"])
    h=gelu_new(ln2@W[f"l{l}.ff1"]+W[f"l{l}.ff1_b"])
    h=h@W[f"l{l}.ff2"]+W[f"l{l}.ff2_b"]
    return x+h

def _save_feat(path, x, T):
    """x[T,D] FP32 → 硬件 feature 布局 FP16:addr=(ch/8*T+t)*16+(ch%8)*2。"""
    D_=x.shape[1]; cg=(D_+TOUT-1)//TOUT
    buf=np.zeros((cg*T, TOUT), dtype=np.float16)
    for t in range(T):
        for c in range(D_):
            buf[(c//TOUT)*T+t, c%TOUT] = np.float16(x[t,c])
    with open(path,"wb") as f: f.write(buf.tobytes())

if __name__=="__main__":
    build()
