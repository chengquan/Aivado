# qwen_mx4_gptq.py -- can Qwen2.5-0.5B use MXFP4 weights on the MX operator if they are quantized with GPTQ and/or
#   a 32-point block Hadamard rotation instead of plain round-to-nearest?
#
#   Everything models what the MX operator computes:
#     * every Linear input is quantized to MXINT8 (blocks of 32 along K, OCP floor rule) after an FP16 round,
#     * weights are MXFP4 or MXINT8 (blocks of 32 along K, E8M0 scales),
#     * rotation (rot=1): weights are stored as Q(W . Hb) where Hb = blockdiag(H32), H32 the +-1 Sylvester
#       Hadamard; the hardware would multiply the already-quantized activation block by H32 exactly in
#       integers and fold the 1/32 into the scale (2^-5), so y = Q(W Hb) (Hb x_q) / 32.
#       Simulated by setting the Linear weight to Q(W Hb) Hb / 32 and keeping the MXINT8 input hook.
#   GPTQ: standard column-by-column GPTQ (damp 1%, block 128, no act-order), MX group = 32 columns; the group's
#   E8M0 scale is chosen when the group is reached, from the error-updated weights.  Calibration: 128 random
#   512-token windows of WikiText-2 train, layers processed in order with already-quantized earlier layers
#   (true-sequential inside a block: qkv -> o -> gate/up -> down), lm_head last.
#
#   NVFP4 (B6-2, gu_nv_*): E2M1 elements, one E4M3 scale per 16 columns, one FP32 scale s2 per tensor, the rules of
#   mx_formats.quant_nvfp4 (ModelOpt).  s2 comes from the tensor before GPTQ; GPTQ picks each 16-block's E4M3 scale when
#   the block is reached, from the error-updated weights (same as the MXFP4 group scale).  No rotation for NVFP4.
#
#   Metrics: WikiText-2 test perplexity (first NW windows of 512 tokens) and, on the 5 prompts of
#   models/mx/qwen_mx_quality.py, teacher-forced top-1 agreement with FP32 and mean KL(FP32 || quantized).
#
#   usage (WSL): python3 qwen_mx4_gptq.py <config,config,...|all> [nsamples] [nw]
#                python3 qwen_mx4_gptq.py --dump <config> <out.npz> [nsamples]   (权重给打包脚本,见 dump_main)
#     env: QWEN_DIR(默认 /mnt/c/Projects/ruichen/Aivado/models/qwen,与 qwen_mx_quality.py 同)、
#          WT2_DIR(WikiText-2 raw 的 wt2_test.txt / wt2_train.txt 所在目录,默认本文件旁的 data/;
#          取法:HuggingFace Salesforce/wikitext 的 wikitext-2-raw-v1 两个 parquet,text 列直接拼起来)
#   结果与解读见 docs/archive/MX-4位权重实验-2026-11-24.md。
import math, os, sys, time
import numpy as np
import torch
from transformers import AutoModelForCausalLM, AutoTokenizer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mx_formats as MF   # noqa: E402  NVFP4 的量化规则(和打包、逐位参考模型同一份)

MODEL = os.environ.get('QWEN_DIR', '/mnt/c/Projects/ruichen/Aivado/models/qwen')
DATA = os.environ.get('WT2_DIR', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'data'))
SEQ = 512
NGEN = 48
PROMPTS = [
    'The capital of France is',
    'Once upon a time, there was a little robot who',
    'The main difference between a CPU and a GPU is',
    '中国的首都是',
    'def fibonacci(n):',
]
torch.set_grad_enabled(False)
torch.set_num_threads(int(os.environ.get('NTHREADS', os.cpu_count())))

# ---------------------------------------------------------------- configs
# groups: attn = q/k/v/o, gu = gate/up, down = down_proj, head = lm_head
#   each group: (fmt, method, rot, scale)  fmt in {i8, f4}; method in {rtn, gptq}; scale in {floor, mse}
I8 = ('i8', 'rtn', 0, 'floor')


def cfg(attn=I8, gu=I8, down=I8, head=I8, act=1):
    return dict(attn=attn, gu=gu, down=down, head=head, act=act)


F4 = lambda m, r, s: ('f4', m, r, s)
N4 = lambda m: ('n4', m, 0, None)
CONFIGS = {
    'fp32':            dict(none=True),
    'i8':              cfg(),                                                    # what the board runs now
    'gu_rtn':          cfg(gu=F4('rtn', 0, 'floor')),
    'gu_rtn_mse':      cfg(gu=F4('rtn', 0, 'mse')),
    'gu_gptq':         cfg(gu=F4('gptq', 0, 'mse')),
    'gu_rtn_rot':      cfg(gu=F4('rtn', 1, 'mse')),
    'gu_gptq_rot':     cfg(gu=F4('gptq', 1, 'mse')),
    'ffn_rtn':         cfg(gu=F4('rtn', 0, 'floor'), down=F4('rtn', 0, 'floor')),
    'ffn_gptq':        cfg(gu=F4('gptq', 0, 'mse'), down=F4('gptq', 0, 'mse')),
    'ffn_gptq_rot':    cfg(gu=F4('gptq', 1, 'mse'), down=F4('gptq', 1, 'mse')),
    'gu_head_gptq_rot': cfg(gu=F4('gptq', 1, 'mse'), head=F4('gptq', 1, 'mse')),
    'ffn_head_gptq_rot': cfg(gu=F4('gptq', 1, 'mse'), down=F4('gptq', 1, 'mse'), head=F4('gptq', 1, 'mse')),
    'all_gptq_rot':    cfg(attn=F4('gptq', 1, 'mse'), gu=F4('gptq', 1, 'mse'), down=F4('gptq', 1, 'mse'),
                           head=F4('gptq', 1, 'mse')),
    'gu_nv_rtn':       cfg(gu=N4('rtn')),
    'gu_nv_gptq':      cfg(gu=N4('gptq')),
}
ORDER = ['fp32', 'i8', 'gu_rtn', 'gu_rtn_mse', 'gu_gptq', 'gu_rtn_rot', 'gu_gptq_rot', 'ffn_rtn', 'ffn_gptq',
         'ffn_gptq_rot', 'gu_head_gptq_rot', 'ffn_head_gptq_rot', 'all_gptq_rot', 'gu_nv_rtn', 'gu_nv_gptq']

# ---------------------------------------------------------------- MX quantizers (torch, same rules as mx_quant.py)
GRID = torch.tensor([0.0, 0.5, 1.0, 1.5, 2.0, 3.0, 4.0, 6.0], dtype=torch.float64)


def fp4_round(v):
    """v already divided by the block scale; nearest E2M1 value, ties to the even code, saturate at 6."""
    mag = v.abs().clamp(max=6.0)
    idx = torch.bucketize(mag, GRID.to(v.dtype)).clamp(0, 7)
    lo = (idx - 1).clamp(min=0)
    g = GRID.to(v.dtype)
    dhi, dlo = g[idx] - mag, mag - g[lo]
    pick_lo = (dlo < dhi) | ((dlo == dhi) & (lo % 2 == 0))
    code = torch.where(pick_lo, lo, idx)
    return torch.sign(v) * g[code]


def floor_exp(amax, emax_elem):
    e = torch.floor(torch.log2(torch.where(amax > 0, amax, torch.ones_like(amax))))
    e = torch.where(amax > 0, e, torch.full_like(e, -127.0))
    return (e - emax_elem).clamp(-127, 127)


def fp4_block_scale(blk, rule):
    """blk [..., 32] -> per-block exponent X (tensor [...]).  floor: OCP rule; mse: best of X and X+1."""
    x = floor_exp(blk.abs().amax(-1), 2)
    if rule == 'floor':
        return x
    x1 = (x + 1).clamp(max=127)
    e0 = ((fp4_round(blk / torch.exp2(x)[..., None]) * torch.exp2(x)[..., None] - blk) ** 2).sum(-1)
    e1 = ((fp4_round(blk / torch.exp2(x1)[..., None]) * torch.exp2(x1)[..., None] - blk) ** 2).sum(-1)
    return torch.where(e1 < e0, x1, x)


def q_fp4_rtn(w, rule):
    n, k = w.shape
    b = w.reshape(n, k // 32, 32)
    x = fp4_block_scale(b, rule)
    s = torch.exp2(x)[..., None]
    return (fp4_round(b / s) * s).reshape(n, k)


def q_int8(w):
    n, k = w.shape
    b = w.reshape(n, k // 32, 32)
    s = torch.exp2(floor_exp(b.abs().amax(-1), 0))[..., None] / 64.0
    return (torch.round(b / s).clamp(-128, 127) * s).reshape(n, k)


class Fp4Q:
    """MXFP4 for GPTQ: one E8M0 scale per 32 columns (rule floor / mse)."""
    group = 32

    def __init__(self, rule):
        self.rule = rule

    def scale(self, blk):
        return torch.exp2(fp4_block_scale(blk, self.rule))

    def round(self, w, s):
        return fp4_round(w / s) * s


class Nv4Q:
    """NVFP4 for GPTQ, the arithmetic of mx_formats.quant_nvfp4: s2 = amax(W) / (6*448) in FP32, per 16 columns
    s_b = E4M3(amax_b / (6*s2)), elements E2M1(w * f32(1 / (s_b*s2))).  Keeps the block scale codes for the packer."""
    group = 16

    def __init__(self, W):
        s2 = float(MF.f32(MF.f32(W.abs().max().item()) / MF.f32(MF.E2M1_MAX * MF.E4M3_MAX)))
        self.s2 = s2 if s2 != 0.0 else 1.0
        self.scodes = []

    def scale(self, blk):
        sb = MF.f32(MF.f32(blk.abs().amax(-1).numpy()) / MF.f32(MF.E2M1_MAX * self.s2))
        sc = MF.encode_rne(np.clip(np.where(sb == 0, 1.0, sb), 2.0 ** -9, MF.E4M3_MAX), 'e4m3')
        self.scodes.append(sc)
        return torch.from_numpy(MF.decode(sc, 'e4m3'))

    def round(self, w, s):
        inv = MF.f32(1.0 / MF.f32(s.numpy() * self.s2))
        v = MF.decode(MF.encode_rne(MF.f32(w.numpy() * inv), 'e2m1'), 'e2m1')
        return torch.from_numpy(v) * s * self.s2


def act_q(x):
    """MXINT8 activation quantization along the last dim after an FP16 round (activations live in DDR as FP16)."""
    sh = x.shape
    v = x.to(torch.float16).to(torch.float32).reshape(-1, sh[-1])
    return q_int8(v).reshape(sh)


# ---------------------------------------------------------------- Hadamard
def h32():
    h = torch.ones(1, 1, dtype=torch.float64)
    while h.shape[0] < 32:
        h = torch.cat([torch.cat([h, h], 1), torch.cat([h, -h], 1)], 0)
    return h


H32 = h32()


def rot_cols(w):
    """w [n, k] -> w . blockdiag(H32) (unnormalised)."""
    n, k = w.shape
    return (w.reshape(n, k // 32, 32).to(torch.float64) @ H32).reshape(n, k).to(w.dtype)


def rot_hess(H):
    """Hb H Hb for blockdiag Hb (Hb symmetric)."""
    k = H.shape[0]
    t = H.reshape(k // 32, 32, k // 32, 32)
    t = torch.einsum('ij,ajbk,kl->aibl', H32, t, H32)
    return t.reshape(k, k)


# ---------------------------------------------------------------- GPTQ
def gptq(W, H, qz, blocksize=128, damp=0.01):
    """qz: Fp4Q / Nv4Q -- the group size, the group scale (chosen when the group is reached) and the rounding."""
    W = W.clone().to(torch.float64)
    H = H.clone().to(torch.float64)
    n, k = W.shape
    dead = torch.diag(H) == 0
    H[dead, dead] = 1.0
    W[:, dead] = 0.0
    H += damp * torch.mean(torch.diag(H)) * torch.eye(k, dtype=H.dtype)
    L = torch.linalg.cholesky(H)
    Hinv = torch.cholesky_inverse(L)
    Hinv = torch.linalg.cholesky(Hinv, upper=True)
    Q = torch.zeros_like(W)
    for i1 in range(0, k, blocksize):
        i2 = min(i1 + blocksize, k)
        W1 = W[:, i1:i2].clone()
        Q1 = torch.zeros_like(W1)
        E1 = torch.zeros_like(W1)
        Hi = Hinv[i1:i2, i1:i2]
        s = None
        for i in range(i2 - i1):
            if (i1 + i) % qz.group == 0:
                s = qz.scale(W1[:, i:i + qz.group])
            w = W1[:, i]
            q = qz.round(w, s)
            Q1[:, i] = q
            err = (w - q) / Hi[i, i]
            W1[:, i:] -= err[:, None] * Hi[i, i:][None, :]
            E1[:, i] = err
        Q[:, i1:i2] = Q1
        W[:, i2:] -= E1 @ Hinv[i1:i2, i2:]
    return Q


# ---------------------------------------------------------------- model plumbing
def load():
    m = AutoModelForCausalLM.from_pretrained(MODEL, dtype=torch.float32)
    m.eval()
    m.lm_head.weight = torch.nn.Parameter(m.lm_head.weight.detach().clone())
    return m


def group_of(name):
    if name == 'lm_head':
        return 'head'
    if name.endswith(('gate_proj', 'up_proj')):
        return 'gu'
    if name.endswith('down_proj'):
        return 'down'
    return 'attn'


def add_act_hooks(m):
    for name, mod in m.named_modules():
        if isinstance(mod, torch.nn.Linear):
            mod.register_forward_pre_hook(lambda mod, args: (act_q(args[0]),))


def set_weight(mod, spec, H=None):
    fmt, method, rot, rule = spec
    W = mod.weight.data.to(torch.float64)
    if fmt == 'i8':
        mod.weight.data = q_int8(W).to(torch.float32)
        return
    if fmt == 'n4':                       # NVFP4; mod.nv = (block scale codes N x K/16, s2) for --dump
        if method == 'gptq':
            qz = Nv4Q(W)
            Q = gptq(W, H, qz)
            mod.nv = (np.stack(qz.scodes, 1).astype(np.uint8), qz.s2)
        else:
            codes, scodes, s2 = MF.quant_nvfp4(W.numpy())
            Q = torch.from_numpy(MF.dequant_nvfp4(codes, scodes, s2))
            mod.nv = (scodes.astype(np.uint8), s2)
        mod.weight.data = Q.to(torch.float32)
        return
    if rot:
        W = rot_cols(W)
        if H is not None:
            H = rot_hess(H)
    Q = gptq(W, H, Fp4Q(rule)) if method == 'gptq' else q_fp4_rtn(W, rule)
    if rot:
        Q = rot_cols(Q) / 32.0
    mod.weight.data = Q.to(torch.float32)


def tokens(split):
    return tok(open(os.path.join(DATA, f'wt2_{split}.txt'), encoding='utf-8').read(), return_tensors='pt').input_ids[0]


def calib_windows(nsamples, seed=0):
    g = torch.Generator().manual_seed(seed)
    t = TRAIN
    starts = torch.randint(0, len(t) - SEQ - 1, (nsamples,), generator=g)
    return torch.stack([t[s:s + SEQ] for s in starts])


def run_layer(layer, xs, kw, bs):
    outs = []
    for i in range(0, xs.shape[0], bs):
        o = layer(xs[i:i + bs], **kw)
        outs.append(o[0] if isinstance(o, tuple) else o)
    return torch.cat(outs)


def quantize_model(m, c, nsamples, bs=8):
    add_act_hooks(m)
    named = dict(m.named_modules())
    need_gptq = any(c[g][1] == 'gptq' and c[g][0] != 'i8' for g in ('attn', 'gu', 'down', 'head'))
    if not need_gptq:
        for name, mod in named.items():
            if isinstance(mod, torch.nn.Linear):
                set_weight(mod, c[group_of(name)])
        return
    # ---- capture layer-0 inputs + kwargs
    ids = calib_windows(nsamples)
    layers = m.model.layers
    cap = {'x': [], 'kw': None}

    def stop(mod, args, kwargs):
        cap['x'].append(args[0] if args else kwargs['hidden_states'])
        if cap['kw'] is None:
            cap['kw'] = {k: v for k, v in kwargs.items() if k != 'hidden_states'}
        raise StopIteration

    h = layers[0].register_forward_pre_hook(stop, with_kwargs=True)
    for i in range(0, nsamples, bs):
        try:
            m(ids[i:i + bs], use_cache=False)
        except StopIteration:
            pass
    h.remove()
    xs = torch.cat(cap['x'])
    kw = cap['kw']
    kw['use_cache'] = False
    kw.pop('past_key_values', None); kw.pop('past_key_value', None)
    seq_groups = [['self_attn.q_proj', 'self_attn.k_proj', 'self_attn.v_proj'], ['self_attn.o_proj'],
                  ['mlp.gate_proj', 'mlp.up_proj'], ['mlp.down_proj']]
    for li, layer in enumerate(layers):
        t0 = time.time()
        sub = dict(layer.named_modules())
        for grp in seq_groups:
            spec = c[group_of(grp[0])]
            if spec[0] != 'i8' and spec[1] == 'gptq':
                Hs = {}
                hooks = []
                for nm in grp:
                    k = sub[nm].in_features
                    Hs[nm] = [torch.zeros(k, k, dtype=torch.float64), 0]

                    def acc(mod, args, nm=nm):
                        x = args[0].reshape(-1, args[0].shape[-1]).to(torch.float64)
                        st = Hs[nm]
                        n_new = x.shape[0]
                        st[0] *= st[1] / (st[1] + n_new)
                        st[1] += n_new
                        x = math.sqrt(2.0 / st[1]) * x
                        st[0] += x.T @ x
                    hooks.append(sub[nm].register_forward_pre_hook(acc))   # runs after the act-quant hook
                run_layer(layer, xs, kw, bs)
                for hk in hooks:
                    hk.remove()
                for nm in grp:
                    set_weight(sub[nm], spec, Hs[nm][0])
            else:
                for nm in grp:
                    set_weight(sub[nm], spec)
        xs = run_layer(layer, xs, kw, bs)
        print(f'    layer {li:2d} done {time.time() - t0:5.1f}s', flush=True)
    # ---- lm_head
    spec = c['head']
    if spec[0] != 'i8' and spec[1] == 'gptq':
        x = act_q(m.model.norm(xs)).reshape(-1, xs.shape[-1]).to(torch.float64)
        H = 2.0 * (x.T @ x) / x.shape[0]
        set_weight(m.lm_head, spec, H)
    else:
        set_weight(m.lm_head, spec)


def ppl(m, nw, bs=8):
    t = TEST
    nwin = min(nw, len(t) // SEQ)
    nll, cnt = 0.0, 0
    for i in range(0, nwin, bs):
        j = min(i + bs, nwin)
        ids = torch.stack([t[k * SEQ:(k + 1) * SEQ] for k in range(i, j)])
        lg = m(ids, use_cache=False).logits[:, :-1].float()
        lp = torch.log_softmax(lg, -1)
        nll -= lp.gather(-1, ids[:, 1:, None]).sum().item()
        cnt += ids[:, 1:].numel()
    return math.exp(nll / cnt)


def agreement(m):
    agree = n = 0
    kls = []
    for ids, g_ref, lp_ref in REF:
        full = torch.cat([ids[0], g_ref]).unsqueeze(0)
        lp = torch.log_softmax(m(full, use_cache=False).logits[0, ids.shape[1] - 1:-1], -1)
        agree += int((lp.argmax(-1) == lp_ref.argmax(-1)).sum()); n += len(g_ref)
        kls.append((lp_ref.exp() * (lp_ref - lp)).sum(-1))
    return 100.0 * agree / n, torch.cat(kls).mean().item()


# ---------------------------------------------------------------- main
def dump_main(name, out, ns):
    """--dump:按配置 name 量化(GPTQ 校准同上),把所有 4 位的 Linear 权重存成 npz,给 models/pack_qwen_mx.py 的 MX_GPTQ_NPZ 用:
      MXFP4:{safetensors 名字: float32 [out,in]}(已在 MX 网格上,打包脚本自己再量化一次、逐值核对);
      NVFP4:{名字: E2M1 码 [out,in]、名字@nv_scode: E4M3 块缩放码 [out,in/16]、名字@nv_s2: 张量缩放}(码直接打包)。
    再用这个量化后的模型(激活照样 MXINT8)对板上那条提示词贪心 16 个 token,作为上板的参照。"""
    global tok, TRAIN
    tok = AutoTokenizer.from_pretrained(MODEL)
    TRAIN = tokens('train')
    c = CONFIGS[name]
    m = load()
    quantize_model(m, c, ns)
    arrs = {}
    for mn, mod in m.named_modules():
        if isinstance(mod, torch.nn.Linear) and c[group_of(mn)][0] != 'i8':
            if c[group_of(mn)][2]:
                raise SystemExit('rotated configs need hardware activation rotation; not dumpable for the board')
            key = 'model.embed_tokens.weight' if mn == 'lm_head' else mn + '.weight'
            if c[group_of(mn)][0] == 'n4':
                scodes, s2 = mod.nv
                sbv = np.repeat(MF.decode(scodes.astype(np.int64), 'e4m3'), 16, axis=1)
                q = mod.weight.detach().double().numpy()
                arrs[key] = MF.encode_rne(q / (sbv * s2), 'e2m1').astype(np.uint8)
                assert np.allclose(MF.dequant_nvfp4(arrs[key].astype(np.int64), scodes, s2), q, rtol=1e-6, atol=0)
                arrs[key + '@nv_scode'] = scodes
                arrs[key + '@nv_s2'] = np.float64(s2)
            else:
                arrs[key] = mod.weight.detach().float().numpy()
    np.savez(out, **arrs)
    print(f'dumped {len(arrs)} matrices -> {out}', flush=True)
    ids = torch.tensor([[785, 6722, 315, 9625, 374]])
    g = m.generate(ids, max_new_tokens=16, do_sample=False, pad_token_id=tok.eos_token_id)[0, 5:]
    print('greedy 16 tokens:', ' '.join(str(int(t)) for t in g), '|', repr(tok.decode(g)), flush=True)


if __name__ == '__main__' and len(sys.argv) > 1 and sys.argv[1] == '--dump':
    #   python3 qwen_mx4_gptq.py --dump gu_gptq out.npz [nsamples]
    dump_main(sys.argv[2], sys.argv[3], int(sys.argv[4]) if len(sys.argv) > 4 else 128)
    sys.exit(0)

if __name__ == '__main__':
    names = ORDER if sys.argv[1] == 'all' else sys.argv[1].split(',')
    NS = int(sys.argv[2]) if len(sys.argv) > 2 else 128
    NW = int(sys.argv[3]) if len(sys.argv) > 3 else 64
    tok = AutoTokenizer.from_pretrained(MODEL)
    TEST, TRAIN = tokens('test'), tokens('train')
    print(f'wikitext-2 tokens: test {len(TEST)}, train {len(TRAIN)}; calib {NS} x {SEQ}; ppl on {NW} x {SEQ}', flush=True)
    ref = load()
    REF = []
    for p in PROMPTS:
        ids = tok(p, return_tensors='pt').input_ids
        g = ref.generate(ids, max_new_tokens=NGEN, do_sample=False, pad_token_id=tok.eos_token_id)[0, ids.shape[1]:]
        full = torch.cat([ids[0], g]).unsqueeze(0)
        REF.append((ids, g, torch.log_softmax(ref(full).logits[0, ids.shape[1] - 1:-1], -1)))
    del ref
    for name in names:
        c = CONFIGS[name]
        t0 = time.time()
        m = load()
        if not c.get('none'):
            quantize_model(m, c, NS)
        tq = time.time() - t0
        p = ppl(m, NW)
        a, kl = agreement(m)
        print(f'RESULT {name:20s} ppl {p:8.3f}  top1 {a:5.1f}%  KL {kl:.4f}   (quant {tq:.0f}s, total {time.time() - t0:.0f}s)', flush=True)
        del m
