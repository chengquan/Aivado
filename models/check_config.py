#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_config.py —— 生成固件 / 出 DSE 报告之前,先看模型的参数有没有硬件一定处理不了的填法。

    python models/check_config.py models/fw_specs/resnet20.json      固件规格(gen_firmware.py 的输入)
    python models/check_config.py models/nets/qwen05b.json         层表(dse.py 的输入)

为什么要有它:硬件不检查配置。参数填错的后果是卡死或者悄悄算错,而且没有任何提示 ——
formal/README.md 第 3 节列的「前提」里,有一批就是「软件必须这样填」。这里把其中**生成时就能判断**的几条
在电脑上先查掉:不合规则就报错、不生成。它是 gen_firmware.py 和 dse.py 的第一步,也能单独跑。

只查「无论如何都不可能对」的填法,宁可漏报、不误报:
  C1  卷积:输入 / 输出通道数、卷积核、步长、输入尺寸里有 0(或负数)。
      权重长度会是 0 —— 硬件的权重搬运启动之后不会结束(docs/rtl/01_CONV.md「权重长度为 0」)。
  C2  卷积:卷积核比补零之后的图还大,输出尺寸 ≤ 0。
  C3  卷积:规格里写的输出尺寸和按 (hin + 2p − k) / s + 1 算出来的不一样(只在规格自己写了 hout 时查)。
  T1  transformer:维度里有 0;头数为 0 时矩阵乘的 Weight_Head = 0,op 不结束、并且一直往输出区后面写
      (docs/Lean查出并解决的问题.md 第 2 节)。
  T2  transformer:NH × HD ≠ D(每个头的宽度和总宽度对不上)。
  L1  层表:某一层的任何一个尺寸字段是 0 或负数。
  L2  层表:尺寸大得硬件表示不了(图的高 / 宽 > 65535、核或步长 > 255、通道数 / 宽度 / token 数 > 2^20)。
  S1 ~ S6  层表的结构不对:最外层不是对象、没有 layers、layers 是空的、某一层不是带 type 的对象、尺寸不是整数、缺必需的字段。
  S7  层表:层的类型不在算子库里(会给出最像的合法类型;ReLU / BN 这类不用单独写一层)。
  S8  层表:CNN 的层(conv / fc / pool …)和 transformer 的层(proj / mvm / ln / softmax / elementwise …)混在一张表里 ——
      生成的 SoC 只带一族算子,另一族的层没有算子可用。
  只提示、不拦的(W 开头,dse / generate / build / shell 读层表时印出来):
  W1  不认识的键名(写错的键会被忽略、按默认值估,例如把 ky / kx 写成 k);W2  重名的层;W3  步长比核大(且大于 2)。

它查不出的:数字看着合理、只是不是你要的那个(那要靠仿真对拍和上板核对);跑起来才知道的情况
(比如让硬件沿用缓存、而缓存里其实没装过数据)—— 那一类要硬件自己查。
没有做成规则的一条:Softmax / argmax 一次 op 的通道数上限是 65520,词表更大的模型要分段(acc_qwen.c 的 hw_argmax_logits)。
分不分段写在固件模板 include 的公共头里,从规格和模板的文本判断不出来 —— 第一版按「模板里有没有 segC」判,在现成的 Qwen 规格上误报,删掉了。
退出码:0 = 没有发现;1 = 有不合规则的;2 = 用法错。
"""
import io
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
#   中英输出(默认中文;AIVADO_LANG=en 出英文);scripts/ 不在 sys.path 上时按本文件位置补上
try:
    from aivado_i18n import T
except ImportError:
    sys.path.append(os.path.join(ROOT, "scripts"))
    from aivado_i18n import T

_HELP_EN = """check_config.py -- before generating firmware / a DSE report, check whether the model's parameters contain
settings the hardware can never handle.

    python models/check_config.py models/fw_specs/resnet20.json      firmware spec (input of gen_firmware.py)
    python models/check_config.py models/nets/qwen05b.json         layer table (input of dse.py)

Why (2026-12-01): the hardware does not check its configuration. A wrong parameter makes it hang or silently compute
wrong results, with no message -- several of the "preconditions" listed in section 3 of formal/README.md are of the form
"software must set it this way". The ones that can be decided at generation time are checked here on the PC first:
a rule violation is reported and nothing is generated. It is the first step of gen_firmware.py and dse.py, and also
runs on its own.

It only flags settings that can never be right; it would rather miss one than raise a false alarm:
  C1  conv: input / output channels, kernel, stride or input size is 0 (or negative).
      The weight length would be 0 -- the hardware weight transfer never ends once started
      (docs/rtl/01_CONV.md, "weight length 0").
  C2  conv: the kernel is larger than the padded image, output size <= 0.
  C3  conv: the output size written in the spec differs from (hin + 2p - k) / s + 1 (only checked when the spec has hout).
  T1  transformer: a dimension is 0; with 0 heads the matrix unit's Weight_Head = 0, the op never ends and keeps
      writing past the output area (docs/Lean查出并解决的问题.md (Chinese), section 2).
  T2  transformer: NH x HD != D (per-head width and total width disagree).
  L1  layer table: a size field of some layer is 0 or negative.
  L2  layer table: a size the hardware cannot represent (image height / width > 65535, kernel or stride > 255,
      channels / width / tokens > 2^20).
  S1-S6  the layer table is malformed: top level not an object, no layers, empty layers, a layer that is not an object
      with a type, non-integer sizes, required fields missing.
  S7  layer table: a layer type that is not in the operator library (the closest legal type is suggested; ReLU / BN and
      the like need no layer of their own).
  S8  layer table: CNN layers (conv / fc / pool ...) mixed with transformer layers (proj / mvm / ln / softmax /
      elementwise ...) -- a generated SoC carries one operator family, so the other family's layers would have no operator.
  Notes only, never blocking (W rules, printed when dse / generate / build / the shell read a table):
  W1  unknown keys (a misspelled key is ignored and the default is used, e.g. k instead of ky / kx); W2  duplicate
      layer names; W3  stride larger than the kernel (and larger than 2).

What it cannot catch: numbers that look reasonable but are not the ones you meant (that needs simulation against the
reference and board checks); things only known at run time (e.g. telling the hardware to reuse a buffer that was never
loaded) -- those the hardware has to check itself.
Not made a rule: one Softmax / argmax op handles at most 65520 channels; models with a bigger vocabulary must split it
(hw_argmax_logits in acc_qwen.c). Whether it splits is in the common header the firmware template includes and cannot be
told from the spec or template text -- a first version judged by "segC in the template" and raised a false alarm on the
existing Qwen spec, so it was removed.
Exit code: 0 = nothing found; 1 = rule violations; 2 = usage error.
"""


def _pos(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool) and v > 0


def check_conv(name, cin, cout, k, s, p, hin, win=None, hout=None):
    """一层卷积。返回 [(规则号, 说明), …]。"""
    out = []
    bad = [n for n, v in (("cin", cin), ("cout", cout), ("k", k), ("stride", s), ("hin", hin)) if not _pos(v)]
    if win is not None and not _pos(win):
        bad.append("win")
    if bad:
        out.append(("C1", T("%s:%s 是 0 或负数 —— 权重长度会是 0,硬件的权重搬运不会结束",
                            "%s: %s is 0 or negative -- the weight length would be 0 and the hardware weight transfer would never end")
                    % (name, T("、", ", ").join(bad))))
        return out
    if not isinstance(p, int) or p < 0:
        out.append(("C1", T("%s:padding = %r 不是非负整数", "%s: padding = %r is not a non-negative integer") % (name, p)))
        return out
    ho = (hin + 2 * p - k) // s + 1
    if hin + 2 * p < k or ho < 1:
        out.append(("C2", T("%s:卷积核 %d 比补零之后的图(%d + 2×%d)还大,输出尺寸是 %d",
                            "%s: kernel %d is larger than the padded image (%d + 2×%d), output size is %d") % (name, k, hin, p, ho)))
    elif hout is not None and hout != ho:
        out.append(("C3", T("%s:规格里写的输出尺寸 %r,按 (hin + 2p − k) / s + 1 算出来是 %d",
                            "%s: the spec says output size %r, but (hin + 2p − k) / s + 1 gives %d") % (name, hout, ho)))
    return out


def _fw_convs(m):
    """固件规格 -> [(名字, cin, cout, k, s, p, hin, hout 或 None), …]。各族的写法不同,照 gen_firmware.py 各自的读法。"""
    fam = m.get("family")
    rows = []
    if fam == "cnn_classifier":
        st = m["stem"]
        rows.append(("stem", st["cin"], st["cout"], st["k"], st["s"], st["p"], m["input"]["h"], None))
        for i, b in enumerate(m["blocks"]):
            rows.append(("block%d.c1" % i, b["cin"], b["cout"], 3, b["stride"], 1, b["hin"], None))
            h2 = (b["hin"] + 2 - 3) // b["stride"] + 1 if _pos(b["stride"]) and _pos(b["hin"]) else b["hin"]
            rows.append(("block%d.c2" % i, b["cout"], b["cout"], 3, 1, 1, h2, None))
            if b.get("downsample"):
                rows.append(("block%d.dn" % i, b["cin"], b["cout"], 1, b["stride"], 0, b["hin"], None))
    elif fam == "cnn_vgg":
        for i, c in enumerate(m["convs"]):
            rows.append(("conv%d" % i, c[0], c[1], 3, 1, 1, c[2], None))
    elif fam == "cnn_mobilenet":
        for l in m["layers"]:
            rows.append((l.get("n", "?"), l["cin"], l["cout"], l["k"], l["s"], l["p"], l["hin"], l.get("hout")))
    elif fam == "cnn_resnet":                 # 层表里还有池化层(type = pool),它不是卷积,不按卷积查
        for l in m["layers"]:
            if l.get("type") == "conv":
                rows.append((l.get("n", "?"), l["cin"], l["cout"], l["k"], l["s"], l["p"], l["hin"], l.get("hout")))
    return rows


def check_fw_spec(m, tmpl_dir=None):
    """gen_firmware.py 的输入(models/fw_specs/*.json)。返回 [(规则号, 说明), …]。"""
    out = []
    for name, cin, cout, k, s, p, hin, hout in _fw_convs(m):
        out += check_conv(name, cin, cout, k, s, p, hin, None, hout)
    if m.get("family") == "transformer":
        d = m.get("dims", {})
        zero = [k for k in ("D", "NBLK", "NH", "HD", "FFN", "T", "TMAX", "VOCAB", "NCLS") if k in d and not _pos(d[k])]
        if zero:
            out.append(("T1", T("dims 里 %s 是 0 或负数%s", "dims: %s is 0 or negative%s") % (T("、", ", ").join(zero),
                        T("(头数为 0 时矩阵乘的 Weight_Head = 0:op 不结束,并且一直往输出区后面写)",
                          " (with 0 heads the matrix unit's Weight_Head = 0: the op never ends and keeps writing past the output area)")
                        if "NH" in zero else "")))
        elif all(k in d for k in ("NH", "HD", "D")) and d["NH"] * d["HD"] != d["D"]:
            out.append(("T2", T("NH × HD = %d × %d = %d,和 D = %d 对不上", "NH × HD = %d × %d = %d does not match D = %d")
                        % (d["NH"], d["HD"], d["NH"] * d["HD"], d["D"])))
    return out


_DIM_KEYS = ("cin", "cout", "h", "w", "ky", "kx", "k", "stride", "token", "chin", "width_in", "width_out", "win", "dat_num")


# 各类型的层必须写的尺寸字段(dse.py 的 _layer_dims 直接取它们;h / w 不写的话代价式按 1×1 算,出来的数没有意义)。
# 别名(mvmtrp、convres 等)按 dse._normalize_layer_type 归到基类型;这里没列的类型由 DSE 的「没建模」横幅去报。
_NEED = {
    "conv": ("cin", "cout", "h", "w"), "convres": ("cin", "cout", "h", "w"), "depthwise": ("cin", "cout", "h", "w"),
    "fc": ("cin", "cout"), "pool": ("cin", "h", "w"), "elementwise": ("cin",),
    "proj": ("cin", "cout", "token"), "mvm": ("width_in", "width_out", "token"),
    "softmax": ("token",), "ln": ("chin", "token"), "chpool": ("chin", "win"),
}
_ALIAS = {"mvmtrp": "mvm", "mvm_trp": "mvm", "mvm_aftertrp": "mvm", "mvmf2w": "mvm", "mvm_f2w": "mvm", "mvm_afterf2w": "mvm"}


def check_net(model):
    """dse.py 的输入(models/nets/*.json 的层表)。返回 [(规则号, 说明), …]。

    S 开头的是「这不是一张层表」(结构不对,后面的代价式会直接抛异常或者算出没有意义的数);
    L1 是尺寸为 0 或负数(硬件处理不了)。"""
    if not isinstance(model, dict):
        return [("S1", T("最外层应当是一个对象 {\"name\": …, \"layers\": [ … ]},现在是 %s(样例:python aivado.py dse --example)",
                         "the top level must be an object {\"name\": ..., \"layers\": [ ... ]}, got %s "
                         "(sample: python aivado.py dse --example)") % type(model).__name__)]
    layers = model.get("layers")
    if not isinstance(layers, list):
        hint = ""
        if any(k in model for k in ("hidden_size", "architectures", "model_type", "num_hidden_layers")):
            hint = T(";这是 HuggingFace 的 config.json,先转换:python aivado.py import-hf <这个文件> -o <名字>.json,再对转出来的文件跑",
                     "; this is a HuggingFace config.json, convert it first: python aivado.py import-hf <this file> -o <name>.json, "
                     "then run on the converted file")
        elif "family" in model or "dims" in model:
            hint = T(";这看起来是固件规格(models/fw_specs/*.json),DSE 要的是层表(models/nets/*.json)",
                     "; this looks like a firmware spec (models/fw_specs/*.json), the DSE takes a layer table (models/nets/*.json)")
        return [("S2", T("缺 \"layers\" 列表%s", "the \"layers\" list is missing%s") % hint)]
    if not layers:
        return [("S3", T("\"layers\" 是空的:没有层可估", "\"layers\" is empty: there is nothing to estimate"))]
    out = []
    for i, L in enumerate(layers):
        if not isinstance(L, dict) or not isinstance(L.get("type"), str):
            out.append(("S4", T("[层 %d] 应当是带 \"type\" 的对象,现在是 %r", "[layer %d] must be an object with a \"type\", got %r")
                        % (i, L if not isinstance(L, dict) else {k: L[k] for k in list(L)[:3]})))
            continue
        where = T("[层 %d] %s(%s)", "[layer %d] %s (%s)") % (i, L.get("name", "?"), L["type"])
        notnum = [k for k in _DIM_KEYS if k in L and (isinstance(L[k], bool) or not isinstance(L[k], int))]
        if notnum:
            out.append(("S5", T("%s:%s 应当是整数", "%s: %s must be integers")
                        % (where, T("、", ", ").join("%s=%r" % (k, L[k]) for k in notnum))))
        base = _ALIAS.get(L["type"], L["type"])
        known = base in _NEED or base in ("filter", "convdw")
        if not known:
            #   不认识的类型一律是错误(S7),并给出最像的合法类型:当成「没建模」放过去的话,整网会被当成另一族去选硬件。
            out.append(("S7", T("%s:类型 %r 不在算子库里%s;可用的类型:%s", "%s: type %r is not in the operator library%s; available types: %s")
                        % (where, L["type"], _near_type(L["type"]), ", ".join(_CNN_TYPES + _TFM_TYPES))))
            continue
        miss = [k for k in _NEED.get(base, ()) if k not in L]
        if miss:
            out.append(("S6", T("%s:缺 %s", "%s: %s missing") % (where, T("、", ", ").join(miss))))
        bad = [k for k in _DIM_KEYS if k in L and k not in notnum and not _pos(L[k])]
        if bad:
            out.append(("L1", T("%s:%s 是 0 或负数", "%s: %s is 0 or negative")
                        % (where, T("、", ", ").join("%s=%r" % (k, L[k]) for k in bad))))
        #   大得不可能对的尺寸(L2)。上限取硬件计数器的位宽(各算子的 *_defines.vh:图的高 / 宽 16 位、核和步长 8 位);
        #     通道数 / 宽度 / token 数给到 2^20(词表最大的交付模型是 262,144)。
        big = [k for k in _DIM_KEYS if k in L and k not in notnum and k not in bad and L[k] > _LIMIT.get(k, _LIMIT_DEFAULT)]
        if big:
            out.append(("L2", T("%s:%s 超过硬件能表示的范围(上限:%s)", "%s: %s exceeds what the hardware can represent (limits: %s)")
                        % (where, T("、", ", ").join("%s=%r" % (k, L[k]) for k in big),
                           ", ".join("%s ≤ %s" % (k, "{:,}".format(_LIMIT.get(k, _LIMIT_DEFAULT))) for k in big))))
    #   CNN 的层和 transformer 的层混在一张表里(S8):生成的 SoC 只带一族算子(有 conv / fc 就按 CNN:convint8 + pool;
    #     否则按 transformer:matrix + elem),另一族的层没有算子可用,所以拒绝。
    if not any(r in ("S4", "S7") for r, _ in out):
        cnn = [(i, L) for i, L in enumerate(layers) if _family(L) == "cnn"]
        tfm = [(i, L) for i, L in enumerate(layers) if _family(L) == "transformer"]
        if cnn and tfm:
            few, fam_few, fam_many = (tfm, "transformer", "CNN") if len(tfm) <= len(cnn) else (cnn, "CNN", "transformer")
            names = ", ".join("[%d] %s(%s)" % (i, L.get("name", "?"), L["type"]) for i, L in few[:4]) + (" …" if len(few) > 4 else "")
            out.append(("S8", T("这张表里同时有 CNN 的层(%d 层:conv / fc / pool 一类,INT8)和 transformer 的层(%d 层:proj / mvm / ln / softmax / "
                                "elementwise 一类,FP16)。一个生成的 SoC 只带一族算子(CNN:convint8 + pool;transformer:matrix + elem),"
                                "按 %s 生成的话这些 %s 的层没有算子可用:%s。拆成两张层表分别跑,或者把它们换成同一族的层",
                                "this table mixes CNN layers (%d: conv / fc / pool kind, INT8) with transformer layers (%d: proj / mvm / ln / "
                                "softmax / elementwise kind, FP16). A generated SoC carries one operator family (CNN: convint8 + pool; "
                                "transformer: matrix + elem); built as %s, these %s layers would have no operator: %s. Split it into two "
                                "tables, or rewrite them with layers of one family")
                        % (len(cnn), len(tfm), fam_many, fam_few, names)))
    return out


#   层类型全集(别名在内)和它们属于哪一族算子。生成的 SoC 按族带算子:见 models/dse_to_build.py 的 build_config。
_CNN_TYPES = ("conv", "convres", "fc", "depthwise", "convdw", "pool")
_TFM_TYPES = ("proj", "mvm", "softmax", "ln", "chpool", "elementwise", "filter")
_TYPES = set(_CNN_TYPES) | set(_TFM_TYPES) | set(_ALIAS)
_LIMIT_DEFAULT = 1 << 20
_LIMIT = {"h": 65535, "w": 65535, "win": 65535, "ky": 255, "kx": 255, "k": 255, "stride": 255, "dat_num": 1 << 24}


#   别的框架里常见的叫法 -> 这里该怎么写
_SYNONYM = {
    "linear": T("fc(CNN 的全连接)或 proj(transformer 的投影)", "fc (CNN fully connected) or proj (transformer projection)"),
    "dense": T("fc(CNN 的全连接)或 proj(transformer 的投影)", "fc (CNN fully connected) or proj (transformer projection)"),
    "matmul": "mvm", "attention": T("mvm + softmax + mvm(见 models/nets/deit_small.json)", "mvm + softmax + mvm (see models/nets/deit_small.json)"),
    "layernorm": "ln", "rmsnorm": "ln", "norm": "ln", "maxpool": "pool", "avgpool": "pool", "maxpool2d": "pool", "avgpool2d": "pool",
    "add": "elementwise", "gelu": "elementwise", "silu": "elementwise", "dwconv": "depthwise",
}
_FOLDED = ("relu", "relu6", "batchnorm", "batchnorm2d", "bn", "dropout", "flatten", "identity")


def _near_type(t):
    """不认识的类型名最像哪个合法类型。返回接在「不在算子库里」后面的那半句(可能是空串)。"""
    import difflib
    low = t.lower()
    if low in _TYPES:
        return T("(类型名要小写:%s)", " (type names are lower case: %s)") % low
    if low in _FOLDED:
        return T("(%s 不用单独写一层:ReLU / BN 在卷积算子里一起做,其余没有硬件开销)",
                 " (%s needs no layer of its own: ReLU / BN are done inside the conv operator, the others cost no hardware)") % t
    if low in _SYNONYM:
        return T("(这里写成 %s)", " (written here as %s)") % _SYNONYM[low]
    canon = sorted(_CNN_TYPES + _TFM_TYPES, key=len, reverse=True)
    hit = [c for c in canon if low.startswith(c)] or difflib.get_close_matches(low, canon, n=1, cutoff=0.5)
    return (T("(最像的是 %s)", " (closest: %s)") % hit[0]) if hit else ""


def _family(L):
    base = _ALIAS.get(L.get("type"), L.get("type"))
    return "cnn" if base in _CNN_TYPES else "transformer" if base in _TFM_TYPES else None


#   各类型认的键(dse.py 的 _layer_dims / 各 _compute_* 实际读的,加上只用来标注的 name / type / op / note)。
_COMMON_KEYS = ("name", "type", "op", "note", "_note", "comment", "repeat",
                "only", "bias_of")     # only / bias_of:只在某种固件下才有的层(dse._Evaluator 读),例如 Qwen MX 固件的 q/k/v bias 加
_KEYS = {
    #   im2col / pack:部署的形状(输入层摊平成 1×1;两张图沿通道打包成一趟),dse.layer_cost 读;
    #   avoid_lone_tail:固件切批时不让最后一批只剩一组输出通道(交付的 VGG-16 手写固件),dse.layer_cost 读
    "conv": ("cin", "cout", "h", "w", "ky", "kx", "stride", "depthwise", "pad", "groups", "im2col", "pack", "avoid_lone_tail"),
    "convres": ("cin", "cout", "h", "w", "ky", "kx", "stride", "pad", "im2col", "pack", "avoid_lone_tail"),
    "depthwise": ("cin", "cout", "h", "w", "ky", "kx", "stride", "pad"),
    "convdw": ("cin", "cout", "h", "w", "ky", "kx", "stride", "pad"),
    "fc": ("cin", "cout", "avoid_lone_tail"),
    "pool": ("cin", "cout", "h", "w", "ky", "kx", "stride", "method", "pad"),
    "elementwise": ("cin", "h", "w", "streams"),
    "proj": ("cin", "cout", "token", "red_max"),   # red_max:固件切归约的段长(不写按 512),dse.layer_cost 读
    "mvm": ("width_in", "width_out", "token", "variant", "heads", "head_dim", "calls_per_head"),
    "softmax": ("token", "heads"),
    "ln": ("chin", "token"),
    "chpool": ("chin", "win"),
    "filter": ("dat_num", "kx"),
}


def check_net_warnings(model):
    """层表里「不一定错、但多半不是你想写的」:不认识的键名(写错的键会被悄悄忽略、按默认值估)、重名的层、步长比核大。
    返回 [(规则号, 说明), …];结构不对的表(check_net 会报 S1 ~ S4)这里直接返回空。只提示,不拦。"""
    if not isinstance(model, dict) or not isinstance(model.get("layers"), list):
        return []
    out, seen, dup = [], {}, []
    for i, L in enumerate(model["layers"]):
        if not isinstance(L, dict) or not isinstance(L.get("type"), str):
            continue
        base = _ALIAS.get(L["type"], L["type"])
        where = T("[层 %d] %s(%s)", "[layer %d] %s (%s)") % (i, L.get("name", "?"), L["type"])
        if base in _KEYS:
            unk = [k for k in L if k not in _KEYS[base] and k not in _COMMON_KEYS]
            if unk:
                hint = ""
                if "k" in unk and "ky" in _KEYS[base]:
                    hint = T(";核的大小要写 ky 和 kx(不写按 3×3 估)", "; the kernel size is written as ky and kx (3×3 is assumed when absent)")
                out.append(("W1", T("%s:不认识的键 %s,估算时没有用到%s。这种层认的键:%s",
                                    "%s: unknown key(s) %s, ignored by the estimate%s. Keys this layer type takes: %s")
                            % (where, T("、", ", ").join(unk), hint, ", ".join(_KEYS[base]))))
            st = L.get("stride")
            if isinstance(st, int) and not isinstance(st, bool) and st > 1 and base in _CNN_TYPES:
                #   两个方向分别看(步长两个方向相同,核可以不同)。1×1 步长 2 是 ResNet 的 downsample,正常写法,不提。
                kdef = 3 if base != "pool" else 2
                kk = {d: (L.get(k) if isinstance(L.get(k), int) and not isinstance(L.get(k), bool) else kdef)
                      for d, k in ((T("竖直", "vertical"), "ky"), (T("水平", "horizontal"), "kx"))}
                over = [(d, k) for d, k in kk.items() if st > max(k, 2)]
                if over:
                    out.append(("W3", T("%s:步长 %d 比核还大(%s),这个方向上输入里有像素一次都没被用到 —— 确认这是你要的",
                                        "%s: stride %d is larger than the kernel (%s), so some input pixels are never read in that direction -- "
                                        "make sure this is intended")
                                % (where, st, T("、", ", ").join(T("%s方向核 %d", "%s kernel %d") % (d, k) for d, k in over))))
        nm = L.get("name")
        if isinstance(nm, str):
            if nm in seen and nm not in dup:
                dup.append(nm)
            seen.setdefault(nm, i)
    if dup:
        out.append(("W2", T("有重名的层:%s%s。报告按名字列层,重名的分不清谁是谁",
                            "duplicate layer names: %s%s. Reports list layers by name; duplicates cannot be told apart")
                    % (", ".join(dup[:6]), " …" if len(dup) > 6 else "")))
    return out


def report_warnings(findings, what, stream=None):
    """打印提示(不拦)。返回提示条数。"""
    stream = stream or sys.stderr
    if findings:
        print(T("注意:%s 有 %d 处多半不是你想写的(不影响继续):", "note: %s has %d thing(s) that are probably not what you meant "
                "(this does not stop the run):") % (what, len(findings)), file=stream)
        for rule, msg in findings[:12]:
            print("   [%s] %s" % (rule, msg), file=stream)
        if len(findings) > 12:
            print(T("   …… 另有 %d 处同类的", "   ... and %d more of the same kind") % (len(findings) - 12), file=stream)
    return len(findings)


def report(findings, what, stream=None):
    """打印发现。返回 True = 没有发现。"""
    stream = stream or sys.stderr
    if not findings:
        return True
    print(T("★配置检查:%s 里有 %d 处硬件一定处理不了的填法(填错的后果是卡死或者算错,硬件不会提示):",
            "★config check: %s has %d setting(s) the hardware can never handle (they make it hang or compute wrong results, "
            "and the hardware gives no warning):") % (what, len(findings)), file=stream)
    for rule, msg in findings:
        print("   [%s] %s" % (rule, msg), file=stream)
    print(T("   规则的出处和它查不出的东西:python models/check_config.py --help",
            "   where the rules come from and what they cannot catch: python models/check_config.py --help"), file=stream)
    return False


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    if len(argv) != 1 or argv[0] in ("-h", "--help"):
        print(T(__doc__, _HELP_EN))
        return 0 if argv and argv[0] in ("-h", "--help") else 2
    p = argv[0]
    if not os.path.isfile(p):
        print(T("check_config: 找不到 %r", "check_config: not found: %r") % p, file=sys.stderr)
        return 2
    m = json.load(io.open(p, encoding="utf-8"))
    if "layers" in m and "family" not in m:
        f, what = check_net(m), T("层表 %s", "layer table %s") % os.path.basename(p)
    else:
        f, what = check_fw_spec(m), T("固件规格 %s", "firmware spec %s") % os.path.basename(p)
    if report(f, what):
        print(T("配置检查:%s 没有发现硬件处理不了的填法(只查得出「一定不对」的那几种,见 --help)",
                "config check: %s has no settings the hardware cannot handle (only settings that can never be right are "
                "checked, see --help)") % what)
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
