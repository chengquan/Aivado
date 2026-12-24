# mx_pack.py -- 打 MX 权重包的公共件(GPT-2 / Gemma / DeiT·ViT 的 MX 打包器用;Qwen 的 pack_qwen_mx.py 是更早的一份,没改它)。
#   · precision_assign(net):这个模型每类 proj 层用什么格式 —— DSE 的精度搜索选的(models/dse_to_build.dse_precision_assign,
#     层表 precision 段 + 容许损失),和固件生成器、bit 的宏集用的是同一个结果。环境变量 MX_PREC 可以覆盖(JSON:{"类别": "格式"}),
#     只给研究 / 对照用,交付的包都用 DSE 的。
#   · mx_stream(w, fmt, dw):[out, in] 的权重 → MX 权重流字节(mx_gemv_ref.pack_weights_fast 的布局;dw = 512 是 MX 读口 512 位的布局)。
#   · WF:固件里的格式编号(版图头文件 WF_<类别>):-1 = 这一类留在 FP16 GEMM 上,0 = MXFP4,1 = MXINT8(mx_ops.h 的 mxv_run fmt)。
import json
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
MODELS = os.path.dirname(HERE)
ROOT = os.path.dirname(MODELS)
sys.path.insert(0, HERE)
sys.path.insert(0, MODELS)
from mx_quant import quant_mxfp4, quant_mxint8          # noqa: E402
from mx_gemv_ref import pack_weights_fast               # noqa: E402

QF = {"mxint8": quant_mxint8, "mxfp4": quant_mxfp4}
WF = {"fp16": -1, "mxfp4": 0, "mxint8": 1}


def precision_assign(net_rel):
    """{类别: 格式}:MX_PREC 环境变量(JSON)优先,否则问 DSE(层表 weight_format = "dse")。"""
    if os.environ.get("MX_PREC"):
        a = json.loads(os.environ["MX_PREC"])
        src = "MX_PREC"
    else:
        import dse_to_build
        net = json.load(open(os.path.join(ROOT, net_rel), encoding="utf-8"))
        net["weight_format"] = "dse"
        a = dse_to_build.dse_precision_assign(net)
        src = "DSE(%s)" % net_rel
        if not a:
            raise SystemExit("mx_pack: %s 没有 precision 段,DSE 选不出格式" % net_rel)
    bad = {k: v for k, v in a.items() if v not in WF}
    if bad:
        raise SystemExit("mx_pack: 这些类别的格式交付的 MX bit 编不进(只有 fp16 / mxint8 / mxfp4):%s" % bad)
    print("precision (%s): %s" % (src, a))
    return a


def mx_codes(w, fmt):
    """[out, in] 实数权重 → (codes, scales)。"""
    return QF[fmt](np.asarray(w, dtype=np.float64))


def mx_stream(w16, fmt, dw, chunk=8192):
    """w16: [out, in](HF Linear 的排法 = MX 的行优先)FP16。按行分块量化,控制内存。"""
    parts = []
    for r0 in range(0, w16.shape[0], chunk):
        codes, sc = QF[fmt](np.asarray(w16[r0:r0 + chunk], dtype=np.float64))
        parts.append(pack_weights_fast(codes, sc, fmt, dw=dw))
    return np.frombuffer(b"".join(parts), np.uint8)


def wf_lines(assign, names):
    """版图头文件里每类的格式宏:names = [(宏名后缀, 类别)]。"""
    #   注释写成「类别: 格式」,固件生成器(gen_llm_firmware.mx_layout)拿它和 DSE 的精度方案逐类核对
    return ["#define WF_%-6s %2d   // %s: %s" % (suf, WF[assign[cls]], cls, assign[cls]) for suf, cls in names]
