#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""new_model.py —— 自己的模型 -> `aivado deploy` 要的那几样东西(权重包、固件、部署清单),一条命令。

    python aivado.py new qwen2 <HF checkpoint 目录> --name <名字> [--out 目录] [--dry-run] [--force]
    python aivado.py new cnn <固件规格.json> --weights <权重.npz> --name <名字> [--out 目录] [--dry-run] [--force]

支持两族(都是板上验过的那一套固件 / bit,换的只是权重):
  qwen2  HuggingFace 的 Qwen2 / Qwen2.5 checkpoint 目录(config.json + model.safetensors)。
         先查配置:架构是 Qwen2ForCausalLM、形状在交付固件 acc_qwen.c 的缓冲区安排之内、FP16 权重包放得进
         RISC-V 的 1 GiB PS-DDR 权重窗口 —— 不合就拒绝并说原因。然后:
           models/pack_qwen.py(TS_INT4=0,和交付的 qwen_hw.bin 同一种 FP16 格式)-> 权重包 + 布局 json
           models/gen_qwen_layout.py -> sdk/baremetal/examples/qwen_layout_<名字>.h
           build_qwen.sh(WSL,默认编译选项 + -DQWEN_LAYOUT=qwen_layout_<名字>.h)-> build/acc_qwen_<名字>.bin
           models/deploy/<名字>.json(照 qwen05b.json 写,verified = false,golden 待上板记录)
  cnn    固件规格(models/fw_specs/ 的格式,family = cnn_classifier,即 ResNet 式的 stem + 残差块 + GAP + FC)
         + INT8 权重 .npz(格式见 models/pack_cnn_classifier.py --help):
           models/pack_cnn_classifier.py -> 权重包(里面带着电脑上算出来的 golden,固件上板自己比)
           models/gen_model.py --name <名字> -> sdk/baremetal/examples/acc_gen_<名字>.c
           build_qwen.sh(WSL,规格里 build 字段的编译选项)-> build/acc_gen_<名字>.bin
           models/deploy/<名字>.json(照 resnet20.json 写,bit 取 vgg16_t32_int8.json 那颗 32×32:是纯 PS 平台的 zcu102_cnn_pso_p32.bit)

别的族不收:说明支持哪几族,以及手工那条路(import-hf -> dse -> generate -> build,清单照 models/deploy/ 写)。
--dry-run:只做检查(读 config 和 safetensors 的头,不读权重),把每一步的命令打出来,不写任何文件。

它不碰板子:烧 bit、第一次灌权重、上板跑都还是 prepare / deploy 那两步,做完会把命令打出来。
退出码:0 = 做完(或 dry-run 检查通过);1 = 检查不过 / 某一步失败;2 = 用法错。
"""
import argparse
import hashlib
import io
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WIN = os.name == "nt"
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "models"))
from aivado_i18n import T  # noqa: E402  中英输出(默认中文;AIVADO_LANG=en 出英文)

_HELP_EN = """new_model.py -- your own model -> the things `aivado deploy` needs (weight blob, firmware, deployment
manifest), in one command.

    python aivado.py new qwen2 <HF checkpoint dir> --name <name> [--out dir] [--dry-run] [--force]
    python aivado.py new cnn <firmware spec.json> --weights <weights.npz> --name <name> [--out dir] [--dry-run] [--force]

Two families (both use the firmware / bit that were verified on the board; only the weights change):
  qwen2  a HuggingFace Qwen2 / Qwen2.5 checkpoint directory (config.json + model.safetensors).
         The config is checked first: architecture Qwen2ForCausalLM, shapes within the buffer plan of the shipped
         firmware acc_qwen.c, and the FP16 weight blob must fit the RISC-V 1 GiB PS-DDR weight window -- otherwise
         it refuses and says why. Then:
           models/pack_qwen.py (TS_INT4=0, the same FP16 format as the shipped qwen_hw.bin) -> blob + layout json
           models/gen_qwen_layout.py -> sdk/baremetal/examples/qwen_layout_<name>.h
           build_qwen.sh (WSL, default build options + -DQWEN_LAYOUT=qwen_layout_<name>.h) -> build/acc_qwen_<name>.bin
           models/deploy/<name>.json (modelled on qwen05b.json, verified = false, golden to be recorded on the board)
  cnn    a firmware spec (models/fw_specs/ format, family = cnn_classifier: ResNet-style stem + residual blocks + GAP + FC)
         + INT8 weights .npz (format: models/pack_cnn_classifier.py --help):
           models/pack_cnn_classifier.py -> weight blob (carries the golden computed on the PC; the firmware checks it on the board)
           models/gen_model.py --name <name> -> sdk/baremetal/examples/acc_gen_<name>.c
           build_qwen.sh (WSL, build options from the spec's "build" field) -> build/acc_gen_<name>.bin
           models/deploy/<name>.json (modelled on resnet20.json; the bit is the 32x32 one of vgg16_t32_int8.json, the pure-PS zcu102_cnn_pso_p32.bit)

Other families are refused, with the list of supported ones and the manual path (import-hf -> dse -> generate ->
build, manifest written by hand after models/deploy/).
--dry-run: only the checks (reads config and the safetensors header, not the weights), prints every step's command,
writes no file.

It does not touch the board: programming the bit, the first weight load and the board run are still the prepare /
deploy steps; their commands are printed at the end.
Exit code: 0 = done (or dry-run checks passed); 1 = a check or a step failed; 2 = usage error.
"""

FAMILIES = ("qwen2", "cnn")
DEPLOY = os.path.join(ROOT, "models", "deploy")
EXAMPLES = os.path.join(ROOT, "sdk", "baremetal", "examples")
BUILD = os.path.join(ROOT, "sdk", "baremetal", "build")
BUILD_SH = os.path.join(ROOT, "sdk", "baremetal", "build_qwen.sh")

# ---- qwen2:交付固件 acc_qwen.c(build_qwen.sh 默认选项)能装下的形状 ----
WT_WINDOW = 1 << 30          # RISC-V 权重窗口 0xC0000000..0xFFFFFFFF(超出的部分读回来是别的东西,见 pack_qwen.py 的 embed 注释)
TMAX = 64                    # acc_qwen.c 默认 TMAX(序列上限),激活缓冲按它定尺
SLOT = 1 << 20               # acc_qwen.c 的 A_STRIDE:每块激活缓冲 1 MiB
PROMPT_IDS = (785, 6722, 315, 9625, 374)   # acc_qwen.c 里写死的提示词 "The capital of France is"(Qwen2 词表的编号)


def _rel(p):
    """仓库里的路径写成相对仓库根的 / 路径(清单里都这么写);仓库外的写绝对路径。"""
    a = os.path.abspath(p)
    r = os.path.relpath(a, ROOT)
    if r.startswith(".."):
        return a.replace("\\", "/")
    return r.replace("\\", "/")


def _wsl(p):
    r"""Windows 路径 -> WSL 路径(C:\x -> /mnt/c/x)。和 doctor._wsl_root 一样手算,不用 wslpath(它吃反斜杠)。"""
    a = os.path.abspath(p)
    return "/mnt/" + a[0].lower() + a[2:].replace("\\", "/") if WIN else a


def _md5(p):
    h = hashlib.md5()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def _sum32(p):
    """和 fpga/zcu102_psddr/board/blob_sum.py 同一个和(板上 SD 拷贝程序算的也是它)。"""
    t = 0
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            t = (t + sum(b)) & 0xFFFFFFFF
    return "%08x" % t


def _tracked():
    try:
        r = subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True, text=True, encoding="utf-8")
        return set(r.stdout.split("\n")) if r.returncode == 0 else None
    except OSError:
        return None


def _manifest_files(skip=None):
    """现有清单引用的文件 -> 清单名(新模型的产物不许落在别人的文件上)。"""
    out = {}
    for f in sorted(os.listdir(DEPLOY)):
        if not f.endswith(".json") or f == skip:
            continue
        try:
            m = json.load(io.open(os.path.join(DEPLOY, f), encoding="utf-8-sig"))
        except ValueError:
            continue
        for p in [m.get("prog"), m.get("bit")] + [ld.get("file") for ld in m.get("loads", [])]:
            if p:
                out[os.path.normcase(os.path.abspath(os.path.join(ROOT, p)))] = f
    return out


def _default_defs():
    """build_qwen.sh 自己的默认编译选项(从脚本里读,不在这里抄第二份)。"""
    txt = io.open(BUILD_SH, encoding="utf-8").read()
    m = re.search(r"^DEFS=\$\{2:-(.*)\}\s*$", txt, re.M)
    if not m:
        raise RuntimeError(T("build_qwen.sh 里找不到 DEFS=${2:-...} 那一行", "cannot find the DEFS=${2:-...} line in build_qwen.sh"))
    return m.group(1).strip()


class Step:
    """一步:要跑的命令(给人看的写法 + 真正的 argv)。"""

    def __init__(self, title, shown, argv=None, env=None, fn=None, wsl=False):
        self.title, self.shown, self.argv, self.env, self.fn, self.wsl = title, shown, argv, env, fn, wsl


def _run(step):
    print("  $ " + step.shown + (T("   (在 WSL 里)", "   (in WSL)") if step.wsl and WIN else ""), flush=True)
    if step.fn:
        return step.fn()
    env = dict(os.environ)
    env.update(step.env or {})
    try:
        r = subprocess.run(step.argv, cwd=ROOT, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace")
    except OSError as e:                      # 多半是 Windows 上没有 wsl
        print(T("  ★起不来 %s:%s。这台机器缺哪件工具:python aivado.py doctor", "  ★cannot start %s: %s. Which tool is missing: python aivado.py doctor")
              % (step.argv[0], e), file=sys.stderr)
        raise SystemExit(1)
    out = (r.stdout or "") + (r.stderr or "")
    for ln in out.strip().splitlines()[-12:]:
        print("    | " + ln)
    if r.returncode != 0:
        if "缺 RISC-V 工具链" in out:
            print(T("  ★这台机器(WSL 里)没有 RISC-V 裸机工具链。装法见上面;装好后重跑同一条 aivado new。",
                    "  ★no bare-metal RISC-V toolchain on this machine (in WSL). Install it as shown above, then re-run the same aivado new."))
        raise SystemExit(T("  ★这一步失败(退出码 %d),后面的没有做。", "  ★this step failed (exit code %d); the later steps were not run.") % r.returncode)
    return out


def _build_step(src, defs, out_name):
    """固件:build_qwen.sh <源> '<defs>' <产物名>。Windows 上走 `wsl -e`(不经 shell,参数原样到 bash)。"""
    tail = [out_name] if out_name != src else []
    shown = "bash sdk/baremetal/build_qwen.sh %s '%s'%s" % (src, defs, "".join(" " + t for t in tail))
    if WIN:
        distro = os.environ.get("AIVADO_WSL_DISTRO")
        argv = ["wsl"] + (["-d", distro] if distro else []) + ["-e", "bash", _wsl(BUILD_SH), src, defs] + tail
    else:
        argv = ["bash", BUILD_SH, src, defs] + tail
    return Step(T("编固件", "build the firmware"), shown, argv, wsl=True)


# ================================ qwen2 ================================
def _c16(x):
    return (x + 15) // 16 * 16


def _pad4k(n):
    return (n + 4095) & ~4095


def qwen_fp16_blob_bytes(NE, NL, NH, NKV, FF, VOCAB, MAXTOK=256):
    """pack_qwen.py(TS_INT4=0)会写出多少字节:逐段照它的顺序算,每段 4 KB 对齐。"""
    HD = NE // NH
    KVD = NKV * HD

    def f2w(chin, chout):                      # reshape_f2w:chin / chout 各补到 16 的倍数,FP16
        return _c16(chin) * _c16(chout) * 2
    segs = [MAXTOK * HD * 2, MAXTOK * HD * 2, 65536 * 2]            # rope cos / sin, SiLU 表
    for _ in range(NL):
        segs += [NE * 2, f2w(NE + 1, NE), f2w(NE + 1, KVD), f2w(NE + 1, KVD), f2w(NE, NE),   # ln1, q/k/v(折进 bias 行), o
                 NE * 2, f2w(NE, FF), f2w(NE, FF), f2w(FF, NE)]                           # ln2, gate, up, down
    segs += [NE * 2, f2w(NE, VOCAB)]                                  # lnf, lm_head(= embed 转置,FP16 固件从它查词向量)
    return sum(_pad4k(s) for s in segs)


def qwen_check(src):
    """-> (问题列表, 提醒列表, 信息 dict)。只读 config.json 和 safetensors 的头。"""
    errs, warns = [], []
    d = src if os.path.isdir(src) else os.path.dirname(os.path.abspath(src))
    cfgp, stp = os.path.join(d, "config.json"), os.path.join(d, "model.safetensors")
    info = {"dir": d, "config": cfgp, "safetensors": stp}
    if not os.path.isfile(cfgp):
        return [T("%s 里没有 config.json(要的是 HuggingFace checkpoint 目录)", "no config.json in %s (an HF checkpoint directory is expected)") % d], warns, info
    if not os.path.isfile(stp):
        if os.path.isfile(os.path.join(d, "model.safetensors.index.json")):
            errs.append(T("权重分成了几个 safetensors 文件:pack_qwen.py 只读单个 model.safetensors。"
                          "放得进 1 GiB 窗口的模型(FP16 约 5 亿参数以内)一般都是单个文件发布的。",
                          "the weights are sharded over several safetensors files: pack_qwen.py reads a single model.safetensors. "
                          "Models that fit the 1 GiB window (about 0.5 B parameters in FP16) normally ship as one file."))
        else:
            errs.append(T("%s 里没有 model.safetensors(.bin 的 PyTorch 权重先用 transformers 转成 safetensors)",
                          "no model.safetensors in %s (convert .bin PyTorch weights to safetensors with transformers first)") % d)
        return errs, warns, info
    import aivado_io
    try:
        c = aivado_io.read_json(cfgp, "config.json")
    except aivado_io.UserError as e:
        return [e.message], warns, info
    arch = c.get("architectures") or []
    if "Qwen2ForCausalLM" not in arch or c.get("model_type") not in (None, "qwen2"):
        errs.append(T("架构是 %s(model_type=%r),这一族只收 Qwen2ForCausalLM(Qwen2 / Qwen2.5)。"
                      "Qwen3 / Llama 等结构不同(q/k norm、无 qkv bias ……),交付固件算不了。",
                      "architecture is %s (model_type=%r); this family only takes Qwen2ForCausalLM (Qwen2 / Qwen2.5). "
                      "Qwen3 / Llama etc. differ (q/k norm, no qkv bias ...) and the shipped firmware cannot run them.")
                    % (arch or "?", c.get("model_type")))
        return errs, warns, info
    try:
        NE, NL, NH = c["hidden_size"], c["num_hidden_layers"], c["num_attention_heads"]
        NKV, FF, VOCAB = c.get("num_key_value_heads", NH), c["intermediate_size"], c["vocab_size"]
    except KeyError as e:
        return [T("config.json 缺字段 %s", "config.json lacks %s") % e], warns, info
    HD = NE // NH if NH else 0
    KVD = NKV * HD
    info.update(NE=NE, NL=NL, NH=NH, NKV=NKV, HD=HD, FF=FF, VOCAB=VOCAB)
    # ---- 交付固件的写死之处(sdk/baremetal/examples/acc_qwen.c,build_qwen.sh 默认选项)----
    if not NH or NE % NH or c.get("head_dim", HD) != HD:
        errs.append(T("每头宽度 hidden_size / num_attention_heads 不是整数(或 config 另写了 head_dim)",
                      "head width hidden_size / num_attention_heads is not an integer (or config sets a different head_dim)"))
    elif HD != 64:
        errs.append(T("每头宽度是 %d:固件把注意力缩放 1/√64 = 2^-3 当作指数移位折进 K(acc_qwen.c 的 h_scale8),只对 64 成立",
                      "head width is %d: the firmware folds the attention scale 1/sqrt(64) = 2^-3 into K as an exponent "
                      "shift (h_scale8 in acc_qwen.c), which only holds for 64") % HD)
    if not NKV or NH % NKV:
        errs.append(T("num_attention_heads(%d)不是 num_key_value_heads(%d)的整数倍", "num_attention_heads (%d) is not a multiple of num_key_value_heads (%d)") % (NH, NKV))
    if NE % 128:
        errs.append(T("hidden_size = %d 不是 128 的倍数:硬件 RMSNorm 的突发数按 (D/4)>>5 算(acc_qwen.c 的 hw_rmsnorm)",
                      "hidden_size = %d is not a multiple of 128: the hardware RMSNorm burst count is (D/4)>>5 (hw_rmsnorm in acc_qwen.c)") % NE)
    if NE > 4096:
        errs.append(T("hidden_size = %d > 4096:RoPE 广播表 [TMAX=64, D] 每张只留了 512 KB(acc_qwen.c 的 RTAB_*)",
                      "hidden_size = %d > 4096: each RoPE broadcast table [TMAX=64, D] has 512 KB (RTAB_* in acc_qwen.c)") % NE)
    if FF % 16 or TMAX * FF * 2 > SLOT:
        errs.append(T("intermediate_size = %d:要是 16 的倍数且 ≤ 8192 —— gate / up 激活 [TMAX=64, FFN] FP16 各占一块 1 MiB 的缓冲(acc_qwen.c 的 A_STRIDE)",
                      "intermediate_size = %d: must be a multiple of 16 and <= 8192 -- the gate / up activations [TMAX=64, FFN] FP16 "
                      "each get one 1 MiB buffer (A_STRIDE in acc_qwen.c)") % FF)
    if _c16(VOCAB) * 2 > SLOT:
        errs.append(T("vocab_size = %d:logits [1, VOCAB] FP16 要放进 1 MiB 的缓冲(≤ 524288)", "vocab_size = %d: logits [1, VOCAB] FP16 must fit a 1 MiB buffer (<= 524288)") % VOCAB)
    if NL * 256 * KVD > 0x400000:
        errs.append(T("KV 缓存 %d 层 × %d 宽 放不进 0x88000000..0x88400000(acc_qwen.c 的 KV_BASE 到 RTAB_COS)",
                      "the KV cache, %d layers x width %d, does not fit 0x88000000..0x88400000 (KV_BASE to RTAB_COS in acc_qwen.c)") % (NL, KVD))
    if (2 * NL + 1) * 4 * NE > 0x87000000 - 0x86400000:
        errs.append(T("RMSNorm 参数暂存 (2×%d+1) 份 × %d 宽 放不进 0x86400000..0x87000000", "RMSNorm parameter scratch (2x%d+1) x width %d does not fit 0x86400000..0x87000000") % (NL, NE))
    if c.get("hidden_act", "silu") != "silu":
        errs.append(T("hidden_act = %r:固件的 SwiGLU 用的是 SiLU 表", "hidden_act = %r: the firmware's SwiGLU uses a SiLU table") % c.get("hidden_act"))
    if c.get("rope_scaling"):
        errs.append(T("rope_scaling = %r:固件只做普通 RoPE(cos/sin 表按 rope_theta 算)", "rope_scaling = %r: the firmware only does plain RoPE (cos/sin tables from rope_theta)") % (c["rope_scaling"],))
    if c.get("use_sliding_window"):
        errs.append(T("use_sliding_window = true:固件只做全注意力", "use_sliding_window = true: the firmware only does full attention"))
    if not isinstance(c.get("eos_token_id"), int):
        errs.append(T("eos_token_id = %r:固件只认一个结束符编号(EOS_ID)", "eos_token_id = %r: the firmware takes a single end token id (EOS_ID)") % (c.get("eos_token_id"),))
    if not c.get("tie_word_embeddings", False):
        errs.append(T("tie_word_embeddings 不是 true:FP16 固件不单存词向量表,而是从 lm_head 的权重里查(acc_qwen.c 的 token_embed),"
                      "两者不是同一个矩阵时就查错了",
                      "tie_word_embeddings is not true: the FP16 firmware stores no separate embedding table and looks token "
                      "vectors up in the lm_head weights (token_embed in acc_qwen.c), which is wrong when the two differ"))
    if VOCAB <= max(PROMPT_IDS):
        errs.append(T("vocab_size = %d:固件里写死的提示词编号 %s 超出词表", "vocab_size = %d: the prompt ids hard-coded in the firmware %s are outside the vocabulary") % (VOCAB, PROMPT_IDS))
    # ---- safetensors 的头:张量都在、形状对、数据类型 pack_qwen.py 读得了 ----
    from st_load import SafeTensors
    st = SafeTensors(stp)
    hdr = {n: st.info(n) for n in st.names()}
    want = {"model.embed_tokens.weight": (VOCAB, NE), "model.norm.weight": (NE,)}
    for l in range(NL):
        p = "model.layers.%d." % l
        want.update({p + "input_layernorm.weight": (NE,), p + "post_attention_layernorm.weight": (NE,),
                     p + "self_attn.q_proj.weight": (NE, NE), p + "self_attn.q_proj.bias": (NE,),
                     p + "self_attn.k_proj.weight": (KVD, NE), p + "self_attn.k_proj.bias": (KVD,),
                     p + "self_attn.v_proj.weight": (KVD, NE), p + "self_attn.v_proj.bias": (KVD,),
                     p + "self_attn.o_proj.weight": (NE, NE), p + "mlp.gate_proj.weight": (FF, NE),
                     p + "mlp.up_proj.weight": (FF, NE), p + "mlp.down_proj.weight": (NE, FF)})
    miss = [n for n in want if n not in hdr]
    bad = ["%s %s≠%s" % (n, hdr[n][1], want[n]) for n in want if n in hdr and tuple(hdr[n][1]) != want[n]]
    dts = sorted({hdr[n][0] for n in want if n in hdr} - {"BF16", "F16", "F32"})
    if miss:
        errs.append(T("safetensors 里缺 %d 个张量,比如 %s", "the safetensors file lacks %d tensors, e.g. %s") % (len(miss), ", ".join(miss[:3])))
    if bad:
        errs.append(T("张量形状和 config 对不上:%s", "tensor shapes disagree with config: %s") % "; ".join(bad[:3]))
    if dts:
        errs.append(T("数据类型 %s:pack_qwen.py 只读 BF16 / F16 / F32", "dtype %s: pack_qwen.py reads BF16 / F16 / F32 only") % ", ".join(dts))
    if "lm_head.weight" in hdr and c.get("tie_word_embeddings", False):
        warns.append(T("有单独的 lm_head.weight 但 config 说 tie_word_embeddings = true:按 config,用 embed_tokens",
                       "there is a separate lm_head.weight but config says tie_word_embeddings = true: following config, embed_tokens is used"))
    info["dtype"] = ", ".join(sorted({hdr[n][0] for n in want if n in hdr}))
    # ---- 1 GiB 窗口(维度都是正整数就算,和别的问题一起报)----
    if all(isinstance(v, int) and v > 0 for v in (NE, NL, NH, NKV, FF, VOCAB)) and NE % NH == 0:
        nb = qwen_fp16_blob_bytes(NE, NL, NH, NKV, FF, VOCAB)
        info["blob_bytes"] = nb
        if nb > WT_WINDOW:
            errs.append(T("FP16 权重包要 %s 字节(%.2f GiB),超过 RISC-V 的 1 GiB PS-DDR 权重窗口(0xC0000000 起):"
                          "窗口外的部分固件读不到(读回来是别的东西,logits 会错)。这个板子 + 这套固件装不下这个模型。",
                          "the FP16 weight blob needs %s bytes (%.2f GiB), more than the RISC-V 1 GiB PS-DDR weight window "
                          "(from 0xC0000000): the firmware cannot read past the window (it reads something else, the logits go wrong). "
                          "This board + firmware cannot hold the model.") % (format(nb, ","), nb / float(1 << 30)))
    # ---- 提醒(不挡)----
    tc = os.path.join(d, "tokenizer_config.json")
    try:
        tcls = aivado_io.read_json(tc, "tokenizer_config.json").get("tokenizer_class", "") if os.path.isfile(tc) else ""
    except aivado_io.UserError as e:
        warns.append(e.message.split("\n")[0])
        tcls = ""
    if not tcls.startswith("Qwen2Tokenizer"):
        warns.append(T("分词器不是 Qwen2Tokenizer(%s):固件里写死的提示词编号 %s 是 Qwen2 词表里的 \"The capital of France is\","
                       "换了分词器它就是另一句话",
                       "the tokenizer is not Qwen2Tokenizer (%s): the prompt ids hard-coded in the firmware %s are \"The capital of "
                       "France is\" in the Qwen2 vocabulary; with another tokenizer they mean something else")
                     % (tcls or T("没有 tokenizer_config.json", "no tokenizer_config.json"), PROMPT_IDS))
    return errs, warns, info


def qwen_plan(a, info):
    name = a.name
    out_dir = a.out or os.path.join(ROOT, "models")
    blob = os.path.join(out_dir, "%s_hw.bin" % name)
    lay_json = blob[:-4] + "_layout.json"                         # pack_qwen.py 自己这么命名
    hdr = os.path.join(EXAMPLES, "qwen_layout_%s.h" % name)
    fw = "acc_qwen_%s" % name
    defs = _default_defs() + " -DQWEN_LAYOUT=qwen_layout_%s.h" % name
    env = {"TS_INT4": "0", "TS_TOUT": "16", "MAX_TOKEN": "256", "INT4_G": "128", "TS_ALIGN4K": "1"}   # 交付那份的打包参数,不吃用户环境里的残留
    pack = os.path.join(ROOT, "models", "pack_qwen.py")
    steps = [
        Step(T("打包权重(FP16,和交付的 qwen_hw.bin 同一格式;约 1 GB,几分钟)", "pack the weights (FP16, same format as the shipped qwen_hw.bin; ~1 GB, a few minutes)"),
             "TS_INT4=0 python models/pack_qwen.py %s %s %s" % (_rel(info["safetensors"]), _rel(blob), _rel(info["config"])),
             [sys.executable, pack, info["safetensors"], blob, info["config"]], env=env),
        Step(T("核对权重包大小", "check the blob size"), T("(核对:实际大小 == 预计 %s 字节,≤ 1 GiB)", "(check: actual size == predicted %s bytes, <= 1 GiB)")
             % format(info["blob_bytes"], ","), fn=lambda: _check_size(blob, info["blob_bytes"])),
        Step(T("生成布局头文件", "generate the layout header"),
             "python models/gen_qwen_layout.py %s -o %s" % (_rel(lay_json), _rel(hdr)),
             [sys.executable, os.path.join(ROOT, "models", "gen_qwen_layout.py"), lay_json, "-o", hdr]),
        _build_step("acc_qwen", defs, fw),
    ]
    outs = [blob, lay_json, hdr, os.path.join(BUILD, fw + ".bin")]
    return steps, outs, {"blob": blob, "fw": fw, "defs": defs, "pack_env": env}


def _check_size(blob, want):
    n = os.path.getsize(blob)
    if n != want or n > WT_WINDOW:
        raise SystemExit(T("  ★权重包 %s 字节,预计 %s 字节%s", "  ★the blob has %s bytes, predicted %s%s")
                         % (format(n, ","), format(want, ","), T(",超过 1 GiB 窗口", ", over the 1 GiB window") if n > WT_WINDOW else ""))
    print(T("    权重包 %s 字节 = 预计值,窗口还剩 %.1f MB", "    blob %s bytes = predicted, %.1f MB left in the window") % (format(n, ","), (WT_WINDOW - n) / 1e6))


def qwen_manifest(a, info, plan, fw_md5, toolchain):
    tpl = json.load(io.open(os.path.join(DEPLOY, "qwen05b.json"), encoding="utf-8-sig"))
    blob = _rel(plan["blob"])
    m = {"name": a.name}
    for k in ("port", "baud", "bit", "bit_build"):          # 同一颗 bit(交付的 LLM bit)
        m[k] = tpl[k]
    m["prog"] = "sdk/baremetal/build/%s.bin" % plan["fw"]
    for k in ("go", "until", "cap_sec", "selftest"):
        m[k] = tpl[k]
    ld = dict(tpl["loads"][0])
    ld["file"] = blob
    m["loads"] = [ld]
    sz = os.path.getsize(plan["blob"])
    s32 = _sum32(plan["blob"])
    m["first_time"] = T(
        "权重(%s,%.0f MB)要先灌进 PS-DDR,之后跨 bit / 固件一直在,以后 deploy 都加 --skip-weights。两条路(都顺带烧 bit):"
        "① SD 卡(约 2 分钟):把 %s 复制到 SD 卡上、文件名用 qwen_hw.bin(拷贝程序按文件本身的长度读),再 "
        "`AIVADO_BLOB_SUM32=%s AIVADO_BLOB_BYTES=%d xsct fpga/zcu102_psddr/board/load_sd_any.tcl qwen`(核对的是本包的 sum32 和大小);"
        "② JTAG(约 78 分钟,不用 SD 卡):`AIVADO_BLOB=%s xsct fpga/zcu102_psddr/board/load_jtag_any.tcl qwen`(从这个文件本身取 4 个字回读比对)。"
        "sum32 可以复算:python fpga/zcu102_psddr/board/blob_sum.py %s。也可以不加 --skip-weights 让 deploy 走串口灌(1 Mbaud 下约 %.1f 小时)。"
        % (blob, sz / 1048576.0, blob, s32, sz, blob, blob, sz / 100e3 / 3600),
        "The weights (%s, %.0f MB) must be loaded into PS-DDR first; they persist across bit / firmware swaps, so deploy "
        "with --skip-weights afterwards. Two ways (both also program the bit): (1) SD card (~2 min): copy %s onto the SD card "
        "under the name qwen_hw.bin (the copier reads the file's own length), then "
        "`AIVADO_BLOB_SUM32=%s AIVADO_BLOB_BYTES=%d xsct fpga/zcu102_psddr/board/load_sd_any.tcl qwen` (checks this blob's "
        "sum32 and size); (2) JTAG (~78 min, no SD card): `AIVADO_BLOB=%s xsct fpga/zcu102_psddr/board/load_jtag_any.tcl qwen` "
        "(reads back 4 words and compares them with this file). Recompute the sum32 with "
        "python fpga/zcu102_psddr/board/blob_sum.py %s. Without --skip-weights deploy loads it over the serial port "
        "instead (~%.1f h at 1 Mbaud)." % (blob, sz / 1048576.0, blob, s32, sz, blob, blob, sz / 100e3 / 3600))
    m["golden"] = T("还没有记录 —— 上板跑一次并记下来(固件打印提示词 \"The capital of France is\" 之后贪心生成的 8 个 token 编号)",
                    "not yet recorded -- run on the board and record (the firmware prints the 8 greedy token ids after the prompt \"The capital of France is\")")
    m["firmware_build"] = "bash sdk/baremetal/build_qwen.sh acc_qwen '%s' %s   (%s)" % (
        plan["defs"], plan["fw"], T("WSL 里编;要先有 sdk/baremetal/examples/qwen_layout_%s.h(aivado new 生成)",
                                    "build in WSL; needs sdk/baremetal/examples/qwen_layout_%s.h (made by aivado new)") % a.name)
    m["firmware_md5"] = fw_md5
    m["firmware_md5_note"] = T("用 firmware_build 那条命令编出来的值(aivado new,%s)。源码就是交付的 acc_qwen.c,只换了布局头文件。没有上板验证过。",
                               "the value the firmware_build command produced (aivado new, %s). The source is the shipped acc_qwen.c with "
                               "another layout header. Not verified on the board.") % toolchain
    m["bit_program"] = T("AIVADO_BLOB=%s xsct fpga/zcu102_psddr/board/load_jtag_any.tcl qwen   (灌本模型的权重 + 烧 bit;SD 卡那条更快,见 first_time)" % blob,
                         "AIVADO_BLOB=%s xsct fpga/zcu102_psddr/board/load_jtag_any.tcl qwen   (loads this model's weights + programs the bit; the SD-card way is faster, see first_time)" % blob)
    m["blob_build"] = "TS_INT4=0 python models/pack_qwen.py %s %s %s" % (_rel(info["safetensors"]), blob, _rel(info["config"]))
    m["blob_sum32"] = s32
    m["verified"] = False
    m["source"] = _rel(info["dir"])
    m["note"] = T("由 `aivado new qwen2` 生成:%d 层、D=%d、%d/%d 头、FFN=%d、词表 %d。固件、bit 与 qwen05b 相同(只换布局头文件)。"
                  "提示词固定在 acc_qwen.c 里(\"The capital of France is\",Qwen2 词表编号),固件开头的 banner 仍写 Qwen2.5-0.5B。",
                  "made by `aivado new qwen2`: %d layers, D=%d, %d/%d heads, FFN=%d, vocabulary %d. Same firmware source and bit as "
                  "qwen05b (only the layout header differs). The prompt is fixed in acc_qwen.c (\"The capital of France is\", Qwen2 "
                  "vocabulary ids); the firmware banner still says Qwen2.5-0.5B.") % (info["NL"], info["NE"], info["NH"], info["NKV"], info["FF"], info["VOCAB"])
    return m


# ================================ cnn ================================
def cnn_check(a):
    errs, warns, info = [], [], {"spec": os.path.abspath(a.source)}
    if not a.source.lower().endswith(".json") or not os.path.isfile(a.source):
        return [T("cnn 这一族的来源是一份固件规格 .json(models/fw_specs/ 的格式),没找到 %s",
                  "the source of the cnn family is a firmware spec .json (models/fw_specs/ format); not found: %s") % a.source], warns, info
    import aivado_io
    try:
        m = aivado_io.read_json(a.source, T("固件规格", "firmware spec"))
    except aivado_io.UserError as e:
        return [e.message], warns, info
    info["m"] = m
    fam = m.get("family")
    if fam is None and isinstance(m.get("layers"), list):
        return [T("%s 是一张层表(models/nets/ 的格式),这里要的是固件规格(models/fw_specs/ 的格式,有 family 字段)。"
                  "两种文件的区别见 docs/层表与固件规格-格式.md",
                  "%s is a layer table (models/nets/ format); a firmware spec is needed here (models/fw_specs/ format, with a family field). "
                  "The difference is explained in docs/层表与固件规格-格式.md (bilingual)") % a.source], warns, info
    if fam != "cnn_classifier":
        hint = {"cnn_vgg": "VGG", "cnn_mobilenet": "MobileNet", "transformer": "transformer"}.get(fam)
        errs.append(T("规格的 family 是 %r。这一族只收 cnn_classifier(stem + 残差块 + GAP + FC)%s",
                      "the spec's family is %r. This family only takes cnn_classifier (stem + residual blocks + GAP + FC)%s")
                    % (fam, T(":%s 的固件生成器有(models/gen_model.py),但权重打包还是逐模型的脚本(models/pack_*.py),没有按规格打包的",
                              ": the firmware generator exists for %s (models/gen_model.py), but its weight packing is still a per-model "
                              "script (models/pack_*.py), not driven by the spec") % hint if hint else ""))
        return errs, warns, info
    if not a.weights:
        return [T("cnn 要用 --weights <权重.npz> 给出 INT8 权重(格式:python models/pack_cnn_classifier.py --help)",
                  "cnn needs --weights <weights.npz> with the INT8 weights (format: python models/pack_cnn_classifier.py --help)")], warns, info
    if not os.path.isfile(a.weights):
        return [T("没有这个权重文件:%s", "no such weights file: %s") % a.weights], warns, info
    import numpy as np
    import check_config
    import pack_cnn_classifier as P
    try:
        errs += ["[%s] %s" % r for r in check_config.check_fw_spec(m)]
    except (KeyError, TypeError, IndexError) as e:
        errs.append(T("规格缺字段或字段的类型不对:%s(照 models/fw_specs/resnet20.json 的样子写)",
                      "the spec lacks a field or a field has the wrong type: %s (follow models/fw_specs/resnet20.json)") % e)
        return errs, warns, info
    try:
        wz = np.load(a.weights)
        if not hasattr(wz, "files"):                     # 读出来是单个数组(.npy),不是 .npz
            raise ValueError("not an npz archive")
    except Exception as e:                               # 空文件(EOFError)、不是 zip(BadZipFile / ValueError)、要 pickle 的(ValueError)……
        errs.append(T("%s 不是能读的 .npz 权重文件(%s: %s)。要的是 numpy.savez 存出来的文件,里面每个数组的名字和形状见 "
                      "python models/pack_cnn_classifier.py --help",
                      "%s is not a readable .npz weights file (%s: %s). It must be a file written by numpy.savez; array names and "
                      "shapes are listed by python models/pack_cnn_classifier.py --help") % (a.weights, type(e).__name__, e))
        return errs, warns, info
    try:
        errs += P.check_spec(m, wz)
    except KeyError as e:
        errs.append(T("规格缺字段 %s", "the spec lacks %s") % e)
    # 权重包放在 blob_base,不能压到裸机栈上(link.ld:栈顶 0x81FFFFF0;踩坑总账 §9.32)。权重包大小在打包前估一个上限
    try:
        base = int(m["hw"]["blob_base"], 16)
        if base < 0x81000000 or base >= 0x81F00000:
            errs.append(T("hw.blob_base = %s:生成的固件按 0x81000000 一带的地址用(低处是固件和激活缓冲,0x81F00000 以上留给栈)",
                          "hw.blob_base = %s: the generated firmware expects it around 0x81000000 (below are the firmware and the "
                          "activation buffers; above 0x81F00000 is the stack)") % m["hw"]["blob_base"])
        info["blob_base"] = base
    except (KeyError, ValueError):
        errs.append(T("规格的 hw.blob_base 不是十六进制地址", "the spec's hw.blob_base is not a hex address"))
    if not m.get("build"):
        warns.append(T("规格没有 build 字段:固件用 build_qwen.sh 的默认选项编(那是 Qwen 的选项,CNN 用不着但无害)",
                       "the spec has no build field: the firmware is built with build_qwen.sh's default options (those are Qwen's; harmless for a CNN)"))
    return errs, warns, info


def cnn_plan(a, info):
    name = a.name
    out_dir = a.out or os.path.join(ROOT, "models")
    blob = os.path.join(out_dir, "%s.bin" % name)
    fw = "acc_gen_%s" % name
    m = info["m"]
    defs = m.get("build") or _default_defs()
    steps = [
        Step(T("打包权重(并在电脑上跑一遍整数前向,golden 打进同一个包)", "pack the weights (and run the integer forward on the PC; the golden goes into the same blob)"),
             "python models/pack_cnn_classifier.py %s %s %s" % (_rel(a.source), _rel(a.weights), _rel(blob)),
             [sys.executable, os.path.join(ROOT, "models", "pack_cnn_classifier.py"), a.source, a.weights, blob]),
        Step(T("核对权重包没压到栈上", "check the blob does not reach the stack"), T("(核对:blob_base + 大小 ≤ 0x81F00000)", "(check: blob_base + size <= 0x81F00000)"),
             fn=lambda: _check_cnn_blob(blob, info["blob_base"])),
        Step(T("生成固件 .c(算子库 + 模型)", "generate the firmware .c (operator library + model)"),
             "python models/gen_model.py %s --name %s" % (_rel(a.source), name),
             [sys.executable, os.path.join(ROOT, "models", "gen_model.py"), a.source, "--name", name]),
        _build_step(fw, defs, fw),
    ]
    outs = [blob, os.path.join(EXAMPLES, fw + ".c"), os.path.join(BUILD, fw + ".bin")]
    return steps, outs, {"blob": blob, "fw": fw, "defs": defs}


def _check_cnn_blob(blob, base):
    n = os.path.getsize(blob)
    if base + n > 0x81F00000:
        raise SystemExit(T("  ★权重包 %s 字节,从 0x%08X 放到 0x%08X,压到了裸机栈(栈顶 0x81FFFFF0)",
                           "  ★the blob has %s bytes, 0x%08X..0x%08X, which reaches the bare-metal stack (top 0x81FFFFF0)") % (format(n, ","), base, base + n))
    print(T("    权重包 %s 字节,0x%08X..0x%08X", "    blob %s bytes, 0x%08X..0x%08X") % (format(n, ","), base, base + n))


def cnn_manifest(a, info, plan, fw_md5, toolchain, pack_out):
    tpl = json.load(io.open(os.path.join(DEPLOY, "resnet20.json"), encoding="utf-8-sig"))
    #   bit:生成的 cnn_classifier 固件 + R20B(Tout32、4 KB 对齐)权重包配 32×32 的 CNN bit
    #   (板验记录见 resnet20.json 的 note、docs/firmware-codegen.md)。这颗 bit 的建 / 烧命令取自 vgg16_t32_int8.json(2026-12-09 前叫 vgg16_t32.json;现在的 vgg16_t32.json 是 INT4 权重档那颗),
    #   即纯 PS 平台的 zcu102_cnn_pso_p32.bit(算子侧宏集相同;SoC 地址经 axi_router_psonly 原样映射进 PS-DDR,
    #   固件不用改,同一份交付固件六个 CNN 都板验过)。
    bt = json.load(io.open(os.path.join(DEPLOY, "vgg16_t32_int8.json"), encoding="utf-8-sig"))
    blob = _rel(plan["blob"])
    m = {"name": a.name, "port": tpl["port"], "baud": tpl["baud"], "bit": bt["bit"], "bit_build": bt["bit_build"],
         "prog": "sdk/baremetal/build/%s.bin" % plan["fw"]}
    for k in ("go", "until", "cap_sec", "selftest"):
        m[k] = tpl[k]
    m["loads"] = [{"tag": "blob", "file": blob, "addr": info["m"]["hw"]["blob_base"], "skippable": False}]
    g = re.search(r"host golden: acc=[0-9.]+% \((\d+)/(\d+)\)", pack_out or "")
    n = g.group(2) if g else "N"
    m["golden"] = T("resF byte-exact: PASS | hw==golden: %s/%s(golden 是打包时电脑上算的,在权重包里,固件逐张比对;accuracy %s/%s 是模型自己在这些图上的 top-1,不是正确性指标)",
                    "resF byte-exact: PASS | hw==golden: %s/%s (the golden was computed on the PC when packing and sits in the blob; the "
                    "firmware compares every image; accuracy %s/%s is the model's own top-1 on these images, not a correctness metric)") % (
        n, n, g.group(1) if g else "?", n)
    m["firmware_build"] = "bash sdk/baremetal/build_qwen.sh %s '%s'   (%s)" % (
        plan["fw"], plan["defs"], T("WSL 里编;sdk/baremetal/examples/%s.c 由 python models/gen_model.py %s --name %s 生成",
                                    "build in WSL; sdk/baremetal/examples/%s.c is made by python models/gen_model.py %s --name %s") % (plan["fw"], _rel(a.source), a.name))
    m["firmware_md5"] = fw_md5
    m["firmware_md5_note"] = T("用 firmware_build 那条命令编出来的值(aivado new,%s)。没有上板验证过。", "the value the firmware_build command produced (aivado new, %s). Not verified on the board.") % toolchain
    m["bit_program"] = bt["bit_program"]
    m["blob_build"] = "python models/pack_cnn_classifier.py %s %s %s" % (_rel(a.source), _rel(a.weights), blob)
    m["verified"] = False
    m["source"] = _rel(a.source)
    m["first_time"] = T("权重包 %.1f MB,deploy 每次走串口灌(几秒);CNN 什么也不留在 DDR 里。先烧一次 bit(bit_program);"
                        "固件跑完回装载器,之后可以接着 deploy,不用重烧。",
                        "the blob is %.1f MB and deploy loads it over the serial port every time (seconds); nothing persists in DDR for a CNN. "
                        "Program the bit once (bit_program); the firmware returns to the loader when it finishes, "
                        "so you can deploy again without reprogramming.") % (os.path.getsize(plan["blob"]) / 1048576.0)
    m["note"] = T("由 `aivado new cnn` 生成:规格 %s(%d 个残差块),固件 = gen_firmware.py 的 cnn_classifier 模板,权重包 = models/pack_cnn_classifier.py。",
                  "made by `aivado new cnn`: spec %s (%d residual blocks), firmware = gen_firmware.py's cnn_classifier template, "
                  "blob = models/pack_cnn_classifier.py.") % (_rel(a.source), len(info["m"]["blocks"]))
    return m


# ================================ 主流程 ================================
def _USAGE():
    """给用户看的帮助(文件头的 docstring 是实现说明,留给读代码的人)。"""
    return T("""用法:
  python aivado.py new qwen2 <HF checkpoint 目录> --name <名字> [--out 目录] [--dry-run] [--force]
  python aivado.py new cnn <固件规格.json> --weights <权重.npz> --name <名字> [--out 目录] [--dry-run] [--force]

把自己的权重变成上板要的三样东西:权重包、固件、部署清单。用的是板上验过的固件和 bit,换的只是权重。

  qwen2   HuggingFace 的 Qwen2 / Qwen2.5 checkpoint 目录(里面有 config.json 和 model.safetensors)。
          FP16 权重要放得进 1 GiB 的权重窗口(约 5 亿参数以内);别的架构(Qwen3、Llama …)会被拒绝并说明原因。
  cnn     一份固件规格(family = cnn_classifier:stem + 残差块 + 全局池化 + 全连接,样子见 models/fw_specs/resnet20.json)
          加上量化好的 INT8 权重 .npz(每个数组的名字和形状:python models/pack_cnn_classifier.py --help)。

  --name N      新模型的名字(字母、数字、下划线);清单写成 models/deploy/N.json,不能和交付的清单重名
  --weights F   (cnn)INT8 权重 .npz
  --out DIR     权重包放哪(默认 models/);固件和清单总是写进仓库(sdk/baremetal/、models/deploy/)
  --dry-run     只检查、把每一步要跑的命令打出来,不写任何文件 —— 先跑这个
  --force       同名的产物已经存在时覆盖

做完之后:python aivado.py prepare N(还差什么)→ 烧 bit → python aivado.py deploy N。它自己不碰板子。
别的网络(不属于这两族):走手工那条路,见 docs/从自己的模型到板上.md。
退出码:0 = 做完(或 dry-run 检查通过);1 = 检查不过 / 某一步失败;2 = 用法错。""",
             """usage:
  python aivado.py new qwen2 <HF checkpoint dir> --name <name> [--out dir] [--dry-run] [--force]
  python aivado.py new cnn <firmware-spec.json> --weights <weights.npz> --name <name> [--out dir] [--dry-run] [--force]

Turns your own weights into the three things a board run needs: weight blob, firmware, deployment manifest. It reuses the
board-verified firmware and bitstream; only the weights change.

  qwen2   a HuggingFace Qwen2 / Qwen2.5 checkpoint directory (with config.json and model.safetensors).
          The FP16 weights must fit the 1 GiB weight window (about 0.5 B parameters); other architectures (Qwen3, Llama ...)
          are refused with the reason.
  cnn     a firmware spec (family = cnn_classifier: stem + residual blocks + global pooling + FC, see
          models/fw_specs/resnet20.json) plus quantized INT8 weights .npz (array names and shapes:
          python models/pack_cnn_classifier.py --help).

  --name N      name of the new model (letters, digits, underscore); the manifest becomes models/deploy/N.json and must not
                collide with a shipped one
  --weights F   (cnn) INT8 weights .npz
  --out DIR     where the weight blob goes (default models/); firmware and manifest are always written into the repository
                (sdk/baremetal/, models/deploy/)
  --dry-run     only check and print the command of every step, write nothing -- run this first
  --force       replace products of the same name if they exist

Afterwards: python aivado.py prepare N (what is still missing) -> program the bit -> python aivado.py deploy N. It never
touches the board itself.
Other networks (neither family): the manual route, see docs/从自己的模型到板上.md (bilingual).
Exit code: 0 = done (or dry-run checks passed); 1 = a check failed / a step failed; 2 = usage error.""")


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace", line_buffering=True)   # 和 stderr 的报错按先后出现
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    if not argv or any(x in ("-h", "--help") for x in argv):
        print(_USAGE())
        return 0 if argv else 2
    ap = argparse.ArgumentParser(prog="python aivado.py new", add_help=False)
    ap.add_argument("family")
    ap.add_argument("source")
    ap.add_argument("--name", required=True)
    ap.add_argument("--weights")
    ap.add_argument("--out")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--force", action="store_true")
    try:
        a = ap.parse_args(argv)
    except SystemExit:
        print(T("用法见 python aivado.py new --help", "usage: python aivado.py new --help"), file=sys.stderr)
        return 2
    fam = a.family.lower()
    if fam not in FAMILIES:
        print(T("aivado new: 不支持 %r 这一族。支持的:", "aivado new: family %r is not supported. Supported:") % a.family, file=sys.stderr)
        print(T("   qwen2  HuggingFace 的 Qwen2 / Qwen2.5 checkpoint 目录(FP16 权重放得进 1 GiB 窗口的)",
                "   qwen2  an HF Qwen2 / Qwen2.5 checkpoint directory (FP16 weights must fit the 1 GiB window)"), file=sys.stderr)
        print(T("   cnn    cnn_classifier 固件规格(models/fw_specs/ 的格式)+ INT8 权重 .npz",
                "   cnn    a cnn_classifier firmware spec (models/fw_specs/ format) + INT8 weights .npz"), file=sys.stderr)
        print(T("   别的模型走手工那条路:import-hf -> dse -> generate -> build 出硬件;固件 / 权重打包按 models/pack_*.py 的样子写,"
                "清单照 models/deploy/ 里任何一份写,再 prepare / deploy。",
                "   other models take the manual path: import-hf -> dse -> generate -> build for the hardware; write firmware / weight "
                "packing after models/pack_*.py, a manifest after any file in models/deploy/, then prepare / deploy."), file=sys.stderr)
        return 2
    #   名字会进文件名、C 宏和 build_qwen.sh 的产物名(check_firmware_md5.py 也只认 [A-Za-z0-9_])
    if not re.match(r"^[A-Za-z0-9_]+$", a.name):
        print(T("--name 只能用字母、数字、下划线(它会进文件名和编译宏):%r", "--name may only use letters, digits and underscores (it ends up in file names and a C macro): %r") % a.name, file=sys.stderr)
        return 2
    if re.search(r"isa28|vgg16", a.name, re.I):
        print(T("--name 里不能有 isa28 / vgg16:build_qwen.sh 按名字里的这两个词换链接脚本", "--name must not contain isa28 / vgg16: build_qwen.sh picks another link script by those words") , file=sys.stderr)
        return 2
    man = os.path.join(DEPLOY, a.name + ".json")
    tracked = _tracked()
    if tracked is not None and _rel(man) in tracked:
        print(T("models/deploy/%s.json 是仓库里交付的清单,不能覆盖;换个 --name", "models/deploy/%s.json is a shipped manifest and cannot be overwritten; pick another --name") % a.name, file=sys.stderr)
        return 2
    if os.path.exists(man) and not a.force and not a.dry_run:
        print(T("models/deploy/%s.json 已经有了;要重做加 --force", "models/deploy/%s.json already exists; add --force to redo it") % a.name, file=sys.stderr)
        return 2

    print("=" * 74)
    print(T("aivado new %s —— %s -> 清单 models/deploy/%s.json%s", "aivado new %s -- %s -> manifest models/deploy/%s.json%s")
          % (fam, a.source, a.name, T("   (dry-run:只检查、只打印命令)", "   (dry-run: checks only, commands printed)") if a.dry_run else ""))
    print("=" * 74)
    errs, warns, info = (qwen_check(a.source) if fam == "qwen2" else cnn_check(a))
    if fam == "qwen2" and "NE" in info:
        print(T("  模型:%d 层  D=%d  头 %d / KV 头 %d(每头 %d)  FFN=%d  词表 %d  权重 %s",
                "  model: %d layers  D=%d  heads %d / KV heads %d (width %d)  FFN=%d  vocabulary %d  weights %s")
              % (info["NL"], info["NE"], info["NH"], info["NKV"], info["HD"], info["FF"], info["VOCAB"], info.get("dtype", "?")))
        if "blob_bytes" in info:
            print(T("  FP16 权重包预计 %s 字节(1 GiB 窗口的 %.1f%%)", "  FP16 blob predicted %s bytes (%.1f%% of the 1 GiB window)")
                  % (format(info["blob_bytes"], ","), 100.0 * info["blob_bytes"] / WT_WINDOW))
    for w in warns:
        print(T("  提醒:", "  note: ") + w)
    sys.stdout.flush()
    if errs:
        print(T("  ★不做:", "  ★refused:"), file=sys.stderr)
        for e in errs:
            print("    - " + e, file=sys.stderr)
        return 1
    steps, outs, plan = (qwen_plan if fam == "qwen2" else cnn_plan)(a, info)
    #   产物不许落在别的清单引用的文件上,也不许覆盖入库文件(比如 --name qwen 会写 models/qwen_hw.bin)
    taken = _manifest_files(skip=a.name + ".json")
    clash = [T("  ★%s 已经是 %s 用的文件,换个 --name / --out", "  ★%s is already used by %s; pick another --name / --out")
             % (_rel(o), taken[os.path.normcase(os.path.abspath(o))]) for o in outs if os.path.normcase(os.path.abspath(o)) in taken]
    clash += [T("  ★%s 是仓库里入库的文件,不能覆盖;换个 --name / --out", "  ★%s is a tracked repository file and cannot be overwritten; pick another --name / --out")
              % _rel(o) for o in outs if tracked is not None and _rel(o) in tracked]
    if clash:
        for ln in clash:
            print(ln, file=sys.stderr)
        return 1
    print(T("  检查通过。步骤:", "  checks passed. Steps:"))
    for i, s in enumerate(steps, 1):
        print("  %d) %s" % (i, s.title))
        if a.dry_run:
            print("     $ " + s.shown + (T("   (在 WSL 里)", "   (in WSL)") if s.wsl and WIN else ""))
    print("  %d) %s" % (len(steps) + 1, T("写清单 models/deploy/%s.json", "write the manifest models/deploy/%s.json") % a.name))
    if a.dry_run:
        print(T("(dry-run:什么都没写。去掉 --dry-run 照上面跑。)", "(dry-run: nothing written. Drop --dry-run to run the above.)"))
        return 0
    if a.out:
        os.makedirs(a.out, exist_ok=True)
    outs_txt = {}
    for i, s in enumerate(steps, 1):
        print("-" * 74)
        print("%d) %s" % (i, s.title), flush=True)
        outs_txt[i] = _run(s)
    fwbin = os.path.join(BUILD, plan["fw"] + ".bin")
    fw_md5 = _md5(fwbin)
    tc = re.search(r"== toolchain: (.*) ==", outs_txt[len(steps)] or "")
    toolchain = tc.group(1).strip() if tc else "?"
    if fam == "qwen2":
        m = qwen_manifest(a, info, plan, fw_md5, toolchain)
    else:
        m = cnn_manifest(a, info, plan, fw_md5, toolchain, outs_txt[1])
    with io.open(man, "w", encoding="utf-8", newline="\n") as f:
        f.write(json.dumps(m, ensure_ascii=False, indent=2) + "\n")
    print("-" * 74)
    print(T("做完了。", "Done."))
    print(T("  权重包  %s  (%s 字节, md5 %s)", "  blob      %s  (%s bytes, md5 %s)") % (_rel(plan["blob"]), format(os.path.getsize(plan["blob"]), ","), _md5(plan["blob"])))
    print(T("  固件    %s  (md5 %s)", "  firmware  %s  (md5 %s)") % (_rel(fwbin), fw_md5))
    print(T("  清单    models/deploy/%s.json  (verified = false;golden 要上板跑过才算)", "  manifest  models/deploy/%s.json  (verified = false; the golden only counts after a board run)") % a.name)
    print(T("下一步:", "Next:"))
    print(T("  python aivado.py prepare %s        核对上板前还差什么", "  python aivado.py prepare %s        what is still missing before the board run") % a.name)
    print(T("  烧 bit / 第一次灌权重:见清单的 bit_program / first_time", "  program the bit / first weight load: see bit_program / first_time in the manifest"))
    print(T("  python aivado.py deploy %s --check   不碰板子先核对一遍", "  python aivado.py deploy %s --check   check without touching the board") % a.name)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
