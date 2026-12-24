#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""dse.py —— 硬件-模型联合设计空间探索(DSE):给一张层表,在目标板的资源预算里选一套硬件,估一次推理多久、慢在哪几层。

输入:层表 JSON(models/nets/*.json;格式见 docs/层表与固件规格-格式.md)。
搜索:
  Phase 1  整网共用的一套硬件:PE 阵列 Tout × Tin(档位按板子的 LUT / DSP 预算自动枚举)× 缓存 × DRAM 位宽;
  Phase 2  每层在这套硬件上的复用方案(不复用 / 权重驻留 / 激活驻留 / 都驻留),取最快的。
  另外两维:权重的数值精度(按层类别选格式,格式登记在 models/precision_formats.json,精度数据和容许损失跟层表走)
  和 MX 算子的档位;目标函数可以是层表走一遍 / 解码每 token / 一次请求(--objective)。见 docs/DSE-逐算子标定.md §5.4。
  平台读通路(64 / 128 / 256 / 512 位,models/platform_rd.json)和上面一起枚举,选法两步(unified_best → _rd_pick):
    ① 每种位宽里按 (目标值, C_LUTeq) 取最小;② 按位宽从窄到宽取第一个 T ≤ (1 + δ)·T_min 的(δ = min_gain = 3%,T_min = 全体最好)。
    Lean 模型和定理:formal/AivadoFormal/DseRd.lean;Lean 编出来的选择程序 `lake exe dseselect` 的对拍:scripts/check_dse_select_lean.py。
输出:结论(选定的硬件、一次推理的拍数和时间、时间花在哪类层、最慢的几层、权重放不放得下)、各档阵列的成本、
     选定硬件下逐层一行;--full 再加附录「每层各自最优的硬件」(一颗 bit 不能逐层换阵列,所以那个总和只是下界)。

成本模型(每类算子一个解析式,_compute_* 函数):
  · 结构从 RTL 推导:FSM 的循环嵌套、流水级数、DMA 突发(例:卷积的阵列拍数 = 输出像素 × ky·kx × ⌈cin/Tin⌉ × ⌈cout/Tout⌉ + 7)。
  · 常数在交付档(CNN Tout 32、transformer Tout 16,DRAM_DW 256)的 bit 上用硬件 / 固件计数器的原始拍数标定(CAL_* 常数,
    每个旁边写着在哪个配置上量的)。逐算子误差 最大 19.8% / 平均 3.6%(44 个算子×模型点);整模型 最大 5.3% / 平均 3.1%(5 个模型)。
    换档位或用没测过的算子形状时,结论要当成相对比较看。
  · 复算:`python models/verify_calib.py --both`(板上原始拍数内嵌在脚本里);关掉标定回到纯结构估算:DSE_RAW=1。
  · 硬件成本(LUT、DSP,以及论文口径的 C_LUTeq)按「SoC 基座 + 加速器 OOC 面积」标定,复算 `python models/verify_hwcost.py`。
  细节、每次改动的依据和数据:docs/DSE-逐算子标定.md。

用法:
  python3 dse.py model.json                 # 结论 + 各档阵列装不装得下 + 选定硬件下每层一行 + 权重预算
  python3 dse.py model.json --brief         # 只看结论和最慢的 8 层(几十行)
  python3 dse.py model.json --full --top 5  # 再加附录:每层各自最优的硬件,每层列 top-5 配置
  python3 dse.py model.json --fixed-hw Tout=8,Tin=16,DRAM_DW=128   # 固定硬件,只选复用方案
  python3 dse.py --example [cnn|transformer] # 打印一个层表样例
  python3 dse.py --demo --brief              # 对内置的 MNIST 示例出报告
"""
import sys, os, re, json, argparse, itertools, math
from fractions import Fraction

# 直接 `python models/dse.py ...` 时也要能打中文报告:Windows 控制台默认 cp1252/936,
#   不 reconfigure 就 UnicodeEncodeError(经 aivado.py 调用则由它设 PYTHONIOENCODING)。
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, ValueError):
    pass

#   中英输出(默认中文;AIVADO_LANG=en 出英文)。`python models/dse.py` 直接跑、或被别处 `import dse` 时
#   scripts/ 不一定在 sys.path 上 —— 找不到就按本文件的位置补上(append,不挡别的模块)。
try:
    from aivado_i18n import T
except ImportError:
    sys.path.append(os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))
    from aivado_i18n import T

# ============================ 硬件常量(从 RTL 核实)============================
CACHE_BYTES   = 131072          # 权重/数据 片上缓存各 128KB((1<<20) bit)
DSP_DELAY     = 2               # `DSP_Delay
SOC_FREQ_HZ   = 100_000_000     # SoC 时钟(cyc→µs 换算刻度)。默认 100MHz = 真板时钟(所有 bit 都 100MHz)。
                                #   不写死:GUI 的 DSE 面板有 MHz 可调框实时覆盖它。绝对 µs 是解析估算,主要用于【相对比较】
                                #   (选 Tout/Tin/reuse、看哪层卡 dma/compute);真延迟以墙钟实测为准。

# ============================ 板级实测延迟锚点(权威真值)============================
#   这张表是交付模型在板上的实测(golden 逐位通过、100 MHz 墙钟),是绝对延迟的依据:DSE 报告和 GUI 对已知模型
#     并列显示它,未知模型只有解析估算。解析模型做过逐算子标定(逐算子误差 最大 19.8% / 平均 3.6%,整模型 最大 5.3% /
#     平均 3.1%;docs/DSE-逐算子标定.md),但标定只覆盖交付档和测过的算子形状,不取代这张表。
#   每条 = (name 关键词, 实测值, 单位, 部署档, golden 判据, 出处)。值是各模型部署配置下的数。
MEASURED_LATENCY = [
    #   每条 = (name 关键词, 实测值, 单位, 部署档, 说明(中), 出处, 说明(英))。GUI 的 DSE 窗口按界面语言取说明。
    #   全部是纯 PS 平台(fpga/zcu102_psddr)上、2026-12-10 统一重建的 bit 的板测数,和论文表 V 的 FPGA 列是同一组
    #     (每个数对应的板上日志见 docs/Aivado-论文对齐.md 第 5 节)。更早的配置和数字在 docs/上板实测-早期配置.md(2026-12-18 从 README 挪过去的那张表)。
    ("vgg16",     3.90, "ms/img", "64×32 INT4, 1MB cache",
     "130/130 逐字节;389,682 拍/张(cnn_pso_p64w4rd512,读口 512 位,-DHW_CNT 的测时固件,2026-12-14 板测;INT8 的老配置 cnn_pso_p64 是 8.38 ms)",
     "formal/board/data-2026-12-14/best_fmt/run_summary.txt",
     "130/130 byte-exact; 389,682 cycles/img (cnn_pso_p64w4rd512, 512-bit read port, -DHW_CNT timing firmware, board run 2026-12-14; the earlier INT8 configuration cnn_pso_p64 took 8.38 ms)"),
    ("resnet20",  0.98, "ms/img", "32×32 INT8", "双图打包 + GAP 走池化算子;20/20 逐字节(cnn_pso_p32fb64rd512 = 64 KB 权重缓存、读口 512 位,2026-12-17 板测 97,801 拍/张)",
     "docs/paper-data-2026-12-17/supp-board-1217.md", "two images packed per pass, GAP on the pool operator; 20/20 byte-exact (cnn_pso_p32fb64rd512: 64 KB weight buffer, 512-bit read port; board run 2026-12-17, 97,801 cycles/img)"),
    ("deit",     281.0, "ms/img", "16×16 FP16, T=197", "top-1 cls=258(deit_pso,2026-12-17 板测)",
     "docs/paper-data-2026-12-17/supp-board-1217.md", "top-1 cls=258 (deit_pso, board run 2026-12-17)"),
    ("vit",      281.0, "ms/img", "16×16 FP16, T=197", "与 DeiT 同一颗 bit 和固件,只换权重;top-5 与 golden 相同(2026-12-17 板测)",
     "docs/paper-data-2026-12-17/supp-board-1217.md", "same bit and firmware as DeiT, different weights; top-5 equals the golden (board run 2026-12-17)"),
    ("gpt2",     126.1, "ms/tok", "16×16 FP16 decode", "gpt2_pso;20 个 token 与 golden 相同;片上每 token 12,609,086 拍(交付固件加 -DTOKCYC,2026-12-17 板测)。MXINT8 那颗 gpt2_mx_pso 是 6,936,411 拍 = 69.4 ms",
     "docs/paper-data-2026-12-17/supp-board-1217.md", "gpt2_pso; 20 tokens equal the golden; 12,609,086 cycles per token counted on the chip (delivered firmware plus -DTOKCYC, board run 2026-12-17). The MXINT8 bit gpt2_mx_pso takes 6,936,411 cycles = 69.4 ms"),
    ("qwen",     115.5, "ms/tok", "16×16 MXINT8 decode", "llm_mx_pso(读口 512 位);8 个 token 与 golden 相同;片上每 token 11,553,701 拍(交付固件加 -DTOKCYC,2026-12-17 板测)。FP16 那颗 llm_pso 是 39,754,605 拍 = 397.5 ms",
     "docs/paper-data-2026-12-17/supp-board-1217.md",
     "llm_mx_pso (512-bit read port); 8 tokens equal the golden; 11,553,701 cycles per token counted on the chip (delivered firmware plus -DTOKCYC, board run 2026-12-17). The FP16 bit llm_pso takes 39,754,605 cycles = 397.5 ms"),
    ("resnet50", 33.37, "ms/img", "64×32 INT4, 1MB cache", "2 张图的预测与整数参考相同;3,337,232 拍/张(cnn_pso_p64w4rd512,2026-12-15 板测;INT8 的老配置 cnn_pso_p64 是 43.85 ms)",
     "formal/board/data-2026-12-15/resnet50_w4/run_summary.txt", "2 images, predictions equal the integer reference; 3,337,232 cycles/img (cnn_pso_p64w4rd512, board run 2026-12-15; the earlier INT8 configuration cnn_pso_p64 took 43.85 ms)"),
]

def fmt_measured(meas):
    """板上实测值怎么印:数值照表里记的原样(1.05、7.95、404),后面跟单位。命令行的结论和 GUI 的实测卡片都用这一个,
    免得一处印 1.05、另一处四舍五入成 1.1。"""
    return "%g %s" % (meas["ms"], meas["unit"])


def measured_for(model):
    """按模型 name 关键词匹配板级实测锚点。返回 dict(ms/unit/config/note/note_en/src)或 None(未知模型)。"""
    name = (model.get("name", "") if isinstance(model, dict) else str(model)).lower().replace("-", "").replace("_", "").replace(" ", "")
    for kw, val, unit, cfg, note, src, note_en in MEASURED_LATENCY:
        if kw in name:
            return {"ms": val, "unit": unit, "config": cfg, "note": note, "note_en": note_en, "src": src}
    return None

def measured_differs(meas, tin, tout, formats):
    """板上实测的那颗 bit 和报告选的是不是同一档。只比两样:阵列 Tin×Tout、精度(实测档名里的 INT8 / INT4 / FP16 / MXINT8
    对选中的格式键集合 formats)。返回 True = 看得出不是同一档(报告要注明两个数不能直接比);档名认不出来时返回 False。"""
    m = re.match(r"\s*(\d+)×(\d+)\s+([A-Za-z0-9]+)", meas.get("config", ""))
    if not m:
        return False
    key = {"int8": "int8", "int4": "int4w", "fp16": "fp16", "mxint8": "mxint8"}.get(m.group(3).lower())
    if (int(m.group(1)), int(m.group(2))) != (int(tin), int(tout)):
        return True
    return key is not None and set(formats) != {key}

# ============================ 逐算子标定(per-operator calibration)============================
#   下面的常数是在交付档(CNN Tout 32、transformer Tout 16,DRAM_DW 256)的 bit 上标定的;结构式本身来自 RTL,
#     在别的档位上要重新核对(docs/DSE-逐算子标定.md 第 5 节)。
#
#   标定数据 = 交付 bit 上的【硬件/固件计数器原始拍数】,不是墙钟、不是 ms(ms 受 CYC_PER_MS 影响):
#     CNN   :acc_vgg16_pc_t32 / mbv2_vpad 的 `TCLKRAW` conv_cyc / dw_cyc / pool_cyc(硬件计数器 reg34-37/reg25)
#     DeiT-S:acc_deit `-DPROF -DPROF_SPLIT`(把注意力的 QK^T / AV 从投影里分开、把 GELU 从残差加里分开计,
#             混在一起标出来的系数换个 head 数就不对)
#     Qwen  :acc_qwen `-DPROF` 的 `[RAWcyc]`(本来就有 attn-proj / ffn / lm-head 三分)
#     全部 golden 逐位不变(DeiT cls=258 logit 8.76;Qwen 8 token 12095,13,1084,374,279,7772,3283,304)。
#     原始日志/复算脚本:models/verify_calib.py(`python models/verify_calib.py` 打逐算子+逐模型误差表)。
#
#   形式上的规矩(不是随便乘个数):
#     - 有 ≥2 个独立形状的实测点时,改【结构式】(roofline 的哪一边、带宽/效率参数),不加自由系数;
#     - 只有 1 个点时,才用一个标定系数,并在下表里写明它是在哪个配置上测的(换档要重测)。
#   开关:环境变量 DSE_RAW=1(或 DSE_CALIB=0)→ 全部回到未标定的纯结构估算,用于对比/复现旧数。
CALIB_ON = (os.environ.get("DSE_RAW", "") not in ("1", "true", "yes")
            and os.environ.get("DSE_CALIB", "1") not in ("0", "false", "no"))

#   ---- convint8(conv/fc,INT8)----
#   在纯 PS 平台上按四组逐层墙钟重写(docs/DSE-逐算子标定.md §5.4.11):一层 = 条带数 × 权重批数 次调用,每次调用
#     要装激活的调用    W/BW + max(F + max(0, A/BWA − F/G), (A + O + R)/BWO) − OVL·min(F, W/BW)
#     激活在缓存里的调用 max(F, W/BWR, (O + R)/BWO) + (1 − OVL)·min(F, W/BWR)
#     每读进来一段激活   max(0, SEG − SEG_HIDE·w);每次调用 CALL
#   F = 阵列拍数,G = 这次调用的输出通道组数,W / A / O / R = 这次调用的权重 / 激活 / 输出 / 残差字节(带宽随 DRAM_DW 缩放)。
#     CAL_CONV_BW          要装激活的调用里权重搬运的速率:板上这类调用的算子时间 ≈ 阵列拍数 + 权重搬运(先装权重再算)
#     CAL_CONV_BW_ACT      激活边搬边算:第一个输出通道组要等激活一行一行搬进来(256 → 64 这种输入大、输出组少的 1×1 层由它定)
#     CAL_CONV_BW_OUT      激活 + 输出 + 残差的搬运速率(高分辨率的 1×1 层和带残差的层由它定)
#     CAL_CONV_OVL         权重搬运和计算能重叠的比例;两种调用用同一个(没重叠上的是 1 − OVL)
#     CAL_CONV_BW_REUSE / _T64  激活在缓存里的调用:权重边装边算的速率,Tin ≤ 32 的阵列 / Tin ≥ 64 的阵列各一个
#     CAL_CONV_SEG / SEG_HIDE  读进来一段激活(一行 × 一个输入通道组)的固定延迟,这一行自己的 w 拍能藏掉 SEG_HIDE·w
#     CAL_CONV_CALL        每次调用的固件开销(配寄存器、轮询、缓存维护;板上墙钟 − 算子计数 1,190 ~ 1,690 拍)
#   定式的依据(docs/DSE-逐算子标定.md §5.4.11 / §5.4.12):
#     · 只调用一次的层也要算权重搬运,不能假设它藏在计算里(ResNet-50 在 64×32 + 1 MB 上大部分层只调用一次)。
#     · 板上两档缓存的逐层计数器:同一层不管切成 1 / 2 / 3 / 8 批,权重 DMA 拍数(dw)和算子拍数(fd)几乎不变
#       (conv8 109,247 / 109,198),多出来的只是调用(墙钟每次约 1,200 拍);同一颗 64×32 bit 上 VGG-16 按 512 KB 切批比 1 MB 慢 4.5%。
#       所以两种调用共用一个重叠比例 OVL(若「激活在缓存里的调用」权重更快、重叠更少,批越多会估得越快,与板上相反),
#       批数照固件算(见 layer_cost)。
#     · BWR 按阵列 Tin 分两个(32×32 上后几批权重的计数器约 25.7 B/拍;64×32 上约 22 B/拍)。
#     · 常数用五组逐层(含 VGG-16 64×32 + 512 KB)+ MobileNetV2 + ResNet-20 一起按「整网偏差最大值 + 0.3 × 逐层平均」拟合。
CAL_CONV_BW = 21.5
CAL_CONV_BW_ACT = 18.0
CAL_CONV_BW_OUT = 27.0
CAL_CONV_OVL = 0.25
CAL_CONV_BW_REUSE = 34.0
CAL_CONV_BW_REUSE_T64 = 26.0
CAL_CONV_SEG = 30
CAL_CONV_SEG_HIDE = 1.3
CAL_CONV_CALL = 1500
#   上面这组式子的值恰好是整数时,浮点算出来常常落在它下面一点,int() 少 1 拍:MobileNetV2 的 classifier
#     (fc 1280→1000,8×16、64 KB、DRAM_DW 128)式子是 257,666,浮点给 257,665;ResNet-50 l4b1_c2 是 519,265 / 519,264。
#     层表 × 档位网格上 52 处,随机形状上约 0.35%(Lean 对拍,docs/Lean查出并解决的问题.md 第 7 节 D5)。
#     所以 _compute_conv 先用浮点算,离整数很近时再用分数精确算一遍(_conv_calls;_dec 把常数按十进制写法变成分数)。
_DEC = {}


def _dec(x):
    """标定常数(20.0、0.1、1.3 …)按十进制写法变成分数;按值缓存,拟合脚本改了常数也跟着变。"""
    q = _DEC.get(x)
    if q is None:
        q = _DEC[x] = Fraction(repr(x))
    return q
#   INT8 卷积的激活缓存:RTL 参数 DAT_BUF_LOG2BITS = 20(128 KB),不随权重缓存那个旋钮变。一层的输入装不进去就按行分条带。
CONV_DAT_BUF_BYTES = 1 << 17
#   ---- depthwise ----
#   DW_BYTES_PER_CYC = 22.33 用纯 PS 板上 dw_cyc 标定(6.014 MB / 282,370 拍;2026-12-09 重标,原来 23.2 是 PL 平台的 272,006 拍)。规格里写成 type:"conv" + depthwise:true 的层
#   由 _normalize_layer_type 归到这个分支。
#   ---- pool ----
#   ⚠结构式本身按【2×2 stride2】写死(hout=⌈h/2⌉),GAP 是外推;pool 只占整模型 1% ~ 2%,
#     ±11% 对整模型约 ±0.2%,不值得为它加自由参数。
#   标定用纯 PS 平台上的三个点(每张图):VGG-16 pool_cyc 18,919、MobileNetV2 11,861、ResNet-50 两档约 142,000
#     (3×3 s2 maxpool + 7×7 GAP)。三点要的系数 1.78 / 2.23 / 1.96(纯 PS 上池化比 PL 平台慢 5% ~ 23%,迁移记录 §4b),
#     取让 VGG-16 和 MobileNetV2 两头偏差一样大的 1.98:+11% / −11%,ResNet-50 约 +1%。
CAL_POOL_K = 1.98
#   ---- matrix 的 proj(FP16 大矩阵投影)----
#   四点:DeiT-S 的 48 个 proj + patch-embed + head(token=197,板 18,792,398 拍)、
#         Qwen2.5-0.5B decode(token=1)的 attn-proj(3,660,785)/ ffn(23,656,391)/ lm-head(10,108,020)。
#   形式 = roofline max(MAC floor / 阵列效率, 权重 + 激活流量 / 带宽)。两个参数跨 token=1 和 token=197
#   (形状差 100 倍)的四个点,残差 +1.3% / −5.4% / +4.2% / +5.7%。投影的计数里不能混进注意力的 QK^T / AV,
#   否则换成 token=1 的解码形状就系统性偏。
CAL_MTX_EFF = 0.87      # 阵列有效利用率(compute-bound 侧:DeiT proj)
CAL_MTX_BW  = 25.5      # B/cyc,matrix 引擎权重流有效带宽(DMA-bound 侧:Qwen decode 三点)
#   ---- attention 的 QK^T / AV ----
#   一点:DeiT-S(板 3,178,134 拍 = 12 blk × 6 head × 2 个矩阵乘)。MAC floor / 板上 = 0.44,
#   明显低于 proj 的 0.87 —— 与"TRP QK^T 被共享读 fabric 饿死数据口"的板上现象一致(转置 + 短 stripe)。
CAL_ATTN_EFF = 0.44
#   解码一步(查询行 = 1)时每个头每次 QKᵀ / AV 调用的固定拍数。2026-12-09 起按「注意力轮询」直接量(-DQKAVSPLIT,
#   formal/board/data-2026-12-09/board_inv/qkav_split.py):交付的纯 PS llm_mx_pso(MX 固件)和 llm_pso(FP16 固件)上,
#   Qwen 解码上下文 5..11 每 token 的 QKᵀ + softmax + AV 轮询 381,660 / 383,013 拍(两种固件差 0.35%),
#   减去标定版式子本身的 52,488 拍、摊到 672 次 QKᵀ / AV 调用 = 490 / 492,取 491,两种固件同一个常数。
#   以前的 509(混合平台)和 12-09 白天的 720 / 502 是拿 RAWcyc 的 qkav(= p_mvm − 三个投影窗口)拟合的:那个差值里还有
#   argmax 在 softmax 引擎上的 26.6 万拍,并扣掉了投影窗口里不进 p_mvm 的时间,不是注意力本身(2026-12-09-board-investigations.md §1)。
#   argmax 引擎那一块现在只记在每 token 的 CPU 常数里(层表 cpu_per_token)。GPT-2 上没有按同一口径量过(§5.4.7 的失败留出仍在)。
CAL_DEC_MVM_CALL = 491
#   ---- softmax ----
#   结构:每个 block 是 heads 个 token×token 矩阵,Tout 取搜索值。
#   一点:纯 PS 平台的 DeiT-S(B5 最终 head 的 deit_pso,-DPROF_SPLIT 拍数级,softmax 675,453 拍 / 张,12 blk)。
#     K = 0.685 × 675,453 / 794,100 = 0.583(0.685 是同一结构式在 PL 平台 758,257 拍上的值,按两次计数之比换算)。
CAL_SM_K = 0.583
#   ---- ln / rmsnorm ----
#   RTL(src/operator/ops/ln/stage1/ln_stage_1.v,stage 2 同样):T = 1 且各通道组连续时读 DMA 走「KV 模式」,
#   所有通道组连成长突发;T ≥ 2 时每个通道组单独一笔 T 拍的突发,stage 1、stage 2 各读一遍。ln_ctrl_top 把 token 方向
#   按 128 切段,每段重跑 stage 0 ~ 2。所以按段算(chg = ⌈chin/Tout⌉):
#       每段(≤ 128 个 token,本段 Ts 个)= D + chg·(c + e·[Ts ≥ 2]) + 4a·chg·Ts
#   `c` = 每个通道组的 DMA 建立开销,`e` = 非 KV 模式每组多出的读突发,`d` = 每段固定,`4a` = 每组每 token。
#   2026-12-09 在纯 PS 的七个 Tout 16 锚点上拟合(三个解码、DeiT T = 197、三个预填充 T = 5 / 6 / 10;全部 poll-only 粒度,
#     与板上 p_rms / p_lnp 同口径;formal/board/data-2026-12-09/board_inv/ln_fit.py):七点 −1.1% ~ +1.5%;
#     Tout 8 的两个锚点(GPT-2 解码 −2.4%、预填充 T = 5 −3.6%)和两遍 LN 扫描(各 60 个形状,平均 2.6% / 5.3%)当留出。
#   以前的三参数式(a = 0.6254、c = 26.41、d = 117.7,没有 e)只在三个 T = 1 点和 DeiT 上标过,2 ~ 几十个 token 的 LN
#     整体偏低 11% ~ 22%(GPT-2 预填充 T = 5 −19.7%、Tout 8 −22.4%;2026-12-09-board-investigations.md §2)。
#     更早的常数项写死形式(CAL_LN_B = 1096 ≈ c·56 + d)在 chin 小的形状上成倍偏高(DSE-逐算子标定 §1.5.3),
#     PL 平台的常数在纯 PS 上偏 +20% ~ −30%(§5.4.11 ③)。
CAL_LN_A, CAL_LN_C, CAL_LN_E, CAL_LN_D = 0.55675, 27.10, 10.57, 100.9   # 4·a = 2.227 拍 / 通道组 / token
LN_SEG = 128             # ln_ctrl_top 的 token 段长(AXI_BURST_LEN)
CAL_LN_B = 1096          # 现行公式不用它(用 A/C/E/D);留给引用它的文档 / 脚本
#   ---- elementwise(FP16 流式)----
#   在纯 PS 的 llm_pso(B5 最终 head)上用 acc_qwen.c -DELEMBENCH 直接量逐元素引擎的单次调用
#     (formal/board/data-2026-12-06/calib/elembench_llm_pso.txt:84 个点 = 3 种模式 × 解码长度 16 ~ 151,936 的新旧两种调用形状
#     + 8 种多 token 形状;aivado_build/lean_tools/elem_bench_fit.py),按 RTL 的遍历(通道片 × 行 × 拍)写成
#       一次调用 = CAL_ELEM_CALL + 每拍 · 拍数 + CAL_ELEM_LINE · 行数
#     一拍 = Tout 个元素;拍数 = ⌈cin/Tout⌉ · token;行数 = 解码(token = 1)时固件按一个通道片、一行长突发发(337ab21f),是 1,
#     多 token 时每个通道片一行,是 ⌈cin/Tout⌉。三种模式各自最小二乘(相对误差):
#       加 / 乘(mode 0 / 2,两路读一路写):每拍 2.00、每行 28.3、每次 73   —— 30 个点最大 8.6%,平均 2.7%
#       查表(mode 3:silu·mul、GELU / gelu_new):每拍 2.95、每行 27.4、每次 71 —— 最大 14.3%(Qwen 预填充 17 × 4,864),平均 3.1%
#     每拍 2.0 = 两路读各一拍(读口是瓶颈);查表多出来的是查表口(B5d 四份表、每周期 8 个 lane)。
#     解码时若按 48 个通道片、每片 1 拍突发发,每个元素 1.96 拍(正是「每行 28 + 每拍 2」),所以固件按一行长突发发:
#     GPT-2 残差加 30,942 → 6,455 拍(DSE-逐算子标定 §5.4.11 ②)。
#   DeiT 的 elemadd 计数器里混着 RED_MAX 拆开归约后的部分和加,所以部分和加也要建模(下面 RED_MAX_DEFAULT)。
CAL_ELEM_CALL = 72
CAL_ELEM_LINE = 28.0
CAL_ELEM_BEAT = 2.00
CAL_ELEM_BEAT_LUT = 2.95
#   投影的归约长度超过固件的 RED_MAX 时,固件把归约切成 ⌈cin/RED_MAX⌉ 段,后面每一段的部分和用一次逐元素加加回去
#     (acc_gpt2.c / acc_qwen.c / acc_gemma.c 的 mvm_f2w,RED_MAX = 512;交付的 DeiT 固件 -DRED_MAX=320,层表的 proj 层写 red_max)。
#     这部分算在投影那一层里(返回值的 split_add 单独给出);MX 算子不切归约,不算。
RED_MAX_DEFAULT = 512


def elem_call_cycles(cin, tokens, tout, lut=False):
    """逐元素引擎一次调用的拍数(标定版):cin 个通道 × tokens 个 token,一拍 Tout 个元素。"""
    beats = ceil_div(cin, tout) * tokens
    lines = 1 if tokens <= 1 else ceil_div(cin, tout)
    return CAL_ELEM_CALL + (CAL_ELEM_BEAT_LUT if lut else CAL_ELEM_BEAT) * beats + CAL_ELEM_LINE * lines
#   ---- CPU 编排胶水(整模型才有,单算子没有)----
#   板上实测占比:VGG16 6.9% / MobileNetV2 10.0% / DeiT-S 8.2% / Qwen decode 5.5%。
#   它是 CPU 摆 CSR + 等 done + 层间搬运,与算子无关,故不进 layer_cost,只在整模型汇总时加。
CAL_GLUE_FRAC = 0.08

#   逐算子标定后的实测误差(models/verify_calib.py 复算):见 docs/DSE-逐算子标定.md。


def _elem_is_lut(layer):
    """单目查表(ELEM mode 3):GELU / gelu_new,层表里写成 op = gelu,或名字以 gelu / _act 结尾(Gemma 的激活也走同一张表)。"""
    if str(layer.get("op", "")) in ("gelu", "lut"):
        return True
    n = str(layer.get("name", "")).lower()
    return n.endswith("gelu") or n.endswith("_act")


# 结构化 cost model(从 RTL FSM 推导,非经验拟合)
#   方法论:读 fsm_dat.v/fsm_wt.v/各算子 FSM 的循环嵌套 + 流水级数 + DMA burst,
#   每个系数都对得上一个 RTL 构造。用 Verilator harness 包真 CONV_FSM_i8 验证过纯计算下界
#   (12/13 点 cycle 级吻合)。bench 数据只用来【验证】(不是拟合)+ 反读少数 DMA 时序常量。
#
#   核心真相(roofline):latency = max(compute_floor, dma_cycles)
#     - compute_floor:阵列满载的纯计算拍(循环积 + 流水填充),结构精确。
#     - dma_cycles:权重/激活从 DRAM 搬入的拍数(每 tile 一次 AXI burst 握手)。
#     像素多 → compute 藏住 DMA(compute-bound);像素少/FC(1像素)→ DMA-bound。
#   纠正旧结论:早先"DMA 完全被隐藏→latency=compute"对 FC 是错的。bench 实证 FC 的
#     fsm_dat≈dma_wt(767≈718,18509≈18506...)→ FC 是权重 DMA 带宽瓶颈,FSM 在等权重。
#     「每 tile 37.4 拍」这类经验式能对上,是因为 37.4 正是每 tile 的权重 DMA 拍数,不是计算成本。
CAL_POLL = 3500.0              # CPU 轮询/配 CSR 固定开销(墙钟才有,加速器视角无此项)
WT_BYTES      = 1               # INT8 权重 1 字节(convint8:conv/fc)
ACT_BYTES     = 1               # INT8 激活 1 字节(convint8:conv/fc)
#   FP16 算子(elem/matrix 家族)数据/权重每元素 2 字节 —— DMA 估算按此,不用 INT8 的 1 字节。
FP16_BYTES    = 2               # elem/matrix(FP16)每元素字节
#   elem 私有档常量(RTL 可指,ELEM_defines.vh)——elem 是 FP16 流式算子,AXI beat = Tout 个 FP16 元素:
EL_BURST      = 32             # elem AXI burst 拍数(ELEM_defines.vh 的 AXI_BURST_LEN)
CONV1D_TIN    = 21            # Filter 1D-conv MAC 组宽(每组 21-tap FP16 MAC,ELEM_defines.vh 的 CONV1D_Tin)
FILT_MAC_PIPE = 7             # Filter FP16FP16_MAC_21ACC 流水级 = clog2(21)+1+1(ELEM_defines.vh 的 FP16FP16_MAC_21ACC_DELAY)
EL_PIPE       = 5             # ElementWise 浅流水:FP16 op(1)+out_vld(1)+credit FIFO(3)

# ---- 结构常量(RTL 可指)----
#   CONV_FILL:脉动阵列 fill+drain,= Add_Tree_Delay+DSP_Delay+Systolic_Delay(Systolic_TOP.v:45-46)。
#     深 reduction(Rt≥3)时 harness 实测有效 fill=7;浅 reduction 有气泡(未建模,极小层偏差)。
CONV_FILL       = 7            # 深 reduction 的有效流水填充(Verilator harness 实测,Rt≥3)
#   convint8 roofline:latency = compute_floor + DMA_OVERLAP_MISS·dma_wt。
#     实测 (fsm_dat - compute_floor)/dma_wt ≈ 0.85 在 conv+fc 全部一致 → 权重 DMA 仅 ~15% 被
#     计算藏住,85% 暴露。这是真实的 prefetch/compute 部分重叠比(不是纯 max,也不是纯串行)。
DMA_OVERLAP_MISS = 0.85       # 未被计算藏住的权重 DMA 比例(conv+fc 一致,bench 反读)
#   DMA_BW_CYC_PER_ELEM:权重 DMA 每元素拍数 = 1/(每拍搬入元素)。fc(权重连续大块)~0.30 干净;
#     conv 因 k²/分块 burst 碎片实际略高(~0.33 且有 ±20% DRAM 时序残差,见下)。取 0.33。
DMA_BW_CYC_PER_ELEM = 0.33    # 权重字节→拍(bench 反读;含 AXI burst,DRAM_DW=128 档)

# ---- DMA 填充延迟(startup fill)结构分解(按 rdma/fill 路径的 RTL 数出)----
#   不用按算子拟合的魔术数。每个算子的填充 =
#     流水握手级(RTL 数出) + 填充次数 × T_DDR_ACT(唯一可测的 DRAM 行激活延迟)。
#   填充次数由结构判定:读几条流(数据/权重)× 是否每 pass/每 tile 重读(见各算子)。
#     softmax 3 趟串行都重读内存(SOFTMAX_TOP.v 的 rdma_start = 三个 start 相或)、pool 每输出行重填 ping-pong
#     (POOL_2D_DAT_IN_DEP=2*burst)、LN 4 次填充(γ/β + stage1/2 各读一遍输入)。
T_DDR_ACT = 32                # DRAM 行激活/往返延迟(拍)。唯一测量参数,softmax 3-趟同构探针定标≈32。
                              # 结构上 = 从发 AXI 读到首拍数据回;板级 DDR tRCD/tRAS 一类,非纯静态。
#   流水握手级(全 RTL 可指):matrix start_shift(3,s_CONV_CTRL_TOP.v:237)+ buf_rd(4) + MAC(8) +
#     CACC(2) = 17;convint8 buf_rd(4)+MAC(13)+CACC(2)=19。systolic prime = Tout+1。
MTX_PIPE   = 17               # matrix(mvm/softmax/ln)流水握手级(RTL 数出)
CONV_PIPE  = 19               # convint8(conv/fc)流水握手级(RTL 数出)

# ---- 片上缓存容量(RTL 可配 WT_BUF_LOG2BITS;决定"一次能跑多大权重块")----
#   权重块约束由缓存容量结构算出(不是拍常数):cin×cout_tile×WT_FP16_BYTES ≤ 权重缓存。
#     实测边界完美对上:matrix 8KB → 4096 FP16 元素;64×64=4096 临界挂死、32×32/96×8 跑通。
WT_FP16_BYTES     = 2         # matrix/FP16 权重每元素字节
#   matrix 的权重缓存 = 2^s_WT_BUF_LOG2BITS 位。RTL 默认 16(8 KB),交付的 ViT / DeiT / Qwen 构建传 17(16 KB,
#   见 build_deit/qwen_from_src.tcl);按 8 KB 算会过度分块,投影延迟高估约 2 倍。
MTX_WT_BUF_BYTES  = (1 << 17) // 8   # 16KB(部署 s_WT_BUF_LOG2BITS=17;对齐板验 transformer build)
PROJ_F2W_SLOPE    = 1.41      # proj(大矩阵 MVM-f2w)斜率,DeiT-S 板验定标(≠单头 mvm 的 3.043,见 proj 分支注释)
CI8_WT_BUF_BYTES  = (1 << 20) // 8   # convint8 权重缓存 = WT_BUF_LOG2BITS(20) → 128KB(RTL 默认)

# ---- Genesys2(XC7K325T)BRAM 预算(GUI 档位 + routing 余量约束)----
#   总 BRAM = 445×36Kb = 2002KB ≈ 1.95MB。可用按 60-70%(留 routing 余量,不能 100% 占满)。
GENESYS2_BRAM_KB  = 445 * 36 // 8        # 2002 KB(XC7K325T,445 个 RAMB36)
BRAM_USABLE_FRAC  = 0.70                  # routing 余量:所有算子缓存总和 ≤ 70%×总量
BRAM_BUDGET_KB    = int(GENESYS2_BRAM_KB * BRAM_USABLE_FRAC)   # ≈1401KB 缓存总预算
#   GUI 单 buffer 档位(2 的整数倍,log2bits → KB):16/32/64/128/256KB。
BUF_TIER_KB       = [16, 32, 64, 128, 256, 512, 1024]   # 单算子权重/数据缓存可选档(2^n);512KB/1MB64×32 深层单组权重 147KB,批处理/权重驻留需 1MB 装多组(VGG16 板验)

# 搜索空间(可命令行覆盖)
#   阵列档位按目标硬件的资源自动定上限,不写死成一张表:
#     Tout 从 TOUT_MIN 起按 2 的幂往上枚举(8、16、32、64、…),Tin 取 [Tout, 2·Tout] 里的 2 的幂(且 ≥ TIN_MIN);
#     成本(LUT、DSP)随档位单调增,所以第一档连最小阵列(Tin=Tout)都过不了预算就停 —— 上限由板子决定,
#     ZCU102 上 INT8 停在 Tout=32(64×32 用掉 2,189/2,520 DSP,64×64 约要 4,237),FP16 停在 Tout=16。
#     这两个名字保留成【可选的覆盖】:None = 自动;GUI 的 DSE 对话框 / 别的脚本给一张表就只搜表里的档。
TOUT_CHOICES  = None
TIN_CHOICES   = None
TOUT_MIN      = 8
TIN_MIN       = 16              # RTL 的 base_Tin 档从 16 起用(交付 bit 里没有 Tin=8);想搜 Tin=8 就改这里
TOUT_LIMIT    = 4096            # 只防死循环;任何真实预算都远到不了
BUF_CHOICES   = [65536, 131072, 262144, 524288, 1048576]   # 64/128/256/512KB/1MB(512KB/1MB批处理/权重驻留)
DRAM_DW_CHOICES = [32, 64, 128, 256]

# ============================ ZCU102 资源预算(Phase-1)============================
#   未标定的档位用的粗模型,两个点来自本仓库的综合实测:
#     - 32×32 INT8 conv(VGG/ResNet 板验 bit): LUT≈117K(42.7%)、DSP≈570、BRAM≈90 tile。
#     - 16×16 FP16 matrix(ViT/DeiT/Qwen 板验 bit): LUT≈193K(70.5%)、DSP≈552、BRAM≈170 tile。
#   由这两点标定"PE 阵列成本随 Tout² 线性 + 基座"的分精度模型 → 天然解释:
#     32×32 INT8 装得下(CNN),32×32 FP16 装不下(4× PE ≈ 590K LUT ≫ 274K)→ transformer 被卡到 16×16。
ZCU102_LUT   = 274080          # xczu9eg CLB LUT 总量;--board / --lut 会改这个值(set_board),名字保留是为了别的脚本照旧能 import
ZCU102_DSP   = 2520
ZCU102_BRAM_TILE = 912         # RAMB36(每 36Kb);ViT bit 实测 170、CNN 90

# 预算是参数(--board / --lut)。成本模型只在 ZCU102 的 bit 上标定过(docs/DSE-逐算子标定.md),换板子时 LUT 估算照用同一套,
#   结论要当成相对比较看;SoC 能寻到的权重窗口(1 GiB)是 ZCU102 这套 SoC 的,别的板子另说。
BOARD = "ZCU102"
BOARDS = {
    "zcu102":   ("ZCU102",   274080, 2520, 912, True),    # xczu9eg-ffvb1156-2-e,交付的 bit 都在这块板上
    "genesys2": ("Genesys2", 203800,  840, 445, False),   # xc7k325t,仓库有板级移植(fpga/genesys2)
}


def set_board(name=None, lut=None):
    """换预算。name 取 BOARDS 里的键;lut 直接给 LUT 总量(名字记成「自定义」)。返回 (名字, 是否标定过)。"""
    global BOARD, ZCU102_LUT, ZCU102_DSP, ZCU102_BRAM_TILE
    cal = True
    if name:
        if name.lower() not in BOARDS:
            raise SystemExit(T("dse: 不认识的板子 %r(认识的:%s;别的板子用 --lut <LUT 总量>)",
                               "dse: unknown board %r (known: %s; for other boards use --lut <total LUTs>)")
                             % (name, ", ".join(sorted(BOARDS))))
        BOARD, ZCU102_LUT, ZCU102_DSP, ZCU102_BRAM_TILE, cal = BOARDS[name.lower()]
    if lut:
        BOARD, ZCU102_LUT, cal = T("自定义(%d LUT)", "custom (%d LUT)") % lut, int(lut), False
    return BOARD, cal
SOC_BASE_LUT = 50000           # RISC-V + 互联 + 外设(与阵列无关的基座,实测 LLM/CNN 都跑 100MHz 同款 CPU)
LUT_BUDGET_FRAC = 0.85         # routing/timing 余量:阵列+基座 ≤ 85%×总量(32×32 FP16 才会被判不下)
#   分精度【每 PE LUT 成本】+ 算子基座(由上面两实测点反解):
#     INT8 conv @Tout32: 40000 + 32²×75 = 116800 ✓;  FP16 matrix @Tout16: 60000 + 16²×520 = 193120 ✓
#   两实测点反解(总 SoC LUT = SOC_BASE + OP_BASE + Tout²×PE_LUT):
#     INT8 @32: 50000+5560+32²×60 = 117000 ✓(CNN 板验 117K);FP16 @16: 50000+40600+16²×400 = 193000 ✓(ViT 板验 193K)
#     外推 FP16 @32: 50000+40600+1024×400 = 500200 ≫ 0.85×274K=233K → 排除,与"32×32 FP16 上不了 ZCU102"一致。
PE_LUT = {"int8": 60, "fp16": 400}             # 每 PE 的 LUT(FP16 MAC ≈ 6.7× INT8)
OP_BASE_LUT = {"int8": 5560, "fp16": 40600}    # 算子非阵列基座(FSM/DMA/buffer 控制)

# 融合算子的每调用开销(板上实测,不是拟合),MobileNetV2:
#   融 11 对 + CSR 写裁剪 = 1,029,987 拍 vs 基线 1,127,308 拍;calls 63 -> 164。
#   拆出来 (conv_cyc 增量 + csr+poll 增量)/多出的调用数 = 837 拍/次。
#   这笔开销是 DMA 建立延迟 + 流水线灌/排,CSR 写只占其中一小部分
#   (裁剪后 csr+poll 从 ~78k 降到 21,669 拍,总时间只少 0.34ms)。
# depthwise / 融合路径的有效带宽(板上实测,不是标定猜的):
#   17 个 dw 层流量 6.014MB / 板上 dw_cyc。2026-12-09 起用纯 PS 的 cnn_pso_pdw 上的 282,370 拍 → 22.33 B/拍
#   (formal/board/data-2026-12-09/board_exp/refit_constants.py,分支 mx512d 8b6b8dad,日志 e1_mbv2_pdw.log;12-06 同一颗 bit 量到 280,100,
#   run 间差 0.8%)。原来的 23.2 是 2026-09 PL 平台 zcu102_cnn_dw.bit 上的 272,006 拍,在纯 PS 上低估 3.7%。
#   这是纯顺序流,全模型里最高效的一类访存(全模型均速只有 15.6 B/拍)。
DW_BYTES_PER_CYC = 22.33
PARAM_ROW_B      = 160          # 每通道组的 requant 参数行(5 拍 × 32B)

FUSE_CALL_OVHD = 837

# 融合【什么时候划算】:收益随空间面积走(省的字节 ∝ hout²·cout),
#   代价随通道组数走(NG·837)。MobileNetV2 里两者【反向】——56×56 只有 5 组、7×7 有 30 组,
#   所以小空间层融合是【净亏】的。板上单对实测:
#     L6  56×56 NG=5  -> -19,209 拍(赚)
#     L21 14×14 NG=12 -> +10,046 拍(亏)
#     L42 7×7   NG=30 -> +17,676 拍(亏)
#   全融 15 对(10.79ms)反而比只融 11 对(10.64ms)慢。固件用 -DFUSE_MIN_HOUT 设门槛。
#   ⚠ 单点【不可外推】:单融 L21 算亏,但把 14×14 那批整体加进去反而赚 —— 只有整体扫描可信。
FUSE_MIN_HOUT_DEFAULT = 14


def model_precision(model):
    """由层类型判定整网走哪套阵列/精度:有 conv/convint8/fc → int8(CNN);mvm/proj/matrix → fp16(transformer)。"""
    for l in model["layers"]:
        if l["type"] in ("conv", "convres", "fc", "convint8"):
            return "int8"
    return "fp16"

# ============================ 硬件成本(LUT)标定 ============================
#   粗模型 `SOC_BASE + OP_BASE[prec] + Tout²·PE_LUT[prec]` 只数一套阵列、按方阵算 PE,多挂一个算子或 Tin ≠ Tout 时
#   偏差 15 ~ 23%。标定版是【SoC 基座 + 加速器面积】,原料全部是报告文件:
#     基座 = 整片 post-route − 加速器 OOC(同一宏集)。
#   ⚠ 口径:整片是 post-route、加速器是 post-synth OOC,两者不是同一阶段,所以基座是工程估计。
#   按纯 PS 平台(fpga/zcu102_psddr,没有 MIG)和 B5 之后的 RTL 重标(报告在 formal/board/data-2026-12-06/b5cnn/reports/):
#     int8 由 cnn_pso_p32 反解 16,479;留出的 cnn_pso_pdw 反解出 16,471(差 8),cnn_pso_p64 是 16,556。
#     fp16 由 llm_pso 反解 17,499。
#     PL DDR4 / MIG 平台的基座大得多(int8 25,370、fp16 23,570,MIG 那一套约 9K LUT),不能沿用;
#     见 models/verify_hwcost.py 里 2026-09 那一批的复算。
#   复算和误差表:`python models/verify_hwcost.py`。
CAL_SOC_BASE_LUT = {"int8": 16479, "fp16": 17499}
#   加速器(算子 + pool + 两个 crossbar + width resizer)整体面积,OOC 实测(ooc_acc_top.tcl 的配置,B5 最终 head):
CAL_ACC_LUT = {
    ("int8", 32, 32): 91406,      # ooc_acc_cnn_t32_util.rpt
    ("int8", 32, 64): 112287,     # ooc_acc_cnn_t64_util.rpt
    ("fp16", 16, 16): 157330,     # ooc_acc_llm_t16_util.rpt
    #   FP16 8×8 没有 OOC:用同一天(12-06)、同一棵树建的纯 PS 整片 llm_t8_pso 的 post-route 减 fp16 基座反解
    #   (formal/board/data-2026-12-06/calib/reports/post_route_util_llm_t8_pso.rpt,107,226 − 17,499)。
    #   这一点按构造在样本内;留出核对是 12-16 重建的 deit_t8_pso(C_LUTeq 估 396,248.5、实 398,555.5,−0.58%),
    #   见 models/verify_hwcost.py 的「Tout 8」那一段。
    ("fp16", 8, 8): 89727,        # post_route_util_llm_t8_pso.rpt − CAL_SOC_BASE_LUT["fp16"]
}
#   带额外算子的整档加速器面积,也 OOC 实测过的就直接查表(比"基础档 + 单算子面积"更准)。
#   键 = (精度, Tout, Tin, 排序后的额外算子元组)。
#   「算子面积可以相加」是量过的(2026-09):acc_cnn_t32 90,826 + Depthwise_acc 单算子 33,638 = 124,464,整档综合 125,291
#     (差 0.66%)。整档实测过的就直接查表。
CAL_ACC_LUT_WITH_OPS = {
    ("int8", 32, 32, ("depthwise",)): 125897,   # ooc_acc_cnn_t32_dw_util.rpt
}
#   int8 两点拟合 a·PE + b(PE = Tout×Tin)。只在实测覆盖的 PE 区间内插值使用 ——
#     区间外(比如 64×64=4096 PE)没有任何实测背书,**退回粗模型**,免得靠外推改变
#     DSE 的"装不装得下"判定。
CAL_ACC_INT8_A, CAL_ACC_INT8_B = 20.39, 70527   # 过 cnn_t32 / cnn_t64 两点
CAL_ACC_INT8_PE_RANGE = (1024, 2048)
#   额外挂载/替换的算子面积(OOC 实测,2026-09 的 RTL;单算子没有随纯 PS / B5 那批重标):
CAL_OP_LUT_ADD  = {"depthwise": 33638}    # fpga/ooc/ooc_dw_util.rpt
CAL_OP_LUT_SWAP = {"convdw": 114625}      # fpga/ooc/ooc_convdw_util.rpt(替掉 convint8)
CAL_OP_LUT_BASE_CONVINT8 = 79354          # fpga/ooc/ooc_ci8_util.rpt(算替换差额用)


def acc_lut_calibrated(prec, tout, tin, extra_ops=(), swap_op=None):
    """加速器侧 LUT(不含 SoC 基座)。查得到实测就用实测,查不到按覆盖范围内插,再不行返回 None。"""
    #   整档实测优先(含额外算子的那种),其次基础档实测,最后才是区间内插
    wkey = (prec, int(tout), int(tin), tuple(sorted(extra_ops)))
    if not swap_op and wkey in CAL_ACC_LUT_WITH_OPS:
        return float(CAL_ACC_LUT_WITH_OPS[wkey])
    key = (prec, int(tout), int(tin))
    base = CAL_ACC_LUT.get(key)
    if base is None and prec == "int8":
        pe = int(tout) * int(tin)
        lo, hi = CAL_ACC_INT8_PE_RANGE
        if lo <= pe <= hi:
            base = CAL_ACC_INT8_A * pe + CAL_ACC_INT8_B
    if base is None:
        return None
    total = float(base)
    if swap_op in CAL_OP_LUT_SWAP:            # 融合算子替掉 convint8
        total += CAL_OP_LUT_SWAP[swap_op] - CAL_OP_LUT_BASE_CONVINT8
    for op in extra_ops:
        total += CAL_OP_LUT_ADD.get(op, 0)
    return total


def soc_lut_cost_calibrated(prec, tout, tin, extra_ops=(), swap_op=None):
    """整片 SoC 的 LUT 估算(标定版)。覆盖不到的配置返回 None,由调用方退回旧式。"""
    acc = acc_lut_calibrated(prec, tout, tin, extra_ops, swap_op)
    return None if acc is None else int(CAL_SOC_BASE_LUT[prec] + acc)


def soc_lut_cost(model, tout, tin=None, mx=None):
    """估该 (Tout, Tin) 下整网 SoC 的 LUT(基座 + 单套阵列)。

    返回 `(lut, prec, calibrated)`。★第三个返回值必须一起拿走:标定只覆盖 int8 Tout32 与
    fp16 Tout16(实测过的那几颗 bit),其余档位落回旧式。不把这个差别打出来,预算表里
    Tout16(旧式 70,920)跟 Tout32(标定 149,834)就成了并排的两行,读的人会把 2.1×
    当成硬件代价 —— 其中一部分其实是换了模型。
    """
    #   tin 要传:Tin = 64 的阵列比 Tin = 32 贵约 21K LUT;省略时按 Tin = Tout 算。
    tin = tout if tin is None else tin
    prec = model_precision(model)
    if CALIB_ON:
        #   覆盖不到的档位 cal 返回 None → 落回下面的旧式,不靠外推改判定。
        #   模型里有 depthwise 层 → 这颗 bit 要多挂一个专用 dw 算子(MobileNetV2 就是),
        #     旧式把它漏掉才会在 dw bit 上差 −22%。
        extra = ("depthwise",) if any(l.get("depthwise") for l in model.get("layers", [])) else ()
        cal = soc_lut_cost_calibrated(prec, tout, tin, extra_ops=extra)
        if cal is not None:
            return int(cal + _mx_lut(mx)), prec, True
    array_lut = OP_BASE_LUT[prec] + tout * tout * PE_LUT[prec]
    return int(SOC_BASE_LUT + array_lut + _mx_lut(mx)), prec, False


def _mx_lut(mx):
    a = mx_area(mx) if mx is not None else None
    return a["lut"] if a else 0

#   base_Tin 只有 conv / convint8 核有这个旋钮(RTL 里没有 MX_TIN_T* / MX_ARR_TIN 之类)。transformer 一族(matrix / elem)
#     没有这个维度,所以只许 Tin = Tout;否则 DSE 会给一台不存在的硬件报最优(例:DeiT 会被估成 Tin = 32、低 44%)。
_TIN_TUNABLE_TYPES = {"conv", "convres", "fc", "pool", "depthwise", "convdw"}


def tin_tunable(model):
    """这个模型的算子集里有没有"base_Tin 真能调"的核(conv/convint8 一族)。"""
    return any(l.get("type") in _TIN_TUNABLE_TYPES for l in model.get("layers", []))


def tin_range(tout):
    """阵列约束 Tout <= Tin <= 2·Tout 下的 Tin 档(2 的幂,≥ TIN_MIN);给了 TIN_CHOICES 就按表。"""
    if TIN_CHOICES is not None:
        return [t for t in TIN_CHOICES if tout <= t <= 2 * tout]
    return [t for t in (tout, 2 * tout) if t >= TIN_MIN]


def tin_choices_for(model, tout):
    """该模型在这个 Tout 下**允许**的 Tin 候选。没有旋钮就只有 Tout 自己。"""
    if not tin_tunable(model):
        return [tout]
    return tin_range(tout)


#   DSP 用量。INT8:每 PE 1 个,再加随 Tout 走的一份(算子扫描 fpga/ooc/op_sweep_2026-12-03.csv:
#     convint8 阵列外 16 + 2.5·Tout(8×16 → 36、16×16 → 56、32×32 → 96),pool 6 + Tout(14 / 22 / 38),SoC 基座 7)
#     → 29 + 3.5·Tout(PL 平台、B5 之前的 RTL:四颗实验档 bit 的 post-route 185 / 341 / 597 / 2,189 与这个式子逐个相同)。
#     纯 PS 平台用 25 + 3.5·Tout:基座是 4(没有 MIG),B5c 的逐通道参数表读命令用累加、少 1 个
#     (cnn_pso_p32 / p64 的 post-route 1,161 / 2,185 与式子相同)。
#   FP16:矩阵引擎的 DSP 不随 PE 线性走(每 PE 3.1 / 1.93 / 1.44 个),按扫描查表:matrix + elem + 基座。
#     12-03 的扫描是 248 / 552 / 1,544(8 / 16 / 32 档,基座 7);B5 之后交付的 16 档是 542(基座 4、矩阵组读循环里
#     少 7 个乘法器),8 / 32 档照同样的 −10 推,没有重新扫描。表外的档退回每 PE 542/256 个。
DSP_PER_PE = {"int8": 1.0, "fp16": 542 / 256.0}
DSP_BASE_INT8_A, DSP_BASE_INT8_B = 25, 3.5
DSP_FP16_BY_TOUT = {8: 238, 16: 542, 32: 1534}


def mx_area(tier):
    """MX 档的面积 {"lut","ff","dsp","bram36"};不用 MX 时全 0;档的面积没量过返回 None。"""
    if tier is None:
        return {"lut": 0, "ff": 0, "dsp": 0, "bram36": 0}
    return tier.get("area")


def soc_dsp_cost_prec(prec, tout, tin, mx=None):
    tout, tin = int(tout), int(tin)
    if prec == "int8":
        d = DSP_PER_PE["int8"] * tout * tin + DSP_BASE_INT8_A + DSP_BASE_INT8_B * tout
    elif tout == tin and tout in DSP_FP16_BY_TOUT:
        d = DSP_FP16_BY_TOUT[tout]
    else:
        d = DSP_PER_PE["fp16"] * tout * tin
    a = mx_area(mx)
    return int(round(d + (a["dsp"] if a else 0)))


def soc_dsp_cost(model, tout, tin=None, mx=None):
    """估该 (Tout, Tin) 下整片 SoC 的 DSP 数(mx = 选的 MX 档,None = 不挂 MX 算子)。"""
    tin = tout if tin is None else tin
    return soc_dsp_cost_prec(model_precision(model), tout, tin, mx)


#   BRAM 跟着 DSE 选的缓存大小走(只用 OOC 那一档自己的缓存的话,大缓存不付代价):
#     INT8 卷积:扫描里 convint8 每个阵列档 × 5 档缓存(权重、激活两块缓存同一个值)的 BRAM 直接查表;缺的 2^20 档按两边插值。
#       32×32 在 256 KB 上 = 85.5,与整加速器 cnn_t32 的 85.5 相同(池化和互联不占 BRAM)。
#       ⚠ cnn_t64(246.5)的宏集是「权重 1 MB、激活默认」,扫描的旋钮是两块一起变,两者对不上(扫描 1 MB 是 289)。DSE 的 buf
#       按扫描的旋钮计价(偏保守),verify_hwcost.py 把这条差别印出来。
#     depthwise 算子再加 67.5(扫描 depthwise_t32,不随这个旋钮变)。
#     FP16 矩阵:数据缓存加大 BRAM 不跟着长(读地址被裁到 13 位,docs/DSE-逐算子标定.md §5.2.2),权重缓存固定 16 KB,
#       所以按档位查表 matrix + elem:16 档整加速器 llm_t16 是 222(含查表垫片 4 份 × 32 个 RAMB36 = 128);
#       8 / 32 档在 12-03 扫描的 90 / 101 上同样加 128(扫描那次 OOC 读不到查表的 .hex,激活表被优化掉了,
#       没有重新扫描;垫片的份数不随 Tout 变)。
SWEEP_CI8_BRAM = {   # (Tout, Tin) -> {缓存 log2(位): BRAM36 tile}
    (8, 16):  {19: 30, 21: 72.5, 22: 129.5, 23: 243.5},
    (16, 16): {19: 29, 21: 71.5, 22: 128.5, 23: 242.5},
    (16, 32): {19: 31, 21: 87.5, 22: 144.5, 23: 258.5},
    (32, 32): {19: 29, 20: 57, 21: 85.5, 22: 142.5, 23: 256.5},
    (32, 64): {19: 33, 20: 61, 21: 118, 22: 175, 23: 289},
}
SWEEP_DW_BRAM = 67.5
#       8 档后来有了整片 post-route(llm_t8_pso,237 − 基座 12 = 225,和 CAL_ACC_RES 那条同源),换掉扫描推的 218。
FP16_ACC_BRAM_BY_TOUT = {8: 225, 16: 222, 32: 229}


def _ci8_bram(tout, tin, buf):
    tab = SWEEP_CI8_BRAM.get((int(tout), int(tin)))
    if tab is None:
        return None
    lg = int(round(math.log2(max(1, int(buf)) * 8)))
    if lg in tab:
        return float(tab[lg])
    lo = max([k for k in tab if k < lg], default=None)
    hi = min([k for k in tab if k > lg], default=None)
    if lo is None or hi is None:
        return None
    return tab[lo] + (tab[hi] - tab[lo]) * (lg - lo) / float(hi - lo)


def soc_bram_cost(model, tout, tin=None, buf=None, mx=None):
    """整片 BRAM36 tile 估算(buf = 片上缓存字节,None = 交付 bit 的缓存);查不到返回 None。"""
    tin = tout if tin is None else tin
    prec = model_precision(model)
    base = CAL_SOC_BASE_RES[prec]["bram36"]
    if prec == "int8":
        dw = any(l.get("depthwise") for l in model.get("layers", []))
        if buf is None:
            res = CAL_ACC_RES.get((prec, int(tout), int(tin), ("depthwise",) if dw else ()))
            acc = res["bram36"] if res else _ci8_bram(tout, tin, 1 << 18)
            if acc is not None and dw and not res:
                acc += SWEEP_DW_BRAM
        else:
            acc = _ci8_bram(tout, tin, buf)
            if acc is not None and dw:
                acc += SWEEP_DW_BRAM
    else:
        acc = FP16_ACC_BRAM_BY_TOUT.get(int(tout)) if int(tout) == int(tin) else None
    a = mx_area(mx)
    if acc is None or a is None:
        return None
    return base + acc + a["bram36"]


def budget_check(model, tout, tin=None, buf=None, mx=None):
    """Phase-1 预算:LUT ≤ 85%×总量、DSP ≤ 总量、BRAM ≤ 总量(估得出来的话)。返回 dict(ok, lut, dsp, bram, why)。
    mx = 选的 MX 档(面积没量过时 ok = False,why 里说明)。"""
    tin = tout if tin is None else tin
    lut, _p, _c = soc_lut_cost(model, tout, tin, mx=mx if mx is None or mx.get("area") else None)
    dsp = soc_dsp_cost(model, tout, tin, mx if mx is None or mx.get("area") else None)
    bram = soc_bram_cost(model, tout, tin, buf, mx if mx is None or mx.get("area") else None)
    why = []
    if lut > ZCU102_LUT * LUT_BUDGET_FRAC:
        why.append("LUT %s > %s" % ("{:,}".format(lut), "{:,}".format(int(ZCU102_LUT * LUT_BUDGET_FRAC))))
    if dsp > ZCU102_DSP:
        why.append("DSP %s > %s" % ("{:,}".format(dsp), "{:,}".format(ZCU102_DSP)))
    if bram is not None and bram > ZCU102_BRAM_TILE:
        why.append("BRAM36 %g > %d" % (bram, ZCU102_BRAM_TILE))
    if mx is not None and mx_area(mx) is None:
        why.append(T("MX 档面积未标定(待 mx-all 那一路数据)", "MX tier area not calibrated (waiting for the mx-all data)"))
    return {"ok": not why, "lut": lut, "dsp": dsp, "bram": bram, "why": why}


# ============================ 整条 LUT 等效成本 C_LUTeq ============================
#   论文的 FPGA 成本口径是四类资源折成一个数:
#       C_LUTeq = N_LUT + 0.5·N_FF + 521.5·N_DSP + 586·N_BRAM36
#   (BRAM36 按 tile 数,一个 RAMB18 算半个 tile)。上面的标定只做了 LUT 一项;这里用同一个分解
#   「整片 = SoC 基座 + 加速器」把 FF / DSP / BRAM 补齐,原料和 LUT 那一项是同一批报告:
#     加速器 = OOC 综合的层次报告 (top) 行;基座 = 整片 post-route − 加速器 OOC。
#   按纯 PS 平台(报告在 formal/board/data-2026-12-06/b5cnn/reports/)反解,FF / DSP / BRAM36 tile:
#     int8  cnn_pso_p32 23,253 / 4 / 12(留出的 cnn_pso_pdw 23,314 / 4 / 12,几乎相同;cnn_pso_p64 是 33,259 / 4 / 26,
#           多出来的是 64×32 那颗加速器在整片里比 OOC 大,不是基座)
#     fp16  llm_pso 38,667 / 4 / 12
#   FF 这一项是这条估算里最松的,好在它只占 C_LUTeq 的 6–9%(DSP 占 45–74%)。
#   BRAM 跟着缓存大小走:("int8", 32, 64) 那一档 OOC 时带的是 1 MB 权重缓存(WT_BUF_LOG2_OVR=23),
#     ("int8", 32, 32) 是默认缓存。换缓存大小,BRAM 这一项要重新量。
#   只覆盖 OOC 实测过的档(外加 FP16 8×8:整片 post-route 反解的,见 CAL_ACC_RES),别的档返回 None(报告里就不出 C_LUTeq 这一行,不靠外推)。
#   复算和误差表:`python models/verify_hwcost.py`(末尾「整条 C_LUTeq」那一段)。
LUTEQ_W_FF, LUTEQ_W_DSP, LUTEQ_W_BRAM36 = 0.5, 521.5, 586.0
CAL_SOC_BASE_RES = {"int8": {"ff": 23253, "dsp": 4, "bram36": 12.0},
                    "fp16": {"ff": 38667, "dsp": 4, "bram36": 12.0}}
#   键 = (精度, Tout, Tin, 排序后的额外算子元组);值 = 加速器 OOC 的 FF / DSP / BRAM36 tile。
CAL_ACC_RES = {
    ("int8", 32, 32, ()): {"ff": 86243, "dsp": 1157, "bram36": 85.5},                # ooc_acc_cnn_t32_util.rpt
    ("int8", 32, 64, ()): {"ff": 140498, "dsp": 2181, "bram36": 246.5},              # ooc_acc_cnn_t64_util.rpt
    ("int8", 32, 32, ("depthwise",)): {"ff": 95285, "dsp": 1236, "bram36": 153.0},   # ooc_acc_cnn_t32_dw_util.rpt
    ("fp16", 16, 16, ()): {"ff": 55422, "dsp": 538, "bram36": 222.0},                 # ooc_acc_llm_t16_util.rpt
    #   FP16 8×8:没有 OOC,= 整片 llm_t8_pso 的 post-route(52,047 / 238 / 237)− fp16 基座(38,667 / 4 / 12);样本内,
    #   留出 deit_t8_pso 见 CAL_ACC_LUT 那条注释。
    ("fp16", 8, 8, ()): {"ff": 13380, "dsp": 234, "bram36": 225.0},                   # post_route_util_llm_t8_pso.rpt − 基座
}


def luteq(lut, ff, dsp, bram36):
    """四类资源 -> LUT 等效成本(论文的 C_LUTeq)。"""
    return lut + LUTEQ_W_FF * ff + LUTEQ_W_DSP * dsp + LUTEQ_W_BRAM36 * bram36


def soc_resources_calibrated(prec, tout, tin, extra_ops=()):
    """整片 SoC 的四类资源估算 {"lut", "ff", "dsp", "bram36"};只在标定过的档(OOC 实测,FP16 8×8 是整片反解)上有值,否则 None。"""
    acc = CAL_ACC_RES.get((prec, int(tout), int(tin), tuple(sorted(extra_ops))))
    lut = soc_lut_cost_calibrated(prec, tout, tin, extra_ops=extra_ops)
    if acc is None or lut is None:
        return None
    base = CAL_SOC_BASE_RES[prec]
    return {"lut": lut, "ff": base["ff"] + acc["ff"], "dsp": base["dsp"] + acc["dsp"],
            "bram36": base["bram36"] + acc["bram36"]}


def soc_luteq_cost(model, tout, tin=None, buf=None, mx=None):
    """估该 (Tout, Tin) 下整片 SoC 的 C_LUTeq。返回 (C_LUTeq, 四类资源 dict);没标定过的档(或 MX 档面积没量过)返回 None。
    buf = 片上缓存字节(INT8 卷积的 BRAM 按它计价;None = 那一档 OOC 时自己的缓存);mx = 选的 MX 档(加上它的面积)。"""
    tin = tout if tin is None else tin
    extra = ("depthwise",) if any(l.get("depthwise") for l in model.get("layers", [])) else ()
    res = soc_resources_calibrated(model_precision(model), tout, tin, extra_ops=extra) if CALIB_ON else None
    if res is None:
        return None
    a = mx_area(mx)
    if a is None:
        return None
    res = dict(res)
    if buf is not None:
        br = soc_bram_cost(model, tout, tin, buf)
        if br is None:
            return None
        res["bram36"] = br
    res = {"lut": res["lut"] + a["lut"], "ff": res["ff"] + a["ff"], "dsp": res["dsp"] + a["dsp"],
           "bram36": res["bram36"] + a["bram36"]}
    return luteq(**res), res


def fits_zcu102(model, tout, tin=None, buf=None, mx=None):
    """Phase-1 预算过滤:该 (Tout,Tin) 的整网 LUT ≤ 85%×总量、DSP ≤ 总量,才算放得进当前板子(默认 ZCU102)。

    为什么也查 DSP:档位按预算自动枚举,上限要靠预算来截,只查 LUT 的话
      INT8 64×64 是靠"旧式 LUT 外推超了"才被拦下的,真正先撞墙的其实是 DSP(约 4,237 > 2,520)。
    ★第二条预算(权重放不放得下)是独立的一维,见 `weight_bytes_lower()` / `WT_WINDOW_BYTES` ——
      那一维过不了的话,这里返回 True 也没有意义(阵列装得下、权重寻不到)。
    """
    #   BRAM 也查(budget_check):缓存大小有了价钱,大缓存可能先撞 BRAM 的墙。
    return budget_check(model, tout, tin, buf, mx)["ok"]


def tout_tiers(model):
    """按当前板子的预算枚举 Tout 档:TOUT_MIN、2×、4×… 一直到第一档连最小阵列(Tin=Tout)都放不下为止。
    返回 (放得下的档列表, 第一档放不下的;没有就是 None)。给了 TOUT_CHOICES 就只在表里挑。"""
    if TOUT_CHOICES is not None:
        fit = [t for t in TOUT_CHOICES if fits_zcu102(model, t)]
        over = [t for t in TOUT_CHOICES if not fits_zcu102(model, t)]
        return fit, (over[0] if over else None)
    fit, t = [], TOUT_MIN
    while t <= TOUT_LIMIT:
        if not fits_zcu102(model, t):
            return fit, t
        fit.append(t)
        t *= 2
    return fit, None


def tout_choices(model):
    """要列出/探索的 Tout 档 = 放得下的 + 第一档放不下的(报告里标"超预算",逐层下界也算它)。"""
    if TOUT_CHOICES is not None:
        return list(TOUT_CHOICES)
    fit, over = tout_tiers(model)
    return fit + ([over] if over else [])


# ===================== 第二条预算:权重放不放得下 =====================
#   LUT / DSP 装得下不等于能跑:权重放不进 SoC 能寻址的窗口时,延迟数是做不到的(例如 Mistral-7B 的权重下界 13.3 GiB)。
#
#   窗口从 RTL 数出来,不是拍的:`fpga/zcu102_psddr/fpga_rtl_psonly/axi_router_psonly.v`
#       ps_phys = {1'b0, ~a[30], a[29:0]};   // 0xC000_0000.. → PS 0x0..(以前混合平台 axi_router3 的 C 窗口同样换算,2026-12-09 删了)
#     → 0xC0000000..0xFFFFFFFF 整 1 GiB,平移成 {2'b00, addr[29:0]} 送 HP0 口。
#   ⚠ 板上插的是 **4 GB** PS-DDR,而 rv32 的 SoC 只用 2 位选窗 ⇒ **只寻得到 1 GiB**。
#     所有交付清单的权重都装在 0xC0000000(models/deploy/*.json),最大那个
#     Qwen2.5-0.5B = 989,204,480 B = **这个窗口的 92.1%** —— 余量只剩 ~80MB,已经很紧。
#
#   这条约束在板上付过代价:Qwen 是靠丢掉单独的 FP16 词嵌入表(由 tied lm_head 反推)才压进 1 GiB 的,
#     否则 lm_head 越过窗口、高位词的 logit 是垃圾(models/pack_qwen.py 第 66 ~ 68 行的注释)。
WT_WINDOW_BASE  = 0xC0000000
WT_WINDOW_BYTES = 1 << 30          # addr[31:30]==2'b11 -> 恰好 1 GiB
#   交付里最大的那个权重 blob(真实文件字节数),用来说明这个窗口有多紧
WT_BIGGEST_SHIPPED = ("Qwen2.5-0.5B", 989204480)


def weight_bytes_lower(model):
    """整网权重字节的**下界**(不是估计值)。返回 (总字节, 词表/头那部分字节)。

    只数**一定要存进 DRAM 的那些**:
      · `proj` / `fc`:cin×cout                 · `conv` / `convres`:kx×ky×cin×cout
        (depthwise 在 spec 里本来就写成 cin=1 + groups=N,所以这个式子对它已经是对的)
      · `mvm`(QK^T / AV)、`softmax`、`ln`、`elementwise` 不数 —— 它们吃的是激活,没有存权重。
    为什么是**下界**而不是估计:blob 里还有偏置/量化尺度/布局填充/(GPT-2 那样)另存一份
    词嵌入,而 hf2net 之外的手写 spec 有的**省掉了 lm_head**。这些都只会让真文件更大。
    唯一可能反向的是**裁词表**:本仓库对 **TinyStories** 做过(`models/prune_vocab_pack.py`,
    50257 → ~4500 个真正会被输出的词),那会让真 blob 比按原词表数出来的更小 ——
    所以词表那部分**单独返回**,别把它当硬下界用。
    (⚠ 交付的 **Qwen 没有裁**:`acc_qwen.c:113` 明写 VOCAB=151936,而按完整词表数出来的
     下界 942 MiB 对上真 blob 943 MiB —— 只差 1 MiB,裁过不会这么贴。
     它压进 1 GiB 靠的是另一招:丢掉单独那份 FP16 词嵌入表,见 pack_qwen.py:66-68。)

    ★这条下界**验过**,不是推的。对 8 个交付模型比 `下界 ≤ 真 blob 字节`:**8/8 成立**,
      且不空(blob/下界:gemma3 1.001、mobilenetv2 1.112、DeiT/ViT 1.069、Qwen 1.265、
      VGG 1.921、GPT-2 1.934、ResNet-20 2.743)。最松的两个各有实因:
      GPT-2 的手写 spec 没有 lm_head 而 blob 里存了两份词嵌入;ResNet-20 的 blob 带着测试图。
    """
    dtype = 1 if model_precision(model) == "int8" else 2
    #   INT8 卷积 / 全连接的权重可以是 INT4(配方 int4w,半字节打包):层表钉了 weight_format 就按钉的,没钉时精度段量过的
    #     格式里最窄的那个 —— 下界要对 DSE 可能选的任何一种都成立(VGG-16 / ResNet-50 交付 INT4 后,blob 比 INT8 下界小)。
    cbits = 8
    if dtype == 1:
        _wf = model.get("weight_format")
        _fm = ({_wf} if isinstance(_wf, str) else
               {f for m in (model.get("precision") or {}).get("measured", []) for f in (m.get("formats") or {}).values()})
        cbits = 4 if "int4w" in _fm else 8
    cwt = lambda n: n * cbits // 8
    #   认「词表那一层」(lm_head)的判据:cout 是全模型最大的、而且只出现一次。block 里重复的投影出现 >= n_layer 次,
    #     词表那层只出现一次(32000 / 50257 / 128256 × 1)。按比例认(cout > 8·cin)在 vocab / hidden < 8 的模型上会失效
    #     (Mistral-7B 的 lm_head 会被当成 body)。这只影响 body / head 的拆分,不影响总量。
    _couts = [l.get("cout", 0) for l in model["layers"] if l.get("type") in ("proj", "fc")]
    _head_cout = None
    if _couts:
        _mx = max(_couts)
        if _couts.count(_mx) == 1:
            _head_cout = _mx
    body = head = 0
    for l in model["layers"]:
        t = l.get("type")
        if t in ("proj", "fc"):
            n = l.get("cin", 0) * l.get("cout", 0)
            #   分出「词表那一侧」:cout 比 cin 大一个数量级 = lm_head / 词嵌入(可裁)
            if t == "fc":
                n = cwt(n)
            if _head_cout is not None and l.get("cout", 0) == _head_cout:
                head += n
            else:
                body += n
        elif t in ("conv", "convres", "convint8"):
            body += cwt(l.get("kx", 1) * l.get("ky", 1) * l.get("cin", 0) * l.get("cout", 0))
    return (body + head) * dtype, head * dtype


def weights_fit_zcu102(model):
    """权重下界放不放得进那 1 GiB 窗口。"""
    tot, _head = weight_bytes_lower(model)
    return tot <= WT_WINDOW_BYTES

def mac_latency(tout, tin):
    """脉动阵列 fill+drain 流水延迟(拍)。Add_Tree_Delay=log2(Tin)+5,SYSTOLIC=Tout/(Tout/2)=2。"""
    add_tree = int(math.log2(tin)) + 5
    systolic = 2                                   # Tout/(Tout/2)
    return add_tree + DSP_DELAY + systolic

def ceil_div(a, b):
    return (a + b - 1) // b

# ============================ 单层 cost model ============================
#   layer_cost() 把一层的类型先规整成下面这些【成本模型种类】之一,再查 _COMPUTE 分派。
#   规整之后成本模型真正建模过的类型就是 _MODELED_TYPES。不在这张表里的类型落到 conv 通用式兜底,
#     算出来的数看着像样、其实没人建模过(例:depthwise 按 conv 通用式会高估 4.5 倍)。所以返回值里带 `modeled`:
#     报告会显著标出来,check_flow_smoke 直接判失败。不直接 raise,是为了不让一份规格里的一层打断整个 explore()。
_MATRIX_TYPES = ("mvm", "softmax", "ln", "proj", "chpool")
_MODELED_TYPES = ("conv", "fc", "pool", "depthwise", "mvm", "softmax", "ln",
                  "proj", "chpool", "elementwise", "filter")


def _normalize_layer_type(layer):
    """类型别名规整:同一硬件 FSM 的不同 variant / 微增量,归一到已建模的基类型。

    返回 (layer, typ, has_res):layer 可能被换成带规整后字段的副本;typ 是成本模型种类;
    has_res 表示原类型是 convres(compute 同 conv,DMA 段多读一路残差)。
    """
    typ = layer["type"]
    # ---- 类型别名规整(同一硬件 FSM 的不同 variant / 微增量,归一到已建模的基类型)----
    #   MVMtrp = MVM 的 TRP variant:同一个 s_CONV_CTRL_TOP 实例(MATRIX_TOP.v 里只例化一次),F2W/TRP 只是
    #     CHin/CHout swap + reduction 交织方向(s_CONV_CTRL_TOP.v:174-180),mvm 分支已按 variant 建模。
    if typ in ("mvmtrp", "mvm_trp", "mvm_aftertrp"):
        layer = {**layer, "type": "mvm", "variant": "trp"}; typ = "mvm"
    elif typ in ("mvmf2w", "mvm_f2w", "mvm_afterf2w"):
        layer = {**layer, "type": "mvm", "variant": "f2w"}; typ = "mvm"
    #   ConvRes = Conv + 一路残差 ResAdd(逐元素加,与 conv 只差 2 个寄存器,Conv 文档 §"conv/conv_res"):
    #     残差是流式逐元素加(与 conv 输出同拍流出,不额外加计算延迟),compute 同 conv;唯一增量 = 多读
    #     一路残差 DMA(= 输出张量大小)。归到 conv 算 compute,下方 DMA 段按 has_res 加残差读。
    _has_res = (typ == "convres")
    if _has_res:
        layer = {**layer, "type": "conv"}; typ = "conv"
    #   depthwise 卷积在规格里写成 `type:"conv" + depthwise:true`(models/nets/mobilenetv2.json 的 17 个 dw 层;
    #     models/dse_to_build.py 也按 `l.get("depthwise")` 认),这里把它归到 depthwise 分支。
    #     套 conv 通用式会多乘一个 K² = 9:板上 dw_cyc = 273,453 拍,通用式估 1,244,200,专用分支 271,832。
    if typ == "conv" and layer.get("depthwise"):
        typ = "depthwise"
    return layer, typ, _has_res


def _layer_dims(layer, typ):
    """把各类型自己的字段(token / width_in / chin / win …)映射成公共的 cin/cout/h/w/ky/kx。

    返回 (layer, cin, cout, h, w, ky, kx);matrix 一族会把 layer 换成补了 h/w 的副本,
    供后面公共的 DMA 估算按 token 行来算。
    """
    if typ == "proj":
        # 线性投影:[token × cin] × [cin × cout]。cin/cout 直取;h=token 让 DMA 按 token 行估。
        cin, cout = layer["cin"], layer["cout"]
        h = layer["token"]; w = 1; ky = kx = 1
        layer = {**layer, "h": layer["token"], "w": 1}
    elif typ == "mvm":
        # MVM 维度是 token/width_in/width_out;映射到 cin/cout/h 供共用 DMA 估算(compute 后面单独覆盖)。
        cin  = layer["width_in"]
        cout = layer["width_out"]
        h = w = 1
        ky = kx = 1
        layer = {**layer, "h": layer["token"], "w": 1}   # 让下方 act/out 按 token 行估 DMA
    elif typ == "softmax":
        # softmax:TOKEN×TOKEN 注意力矩阵,per-row。cin=cout=token 供 DMA 估算。
        cin = cout = layer["token"]
        h = layer["token"]; w = 1; ky = kx = 1
        layer = {**layer, "h": layer["token"], "w": 1}
    elif typ == "ln":
        # LayerNorm:TOKEN 行 × CHIN 归一化维。cin=cout=chin。
        cin = cout = layer["chin"]
        h = layer["token"]; w = 1; ky = kx = 1
        layer = {**layer, "h": layer["token"], "w": 1}
    elif typ == "chpool":
        # CHpool(matrix,reg17 bit6):通道均值池化 [W][CHin] → [W]。win=空间宽(=输出通道数),chin=被池化通道。
        cin = layer["chin"]; cout = layer["win"]
        h = layer["win"]; w = 1; ky = kx = 1
        layer = {**layer, "h": layer["win"], "w": 1}
    elif typ == "elementwise":
        # ElementWise(elem,FP16):逐元素 out=A op B。cin=通道,H/W=空间;cout=cin。
        cin = cout = layer["cin"]
    elif typ == "filter":
        # Filter(elem,FP16):167-tap 1D-conv,单通道 N 样本。无 cin/cout;dat_num=N,kx=tap 数。
        cin = cout = 1
        h = 1; w = layer.get("dat_num", 10000); ky = 1; kx = layer.get("kx", 167)
    elif typ == "pool":
        # POOL:只有 cin(通道)与 H/W;cout=cin(逐通道池化)。
        cin = cout = layer["cin"]
    else:
        cin, cout = layer["cin"], layer["cout"]
    if typ == "fc":
        h = w = ky = kx = 1
    elif typ not in _MATRIX_TYPES:
        h, w = layer.get("h", 1), layer.get("w", 1)
        ky, kx = layer.get("ky", 3), layer.get("kx", 3)
    return layer, cin, cout, h, w, ky, kx


def _fdiv(a, b=1):
    return a / b


def _same(x):
    return x


def _conv_calls(num, const, tout, tin, dram_dw, dat_reuse, has_res, floor, n_strips, n_wt_batch, rows, wt_bytes, act_byte,
                cin_pad, cout_pad, hout, wout, w, wscale=1):
    """标定版 conv / fc 的拍数(还没取整),式子见 CAL_CONV_* 的说明。num(a, b) = a / b,const(x) 把标定常数变成同一种数:
    浮点(num = _fdiv、const = _same)或精确分数(num = Fraction、const = _dec)。"""
    scale = num(dram_dw, 256)                              # 标定点 = DRAM_DW 256bit(32B/cyc 峰值)
    calls = n_strips * n_wt_batch
    nr = n_strips * (1 if dat_reuse else n_wt_batch)       # 要装激活的调用数
    fl_call = num(floor, calls)
    wt_call = num(wt_bytes, n_wt_batch)
    seg = rows * (cin_pad // max(1, tin)) * (1 if dat_reuse else n_wt_batch)
    g_call = max(1, ceil_div(ceil_div(cout_pad, tout), n_wt_batch))   # 一次调用的输出通道组数
    out_call = num(cout_pad * hout * wout * act_byte, calls)
    out_call *= 2 if has_res else 1                        # 带残差的层多读一路和输出一样大的残差
    act_call = num(cin_pad * w * rows * act_byte, n_strips)            # 一条带读进来的激活
    tiny = num(1, 10 ** 9)
    bw = max(const(CAL_CONV_BW) * scale, tiny)
    bwa = max(const(CAL_CONV_BW_ACT) * scale, tiny)
    bwo = max(const(CAL_CONV_BW_OUT) * scale, tiny)
    bwr = max(const(CAL_CONV_BW_REUSE_T64 if tin >= 64 else CAL_CONV_BW_REUSE) * scale, tiny)
    if wscale != 1:
        #   权重装载加宽(rd_wt_scale):只放大权重流的两个带宽(第一次装 / 复用时),激活 / 输出流不变;wscale = 1(今天)时一个字不动
        bw, bwr = bw * wscale[0], bwr * wscale[1]
    seg_wait = max(num(0), const(CAL_CONV_SEG) - const(CAL_CONV_SEG_HIDE) * w)
    ovl = const(CAL_CONV_OVL)
    wn = wt_call / bw
    fa = fl_call + max(num(0), act_call / bwa - fl_call / g_call)
    nr_call = wn + max(fa, (act_call + out_call) / bwo) - ovl * min(fl_call, wn)
    wr = wt_call / bwr
    r_call = max(fl_call, wr, out_call / bwo) + (1 - ovl) * min(fl_call, wr)
    return nr * nr_call + (calls - nr) * r_call + seg_wait * seg + const(CAL_CONV_CALL) * calls


def _compute_conv(*, tout, tin, dram_dw, reuse, h, w, ky, kx, hout, wout, cin_pad, cout_pad, n_wt_batch, _wt_byte, _act_byte, n_wt_tiles, out_pixels,
                  n_strips=1, rows_in=None, has_res=False, rd=None, **_):
    """conv / fc(convint8 脉动阵列);没有专属模型的类型也落到这里(通用式兜底) —— compute 拍数。

    layer_cost() 里 `conv` 那个分支,原样搬出来的(公式与注释一字未动);
    签名里列的就是这套模型【实际用到】的量,其余共享量由 `**_` 收掉。
    """
    #   convint8(conv+fc):roofline = compute_floor + 0.85·dma_wt(部分重叠,非纯 max/串行)。
    #     compute_floor(RTL FSM 六层计数器嵌套 fsm_dat.v:63-159,Verilator harness cycle 级验证):
    #       conv(HW≥Tout):HW·ky·kx·⌈cin/Tin⌉·⌈cout/Tout⌉ + CONV_FILL
    #       fc(HW=1,权重流主导):⌈cout/Tout⌉·⌈cin/Tin⌉·ky·kx·Tout(·Tout=脉动阵列每 tap 载 Tout 行)
    #     dma_wt = 权重量 / 带宽 = DMA_BW·(ky·kx·cin_pad·cout_pad);仅 15% 被计算藏住。
    #     实测:conv 大像素 compute_floor 主导;FC(1像素)dma_wt 主导(fsm_dat≈dma_wt)。
    #     局限:dma_wt 含 DRAM/AXI 时序,±20% 残差(非纯静态),故 conv/fc ~10-15% 非 <5%。
    welem = ky * kx * cin_pad * cout_pad                   # 权重元素(pad 后)
    dma_wt_cyc = DMA_BW_CYC_PER_ELEM * welem
    if _wt_byte != WT_BYTES:                               # INT4 权重档:权重字节减半(未标定式也照字节缩;INT8 时不进这里)
        dma_wt_cyc = dma_wt_cyc * _wt_byte / WT_BYTES
    if CALIB_ON:
        #   标定版:一层 = 条带数 × 权重批数 次调用;有效带宽都随 DRAM_DW 缩放(标定点是 256 位)。式子和常数的出处见 CAL_CONV_* 的说明。
        #     要装激活的调用(每条带的第 1 批;不复用激活时是每一批):权重先装完才开始算 → 权重 / BW + 计算;
        #       计算这一段里,第一个输出通道组要等激活一行一行搬进来(A / BWA 比这一组的计算慢时露出来),
        #       整段又受激活 + 输出 + 残差的搬运限制。只调用一次的层也是这一种。
        #     激活已在缓存里的调用(复用激活时每条带的第 2 批起):权重边装边算 → max(计算, 权重 / BW_REUSE, 输出 / BWO) + 没重叠上的部分;
        #     每读进来一段激活(一行 × 一个输入通道组)等 CAL_CONV_SEG 拍;每次调用固件开销 CAL_CONV_CALL 拍。
        #     权重每条带都要重装(per-channel 模式不能跨调用留着,见 CONV_TOP_pc.v 第 4 节),所以不看 reuse[0]。
        _floor = (n_wt_tiles * tout) if out_pixels <= 1 else (out_pixels * n_wt_tiles + CONV_FILL)
        _rows = h if rows_in is None else rows_in          # 各条带读进来的输入行数之和
        if rd is None or rd_key(rd, tout) == rd_key(RD_DEFAULT, tout):
            _ws = 1
        else:
            #   权重装载加宽:两条权重流(第一次装、复用时边装边算)各按自己标定的有效带宽缩(rd_wt_scale 的延迟口径)
            _ws = (rd_wt_scale(rd, "conv_wt", tout, CAL_CONV_BW),
                   rd_wt_scale(rd, "conv_wt", tout, CAL_CONV_BW_REUSE_T64 if tin >= 64 else CAL_CONV_BW_REUSE))
        _args = (tout, tin, dram_dw, reuse[1], has_res, _floor, n_strips, n_wt_batch, _rows, welem * _wt_byte, _act_byte,
                 cin_pad, cout_pad, hout, wout, w, _ws)
        #   先用浮点算;离整数很近(相对 1e-9,浮点误差在 1e-14 量级)时取整可能差 1,改用分数精确算一遍。
        _f = _conv_calls(_fdiv, _same, *_args)
        if abs(_f - round(_f)) > 1e-9 * max(1.0, abs(_f)):
            compute = int(_f)
        else:
            compute = int(_conv_calls(Fraction, _dec, *_args))
    elif out_pixels <= 1:
        #   FC:1 像素,权重连续大块搬 → 纯权重 DMA 带宽瓶颈,latency = max(floor, 带宽+填充)。
        #   填充 = 结构:CONV_PIPE(19) + prime(Tout+1=9) + 2 流(数据+权重)×T_DDR_ACT = 92(不是魔术 120)。
        #   dma_bw = 0.293·welem(FC 权重连续,带宽比 conv 干净;0.293 由带宽定标)。
        compute_floor = n_wt_tiles * tout
        fc_fill = CONV_PIPE + (tout + 1) + 2 * T_DDR_ACT   # 19+9+64 = 92
        fc_dma = 0.293 * welem * (_wt_byte / WT_BYTES) + fc_fill
        compute = int(max(compute_floor, fc_dma))
    else:
        #   conv:像素多,权重 DMA 碎片化(k²/分块),仅 ~15% 被计算藏住 → floor + 0.85·dma。
        compute_floor = out_pixels * n_wt_tiles + CONV_FILL
        compute = int(compute_floor + DMA_OVERLAP_MISS * dma_wt_cyc)
    return compute


def _compute_depthwise(*, tout, h, w, hout, wout, cout_pad, out_pixels, **_):
    """depthwise 专用算子(ops/dw) —— compute 拍数。

    layer_cost() 里 `depthwise` 那个分支,原样搬出来的(公式与注释一字未动);
    签名里列的就是这套模型【实际用到】的量,其余共享量由 `**_` 收掉。
    """
    #   depthwise 专用算子(ops/dw)。**不能套 conv 的通用式** ——
    #     conv 式里有 chin_groups 这一项,而 depthwise 每个输出通道只用【一个】输入通道:
    #     Tin 那一维 97% 是空转。套 conv 会把 MobileNetV2 的 dw 层高估约 5 倍
    #     (144 通道:conv 式 ⌈144/32⌉²=25 组,实际只有 5 组)。
    #   结构:一次调用吃一个通道组(reg13 的 NG 在算子内部循环),每组扫全部输出像素 × K²。
    dw_groups = ceil_div(cout_pad, tout)
    #   一拍一像素:dw_mac_array 把通道摊到 DW_LANES 条独立通路,【每条通路自己做 K×K 归约】
    #     (dw_mac_array.v 头注释「一次吃 DW_LANES 个通道、每通道 K×K 个像素…一次吐 DW_LANES 个输出」,
    #      dw_engine.v 头注释「阵列不是瓶颈(一拍一像素)」)。所以 **K² 不进拍数**。
    #     ⚠ 我第一版把 ky*kx 乘进去了,17 个 dw 层合计估成 1,080,569 拍 vs 板上 272,431 —— 高估 4 倍。
    compute_floor = out_pixels * dw_groups + CONV_FILL
    #   行流水:输入靠 LB_ROWS 行缓冲滚动复用,权重是 tap 布局(K²×Tout,极小),
    #   所以 DMA 主要是【输入行 + 输出行】而不是权重 → 用 max 而不是 conv 的 floor+0.85·dma。
    #   ⚠ 带宽【不能套 DMA_BW_CYC_PER_ELEM】:那个常量是按 conv 的权重 tile 标定的,
    #     用在 dw 的流式激活上会把单层 56×56 估成 331k 拍 —— 比板上【全部 17 个 dw 层】
    #     加起来(272,431 拍)还多。dw 是纯顺序流,用实测的 B/拍。
    dw_bytes = (h * w + hout * wout) * dw_groups * tout + dw_groups * (9 * tout + PARAM_ROW_B)
    compute = int(max(compute_floor, dw_bytes / DW_BYTES_PER_CYC))
    return compute


def _compute_convdw(*, tout, h, w, ky, kx, hout, wout, cin_pad, cout_pad, n_wt_tiles, out_pixels, **_):
    """融合算子 ConvDW(conv 1×1 → depthwise) —— compute 拍数。

    layer_cost() 里 `convdw` 那个分支,原样搬出来的(公式与注释一字未动);
    签名里列的就是这套模型【实际用到】的量,其余共享量由 `**_` 收掉。
    """
    #   融合算子 ConvDW_acc:conv(1×1)输出直接流给 depthwise,中间不落 DRAM。
    #     compute = conv 的 + dw 的(两段计算都还在,省的是【访存】不是算力)。
    #     省掉的两笔 = conv 的输出写 + dw 的输入读,在下方 DMA 段通过 fused 标记扣掉。
    #   代价:一次调用只能算一个输出通道组(conv 吐出来是像素块主序/组次序,dw 要组主序,
    #     两边嵌套反着 —— 详见 docs/archive/交接-融合算子ConvDW-2026-09-13.md §2),
    #     于是一层要调 NG 次,每次都要重付 DMA 建立 + 流水灌排。
    #     板上实测 837 拍 / 次(MobileNetV2 融合前后的差分)。不能用 -DFUSE_DRYRUN 量:干跑时 dw 仍是一层一次调用,
    #       只量到 conv 侧的开销(389 拍,低估 2.2 倍)。
    fuse_groups   = ceil_div(cout_pad, tout)
    conv_floor    = out_pixels * n_wt_tiles + CONV_FILL
    dw_floor      = out_pixels * fuse_groups             # 同上:一拍一像素,K² 不进拍数
    call_ovhd     = FUSE_CALL_OVHD * fuse_groups
    compute_floor = conv_floor + dw_floor + call_ovhd
    #   融合省掉的是【conv 的输出写 + dw 的输入读】,剩下的访存:
    #     conv 权重 + conv 输入 + dw 的 tap/参数 + dw 输出。
    #   ⚠ 不能引用 conv 分支里的 dma_wt_cyc(那是那个分支的局部量),这里自己算。
    fuse_wt_bytes  = ky * kx * cin_pad * cout_pad
    fuse_act_bytes = h * w * cin_pad
    fuse_dw_bytes  = (hout * wout) * cout_pad + fuse_groups * (9 * tout + PARAM_ROW_B)
    fuse_bytes     = fuse_wt_bytes + fuse_act_bytes + fuse_dw_bytes
    compute = int(max(compute_floor, fuse_bytes / DW_BYTES_PER_CYC))
    return compute


def _compute_pool(*, tout, cin, h, w, **_):
    """POOL(INT8 空间池化) —— compute 拍数。

    layer_cost() 里 `pool` 那个分支,原样搬出来的(公式与注释一字未动);
    签名里列的就是这套模型【实际用到】的量,其余共享量由 `**_` 收掉。
    """
    #   POOL(reg25):1D 横池 + 2D 纵池两空间相,流式。RTL(pool_1D/2D_calculation)每拍消费一列/行:
    #     cyc ≈ 2·read_beats + Ky·wr_beats,平面 2×2 s2 收敛为 2.5·⌈cin/Tout⌉·H·W。
    #     2 = rdma读+1D消费(输入像素),0.5·H·W = Ky·wr 的 2D 纵池(下采样后)。大 tile <1%。
    pool_cig = ceil_div(cin, tout)
    read_beats = pool_cig * h * w                          # 输入像素 × 通道组
    wr_beats   = pool_cig * ceil_div(h, 2) * ceil_div(w, 2)
    backbone = 2 * read_beats + 2 * wr_beats               # Ky=2 → 2·wr;= 2.5·cig·H·W
    #   填充是 per-输出行(不是一次性,也不乘通道组):ping-pong 每输出行重填一次
    #     (pool_2D_pingpong_buf.v 里驱动 wr_mode 的那个 always 块,POOL_2D_DAT_IN_DEP=2*burst);通道组在同一次填充里
    #     流水通过,不各付一次。每行填充 ≈ 池化流水级(~10,无 MAC/systolic)+ 部分 DRAM 重叠(~18,
    #     pool burst=16 比 32 短、credit 部分藏住 → 不到整 T_DDR_ACT)。合计 ~28/行。
    hout = ceil_div(h, 2)
    POOL_ROW_FILL = 10 + 18                                # 流水级 + 部分 DRAM(burst16 部分重叠)
    compute = int(backbone + hout * POOL_ROW_FILL)
    if CALIB_ON:
        compute = int(compute * CAL_POOL_K)                # 标定:VGG 2×2 maxpool + MBv2 GAP 两点
    return compute


def _compute_chpool(*, layer, tout, **_):
    """CHpool(matrix 的通道均值池化) —— compute 拍数。

    layer_cost() 里 `chpool` 那个分支,原样搬出来的(公式与注释一字未动);
    签名里列的就是这套模型【实际用到】的量,其余共享量由 `**_` 收掉。
    """
    #   CHpool(matrix,reg17 bit6=0x40,FP16):通道均值池化 [W][CHin]→[W]。单趟流式,无权重、无多 pass。
    #   RTL 循环嵌套:
    #     外层空间组(CHPOOL_CTRL_TOP.v 的 CHpool_split_cnt):⌈Win/Tout⌉ 组,每组 Tout 空间位置→Tout 输出通道,
    #       每组一次 read→acc→write DMA 轮(CHpool2mcif_wr_rsp_complete 门控)。
    #     内层读流(CHpool_dat2buf.v 的 len_cnt / CHin_cnt):len_cnt(组内位置≈Tout) × chin(0..⌈CHin/Tout⌉-1)。
    #     Σ组 = Win·⌈CHin/Tout⌉ 个读拍(每拍一个 AXI beat = Tout 通道)。这是 backbone(结构精确)。
    #   归约:通道求和后乘 1/CHin(CHpool_mean_acc.v 的 recip_CH_FP20 硬编码,纯计算不额外加拍)。
    #   归约每读拍 >1 拍:通道求和后乘 1/CHin(CHpool_mean_acc.v 的 recip_CH_FP20)。
    #   bench 实测校准(2026-07,reg23,4 形状 chp_s/m/v/l,tb_soc 仿真=上板同源):
    #     read_beats = Win·⌈CHin/Tout⌉ 是结构精确的读拍数(CHpool_dat2buf.v 的 len_cnt / CHin_cnt 双重计数器),但
    #     每读拍实测 4.61 cyc(FP20 加法树 reduction 逐通道组累加,非单拍消费一 beat),per-组填充 13.5
    #     (组间 read→acc→write 门控 CHpool2mcif_wr_rsp_complete)。2 参数拟合 4 点全 <2.1%(不过拟合)。
    win_chp = layer["win"]; chin_chp = layer["chin"]
    chin_g_chp = ceil_div(chin_chp, tout)                  # 通道组(reduction 维,内层循环)
    n_grp_chp  = ceil_div(win_chp, tout)                   # 空间组数(外层循环)
    read_beats = win_chp * chin_g_chp                      # Σ组 w_in·chin_g(结构精确读拍数)
    compute = int(4.61 * read_beats + 13.54 * n_grp_chp)   # bench 校准:每拍 4.61cyc + 每组 13.5 填充
    return compute


def _compute_elementwise(*, layer, tout, cin, h, w, **_):
    """ElementWise(elem,FP16 逐元素) —— compute 拍数。

    layer_cost() 里 `elementwise` 那个分支,原样搬出来的(公式与注释一字未动);
    签名里列的就是这套模型【实际用到】的量,其余共享量由 `**_` 收掉。
    """
    #   ElementWise(elem,FP16,reg128,start=0x01):纯流式逐元素 out=A op B(0加/1减/2乘),无权重、无多 pass。
    #   RTL 循环嵌套(Elementwise_rdma.v 里 ab_phase 往后的四层计数器 / dat2buf.v):
    #     chin(⌈CHin/Tout⌉) × hin(Hin) × k(Win burst chunks) —— 每 {w,h,chgroup} 吐 1 个 Tout 元素 beat。
    #   backbone = ⌈cin/Tout⌉·Hin·Win 输出 beat(dat2buf 一拍 1 op,appx_FP16 add/mul 1 级)。
    #   带宽受限流式:3 条 DRAM 流(A,B,out)、无复用、单 MCIF 端口。每 beat 搬 Tout 元素、算 1 op →
    #     compute:dma ≈ 1:1;若 A+B+out 经单端口不完全重叠则 dma 主导(下方 roofline 用 max(compute,3·backbone))。
    #   bench 实测校准(2026-07,reg23,4 形状 ew_s/m/l/w,tb_soc 仿真=上板同源):
    #     backbone = ⌈cin/Tout⌉·Hin·Win 是结构精确的输出 beat 数,但每 beat 实测 8.07 cyc——
    #     每个输出要 A读+B读+FP16 op+写,3 流经【单 MCIF 端口】串行不重叠(ElementWise_TOP.v 工作mux),
    #     远非"1 op/beat"。per-row 填充 9.0·(cinT·H)(每行 rdma 重填线缓冲)。2 参数拟合 4 点全 <3.5%。
    el_cinT = ceil_div(cin, tout)
    backbone = el_cinT * h * w                             # 结构精确的输出 beat 数
    compute = int(8.07 * backbone + 9.0 * (el_cinT * h))   # bench 校准:每 beat 8.07cyc + per-row 填充
    if CALIB_ON:
        #   标定版:代价 ∝ 元素数 × DRAM 流条数(DeiT 同一次运行里 GELU 2 流 / 残差加 3 流两点,
        #     每元素拍数之比 1.64 ≈ 3/2 —— 所以标定量是"每元素每流",不是一个乘性系数)。
        #   标定版(逐元素引擎单次调用的板上扫描):每次调用 + 每拍 + 每行;查表(silu·mul、GELU)每拍更贵。
        _lut = str(layer.get("op", "")) == "silu_mul" or _elem_is_lut(layer)
        compute = int(elem_call_cycles(cin, h * w, tout, lut=_lut))
    return compute


def _compute_filter(*, layer, **_):
    """Filter(elem 子功能,1D-conv) —— compute 拍数。

    layer_cost() 里 `filter` 那个分支,原样搬出来的(公式与注释一字未动);
    签名里列的就是这套模型【实际用到】的量,其余共享量由 `**_` 收掉。
    """
    #   Filter(elem 子功能,FP16;S0 权重载入 + S1 数据 split×~113 + S2 峰检):167-tap 1D-conv,单通道 N 样本。
    #     wt_group_num = ⌈Kx/CONV1D_Tin⌉ = ⌈167/21⌉ = 8 组,每组 1 个 21-tap FP16 MAC(Filter_S1_cal.v 的 u0_21ACC)。
    #   S1 compute FSM(Filter_S1_dat_fsm.v 的 Tin_cnt / Out_cnt 两个计数器):Tin_cnt(0..wgrp-1) × Out_cnt(0..Dat_Out_Num-1)。
    #   聚合(~113 split,ΣDat_Out_Num≈N):backbone = N·wgrp = N·⌈Kx/CONV1D_Tin⌉(结构精确)。
    #   bench 实测校准(2026-07,reg23 三阶段累加,3 形状 flt_s/m/v,tb_soc 仿真=上板同源):
    #     每 MAC-组 beat 实测 1.36 cyc(≈1 拍消费 + S0 权重载入/S2 峰检/per-split 线缓冲重填摊入)。
    #     纯 1.36·backbone:大规模(flt_m/v)<1.1%,最小 flt_s -9.3%(一次性填充占比大,同 conv/mvm 最小点模式)。
    #     3 形状平均 3.5%。加 per-split 填充项反而让大规模变差(3 点退化,不过拟合),故只保留 backbone 系数。
    N_filt  = layer.get("dat_num", 10000)
    Kx_filt = layer.get("kx", 167)
    wgrp = ceil_div(Kx_filt, CONV1D_TIN)                   # wt_group_num = ⌈Kx/21⌉
    backbone = N_filt * wgrp                               # ΣDat_Out_Num·wt_group_num(结构精确)
    compute = int(1.36 * backbone)                         # bench 校准:每 MAC-组 beat 1.36cyc
    return compute


def _compute_mvm(*, layer, tout, tin, dram_dw, **_):
    """MVM(matrix;F2W / TRP 两个 variant,给了 heads 时按注意力矩阵乘算) —— compute 拍数。

    layer_cost() 里 `mvm` 那个分支,原样搬出来的(公式与注释一字未动);
    签名里列的就是这套模型【实际用到】的量,其余共享量由 `**_` 收掉。
    """
    #   MVM(matrix,FP16,reg23):feature 流长 dat_reads = H·ci_dt·co_dt(s_fsm_dat.v 循环积)。
    #   F2W/TRP 转置(s_CONV_CTRL_TOP.v:155-183 CHin/CHout swap)→ 权重重载频率不同 → 斜率不同:
    #     F2W:权重每输出 tile 重载(短 stripe 藏不住)→ ≈3.0·dat_reads
    #     TRP:权重每 reduction pass 一次载入 → ≈2.0·dat_reads + ~30·n_tiles(每 p tile 阵列 refill)
    #   系数 3/2 = feature 流 × 重载交织(结构);fill≈23(S_MAC_LATENCY=8+buf4+accum+CDC3)。
    #   有效域 min(ci_dt,co_dt)=1(单头):阵列无双缓冲(cnt 2-bit,credit=9),双大会死锁。
    #   角色(见 s_CONV_CTRL_TOP.v:155-183,与朴素直觉相反):
    #     F2W:token=CHOUT 环 → co_dt=⌈token/8⌉, ci_dt=1(width_in 侧当 reduction=token? 否)
    #     实际按驱动:F2W reg11=width_out(=8→co? 见下),用 bench 形状直接映射:
    #       F2W bench: width_out=8 固定, width_in=token → 有效 ci_dt=1, co_dt=⌈token/8⌉
    #       TRP bench: width_in=8 固定, width_out=token → 有效 ci_dt=⌈token/8⌉, co_dt=1
    #     dat_reads = H·(大维/8)(feature 流长);n_tiles = ⌈H/8⌉·(小维组=1)= ⌈H/8⌉。
    #   系数(结构拟合,循环积回归 s_fsm_dat/s_fsm_wt,非自由曲线):
    #     F2W: 153 + 3.043·dat_reads + 0.38·n_tiles(权重每输出 tile 重载,短 stripe 藏不住)
    #     TRP:  67 + 2.057·dat_reads + 29.54·n_tiles(权重一次载入,但每 p tile ~30 拍 refill)
    MVM_TOUT = tout           # 用搜索的阵列宽度(不硬编码 8)
    H = layer["token"]
    wi, wo = layer["width_in"], layer["width_out"]
    big = max(wi, wo)                                       # 非固定(=token)的那一维
    big_dt = ceil_div(big, MVM_TOUT)
    dat_reads = H * big_dt                                  # feature 流长(小维=1)
    n_tiles_mvm = ceil_div(H, MVM_TOUT)
    #   截距 = 结构填充(MTX_PIPE 17 + prime Tout+1=9 + 流数×T_DDR_ACT),不是魔术数:
    #     TRP 1 条主导流 → 17+9+32 = 58;F2W 数据+权重 2 流 → 17+9+2×32 = 90。
    #   斜率(3.043/2.057)= feature 流 × 权重重载交织(F2W/TRP 转置致重载频率不同,结构),
    #     具体值 bench 定标;29.54(TRP 每 p tile 阵列 refill)≈ Tout+S_MAC_LATENCY+accum。
    trp_fill = MTX_PIPE + (MVM_TOUT + 1) + T_DDR_ACT       # 58
    f2w_fill = MTX_PIPE + (MVM_TOUT + 1) + 2 * T_DDR_ACT   # 90(数据+权重两流)
    if layer.get("variant", "trp") == "f2w":
        # f2w 最小 token(<24)另有权重-列前置未建模,偏低 ~30%(如实标注,不硬凑常数)。
        compute = int(f2w_fill + 3.043 * dat_reads + 0.38 * n_tiles_mvm)
    else:
        compute = int(trp_fill + 2.057 * dat_reads + 29.54 * n_tiles_mvm)
    if CALIB_ON and layer.get("heads"):
        #   标定版:规格给了 heads 就按注意力矩阵乘的真实规模算(QK^T / AV 都是 token×token×head_dim × heads 个头),
        #     不按一次驱动调用的 tile 宽(那样 DeiT 的注意力低估 58 倍)。
        _hd = layer.get("head_dim", max(wi, wo))
        _q = int(layer.get("q_rows", H))          # 查询行数:整段 = token;解码一步 = 1(dse.seq_view 填)
        _mac = layer["heads"] * _q * H * _hd
        _byt = layer["heads"] * FP16_BYTES * (_q * _hd + H * _hd + _q * H)   # Q(或 A)+ K(或 V)+ 分数矩阵
        compute = int(max(_mac / (tout * tin) / CAL_ATTN_EFF,
                          _byt / (CAL_MTX_BW * (dram_dw / 256.0))))
        if _q == 1:
            #   解码一步:固件逐个头各发一次 QKᵀ / AV(acc_qwen.c attention_decode),每次的矩阵很小,
            #   拍数由每次调用的固定开销(配 DMA、流水填充、写回)决定 —— 上面按 DeiT 整段标的式子里没有这一项。
            compute += layer["heads"] * int(layer.get("calls_per_head", 1)) * CAL_DEC_MVM_CALL   # 固件每头分几次发(GPT-2 的 AV 按 Tout 分 4 次)
    return compute


def _compute_proj(*, layer, tout, tin, dram_dw, cin, cout, rd=None, **_):
    """线性投影(matrix,权重分块的 MVM-f2w) —— compute 拍数。

    layer_cost() 里 `proj` 那个分支,原样搬出来的(公式与注释一字未动);
    签名里列的就是这套模型【实际用到】的量,其余共享量由 `**_` 收掉。
    """
    #   线性投影 = 权重分块的 MVM-f2w。块大小由【权重缓存容量】结构算出(非拍常数、非拆到8):
    #     一块权重 = cin_tile × cout_tile × WT_FP16_BYTES ≤ 权重缓存(MTX_WT_BUF_BYTES,8KB→4096 元素)。
    #   双向分块:大 d_model(如 768)下 reduction(cin)本身就超缓存 → cin 也要分块(多趟 DRAM 累加)。
    #     避开 64×64=4096 临界(实测挂死):单块元素上限取 SAFE_WT_ELEM = 缓存/2 = 2048。
    #   这正是架构瓶颈所在:8KB 权重缓存对 768 维 LLM 太小 → 大量分块 → 慢(DSE 如实算出)。
    # 用搜索的阵列宽度(不硬编码 8):Tout16 阵列一拍算 16 列 → dat_reads 结构性减半。
    #   ⚠️注意:斜率系数(3.043/2.057/29.54)与 fill 是 Tout8 板级校准值;结构项(/tout)随档缩放,
    #   但系数本身换档后需重新板测校准(见文件头"局限①换档需重验")。当前按结构外推,待板测核对。
    if is_mx_fmt(layer.get("wfmt")):
        #   权重是 MX 一族的格式:走 GEMM/MX 算子(mx_proj_cycles);档没给就用现有 RTL 那一档。
        _tier = layer.get("mx_tier") or (mx_tiers(16)[0])
        return mx_proj_cycles(int(cin), int(cout), int(layer["token"]), layer["wfmt"], _tier)
    PROJ_TOUT = tout
    tok = layer["token"]
    #   块大小由【实测验证过的安全死锁边界】定,不外推:实测 32×32 组(ci_dt·co_dt=16)跑通、
    #     64×64(=64)挂死;96×8/8×96 单维大也跑通。保守取方块 SAFE_EDGE=32 组(=256 通道/维),
    #     权重 256×256×2B=128KB? 否——组×Tout:32组×8=256 通道,块权重=256×256=64K 元素×2B=128KB。
    #     但 matrix 缓存只 8KB(4096 元素)!所以块还要受缓存限:cin_tile×cout_tile ≤ 4096 元素。
    #     两约束取小:min(死锁边界 256/维, 缓存 4096 元素总量)。8KB 缓存下实为 ~64×64=4096 元素块。
    wt_cap_elem = MTX_WT_BUF_BYTES // WT_FP16_BYTES        # 缓存元素(8KB→4096;GUI 加大档→更大块)
    SAFE_EDGE_CH = 32 * PROJ_TOUT                          # 死锁安全边:32 组=256 通道/维(实测背书)
    # 方块:边长受 min(死锁 256, sqrt(缓存)) 限
    edge = SAFE_EDGE_CH
    while edge * edge > wt_cap_elem and edge > PROJ_TOUT:
        edge -= PROJ_TOUT
    cin_tile  = min(cin,  edge)
    cout_tile = min(cout, edge)
    n_ci_tiles = ceil_div(cin, cin_tile)                 # reduction 分块(多趟 DRAM 累加)
    n_co_tiles = ceil_div(cout, cout_tile)               # output 分块
    ci_dt = ceil_div(cin_tile, PROJ_TOUT)
    co_dt = ceil_div(cout_tile, PROJ_TOUT)
    f2w_fill = MTX_PIPE + (PROJ_TOUT + 1) + 2 * T_DDR_ACT  # 90
    n_tiles_h = ceil_div(tok, PROJ_TOUT)
    dat_reads = tok * ci_dt * co_dt                       # 每块 feature 流长
    #   proj 斜率 ≠ 单头 mvm 的 3.043:proj 是大矩阵(权重跨 token 长驻留=长 stripe),权重重载远
    #   少于单头 mvm 的短 stripe → 斜率约一半。PROJ_F2W_SLOPE=1.41 由 DeiT-S 板验 MVM=230ms 定标
    #   (48 proj @16×16;误差 ~8%,达论文声称档),结构上"长 stripe 更好复用"支持更低斜率。
    #   ⚠仍为单点(DeiT)定标 + Tout16;Qwen/其它形状 + Tout8/32 待板子回来逐形状核对(见文件头局限①)。
    per_tile = f2w_fill + PROJ_F2W_SLOPE * dat_reads + 0.38 * n_tiles_h
    compute = int(per_tile * n_ci_tiles * n_co_tiles)     # 全部权重块串行
    if CALIB_ON:
        #   标定版:roofline = max(MAC floor / 阵列效率, (权重 + 激活) 流量 / 带宽)。
        #     四点(DeiT token=197、Qwen 解码 token=1 的 attn-proj / ffn / lm-head)两参数,残差 +1.3% / −5.4% / +4.2% / +5.7%。
        _cin_p  = ceil_div(cin, tin) * tin
        _cout_p = ceil_div(cout, tout) * tout
        _mac = tok * _cin_p * _cout_p
        _byt = FP16_BYTES * (_cin_p * _cout_p + tok * (_cin_p + _cout_p))
        if rd is None or rd_key(rd, tout) == rd_key(RD_DEFAULT, tout):
            compute = int(max(_mac / (tout * tin) / CAL_MTX_EFF,
                              _byt / (CAL_MTX_BW * (dram_dw / 256.0)),
                              _upsize_read_cycles(_byt, tout, dram_dw)))
        else:
            #   平台读通路 / GEMM 装载宽度(rd_wt_scale):只有权重那一份字节的带宽变,激活照旧;
            #     装载有效位宽 < 256 时还有升宽转换器那一项(按装载宽度算窄口),≥ 256 时没有
            _ws = rd_wt_scale(rd, "gemm_wt", tout, CAL_MTX_BW)
            _eff = rd_eff_bits(rd, "gemm_wt", tout)
            _wb = FP16_BYTES * _cin_p * _cout_p
            _bw_cyc = (_wb / (CAL_MTX_BW * (dram_dw / 256.0) * _ws)
                       + (_byt - _wb) / (CAL_MTX_BW * (dram_dw / 256.0)))
            compute = int(max(_mac / (tout * tin) / CAL_MTX_EFF,
                              _bw_cyc,
                              _upsize_read_cycles(_byt, _eff // 16, 256) if _eff < 256 else 0))
    return compute


#   矩阵口比 DRAM 窄时,读路上多一个升宽转换器(aivado_acc_flat.v 的 u_dma_wide,axi_width_resizer.v 的 g_up)。
#     矩阵口宽 = 16·Tout 位(FP16)。交付的 16×16 LLM / DeiT bit 是 256 → 256 直通,这一项不出现;Tout 8 + 256 位 DRAM 才出现。
#   转换器宽拍用完的同一拍收下一个(窄拍 1 拍一个),u_dma_wide 开 UP_RD_PIPE、同 ID 最多 4 笔在途,
#     所以式子是「窄拍数 + 每笔突发的固定拍数 CAL_UPSIZE_L」。CAL_UPSIZE_L 在 zcu102_llm_t8.bit 上标定,
#     新板测(每 token):attn 4,847,751 / ffn 9,340,892(mf − gelu)/ lm-head 5,898,876 拍;按「最大相对误差最小」定 36
#     (最小二乘 37):残差 −5.3% / −2.1% / +4.9%;留出的 T=5 prefill:attn −5.7% / ffn −3.0%。见 docs/DSE-逐算子标定.md §1.9。
CAL_UPSIZE_L = 36
MTX_BURST_BEATS = 128   # s_F2W_wt2buf / s_dma_wt 一笔固定 128 窄拍(AXI_BURST_LEN)


def _upsize_read_cycles(nbytes, tout, dram_dw):
    port = 16 * int(tout)
    if not CALIB_ON or dram_dw <= port:
        return 0
    beats = ceil_div(int(nbytes), port // 8)
    return beats + ceil_div(beats, MTX_BURST_BEATS) * CAL_UPSIZE_L


def _compute_softmax(*, layer, tout, **_):
    """Softmax(matrix,3 趟) —— compute 拍数。

    layer_cost() 里 `softmax` 那个分支,原样搬出来的(公式与注释一字未动);
    签名里列的就是这套模型【实际用到】的量,其余共享量由 `**_` 收掉。
    """
    #   Softmax(matrix,reg23,start=0x08):3 个串行 pass(求max/exp+sum/归一化,SOFTMAX_TOP.v 的「三趟的 start / done / working」一段),
    #   每 pass 因串行 stage 握手 refill 不重叠 → ~2× 数据流。数据流 = ⌈token/8⌉·token(列组×行)。
    #     cyc ≈ 6·⌈token/8⌉·token + per-chunk 填充。6 = 2(refill)×3(pass)—— 结构,非拟合。
    #   token² 增长的结构根因就是"列组×行 × 3趟 × refill翻倍"。字段:token。Tout 恒 8。
    SM_TOUT = tout if CALIB_ON else 8                      # 标定:Tout 取搜索值(不标定时按 8)
    tok = layer["token"]
    n_heads_sm = layer.get("heads", 1) if CALIB_ON else 1  # 标定:每 block 是 heads 个 token×token 矩阵
    n_chunk = ceil_div(tok, 32)                            # w 轴 32 分块(AXI burst)
    #   填充 = per-pass × per-chunk(不是魔术 +72):3 趟每趟重读内存(SOFTMAX_TOP.v 的 rdma_start = 三个 start 相或),
    #     每 chunk 每趟付一次 前端握手(3)+ DRAM 往返(T_DDR_ACT)。= 3·nchunk·(3+T_DDR)。
    sm_fill = 3 * n_chunk * (3 + T_DDR_ACT)
    compute = int(6 * (int(layer.get("q_rows", tok)) * ceil_div(tok, SM_TOUT)) + sm_fill)   # 行数 = 查询行数(默认 token)
    if CALIB_ON:
        compute = int(CAL_SM_K * n_heads_sm * compute)      # 标定:DeiT-S 板上 758,257 拍
    return compute


def _compute_ln(*, layer, tout, **_):
    """LayerNorm(matrix) —— compute 拍数。

    layer_cost() 里 `ln` 那个分支,原样搬出来的(公式与注释一字未动);
    签名里列的就是这套模型【实际用到】的量,其余共享量由 `**_` 收掉。
    """
    #   LayerNorm(matrix,reg23,start=0x20):stage0(γ/β载入)+ 2 compute pass(mean/var,归一化,
    #   LN_TOP.v 的「各级的 start / done / working」一段),每 pass ~2× → 4·⌈chin/8⌉·token。4 = 2(refill)×2(pass),结构。
    #     字段:token, chin。Tout 恒 8。RMSNorm 硬件路径略异,成本近似同(未单独 bench)。
    LN_TOUT = 8
    tok = layer["token"]; ch = layer["chin"]
    n_chunk = ceil_div(tok, 32)
    chg = ceil_div(ch, LN_TOUT)
    #   填充 = per-chunk 2 次 DRAM 往返(不是魔术 +60):stage1 读输入 + stage2 重读输入
    #     (LN_TOP.v:stage1_start = stage0_done、stage2_start = stage1_done,stage 串行,输入读两遍;γ/β 小 burst 摊入)。每 chunk 付一遍。
    #     = nchunk·(MTX_PIPE 17 + 2×T_DDR_ACT) ≈ nchunk·81(bench 反读 ~84,一致)。
    ln_fill = n_chunk * (MTX_PIPE + 2 * T_DDR_ACT)
    compute = int(4 * (tok * chg) + ln_fill)
    if CALIB_ON:
        #   标定版(按 128 个 token 分段的四参数式,见 CAL_LN_* 的说明):
        #     Σ段 [D + chg·(c + e·[Ts ≥ 2]) + 4a·chg·Ts] = nseg·D + chg·(nseg·c + n2·e) + 4a·chg·token,
        #     n2 = token ≥ 2 的段数(只有最后一段可能只剩 1 个 token)。整数算(万分之一),和 Lean Dse.lean 的 .ln 逐位相同。
        chg = ceil_div(ch, tout)
        nseg = ceil_div(tok, LN_SEG)
        n2 = nseg - (1 if tok - LN_SEG * (nseg - 1) == 1 else 0)
        compute = (round(CAL_LN_A * 4 * 10000) * tok * chg
                   + chg * (round(CAL_LN_C * 10000) * nseg + round(CAL_LN_E * 10000) * n2)
                   + round(CAL_LN_D * 10000) * nseg) // 10000
    return compute


#   成本模型种类 → compute 函数。新算子有各自专属分支,不走 conv 通用式;
#   表里查不到的种类(含根本不认识的类型)由 layer_cost() 落到 _compute_conv 兜底,并标 modeled=False。
_COMPUTE = {
    "depthwise": _compute_depthwise,
    "convdw": _compute_convdw,
    "pool": _compute_pool,
    "chpool": _compute_chpool,
    "elementwise": _compute_elementwise,
    "filter": _compute_filter,
    "mvm": _compute_mvm,
    "proj": _compute_proj,
    "softmax": _compute_softmax,
    "ln": _compute_ln,
}


def layer_cost(layer, tout, tin, buf_bytes, dram_dw, reuse, rd=None, elem_tout=None):
    """估一层在给定配置下的 latency(cycle)。窄平台(rd 的平台位宽 64 / 128,见 rd_narrow_dw)走 DRAM_DW 那条已有的路。"""
    if rd is not None and dram_dw == 256:
        _ndw = rd_narrow_dw(layer, tout, rd)
        if _ndw is not None:
            #   平台比这个算子一拍收的位数窄:整条访存按平台位宽走(DRAM_DW 模型:带宽按 位宽 / 256 线性缩,不含延迟那一项,偏保守)。
            #   逐元素 / LN / softmax / 注意力这几个流式引擎的标定拍数里已经含着 256 位时的流(延迟不看 dma_total),窄了要另算:
            #     流式引擎没有算力能把搬运藏在后面 → 多出来的搬运时间直接加上(256 时的拍数 + 窄路比 256 多出来的 dma);
            #     协同仿真里逐元素 Tout 16 @ 128 比 @ 256 慢 2.36 倍(没有访存延迟,搬运占得更多),这个加法是板上的中间估计;
            #     其余(GEMM / 卷积)走 DRAM_DW 模型,再保证不比「把全部字节从窄路搬完」快。
            c0 = _layer_cost(layer, tout, tin, buf_bytes, dram_dw, reuse, None, elem_tout)
            c = dict(_layer_cost(layer, tout, tin, buf_bytes, _ndw, reuse, None, elem_tout))
            d0, dn = float(c0.get("dma_total") or 0), float(c.get("dma_total") or 0)
            lat = c["latency"]
            if d0 > 0 and dn > 0:
                if str(layer.get("type")) in _STREAM_TYPES:
                    #   协同仿真标的(narrow.stream_alpha):平台 = 口的一半时逐元素 / LN / softmax 慢 2.26 ~ 2.40 倍、四分之一时 4.16 倍 →
                    #     拍数 × (1 + α × (口 / 平台 − 1)),α 按五格的最大相对误差最小取(1.18,最大 9.3%);至少也要加上多搬的那部分
                    _al = float(((platform_registry().get("narrow") or {}).get("stream_alpha") or {}).get("value", 0.0))
                    _r = float(layer_port_bits(layer, tout)) / float(_ndw)
                    lat = max(lat, int(round(c0["latency"] + dn - d0)), int(round(c0["latency"] * (1.0 + _al * (_r - 1.0)))))
                else:
                    lat = max(lat, int(round(dn)) if d0 <= c0["latency"] else int(round(c0["latency"] * dn / d0)))
            if lat != c["latency"]:
                c["latency"] = lat
                c["bound"] = "dma"
            c["narrow_dw"] = _ndw
            return c
        if rd_key(rd)[0] < 256:
            #   平台不比算子的口窄:算子自己的口是瓶颈,基本和 256 一样;平台正好等于口(< 2 倍)时没有余量吃掉握手 / 突发之间的空拍,
            #     访存那部分慢一点(narrow.equal_port_penalty,按协同仿真标的:访存为主的小调用慢 2% ~ 6%)
            c = _layer_cost(layer, tout, tin, buf_bytes, dram_dw, reuse, None, elem_tout)
            if rd_key(rd)[0] < 2 * layer_port_bits(layer, tout) and c.get("latency"):
                pen = float(((platform_registry().get("narrow") or {}).get("equal_port_penalty") or {}).get("value", 0.0))
                frac = min(1.0, float(c.get("dma_total") or 0) / float(c["latency"]))
                if pen > 0 and frac > 0:
                    c = dict(c, latency=int(round(c["latency"] * (1.0 + pen * frac))))
            return c
    return _layer_cost(layer, tout, tin, buf_bytes, dram_dw, reuse, rd, elem_tout)


def _layer_cost(layer, tout, tin, buf_bytes, dram_dw, reuse, rd=None, elem_tout=None):
    """估一层在给定配置下的 latency(cycle)。
    layer: {type, cin, cout, h, w, ky, kx}(fc 当 1x1 conv:ky=kx=1,h=w=1)。
    reuse: (wt_reuse, dat_reuse) 布尔对(权重驻留 / 激活驻留)。
    rd: 平台读通路 / 算子收数宽度(rd_options 的一项;None = 今天的 256 位平台),只影响 GEMM / INT8 卷积的权重流。
    elem_tout: 逐元素引擎的档(逐算子档位时它可以和 matrix 不同;只用在投影归约切段的部分和加上);None = 和 tout 相同。
    返回 dict:compute/dma_wt/dma_act/dma_out/latency + 分批分块信息。
    """
    if layer.get("only"):
        #   只在某种固件 / 某种看法下才有的层(例如 Qwen MX 固件解码时 q/k/v 的 bias 加):默认不算,
        #   由 _Evaluator 在条件满足时去掉 only 再算。
        return {"compute": 0, "dma_wt": 0, "dma_act": 0, "dma_out": 0, "dma_total": 0, "op_latency": 0,
                "wall_latency": 0, "latency": 0, "n_wt_batch": 1, "n_hout_block": 1, "bound": "skip",
                "modeled": True, "kind": str(layer.get("type")), "skipped": True}
    if layer.get("im2col") and layer.get("type") in ("conv", "convres"):
        #   im2col:输入层在主机上摊平成 1×1(交付的 ResNet-50 / MobileNetV2 的 stem 就是这样跑的:models/fw_specs/*.json 的
        #     input.stem_im2col,cin = 3·k·k、按输出分辨率读)。层表照网络本来的样子写 7×7 / 3×3,加这个标记说明部署的形状;
        #    按 7×7、cin = 3 补到 Tin 算的话,64×32 上 ResNet-50 的 stem 会估成 182 万拍,板上是 15 万。
        _s = layer.get("stride", 1)
        layer = {**layer, "cin": layer["cin"] * layer.get("ky", 1) * layer.get("kx", 1), "ky": 1, "kx": 1,
                 "h": ceil_div(layer["h"], _s), "w": ceil_div(layer["w"], _s), "stride": 1, "im2col": False}
    layer, typ, _has_res = _normalize_layer_type(layer)
    layer, cin, cout, h, w, ky, kx = _layer_dims(layer, typ)
    stride = layer.get("stride", 1)
    hout = ceil_div(h, stride)                     # same-padding 近似(MNIST 用 pad=1 s=1)
    wout = ceil_div(w, stride)

    cin_pad  = ceil_div(cin, tin) * tin
    cout_pad = ceil_div(cout, tout) * tout

    #   数据/权重每元素字节。现有已校准算子(conv/fc/pool INT8 + matrix mvm/proj/softmax/ln)保持
    #     原行为(=1 字节:INT8 直接对;matrix 虽 FP16 但 compute 独立校准主导,DMA 一直按 1 字节估,不动)。
    #     新增 elem 家族(elementwise/filter/chpool)是 FP16 且 DMA 可能主导 → 按真实 2 字节估。
    _newfp16 = typ in ("chpool", "elementwise", "filter")
    _wt_byte  = FP16_BYTES if _newfp16 else WT_BYTES
    _act_byte = FP16_BYTES if _newfp16 else ACT_BYTES
    #   INT8 卷积的 INT4 权重档(配方 int4w,W4A8):_Evaluator 按这一层选的格式在层上加 wt_bits。只有权重的字节按位宽缩
    #     (两个权重一个字节:权重流、权重缓存能装的组数都跟着变);激活、输出、残差仍是 INT8 字节,不变。没有 wt_bits = INT8,式子一字不动。
    _wbits = int(layer.get("wt_bits") or 8) if typ in ("conv", "fc", "convres") else 8
    if _wbits != 8:
        _wt_byte = Fraction(WT_BYTES * _wbits, 8)

    # ---- 权重总量 & 是否分批(超权重缓存 → 按 chout 切)----
    #   流式无权重算子(elem 的 ElementWise/Filter、chpool 通道均值)没有脉动阵列权重 → wt_total=0,不分批。
    #     (Filter 的 167-tap 系数是一次性小 BRAM 载入,不进 chout 分批循环;compute 已计入。)
    if typ in ("elementwise", "chpool"):
        wt_total = 0
    elif typ == "filter":
        wt_total = kx * _wt_byte                           # 167-tap 一次性小权重(不分批)
    else:
        wt_total = ky * kx * cout_pad * cin_pad * _wt_byte
        if _wbits != 8:
            wt_total = -(-wt_total // 1)                   # INT4:字节数取整(cin_pad 是 Tin 的倍数,本来就是整数)
    n_wt_batch = max(1, ceil_div(wt_total, buf_bytes)) if wt_total else 1
    if CALIB_ON and typ in ("conv", "fc", "convres") and wt_total >= buf_bytes:
        #   卷积按整组输出通道分批,与固件一致:一组 = Tout 个输出通道,一组权重 per_cog = ky·kx·cin_pad·Tout 字节。
        #     按字节数 ⌈总量 / 缓存⌉ 算会少算批数(512 通道的层在 256 KB 下是 16 批,不是 9 批)。
        #   一批装几组照生成的固件(models/gen_firmware.py 的 split_of:一次调用的权重要严格小于缓存)= ⌊(缓存 − 1) / per_cog⌋ 组,
        #     至少 1 组;整层权重正好等于缓存时也分两批。按 ⌊缓存 / per_cog⌋ 算的话,per_cog 整除缓存的 1×1 层会少算一批
        #     (ResNet-50 64×32 + 1 MB 上 6 层、32×32 + 256 KB 上 19 层和板上的调用次数对不上)。
        #   层上写了 avoid_lone_tail(交付的 VGG-16 手写固件 acc_vgg16_pc_*.c 的做法):最后一批只剩一组时每批少装一组,
        #     直到不剩单组(每批多于 2 组时才减);VGG-16 64×32 + 512 KB 的 512 通道层因此是 8 批(一批 2 组),不是 6 批。
        _per_cog = ky * kx * cin_pad * tout * _wt_byte
        _groups = ceil_div(cout_pad, tout)
        _cog_per_batch = max(1, (buf_bytes - 1) // max(1, _per_cog))
        if layer.get("avoid_lone_tail"):
            while _cog_per_batch > 2 and _groups % _cog_per_batch == 1:
                _cog_per_batch -= 1
        n_wt_batch = ceil_div(_groups, _cog_per_batch)
    cout_per_batch = ceil_div(cout_pad, n_wt_batch)

    # ---- 激活总量 & 是否分块(超激活缓存 → 按 Hout 切)----
    act_total = cin_pad * h * w * _act_byte
    n_hout_block = max(1, ceil_div(act_total, buf_bytes))
    _rows_in = h
    if CALIB_ON and typ in ("conv", "fc", "convres") and typ != "fc":
        #   INT8 卷积的条带按激活缓存(128 KB,不随权重缓存那个旋钮变)算,和生成的固件一致(models/templates/cnn_resnet.c.tmpl):
        #     输入整个装得下就一次算完;装不下时一条带读进 ⌊缓存 / 一行字节⌋ 行,出 (行数 − ky) / stride + 1 行。
        if act_total <= CONV_DAT_BUF_BYTES:
            n_hout_block = 1
        else:
            _rows_fit = max(ky, CONV_DAT_BUF_BYTES // max(1, cin_pad * w * _act_byte))
            _oh = max(1, (_rows_fit - ky) // max(1, stride) + 1)
            n_hout_block = ceil_div(hout, _oh)
            _rows_in = sum((min(_oh, hout - _oy) - 1) * stride + ky for _oy in range(0, hout, _oh))
    hout_per_block = ceil_div(hout, n_hout_block)

    # ---- 计算 cycle(结构化:从 RTL FSM 循环嵌套推导,roofline max(compute,dma))----
    chout_groups = ceil_div(cout_pad, tout)
    chin_groups  = ceil_div(cin_pad,  tin)
    out_pixels   = hout * wout
    n_wt_tiles   = chout_groups * chin_groups * ky * kx        # 权重 tile 数(Tin×Tout 一组)
    compute = _COMPUTE.get(typ, _compute_conv)(
        layer=layer, tout=tout, tin=tin, dram_dw=dram_dw, reuse=reuse,
        cin=cin, cout=cout, h=h, w=w, ky=ky, kx=kx, hout=hout, wout=wout,
        cin_pad=cin_pad, cout_pad=cout_pad, n_wt_batch=n_wt_batch,
        _wt_byte=_wt_byte, _act_byte=_act_byte, n_wt_tiles=n_wt_tiles, out_pixels=out_pixels,
        n_strips=n_hout_block, rows_in=_rows_in, has_res=_has_res, rd=rd)
    if typ == "pool":
        #   pool 的输出行数按 2×2 s2 算,下面的 dma_out 用这个 hout(_compute_pool 改不到这里的局部变量)。
        hout = ceil_div(h, 2)
    compute = max(compute, mac_latency(tout, tin))             # 极小层不低于流水填充

    # ---- DMA cycle:字节数 / (DRAM_DW/8 字节每拍)----
    #   复用的物理约束:权重/激活总是要【第一次】从 DRAM 搬进来;复用省的是
    #     "层内多轮之间的【重复】搬运"。所以:
    #     - wt_reuse 只在【分块】(同权重扫多块激活)时省 → 省下 (块数-1) 次权重搬;
    #     - dat_reuse 只在【分批】(同激活多批权重)时省 → 省下 (批数-1) 次激活搬。
    #     不分批/分块时复用无意义(没有"下一轮"),按不复用算(避免虚假归零)。
    bytes_per_beat = dram_dw // 8
    wt_reuse, dat_reuse = reuse
    # 权重:每块都要搬一遍权重(n_hout_block 次);wt_reuse=1 且分块>1 → 只搬 1 次
    wt_fetch_times  = 1 if (wt_reuse and n_hout_block > 1) else n_hout_block
    dma_wt  = ceil_div(wt_total, bytes_per_beat) * wt_fetch_times // max(1, n_hout_block)
    if not wt_reuse:
        dma_wt = ceil_div(wt_total, bytes_per_beat)          # 不复用:全量(含各块重复)按整层一次估
    else:
        dma_wt = ceil_div(wt_total, bytes_per_beat)          # 复用:权重只搬一次整层
    # 激活:每批都要搬一遍激活(n_wt_batch 次);dat_reuse=1 且分批>1 → 只搬 1 次
    if not dat_reuse:
        dma_act = ceil_div(act_total, bytes_per_beat) * n_wt_batch   # 不复用:每批重搬激活
    else:
        dma_act = ceil_div(act_total, bytes_per_beat)               # 复用:激活只搬一次
    out_total = cout_pad * hout * wout * ACT_BYTES
    dma_out = ceil_div(out_total, bytes_per_beat)
    #   ConvRes:比普通 conv 多读一路残差(mcif_rd_4r 通道2,ResAdd),= 输出张量大小(逐元素加同拍流出,
    #     compute 不变;唯一增量是这路残差读)。归到 dma_act(激活侧额外读入)。
    dma_res = ceil_div(out_total, bytes_per_beat) if _has_res else 0

    dma_total = dma_wt + dma_act + dma_out + dma_res
    # CPU 摆输入量(conv=输入元素数, fc=cin):板上 run_* 里 CPU 逐个写 DRAM 的开销源
    cpu_in = cin * h * w if typ != "fc" else cin

    # ---- latency(双层,FPGA 硬件性能计数器 reg34-37 校准)----
    #   纯算子 latency = compute(=fsm_dat):DMA 与计算完全重叠,访存被掩盖(硬件 double-buffer)。
    #     bench 10 层验证 fsm_wt/fsm_dat=1.00,即算子活跃拍=计算拍,DMA 不额外暴露。留一 ~10%。
    #   墙钟 latency(CPU 视角)= 纯算子 + 轮询/配 CSR 开销(CAL_POLL,与算子无关的固定伪影):
    #     实测 mcyc - fsm_dat ≈ 4000~15000 拍全是 CPU 轮询 done + 配 CSR(见 acc-done-interrupt,
    #     改中断可消除)。轮询开销随 DMA 量略变(等 DMA 久),近似 CAL_POLL + 0.x*dma。
    #   pack = n:固件把 n 张图沿通道打包成一趟(交付的 ResNet-20 前 7 层 16 通道,两张图一起占满 32 宽的阵列,
    #     docs/ResNet20-roofline-2img-packing.md),每张图分到 1/n。层表里写了才算,DSE 不自己决定打不打包。
    #   归约切段的部分和加(RED_MAX_DEFAULT 的说明):固件在投影里做,算进这一层;split_add 单独给出,方便对账的时候
    #     放回板上计数器那一边(DeiT 的固件把它们记在 elem 里,GPT-2 / Qwen / Gemma 的记在投影里)。
    split_add = 0
    if CALIB_ON and typ == "proj" and not is_mx_fmt(layer.get("wfmt")):
        _chunks = ceil_div(cin, max(1, int(layer.get("red_max", RED_MAX_DEFAULT))))
        if _chunks > 1:
            split_add = int((_chunks - 1) * elem_call_cycles(cout, h * w, elem_tout or tout))
            compute += split_add
    _pack = max(1, int(layer.get("pack", 1)))
    if _pack > 1:
        compute = int(compute / _pack)
    op_latency   = compute                                       # 纯算子(加速器视角,DMA 隐藏)
    poll_ovhd    = int(CAL_POLL + 0.4 * dma_total)               # CPU 轮询/配 CSR 伪影(墙钟才有)
    wall_latency = op_latency + poll_ovhd                        # CPU 墙钟(含轮询)
    latency = op_latency                                         # 默认报纯算子(硬件真实吞吐)

    return {
        "compute": compute, "dma_wt": dma_wt, "dma_act": dma_act, "dma_out": dma_out,
        "dma_total": dma_total, "cpu_in": cpu_in,
        "op_latency": op_latency, "wall_latency": wall_latency,
        "latency": latency, "n_wt_batch": n_wt_batch, "n_hout_block": n_hout_block, "split_add": split_add,
        "wt_total": wt_total, "act_total": act_total,
        "bound": "compute" if compute >= dma_wt + dma_act else "dma",
        #   这一层的类型到底建模过没有。False = 它掉进了通用式兜底,数字不可信。
        "modeled": typ in _MODELED_TYPES,
        #   走的是哪套成本模型(别名规整之后的)。报告印这个而不是 layer["type"]:
        #     dw 卷积在规格里写成 type:"conv"+depthwise:true,印 type 会让人以为套的是 conv 通用式;
        #     印实际 kind 才能一眼看出分支走对没有。
        "kind": ("mx" if typ == "proj" and is_mx_fmt(layer.get("wfmt")) else typ),
    }

# ============================ 复用方案枚举 ============================
def reuse_options(layer, prev_layer):
    """给出本层【合法且有意义】的复用方案候选。
    - wt_reuse 有意义:当层分块(同权重扫多块激活)时,块间权重可驻留;
    - dat_reuse 有意义:当层分批(同激活多批权重)时,批间激活可驻留;
    - 层间不复用(每层权重/激活都不同,跨层无驻留)。
    返回 [(name, (wt_reuse, dat_reuse)), ...]。这里给"层内多轮"的复用,由 cost model 的分批/分块决定是否真省。
    """
    return [
        ("no-reuse",          (False, False)),   # 都重搬(安全基线,当前 MNIST 用这个)
        ("weight-stationary", (True,  False)),   # 权重驻留:分块扫激活时省重复搬权重
        ("input-stationary",  (False, True)),    # 激活驻留:分批出通道时省重复搬激活
        ("both-stationary",   (True,  True)),    # 都驻留(同数据多配置的特殊场景)
    ]

# ============================ DSE 主搜索 ============================
def min_dram_dw(prec, tout):
    """这个 Tout 下 `DRAM_DW` 的下界,低于它就建不出来。

    一笔突发是 `AXI_BURST_LEN`(128) 拍,窄侧拍数 = 一笔字节数 / (DRAM_DW/8);
    而 **AXI 的 ARLEN/AWLEN 只有 8 位 = 最多 256 拍**,超了 `axi_width_resizer`
    会**静默截断**,上下游对不上长度、算子饿死而一点错都不报(踩坑总账 §9.43)。
    包络:`DRAM_DW >= 4*Tout`(INT8)/ `>= 8*Tout`(FP16)。
    ⚠ 同一条约束 `scripts/check_axi_param_consistency.py` 在**入库 build tcl** 上也把着 ——
      两处必须同源,别各写一份。
    """
    return (8 if prec == "fp16" else 4) * int(tout)


def require_net_spec(model):
    """dse / generate / build 吃的是 net spec(有 "layers")。把 HuggingFace 的 config.json 直接递进来时,
    不在这里拦的话,会在 model_precision 里报 KeyError: 'layers' 的异常栈;这里说清楚该先跑哪条命令。"""
    if isinstance(model, dict) and isinstance(model.get("layers"), list):
        return
    hf = isinstance(model, dict) and any(k in model for k in ("hidden_size", "architectures", "model_type", "num_hidden_layers"))
    if hf:
        raise SystemExit(T("这是 HuggingFace 的 config.json,不是 net spec。先转换:\n"
                           "  python aivado.py import-hf <这个文件> -o models/nets/<名字>.json\n"
                           "再对转出来的 models/nets/<名字>.json 跑 dse / generate / build。",
                           "This is a HuggingFace config.json, not a net spec. Convert it first:\n"
                           "  python aivado.py import-hf <this file> -o models/nets/<name>.json\n"
                           "then run dse / generate / build on models/nets/<name>.json."))
    raise SystemExit(T("这个文件不是 net spec(没有 \"layers\" 列表)。net spec 的样子见 models/nets/ 下的文件。",
                       "This file is not a net spec (no \"layers\" list). See the files under models/nets/ for the format."))


def explore(model, fixed_hw=None, topn=3):
    """对每层扫 (Tout,Tin,buf,DRAM_DW,复用) 全组合,选 latency 最优。
    fixed_hw: dict 固定部分硬件(如 {'Tout':8}),其余仍搜索。
    返回逐层结果 + 整网汇总。"""
    require_net_spec(model)
    touts = [fixed_hw['Tout']] if fixed_hw and 'Tout' in fixed_hw else tout_choices(model)
    fixed_tin = fixed_hw['Tin'] if fixed_hw and 'Tin' in fixed_hw else None
    bufs  = [fixed_hw['buf']]  if fixed_hw and 'buf'  in fixed_hw else BUF_CHOICES
    ddws  = [fixed_hw['DRAM_DW']] if fixed_hw and 'DRAM_DW' in fixed_hw else DRAM_DW_CHOICES

    #   并列时偏向【建得出来】的 DRAM_DW。见下面 cands.sort 的说明。
    prec = model_precision(model)

    layers = model["layers"]
    per_layer = []
    #   内容相同的层(名字除外)代价相同,同一组参数只算一次(_layer_sig);候选表每层各拷一份(下面的 {**c})
    sigs, memo = _SigTable().ids(layers), {}

    def _cost(li, tout, tin, buf, ddw, rflag):
        k = (sigs[li], tout, tin, buf, ddw, rflag)
        if k not in memo:
            memo[k] = layer_cost(layers[li], tout, tin, buf, ddw, rflag)
        return memo[k]

    for li, layer in enumerate(layers):
        cands = []
        hw = [(tout, tin) for tout in touts for tin in ([fixed_tin] if fixed_tin else tin_range(tout))]
        for (tout, tin), buf, ddw in itertools.product(hw, bufs, ddws):
            if not (tout <= tin <= 2 * tout):      # 阵列约束
                continue
            # 先探这个硬件配置下会不会分批/分块(决定哪些复用方案【有意义】)
            probe = _cost(li, tout, tin, buf, ddw, (False, False))
            splits = probe["n_wt_batch"] > 1 or probe["n_hout_block"] > 1
            for rname, rflag in reuse_options(layer, None):
                # 不分批不分块 → 复用无意义,只保留 no-reuse(避免虚假"最优复用")
                if not splits and rname != "no-reuse":
                    continue
                # 分块才有意义的 weight-stationary;分批才有意义的 input-stationary
                if rname == "weight-stationary" and probe["n_hout_block"] <= 1:
                    continue
                if rname == "input-stationary" and probe["n_wt_batch"] <= 1:
                    continue
                if rname == "both-stationary" and not (probe["n_wt_batch"] > 1 and probe["n_hout_block"] > 1):
                    continue
                c = _cost(li, tout, tin, buf, ddw, rflag)
                cands.append({
                    "Tout": tout, "Tin": tin, "buf_kb": buf//1024, "DRAM_DW": ddw,
                    "reuse": rname, **c,
                })
        #   次级键:并列时偏向建得出来的 DRAM_DW(见 min_dram_dw)。
        #     它**只在 latency 完全相同时**起作用,所以任何一个延迟数字都不可能变
        #     —— 10 个入库模型实测逐一 1.00x。
        #     不加这一条的话:在 DRAM_DW 根本不影响延迟的层上(大量 transformer 层就是),
        #     稳定排序会原样留下 DRAM_DW_CHOICES 里的第一个(=32),于是报告把
        #     `Tout32 + DRAM_DW=32` 当「最优」印出去 —— 而那个组合建出来会被 ARLEN
        #     静默截断。实测 10 个模型里 9 个会这样,tiny_transformer 26/32 层。
        if not cands:
            sys.stderr.write(T("层 %d(%s)在给定的硬件范围里没有任何可行配置(Tout 可选 %s,要求 Tout <= Tin <= 2·Tout)。\n",
                               "layer %d (%s) has no feasible configuration in the given hardware range "
                               "(Tout choices %s, with Tout <= Tin <= 2*Tout).\n") % (li, layer.get("name", "?"), touts))
            sys.exit(1)
        cands.sort(key=lambda x: (x["latency"],
                                  0 if x["DRAM_DW"] >= min_dram_dw(prec, x["Tout"]) else 1))
        per_layer.append({"layer": layer, "cands": cands[:topn], "best": cands[0]})
    return per_layer

# ============================ 数值精度与 MX 算子 ============================
#   精度是搜索的一维:transformer 的 proj 层按层表 precision.classes 分成几类(Qwen 是 注意力投影 / FFN gate·up / FFN down 三类),
#     每类各选一种权重格式。格式(配方)登记在 models/precision_formats.json(元素位宽、缩放怎么摆、落到算子上的 act / wt / wt_scale / out、
#     上没上过板、面积);哪个算子能执行它由 gui/ops_builtin.json 的 formats 按四个角色对出来(op_formats),不写死。
#   精度约束跟模型走:层表的 precision.measured 列出量过精度的组合和实测值,用户给容许损失(默认 困惑度相对上升 ≤ 1%、
#     top-1 下降 ≤ 0.5 个百分点),超了的、没量过的、要 RTL 改动的都不参与,并在报告里说明原因。
#   MX 算子(GEMM 的 MX 档,src/operator/ops/mx)的延迟:权重流每拍一拍(总线 256 位 = 一拍 256/元素位宽 个权重),每一行权重
#     = ⌈K·元素位宽/256⌉ 个数据拍 + 缩放拍(块缩放:每 block 个元素一个缩放字节;按通道:每行一个缩放),
#     外加每次调用的固定开销 CAL_MX_CALL 和激活量化(每个 token K/16 拍)。在板上 Qwen MXINT8 解码三段上标定,MXFP4 的上板测量留出检验
#     (python models/verify_calib.py 末尾「MX 算子」一段)。
#   MX 的档位照矩阵算子的口径:MX_TOUT(跟阵列 Tout 走)× 数据 / 权重缓存容量;缓存够时 prefill 里一次读进的权重给多个 token 用,
#     解码一次只有一个 token,受权重带宽限制,与档位无关。现在 RTL 里只有一档(Tout 16、每个 token 重读权重),面积量过;
#     其余档的面积等 mx-all 那一路的扫描数据,登记表里是 null,DSE 照样算延迟,但不拿它们选型。
PRECISION_REG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "precision_formats.json")
_REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_TOL = {"ppl": 1.0, "top1": 0.5}     # 困惑度相对上升 %,top-1 下降(百分点)
HW_CAPS = set()                              # 硬件现有的附加能力(例如 "rotation" = 激活旋转);现在一样都没有
CAL_MX_EFF  = 1.0     # 权重流每拍收几拍(板上实测 FFN 1,020 万拍 vs 按字节算 1,011 万拍 → 吃满)
CAL_MX_CALL = 310     # 每次调用的固定拍数(配寄存器、起停、写回尾巴);三段标定的最大误差最小化。2026-12-09 晚在交付的纯 PS llm_mx_pso(8 行)上
                      #   按 MX 算子本身重标(-DQKAVSPLIT 量出的「投影窗口里进 p_mvm 的部分」,qkav_split.py;三段最大误差 0.13%)。
                      #   之前的 1340 是在投影**窗口**上拟合的,注意力投影的窗口里包着 72 次 q / k / v 偏置加(每次前后两次 cache_wb,
                      #   共约 10.9 万拍 / token),而偏置加的引擎时间层表里另有逐元素层(only: mx),等于算了两遍;
                      #   偏置加前后的刷写现在记在每 token 的 CPU 常数里(层表 qwen05b.json 的 cpu_per_token.mx)。
                      #   更早的 2000 是混合平台 llm_mx.bit 上标的。
MX_ACT_LANES = 16     # 激活量化每拍 16 个元素(每块 32 个 7 拍,docs/MX算子-设计与验证.md)
OBJECTIVES = ("table", "decode", "request")

_REG_CACHE = {}


def unit_formats():
    """{算子单位: {CSR 算子名: 格式全集}},来自 gui/ops_builtin.json 的 formats(只列 RTL 能编进去的)。结果缓存。"""
    if "units" not in _REG_CACHE:
        d = json.load(open(os.path.join(_REPO_ROOT, "gui", "ops_builtin.json"), encoding="utf-8"))
        _REG_CACHE["units"] = {k: v.get("formats", {}) for k, v in d.items()
                               if not k.startswith("__") and isinstance(v, dict)}
    return _REG_CACHE["units"]


def recipe_fits(r, fm, default=False):
    """配方 r 的四个角色是否都在一个 CSR 算子的格式全集 fm 里(这个算子没有 wt_scale 时不看它)。
    default=True 时比交付的选择:fm["default"] 里给了的角色用它,没给的用全集。"""
    sel = dict(fm, **fm.get("default", {})) if default else fm
    return (r["act"] in sel["act"] and r["wt"] in sel["wt"] and r["out"] in sel["out"]
            and ("wt_scale" not in sel or r["wt_scale"] in sel["wt_scale"]))


def precision_registry():
    """读格式登记表,补上「RTL 里有没有」:有没有哪个算子的格式全集能执行它(recipe_fits)。结果缓存。"""
    if "reg" in _REG_CACHE:
        return _REG_CACHE["reg"]
    reg = json.load(open(PRECISION_REG, encoding="utf-8"))
    for k, f in reg["formats"].items():
        f["key"] = k
        f["rtl_ok"] = any(recipe_fits(f, fm) for ops in unit_formats().values() for fm in ops.values())
    _REG_CACHE["reg"] = reg
    return reg


# ---------------- 平台读通路(256 / 512 位)和各算子一拍收多少位 ----------------
#   设计见 docs/多HP口-其他设计分析-2026-12-09.md §5,登记表 models/platform_rd.json。两个量:
#     平台读通路 rd["bits"](整颗 bit 一个值;512 = 两条 256 位链经 axi_rd_2path 走 HP2 / HP3,必须两个口)、
#     算子收数宽度:GEMM 的权重装载 rd["gemm_wt"](位;0 = 原生 16·Tout 位,一拍一行;2·16·Tout = 一拍两行)、
#     INT8 卷积的权重装载 rd["conv_wt"](位;原生 256);MX 的读口是 MX 档自己的 rd_dw。
#   有效位宽 = min(平台, 算子装载)。GEMM:有效位宽 ≥ 256 时权重流带宽按 有效位宽 / 256 放大(标定点是 256);
#     < 256(Tout 8 原生 128 位)时照旧走升宽转换器那一项(_upsize_read_cycles)。卷积:有效位宽 / 256。
#     平台 512 而算子仍是 256 位时只乘 (1 + platform_only_gain)(板上「矩阵权重单走 HP3」−1.2%)。
#   所以阵列小的时候 256 就够:Tout 8 的 GEMM 一拍两行正好 256 位,平台加宽没有用;Tout 16 一拍一行也是 256;
#     要 512 才有用的是「算子一拍要的 > 256 位」—— Tout 16 一拍两行、Tout 32(原生就是 512 位)、MX 读口 512。
#   rd = None / RD_DEFAULT 表示今天的平台,所有式子和以前逐字相同。
PLATFORM_REG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "platform_rd.json")
RD_DEFAULT = {"bits": 256, "gemm_wt": 0, "conv_wt": 256}


def platform_registry():
    if "plat" not in _REG_CACHE:
        _REG_CACHE["plat"] = json.load(open(PLATFORM_REG, encoding="utf-8"))
    return _REG_CACHE["plat"]


def gemm_native_bits(tout):
    """GEMM 权重装载原生一拍几位:一行 Tout 个 FP16。"""
    return 16 * int(tout)


def rd_key(rd, tout=None):
    """缓存键 / 比较用:(平台位宽, GEMM 权重装载位宽(0 = 原生), 卷积权重装载位宽)。给了 tout 时 GEMM 原生那一档归成 0。"""
    r = rd or RD_DEFAULT
    gw = int(r.get("gemm_wt") or 0)
    if tout is not None and gw == gemm_native_bits(tout):
        gw = 0
    return (int(r.get("bits", 256)), gw, int(r.get("conv_wt", 256)))


def gemm_wt_bits(rd, tout):
    gw = rd_key(rd)[1]
    return gw if gw else gemm_native_bits(tout)


def rd_eff_bits(rd, op, tout):
    """op 的权重流实际能用几位:min(平台, 算子装载)。"""
    bits = rd_key(rd)[0]
    intake = gemm_wt_bits(rd, tout) if op == "gemm_wt" else rd_key(rd)[2]
    return min(bits, intake)


RD_PEAK_BYTES_256 = 32.0   # 256 位一拍 32 字节:标定的有效带宽(CAL_MTX_BW 25.5、CAL_CONV_BW 21.5)离它差的那一截是每笔的延迟


def rd_wt_scale(rd, op, tout=16, cal_bw=None):
    """op("gemm_wt" / "conv_wt")的权重流带宽相对 256 位标定点的倍数(有效位宽 < 256 时是 1,窄口另算)。
    加宽只缩短「每字节的传输时间」那一半:每字节 = 1/32(传输)+ (1/cal_bw − 1/32)(每笔延迟摊下来,不随位宽变);
      cal_bw = 这条流标定的有效带宽(字节 / 拍)。例:GEMM 25.5 → 512 位时 ×1.66(MX 512 板上 0.192 → 0.112 s = ×1.71);
      卷积 21.5 → ×1.51;标定值 ≥ 32 的(复用时的重叠)按纯传输 ×2。cal_bw 不给时按纯传输。
    平台 512 而有效位宽仍 ≤ 256 时乘 (1 + platform_only_gain)。"""
    bits = rd_key(rd)[0]
    eff = rd_eff_bits(rd, op, tout)
    k = max(eff, 256) / 256.0
    if k > 1.0 and cal_bw:
        t0 = 1.0 / float(cal_bw)
        lat = max(0.0, t0 - 1.0 / RD_PEAK_BYTES_256)
        s = t0 / (1.0 / (RD_PEAK_BYTES_256 * k) + lat)
    else:
        s = k
    if bits > 256 and eff <= 256:
        s *= 1.0 + float(platform_registry()["platform"]["platform_only_gain"].get(op, 0.0))
    return s


def rd_ops_present(model):
    """这个模型里用得上哪种加宽装载:有 FP16 投影(矩阵引擎的权重流)→ gemm_wt;有 INT8 卷积 / 全连接 → conv_wt。"""
    reg = platform_registry()["intake"]
    types = {str(L.get("type")) for L in model.get("layers", [])}
    prec = model_precision(model)
    out = []
    if types & set(reg["gemm_wt"]["ops"]) and prec != "int8":
        out.append("gemm_wt")
    if types & set(reg["conv_wt"]["ops"]) and prec == "int8":
        out.append("conv_wt")
    return out


#   每种层走的算子口一拍几位(models/platform_rd.json 的 narrow.port_bits):INT8 卷积 / 全连接 / 残差卷积 / 池化 / 深度卷积
#     是 8·Tout(I8_AXI_DAT_WIDTH、POOL_AXI_DAT_WIDTH),FP16 的矩阵族 / 逐元素族是 16·Tout(MATRIX_ / EL_AXI_DAT_WIDTH)
_INT8_PORT_TYPES = ("conv", "fc", "convres", "pool", "depthwise")
#   流式引擎(没有算力把搬运藏在后面):窄平台多出来的搬运时间直接加上(layer_cost 的窄平台那一支)
_STREAM_TYPES = ("elementwise", "ln", "softmax", "chpool", "filter")


def layer_port_bits(layer, tout):
    """这一层的算子一拍收 / 发几位(和平台比的那个数)。"""
    typ = str(layer.get("type"))
    if layer.get("depthwise") or typ in _INT8_PORT_TYPES:
        return 8 * int(tout)
    return 16 * int(tout)


def layer_burst_beats(layer):
    """这一层的算子一笔突发几拍(AXI_BURST_LEN;池化 POOL_AXI_BURST_LEN = 16)。"""
    return 16 if str(layer.get("type")) == "pool" else 128


def rd_narrow_dw(layer, tout, rd):
    """平台比这一层的算子口窄时,返回按哪个 DRAM_DW 算(平台位宽);不窄返回 None。"""
    if rd is None:
        return None
    bits = rd_key(rd)[0]
    if bits >= 256:
        return None
    return bits if layer_port_bits(layer, tout) > bits else None


def rd_narrow_legal(model, tout, rd):
    """窄平台能不能跑:一笔突发降宽之后不能超过 256 拍(axi_width_resizer 只取 8 位长度,超了上下游长度对不上、挂死;
    tb/tb_soc_convint8/build.sh 的「DRAM_DW >= 4*Tout」就是这一条)。返回 (能不能, 原因)。"""
    bits = rd_key(rd)[0]
    if bits >= 256:
        return True, ""
    if (platform_registry().get("narrow") or {}).get("burst_split"):
        return True, ""      # 2026-12-09 起 axi_width_resizer 把超过 256 拍的突发拆段(不再挂死,只是慢,延迟模型里有)
    for L in model.get("layers", []):
        port, beats = layer_port_bits(L, tout), layer_burst_beats(L)
        if port > bits and beats * port // bits > 256:
            return False, T("%s 一笔 %d 拍 × %d 位,降到 %d 位是 %d 拍,超过 256(AXI 长度只有 8 位),会挂死",
                            "%s: a %d-beat burst of %d bits, narrowed to %d bits, is %d beats, over 256 (8-bit AXI length): it hangs") % (
                str(L.get("type")), beats, port, bits, beats * port // bits)
    return True, ""


def rd_intake_choices(op, tout):
    """op 的装载宽度可选值(位)。GEMM:一拍 rows_choices 行 × 16·Tout;卷积:登记表的 choices。"""
    reg = platform_registry()["intake"][op]
    if op == "gemm_wt":
        return [int(k) * gemm_native_bits(tout) for k in reg["rows_choices"]]
    return [int(w) for w in reg["choices"]]


def rd_options(model, tout=16, fixed=None):
    """要搜的读通路组合:平台 256 / 512 × 模型里用得上的各算子装载宽度。
    fixed(--fixed-hw)里 rd = 平台位宽、gemm_rows = GEMM 一拍几行、conv_wt = 卷积装载位宽,钉住的只取那一个。"""
    reg = platform_registry()
    fx = fixed or {}
    plats = [int(fx["rd"])] if "rd" in fx else [int(b) for b in reg["platform"]["choices"]]
    if "DRAM_DW" in fx and int(fx["DRAM_DW"]) != 256 and "rd" not in fx:
        plats = [256]      # 老的 --fixed-hw DRAM_DW=…(整条按位宽线性缩)已经把平台定窄了,读通路这一维不再另缩
    combos = [{}]
    for op in rd_ops_present(model):
        if op == "gemm_wt" and "gemm_rows" in fx:
            ch = [int(fx["gemm_rows"]) * gemm_native_bits(tout)]
        elif op == "conv_wt" and "conv_wt" in fx:
            ch = [int(fx["conv_wt"])]
        else:
            ch = rd_intake_choices(op, tout)
        combos = [dict(c, **{op: w}) for c in combos for w in ch]
    out, seen = [], set()
    for b in plats:
        for c in (combos if b >= 256 else [{}]):      # 平台比 256 窄时加宽装载没有意义(有效位宽 = min)
            rd = dict(RD_DEFAULT, bits=b, **c)
            k = rd_key(rd, tout)
            if k not in seen:
                seen.add(k)
                out.append(rd)
    return out


def rd_branch_text(model, rd, tout=16):
    """这套读通路缺的 RTL 在哪:「分支 gemm-rd512」/「平台通用宏 ACC_RD512 还没有」。"""
    reg = platform_registry()
    bits, gw, cw = rd_key(rd, tout)
    if bits < 256:
        return (reg.get("narrow") or {}).get("gap", {}).get(str(bits)) or T("板级顶层没有这一档", "the board top has no such width")
    br = [reg["intake"][op]["branch"] for op, on in (("gemm_wt", gw), ("conv_wt", cw > 256))
          if on and not reg["intake"][op].get("in_tree")]
    if br:
        return T("分支 ", "branch ") + T("、", ", ").join(br)
    shape = [op for op, on in (("gemm_wt", gw), ("conv_wt", cw > 256)) if on and not _intake_shape_ok(reg["intake"][op], bits, tout)]
    dw = [op for op, on in (("gemm_wt", gw), ("conv_wt", cw > 256))
          if on and reg["intake"][op].get("not_with_depthwise") and _has_depthwise(model)]
    if dw:
        return T("%s 的加宽装载只接在生成的 CNN 顶层 aivado_acc_flat_pc.v;有 depthwise 层的模型走融合顶层 aivado_acc_flat_fuse.v,那里没接",
                 "the %s wide intake is wired only in the generated CNN top aivado_acc_flat_pc.v; models with depthwise layers use "
                 "the fused top aivado_acc_flat_fuse.v, which does not wire it") % dw[0]
    if shape:
        e = reg["intake"][shape[0]]
        return T("%s 的加宽装载只在 Tout %s、平台 %s 位时有 RTL", "the %s wide intake has RTL only at Tout %s on a %s-bit platform") % (
            shape[0], "/".join(map(str, e.get("in_tree_tout") or [])), "/".join(map(str, e.get("in_tree_platform") or [])))
    if rd_in_tree(model, rd, tout):
        return T("RTL 在本树,等统一重建上板(models/platform_rd.json 的 default_pick)",
                 "the RTL is in this tree, waiting for the unified rebuild on the board (default_pick in models/platform_rd.json)")
    return T("平台通用宏 ACC_RD512 还没有", "no generic platform macro ACC_RD512 yet")


def _has_depthwise(model):
    """层表里有 depthwise 层(type conv + depthwise: true,或 type depthwise / convdw)。这种模型的 recipe 是融合档(dse_to_build)。"""
    return any(L.get("depthwise") or L.get("type") in ("depthwise", "convdw") for L in (model or {}).get("layers", []))


def _intake_shape_ok(e, bits, tout):
    """加宽装载的 RTL 只在登记的 Tout / 平台位宽上成立(intake.*.in_tree_tout / in_tree_platform;没登记 = 不限)。"""
    return ((not e.get("in_tree_tout") or int(tout) in e["in_tree_tout"])
            and (not e.get("in_tree_platform") or int(bits) in e["in_tree_platform"]))


def rd_in_tree(model, rd, tout=16):
    """这套读通路在本树的 RTL 里能不能建(models/platform_rd.json 的 platform.in_tree / intake.*.in_tree)。
    256 位平台、原生装载:能。加宽了 GEMM / 卷积装载:看 intake 的 in_tree,再看 in_tree_tout / in_tree_platform
    (GEMM 一拍两行只在 Tout 16 + 平台 512,卷积 512 位只在 Tout 32 + 平台 512)。
    平台 512、装载原生:有 GEMM 的模型能(MX 读口 512 = ACC_MX_RD512,或只加宽平台 = ACC_WT_HP3);纯卷积的模型要平台通用宏,看 generic。"""
    reg = platform_registry()
    bits, gw, cw = rd_key(rd, tout)
    if bits < 256:
        #   窄平台:板级顶层(zcu102_top_psonly.v)只有 DW 128 / 256 两档;64 位要另加一档(登记表 narrow.in_tree)
        return bool((reg.get("narrow") or {}).get("in_tree", {}).get(str(bits)))
    for op, on in (("gemm_wt", gw), ("conv_wt", cw > 256)):
        e = reg["intake"][op]
        if on and not (e.get("in_tree") and _intake_shape_ok(e, bits, tout)):
            return False
        if on and e.get("not_with_depthwise") and _has_depthwise(model):
            return False        # 有 depthwise 层的模型走融合顶层(aivado_acc_flat_fuse.v),那里没接卷积的 512 位装载
    if bits > 256 and not gw and cw <= 256:
        it = reg["platform"].get("in_tree") or {}
        return bool(it.get("generic")) or model_precision(model) != "int8"
    return True


def rd_pins_needed(model, rd, tout=16):
    """这套读通路本树建不出来(rd_in_tree 为假)是因为哪几个 --fixed-hw 旋钮:{"rd", "gemm_rows", "conv_wt", "Tout"} 的子集;
    建得出来 → 空集(和 rd_in_tree 一一对应,test_dse_rd 核对)。
    用处(unified_best 的 selectable):本树建不出来的组合只有用户把**这几个旋钮全钉住**时才照选 —— 钉了 rd=256 不等于要了
    GEMM 一拍两行。2026-12-10 抽取差分 F7:以前钉了任何一个读通路旋钮就放开全部,`--fixed-hw Tout=8,…,rd=256` 让 DSE 在
    Tout 8 选了 GEMM 两行(256 位,登记表说只在 Tout 16 + 平台 512 有 RTL),宏 GEMM_WT_RD_DW=256 让 matrix_group.v 故意展开失败。"""
    reg = platform_registry()
    bits, gw, cw = rd_key(rd, tout)
    need = set()
    if bits < 256:
        if not (reg.get("narrow") or {}).get("in_tree", {}).get(str(bits)):
            need.add("rd")
        return need
    for op, on, knob in (("gemm_wt", gw, "gemm_rows"), ("conv_wt", cw > 256, "conv_wt")):
        if not on:
            continue
        e = reg["intake"][op]
        if not e.get("in_tree"):
            need.add(knob)
        if e.get("in_tree_tout") and int(tout) not in e["in_tree_tout"]:
            need |= {knob, "Tout"}
        if e.get("in_tree_platform") and int(bits) not in e["in_tree_platform"]:
            need |= {knob, "rd"}
        if e.get("not_with_depthwise") and _has_depthwise(model):
            need.add(knob)
    if bits > 256 and not gw and cw <= 256:
        it = reg["platform"].get("in_tree") or {}
        if not (it.get("generic") or model_precision(model) != "int8"):
            need.add("rd")
    return need


def rd_default_ok(model, rd, tout=16):
    """DSE 的缺省选型(没钉读通路时)能不能取它:本树能建(rd_in_tree),且用到的加宽装载登记了 default_pick(没登记 = 能)。
    default_pick = false 的是 RTL 已并进来、但还不让缺省选的(2026-12-09 白天的 GEMM 两行、卷积 512;DSE 定稿时两条都改成 true,
    tracker 42)。"""
    if not rd_in_tree(model, rd, tout):
        return False
    reg = platform_registry()
    _bits, gw, cw = rd_key(rd, tout)
    return all(reg["intake"][op].get("default_pick", True) for op, on in (("gemm_wt", gw), ("conv_wt", cw > 256)) if on)


def rd_extra_area(rd, mx_tier=None, tout=16):
    """这套读通路比今天多出来的面积(四类资源 dict)和它是不是估的(第二个返回值:True = 有一项是估计)。
    MX 读口 512 那一档的面积是两颗整片 bit 之差、已经含两条 HP 链,这时平台那一项不再另加。
    GEMM 装载的增量按多出来的位数线性(登记表给的是每多 256 位);卷积同理。"""
    reg = platform_registry()
    bits = rd_key(rd)[0]
    z = {"lut": 0, "ff": 0, "dsp": 0, "bram36": 0}
    est = False
    if bits < 256:
        #   窄平台省下来的(负数):SoC 侧随 DRAM_DW 变的几块 + 板级那条链,OOC 实测(登记表 narrow.area_delta)
        a = (reg.get("narrow") or {}).get("area_delta", {}).get(str(bits)) or {}
        z = {k: float(a.get(k, 0)) for k in z}
        est = a.get("calibrated") != "measured"
        return z, est
    if bits > 256 and not (mx_tier is not None and int(mx_tier.get("rd_dw") or 256) == 512):
        z = {k: z[k] + reg["platform"]["area_512"][k] for k in z}
        est = est or reg["platform"]["area_512"].get("calibrated") != "measured"
    for op, extra_bits in (("gemm_wt", gemm_wt_bits(rd, tout) - gemm_native_bits(tout)),
                           ("conv_wt", rd_key(rd)[2] - 256)):
        if extra_bits > 0:
            e = reg["intake"][op]
            a = e.get("area_per_256") or {}
            z = {k: z[k] + a.get(k, 0) * extra_bits / 256.0 for k in z}
            est = est or e.get("area_status") != "measured"
    return z, est


def rd_timing_key(model, tout, tin):
    prec = model_precision(model)
    dw = "_dw" if (prec == "int8" and any(l.get("depthwise") or l.get("type") == "depthwise"
                                          for l in model.get("layers", []))) else ""
    return "%s%s_%dx%d" % (prec, dw, tout, tin)


def rd_timing_warn(model, tout, tin, rd, lut_total):
    """平台 512 的时序风险提示(只提示,不排除):这一档的基础余量 < wns_warn_ns、或整片 LUT > lut_frac_warn。
    DSE 不算 WNS,按登记的实测余量判。返回提示文字或 None。"""
    if rd_key(rd)[0] == 256:
        return None
    tm = platform_registry()["timing"]
    key = rd_timing_key(model, tout, tin)
    wns = tm["baseline_wns_ns"].get(key)
    if wns is None:
        return T("时序风险:这一档(%s)没有登记 post-route 余量", "timing risk: no post-route slack registered for this tier (%s)") % key
    if wns < tm["wns_warn_ns"]:
        return T("时序风险:这一档的余量只有 +%.3f ns(< %.3f)", "timing risk: this tier has only +%.3f ns slack (< %.3f)") % (
            wns, tm["wns_warn_ns"])
    if lut_total is not None and lut_total > tm["lut_frac_warn"] * ZCU102_LUT:
        return T("时序风险:整片 LUT 估 %s(> %d%%)", "timing risk: whole-chip LUT estimate %s (> %d%%)") % (
            "{:,}".format(int(lut_total)), int(tm["lut_frac_warn"] * 100))
    return None


def rd_label(rd, tout=16):
    bits, gw, cw = rd_key(rd, tout)
    ports = platform_registry()["platform"]["ports"][str(bits)]
    parts = [T("读通路 %d 位(%d 个 HP 口)", "%d-bit read path (%d HP ports)") % (bits, ports)]
    if gw:
        parts.append(T("GEMM 权重一拍 %d 行(%d 位)", "GEMM weights %d rows/beat (%d bits)") % (gw // gemm_native_bits(tout), gw))
    if cw > 256:
        parts.append(T("卷积权重装载 %d 位", "conv weight loader %d bits") % cw)
    return T(",", ", ").join(parts)


#   每个算子能用哪些格式由算子自己登记:gui/ops_builtin.json 的 formats(各 CSR 算子四个角色的格式全集,只列 RTL 能编进去的);
#     配方的四个角色都在算子单位里某个 CSR 算子的全集里,就算这个单位能执行它(op_formats)。
#   层类型 → 能执行它的算子(第一个是默认算子)。
OPS_OF_TYPE = {"proj": ("matrix", "mx"), "mvm": ("matrix",), "softmax": ("matrix",), "ln": ("matrix",), "chpool": ("matrix",),
               "elementwise": ("elem",), "filter": ("elem",),
               "conv": ("convint8",), "fc": ("convint8",), "convres": ("convint8",), "pool": ("pool",),
               "depthwise": ("depthwise",), "convdw": ("convdw",)}
#   有延迟模型和成本模型的(算子, 格式)。不在这里的组合判「不支持」,不拿别的格式的模型去猜。
#     MX 的格式另外要求登记表里面积和每次调用的额外拍数都量过(MXINT8 / MXFP4;B6 起 NVFP4、MXFP6 E2M3)。
PREC_MODELS = {("matrix", "fp16"), ("elem", "fp16"), ("convint8", "int8"), ("pool", "int8"), ("depthwise", "int8"),
               ("convdw", "int8"), ("mx", "mxint8"), ("mx", "mxfp4"), ("mx", "nvfp4"), ("mx", "mxfp6_e2m3"),
               ("convint8", "int4w")}   # INT4 权重档:卷积式照 INT8 的,权重字节按 elem_bits 缩(layer_cost 的 wt_bits)


def op_formats():
    """{算子单位: [它能执行的配方]},按登记表的次序;第一个是它本来的格式(交付的选择能执行的第一个配方)。"""
    if "ops" in _REG_CACHE:
        return _REG_CACHE["ops"]
    reg = precision_registry()["formats"]
    out = {}
    for unit, ops in unit_formats().items():
        fl = [k for k, r in reg.items() if any(recipe_fits(r, fm) for fm in ops.values())]
        native = [k for k in fl if any(recipe_fits(reg[k], fm, default=True) for fm in ops.values())][:1]
        out[unit] = native + [k for k in fl if k not in native]
    _REG_CACHE["ops"] = out
    return out


def format_support(op, fmt):
    """(算子, 格式)能不能用 → (True/False, 不能用的原因)。"""
    f = precision_registry()["formats"].get(fmt)
    if f is None:
        return False, T("登记表里没有这种格式", "not in the format registry")
    if fmt not in op_formats().get(op, []):
        return False, T("%s 算子没有声明这种格式", "the %s operator does not declare it") % op
    why = []
    if (op, fmt) not in PREC_MODELS:
        why.append(T("(%s, %s)没有延迟 / 成本模型", "no latency / cost model for (%s, %s)") % (op, fmt))
    if f.get("area") is None:
        why.append(T("面积未标定(待另一路数据)", "area not calibrated (waiting for the other branch's data)"))
    if f.get("extra_call") is None:
        why.append(T("固定开销未量(待另一路数据)", "fixed overhead not measured (waiting for the other branch's data)"))
    return (not why), T(";", "; ").join(why)


def conv_wt_bits(fmt, L):
    """INT8 卷积这一层用格式 fmt 时权重几位:INT8 激活、元素位宽 < 8 的配方(int4w)给 elem_bits,其余(没选、INT8、MX、别的层)给 8。"""
    if not fmt or L.get("type") not in ("conv", "fc", "convres") or is_mx_fmt(fmt):
        return 8
    f = precision_registry()["formats"].get(fmt) or {}
    return int(f.get("elem_bits", 8)) if f.get("act") == "INT8" else 8


def op_for(layer_type, fmt):
    """这种层用这种格式时由哪个算子执行;没有能用的返回 None。"""
    for op in OPS_OF_TYPE.get(layer_type, ()):
        if format_support(op, fmt)[0]:
            return op
    return None


def fmt_label(key):
    f = precision_registry()["formats"].get(key, {})
    return T(f.get("label", key), f.get("label_en", f.get("label", key)))


def is_mx_fmt(key):
    return bool(key) and key in op_formats().get("mx", [])


def mx_row_beats(K, fmt, bus=None):
    """MX 算子读一行权重(K 个元素)要几拍:数据拍 + 缩放拍。按通道缩放每行一个,按块缩放每 block 个元素一个。"""
    f = precision_registry()["formats"][fmt]
    bus = bus or precision_registry()["engines"]["mx"]["bus_bits"]
    data = ceil_div(K * f["elem_bits"], bus)
    sc = f.get("scale", {"per": "none"})
    if sc["per"] == "block":
        scale = ceil_div(ceil_div(K, sc["block"]) * sc["bits"], bus)
    elif sc["per"] == "row":
        #   一行一个 FP32 缩放,RTL 读一整个缩放拍(低 32 位是它,其余 0;mx_fsm 的 SB = 1,models/mx/mx_gemv_ref.py 'fp8')。
        #  不能按「和别的行的缩放挤在同一拍里」算 32/256 拍,那样比 RTL 少算 0.875 拍 / 行。
        scale = 1
    else:
        scale = 0
    return data, data + scale


def mx_tiers(tout):
    """这个阵列 Tout 下 MX 算子的全部档:登记表里量过的(带面积;有 rows 的再按阵列行数展开)
    + 照矩阵口径枚举的(Tout × 两个缓存,面积待定)。
    现有 RTL 的档(rtl = true,即 mx_shell)没有 Tout 参数,面积和延迟都与阵列 Tout 无关:登记表里的 tout = 16 只是量面积时
    旁边那颗 bit 的阵列,所以这些档在每个 Tout 下都给出(档本身原样,tout 字段仍是 16,面积和格式库计价都照 16 那个点)。
    以前按 tout 相等筛,8×8 / 32×32 下就没有可选的 MX 档,钉这两种阵列时 DSE 只能选 FP16(2026-12-16 修)。"""
    eng = precision_registry()["engines"]["mx"]
    out = []
    for t in eng["tiers"]:
        if int(t["tout"]) != int(tout) and not t.get("rtl"):
            continue
        if t.get("rows") is None:
            out.append(dict(t, calibrated=t.get("area") is not None, lanes=1 if not t.get("weight_reuse") else int(t["tout"])))
            continue
        #   阵列行数:rows 个 token 共用一遍权重流,每拍 rows 个 (行, token) 对(lanes = rows);面积按行线性
        rw = eng["rows"]
        for r in rw["choices"]:
            area = None if t.get("area") is None else {
                k: t["area"][k] + (r - 1) * rw["per_row"][k] for k in ("lut", "ff", "dsp", "bram36")}
            cal_max = int(t.get("rows_calibrated_max", rw["calibrated_max"]))  # 加格式的档:多行的面积还没量
            out.append(dict(t, rows=r, lanes=r, area=area, board=r in rw["board"] and r <= cal_max,
                            calibrated=area is not None and r <= cal_max))
            #   读口 512 位(mx_shell RD_DW = 512 + ACC_MX_RD512 的两条 HP 链):量过面积的行数(rd_dw.measured_rows,整片 bit 之差
            #     rd_dw.extra_area)参与选型;别的行数只算延迟、不参与选型
            rdw = eng.get("rd_dw", {})
            for dw in rdw.get("choices", [256]):
                if dw == 256:
                    continue
                extra = (rdw.get("extra_area") or {}).get(str(dw))
                ok = (dw in rdw.get("selectable", [256]) and extra is not None and area is not None
                      and r in rdw.get("measured_rows", []) and r <= cal_max)
                a512 = {k: area[k] + extra[k] for k in ("lut", "ff", "dsp", "bram36")} if ok else None
                out.append(dict(t, rows=r, lanes=r, rd_dw=dw, area=a512, board=ok, calibrated=ok))
    if int(tout) in eng["tout_choices"]:
        for wl in eng["buf_log2_choices"]:
            for dl in eng["buf_log2_choices"]:
                out.append({"tout": int(tout), "dat_log2": dl, "wt_log2": wl, "weight_reuse": True, "formats": None,
                            "rtl": False, "board": False, "area": None, "calibrated": False, "lanes": int(tout)})
    #   加速器对外的统一总线宽跟全局阵列档走:ACC_TOP_DW = AXI_DAT_WIDTH = 16·Tout 位(TOP_defines.vh),Tout 8 时是 128 位。
    #   MX 算子的口固定 256 位(登记表 engines.mx.bus_bits),比总线宽时经降宽转换器(aivado_acc_flat.v 的 u_rsz_4)接上去,
    #   MX 的一拍在总线上变成 ⌈256 / (16·Tout)⌉ 拍。现有 RTL 的档带上这个倍数(bus_narrow;Tout ≥ 16 时是 1,不写这个键)。
    #   2026-12-19 加(事后修正):之前按「MX 的延迟与阵列 Tout 无关」算,Qwen 8×8 + MX 的解码估成 19.7M 拍 / token,
    #   板上两颗(llm_t8mx4r256_pso / llm_t8mx8r256_pso)量到 40.4M;台账第 2 节 2026-12-18「MX 通路只有一半宽」那一行。
    nb = mx_bus_narrow(tout)
    if nb > 1:
        out = [dict(x, bus_narrow=nb) if x.get("rtl") else x for x in out]
    return out


def mx_bus_narrow(tout):
    """全局阵列档 Tout 下,MX 算子 256 位口的一拍在加速器统一总线(16·Tout 位)上要几拍。Tout ≥ 16 是 1。"""
    return max(1, ceil_div(int(precision_registry()["engines"]["mx"]["bus_bits"]), 16 * int(tout)))


def mx_tier_label(t):
    if t is None:
        return "-"
    if t.get("rows") is not None:
        #   有 rows 的都是现有 RTL(mx_shell,没有 Tout 参数):标签里不写 Tout,免得读成「跟着阵列 Tout 走」
        if t["rows"] == 1:
            lab = T("MX × 1 行(每个 token 重读权重)", "MX × 1 row (weights re-read per token)")
        else:
            lab = T("MX × %d 行(%d 个 token 共用一遍权重)", "MX × %d rows (%d tokens share one weight pass)") % (
                t["rows"], t["rows"])
        if int(t.get("rd_dw") or 256) != 256:
            lab += T(",读口 %d 位", ", %d-bit read port") % int(t["rd_dw"])
        return lab
    if t.get("dat_log2") is None:
        return T("MX Tout %d(现有 RTL,每个 token 重读权重)", "MX Tout %d (current RTL, weights re-read per token)") % t["tout"]
    return T("MX Tout %d 数据缓存 %s 权重缓存 %s", "MX Tout %d data buffer %s weight buffer %s") % (
        t["tout"], _kb(1 << (t["dat_log2"] - 3)), _kb(1 << (t["wt_log2"] - 3)))


def mx_lib_area(formats, tout, dat_log2=None, wt_log2=None):
    """共享格式库(common/fmt,mx-all)给「编进这组格式、Tout 列」的 MX 算子计价。返回 dict 或 None(没有量过的掩码包含这组格式):
       lut / ff / dsp / bram36 = 乘加阵列(OOC,按量过的掩码)+ 现有 GEMM/MX 的非阵列部分 + 两块缓存的 BRAM36;
       point = 用的哪个量过的点,scaled = 是不是按 Tout / 16 线性缩放的,array = 只算阵列的那部分。
    ★阵列是 OOC 综合后的数(没有布局布线);非阵列部分取自现有 GEMM/MX、假设与 Tout 无关(没量过);这个库还没接进算子。"""
    lib = precision_registry()["engines"]["mx"].get("fmt_lib")
    if not lib:
        return None
    want, tout = set(formats or ()), int(tout)
    best = None
    for pt in lib["points"]:
        if not want <= set(pt["formats"]):
            continue
        if int(pt["tout"]) == tout:
            arr, scaled = {k: pt[k] for k in ("lut", "ff", "dsp")}, False
        elif int(pt["tout"]) == 16 and not any(q["name"] != pt["name"] and set(q["formats"]) == set(pt["formats"])
                                                and int(q["tout"]) == tout for q in lib["points"]):
            arr, scaled = {k: int(round(pt[k] * tout / 16.0)) for k in ("lut", "ff", "dsp")}, True
        else:
            continue
        if best is None or arr["lut"] < best[1]["lut"]:
            best = (pt, arr, scaled)
    if best is None:
        return None
    pt, arr, scaled = best
    na = lib["non_array"]
    bufs = sum(ceil_div(1 << int(l), 32768) for l in (dat_log2, wt_log2) if l)
    return {"lut": arr["lut"] + na["lut"], "ff": arr["ff"] + na["ff"], "dsp": arr["dsp"] + na["dsp"],
            "bram36": na["bram36"] + bufs, "point": pt["name"], "mask": pt["mask"], "scaled": scaled, "array": arr,
            "formats": list(pt["formats"]), "estimate": True}


def mx_tier_priced(tier, formats):
    """按矩阵口径枚举的 MX 档(面积 None)用共享格式库估一个面积:返回带 area(估算)的副本,calibrated 仍是 False(不参与选型)。
    量过的档(现有 GEMM/MX)原样返回。"""
    if tier is None or tier.get("calibrated") or tier.get("area") is not None:
        return tier
    a = mx_lib_area(formats, tier["tout"], tier.get("dat_log2"), tier.get("wt_log2"))
    return tier if a is None else dict(tier, area=a)


def _kb(nbytes):
    return "%d KB" % (nbytes // 1024) if nbytes < (1 << 20) else "%d MB" % (nbytes >> 20)


def mx_proj_cycles(K, N, T, fmt, tier):
    """MX 算子做一次 T 个 token 的投影(K → N)要几拍。

    权重流:每拍一拍(CAL_MX_EFF),一行 = mx_row_beats 拍。现有 RTL 一遍权重给一组 rows 个 token 用(MX_ROWS;rows = 1 时
    每个 token 读一遍全部权重);按矩阵口径的复用档是数据缓存装得下 tfit 个 token 的激活(MXINT8 激活:K 字节 + K/32 个缩放字节),
    一遍权重给这 tfit 个 token 用。
    算力:每拍 lanes 个(行, token)对各吃一拍数据(现有 RTL lanes = rows;按矩阵口径的档 lanes = Tout —— mx-all 的 RTL 定了按实测改)。
    解码 T = 1 时权重流一定比算力慢,所以与档位无关。"""
    f = precision_registry()["formats"][fmt]
    data_b, row_b = mx_row_beats(K, fmt)
    if int(tier.get("rd_dw") or 256) == 512:
        #   读口 512 位:两个 256 位数据拍并成一拍(两份乘加各吃一半),缩放拍数不变(每拍只用低 256 位);
        #   MXFP6 两组(8 块)一个三拍组、组数奇数时补一组:3·⌈K/256⌉
        half = 3 * ceil_div(K, 256) if fmt == "mxfp6_e2m3" else ceil_div(data_b, 2)
        row_b, data_b = row_b - data_b + half, half
    if tier.get("weight_reuse") and tier.get("dat_log2"):
        tfit = max(1, min(T, (1 << (tier["dat_log2"] - 3)) // (K + ceil_div(K, 32))))
    else:
        tfit = int(tier.get("rows") or 1)
    passes = ceil_div(T, tfit)
    #   bus_narrow:全局阵列档 8 时 MX 的口被降宽,权重流和读激活的每一拍在总线上是 bus_narrow 拍(mx_tiers 里的说明);
    #   每次调用的固定开销不随它变。Tout ≥ 16 的档没有这个键,下面两处都乘 1,数值和以前逐位相同。
    nb = int(tier.get("bus_narrow") or 1)
    traffic = passes * N * row_b * nb / CAL_MX_EFF
    compute = T * N * data_b / float(max(1, tier.get("lanes", 1)))
    extra = f.get("extra_call") or 0
    return int(max(traffic, compute) + passes * (CAL_MX_CALL + extra) + T * ceil_div(K, MX_ACT_LANES) * nb)


def _mx_layer_cost(L, fmt, tier):
    cyc = mx_proj_cycles(int(L["cin"]), int(L["cout"]), int(L.get("token", 1)), fmt, tier)
    return {"compute": cyc, "latency": cyc, "op_latency": cyc, "wall_latency": cyc, "dma_wt": cyc, "dma_act": 0,
            "dma_out": 0, "dma_total": cyc, "n_wt_batch": 1, "n_hout_block": 1, "bound": "dma", "modeled": True,
            "kind": "mx", "wfmt": fmt}


# ---------------- 层表的几种「看法」:整段(层表原样)/ 解码一步 / prefill ----------------
def cpu_per_token(model, assign=None):
    """解码一个 token 时 CPU 上的活(RoPE、argmax、嵌入、KV 写回、cache 刷写 …):层表 cpu_per_token 段里的板上实测常数,
    按这次选的精度挑固件(用到 MX 格式 → "mx",否则 → 整网默认精度 fp16 / int8)。没量过返回 (0, None)。"""
    d = model.get("cpu_per_token") or {}
    fam = "mx" if _assign_uses_mx(assign) else model_precision(model)
    e = d.get(fam)
    if not e or e.get("cycles") is None:
        return 0, None
    return int(e["cycles"]), e


#   预填充(首 token)里 CPU 的活。2026-12-17 之前 DSE 的预填充只有加速器,GPT-2 63 个 token 的首 token 因此偏快 6–20 倍、
#     MX 排在 FP16 前面(板上反过来),Qwen 5 个 token 的首 token 偏快 46–59%(台账 §2 2026-12-17「LLM 首 token」那条)。
#   这一项不是拟合的整体系数:每个模型的固件在预填充里有几个 CPU 循环(注意力前把 K 排成 K^T、K / V 写进缓存、
#     RoPE 的 rotate_half、嵌入 …),每个循环每个提示 token 要搬多少个元素 / 字从固件源码数出来,写在层表的 cpu_prefill 段;
#     这里只放每类访问一次的拍数(单价)。MX 固件 2026-12-17 之前还有「CPU 把偏置铺成特征图」,之后改成逐 token 的逐元素加。
#   单价(纯 PS 平台,100 MHz;出处都是 -DPROF 的板上计数器,不是这次要比的那些日志):
#     hmove   CPU 循环搬一个 FP16 元素(feat_get 读 + 写回 DDR):12-06 gpt2_pso + acc_gpt2 -DPROF -DPROMPT64 的 arrKT
#             48,110,492 拍 / 580,608 个 = 82.9(T = 63);同一颗 bit 5 个 token 3,877,876 / 46,080 = 84.2
#             (formal/board/data-2026-12-06/calib/gpt2_prof_pf64_gpt2_pso.txt、gpt2_prof_gpt2_pso.txt)。
#             同一次运行里没有计数器的 K / V 写缓存(每个元素两读两写 = 2 个 hmove)用总数减各计数器反推是 166.0 / 166.0 拍,
#             正好 2 × 83,是这个单价的一个独立核对。
#     word    CPU 循环搬一个 32 位字(RoPE 表重铺 / rotate_half):没有计数器直接量过;
#             在老 GPT-2 MX 固件(f62e54b3,CPU 把偏置铺成特征图,每 token 41,472 字)5 个 token 的首 token 上反解
#             (12-14 gpt2_mx_pso,TTFT_RAW 31,257,029,formal/board/data-2026-12-14/best_fmt/board_gpt2_small_mx.txt):
#             除 word 以外的预测 17,598,891 拍,(31,257,029 − 17,598,891) / (5 × 41,472 字) = 65.87 —— 样本内的一点。
#             2026-12-17 起 GPT-2 / Qwen 的 MX 固件不再铺偏置,word 只剩 Qwen 的 RoPE 搬运在用。
#     sfadd   GPT-2 嵌入一个元素(两次 h2f + 加 + f2h + 写,软浮点):embed 计数器 9,420,363 / 48,384 = 194.7(T = 63)
#     bias_ch FP16 固件 set_bias_ch 每个 token 一次(f2h(1.0) + 16 个写):bias 计数器 1,575,354 / 3,024 = 520.9(T = 63)
#     write   CPU 写一个 FP16(prefill_pad 补列):12-05 gpt2_small_prof_pso 的 pad 计数器 261,692 / 7,920 = 33.0
#             (formal/board/data-2026-12-05/ps_unify_llm/gpt2_small_prof_pso.txt;GPT-2 固件之后去掉了补列,Qwen 还有)
#     wb      一次 cache_wb():cwb 计数器 549,392 / 892 = 615.9(T = 63)、546,069 / 892 = 612.2(T = 5)
#     elem_call MX 固件提示阶段逐 token 加偏置的一次逐元素调用(2026-12-17 起,acc_gpt2.c hw_elem_add_tok / acc_qwen.c mx_proj_bias):
#               = CAL_ELEM_CALL
#     elem_grp  那次调用里的一个通道片(t = 1、输出组距 Tt·PIX,每片 1 拍突发)= CAL_ELEM_BEAT + CAL_ELEM_LINE
#               (两个都来自上面逐元素引擎的 ELEMBENCH 标定,和这份固件无关;交付宏 -DNO_SETTLE,没有每次的 UART 间隔)
CAL_CPU_UNIT = {"hmove": 83.0, "word": 65.9, "sfadd": 195.0, "bias_ch": 521.0, "write": 33.0, "wb": 616.0,
                "elem_call": float(CAL_ELEM_CALL), "elem_grp": CAL_ELEM_BEAT + CAL_ELEM_LINE}
#   预填充的 CPU 段进不进**选择**的目标值(o["value"])。报告、核对、首 token 的预测(o["table"] / o["prefill"] / o["request"])
#     一律带着它;这个开关只管选型用哪个数。
#   缺省关着:关着时所有选择、生成的固件和合同与加这一项之前逐字相同。
#   开(True)= 目标值也带 CPU 段。加它时(老 MX 固件,CPU 铺偏置)GPT-2 会改选 FP16 16×16 / 平台 256;
#     2026-12-17 MX 固件改成硬件加偏置以后,不限预算时 GPT-2 / Qwen / Qwen base 开和关选的都是 MX 8 行 / 512(和交付相同),
#     有上限时没有逐个核对。开不开由 owner 定。
CPU_PREFILL_IN_OBJECTIVE = False


def _objective_value(o, kind, gen_len):
    """选型用的目标值:CPU_PREFILL_IN_OBJECTIVE 关着时去掉预填充的 CPU 段(和 2026-12-17 之前的口径相同)。"""
    if CPU_PREFILL_IN_OBJECTIVE:
        return o[kind]
    if kind == "table":
        return o["table_acc"]
    if kind == "prefill":
        return o["prefill_acc"]
    if kind == "request":
        return o["prefill_acc"] + gen_len * o["decode"]
    return o[kind]


def cpu_prefill(model, assign=None, T=None, tout=16):
    """预填充 T 个 token 时 CPU 上的活(拍):层表 cpu_prefill 段按固件(用到 MX → "mx",否则整网默认精度)给的计数 × CAL_CPU_UNIT。
       per_token:每个提示 token 的计数;per_call:每次预填充一次的计数(cache_wb 次数、取最后一个 token …);
       pad_heads:还在做 prefill_pad 的固件,每次「头」调用补 T × (⌈T/Tout⌉·Tout − T) 个 FP16(随 T 不是线性的,单算)。
    层表没有这一段(CNN、编码器、Gemma)返回 (0, None),和以前一样只有加速器。"""
    d = model.get("cpu_prefill") or {}
    fam = "mx" if _assign_uses_mx(assign) else model_precision(model)
    e = d.get(fam)
    if not e or not T or int(T) < 2:
        return 0, None
    T = int(T)
    per_tok = sum(float(n) * CAL_CPU_UNIT[k] for k, n in (e.get("per_token") or {}).items())
    per_call = sum(float(n) * CAL_CPU_UNIT[k] for k, n in (e.get("per_call") or {}).items())
    pad = 0.0
    if e.get("pad_heads"):
        pad = float(e["pad_heads"]) * T * (ceil_div(T, int(tout)) * int(tout) - T) * CAL_CPU_UNIT["write"]
    return int(round(T * per_tok + per_call + pad)), e


def table_token(model):
    toks = [int(L["token"]) for L in model.get("layers", []) if L.get("type") == "proj" and isinstance(L.get("token"), int)]
    return max(toks) if toks else None


def seq_view(model, T, ctx):
    """把层表改成「T 个 token 一起过、注意力上下文 ctx」:proj / ln 的 token = T,注意力(mvm / softmax)的查询行 = T、键长 = ctx,
    逐元素层里等于层表 token 的那一维 = T。T = 1 就是解码一步。"""
    tt = table_token(model)
    out = []
    for L in model["layers"]:
        L2 = dict(L)
        t = L.get("type")
        if t in ("proj", "ln") and "token" in L:
            if not (tt and tt > 1 and int(L["token"]) == 1):     # token = 1 的层(lm_head、ln_f)只对最后一个 token 算
                L2["token"] = T
        elif t in ("mvm", "softmax") and "token" in L:
            L2["token"] = ctx
            L2["q_rows"] = T
        elif t == "elementwise" and tt and L.get("h") == tt:
            L2["h"] = T
        out.append(L2)
    return out


def is_generative(model):
    """层表是不是自回归语言模型(有「解码每个 token」这回事)。只管报告里印不印解码 / 首 token / 一次请求,不影响选择。
    判据:层表自己说了(objective 是 decode / request,或带 cpu_per_token / cpu_prefill 段),或者有只对最后一个 token 算的
    投影层(token = 1 的 lm_head,其余投影 token > 1)。DeiT / ViT 这样的编码器两条都不占,报告只印「一次推理」。"""
    if model.get("objective") in ("decode", "request") or model.get("cpu_per_token") or model.get("cpu_prefill"):
        return True
    toks = {int(L["token"]) for L in model.get("layers", []) if L.get("type") == "proj" and isinstance(L.get("token"), int)}
    return 1 in toks and len(toks) > 1


def objective_of(model, objective=None, prompt_len=None, gen_len=None):
    """目标函数。table = 层表走一遍(默认,CNN 和编码器);decode = 解码每个 token;
    request = 一次请求 = prefill(提示词 prompt_len 个 token)+ gen_len × 解码一步(上下文取提示词加一半生成长度)。
    层表的 objective 字段给默认值,命令行 --objective / --prompt-len / --gen-len 覆盖。"""
    tt = table_token(model)
    kind = objective or (model.get("objective") if isinstance(model.get("objective"), str) else None) or "table"
    if kind not in OBJECTIVES:
        raise ValueError("objective %r (choices: %s)" % (kind, ", ".join(OBJECTIVES)))
    if kind != "table" and not tt:
        kind = "table"                 # 层表里没有 token(CNN):只有「走一遍」这一种
    P = int(prompt_len or tt or 1)
    G = int(gen_len or tt or 1)
    return {"kind": kind, "prompt_len": P, "gen_len": G, "ctx": int(tt or 1), "table_token": tt,
            "generative": bool(tt) and (kind != "table" or is_generative(model))}


# ---------------- 精度方案 ----------------
def _class_of(L, classes):
    import fnmatch
    name = str(L.get("name", ""))
    for c, d in classes.items():
        if any(fnmatch.fnmatch(name, p) for p in d.get("match", [])) and (not d.get("types") or L.get("type") in d["types"]):
            return c
    return None


def _ordered_union(lists):
    out = []
    for l in lists:
        for x in l:
            if x not in out:
                out.append(x)
    return out


def precision_plan(model, tol=None):
    """这个模型的精度搜索空间和可选方案(按算子逐个选格式)。返回 dict:
       base     整网默认精度(fp16 / int8);ops  涉及的算子;classes  层类别;class_formats  每类可选的格式(各算子声明的并集);
       class_ok 每类真能用的格式(RTL 有、(算子, 格式)有模型、面积量过);space / space_ok / n_measured  空间大小;
       cands    能参与搜索的方案 [{assign, value, loss, recipe, note}](至少一个:不换格式);excluded  被排除的格式 / 方案和原因。"""
    tol = dict(DEFAULT_TOL, **(tol or {}))
    base = model_precision(model)
    spec = model.get("precision")
    types = []
    for L in model.get("layers", []):
        if L.get("type") not in types:
            types.append(L.get("type"))
    ops = _ordered_union(OPS_OF_TYPE.get(t, ()) for t in types)
    plan = {"base": base, "tol": tol, "ops": ops, "classes": {}, "class_formats": {}, "class_ok": {},
            "cands": [], "excluded": [], "has_data": bool(spec)}
    #   (算子, 格式)不支持的,一条一条列出来
    for op in ops:
        for f in op_formats().get(op, []):
            ok, why = format_support(op, f)
            if not ok:
                plan["excluded"].append(([f], "%s:%s" % (op, why)))
    if not spec:
        plan["space"] = plan["space_ok"] = 1
        plan["n_measured"] = 0
        plan["cands"] = [{"assign": None, "value": None, "loss": None, "recipe": None, "note": ""}]
        native = {op_formats().get(op, [None])[0] for op in ops if op != "mx"}
        others = _ordered_union([[f for op in ops for f in op_formats().get(op, []) if f not in native and format_support(op, f)[0]]])
        if others:
            plan["excluded"].insert(0, (others, T("层表里没有这些格式的精度数据(precision 段),不参与;各算子用本来的格式",
                                                  "the layer table has no accuracy data for these formats (precision section); "
                                                  "not considered, every operator keeps its own format")))
        plan["note"] = (T("各算子用本来的格式(%s);别的格式要算子声明、有模型,并在层表 precision 段给精度数据",
                          "every operator keeps its own format (%s); other formats need the operator to declare them, a model, "
                          "and accuracy data in the layer table's precision section")
                        % T("、", ", ").join("%s %s" % (op, fmt_label(op_formats()[op][0])) for op in ops if op_formats().get(op)
                                             and op != "mx"))
        return plan
    classes = spec["classes"]
    plan["classes"] = classes
    plan["metric"] = spec.get("metric", "ppl")
    plan["spec"] = spec
    space = space_ok = 1
    for c, d in classes.items():
        ctypes = sorted({L.get("type") for L in model["layers"] if _class_of(L, {c: d}) == c})
        cops = _ordered_union(OPS_OF_TYPE.get(t, ()) for t in ctypes)
        cf = _ordered_union(op_formats().get(op, []) for op in cops)
        plan["class_formats"][c] = cf
        plan["class_ok"][c] = [f for f in cf if all(op_for(t, f) for t in ctypes)]
        space *= len(cf)
        space_ok *= len(plan["class_ok"][c])
    plan["space"], plan["space_ok"] = space, space_ok
    ref = float(spec["reference"])
    metric = plan["metric"]
    best = {}
    seen_fmt = set()
    for m in spec.get("measured", []):
        a = m["formats"]
        key = tuple(a[c] for c in classes)
        seen_fmt.update(key)
        v = float(m["value"])
        loss = 100.0 * (v - ref) / ref if metric == "ppl" else (ref - v)
        lim = tol["ppl"] if metric == "ppl" else tol["top1"]
        unit = "%" if metric == "ppl" else " pp"
        desc = "/".join(fmt_label(a[c]) for c in classes) + ("" if m.get("recipe") in (None, "none", "direct") else " + " + m["recipe"])
        bad = [c for c in classes if a[c] not in plan["class_ok"][c]]
        need = set(m.get("needs", [])) - HW_CAPS
        wmib = ("" if m.get("weight_mib") is None else T(",权重 %.1f MiB", ", weights %.1f MiB") % m["weight_mib"])
        if bad:
            plan["excluded"].append(([desc], T("用到不支持的(算子, 格式)", "uses an unsupported (operator, format)")
                                     + T(";精度 %+.2f%s(%s)", "; accuracy %+.2f%s (%s)") % (
                                         loss, unit, T("在容许内", "within the tolerance") if loss <= lim + 1e-9 else T("超容许", "over the tolerance"))
                                     + wmib))
            continue
        if need:
            plan["excluded"].append(([desc], T("要 RTL 改动(%s)", "needs an RTL change (%s)") % ", ".join(sorted(need))
                                     + T(";精度 %+.2f%s", "; accuracy %+.2f%s") % (loss, unit)))
            continue
        if loss > lim + 1e-9:
            plan["excluded"].append(([desc], T("超容许损失:%+.2f%s > %.2f%s", "over the tolerance: %+.2f%s > %.2f%s")
                                     % (loss, unit, lim, unit)))
            continue
        c = {"assign": dict(a), "value": v, "loss": loss, "recipe": m.get("recipe"), "note": m.get("note", ""), "desc": desc, "weight_mib": m.get("weight_mib"),
             "board": m.get("board"), "board_en": m.get("board_en")}
        if key not in best or loss < best[key]["loss"]:
            best[key] = c
    for f in _ordered_union(plan["class_ok"].values()):
        if f not in seen_fmt:
            plan["excluded"].append(([f], T("支持,但层表里没有用到它的精度数据", "supported, but the layer table has no accuracy data using it")))
    plan["n_measured"] = len({tuple(m["formats"][c] for c in classes) for m in spec.get("measured", [])})
    plan["cands"] = list(best.values()) or [{"assign": None, "value": None, "loss": None, "recipe": None, "note": ""}]
    return plan


def _assign_uses_mx(assign):
    return bool(assign) and any(is_mx_fmt(v) for v in assign.values())


def _formats_area_ok(assign):
    """方案里用到的格式,面积和固定开销都量过没有(没量过的不参与选型)。"""
    if not assign:
        return True
    reg = precision_registry()["formats"]
    return all(reg[v].get("area") is not None and reg[v].get("extra_call") is not None for v in assign.values())


# ---------------- 层的代价只算一次:按层的内容和「真正影响它的那部分读通路」做键 ----------------
#   unified_best 对每套候选硬件(阵列 × 缓存 × 精度 × MX 档 × 读通路,ResNet-20 150 套、Qwen 204 套)把整网求一遍和;
#   以前缓存键是 (看法, 层号, …, 读通路三元组):① 内容相同的层(Qwen 24 个块、ResNet 同一级的几层)各算一遍;
#   ② 读通路只影响卷积 / 全连接 / 投影的权重流,别的层在平台 ≥ 256 位时和读通路无关,换一种装载宽度也整网重算。
#   两样都只换键、不换式子:键里的东西决定了 layer_cost 的全部输入,所以结果逐字节相同(2026-12-09-dse-final.md §4 有全量对比)。
_RD_FREE_TYPES = frozenset(("elementwise", "ln", "softmax", "mvm", "mvmtrp", "mvm_trp", "mvm_aftertrp", "mvmf2w", "mvm_f2w",
                            "mvm_afterf2w", "chpool", "filter", "pool", "depthwise", "convdw"))


def _layer_sig(L):
    """层的内容(名字除外:成本式子不看名字)。内容相同的层代价相同。"""
    return json.dumps({k: v for k, v in L.items() if k != "name"}, sort_keys=True, default=repr)


def _rd_free(L):
    """这层的代价不看读通路的装载宽度(只在平台比 256 窄时看平台位宽):走 _COMPUTE 里不收 rd 的那些式子的类型
    (conv + depthwise 也归 depthwise)。卷积 / 全连接 / 残差卷积 / 投影 / 不认识的类型都按读通路的完整三元组做键。"""
    t = str(L.get("type"))
    return t in _RD_FREE_TYPES or (t == "conv" and bool(L.get("depthwise")))


def _rd_cache_key(free, rd, tout):
    """缓存键里读通路那一段。layer_cost 对不收 rd 的层:rd 是 None 或平台 ≥ 256 位时走同一条路(结果和 rd 无关),
    平台 < 256 位时只看平台位宽(rd_narrow_dw / equal_port_penalty)。"""
    k = rd_key(rd, tout)
    if free:
        return k[0] if k[0] < 256 else None
    return k


class _SigTable:
    """一组层的内容签名:同样内容的层拿同一个小整数。"""

    def __init__(self):
        self._ids = {}

    def ids(self, layers):
        return [self._ids.setdefault(_layer_sig(L), len(self._ids)) for L in layers]


# ---------------- 一套 (阵列, 缓存, 精度, MX 档) 的目标值 ----------------
class _Evaluator:
    """带缓存的求和器:同一层在同一组参数下只算一次(Qwen 有 312 层 × 几种看法 × 几十个 MX 档)。"""

    def __init__(self, model, obj):
        self.model, self.obj = model, obj
        self.views = {"table": model["layers"]}
        tt = obj["table_token"]
        if tt:
            self.views["decode"] = seq_view(model, 1, obj["ctx"] if obj["kind"] != "request" else obj["prompt_len"] + obj["gen_len"] // 2)
            self.views["prefill"] = seq_view(model, obj["prompt_len"], obj["prompt_len"])
        self.classes = (model.get("precision") or {}).get("classes", {})
        self.cls = [_class_of(L, self.classes) for L in model["layers"]]
        byname = {L.get("name"): c for L, c in zip(model["layers"], self.cls)}
        for i, L in enumerate(model["layers"]):
            if L.get("bias_of"):
                self.cls[i] = byname.get(L["bias_of"])
        self._cache = {}
        #   每种看法下每层的内容签名和「代价看不看装载宽度」(见 _layer_sig / _rd_free):缓存键用签名不用层号
        st = _SigTable()
        self.sig = {v: st.ids(layers) for v, layers in self.views.items()}
        self.rd_free = {v: [_rd_free(L) for L in layers] for v, layers in self.views.items()}

    def _lc(self, view, i, tout, tin, buf, ddw, fmt, tier, rd=None):
        L = self.views[view][i]
        sg = self.sig[view][i]
        if L.get("only"):
            #   "mx":MX 固件才有(q/k/v 的 bias 投影之后走逐元素引擎;FP16 固件把 bias 当一个输入通道并进投影)。
            #     解码和 prefill 都走逐元素引擎(这里只在解码时算)
            if L["only"] == "mx" and fmt and is_mx_fmt(fmt):
                L = dict(L, only=None)
                #   键里要有阵列 / 缓存档:以前只有 (view, i, "only"),先算的那一档的值被别的档拿去用(2026-12-09 查出,台账 §2)
                k = (sg, "only", tout, tin, buf, ddw, _rd_cache_key(self.rd_free[view][i], rd, tout))
                if k not in self._cache:
                    self._cache[k] = min((layer_cost(L, tout, tin, buf, ddw, r[1], rd) for r in reuse_options(L, None)),
                                         key=lambda c: c["latency"])
                return self._cache[k]
            return layer_cost(L, tout, tin, buf, ddw, (False, False), rd)
        if fmt and is_mx_fmt(fmt) and L.get("type") == "proj":
            #   按档的参数做键(不用 id:同一档按方案估面积时会复制一份,延迟与面积无关)
            k = (sg, fmt, tier["tout"], tier.get("dat_log2"), tier.get("wt_log2"), bool(tier.get("weight_reuse")),
                 tier.get("lanes", 1), tier.get("rows"), int(tier.get("rd_dw") or 256),   # rd_dw:读口 512 位的档延迟不同,不能共用 256 的缓存
                 int(tier.get("bus_narrow") or 1))                                         # bus_narrow:Tout 8 时 MX 口降宽,延迟不同
            if k not in self._cache:
                self._cache[k] = _mx_layer_cost(L, fmt, tier)
            return self._cache[k]
        k = (sg, tout, tin, buf, ddw, _rd_cache_key(self.rd_free[view][i], rd, tout))   # rd:读通路 / 装载宽度不同,GEMM / 卷积的权重流拍数不同
        wb = conv_wt_bits(fmt, L)
        if wb != 8:                  # INT8 卷积的窄权重档(int4w):层上带 wt_bits,键里也要有(和 INT8 的不能共用)
            L = dict(L, wt_bits=wb)
            k = k + (wb,)
        if k not in self._cache:
            self._cache[k] = min((layer_cost(L, tout, tin, buf, ddw, r[1], rd) for r in reuse_options(L, None)),
                                 key=lambda c: c["latency"])
        return self._cache[k]

    def total(self, view, tout, tin, buf, ddw, assign, tier, rows=False, rd=None):
        tot, out = 0, []
        for i, L in enumerate(self.views[view]):
            fmt = assign.get(self.cls[i]) if (assign and self.cls[i]) else None
            c = self._lc(view, i, tout, tin, buf, ddw, fmt, tier, rd)
            tot += c["latency"]
            if rows and not c.get("skipped"):
                out.append((L, c))
        return (tot, out) if rows else tot

    def objective(self, tout, tin, buf, ddw, assign, tier, rd=None):
        #   语言模型的层表(token = table_token > 1)走一遍就是一次 table_token 个 token 的预填充:层表有 cpu_prefill 段时
        #     table / prefill 都加上预填充的 CPU 段(table_acc / prefill_acc 是只有加速器的那部分,报告和核对用)
        o = {"table_acc": self.total("table", tout, tin, buf, ddw, assign, tier, rd=rd)}
        o["table_cpu"] = cpu_prefill(self.model, assign, self.obj["table_token"], tout)[0]
        o["table"] = o["table_acc"] + o["table_cpu"]
        if "decode" in self.views:
            o["decode_acc"] = self.total("decode", tout, tin, buf, ddw, assign, tier, rd=rd)
            o["decode_cpu"], o["cpu_src"] = cpu_per_token(self.model, assign)
            o["decode"] = o["decode_acc"] + o["decode_cpu"]
            o["prefill_acc"] = self.total("prefill", tout, tin, buf, ddw, assign, tier, rd=rd)
            o["prefill_cpu"], o["prefill_cpu_src"] = cpu_prefill(self.model, assign, self.obj["prompt_len"], tout)
            o["prefill"] = o["prefill_acc"] + o["prefill_cpu"]
            o["request"] = o["prefill"] + self.obj["gen_len"] * o["decode"]
        o["value"] = _objective_value(o, self.obj["kind"], self.obj.get("gen_len"))
        return o


def cycles_to_us(cyc):
    return cyc / SOC_FREQ_HZ * 1e6


def fmt_time(cyc):
    """拍数换成时间。整份报告只用这一个规则(各段不能各写各的,否则 VGG-16 会印成「8171.8 us」):
    不到 1 ms 用 us(一位小数),不到 1 s 用 ms(两位小数),其余用 s(两位小数)。"""
    us = cycles_to_us(cyc)
    if us < 1e3:
        return "%.1f us" % us
    if us < 1e6:
        return "%.2f ms" % (us / 1e3)
    return "%.2f s" % (us / 1e6)

# ============================ 报告 ============================
def _layer_shape(L):
    """逐层明细里那一段「形状」文字:各类型印各自有意义的维度。"""
    if L["type"] == "mvm":
        shape = f"{L.get('variant','trp')} token={L['token']} win={L['width_in']} wout={L['width_out']}"
    elif L["type"] == "proj":
        shape = T(f"token={L['token']} cin={L['cin']} cout={L['cout']} ({ceil_div(L['cout'],8)}头)",
                  f"token={L['token']} cin={L['cin']} cout={L['cout']} ({ceil_div(L['cout'],8)} heads)")
    elif L["type"] == "softmax":
        shape = f"token={L['token']}"
    elif L["type"] == "ln":
        shape = f"token={L['token']} chin={L['chin']}"
    elif L["type"] == "fc":
        shape = f"cin={L['cin']} cout={L['cout']}"
    elif L["type"] in ("mvmtrp", "mvm_trp", "mvm_aftertrp", "mvmf2w", "mvm_f2w", "mvm_afterf2w"):
        shape = f"token={L['token']} win={L['width_in']} wout={L['width_out']}"
    elif L["type"] == "chpool":
        shape = f"win={L['win']} chin={L['chin']}"
    elif L["type"] == "elementwise":
        shape = f"cin={L['cin']} %dx%d" % (L.get('h',1), L.get('w',1))
    elif L["type"] == "filter":
        shape = f"N={L.get('dat_num',10000)} kx={L.get('kx',167)}(1D)"
    else:
        shape = f"cin={L['cin']} cout={L['cout']} %dx%d k%dx%d" % (
            L.get('h',1), L.get('w',1), L.get('ky',1), L.get('kx',1))
    return shape


#   估算精度的那一句(中、英)。报告头和 GUI 的 DSE 窗口共用同一份,免得两处各说各的。数字出自 models/verify_calib.py --both。
CALIB_ERR = ("实测误差 逐算子≤19.8%/均3.6%、整模型≤5.3%/均3.1%;换档或用没测过的算子形状请当相对比较看。",
             "Measured error per-operator max 19.8% / mean 3.6%, whole-model max 5.3% / mean 3.1%; "
             "for other tiers or untested operator shapes read the numbers as relative comparisons.")


def _report_header(model):
    """报告头:模型、搜索空间、成本模型是否标定、数字口径。"""
    print("=" * 78)
    print(T(f"DSE 报告 —— 模型: {model.get('name','(unnamed)')} | {len(model['layers'])} 层",
            f"DSE report -- model: {model.get('name','(unnamed)')} | {len(model['layers'])} layers"))
    tc = tout_choices(model)
    tdesc = str(tc) if TOUT_CHOICES is not None else T(f"{tc}(按 {BOARD} 预算自动截断)", f"{tc} (cut off by the {BOARD} budget)")
    print(T(f"搜索空间: Tout{tdesc} × Tin∈[Tout,2·Tout] × buf{[b//1024 for b in BUF_CHOICES]}KB"
            f" × 平台读通路 64 / 128 / 256 / 512 位(见「五」)× 4 复用方案"
            f"(整网的选择里 DDR 数据通路 DRAM_DW=256 是平台常数;--full 附录里逐层各自最优那一段才扫 DRAM_DW{DRAM_DW_CHOICES})",
            f"search space: Tout{tdesc} × Tin∈[Tout,2·Tout] × buf{[b//1024 for b in BUF_CHOICES]}KB"
            f" × platform read path 64 / 128 / 256 / 512 bits (section 5) × 4 reuse schemes"
            f" (in the whole-network choice the DDR data path DRAM_DW=256 is a platform constant; only the per-layer appendix "
            f"of --full sweeps DRAM_DW{DRAM_DW_CHOICES})"))
    print(T(f"cost model: 解析式(忠于 convint8);SoC {SOC_FREQ_HZ/1e6:.0f}MHz;缓存基准 {CACHE_BYTES//1024}KB",
            f"cost model: analytical (follows the convint8 RTL); SoC {SOC_FREQ_HZ/1e6:.0f}MHz; reference cache {CACHE_BYTES//1024}KB"))
    #   读报告的人必须知道这些数是不是标定过的、标在哪个档上 —— 否则很容易
    #     把「交付档标定过」的精度当成「任何档都这么准」。
    if CALIB_ON:
        print(T("逐算子标定: 开(交付档 CNN Tout32 / transformer Tout16,DRAM_DW=256)。" + CALIB_ERR[0],
                "per-operator calibration: on (shipped tiers: CNN Tout32 / transformer Tout16, DRAM_DW=256). " + CALIB_ERR[1]))
        print(T("           复算 `python models/verify_calib.py --both`;关掉 `DSE_RAW=1`;"
                "方法与明确没标定的部分见 docs/DSE-逐算子标定.md",
                "           recompute: `python models/verify_calib.py --both`; turn off: `DSE_RAW=1`; "
                "method and what is explicitly not calibrated: docs/DSE-逐算子标定.md (Chinese, English summary at the top)"))
    else:
        print(T("逐算子标定: 关(DSE_RAW/DSE_CALIB)。这是未标定的纯结构估算,"
                "系数标在 Tout8/Tin16/DRAM_DW=128 的 bench 点上 —— 交付档下逐模型可偏 0.42×~4.8×。",
                "per-operator calibration: off (DSE_RAW/DSE_CALIB). This is the uncalibrated structural estimate, "
                "with coefficients fitted at the Tout8/Tin16/DRAM_DW=128 bench points -- at the shipped tiers it can be "
                "off by 0.42×-4.8× per model."))
    #   单位规则写在这里,全篇照它来(fmt_time)。
    print(T(f"单位: 延迟一律先给【拍】(时钟周期,{SOC_FREQ_HZ/1e6:.0f} MHz 下 1 拍 = {1e9/SOC_FREQ_HZ:.0f} ns),括号里是换算出的时间:"
            "不到 1 ms 写 us,不到 1 s 写 ms,其余写 s。容量写 KB / MiB,位宽写 bit。",
            f"units: latency is always given in clock cycles first (\"cyc\"; 1 cycle = {1e9/SOC_FREQ_HZ:.0f} ns at {SOC_FREQ_HZ/1e6:.0f} MHz), "
            "with the time in brackets: us below 1 ms, ms below 1 s, s otherwise. Sizes are in KB / MiB, widths in bits."))
    print("=" * 78)


def _report_layers(per_layer, topn, brief):
    """附录的逐层明细:每一层各自最优 / 次优的硬件(brief 为真时只累加不印)。返回「逐层各选自己最优硬件」的拍数总和。
    这一段只在 --full 时印(report() 决定),放在报告最后;排在结论后面的话,ResNet-20 光这一段就有 170 行。"""
    total_best = 0
    for i, pl in enumerate(per_layer):
        L, b = pl["layer"], pl["best"]
        name = L.get("name", f"{L['type']}{i}")
        shape = _layer_shape(L)
        kind = b.get("kind", L["type"])
        kind_s = kind if kind == L["type"] else f"{L['type']}→{kind}"
        if not b.get("modeled", True):
            #   这一层掉进了通用式兜底:数字算得出来,但没人建模过这个类型。必须显著说出来。
            kind_s += T("  ★未建模(套的是 conv 通用式，数字不可信)",
                        "  ★not modeled (falls back to the generic conv formula, numbers not trustworthy)")
        if brief:
            total_best += b["latency"]
            continue
        print(T(f"\n[层 {i}] {name}  {kind_s} {shape}", f"\n[layer {i}] {name}  {kind_s} {shape}"))
        print(T(f"  ★最优: Tout={b['Tout']} Tin={b['Tin']} buf={b['buf_kb']}KB DRAM_DW={b['DRAM_DW']}"
                f" | 复用={b['reuse']}",
                f"  ★best: Tout={b['Tout']} Tin={b['Tin']} buf={b['buf_kb']}KB DRAM_DW={b['DRAM_DW']}"
                f" | reuse={b['reuse']}"))
        _lim = T("搬运", "data movement") if b["bound"] == "dma" else T("算力", "compute")
        print(T(f"         延迟≈{b['latency']:,} 拍({fmt_time(b['latency'])})"
                f" | 受限于{_lim} | 权重分 {b['n_wt_batch']} 批、输入分 {b['n_hout_block']} 条带",
                f"         latency≈{b['latency']:,} cyc ({fmt_time(b['latency'])})"
                f" | limited by {_lim} | {b['n_wt_batch']} weight batches, {b['n_hout_block']} input strips"))
        print(T(f"         compute={b['compute']:,} 拍 | DMA {b['dma_wt']:,}+{b['dma_act']:,}+{b['dma_out']:,} 拍(权重+激活+输出)",
                f"         compute={b['compute']:,} cyc | DMA {b['dma_wt']:,}+{b['dma_act']:,}+{b['dma_out']:,} cyc"
                f" (weights+activations+outputs)"))
        if topn > 1:
            n_shown = min(topn - 1, len(pl["cands"]) - 1)
            print(T(f"  次优(整体 top-{topn} 里除最优之外的 {n_shown} 个):",
                    f"  runners-up (the {n_shown} of the overall top-{topn} other than the best):"))
            for c in pl["cands"][1:topn]:
                print(f"    Tout={c['Tout']} Tin={c['Tin']} buf={c['buf_kb']}KB DRAM_DW={c['DRAM_DW']}"
                      f" {c['reuse']:16s} → {c['latency']:,} " + T("拍", "cyc") + f" ({fmt_time(c['latency'])})")
        total_best += b["latency"]
    return total_best


def _report_unmodeled(per_layer):
    """未建模层的汇总警告(没有这类层就什么都不印)。"""
    #   未建模层的汇总和结论并列,--brief 里也印:只在逐层表里标「未建模」的话,brief 不印逐层就看不到,
    #     完整报告里又淹没在几千行中,而这正是导入自己模型的人最需要先知道的。
    unmod = {}
    for pl in per_layer:
        b = pl["cands"][0]
        if not b.get("modeled", True):
            t = pl["layer"].get("type", "?")
            unmod[t] = unmod.get(t, 0) + 1
    if unmod:
        n_un = sum(unmod.values())
        print("\n" + "!" * 78)
        #   scripts/quickstart.py 按「未建模层」「它们套的是」「下面那些总拍数」(英文 "Unmodeled layers"
        #     "They use the generic" "The totals below")取这几行,改措辞要两边一起改。
        print(T("★★未建模层:%d / %d 层(占 %.0f%%)—— **这些层的数字不可信**",
                "★★Unmodeled layers: %d / %d (%.0f%%) -- **the numbers for these layers are not trustworthy**")
              % (n_un, len(per_layer), 100.0 * n_un / max(1, len(per_layer))))
        for t, c in sorted(unmod.items(), key=lambda kv: -kv[1]):
            print("     %-28s × %d" % (t, c))
        print(T("   它们套的是 conv 通用式(算得出数,但没人为这个类型建过模)——",
                "   They use the generic conv formula (it produces numbers, but nobody modeled this layer type) --"))
        print(T("   下面那些总拍数**把它们也加进去了**,所以整模型的数同样不可信。",
                "   The totals below **include them**, so the whole-model numbers are not trustworthy either."))
        print(T("   要么把这些层换成已建模的类型(conv/fc/proj/mvm/ln/softmax/elementwise/pool/"
                "depthwise),",
                "   Either change these layers to a modeled type (conv/fc/proj/mvm/ln/softmax/elementwise/pool/"
                "depthwise),"))
        print(T("   要么给它们补一条代价式(models/dse.py 的 layer_cost)并按 "
                "docs/DSE-逐算子标定.md §3 的规矩标定。",
                "   or add a cost formula for them (layer_cost in models/dse.py) and calibrate it following "
                "the rules in docs/DSE-逐算子标定.md (Chinese, English summary at the top) §3."))
        print("!" * 78)


def _report_per_layer_sum(total_best):
    """「逐层各选自己最优硬件的总和」那一段 —— 一个做不到的下界,标签自己把话说清。"""
    print("\n" + "=" * 78)
    #   这一行是「逐层各选自己最优硬件」的总和。一颗 bit 里阵列是固定的、不能逐层换,所以这个数做不到,
    #     只是下界参考(DeiT-S 乐观 3.1 倍、Qwen 2.8 倍;CNN 几乎一样)。标签自己要把这话说清,免得被当成结果引用。
    print(T(f"逐层各选自己最优硬件的总和 ≈ {total_best:,} 拍({fmt_time(total_best)})",
            f"Sum over layers, each on its own best hardware ≈ {total_best:,} cyc ({fmt_time(total_best)})"))
    print(T("   ⚠ 这个数**做不到** —— 一颗 bit 里阵列固定,不能逐层换硬件;它只是个下界参考。",
            "   ⚠ this number is **not achievable** -- the array is fixed in a bitstream and cannot change per layer; "
            "it is only a lower bound."))
    print(T("     能做到的那个是报告开头「结论」里的一次推理(transformer 上两者可差 3 倍)。",
            "     The achievable one is the inference time in the \"Conclusion\" at the top (on transformers the two can differ 3×)."))


def unified_best(model, per_layer, fixed_hw=None, tol=None, objective=None, prompt_len=None, gen_len=None):
    """整网用同一套硬件(ZCU102 预算内)时最好的那一套:阵列 × 缓存 × 数值精度 × MX 档,按目标函数(objective_of)取最小,
    一样快时取 C_LUTeq 小的。fixed_hw(--fixed-hw)里给了 Tout / Tin / DRAM_DW / buf 的,就只看给定的值,并且不按预算筛。
    返回 dict:total(层表走一遍的拍数)、tout、tin、buf_kb、dram_dw、layers = [(层, 代价)](层表原样)、
      obj(目标值:table / decode / prefill / request)、obj_layers(目标那种看法下的逐层)、precision(precision_plan 的结果)、
      cand(选中的精度方案)、mx_tier、recs(所有算过的组合,报告解释用);一档都装不下返回 None。
    DRAM_DW 是平台常量(256);buf 只对 INT8 卷积搜(矩阵引擎的缓存固定、不影响延迟)。"""
    fx = fixed_hw or {}
    ddw = fx.get("DRAM_DW", 256)
    prec = model_precision(model)
    if "buf" in fx:
        bufs = [fx["buf"]]
    elif prec == "int8" and CALIB_ON:
        bufs = list(BUF_CHOICES)
    else:
        bufs = [BUF_CHOICES[-1]]
    obj = objective_of(model, objective, prompt_len, gen_len)
    plan = precision_plan(model, tol)
    ev = _Evaluator(model, obj)
    fit_touts, over = tout_tiers(model)
    touts = [fx["Tout"]] if "Tout" in fx else list(fit_touts)
    #   第一档放不下的也算一遍(只记录,不参与选型):报告要能说清「为什么不选更大的阵列」。
    extra = [over] if (over and "Tout" not in fx and obj["table_token"]) else []
    recs = []
    #   候选域只收定理前提登记表允许的点(2026-12-10,审稿意见 P01):INT8 卷积模型的每个候选 (Tout, Tin, 权重缓存, 精度方案)
    #     先按登记表 layer:conv 那几项(conv.acc32、conv.wt_group:一组 Tout 个输出通道的权重按位宽打包后严格小于权重缓存)查,
    #     不满足的不进候选表 —— 以前这几项只在选完之后由生成路径查,DSE 可能选出一个生成拒绝的点。谓词照登记表求值
    #     (premise_check.dse_candidate_violations),这里不另写式子;Lean 的证书检查器(DseCert.domain / regOk)同样筛。
    refused = []
    reg_cache = {}
    for tout in touts + extra:
        tiers_all = mx_tiers(tout)
        rds = rd_options(model, tout, fx)
        for tin in ([fx["Tin"]] if "Tin" in fx else tin_choices_for(model, tout)):
            if not (tout <= tin <= 2 * tout):
                continue
            for buf in bufs:
                for ci, cand in enumerate(plan["cands"]):
                    a = cand["assign"]
                    if prec == "int8":
                        v = _registry_refused(model, ev, tout, tin, buf, a, reg_cache)
                        if v:
                            refused.append({"tout": tout, "tin": tin, "buf": buf, "cand": ci, "ids": v})
                            continue
                    uses = _assign_uses_mx(a)
                    if uses and ddw != precision_registry()["engines"]["mx"]["bus_bits"]:
                        continue
                    for tier in (tiers_all if uses else [None]):
                        if uses and tier.get("formats") and not set(v for v in a.values() if is_mx_fmt(v)) <= set(tier["formats"]):
                            continue
                        if uses:
                            tier = mx_tier_priced(tier, sorted(set(v for v in a.values() if is_mx_fmt(v))))
                        for rd in rds:
                            #   MX 读口 512 要平台 512(两条 HP 链);平台 512 时 MX 仍可以是 256 位读口
                            if uses and int(tier.get("rd_dw") or 256) == 512 and rd_key(rd)[0] != 512:
                                continue
                            if uses and rd_key(rd, tout)[1]:
                                continue      # 用 MX 的投影不走 GEMM 的权重装载:GEMM 加宽那几档对它没有意义,不重复算
                            if uses and rd_key(rd)[0] < 256:
                                continue      # MX 算子要 256 位的 DRAM 总线(engines.mx.bus_bits),窄平台上没有它
                            r = _ub_record(model, ev, fx, prec, touts, tout, tin, buf, ddw, cand, a, tier, rd)
                            recs.append(r)
    #   平台读通路取「够用的最窄的」:窄的那一档的最好方案 T ≤ (1 + min_gain)·T_min(全体最好)就选窄的(_rd_pick)。
    #     只有 256 / 512 两档时:512 要比 256 快过 min_gain(256 慢 3% 以上)才选,差不到这么多就算 256 并不比 512 差,
    #     取面积小的 256(owner 2026-12-09)。用户用 --fixed-hw rd=512 钉了平台时照钉的(mg = 0)。
    #   选两遍:能选的(本树的 RTL 建得出来)和不管本树建不建得出来(报告「五」说「RTL 并进来以后会选什么」)
    mg = 0.0 if "rd" in fx else float(platform_registry()["min_gain"]["value"])
    best = _rd_pick([r for r in recs if r["selectable"]], mg)
    best_all = _rd_pick([r for r in recs if r["sel_all"]], mg)
    if best is None:
        return None
    tout, tin, buf, tier, a, rd = best["tout"], best["tin"], best["buf"], best["tier"], best["cand"]["assign"], best["rd"]
    #   (refused:候选域外的点,每个 (Tout, Tin, 缓存, 精度方案) 一条,记违反的登记项 id;报告不印,测试和计数用)
    tot, rows = ev.total("table", tout, tin, buf, ddw, a, tier, rows=True, rd=_rd_eval(rd, tier, tout))
    okind = obj["kind"] if obj["kind"] == "table" else "decode"
    _, orows = ev.total(okind, tout, tin, buf, ddw, a, tier, rows=True, rd=_rd_eval(rd, tier, tout))
    return {"total": tot, "tout": tout, "tin": tin, "buf_kb": buf // 1024, "buf": buf if prec == "int8" else None,
            "dram_dw": ddw, "layers": rows, "fixed": any(not str(k).startswith("_") for k in fx), "fits": best["budget"]["ok"],
            "obj": best["obj"], "obj_layers": orows, "obj_kind": okind, "objective": obj,
            "precision": plan, "cand": best["cand"], "mx_tier": tier, "rd": rd, "recs": recs, "best_rec": best,
            "rd_best_all": best_all, "refused": refused}


def cand_wt_bits(model, ev, assign):
    """精度方案 assign 下层表每层的权重位宽(INT4 权重档 4,其余 8;和证书 K 行、_Evaluator._lc 同一个 conv_wt_bits)。"""
    return [conv_wt_bits(assign.get(ev.cls[i]) if (assign and ev.cls[i]) else None, L) for i, L in enumerate(model["layers"])]


def _registry_refused(model, ev, tout, tin, buf, assign, cache):
    """候选 (Tout, Tin, 缓存, 精度方案) 违反的登记表 layer:conv 项(空 = 在候选域里)。按 (Tout, Tin, 缓存, 逐层位宽) 记住。"""
    import premise_check
    wbs = tuple(cand_wt_bits(model, ev, assign))
    k = (tout, tin, buf, wbs)
    if k not in cache:
        cache[k] = premise_check.dse_candidate_violations(model, tout, tin, buf, list(wbs))
    return cache[k]


def _rd_pick(rs, mg):
    """unified_best 的取法:每种平台位宽各取最好的一条(目标值最小、一样时 C_LUTeq 小),再按位宽从窄到宽取**第一个
    目标值 T_b ≤ (1 + mg)·T_min 的**(T_min = 全体最好的目标值;owner 2026-12-09:读通路要和阵列的需求匹配,
    64 / 128 / 256 / 512 里取够用的最窄的)。只有 256 / 512 两档时:256 比 512 慢过 mg 才取 512。
    2026-12-10 之前写的是 T_b·(1 − mg) ≤ T_min,即 T_b ≤ T_min / 0.97,实际放宽到 3.09%(审稿意见);改成 (1 + mg) 以后
    全部模型的选择不变(docs/rtl-cleanup/2026-12-10-lean-dse-stage2.md)。Lean 模型:formal/AivadoFormal/DseRd.lean 的 pick
    (精确有理数 δ = 3/100,定理 pick_mem / pick_within / pick_narrowest / pick_first / pick_some)。
    最后那个 return top 走不到(全体最好的那条自己就满足条件,DseRd.pick_some)。"""
    key = lambda r: (r["obj"]["value"], r["luteq"] if r["luteq"] is not None else float("inf"))
    best = {}
    for r in rs:
        b = rd_key(r["rd"])[0]
        if b not in best or key(r) < key(best[b]):
            best[b] = r
    if not best:
        return None
    top = min(best.values(), key=key)
    for b in sorted(best):
        if best[b]["obj"]["value"] <= (1.0 + mg) * top["obj"]["value"]:
            return best[b]
    return top


def _rd_eval(rd, tier, tout):
    """算延迟用的读通路:MX 读口 512、GEMM 装载原生时,两条 HP 链接在 MX 读口上(交付的 ACC_MX_RD512 接法),
    GEMM 的权重流照旧走原来那条,没有「只加宽平台」那 1.3%(那是 HP3 接法:矩阵权重单走一个口)→ GEMM 按 256 位平台算。"""
    if rd is not None and tier is not None and int(tier.get("rd_dw") or 256) == 512 and not rd_key(rd, tout)[1]:
        return dict(rd, bits=256)
    return rd


def _ub_record(model, ev, fx, prec, touts, tout, tin, buf, ddw, cand, a, tier, rd):
    """unified_best 的一条记录:目标值、预算、C_LUTeq(含读通路多出来的面积)、能不能选、为什么不能选。"""
    o = ev.objective(tout, tin, buf, ddw, a, tier, rd=_rd_eval(rd, tier, tout))
    bc = budget_check(model, tout, tin, buf if prec == "int8" else None, tier)
    ceq = soc_luteq_cost(model, tout, tin, buf=buf if prec == "int8" else None, mx=tier)
    ra, rd_est = rd_extra_area(rd, tier, tout)
    notes = []
    if any(ra.values()):
        if ceq:
            res = {k: ceq[1][k] + ra[k] for k in ra}
            ceq = (luteq(**res), res)
        bc = dict(bc, lut=bc["lut"] + ra["lut"], dsp=bc["dsp"] + ra["dsp"],
                  bram=(bc["bram"] + ra["bram36"]) if bc.get("bram") is not None else None)
        if bc["lut"] > ZCU102_LUT * LUT_BUDGET_FRAC or bc["dsp"] > ZCU102_DSP or (
                bc["bram"] is not None and bc["bram"] > ZCU102_BRAM_TILE):
            bc["ok"] = False
            bc["why"] = list(bc["why"]) + [T("加上加宽的读通路 / 装载超预算", "over budget with the widened read path / loader")]
        if rd_est:
            notes.append(T("读通路 / 装载的面积是估的(等 OOC)", "read-path / loader area estimated (OOC pending)"))
    tw = rd_timing_warn(model, tout, tin, rd, ceq[1]["lut"] if ceq else bc.get("lut"))
    if tw:
        notes.append(tw)
    hw_ok = ("Tout" in fx) or bc["ok"]
    sel = (hw_ok and tout in touts and (tier is None or tier.get("calibrated")) and _formats_area_ok(a))
    #   本树的 RTL 建不出来的读通路(加宽装载在分支 gemm-rd512 / conv-rd512):不选,报告里照列,并说并进来以后会选什么;
    #     用户钉了 rd / gemm_rows / conv_wt,或 fixed 里给了 _rd_all(分析用),就不管这一条
    legal, why_ill = rd_narrow_legal(model, tout, rd)
    if not legal:
        sel = False                 # 会挂死:不是快慢的问题,钉了也不选
        notes.append(why_ill)
    in_tree = rd_in_tree(model, rd, tout)
    default_ok = in_tree and rd_default_ok(model, rd, tout)
    if in_tree:
        #   本树能建、只是缺省不选(default_pick = false):钉了任何一个读通路旋钮就照选(原来的规矩)
        tree_only = not fx.get("_rd_all") and not any(k in fx for k in ("rd", "gemm_rows", "conv_wt"))
    else:
        #   本树建不出来:只有让它建不出来的那几个旋钮都是用户钉的才照选(rd_pins_needed,F7)
        tree_only = not fx.get("_rd_all") and not rd_pins_needed(model, rd, tout) <= set(fx)
    if not in_tree:
        notes.append(T("本树的 RTL 还建不出来(%s)", "this tree's RTL cannot build it yet (%s)") % rd_branch_text(model, rd, tout))
    elif not default_ok:
        notes.append(T("缺省不选(%s);钉住就照建", "not picked by default (%s); pin it to build it") % rd_branch_text(model, rd, tout))
    return {"tout": tout, "tin": tin, "buf": buf, "cand": cand, "tier": tier, "rd": rd, "obj": o, "budget": bc,
            "luteq": ceq[0] if ceq else None, "selectable": sel and (default_ok or not tree_only), "sel_all": sel,
            "rd_in_tree": in_tree, "over_tier": tout not in touts, "rd_notes": notes}


def _assign_text(plan, assign):
    """「注意力投影 MXINT8、FFN gate/up MXINT8、FFN down MXINT8」这种一行。"""
    if not assign:
        return fmt_label(plan["base"])
    cl = plan["classes"]
    fm = [assign[c] for c in cl]
    if len(set(fm)) == 1:
        if len(cl) == 1:             # 只有一类(CNN:全部卷积 / 全连接层):照类别的名字说
            c = next(iter(cl))
            return "%s %s" % (T(cl[c].get("label", c), cl[c].get("label_en", cl[c].get("label", c))), fmt_label(fm[0]))
        return T("全部 proj 层 %s", "all proj layers %s") % fmt_label(fm[0])
    return T("、", ", ").join("%s %s" % (T(cl[c].get("label", c), cl[c].get("label_en", cl[c].get("label", c))), fmt_label(assign[c]))
                              for c in cl)


def precision_lines(model, ub):
    """结论段里精度 / 目标那几行(命令行报告和 GUI 的 DSE 窗口共用这一个函数)。返回字符串列表(已按语言选好)。"""
    if ub is None or "precision" not in ub:
        return []
    plan, cand, o, obj = ub["precision"], ub["cand"], ub["obj"], ub["objective"]
    out = []
    unit = "%" if plan.get("metric", "ppl") == "ppl" else " pp"
    if plan["has_data"]:
        lim = plan["tol"]["ppl"] if plan.get("metric", "ppl") == "ppl" else plan["tol"]["top1"]
        mname = T(plan["spec"].get("metric_name", plan["metric"]), plan["spec"].get("metric_name_en", plan["metric"]))
        if plan.get("metric", "ppl") == "ppl":
            acc = (T("%s %.2f,比参考 %.2f %+.2f%s(容许 %.2f%s)", "%s %.2f, reference %.2f, %+.2f%s (tolerance %.2f%s)")
                   % (mname, cand["value"], float(plan["spec"]["reference"]), cand["loss"], unit, lim, unit))
        else:                        # top-1:loss = 参考 − 值,正数是掉了;说「下降」免得 +0.45 被读成升了
            acc = (T("%s %.2f,参考 %.2f,下降 %+.2f%s(容许 %.2f%s)", "%s %.2f, reference %.2f, drop %+.2f%s (tolerance %.2f%s)")
                   % (mname, cand["value"], float(plan["spec"]["reference"]), cand["loss"], unit, lim, unit))
        out.append(T("  精度      %s(%s)", "  precision     %s (%s)") % (_assign_text(plan, cand["assign"]), acc))
        n_ex = len(plan["excluded"])
        out.append(T("            搜索空间:%d 类层 × 每类的算子声明的格式(%s)= %s 种组合,(算子, 格式)都能用的 %s 种,"
                     "量过精度的 %d 种,容许损失内 %d 种;被排除的 %d 项及原因见「四」",
                     "              search space: %d layer classes × the formats their operators declare (%s) = %s combinations, "
                     "%s with every (operator, format) supported, %d with measured accuracy, %d within the tolerance; "
                     "the %d exclusions and why are in section 4")
                   % (len(plan["classes"]), " × ".join(str(len(v)) for v in plan["class_formats"].values()),
                      "{:,}".format(plan["space"]), "{:,}".format(plan["space_ok"]), plan["n_measured"], len(plan["cands"]), n_ex))
    else:
        out.append(T("  精度      %s(%s)", "  precision     %s (%s)") % (fmt_label(plan["base"]), precision_plan(model, plan["tol"])["note"]))
    if ub.get("mx_tier") is not None:
        out.append(T("  MX 算子   %s", "  MX operator   %s") % mx_tier_label(ub["mx_tier"]))
    if cand.get("board"):
        out.append(T("  板上实测  %s(这个精度方案)", "  measured      %s (this precision choice)")
                   % T(cand["board"], cand.get("board_en") or cand["board"]))
    if ub.get("buf") is not None:
        out.append(T("  缓存      %s(按 BRAM 计价:延迟一样时取 BRAM 少的)", "  buffer        %s (priced in BRAM: the smaller one when latency ties)")
                   % _kb(ub["buf"]))
    if obj["table_token"] and obj.get("generative"):
        what = {"table": T("层表走一遍", "one pass over the layer table"),
                "decode": T("解码每个 token", "time per decoded token"),
                "request": T("一次请求 = 提示词 %d 个 token 的 prefill + %d × 解码一步", "one request = prefill of a %d-token prompt + %d × one decode step")
                % (obj["prompt_len"], obj["gen_len"])}[obj["kind"]]
        out.append(T("  目标      %s(层表 objective 字段或 --objective 定;--prompt-len / --gen-len 给 request 的长度)",
                     "  objective     %s (set by the layer table's objective field or --objective; --prompt-len / --gen-len "
                     "give the lengths for request)") % what)
        _ctx = obj["ctx"] if obj["kind"] != "request" else obj["prompt_len"] + obj["gen_len"] // 2
        if o.get("cpu_src"):
            _cs = o["cpu_src"]
            out.append(T("  解码      %s 拍/token = %s(上下文 %d;加速器 %s 拍 + CPU %s 拍,CPU 是板上实测常数:%s)",
                         "  decode        %s cyc/token = %s (context %d; accelerator %s cyc + CPU %s cyc, the CPU part is a constant "
                         "measured on the board: %s)")
                       % ("{:,}".format(o["decode"]), fmt_time(o["decode"]), _ctx, "{:,}".format(o["decode_acc"]),
                          "{:,}".format(o["decode_cpu"]), T(_cs.get("what", ""), _cs.get("what_en", _cs.get("what", "")))))
        else:
            out.append(T("  解码      %s 拍/token = %s(上下文 %d;只有加速器,CPU 每 token 的活没量过,不在内)",
                         "  decode        %s cyc/token = %s (context %d; accelerator only, the CPU work per token was not "
                         "measured and is not included)")
                       % ("{:,}".format(o["decode"]), fmt_time(o["decode"]), _ctx))
        if o.get("prefill_cpu"):
            out.append(T("  首 token  %s 拍 = %s(提示词 %d 个 token 的 prefill;加速器 %s 拍 + CPU %s 拍,"
                         "CPU 是层表 cpu_prefill 的固件循环计数 × 板上量的单价)",
                         "  first token   %s cyc = %s (prefill of a %d-token prompt; accelerator %s cyc + CPU %s cyc, the CPU "
                         "part is the firmware loop counts in the layer table's cpu_prefill × unit costs measured on the board)")
                       % ("{:,}".format(o["prefill"]), fmt_time(o["prefill"]), obj["prompt_len"],
                          "{:,}".format(o["prefill_acc"]), "{:,}".format(o["prefill_cpu"])))
        else:
            out.append(T("  首 token  %s 拍 = %s(提示词 %d 个 token 的 prefill)", "  first token   %s cyc = %s (prefill of a %d-token prompt)")
                       % ("{:,}".format(o["prefill"]), fmt_time(o["prefill"]), obj["prompt_len"]))
        out.append(T("  一次请求  %s(prefill + %d × 解码)", "  request       %s (prefill + %d × decode)") % (fmt_time(o["request"]), obj["gen_len"]))
    return out


def _fmt_area_text(key, f):
    """格式表里「面积」一栏的说明。"""
    a = f.get("area")
    if a is None:
        return T("面积未标定(待另一路数据)", "area not calibrated (waiting for the other branch)")
    if a.get("array_only"):
        return T("乘加阵列 %s LUT / %s FF / %d DSP(共享格式库只编这种格式、t16、OOC,只算阵列;算子还没接)",
                 "MAC array %s LUT / %s FF / %d DSP (shared format library with only this format, t16, OOC, array only; "
                 "not wired into an operator yet)") % ("{:,}".format(a["lut"]), "{:,}".format(a["ff"]), a["dsp"])
    if is_mx_fmt(key) and a.get("lut"):
        return T("比交付的 GEMM/MX 档多 %s LUT / %s FF / %d DSP(mx_shell OOC 之差;编进它的档单独登记)",
                 "%s LUT / %s FF / %d DSP more than the delivered GEMM/MX tier (mx_shell OOC difference; the tier with it is registered separately)") % (
            "{:,}".format(a["lut"]), "{:,}".format(a["ff"]), a["dsp"])
    if is_mx_fmt(key):
        return T("面积含在现有 GEMM/MX 档里(标定)", "area included in the current GEMM/MX tier (calibrated)")
    return T("面积已计", "area priced")


def _fmt_acc_text(plan, key):
    """格式表里补一句:层表量过的、用到这种格式的方案里精度最好的那条(没有精度数据时为空)。"""
    spec = plan.get("spec") or {}
    if not spec or not plan.get("classes"):
        return ""
    ref = float(spec["reference"])
    best = None
    for m in spec.get("measured", []):
        if key not in m["formats"].values() or set(m.get("needs", [])) - HW_CAPS:
            continue
        v = float(m["value"])
        loss = 100.0 * (v - ref) / ref if plan.get("metric", "ppl") == "ppl" else ref - v
        if best is None or loss < best[0]:
            best = (loss, m)
    if best is None:
        return ""
    loss, m = best
    unit = "%" if plan.get("metric", "ppl") == "ppl" else " pp"
    n = sum(1 for c in plan["classes"] if m["formats"][c] == key)
    where = T("全部层", "all layers") if n == len(plan["classes"]) else T("、", ", ").join(
        T(plan["classes"][c].get("label", c), plan["classes"][c].get("label_en", plan["classes"][c].get("label", c)))
        for c in plan["classes"] if m["formats"][c] == key)
    return T(";精度最好 %+.2f%s(%s%s)", "; best accuracy %+.2f%s (%s%s)") % (
        loss, unit, where, "" if m.get("weight_mib") is None else T(",权重 %.1f MiB", ", weights %.1f MiB") % m["weight_mib"])


_LIB_LABEL = {"all": ("全部 9 种", "all 9 formats"), "ocpmx": ("OCP MX 全部 6 种", "all 6 OCP MX formats"),
              "nofp8": ("除 FP8 元素外的 5 种", "the 5 without FP8 elements")}


def mx_lib_lines(model, ub):
    """MX 多格式组合的面积(共享格式库量过的掩码,选定阵列 Tout 上)和装不装得下 ZCU102。命令行报告和 GUI 共用。"""
    lib = precision_registry()["engines"]["mx"].get("fmt_lib")
    if not lib or ub is None or "mx" not in (ub.get("precision") or {}).get("ops", []):
        return []
    tout, tin = ub["tout"], ub["tin"]
    na = lib["non_array"]
    out = [T("  MX 多格式组合的面积(阵列 Tout %d;共享格式库 OOC 的乘加阵列 + 现有 GEMM/MX 的非阵列部分 %s LUT / %s FF / %d DSP / %d BRAM36,"
             "不含按矩阵口径加的缓存;阵列是综合后、没布线的数,非阵列部分假设与 Tout 无关、没量过):",
             "  area of multi-format MX builds (array Tout %d; the shared format library's OOC MAC array + the non-array part of the "
             "current GEMM/MX, %s LUT / %s FF / %d DSP / %d BRAM36, without the matrix-style buffers; the array numbers are "
             "post-synthesis, not routed, and the non-array part is assumed independent of Tout, not measured):")
           % (tout, "{:,}".format(na["lut"]), "{:,}".format(na["ff"]), na["dsp"], na["bram36"])]
    seen = set()
    for pt in sorted(lib["points"], key=lambda q: (len(q["formats"]), q["lut"])):
        key = tuple(sorted(pt["formats"]))
        if key in seen:
            continue
        a = mx_lib_area(pt["formats"], tout)
        if a is None or a["point"] != pt["name"] and tuple(sorted(a["formats"])) != key:
            continue
        seen.add(key)
        bc = budget_check(model, tout, tin, ub.get("buf"), {"area": a})
        out.append(T("    %-44s %7s LUT %6s FF %5d DSP%s  整片 %s",
                     "    %-44s %7s LUT %6s FF %5d DSP%s  whole chip %s")
                   % (T(*_LIB_LABEL[pt["name"].rsplit("_t", 1)[0]]) if pt["name"].rsplit("_t", 1)[0] in _LIB_LABEL
                      else "+".join(fmt_label(x) for x in pt["formats"]), "{:,}".format(a["lut"]), "{:,}".format(a["ff"]), a["dsp"],
                      T("(按 Tout 线性缩放 t16)", " (t16 scaled linearly by Tout)") if a["scaled"] else "",
                      T("装得下", "fits") if bc["ok"] else T("装不下:", "does not fit: ") + T(";", "; ").join(bc["why"])))
    out.append(T("    → 只编 MXINT8 + MXFP4(现在 GEMM/MX 的两种)阵列 %s LUT;编进 FP8 元素的格式,阵列是它的 2.5 倍(只 MXFP8)到 4.4 倍(全部 9 种)。这些格式的延迟没有模型"
                 "(还没接进算子),所以只计价、不参与选型。",
                 "    → only MXINT8 + MXFP4 (the two in today's GEMM/MX) is a %s-LUT array; any FP8-element format makes the array "
                 "2.5x (MXFP8 only) to 4.4x (all 9) larger. These formats have no latency model yet (not wired into an operator), so they are priced, not selected.")
               % "{:,}".format(mx_lib_area(["mxint8", "mxfp4"], tout)["array"]["lut"]))
    return out


def _rec_on_base_rd(r):
    """这条记录用的是不是「这一档本来的读通路」:各算子装载 256 位,平台按 MX 档要求(MX 读口 512 → 平台 512,否则 256)。
    精度 / MX 档的列表只看这一组,一档一行;读通路的取舍另有一段(rd_section_lines)。"""
    want = 512 if (r.get("tier") is not None and int(r["tier"].get("rd_dw") or 256) == 512) else 256
    return rd_key(r.get("rd"), r["tout"]) == (want, 0, 256)


def rd_section_lines(model, ub):
    """「五、平台读通路」:选定的阵列 / 精度 / MX 档上,64 / 128 / 256 / 512 位平台和各种装载宽度的目标值、面积、提示。"""
    if ub is None or not ub.get("recs"):
        return []
    reg = platform_registry()
    tout = ub["tout"]
    rs = [r for r in ub["recs"] if r["tout"] == tout and r["tin"] == ub["tin"] and r["cand"] is ub["cand"]
          and ((r["tier"] is None and ub["mx_tier"] is None)
               or (r["tier"] is not None and ub["mx_tier"] is not None
                   and (r["tier"].get("rows"), r["tier"].get("dat_log2"), r["tier"].get("wt_log2"))
                   == (ub["mx_tier"].get("rows"), ub["mx_tier"].get("dat_log2"), ub["mx_tier"].get("wt_log2"))))
          and r["buf"] == (ub.get("buf") or r["buf"])]
    out = [T("--- 五、平台读通路(64 / 128 / 256 位一个 HP 口,512 位两个)---", "--- 5. platform read path (64 / 128 / 256 bits on one HP port, 512 on two) ---")]
    out.append(T("  有效位宽 = min(平台, 算子一拍要的位数);GEMM 一拍要 16·Tout 位(一拍两行时 ×2),卷积 256 位,MX 看读口档。"
                 "平台比算子口窄(64 / 128)时那一层按窄路算,比口的一半还窄会挂死(不可选)。"
                 "各种位宽里取够用的最窄的:比全体最好的慢不到 %d%% 就算一样快;时序风险只提示。",
                 "  effective width = min(platform, bits the operator takes per beat); GEMM takes 16·Tout bits (×2 with two rows "
                 "per beat), conv 256, MX per its read-port tier. A platform narrower than an operator's port (64 / 128) costs that layer "
                 "the narrow path; narrower than half the port hangs (not selectable). The narrowest width within %d%% of the best wins; "
                 "timing risk is only flagged.") % int(reg["min_gain"]["value"] * 100))
    best = {}
    for r in rs:
        k = rd_key(r["rd"], tout)
        if k not in best or r["obj"]["value"] < best[k]["obj"]["value"]:
            best[k] = r
    for k in sorted(best):
        r = best[k]
        st = (T("可选", "selectable") if r["selectable"] else T("要等 RTL", "waits for RTL") if r.get("sel_all")
              else T("不可选(会挂死)", "not selectable (hangs)") if not rd_narrow_legal(model, r["tout"], r["rd"])[0]
              else T("不可选(预算 / 面积)", "not selectable (budget / area)"))
        if r.get("rd_notes"):
            st += T(";", "; ") + T(";", "; ").join(r["rd_notes"])
        mark = "→ " if k == rd_key(ub.get("rd"), tout) else "  "
        out.append(T("  %s%-46s 目标值 %-10s C_LUTeq %-12s %s", "  %s%-46s objective %-10s C_LUTeq %-12s %s") % (
            mark, rd_label(r["rd"], tout), fmt_time(r["obj"]["value"]),
            "-" if r["luteq"] is None else "{:,}".format(int(r["luteq"])), st))
    #   不管本树建不建得出来时 DSE 会选什么(加宽装载的 RTL 并进来、platform_rd.json 的 in_tree 改成 true 以后就选它)
    ba = ub.get("rd_best_all")
    if ba is not None and ba is not ub.get("best_rec"):
        g = 1 - ba["obj"]["value"] / ub["obj"]["value"]
        out.append(T("  全部可选项(含本树还建不出来 / 缺省不选的)里 DSE 会选:%d×%d、%s%s,目标值 %s(快 %.1f%%);"
                     "缺的是:%s。models/platform_rd.json 的 in_tree / default_pick 改成 true 以后自动选它;要现在就导出,用 --fixed-hw 钉住。",
                     "  over all options (including ones this tree cannot build yet or does not pick by default) the DSE would pick: "
                     "%d×%d, %s%s, objective %s (%.1f%% faster); missing: %s. Once in_tree / default_pick are set in "
                     "models/platform_rd.json it is picked automatically; pin it with --fixed-hw to export it now.")
                   % (ba["tin"], ba["tout"], rd_label(ba["rd"], ba["tout"]),
                      "" if ba["tier"] is None else T("、", ", ") + mx_tier_label(ba["tier"]),
                      fmt_time(ba["obj"]["value"]), 100 * g, rd_branch_text(model, ba["rd"], ba["tout"])))
    return out


def precision_section_lines(model, ub):
    """「四、数值精度与 MX 档位」:搜索空间、容许值、被排除的格式 / 方案及原因、各方案和 MX 档的目标值、为什么不选更大的阵列。
    命令行报告和 GUI 共用。"""
    if ub is None or "precision" not in ub:
        return []
    plan, obj, recs = ub["precision"], ub["objective"], ub["recs"]
    out = [T("--- 四、数值精度与 MX 档位 ---", "--- 4. numeric precision and MX tiers ---")]
    reg = precision_registry()["formats"]
    out.append(T("  各算子 RTL 能执行的格式(gui/ops_builtin.json 的 formats 按四个角色对出来)"
                 "与能不能用(要(算子, 格式)有延迟 / 成本模型、面积和固定开销量过):",
                 "  formats each operator's RTL can execute (matched on the four roles of the formats in gui/ops_builtin.json) "
                 "and whether they are usable (needs a latency / cost model for (operator, format), and measured area and fixed overhead):"))
    for op in plan["ops"]:
        fl = op_formats().get(op, [])
        ok = [f for f in fl if format_support(op, f)[0]]
        no = [f for f in fl if f not in ok]
        out.append(T("    %-10s 可用 %s;不支持 %s", "    %-10s usable %s; unsupported %s")
                   % (op, T("、", ", ").join(fmt_label(f) for f in ok) or "-", T("、", ", ").join(fmt_label(f) for f in no) or "-"))
    #   各算子能执行的格式,再加上层表量过精度、但 RTL 里还没有的(「RTL 没有」那一栏标出来)
    measured_fmts = [[f for m in plan.get("spec", {}).get("measured", []) for f in m["formats"].values() if f in reg]]
    for k in _ordered_union([op_formats().get(op, []) for op in plan["ops"]] + measured_fmts):
        f = reg[k]
        sc = f.get("scale", {})
        sdesc = ({"block": T("每 %d 个元素一个 %d 位缩放", "one scale per %d elements, %d bits") % (sc.get("block", 0), sc.get("bits", 0)),
                  "row": T("每通道一个 %d 位缩放", "one %d-bit scale per channel") % sc.get("bits", 0),
                  "tensor": T("整个张量一个 %d 位缩放", "one %d-bit scale per tensor") % sc.get("bits", 0),
                  "none": T("无缩放", "no scale")}.get(sc.get("per", "none"), sc.get("per", "?")))
        out.append(T("    %-16s %2d bit,%s;RTL %s;%s;%s", "    %-16s %2d bit, %s; RTL %s; %s; %s") % (
            fmt_label(k), f["elem_bits"], sdesc, T("有", "yes") if f["rtl_ok"] else T("没有", "no"),
            T("上过板", "board-verified") if f.get("board") else T("没上过板", "not on the board"),
            _fmt_area_text(k, f)) + _fmt_acc_text(plan, k))
    if plan["has_data"]:
        unit = "%" if plan.get("metric") == "ppl" else " pp"
        out.append(T("  容许损失:困惑度相对上升 ≤ %.2f%%(--ppl-tol),top-1 下降 ≤ %.2f pp(--top1-tol);精度数据出处 %s",
                     "  tolerance: perplexity rise ≤ %.2f%% (--ppl-tol), top-1 drop ≤ %.2f pp (--top1-tol); accuracy data from %s")
                   % (plan["tol"]["ppl"], plan["tol"]["top1"],
                      T(plan["spec"].get("source", "?"), plan["spec"].get("source_en") or plan["spec"].get("source", "?"))))
        out.append(T("  层类别:", "  layer classes: ") + T("、", ", ").join(
            "%s = %s" % (c, T(d.get("label", c), d.get("label_en", d.get("label", c)))) for c, d in plan["classes"].items()))
        out.append(T("  参与搜索的方案(在选定阵列上的目标值):", "  candidates (objective on the chosen array):"))
        for cand in plan["cands"]:
            rs = [r for r in recs if r["cand"] is cand and r["tout"] == ub["tout"] and r["tin"] == ub["tin"] and r["selectable"]
                  and _rec_on_base_rd(r)]
            if not rs:
                out.append("    %-40s %s" % (_assign_text(plan, cand["assign"])[:40], T("(没有可选的硬件档)", "(no selectable hardware tier)")))
                continue
            r = min(rs, key=lambda r: r["obj"]["value"])
            if "decode" not in r["obj"] or not obj.get("generative"):     # CNN / 编码器:只有「层表走一遍」
                out.append(T("    %s:精度 %+.2f%s;一次推理 %s", "    %s: accuracy %+.2f%s; one inference %s")
                           % (_assign_text(plan, cand["assign"]), cand["loss"], unit, fmt_time(r["obj"]["table"])))
                continue
            out.append(T("    %s:精度 %+.2f%s%s;解码 %s/token,首 token %s,一次请求 %s",
                         "    %s: accuracy %+.2f%s%s; decode %s/token, first token %s, request %s")
                       % (_assign_text(plan, cand["assign"]), cand["loss"], unit,
                          "" if cand.get("weight_mib") is None else T(",权重 %.1f MiB", ", weights %.1f MiB") % cand["weight_mib"],
                          fmt_time(r["obj"]["decode"]), fmt_time(r["obj"]["prefill"]), fmt_time(r["obj"]["request"])))
    out.append(T("  被排除的:", "  excluded:"))
    #   原因的文字按现在的语言重算一遍(GUI 切语言时 ub 是先算好的)
    _ex = precision_plan(model, plan["tol"])["excluded"]
    if not _ex:
        out.append(T("    -(各算子声明的格式都能用)", "    - (every format the operators declare is usable)"))
    for what, why in _ex:
        out.append(T("    %s:%s", "    %s: %s") % (T("、", ", ").join(fmt_label(w) if w in reg else w for w in what) if what else "-", why))
    # MX 档位(选定阵列 Tout 上)
    mxr = [r for r in recs if r["tier"] is not None and r["tout"] == ub["tout"] and r["tin"] == ub["tin"]
           and r["cand"] is ub["cand"] and _rec_on_base_rd(r)]
    if mxr and obj["table_token"]:
        out.append(T("  MX 档位(阵列 Tout %d、上面选中的精度;权重缓存装得下一行就不影响延迟,下面每个数据缓存只列最小的权重缓存):",
                     "  MX tiers (array Tout %d, the precision chosen above; the weight buffer does not change latency once it "
                     "holds one row, so only the smallest weight buffer per data buffer is listed):") % ub["tout"])
        seen = set()
        for r in sorted(mxr, key=lambda r: (r["tier"].get("dat_log2") or 0, r["tier"].get("wt_log2") or 0)):
            k = r["tier"].get("dat_log2")
            if k in seen:
                continue
            seen.add(k)
            ta = r["tier"].get("area")
            if r["tier"].get("calibrated"):
                st = T("面积已标定", "area calibrated")
            elif ta:
                st = T("面积估 %s LUT / %d DSP / %g BRAM36(格式库阵列 + GEMM/MX 非阵列 + 缓存),RTL 没接进算子,不参与选型",
                       "area est. %s LUT / %d DSP / %g BRAM36 (library array + GEMM/MX non-array + buffers); no operator RTL, not selectable") % (
                    "{:,}".format(ta["lut"]), ta["dsp"], ta["bram36"])
            else:
                st = T("面积未标定(待 mx-all 数据),不参与选型", "area not calibrated (waiting for mx-all), not selectable")
            if not obj.get("generative"):     # 编码器:没有解码这回事,只有一次推理
                out.append(T("    %-46s 一次推理 %-10s %s", "    %-46s one inference %-10s %s")
                           % (mx_tier_label(r["tier"]), fmt_time(r["obj"]["table"]), st))
                continue
            out.append(T("    %-46s 解码 %-10s 首 token %-10s 一次请求 %-10s %s", "    %-46s decode %-10s first token %-10s request %-10s %s")
                       % (mx_tier_label(r["tier"]), fmt_time(r["obj"]["decode"]), fmt_time(r["obj"]["prefill"]),
                          fmt_time(r["obj"]["request"]), st))
        out.append(T("  → 一次推理是整段序列一起过:数据缓存装得下几个 token 的激活,一遍权重就给几个 token 用,所以行数多的档快。",
                     "  → one inference passes the whole sequence: the data buffer holds several tokens' activations and one "
                     "weight pass serves them all, so tiers with more rows are faster.")
                   if not obj.get("generative") else T("  → 解码一步只有一个 token,每个 token 都要把全部权重读一遍,MX 权重流每拍一拍 %d 位:受带宽限制,与 MX 档位无关。"
                     "prefill 时缓存装得下多个 token 的激活,一遍权重给多个 token 用,首 token 才随档位变快。",
                     "  → a decode step has one token and reads all weights once; the MX weight stream takes one %d-bit beat per "
                     "cycle, so decode is bandwidth-bound and does not depend on the MX tier. In prefill the data buffer holds "
                     "several tokens' activations and one weight pass serves them all, so only the first token gets faster with the tier.")
                   % precision_registry()["engines"]["mx"]["bus_bits"])
    # 若首 token 也算进目标
    if obj["table_token"] and obj.get("generative") and obj["kind"] != "request":
        hw = [r for r in recs if (r["budget"]["ok"] or (r["tier"] is not None and mx_area(r["tier"]) is None))
              and not r["over_tier"] and _formats_area_ok(r["cand"]["assign"]) and _rec_on_base_rd(r)]
        if hw:
            m = min(r["obj"]["request"] for r in hw)
            near = [r for r in hw if r["obj"]["request"] <= m * 1.005]      # 0.5% 以内算一样快:面积没量过,取缓存小的
            rq = min(near, key=lambda r: (r["luteq"] or float("inf"), (r["tier"] or {}).get("dat_log2") or 0,
                                          (r["tier"] or {}).get("wt_log2") or 0, r["obj"]["request"]))
            if rq["selectable"]:
                tag = ""
            elif rq["tier"] is not None and (rq["tier"].get("area") or {}).get("estimate"):
                tag = T("(★这一档的面积是按共享格式库估的,RTL 还没接进算子,不参与选型)",
                        " (★this tier's area is estimated from the shared format library; no operator RTL yet, not selectable)")
            else:
                tag = T("(★这一档面积未标定,等 mx-all 数据后才能确认装得下)", " (★this tier's area is not calibrated; it fits only once the mx-all data confirm it)")
            out.append(T("  若首 token 也计入目标(--objective request,提示词 %d、生成 %d 个 token):选 阵列 %d×%d、%s、%s,一次请求 %s(现在的选择是 %s)%s",
                         "  if the first token counts too (--objective request, prompt %d, %d generated tokens): pick array %d×%d, %s, %s, "
                         "request %s (the current choice gives %s)%s")
                       % (obj["prompt_len"], obj["gen_len"], rq["tin"], rq["tout"], _assign_text(plan, rq["cand"]["assign"]),
                          mx_tier_label(rq["tier"]) if rq["tier"] else T("不用 MX", "no MX"), fmt_time(rq["obj"]["request"]),
                          fmt_time(ub["obj"]["request"]), tag))
    # 为什么不选更大的阵列
    big = [r for r in recs if r["over_tier"] and r["cand"] is ub["cand"]]
    if big and obj["table_token"]:
        r = min(big, key=lambda r: r["obj"]["value"])
        _k = "decode" if obj.get("generative") else "table"
        gain = 100.0 * (ub["obj"][_k] - r["obj"][_k]) / max(1, ub["obj"][_k])
        _over = T("超预算(", "over budget (") + T(";", "; ").join(r["budget"]["why"]) + T(")", ")")
        _qty = (T("解码每 token ", "decode") if obj.get("generative") else T("一次推理", "one inference"))
        _args = (r["tin"], r["tout"], _over, _qty, abs(gain), fmt_time(ub["obj"][_k]), fmt_time(r["obj"][_k]))
        if 0 <= gain < 10:
            out.append(T("  为什么不选 %d×%d:%s;而且就算装得下,%s也只快 %.1f%%(%s → %s)—— 受权重带宽限制,阵列再大也读不快权重。",
                         "  why not %d×%d: %s; and even if it fit, %s would be only %.1f%% faster (%s → %s) -- it is bound by the "
                         "weight bandwidth, a bigger array does not read weights faster.") % _args)
        elif gain >= 10:
            out.append(T("  为什么不选 %d×%d:%s(装得下的话%s会快 %.1f%%,%s → %s)。",
                         "  why not %d×%d: %s (if it fit, %s would be %.1f%% faster, %s → %s).") % _args)
        else:
            out.append(T("  为什么不选 %d×%d:%s;而且就算装得下,按这里的估计%s反而慢 %.1f%%(%s → %s)。",
                         "  why not %d×%d: %s; and even if it fit, by this estimate %s would be %.1f%% slower (%s → %s).") % _args)
    out.append(T("  ⚠ generate / build 导出的工程仍是交付的 FP16 配方(MX 的构建配方 fpga/zcu102_psddr/build_llm_mx_pso.tcl 还没接进导出器)。",
                 "  ⚠ generate / build still export the delivered FP16 recipe (the MX build recipe fpga/zcu102_psddr/build_llm_mx_pso.tcl "
                 "is not wired into the exporter yet).") if ub.get("mx_tier") is not None else "")
    out += mx_lib_lines(model, ub)
    return [x for x in out if x]


def _layer_kind(L, c):
    """一层按哪个算子算的(层表里的 type 被归到别的算子时取归到的那个)。"""
    return c.get("kind", L.get("type", "?"))


def _report_conclusion(model, ub):
    """报告最前面的结论:照它建出来的那套硬件、一次推理多久、时间花在哪。细节和依据都在后面各段。"""
    #   报告最前面的结论:选了什么硬件、一次推理多久、时间花在哪类层、最慢的几层、权重放不放得下。
    #     选定硬件下逐层的明细在 _report_under_unified。
    #   scripts/quickstart.py 认这一行开头的「结论」(英文 "Conclusion")来摘这一段,改字样要一起改。
    print(T("结论(细节和依据在下面各段):", "Conclusion (details and evidence in the sections below):"))
    if ub is None:
        print(T(f"  没有任何一档装得进 {BOARD} 的 LUT 预算。", f"  no tier fits the {BOARD} LUT budget."))
        print("=" * 78)
        return
    lut, _prec, cal = soc_lut_cost(model, ub["tout"], ub["tin"], mx=ub.get("mx_tier"))
    tot = max(1, ub["total"])
    if ub.get("fixed"):
        why_zh = "按 --fixed-hw 给定" + ("" if ub.get("fits", True) else f";★超出 {BOARD} 的预算,建不出来")
        why_en = "as given by --fixed-hw" + ("" if ub.get("fits", True) else f"; ★over the {BOARD} budget, cannot be built")
    else:
        why_zh, why_en = f"整网同一套、{BOARD} 预算内最快的一档", f"one configuration for the whole network, the fastest tier within the {BOARD} budget"
        if ub.get("obj_kind", "table") != "table":
            why_zh, why_en = why_zh + "(按目标函数,见「目标」)", why_en + " (by the objective, see below)"
    print(T(f"  硬件      阵列 Tin×Tout = {ub['tin']}×{ub['tout']}(Tout={ub['tout']} Tin={ub['tin']};{why_zh};估 LUT {lut:,} = {100*lut/ZCU102_LUT:.0f}%)",
            f"  hardware      array Tin×Tout = {ub['tin']}×{ub['tout']} (Tout={ub['tout']} Tin={ub['tin']}; {why_en}; "
            f"estimated LUT {lut:,} = {100*lut/ZCU102_LUT:.0f}%)"))
    ceq = soc_luteq_cost(model, ub["tout"], ub["tin"], buf=ub.get("buf"), mx=ub.get("mx_tier"))
    if ceq is not None:        # 只有 OOC 实测过的档才出这一行(见 CAL_ACC_RES)
        c, r = ceq
        print(T(f"  成本      C_LUTeq ≈ {c:,.0f}(LUT {r['lut']:,} + 0.5×FF {r['ff']:,} + 521.5×DSP {r['dsp']:,} + 586×BRAM36 {r['bram36']:g})",
                f"  cost          C_LUTeq ≈ {c:,.0f} (LUT {r['lut']:,} + 0.5×FF {r['ff']:,} + 521.5×DSP {r['dsp']:,} + 586×BRAM36 {r['bram36']:g})"))
        #   这一行按今天的 256 位读通路算;选的读通路更宽时「五」里选中那一行的 C_LUTeq 更大,这里一并写出,免得两处看着对不上
        _full = (ub.get("best_rec") or {}).get("luteq")
        if _full is not None and abs(_full - c) >= 1:
            print(T(f"            (上面不含选定的读通路;连同它是 C_LUTeq ≈ {_full:,.0f},即「五」里选中的那一行)",
                    f"                (the line above excludes the chosen read path; with it C_LUTeq ≈ {_full:,.0f}, the row "
                    f"picked in section 5)"))
    human = fmt_time(ub["total"])
    print(T(f"  一次推理  {ub['total']:,} 拍 = {human}(层表走一遍;{SOC_FREQ_HZ/1e6:.0f} MHz;估算,口径和误差见 docs/DSE-逐算子标定.md)",
            f"  inference     {ub['total']:,} cyc = {human} (one pass over the layer table; {SOC_FREQ_HZ/1e6:.0f} MHz; "
            f"an estimate; method and error in docs/DSE-逐算子标定.md (Chinese, English summary at the top))"))
    #   带 token 的层表(transformer)「走一遍」是整段序列一起过,不是解码一个 token:qwen05b / gpt2_small 的层表是 token=64,
    #     报告印 1.38 s,而板上按 token 报 0.404 s。结论里写明这两个数不是一回事。
    toks = sorted({int(L["token"]) for L, _ in ub["layers"] if isinstance(L.get("token"), int) and L["token"] > 1})
    if toks:
        tk = "/".join(str(t) for t in toks)
        if is_generative(model):
            print(T(f"  口径      层表里 token = {tk}:上面是这么长一段序列整段过一遍的时间(语言模型的 prefill),"
                    f"不是自回归解码每个 token 的时间",
                    f"  what it is    the layer table has token = {tk}: the time above is one pass over a sequence of that length "
                    f"(the prefill of a language model), not the time per decoded token"))
        else:
            print(T(f"  口径      层表里 token = {tk}:上面是这么长一段序列整段过一遍的时间,也就是编码器的一次推理"
                    f"(层表里没有只对最后一个 token 算的输出层,按编码器报,不印解码 / 首 token)",
                    f"  what it is    the layer table has token = {tk}: the time above is one pass over a sequence of that length, "
                    f"i.e. one inference of an encoder (the table has no output layer run for the last token only, so it is "
                    f"reported as an encoder: no decode / first-token lines)"))
    meas = None if ub.get("fixed") else measured_for(model)      # 实测对应的是交付的那一档;--fixed-hw 时不印,免得对错档
    if meas:
        print(T(f"  板上实测  {fmt_measured(meas)}({meas['config']};{meas['note']};出处 {meas['src']})",
                f"  measured      {fmt_measured(meas)} on the board ({meas['config']}; {meas['note_en']}; source {meas['src']}{' (Chinese)' if any(ord(c) > 0x2e7f for c in meas['src']) else ''})"))
        _plan, _cand = ub.get("precision") or {}, ub.get("cand") or {}
        _fm = set((_cand.get("assign") or {}).values()) or {_plan.get("base")}
        if measured_differs(meas, ub["tin"], ub["tout"], _fm):
            _chosen = _assign_text(_plan, _cand.get("assign")) if _plan else ""
            print(T(f"            ⚠ 实测的那颗 bit 和上面选的不是同一档(实测:{meas['config']};选的:{ub['tin']}×{ub['tout']}、{_chosen}),"
                    f"两个数不能直接比",
                    f"                ⚠ the measured bit is not the configuration chosen above (measured: {meas['config']}; "
                    f"chosen: {ub['tin']}×{ub['tout']}, {_chosen}): the two numbers are not directly comparable"))
        if toks and "tok" in meas["unit"]:
            print(T("            ⚠ 实测是解码每个 token 的时间,和上面「整段过一遍」不是同一个量,不能直接相除",
                    "                ⚠ the measurement is per decoded token; it is not the same quantity as the whole-sequence pass above"))
    for _ln in precision_lines(model, ub):
        print(_ln)
    #   时间花在哪 / 最慢的层 / 受限于:按目标那种看法算(目标是解码时看解码一步的逐层)
    _rows = ub.get("obj_layers") or ub["layers"]
    if _rows is not ub["layers"]:
        tot = max(1, sum(c["latency"] for _, c in _rows))
        if ub.get("obj_kind", "table") != "table":
            print(T("  (下面三行按解码一步的逐层算)", "  (the next three lines are per layer of one decode step)"))
    by = {}
    for L, c in _rows:
        k = _layer_kind(L, c)
        by[k] = by.get(k, 0) + c["latency"]
    kinds = sorted(by.items(), key=lambda kv: -kv[1])
    _sep = T("、", ", ")
    print(T("  时间花在  ", "  time spent    ") + _sep.join("%s %.0f%%" % (k, 100.0 * v / tot) for k, v in kinds[:5])
          + (T("、其余 %.0f%%", ", rest %.0f%%") % (100.0 * sum(v for _, v in kinds[5:]) / tot) if len(kinds) > 5 else ""))
    slow = sorted(enumerate(_rows), key=lambda t: -t[1][1]["latency"])[:3]
    print(T("  最慢的层  ", "  slowest       ") + _sep.join("[%d] %s %.1f%%" % (i, L.get("name", L.get("type", "?")), 100.0 * c["latency"] / tot)
                                                          for i, (L, c) in slow))
    n_dma = sum(1 for _, c in _rows if c.get("bound") == "dma")
    print(T(f"  受限于    {len(_rows) - n_dma} 层是算力(阵列再大才快)、{n_dma} 层是搬运(阵列再大也不快)",
            f"  limited by    compute in {len(_rows) - n_dma} layers (a bigger array helps), data movement in "
            f"{n_dma} layers (a bigger array does not help)"))
    wt, _ = weight_bytes_lower(model)
    if weights_fit_zcu102(model):
        print(T("  权重      放得下(下界 %.1f MiB / 窗口 %d MiB)", "  weights       fit (lower bound %.1f MiB / window %d MiB)")
              % (wt / 1048576.0, WT_WINDOW_BYTES // 1048576))
    else:
        print(T("  权重      ★★放不下(下界 %s MiB / 窗口 %d MiB)—— 上面的延迟做不到,见第三段",
                "  weights       ★★do NOT fit (lower bound %s MiB / window %d MiB) -- the latency above is not achievable, "
                "see section 3")
              % ("{:,.0f}".format(wt / 1048576.0), WT_WINDOW_BYTES // 1048576))
    unmod = sum(1 for _, c in ub["layers"] if not c.get("modeled", True))
    if unmod:
        print(T(f"  ★注意    {unmod} 层没有建过模(套的是通用式),这些层和总数都不可信,见下面的汇总",
                f"  ★note         {unmod} layers are not modeled (generic formula); they and the totals are not trustworthy, "
                f"see the summary below"))
    print("=" * 78)


def _report_under_unified(ub, brief):
    """选定的那套硬件下,每一层一行:多少拍、占多少、受限于什么。brief 时只列最慢的 8 层。"""
    if ub is None:
        return
    tot = max(1, ub["total"])
    rows = list(enumerate(ub["layers"]))
    print("")
    print(T(f"--- 二、选定硬件(阵列 Tin×Tout = {ub['tin']}×{ub['tout']})下逐层:多少拍、占整网多少 ---",
            f"--- 2. per layer on the chosen hardware (array Tin×Tout = {ub['tin']}×{ub['tout']}): cycles and share of the network ---"))
    show = sorted(rows, key=lambda t: -t[1][1]["latency"])[:8] if brief else rows
    print("    %4s  %-22s %-12s %14s %7s  %s" % (T("层", "#"), T("名字", "name"), T("算子", "operator"), T("拍", "cycles"),
                                               T("占比", "share"), T("受限于", "limited by")))
    for i, (L, c) in show:
        print("    %4d  %-22s %-12s %14s %6.1f%%  %s" % (
            i, str(L.get("name", L.get("type", "?")))[:22], str(_layer_kind(L, c))[:12], "{:,}".format(c["latency"]),
            100.0 * c["latency"] / tot, T("搬运", "data movement") if c.get("bound") == "dma" else T("算力", "compute")))
    if brief and len(rows) > len(show):
        rest = tot - sum(c["latency"] for _, (_, c) in show)
        print(T(f"    (--brief:只列最慢的 {len(show)} 层;其余 {len(rows) - len(show)} 层合计 {100.0 * rest / tot:.1f}%。去掉 --brief 每层一行全列)",
                f"    (--brief: only the {len(show)} slowest layers; the other {len(rows) - len(show)} layers add up to "
                f"{100.0 * rest / tot:.1f}%. Drop --brief for one line per layer)"))


def _report_unified_hw(model, per_layer, ub):
    """整网用同一套硬件时的结论:各档 LUT 估算表 + ZCU102 预算内的最优阵列。"""
    # 整网统一硬件(不是逐层换硬件,现实中阵列固定)——给一个"全层同配"的最优
    #   Phase-1 预算过滤:只在【能上 ZCU102】的 Tout 里选(fits_zcu102);否则最大阵列总是胜出。
    print(T(f"\n--- 一、各档阵列装不装得下({BOARD} 的预算;整网用同一套硬件)---",
            f"\n--- 1. which array tiers fit (the {BOARD} budget; one hardware configuration for the whole network) ---"))
    prec = model_precision(model)
    tlist = tout_choices(model)
    fit_touts = [t for t in tlist if fits_zcu102(model, t)]
    over_touts = [t for t in tlist if not fits_zcu102(model, t)]
    n_cal = 0
    #   每一档标明成本是「按真 bit 标定过」还是「未标定的估算」;档位按预算自动枚举,列到第一档放不下的为止,每行带 DSP。
    for t in tlist:
        lut, _prec, cal = soc_lut_cost(model, t)
        dsp = soc_dsp_cost(model, t)
        n_cal += 1 if cal else 0
        tag = T("✓装得下", "✓fits") if fits_zcu102(model, t) else T("✗超预算", "✗over budget")
        src = T("按真 bit 标定过", "calibrated on a real bit") if cal else T("未标定的估算", "estimate, not calibrated")
        print(T(f"    Tout={t:>2}(Tin={t:<2}) [{prec}]: 估 LUT≈{lut:,}/{ZCU102_LUT:,}"
                f" ({100*lut/ZCU102_LUT:.0f}%)  DSP≈{dsp:,}/{ZCU102_DSP:,} {tag}  [{src}]",
                f"    Tout={t:>2} (Tin={t:<2}) [{prec}]: est. LUT≈{lut:,}/{ZCU102_LUT:,}"
                f" ({100*lut/ZCU102_LUT:.0f}%)  DSP≈{dsp:,}/{ZCU102_DSP:,} {tag}  [{src}]"))
    if CALIB_ON and 0 < n_cal < len(tlist):
        #   一张表里混两套成本模型,不标出来会被读成"硬件代价"。标定只覆盖实测过的那几颗 bit
        #     的档位(int8 Tout32 / fp16 Tout16),其余是旧式 —— 见 docs/DSE-逐算子标定.md §5.2。
        print(T("    ★本表混了两套成本模型:标【按真 bit 标定过】的那几行对得上真 bit 实测的 LUT(误差 ≤0.6%),",
                "    ★this table mixes two cost models: rows marked [calibrated on a real bit] match the LUTs measured on "
                "real bitstreams (error ≤0.6%),"))
        print(T("      标【未标定的估算】的没有 —— 行与行的差值里有一部分是换模型,不全是硬件代价。",
                "      rows marked [estimate, not calibrated] do not -- part of the difference between rows comes from "
                "switching models, not only from hardware cost."))
    #   DRAM_DW 和 buf 不在这里搜,它们是平台常量:
    #     · DRAM_DW 是顶层参数(`fpga/*/fpga_rtl/zcu102_top_*.v`:`ifdef TS_WIDE -> localparam DW = 256`),
    #       交付的构建脚本全都设 TS_WIDE,所以每颗交付 bit 都是 256;没有构建脚本能选别的宽度。
    #     · buf:INT8 卷积在 unified_best 里按 BRAM 计价搜;dse_to_build 把选中的那一档写进导出的宏
    #       (WT_BUF_LOG2_OVR,dse_to_build.pick_buffer),这一行就是「照 generate 建出来的那套配置」的估计。
    if ub is None:
        print(T(f"  ★没有任何一档装得进 {BOARD} 的 LUT 预算 —— 这个模型在这块板上没有可用的统一配置。",
                f"  ★no tier fits the {BOARD} LUT budget -- this model has no usable single configuration on this board."))
        return
    t, to, ti, bk, dw = ub["total"], ub["tout"], ub["tin"], ub["buf_kb"], ub["dram_dw"]
    lut, _prec, cal_u = soc_lut_cost(model, to, ti, mx=ub.get("mx_tier"))
    #   scripts/quickstart.py 按「ZCU102 最优」(英文 "ZCU102 best")取这一行。
    _src_u = T("按真 bit 标定过", "calibrated on a real bit") if cal_u else T("未标定的估算", "estimate, not calibrated")
    print(T(f"  ★{BOARD} 最优: 阵列 Tin×Tout = {ti}×{to}(Tout={to} Tin={ti})"
            f" → {t:,} 拍({fmt_time(t)}) | 估 LUT≈{lut:,}"
            f" ({100*lut/ZCU102_LUT:.0f}%) [{_src_u}]",
            f"  ★{BOARD} best: array Tin×Tout = {ti}×{to} (Tout={to} Tin={ti})"
            f" → {t:,} cyc ({fmt_time(t)}) | est. LUT≈{lut:,}"
            f" ({100*lut/ZCU102_LUT:.0f}%) [{_src_u}]"))
    #   读通路不是今天的 256 位平台时另起一行(上面那行的 LUT 不含它;「ZCU102 最优」那一行的字样 quickstart 要取,不动)
    _rd = ub.get("rd")
    if _rd is not None and rd_key(_rd, to) != rd_key(RD_DEFAULT, to):
        _ra, _est = rd_extra_area(_rd, ub.get("mx_tier"), to)
        _tree = rd_in_tree(model, _rd, to)
        print(T("       %s(%s %s LUT%s;各种读通路的比较见「五、平台读通路」)%s",
                "       %s (%s %s LUT%s; all read paths compared in section 5)%s")
              % (rd_label(_rd, to), T("再加", "plus") if _ra["lut"] >= 0 else T("省", "saves"),
                 "{:,}".format(abs(int(_ra["lut"]))), T(",估的", ", estimated") if _est else "",
                 "" if _tree else T("。本树的 RTL 还建不出来(%s):导出时宏照写,RTL 并进来以前不起作用",
                                    ". This tree's RTL cannot build it yet (%s): export writes the macros, which take effect "
                                    "once that RTL is merged") % rd_branch_text(model, _rd, to)))
    #   DRAM_DW 是平台常量(顶层 `ifdef TS_WIDE -> DW=256`,15 个交付 tcl 全设 TS_WIDE),不印成推荐值。
    #   buf:INT8 卷积按 BRAM 计价后参与搜索(延迟最小,一样时取 C_LUTeq 小的),选中的那一档由 dse_to_build 写进导出工程的宏;
    #     矩阵引擎的缓存固定(s_WT_BUF_LOG2BITS=17),不影响延迟,不搜。
    print(T(f"       搜的维度:Tout / Tin / 复用方案 / 片上缓存(INT8 卷积,按 BRAM 计价)/ 权重精度与 MX 档(有精度数据的 transformer,见「四」)。"
            f"DRAM_DW={dw} 是平台常量(交付的 bit 都把 DDR 数据通路建成 256 位,即 build 脚本里的 TS_WIDE 宏);"
            f"上表逐档那几行不含 MX 算子的面积,这一行含。",
            f"       Searched: Tout / Tin / reuse scheme / on-chip buffer (INT8 convolution, priced in BRAM) / weight precision "
            f"and MX tier (transformers with accuracy data, see section 4). "
            f"DRAM_DW={dw} is a platform constant (every shipped bit has a 256-bit DDR data path, the TS_WIDE macro in the "
            f"build scripts); the per-tier rows above exclude the MX operator's area, this line includes it."))
    if ti != to:
        #   Tin≠Tout 时点出来:上面那张按档位列的表是 Tin=Tout 的,别拿它去读这一行的面积。
        print(T(f"       ⚠ 选中的是 base_Tin={ti} ≠ Tout={to} —— 上表逐档那几行都是 Tin=Tout,"
                f"这一行的 LUT 已按 Tin={ti} 单独定价。",
                f"       ⚠ the choice is base_Tin={ti} ≠ Tout={to} -- the per-tier rows above all assume Tin=Tout; "
                f"this line's LUT is priced separately for Tin={ti}."))
    if over_touts:
        print(T(f"  (Tout={over_touts} 超 {BOARD} LUT 预算,已排除)", f"  (Tout={over_touts} exceed the {BOARD} LUT budget, excluded)"))


def _report_weight_budget(model):
    """第二条预算:权重放不放得进 SoC 能寻到的那 1 GiB 窗口。"""
    #   第二条预算:上面那一行只过了 LUT / DSP。权重放不下的话,那个延迟数做不到。
    _wt, _whead = weight_bytes_lower(model)
    _MB = 1 << 20
    _pct = 100.0 * _wt / WT_WINDOW_BYTES
    #   小模型(ResNet-20 真是 0.26 MiB)印成 "0 MiB" 会像个 bug -> <10MiB 给一位小数。
    #   别用 "%,.0f":那是 format-spec 的写法,%-格式化不认逗号(实测 ValueError)。
    _fmt = (lambda b: "%.1f" % (b / _MB)) if _wt < 10 * _MB else (lambda b: "{:,.0f}".format(b / _MB))
    #   词表那一侧是**可裁**的(本仓库对 TinyStories 裁过:50257 -> ~4500 词),
    #   所以单独点出来 —— 它常常就是「放不下」的全部原因。
    print(T("\n--- 三、权重放不放得下(SoC 能寻到的权重窗口)---", "\n--- 3. do the weights fit (the weight window the SoC can address) ---"))
    _share = (T(" 其中词表/lm_head %.0f MiB —— 这一侧可裁(只留真会被输出的词,"
                "参见 models/prune_vocab_pack.py 对 TinyStories 的做法)",
                " Of that, the vocabulary / lm_head is %.0f MiB -- it can be pruned (keep only tokens that are actually "
                "produced, see what models/prune_vocab_pack.py does for TinyStories)")
              % (_whead / _MB)) if (_whead > 0.25 * _wt and _whead >= _MB and table_token(model)) else ""      # 不到 1 MiB 的(CNN 的分类层)不提,否则会印「词表 0 MiB」
    print(T("  权重下界 ≈ %s MiB / 窗口 %d MiB (%.0f%%)。%s", "  weights lower bound ≈ %s MiB / window %d MiB (%.0f%%).%s")
          % (_fmt(_wt), WT_WINDOW_BYTES // _MB, _pct, _share))
    if not weights_fit_zcu102(model):
        print(T(f"  ★★放不下 —— 上面那行延迟【做不到】。SoC 能寻到的权重区只有"
                f" 0x{WT_WINDOW_BASE:08X}..0xFFFFFFFF = {WT_WINDOW_BYTES//_MB} MiB"
                f"(板上插着 4GB PS-DDR,但 rv32 只用 addr[31:30] 选窗,"
                f"见 fpga/zcu102_psddr/fpga_rtl_psonly/axi_router_psonly.v)。",
                f"  ★★Does NOT fit -- the latency above is NOT achievable. The weight area the SoC can address is only"
                f" 0x{WT_WINDOW_BASE:08X}..0xFFFFFFFF = {WT_WINDOW_BYTES//_MB} MiB"
                f" (the board has 4 GB of PS-DDR, but the rv32 CPU selects the window with addr[31:30] only,"
                f" see fpga/zcu102_psddr/fpga_rtl_psonly/axi_router_psonly.v)."))
        #   「-DINT4W」是 Qwen 固件的编译选项,提示里要说出来。
        print(T(f"     这个模型要 ≥{_wt/_MB:,.0f} MiB,超 {_wt/WT_WINDOW_BYTES:.1f}×。"
                f" 本仓库真用过的两招:①丢掉多余的词嵌入副本(tied lm_head 反推,"
                f"pack_qwen.py:66-68 —— Qwen 就是这么从 1.26GB 压进窗口的);"
                f"②裁词表(prune_vocab_pack.py 对 TinyStories:50257→~4500 词)。"
                f" 没做过但显然的:INT4 权重(减半;Qwen 固件 acc_qwen.c 有 INT4 权重的编译选项 -DINT4W)/ 换更小的模型 /"
                f" 改 SoC 的选窗位(要重出 bit)。",
                f"     This model needs ≥{_wt/_MB:,.0f} MiB, {_wt/WT_WINDOW_BYTES:.1f}× too much."
                f" Two fixes this repo has actually used: ① drop the redundant copy of the token embedding (derive the tied"
                f" lm_head from it, pack_qwen.py:66-68 -- that is how Qwen went from 1.26 GB into the window);"
                f" ② prune the vocabulary (prune_vocab_pack.py for TinyStories: 50257→~4500 tokens)."
                f" Not done yet but obvious: INT4 weights (half the size; the Qwen firmware acc_qwen.c has an INT4-weight"
                f" build option -DINT4W) / a smaller model / changing the SoC's window-select bits (needs a new bit)."))
    elif _pct > 80:
        print(T(f"     ⚠ 只剩 {(WT_WINDOW_BYTES-_wt)/_MB:,.0f} MiB 余量,而这是**下界** ——"
                f" 真 blob 还要带偏置/量化尺度/布局填充(交付里最大的"
                f" {WT_BIGGEST_SHIPPED[0]} 真占 {WT_BIGGEST_SHIPPED[1]/_MB:,.0f} MiB = 窗口的"
                f" {100.0*WT_BIGGEST_SHIPPED[1]/WT_WINDOW_BYTES:.0f}%)。",
                f"     ⚠ only {(WT_WINDOW_BYTES-_wt)/_MB:,.0f} MiB of headroom, and this is a **lower bound** --"
                f" the real blob also carries biases / quantization scales / layout padding (the largest shipped one,"
                f" {WT_BIGGEST_SHIPPED[0]}, really takes {WT_BIGGEST_SHIPPED[1]/_MB:,.0f} MiB ="
                f" {100.0*WT_BIGGEST_SHIPPED[1]/WT_WINDOW_BYTES:.0f}% of the window)."))


def report(model, per_layer, topn, brief=False, fixed_hw=None, full=None, tol=None, objective=None, prompt_len=None, gen_len=None):
    """整份报告。三档:
      brief       报告头 + 结论 + 一(各档阵列装不装得下)+ 二(选定硬件下最慢的 8 层)+ 三(权重)
      默认        同上,第二段每层一行全列
      full        再加附录:每一层各自最优 / 次优的硬件配置和 DMA 拆分,以及它们的总和(一个做不到的下界)
    full=None 兼容只传 brief 的调用方:brief 为假时等于 full。"""
    #   报告的次序:结论(_report_conclusion)→ 一、各档阵列装不装得下 → 二、选定硬件下逐层(_report_under_unified)
    #     → 三、权重放不放得下 → 附录「每层各自最优硬件」(只在 --full 时印;它做不到,所以放最后)。
    #     --brief 只印结论和最慢的几层。
    #   scripts/quickstart.py 按「结论」「ZCU102 最优」「未建模层」取行,改这几句的字样要一起改。
    if full is None:
        full = not brief
    _report_header(model)
    ub = unified_best(model, per_layer, fixed_hw, tol=tol, objective=objective, prompt_len=prompt_len, gen_len=gen_len)
    _report_conclusion(model, ub)
    _report_unmodeled(per_layer)
    _report_unified_hw(model, per_layer, ub)
    _report_under_unified(ub, brief)
    _report_weight_budget(model)
    _sec4 = precision_section_lines(model, ub)
    if _sec4:
        print("")
        for _ln in _sec4:
            print(_ln)
    _sec5 = rd_section_lines(model, ub)
    if _sec5:
        print("")
        for _ln in _sec5:
            print(_ln)
    if full:
        print("")
        print(T("--- 附录:每一层各自最优的硬件(只供分析;一颗 bit 里阵列是固定的,这些配置不能同时成立)---",
                "--- Appendix: each layer on its own best hardware (for analysis only; the array is fixed in a bitstream, "
                "so these configurations cannot hold at the same time) ---"))
        total_best = _report_layers(per_layer, topn, False)
        _report_per_layer_sum(total_best)
    print("=" * 78)
    if not full:
        print(T("(三档:--brief 只看结论和最慢的几层;默认每层一行;--full 再加附录「每一层各自最优 / 次优的硬件配置和 DMA 拆分」)",
                "(three levels: --brief = conclusions and the slowest layers; default = one line per layer; "
                "--full adds the appendix with each layer's own best / runner-up hardware and DMA breakdown)"))
    return ub

# ============================ 样例模型 ============================
EXAMPLE = {
    "name": "MNIST-LeNet5-INT8",
    "layers": [
        {"name": "conv1", "type": "conv", "cin": 1,   "cout": 16,  "h": 28, "w": 28, "ky": 3, "kx": 3},
        {"name": "conv2", "type": "conv", "cin": 16,  "cout": 16,  "h": 14, "w": 14, "ky": 3, "kx": 3},
        {"name": "fc1",   "type": "fc",   "cin": 784, "cout": 120},
        {"name": "fc2",   "type": "fc",   "cin": 120, "cout": 84},
        {"name": "fc3",   "type": "fc",   "cin": 84,  "cout": 10},
    ],
}

# transformer 单头注意力块示例(matrix/MVM 算子,FP16);token=序列长。
#   MVM 单头合法域:F2W 需 width_out≤8、TRP 需 width_in≤8(MAX_CH_per_HEAD=8),超出多头本式不适用。
EXAMPLE_MVM = {
    "name": "Attn-head-MVM",
    "layers": [
        {"name": "QK^T",   "type": "mvm", "variant": "f2w", "token": 64, "width_in": 64, "width_out": 8},
        {"name": "AV",     "type": "mvm", "variant": "trp", "token": 64, "width_in": 8,  "width_out": 64},
    ],
}


#   `--example transformer` 印的样例:一个 transformer 块,写法和 import-hf 出的层表相同 ——
#   ln → qkv 投影 → QK^T(mvm f2w)→ softmax → AV(mvm trp)→ 输出投影 → 残差加 → ln → 升维投影 → 激活 → 降维投影 → 残差加。
#   D = 64、4 个头(每头 16 维)、16 个 token、FFN 256;真模型把这一块重复 NBLK 次,数换成自己的。
EXAMPLE_TRANSFORMER = {
    "name": "Tiny-Transformer-Block-FP16",
    "layers": [
        {"name": "b0_ln1",  "type": "ln", "token": 16, "chin": 64},
        {"name": "b0_qkv",  "type": "proj", "token": 16, "cin": 64, "cout": 192},
        {"name": "b0_qk",   "type": "mvm", "variant": "f2w", "token": 16, "width_in": 16, "width_out": 16, "heads": 4, "head_dim": 16},
        {"name": "b0_sm",   "type": "softmax", "token": 16, "heads": 4},
        {"name": "b0_av",   "type": "mvm", "variant": "trp", "token": 16, "width_in": 16, "width_out": 16, "heads": 4, "head_dim": 16},
        {"name": "b0_o",    "type": "proj", "token": 16, "cin": 64, "cout": 64},
        {"name": "b0_res1", "type": "elementwise", "op": "add", "streams": 3, "cin": 64, "h": 16, "w": 1},
        {"name": "b0_ln2",  "type": "ln", "token": 16, "chin": 64},
        {"name": "b0_up",   "type": "proj", "token": 16, "cin": 64, "cout": 256},
        {"name": "b0_act",  "type": "elementwise", "streams": 2, "cin": 256, "h": 16, "w": 1},
        {"name": "b0_dn",   "type": "proj", "token": 16, "cin": 256, "cout": 64},
        {"name": "b0_res2", "type": "elementwise", "op": "add", "streams": 3, "cin": 64, "h": 16, "w": 1},
    ],
}


#   读规格时出错(路径不在、JSON 坏了)给一两行说明,不抛 traceback:这往往是新用户的第一条命令。
# ============================ 逐算子档位(改进清单第 33 项,2026-12-09) ============================
#   上面的 unified_best 是「整颗 SoC 一个档」:所有算子同一个 Tout。这一节让每个算子(生成器里的一个单元:convint8 / depthwise /
#   pool / matrix 组 / elem 组)各自一个档,在同一个面积预算下联合搜,和「一个档」的最好结果比。
#   约束从 RTL 和固件读出来(全文和出处见 docs/rtl-cleanup/2026-12-09-per-operator-tiers.md):
#     R1 组内同档:matrix_group(gemm / softmax / ln / chpool)共用一个 MCIF、一个数据宽(matrix_group.v 头注),
#        elem_group(elem / filter)同理 —— 档是组的属性,生成器对每个组也只有一个旋钮(MATRIX_TOUT / ELEM_TOUT)。
#     R2 版式同档:特征图在 DRAM 里按 [C/T][H][W][T] 存,T = 写它的算子的 Tout;读它的算子要是按通道组织的
#        (卷积、池化、depthwise、gemm、softmax、ln、chpool),必须用同一个 T(固件 acc_vgg_family.h:
#        POOL_TOUT 必须 = C8_TOUT,写成 16 时池化按 16 宽步长读 32 宽数据,从 L2 起全错)。
#        所以一张网里互相递特征图的这些算子同档:CNN 的 convint8 / pool / depthwise 是一个版式域,transformer 的 matrix 组是一个。
#     R3 elem 的逐元素模式(加减乘、查表激活、silu·mul)是逐位置的:A、B、输出同一个版式时,把整块当一维数组算结果一样,
#        所以 elem 的档可以和 matrix 不同 —— 前提是固件按「一维」发调用(今天的固件按 matrix 的 PIX 发,没有这么做)。
#        这一条默认不放开(relax=("elem",) 才放开),报告里两种都给。
#     R4 卷积的 Tin 不进版式(C8_PIN = C8_TOUT),Tout ≤ Tin ≤ 2·Tout,按算子各自选(unified_best 里本来就是)。
#     R5 总线:各算子经自己的位宽转换器接到公共总线 ACC_DW;有逐算子覆盖时生成器把 ACC_DW 取成所有算子里最宽的
#        (gen_acc_top.py 的 _emit_rst_and_acc_dw),窄的算子升宽(axi_width_resizer 的 g_up),不会被总线卡住。
#     R6 INT8 与 FP16 之间没有在加速器上转换的算子,交接走 CPU(反量化),两边各是一个版式域,档互不相干(混合网络)。
#   面积:逐算子 OOC 扫描(fpga/ooc/op_sweep_2026-12-03.csv)相加 + SoC 基座 + 互联余量(整加速器 OOC − 各算子之和,
#     见 PEROP_GLUE)。两种搜法用同一个面积模型,比较才公平;这个模型对四颗整加速器 OOC 的误差由 perop_area_check() 给出。
#   延迟:同一个 layer_cost,每层用它那个算子的档。精度方案取层表的基础精度(不叠 MX / 读通路这两维:它们对两种搜法相同)。
PEROP_SWEEP_CSV = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                               "fpga", "ooc", "op_sweep_2026-12-03.csv")
#   elem 的查表垫片(4 份 × 32 个 RAMB36):扫描那次 OOC 读不到 .hex、表被优化掉了,这里补上(同 FP16_ACC_BRAM_BY_TOUT 的说明)
PEROP_ELEM_SHIM_BRAM = 128.0
#   互联余量 = 整加速器 OOC − 里面各算子的 OOC 之和(同一批扫描):两个 crossbar、各算子的位宽转换器、u_rsz_out / u_dma_wide。
#     int8:acc_top:cnn_t32 − convint8 t32i32 − pool t32;fp16:acc_top:llm_t16 − matrix t16 − elem t16。
PEROP_GLUE = {"int8": {"lut": 90919 - 78890 - 10704, "ff": 87117 - 80682 - 4588, "dsp": 1158 - 1120 - 38, "bram36": 0.0},
              "fp16": {"lut": 156946 - 120090 - 38445, "ff": 54002 - 41792 - 10063, "dsp": 545 - 495 - 50, "bram36": 0.0},
              #   INT8 一族 + FP16 一族同在一个顶层(混合网):两族的算子挂在同一个数据 crossbar 上,ACC_DW 取最宽(512),
              #     窄口都要升宽 —— 余量比两族各自的都大。唯一的标定点 = 2026-12-09 的 OOC(GUI 导出的
              #     convint8 32×32 + pool 32 + matrix 16 + elem 8,LUT 247,764 / FF 143,187 / DSP 1,692 / BRAM36 293.5,含 elem 查表 128)
              #     减去同一批扫描里这四个算子的行(BRAM 再减查表垫片);只有这一个点,没有留出检验。
              #     记录 docs/rtl-cleanup/2026-12-09-per-operator-tiers.md §6.2。
              "hyb": {"lut": 247764 - 78890 - 10704 - 120090 - 34368, "ff": 143187 - 80682 - 4588 - 41792 - 9099,
                      "dsp": 1692 - 1120 - 38 - 495 - 42, "bram36": 293.5 - 85.5 - 0.0 - 93.5 - 0.5 - PEROP_ELEM_SHIM_BRAM}}
PEROP_TOUTS = (8, 16, 32)                      # 扫描量过的档(也是导出器的档:dse_to_build.EXPORT_TOUT_TIERS)
#   R2 的版式域(R1 已经把组并成一个单元)。放开 R3 时 elem 自成一域。
PEROP_DOMAINS = (("convint8", "depthwise", "pool"), ("matrix", "elem"))
PEROP_RELAX = {"elem": T("elem 按一维发调用(固件要改,今天没有)", "elem issued as flat calls (needs a firmware change; not done today)")}
_PEROP_UNIT_OF_KIND = {"conv": "convint8", "fc": "convint8", "depthwise": "depthwise", "pool": "pool",
                       "mvm": "matrix", "proj": "matrix", "softmax": "matrix", "ln": "matrix", "chpool": "matrix",
                       "elementwise": "elem", "filter": "elem"}
_PEROP_SWEEP = None


def perop_sweep():
    """逐算子 OOC 扫描表:{(算子, Tout, Tin, 缓存 log2 位): {"lut","ff","dsp","bram36"}};缓存 0 = 算子默认的缓存。"""
    global _PEROP_SWEEP
    if _PEROP_SWEEP is None:
        import csv
        tab = {}
        with open(PEROP_SWEEP_CSV, encoding="utf-8") as f:
            for r in csv.DictReader(f):
                if r.get("ok") != "1" or not r.get("lut"):
                    continue
                tab[(r["op"], int(r["tout"]), int(r["tin"]), int(r["buf_log2"]))] = {
                    "lut": float(r["lut"]), "ff": float(r["ff"]), "dsp": float(r["dsp"]), "bram36": float(r["bram_tile"])}
        _PEROP_SWEEP = tab
    return _PEROP_SWEEP


def perop_unit_of(layer):
    """这一层由哪个单元算(生成器里的一个算子:convint8 / depthwise / pool / matrix / elem);只在某种固件下才有的层返回 None。"""
    if layer.get("only"):
        return None
    _l, typ, _r = _normalize_layer_type(layer)
    return _PEROP_UNIT_OF_KIND.get(typ, "convint8")


def perop_unit_area(unit, tout, tin=None, buf=None):
    """一个单元在这个档下的面积 {"lut","ff","dsp","bram36"};扫描里没有这一点返回 None(不外推)。
    buf 只对 convint8 有意义(权重 / 激活缓存一起变,扫描的旋钮);None = 算子默认缓存。"""
    sw = perop_sweep()
    if unit == "convint8":
        lg = 0 if buf is None else int(round(math.log2(max(1, int(buf)) * 8)))
        r = sw.get(("convint8", int(tout), int(tin if tin is not None else tout), lg))
    else:
        r = sw.get((unit, int(tout), int(tout), 0))
    if r is None:
        return None
    r = dict(r)
    if unit == "elem":
        r["bram36"] += PEROP_ELEM_SHIM_BRAM
    return r


def _perop_family(units):
    """互联余量按哪一族取:只有 INT8 一族 / 只有 FP16 一族 / 两族都有("hyb")。"""
    fp = any(u in ("matrix", "elem") for u in units)
    i8 = any(u in ("convint8", "depthwise", "pool") for u in units)
    return "hyb" if (fp and i8) else ("fp16" if fp else "int8")


def perop_area(cfg):
    """一套逐算子档位(cfg = {单元: {"tout","tin","buf"}})的整片面积:SoC 基座 + 各单元 + 互联余量。
    返回 {"lut","ff","dsp","bram36","luteq","ok","why"}(ok / why = 当前板子的预算,同 budget_check);有单元没量过返回 None。"""
    fam = _perop_family(cfg)
    base = "fp16" if fam == "hyb" else fam        # SoC 基座(RISC-V + 外设 + DMA)只有两族的标定;混合网用 FP16 那份
    res = {"lut": float(CAL_SOC_BASE_LUT[base]), "ff": float(CAL_SOC_BASE_RES[base]["ff"]),
           "dsp": float(CAL_SOC_BASE_RES[base]["dsp"]), "bram36": float(CAL_SOC_BASE_RES[base]["bram36"])}
    for u, c in cfg.items():
        a = perop_unit_area(u, c["tout"], c.get("tin"), c.get("buf"))
        if a is None:
            return None
        for k in res:
            res[k] += a[k]
    for k in res:
        res[k] += PEROP_GLUE[fam][k]
    why = perop_over_budget(res, ZCU102_LUT, ZCU102_DSP, ZCU102_BRAM_TILE)
    return dict(res, luteq=luteq(**res), ok=not why, why=why)


def perop_over_budget(res, lut, dsp, bram):
    """资源超了哪几项(LUT ≤ 85%×总量、DSP ≤ 总量、BRAM36 ≤ 总量);空列表 = 放得下。"""
    why = []
    if res["lut"] > lut * LUT_BUDGET_FRAC:
        why.append("LUT %s > %s" % ("{:,}".format(int(res["lut"])), "{:,}".format(int(lut * LUT_BUDGET_FRAC))))
    if res["dsp"] > dsp:
        why.append("DSP %s > %s" % ("{:,}".format(int(res["dsp"])), "{:,}".format(dsp)))
    if res["bram36"] > bram:
        why.append("BRAM36 %g > %d" % (res["bram36"], bram))
    return why


def perop_area_check():
    """面积模型对整加速器 OOC 的误差(同一批扫描里的 acc_top 行):[(名字, 量的 LUT, 相加的 LUT, 误差 %)]。
    相加 = 各算子之和 + 互联余量;余量就是从 cnn_t32 / llm_t16 / mixed_hyb 三行反解的,所以那三行误差是 0,另两行是留出来的检验。
    mixed_hyb = 混合档、两族都有的顶层(2026-12-09 的 OOC,见 PEROP_GLUE["hyb"])。"""
    sw = perop_sweep()
    meas = {"cnn_t32": 90919, "cnn_t64": 111809, "cnn_t32_dw": 125371, "llm_t16": 156946, "mixed_hyb": 247764}
    parts = {"cnn_t32": [("convint8", 32, 32), ("pool", 32, 32)], "cnn_t64": [("convint8", 32, 64), ("pool", 32, 32)],
             "cnn_t32_dw": [("convint8", 32, 32), ("pool", 32, 32), ("depthwise", 32, 32)],
             "llm_t16": [("matrix", 16, 16), ("elem", 16, 16)],
             "mixed_hyb": [("convint8", 32, 32), ("pool", 32, 32), ("matrix", 16, 16), ("elem", 8, 8)]}
    out = []
    for n, ps in parts.items():
        fam = _perop_family([o for o, _t, _i in ps])
        s = sum(sw[(o, t, i, 0)]["lut"] for o, t, i in ps) + PEROP_GLUE[fam]["lut"]
        out.append((n, meas[n], int(s), 100.0 * (s - meas[n]) / meas[n]))
    return out


class _PerOpEvaluator:
    """逐算子档位下的求和器:每层用它那个单元的档,同一层同一档只算一次。"""

    def __init__(self, model, obj):
        self.ev = _Evaluator(model, obj)
        self.obj = obj
        self.units = {v: [perop_unit_of(L) for L in layers] for v, layers in self.ev.views.items()}
        self._cache = {}

    def _layer(self, view, i, tout, tin, buf, elem_tout):
        k = (self.ev.sig[view][i], tout, tin, buf, elem_tout)
        if k not in self._cache:
            L = self.ev.views[view][i]
            self._cache[k] = min((layer_cost(L, tout, tin, buf, 256, r[1], None, elem_tout=elem_tout)["latency"]
                                  for r in reuse_options(L, None)))
        return self._cache[k]

    def total(self, view, cfg):
        """cfg = {单元: {"tout","tin","buf"}}。Tin:卷积用自己的;同一版式域里的 pool / depthwise 跟卷积用同一个 Tin
        (unified_best 也是整网一个 Tin,这样「所有单元同档」时两边逐层相同);transformer 一族 Tin = Tout。"""
        conv = cfg.get("convint8") or {}
        el = cfg.get("elem") or cfg.get("matrix") or {}
        tot = 0
        for i, u in enumerate(self.units[view]):
            if u is None:
                continue
            c = cfg[u]
            if u in ("convint8", "depthwise", "pool"):
                tin = conv.get("tin") or c.get("tin") or c["tout"]
                buf = conv.get("buf") or c.get("buf") or BUF_CHOICES[-1]
            else:
                tin, buf = c["tout"], BUF_CHOICES[-1]
            tot += self._layer(view, i, c["tout"], tin, buf, el.get("tout"))
        return tot

    def objective(self, cfg):
        #   预填充的 CPU 段同 _Evaluator.objective(逐算子档位下没有精度方案,按整网默认精度的固件算)
        _mt = (cfg.get("matrix") or {}).get("tout") or 16
        o = {"table_acc": self.total("table", cfg)}
        o["table_cpu"] = cpu_prefill(self.ev.model, None, self.obj["table_token"], _mt)[0]
        o["table"] = o["table_acc"] + o["table_cpu"]
        if "decode" in self.ev.views:
            o["decode_acc"] = self.total("decode", cfg)
            o["decode_cpu"], _src = cpu_per_token(self.ev.model, None)
            o["decode"] = o["decode_acc"] + o["decode_cpu"]
            o["prefill_acc"] = self.total("prefill", cfg)
            o["prefill_cpu"], o["prefill_cpu_src"] = cpu_prefill(self.ev.model, None, self.obj["prompt_len"], _mt)
            o["prefill"] = o["prefill_acc"] + o["prefill_cpu"]
            o["request"] = o["prefill"] + self.obj["gen_len"] * o["decode"]
        o["value"] = _objective_value(o, self.obj["kind"], self.obj.get("gen_len"))
        return o


def perop_units(model):
    """层表用到的单元(按 PEROP_DOMAINS 的次序)。"""
    used = {perop_unit_of(L) for L in model["layers"]} - {None}
    return [u for d in PEROP_DOMAINS for u in d if u in used]


def perop_domains(units, relax=()):
    """把用到的单元按版式域分组;relax 里的单元(R3)自成一域。"""
    out = []
    for d in PEROP_DOMAINS:
        g = [u for u in d if u in units and u not in relax]
        if g:
            out.append(tuple(g))
    out += [(u,) for u in units if u in relax]
    return out


def _perop_domain_choices(dom, bufs):
    """一个版式域的所有档:[{单元: {"tout","tin","buf"}}];域里每个单元在这个 Tout 上都要量过。"""
    out = []
    for t in PEROP_TOUTS:
        if any(u != "convint8" and perop_unit_area(u, t) is None for u in dom):
            continue
        if "convint8" in dom:
            for tin in tin_range(t):
                for b in bufs:
                    if perop_unit_area("convint8", t, tin, b) is None:
                        continue
                    out.append({u: ({"tout": t, "tin": tin, "buf": b} if u == "convint8" else {"tout": t}) for u in dom})
        else:
            out.append({u: {"tout": t} for u in dom})
    return out


def perop_search(model, relax=(), objective=None, prompt_len=None, gen_len=None):
    """逐算子档位的联合搜索,和「整颗 SoC 一个档」在同一个面积模型、同一个预算下比。
    返回 dict:units、domains、recs(每套档位:cfg / obj / area / uniform)、
      best_uniform / best_joint(ZCU102 预算内目标值最小,一样时 C_LUTeq 小)、
      pareto(不设预算:每个面积上限下两种搜法各自最好的目标值)、gain_max(同面积下联合比一个档快多少,最大的那一处)、
      save_max(同延迟下联合比一个档省多少面积,最大的那一处)。没有能算的单元返回 None。"""
    units = perop_units(model)
    if not units:
        return None
    obj = objective_of(model, objective, prompt_len, gen_len)
    ev = _PerOpEvaluator(model, obj)
    bufs = list(BUF_CHOICES) if ("convint8" in units and CALIB_ON) else [BUF_CHOICES[-1]]
    doms = perop_domains(units, relax)
    recs = []
    for combo in itertools.product(*[_perop_domain_choices(d, bufs) for d in doms]):
        cfg = {}
        for c in combo:
            cfg.update(c)
        area = perop_area(cfg)
        if area is None:
            continue
        uni = len({c["tout"] for c in cfg.values()}) == 1
        recs.append({"cfg": cfg, "obj": ev.objective(cfg), "area": area, "uniform": uni})
    if not recs:
        return None
    key = lambda r: (r["obj"]["value"], r["area"]["luteq"])
    ok = [r for r in recs if r["area"]["ok"]]
    best_u = min((r for r in ok if r["uniform"]), key=key, default=None)
    best_j = min(ok, key=key, default=None)
    #   各块板子的预算下(BOARDS;成本模型只在 ZCU102 上标定过,别的板子当相对比较看)
    boards = {}
    for bk, (bname, blut, bdsp, bbram, _cal) in BOARDS.items():
        fit = [r for r in recs if not perop_over_budget(r["area"], blut, bdsp, bbram)]
        boards[bk] = (bname, min((r for r in fit if r["uniform"]), key=key, default=None), min(fit, key=key, default=None))
    #   不设预算:两种搜法各自的帕累托前沿(面积从小到大、目标值严格变好的那些点)
    fu = _perop_frontier([r for r in recs if r["uniform"]])
    fj = _perop_frontier(recs)
    caps = sorted({r["area"]["luteq"] for r in fu + fj})
    gain_max = None      # (上限, 一个档, 联合, 快多少, 这个差别在多宽的上限区间里成立:相对上限的比例)
    for i, B in enumerate(caps):
        u = _perop_best_under(fu, B)
        j = _perop_best_under(fj, B)
        if u is None:
            continue
        g = u["obj"]["value"] / float(j["obj"]["value"]) - 1.0
        win = (caps[i + 1] - B) / B if i + 1 < len(caps) else float("inf")
        if gain_max is None or g > gain_max[3] + 1e-12:
            gain_max = (B, u, j, g, win)
    save_max = None      # (一个档的前沿点, 同样快的联合里面积最小的, 省多少)
    for u in fu:
        j = min((r for r in fj if r["obj"]["value"] <= u["obj"]["value"]), key=lambda r: r["area"]["luteq"])
        sv = 1.0 - j["area"]["luteq"] / u["area"]["luteq"]
        if save_max is None or sv > save_max[2] + 1e-12:
            save_max = (u, j, sv)
    return {"units": units, "domains": doms, "relax": tuple(relax), "objective": obj, "recs": recs,
            "best_uniform": best_u, "best_joint": best_j, "boards": boards,
            "front_uniform": fu, "front_joint": fj, "gain_max": gain_max, "save_max": save_max}


def _perop_frontier(rs):
    """帕累托前沿:按面积从小到大,只留目标值比前面所有点都小的。"""
    out = []
    for r in sorted(rs, key=lambda r: (r["area"]["luteq"], r["obj"]["value"])):
        if not out or r["obj"]["value"] < out[-1]["obj"]["value"]:
            out.append(r)
    return out


def _perop_best_under(front, cap):
    """前沿上面积不超过 cap 的最后一个点(= 这个上限下最快的);没有返回 None。"""
    best = None
    for r in front:
        if r["area"]["luteq"] <= cap:
            best = r
    return best


def perop_cfg_text(cfg):
    """「convint8 Tout32 Tin64 1 MB、pool 32」这种一行(数字 = 那个算子的 Tout)。"""
    out = []
    for u in ("convint8", "depthwise", "pool", "matrix", "elem"):
        if u not in cfg:
            continue
        c = cfg[u]
        if u == "convint8":
            out.append("%s Tout%d Tin%d %s" % (u, c["tout"], c["tin"], _kb(c["buf"])))
        else:
            out.append("%s %d" % (u, c["tout"]))
    return T("、", ", ").join(out)


def perop_lines(model, relax_sets=((), ("elem",)), objective=None, prompt_len=None, gen_len=None):
    """DSE 报告「逐算子档位」一节(--tiers per-op):每种约束下 ZCU102 预算内两种搜法的最好结果,和不设预算时的最大差别。"""
    out = [T("== 逐算子档位:联合搜 vs 整颗 SoC 一个档(同一面积模型、同一预算;改进清单第 33 项)==",
             "== Per-operator tiers: joint search vs one tier for the whole SoC (same area model, same budget; tracker item 33) =="),
           T("  面积 = 逐算子 OOC 扫描相加(对 4 颗整加速器 OOC 误差 ≤ 0.5%;INT8 + FP16 混合网的互联余量只有一个标定点);"
             "精度取层表的基础精度(MX 算子本来就有自己的档,在上面的选型里搜,这里不叠);数字 = 那个算子的 Tout。",
             "  area = per-operator OOC sweep summed (within 0.5% of 4 whole-accelerator OOC runs; the interconnect term for "
             "INT8 + FP16 hybrids has one calibration point); base precision of the "
             "layer table (the MX operator already has its own tier, searched above, not stacked here); numbers = that "
             "operator's Tout.")]
    for relax in relax_sets:
        if relax and not (set(relax) & set(perop_units(model))):
            continue
        r = perop_search(model, relax, objective, prompt_len, gen_len)
        if r is None:
            out.append(T("  (层表里没有能逐算子定档的层)", "  (no layer whose operator has its own tier)"))
            return out
        dtxt = " | ".join("+".join(d) for d in r["domains"])
        out.append(T("  约束:%s;版式域 %s", "  constraints: %s; layout domains %s")
                   % (T("今天的 RTL + 固件", "today's RTL + firmware") if not relax else
                      T("放开 ", "relaxed ") + "; ".join(PEROP_RELAX[x] for x in relax), dtxt))
        bu, bj = r["best_uniform"], r["best_joint"]
        kind = r["objective"]["kind"]
        for lab, b in ((T("一个档", "uniform"), bu), (T("联合  ", "joint  "), bj)):
            if b is None:
                out.append("    %s  %s" % (lab, T("ZCU102 预算内一档都没有", "nothing fits the ZCU102 budget")))
                continue
            out.append("    %s  %s(%s)  C_LUTeq %s  LUT %s  DSP %d   %s"
                       % (lab, "{:,}".format(int(b["obj"]["value"])), fmt_time(b["obj"]["value"]),
                          "{:,}".format(int(b["area"]["luteq"])), "{:,}".format(int(b["area"]["lut"])), int(b["area"]["dsp"]),
                          perop_cfg_text(b["cfg"])))
        if bu and bj:
            g = bu["obj"]["value"] / float(bj["obj"]["value"]) - 1.0
            out.append(T("    ZCU102 预算内:联合比一个档快 %.2f%%(目标 %s)", "    within the ZCU102 budget: joint is %.2f%% faster (objective %s)")
                       % (100.0 * g, kind))
        gm, sm = r["gain_max"], r["save_max"]
        if (not gm or gm[3] < 1e-9) and (not sm or sm[2] < 1e-9):
            out.append(T("    不设预算:两种搜法的帕累托前沿相同(同面积不更快、同延迟不更省)",
                         "    no budget: both searches have the same Pareto front (not faster at equal area, not smaller at equal latency)"))
            continue
        if gm and gm[3] >= 1e-9:
            out.append(T("    不设预算:同面积上限下最多快 %.2f%%,只在上限 C_LUTeq %s 往上 %.1f%% 的区间里成立(一个档 %s;联合 %s)",
                         "    no budget: at most %.2f%% faster at an equal area cap, holding only for caps from C_LUTeq %s up to "
                         "%.1f%% above it (uniform %s; joint %s)")
                       % (100.0 * gm[3], "{:,}".format(int(gm[0])), 100.0 * gm[4], perop_cfg_text(gm[1]["cfg"]),
                          perop_cfg_text(gm[2]["cfg"])))
        if sm and sm[2] >= 1e-9:
            out.append(T("    不设预算:同延迟下最多省面积 %.2f%%(一个档 %s → 联合 %s)",
                         "    no budget: at most %.2f%% less area at equal latency (uniform %s -> joint %s)")
                       % (100.0 * sm[2], perop_cfg_text(sm[0]["cfg"]), perop_cfg_text(sm[1]["cfg"])))
    return out


def fixed_hw_values():
    """--fixed-hw / set_fixed_hw 各个键能取的值。"""
    #   rd = 平台读通路位宽(256 一个 HP 口 / 512 两个);gemm_rows = GEMM 权重装载一拍几行;conv_wt = INT8 卷积权重装载位宽
    return {"Tout": (8, 16, 32, 64), "Tin": (8, 16, 32, 64, 128), "DRAM_DW": tuple(DRAM_DW_CHOICES), "buf": tuple(BUF_CHOICES),
            "rd": (64, 128, 256, 512), "gemm_rows": (1, 2), "conv_wt": (256, 512)}


def parse_fixed_hw(text):
    """「Tout=8,Tin=16,DRAM_DW=128」→ dict。写得不对时抛 ValueError,str(e) 是给用户看的一句话(不带命令名,调用的地方自己加前缀)。
    dse --fixed-hw、generate --fixed-hw、shell 的 set_fixed_hw 共用(三处不各写一遍,报错的话也就一样)。"""
    ok_vals = fixed_hw_values()
    fixed = {}
    for kv in [x.strip() for x in str(text).replace(" ", ",").split(",") if x.strip()]:
        k, sep, v = kv.partition("=")
        k, v = k.strip(), v.strip()
        if not sep or k not in ok_vals or not v.lstrip("-").isdigit():
            raise ValueError(T("写成 键=整数,用逗号隔开,键只能是 %s;例:Tout=8,Tin=16,DRAM_DW=128(收到的是 %r)",
                               "takes comma-separated key=integer pairs, keys are %s; e.g. Tout=8,Tin=16,DRAM_DW=128 (got %r)")
                             % (" / ".join(ok_vals), kv))
        if int(v) not in ok_vals[k]:
            raise ValueError(T("的 %s 只能取 %s%s,收到 %s", "%s must be one of %s%s, got %s")
                             % (k, " / ".join(str(x) for x in ok_vals[k]), T("(单位是字节)", " (in bytes)") if k == "buf" else "", v))
        fixed[k] = int(v)
    if not fixed:
        raise ValueError(T("至少给一项,例:Tout=8,Tin=16", "needs at least one item, e.g. Tout=8,Tin=16"))
    if "Tin" in fixed and "Tout" in fixed and not (fixed["Tout"] <= fixed["Tin"] <= 2 * fixed["Tout"]):
        raise ValueError(T(":阵列要求 Tout <= Tin <= 2·Tout,收到 Tout=%d Tin=%d", ": the array requires Tout <= Tin <= 2*Tout, got Tout=%d Tin=%d")
                         % (fixed["Tout"], fixed["Tin"]))
    return fixed


def resolve_net_arg(arg):
    """层表参数:既认路径,也认 models/nets/ 里的裸名(带不带 .json 都行)。返回路径;找不到就原样返回,由 _load_spec 去报。
所有收层表的入口(dse / generate / build / shell 的 read_model)都走这里,写法因此一致。"""
    import aivado_io
    p, _ = aivado_io.resolve_named(arg, "nets")
    return p or arg


def _load_spec(path, what=None, expect=dict):
    """读一个 JSON 规格。路径不在 / 是目录 / 空文件 / JSON 写坏了 / 带 BOM / UTF-16 / 不是 UTF-8 都在 scripts/aivado_io.py 里
    用一两句话说清(收在这一处;各个入口各写的话会各漏几种,出异常栈)。
    expect=None 时不查最外层的类型(层表的「最外层应当是对象」由 check_config 的 S1 去说,它的话更具体)。"""
    import aivado_io
    what = what or T("模型规格", "model spec")
    try:
        return aivado_io.read_json(path, what, expect=expect)
    except aivado_io.UserError as e:
        sys.stderr.write(e.message + "\n")
        if not os.path.exists(path):
            sys.stderr.write(T("  现成的层表:%s(可以只写名字)\n", "  ready-made layer tables: %s (the bare name is enough)\n")
                             % " ".join(aivado_io.net_names()))
        sys.exit(e.code)


def main():
    ap = argparse.ArgumentParser(
        prog="python aivado.py dse",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=T("DSE 报告:给一张层表,在板子的预算内选一套硬件,估一次推理多少拍、慢在哪几层。",
                      "DSE report: given a layer table, pick one hardware configuration within the board budget and estimate "
                      "the cycles of one inference and where they go."),
        epilog=T("报告分三档:\n"
                 "  --brief   报告头 + 结论(硬件 / 成本 / 一次推理 / 时间花在哪 / 最慢的层 / 权重)+ 各档阵列装不装得下\n"
                 "            + 选定硬件下最慢的 8 层 + 权重预算。几十行,先看这个。\n"
                 "  (默认)    同上,但「选定硬件下逐层」每层一行全列(ResNet-20 约 60 行,Qwen 约 350 行)。\n"
                 "  --full    再加附录:每一层各自最优 / 次优(--top N)的硬件配置和 DMA 拆分。transformer 有两千多行。\n"
                 "单位:延迟先给拍(时钟周期),括号里是时间 —— 不到 1 ms 写 us,不到 1 s 写 ms,其余写 s。\n"
                 "层表的格式见 docs/层表与固件规格-格式.md;现成的层表在 models/nets/。",
                 "three report levels:\n"
                 "  --brief   header + conclusion (hardware / cost / one inference / where the time goes / slowest layers /\n"
                 "            weights) + which array tiers fit + the 8 slowest layers on the chosen hardware + weight budget.\n"
                 "            A few dozen lines; start here.\n"
                 "  (default) the same, with one line per layer on the chosen hardware (about 60 lines for ResNet-20,\n"
                 "            350 for Qwen).\n"
                 "  --full    adds the appendix: each layer's own best / runner-up (--top N) hardware and DMA breakdown.\n"
                 "            Over two thousand lines for a transformer.\n"
                 "units: latency in clock cycles first, time in brackets -- us below 1 ms, ms below 1 s, s otherwise.\n"
                 "layer-table format: docs/层表与固件规格-格式.md (bilingual); ready-made tables are under models/nets/."))
    ap.add_argument("model", nargs="?", help=T("层表 JSON(models/nets/*.json;格式见 docs/层表与固件规格-格式.md)",
                                               "layer-table JSON (models/nets/*.json; format in docs/层表与固件规格-格式.md (bilingual))"))
    ap.add_argument("--full", action="store_true",
                    help=T("加附录:每一层各自最优 / 次优的硬件配置和 DMA 拆分(很长)",
                           "add the appendix: each layer's own best / runner-up hardware and DMA breakdown (long)"))
    ap.add_argument("--top", type=int, default=3, help=T("--full 的附录里每层列几个配置(默认 3)",
                                                         "how many configurations per layer in the --full appendix (default 3)"))
    ap.add_argument("--fixed-hw", help=T("固定硬件,如 Tout=8,Tin=16,DRAM_DW=128(其余仍搜索)",
                                         "fix part of the hardware, e.g. Tout=8,Tin=16,DRAM_DW=128 (the rest is still searched)"))
    ap.add_argument("--example", nargs="?", const="cnn", choices=("cnn", "transformer"), metavar="cnn|transformer",
                    help=T("打印一张层表样例的 JSON(存下来照着改):不带值或 cnn = 内置的 MNIST 小网(conv / fc);"
                           "transformer = 一个 transformer 块(ln / proj / mvm / softmax / elementwise)",
                           "print a sample layer-table JSON (save it and edit): no value or cnn = the built-in MNIST net (conv / fc); "
                           "transformer = one transformer block (ln / proj / mvm / softmax / elementwise)"))
    ap.add_argument("--demo", action="store_true", help=T("对内置的 MNIST 示例出报告(不用给文件)",
                                                          "report on the built-in MNIST sample (no file needed)"))
    ap.add_argument("--board", help=T("按哪块板子的资源预算选硬件:%s(默认 zcu102;成本模型只在 ZCU102 上标定过)",
                                      "which board's resource budget to pick hardware for: %s (default zcu102; the cost "
                                      "model is calibrated on ZCU102 only)") % T("、", ", ").join(sorted(BOARDS)))
    ap.add_argument("--lut", type=int, help=T("直接给 LUT 总量(别的板子 / 只用一部分逻辑时);和 --board 同时给时以它为准",
                                              "give the total LUT count directly (other boards / using only part of the "
                                              "fabric); takes precedence over --board"))
    ap.add_argument("--brief", action="store_true",
                    help=T("只看结论、各档阵列装不装得下、最慢的 8 层、权重预算(几十行)",
                           "conclusions, which array tiers fit, the 8 slowest layers and the weight budget only (a few dozen lines)"))
    ap.add_argument("--objective", choices=OBJECTIVES,
                    help=T("目标函数:table = 层表走一遍(CNN / 编码器的默认);decode = 解码每个 token;"
                           "request = 一次请求 = 提示词 --prompt-len 个 token 的 prefill(首 token)+ --gen-len × 解码一步"
                           "(解码的上下文取 提示词 + 生成长度的一半)。默认取层表的 objective 字段,没有就是 table",
                           "objective: table = one pass over the layer table (default for CNNs / encoders); decode = time per "
                           "decoded token; request = one request = prefill of a --prompt-len-token prompt (the first token) + "
                           "--gen-len × one decode step (decode context = prompt + half the generated length). Default: the "
                           "layer table's objective field, else table"))
    ap.add_argument("--prompt-len", type=int, help=T("提示词长度(token;默认 = 层表的 token)", "prompt length in tokens (default: the layer table's token)"))
    ap.add_argument("--gen-len", type=int, help=T("生成长度(token;默认 = 层表的 token)", "number of generated tokens (default: the layer table's token)"))
    ap.add_argument("--tiers", choices=("uniform", "per-op"), default="uniform",
                    help=T("uniform(默认)= 整颗 SoC 一个阵列档(选型照旧);per-op = 报告末尾再加一节「逐算子档位」:"
                           "每个算子各自定档、在同一预算下联合搜,和一个档的最好结果比(改进清单第 33 项)",
                           "uniform (default) = one array tier for the whole SoC (selection unchanged); per-op = append a "
                           "'per-operator tiers' section: each operator gets its own tier, searched jointly under the same "
                           "budget and compared with the best single tier (tracker item 33)"))
    ap.add_argument("--dse-mode", choices=("default", "bnb"), default="default",
                    help=T("default(默认)= 报告照旧;bnb = 报告末尾再加一节「分支定界」:同一张候选表交给 Lean 编的 "
                           "lake exe dsebnb(formal/DseBnbMain.lean)搜索并出证书,证明过的检查器查证书、和整张表穷举比;"
                           "加上 models/dse_timing_failures.json 里已知时序不过的配置作冲突割。要 WSL 里的 Lean",
                           "default = report as before; bnb = append a 'branch and bound' section: the same candidate table "
                           "goes to the Lean-compiled lake exe dsebnb (formal/DseBnbMain.lean), which searches, emits a "
                           "certificate, checks it with the proved checker and compares with exhaustive enumeration; known "
                           "timing failures in models/dse_timing_failures.json are added as conflict cuts. Needs Lean in WSL"))
    ap.add_argument("--ppl-tol", type=float, default=DEFAULT_TOL["ppl"],
                    help=T("精度容许损失:困惑度相对上升最多百分之几(默认 %.1f)", "accuracy tolerance: max relative perplexity rise in percent (default %.1f)")
                    % DEFAULT_TOL["ppl"])
    ap.add_argument("--top1-tol", type=float, default=DEFAULT_TOL["top1"],
                    help=T("精度容许损失:top-1 最多下降几个百分点(默认 %.1f)", "accuracy tolerance: max top-1 drop in percentage points (default %.1f)")
                    % DEFAULT_TOL["top1"])
    args = ap.parse_args()
    if args.top < 1:
        ap.error(T("--top 至少是 1", "--top must be at least 1"))
    if args.lut is not None and args.lut <= 0:
        ap.error(T("--lut 要给正整数(LUT 总量)", "--lut must be a positive integer (the total LUT count)"))

    if args.example:
        print(json.dumps(EXAMPLE_TRANSFORMER if args.example == "transformer" else EXAMPLE, ensure_ascii=False, indent=2))
        return
    if args.brief and args.full:
        ap.error(T("--brief 和 --full 只能给一个", "give either --brief or --full, not both"))
    if args.demo:
        if args.model:
            ap.error(T("--demo 用的是内置示例,不要再给层表文件", "--demo uses the built-in sample; do not give a layer table as well"))
        model = EXAMPLE
    elif not args.model:
        #   不给层表就印用法;内置的 MNIST 示例要明说 --demo 才跑,免得被当成「你的模型」的结果。
        sys.stderr.write(T("用法:python aivado.py dse <层表.json> [--brief | --full] [--board B] [--fixed-hw …]\n"
                           "  要给一张层表。现成的在 models/nets/(例:python aivado.py dse models/nets/resnet20.json --brief)。\n"
                           "  先看个示例:python aivado.py dse --demo --brief        (内置的 MNIST 小网)\n"
                           "  自己写层表:python aivado.py dse --example > my.json   (打印示例层表,照着改;transformer 的样例:--example transformer;格式见 docs/层表与固件规格-格式.md)\n"
                           "  全部选项:  python aivado.py dse --help\n",
                           "usage: python aivado.py dse <net.json> [--brief | --full] [--board B] [--fixed-hw ...]\n"
                           "  A layer table is required. Ready-made ones are under models/nets/ "
                           "(e.g. python aivado.py dse models/nets/resnet20.json --brief).\n"
                           "  See an example first:  python aivado.py dse --demo --brief        (the built-in MNIST net)\n"
                           "  Write your own:        python aivado.py dse --example > my.json   (prints the sample table to edit; a transformer sample: --example transformer; "
                           "format in docs/层表与固件规格-格式.md (bilingual))\n"
                           "  All options:           python aivado.py dse --help\n"))
        sys.exit(2)
    else:
        model = _load_spec(resolve_net_arg(args.model), T("层表", "layer table"), expect=None)

    #   先查层表里有没有硬件一定处理不了的填法(尺寸为 0 之类;见 models/check_config.py)。
    #     有的话不出报告:那些层的代价式本来也算不下去,出来的数没有意义。
    import check_config
    _what = T("层表 %s", "layer table %s") % (args.model or T("(内置样例)", "(built-in sample)"))
    if not check_config.report(check_config.check_net(model), _what):
        sys.exit(1)
    check_config.report_warnings(check_config.check_net_warnings(model), _what)   # 写错的键名、重名的层:不拦,但要说

    if args.board or args.lut:
        name, cal = set_board(args.board, args.lut)
        if not cal:
            print(T("★预算按 %s 算。成本模型只在 ZCU102 的真 bit 上标定过,LUT 估算照用同一套 —— 结论当相对比较看;"
                    "报告末尾的「权重窗口 1 GiB」是 ZCU102 这套 SoC 的,别的板子另说。\n",
                    "★budget computed for %s. The cost model is calibrated only on real ZCU102 bitstreams and the LUT "
                    "estimate reuses it -- read the conclusions as relative comparisons; the \"1 GiB weight window\" at the end "
                    "of the report belongs to the ZCU102 SoC, other boards may differ.\n") % name)

    fixed = None
    if args.fixed_hw:
        try:
            fixed = parse_fixed_hw(args.fixed_hw)
        except ValueError as e:
            ap.error("--fixed-hw " + str(e))

    per_layer = explore(model, fixed_hw=fixed, topn=args.top)
    ub = report(model, per_layer, args.top, brief=args.brief, fixed_hw=fixed, full=args.full,
                tol={"ppl": args.ppl_tol, "top1": args.top1_tol}, objective=args.objective,
                prompt_len=args.prompt_len, gen_len=args.gen_len)
    if args.tiers == "per-op":
        print()
        for line in perop_lines(model, objective=args.objective, prompt_len=args.prompt_len, gen_len=args.gen_len):
            print(line)
    if args.dse_mode == "bnb":
        print()
        if fixed:
            print(T("== 分支定界:钉了硬件(--fixed-hw)时不跑(候选表是不钉硬件的整张表) ==",
                    "== branch and bound: not run with --fixed-hw (the candidate table is the unpinned one) =="))
        elif ub is not None:
            import selection_cert
            for line in selection_cert.bnb_lines(model):
                print(line)
    if ub is None:
        sys.exit(1)      # 一档都装不下:报告里已经说了,退出码也要让脚本看得出来
    _premise_report(model, fixed)


def _premise_report(model, fixed):
    """DSE 的输出(它选的配置 = `generate` 导出的那套)按定理前提登记表查一遍(models/premise_check.py)。
    选不出能导出的配置(例如 Tout=64 只能估计)时不查,那种情况 generate 自己会说。不满足 = DSE 选了定理不覆盖的配置:印出来、退出码 1。"""
    import premise_check
    try:
        res = premise_check.check_model(model, fixed)
    except Exception:          # noqa: BLE001  导不出工程的选择(build_config 拒绝的)不在这里重复报
        return
    if res.ok:
        print(res.summary())
    else:
        sys.stderr.write(T("★DSE 选的配置不满足定理前提:\n", "★the configuration the DSE picked violates theorem premises:\n")
                         + res.message() + "\n")
        sys.exit(1)

if __name__ == "__main__":
    main()
