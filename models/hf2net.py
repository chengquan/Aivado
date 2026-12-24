#!/usr/bin/env python3
# hf2net.py -- HuggingFace config.json -> Aivado DSE net-spec (models/nets/*.json).
#   Closes the paper-flow entry point "AI model (JSON)": instead of hand-writing a 200+-layer spec
#   (the Gemma bring-up needed a hand-written 263-layer JSON, with field pitfalls), point this at any
#   HF transformer checkpoint dir (or its config.json) and get a faithful spec in one command:
#       python3 models/hf2net.py models/gemma -o models/nets/gemma3_270m.json
#   Pure stdlib (no torch/transformers/network) -- reads ONLY config.json.
#
#   Supported families (config model_type):
#     decoder LLM : gpt2 | qwen2 | llama | mistral | gemma | gemma2 | gemma3_text/gemma3
#     encoder ViT : vit | deit  (token = (image_size/patch_size)^2 + 1)
#   CNNs: use models/torch2net.py (`python aivado.py import-torch`), which reads a PyTorch model with torch.fx.
#
#   Emitted per-block pattern (matches the hand-written specs' vocabulary: ln / proj / mvm f2w|trp /
#   softmax / elementwise -- see nets/qwen05b.json etc.):
#     ln1 -> qkv proj [(NH+2*NKV)*HD] -> [q/k-norm elementwise] -> QK^T mvm(f2w, win=HD, wout=NH)
#     -> softmax -> AV mvm(trp, win=NH, wout=HD) -> o proj -> [post-attn ln (gemma2/3)]
#     -> pre-ffn ln -> MLP (gated: gate+up+act+down | plain: up+act+down) -> [post-ffn ln (gemma2/3)]
#   plus final ln and (default) the tied lm_head as proj token=1 cin=D cout=vocab (--no-head to skip;
#   the older hand-written LLM specs omitted it -- including it is more honest, it is the largest matmul).
#
#   What dse.py needs from the spec to match the board (docs/DSE-逐算子标定.md): attention entries carry
#     `heads` / `head_dim` and the real token x token dimensions, `softmax` carries `heads`, the FFN activation
#     is marked streams=2 (unary), and both residual adds are emitted. Without heads attention is under-counted
#     58x; without the residual adds a model total is 7% low.
#   Against the hand-written models/nets/gpt2_small.json (120 layers) this emits 122: +1 proj (the lm_head,
#     dropped by --no-head) and +1 ln (the final ln_f, which GPT-2 really has and the hand-written spec omits).
#     proj / mvm / softmax / elementwise all match.
import argparse, io, json, os, sys
try:                                    # bilingual messages (Chinese by default, AIVADO_LANG=en for English)
    from aivado_i18n import T
except ImportError:
    sys.path.append(os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))
    from aivado_i18n import T

DEC = {"gpt2", "qwen2", "llama", "mistral", "gemma", "gemma2", "gemma3_text", "gemma3"}
ENC = {"vit", "deit"}
GATED = {"qwen2", "llama", "mistral", "gemma", "gemma2", "gemma3_text", "gemma3"}   # gate+up MLP
QKNORM = {"gemma3_text", "gemma3"}                     # RMSNorm on q/k heads
NORM4 = {"gemma2", "gemma3_text", "gemma3"}            # 4 norms/block (post-attn + post-ffn extra)


def _cfg(c, *names, default=None):
    for n in names:
        if c.get(n) is not None:
            return c[n]
    return default


def convert(cfg, token=64, head=True):
    mt = cfg.get("model_type", "")
    if mt not in DEC | ENC:
        hint = ""
        if isinstance(cfg.get("layers"), list):
            hint = T("\n  这个文件已经是一张层表(有 \"layers\"),不用再转:直接 python aivado.py dse <这个文件>",
                     "\n  this file already is a layer table (it has \"layers\"); no conversion needed: python aivado.py dse <this file>")
        elif not mt:
            hint = T("\n  文件里没有 model_type 字段 —— import-hf 要的是 HuggingFace checkpoint 里的 config.json",
                     "\n  the file has no model_type field -- import-hf takes the config.json of a HuggingFace checkpoint")
        sys.exit(T("import-hf: 不支持 model_type=%r(支持的:%s;CNN 用 python aivado.py import-torch)%s",
                   "import-hf: unsupported model_type=%r (supported: %s; for CNNs use python aivado.py import-torch)%s")
                 % (mt, ", ".join(sorted(DEC | ENC)), hint))
    D  = _cfg(cfg, "hidden_size", "n_embd")
    L  = _cfg(cfg, "num_hidden_layers", "n_layer")
    NH = _cfg(cfg, "num_attention_heads", "n_head")
    _miss = [k for k, v in (("hidden_size", D), ("num_hidden_layers", L), ("num_attention_heads", NH)) if not isinstance(v, int) or v <= 0]
    if _miss:
        sys.exit(T("import-hf: config 里 %s 没有或不是正整数,转不了", "import-hf: %s missing from the config or not a positive integer; cannot convert")
                 % T("、", ", ").join(_miss))
    I  = _cfg(cfg, "intermediate_size", "n_inner", default=4 * D)
    NKV = _cfg(cfg, "num_key_value_heads", default=NH)
    HD  = _cfg(cfg, "head_dim", default=D // NH)
    name = cfg.get("_name_or_path") or _cfg(cfg, "architectures", default=[mt])
    if isinstance(name, list):
        name = name[0]
    if mt in ENC:
        token = (_cfg(cfg, "image_size", default=224) // _cfg(cfg, "patch_size", default=16)) ** 2 + 1
    layers = []
    add = lambda **kw: layers.append(kw)

    for b in range(L):
        p = f"b{b}_"
        add(name=p + "ln1", type="ln", token=token, chin=D)
        add(name=p + "qkv", type="proj", token=token, cin=D, cout=(NH + 2 * NKV) * HD)
        if mt in QKNORM:
            add(name=p + "qnorm", type="elementwise", cin=NH * HD, h=token, w=1, streams=2)
            add(name=p + "knorm", type="elementwise", cin=NKV * HD, h=token, w=1, streams=2)
        #   Attention is emitted at its real matmul size plus heads / head_dim: QK^T and AV are both
        #     token x token x head_dim matmuls, once per head. (Packing the head count into a matrix width
        #     makes dse.py cost one driver tile, 58x under the board.)
        add(name=p + "qk", type="mvm", variant="f2w", token=token,
            width_in=HD, width_out=token, heads=NH, head_dim=HD)
        add(name=p + "sm", type="softmax", token=token, heads=NH)
        add(name=p + "av", type="mvm", variant="trp", token=token,
            width_in=token, width_out=HD, heads=NH, head_dim=HD)
        add(name=p + "o", type="proj", token=token, cin=NH * HD, cout=D)
        #   The residual adds (ELEM engine, binary A+B->out = 3 DRAM streams): 7.3% of the DeiT-S board total.
        add(name=p + "res1", type="elementwise", op="add", streams=3, cin=D, h=token, w=1)
        if mt in NORM4:
            add(name=p + "ln_pa", type="ln", token=token, chin=D)     # post-attention norm
        add(name=p + "ln2", type="ln", token=token, chin=D)
        if mt in GATED:
            add(name=p + "gate", type="proj", token=token, cin=D, cout=I)
        add(name=p + "up", type="proj", token=token, cin=D, cout=I)
        add(name=p + "act", type="elementwise", cin=I, h=token, w=1, streams=2)  # GELU/SiLU (unary: A->out)
        add(name=p + "dn", type="proj", token=token, cin=I, cout=D)
        add(name=p + "res2", type="elementwise", op="add", streams=3, cin=D, h=token, w=1)
        if mt in NORM4:
            add(name=p + "ln_po", type="ln", token=token, chin=D)     # post-feedforward norm
    add(name="ln_f", type="ln", token=token, chin=D)
    if head and mt in DEC:
        V = _cfg(cfg, "vocab_size")
        add(name="lm_head", type="proj", token=1, cin=D, cout=V)      # tied classifier, last token only
    return {
        "name": f"{name} (hf2net: {mt} D={D} L={L} NH={NH}/{NKV} HD={HD} I={I} token={token})",
        "source": {"generator": "models/hf2net.py", "model_type": mt},
        "layers": layers,
    }



#   读输入时出错给一两行说明,不抛 traceback。
def _io():
    try:
        import aivado_io
    except ImportError:
        sys.path.append(os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))
        import aivado_io
    return aivado_io


def _load_spec(path, what=None):
    """读 HF 的 config.json。不存在 / 空文件 / 坏 JSON / BOM / UTF-16 / 最外层不是对象:scripts/aivado_io.py 里一两句话说清,退出码 1。"""
    aio = _io()
    what = what or T("HF config", "HF config")
    try:
        return aio.read_json(path, what)
    except aio.UserError as e:
        sys.stderr.write(e.message + "\n")
        if not os.path.exists(path):
            d = os.path.join(aio.ROOT, "models", "hf_configs")
            names = sorted(f[:-5] for f in os.listdir(d) if f.endswith(".json")) if os.path.isdir(d) else []
            sys.stderr.write(T("  import-hf 收的是 HF 的 checkpoint 目录或 config.json 路径(只读 config.json,不要权重)。仓库里现成的最小配置"
                               "(models/hf_configs/,可以只写名字):%s\n",
                               "  import-hf takes an HF checkpoint directory or a config.json path (it reads config.json only, no weights). "
                               "Minimal configs shipped in the repository (models/hf_configs/, the bare name is enough): %s\n") % " ".join(names))
        sys.exit(e.code)


TOKEN_MAX = 65536      # 序列长度的上限:再大的话 DSE 估出来的是没有意义的天文数字(实测 --token 999999999 → 4.7e12 秒)


def main():
    aio = _io()
    aio.utf8_stdio()
    ap = argparse.ArgumentParser(
        prog="python aivado.py import-hf",
        description=T("HuggingFace 的 config.json -> Aivado 的层表(只读 config.json 里的架构字段,不要权重、不联网)。"
                      "支持 decoder LLM(gpt2 / qwen2 / llama / mistral / gemma*)和 ViT / DeiT;CNN 用 import-torch。",
                      "HuggingFace config.json -> Aivado layer table (reads only the architecture fields of config.json; no weights, "
                      "no network). Supports decoder LLMs (gpt2 / qwen2 / llama / mistral / gemma*) and ViT / DeiT; for CNNs use import-torch."),
        epilog=T("例:python aivado.py import-hf models/hf_configs/qwen2_0p5b.json -o my_qwen.json\n"
                 "    然后:python aivado.py dse my_qwen.json --brief",
                 "example: python aivado.py import-hf models/hf_configs/qwen2_0p5b.json -o my_qwen.json\n"
                 "         then: python aivado.py dse my_qwen.json --brief"),
        formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("model", help=T("HF checkpoint 目录(里面有 config.json),或 config.json 的路径,或 models/hf_configs/ 里的名字",
                                    "HF checkpoint directory (containing config.json), a config.json path, or a name from models/hf_configs/"))
    ap.add_argument("-o", "--out", help=T("层表写到哪个文件(不给就印到标准输出)。已有同名文件时要加 --force",
                                          "where to write the layer table (default: stdout). Add --force to replace an existing file"))
    ap.add_argument("--token", type=int, default=64,
                    help=T("LLM 的序列长度(默认 64,范围 1 ~ %d;ViT 由图像和 patch 大小算出,不看这个)",
                           "sequence length for LLMs (default 64, range 1-%d; ViT derives it from image / patch size)") % TOKEN_MAX)
    ap.add_argument("--no-head", action="store_true", help=T("不出 lm_head 那一层(早先手写的层表没有它)",
                                                             "omit the lm_head layer (older hand-written tables do not have it)"))
    ap.add_argument("--force", action="store_true", help=T("-o 指的文件已经存在时覆盖它", "replace the -o file if it already exists"))
    a = ap.parse_args()
    if not 1 <= a.token <= TOKEN_MAX:
        ap.error(T("--token 要在 1 ~ %d 之间(收到 %d)", "--token must be between 1 and %d (got %d)") % (TOKEN_MAX, a.token))
    p = a.model
    if not os.path.exists(p):                                         # 只给名字:到 models/hf_configs/ 里找
        hit, _ = aio.resolve_named(p, "hf_configs")
        p = hit or p
    if os.path.isdir(p):
        if not os.path.isfile(os.path.join(p, "config.json")):
            inside = sorted(f for f in os.listdir(p) if f.endswith(".json"))[:12]
            sys.stderr.write(T("import-hf: 目录 %r 里没有 config.json(checkpoint 目录应当有)。里面的 .json:%s\n",
                               "import-hf: directory %r has no config.json (a checkpoint directory should). .json files inside: %s\n")
                             % (a.model, ", ".join(inside) or T("(没有)", "(none)")))
            sys.exit(1)
        p = os.path.join(p, "config.json")
    cfg = _load_spec(p, "HF config")
    if isinstance(cfg.get("text_config"), dict):                      # multimodal wrapper (e.g. gemma3 vision+text)
        cfg = cfg["text_config"]
    if a.out:
        #   输出位置先查(-o 指向已有的目录 / 不存在的盘 / 不可写的位置,一两行说明);已有同名文件要 --force 才覆盖,
        #     免得重跑一遍把改过的层表盖掉。
        try:
            outp = aio.ensure_out_file(a.out, T("-o 的输出文件", "the -o output file"))
        except aio.UserError as e:
            sys.stderr.write("import-hf: " + e.message + "\n")
            sys.exit(e.code)
        if os.path.exists(outp) and not a.force:
            sys.stderr.write(T("import-hf: %r 已经存在。换一个文件名,或者加 --force 覆盖它。\n",
                               "import-hf: %r already exists. Pick another file name, or add --force to replace it.\n") % a.out)
            sys.exit(1)
    spec = convert(cfg, token=a.token, head=not a.no_head)
    out = json.dumps(spec, ensure_ascii=False, indent=1)
    if a.out:
        io.open(outp, "w", encoding="utf-8").write(out + "\n")
        print(T("import-hf: %d 层 -> %s", "import-hf: %d layers -> %s") % (len(spec["layers"]), a.out))
        print(T("下一步:python aivado.py dse %s --brief      (选硬件、估延迟)", "next: python aivado.py dse %s --brief      (pick the hardware, estimate the latency)") % a.out)
    else:
        print(out)


if __name__ == "__main__":
    main()
