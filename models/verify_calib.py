#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""verify_calib.py —— 复算 dse.py 的【逐算子标定】误差(per-operator calibration check)。

    python models/verify_calib.py            # 标定后(默认)
    python models/verify_calib.py --raw      # 未标定的纯结构估算(= DSE_RAW=1),看标定前后对比
    python models/verify_calib.py --both     # 两列并排

本文件里的每一个 measured 数都是 在【交付 bit】上跑出来的【原始拍数】(不是 ms:
  打印的 ms 受 CYC_PER_MS 污染,见 docs/archive/6模型延迟汇总-ZCU102-2026-08-14.md 的铁律)。
  取数方式 = 硬件性能计数器(CNN 的 conv_cyc/dw_cyc/pool_cyc,reg34-37/reg25)或固件里
  csrr mcycle 括住单个算子调用(transformer),两者都与同一次运行的总拍数自校验(见各 raw 行)。
  golden 判据同时通过:DeiT top-1 cls=258 logit 8.76;Qwen 8 token 12095,13,1084,374,279,7772,3283,304。

这些数据点各自是【一个形状 + 一个交付档】。标定的规矩(dse.py 的 CALIB 段有同样说明):
  ≥2 个独立形状 → 改结构式/带宽参数;只有 1 个 → 一个系数,并写明测的是哪个配置。
"""
import argparse, io, json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, ValueError):
    pass

# ============================ 交付档(与各 bit 的 synth define 一致)============================
#   CNN  : build_cnn_from_src.tcl / build_cnn_dw.tcl -> TOUT_T32 + CI8_TIN_T32 + DRAM_WIDE(256)
#   LLM  : zcu102_deit_from_src_mo.bit / zcu102_llm_from_src_mo.bit -> TOUT16 + DRAM_WIDE(256)
CFG = {
    #   VGG16 的锚点是在 **32×32(Tin=32)** 那颗 bit 上量的。`deploy vgg16`
    #     默认已切到 DSE 搜出来的 64×32(Tin=64,8.23ms),32×32 那档保留为 `deploy vgg16_t32` ——
    #     本表这组拍数属于后者,别当成 64×32 的实测。
    #     buf = 固件的 WT_CACHE_BYTES(acc_vgg16_pc_t32.c 默认 256 KB)。复用激活时流量与批数无关,
    #     但卷积式里每批有调用开销,批数(由 buf 定)会影响这条锚点,所以 buf 必须和固件一致。
    "vgg16":       dict(tout=32, tin=32, buf=1 << 18, ddw=256, reuse=(False, True)),   # -DDATREUSE=1
    "mobilenetv2": dict(tout=32, tin=32, buf=1 << 17, ddw=256, reuse=(False, False)),
    #   split_to:板上 acc_deit 的投影计数器(PEM,只包 GEMM 的等待)不含归约切段的部分和加,它们记在 elemadd 里;
    #     DSE 把部分和加算在投影层(返回值的 split_add),对账时挪到 elemadd。GPT-2 / Qwen / Gemma 的投影计数器包着整次 mvm_f2w,不用挪。
    "deit_small":  dict(tout=16, tin=16, buf=1 << 14, ddw=256, reuse=(False, False), split_to="elemadd"),
    "qwen_decode": dict(tout=16, tin=16, buf=1 << 14, ddw=256, reuse=(False, False)),
    #   ResNet20:只有整模型实测(板上固件没有逐算子计数器),所以它只参与整模型那张表。
    "resnet20":    dict(tout=32, tin=32, buf=1 << 17, ddw=256, reuse=(False, False)),
    #   ResNet-50 两档(交付清单 resnet50 / resnet50_t32,生成的固件从每条带第 2 批起复用激活)。
    #     层表都是 nets/resnet50.json(stem 标了 im2col,和板上一样按 1×1 跑)。
    "resnet50":     dict(net="resnet50", tout=32, tin=64, buf=1 << 20, ddw=256, reuse=(False, True)),
    "resnet50_t32": dict(net="resnet50", tout=32, tin=32, buf=1 << 18, ddw=256, reuse=(False, True)),
    #   GPT-2 / Gemma 的 decode 锚点:
    #     都跑 Tout16 的 from_src_mo bit、DRAM_DW=256,与 qwen_decode 同档。
    "gpt2_decode":  dict(tout=16, tin=16, buf=1 << 14, ddw=256, reuse=(False, False)),
    "gemma_decode": dict(tout=16, tin=16, buf=1 << 14, ddw=256, reuse=(False, False)),
    #   prefill 一档(T=63):DSE 规格/报告印的就是这一档。
    "gpt2_prefill":  dict(tout=16, tin=16, buf=1 << 14, ddw=256, reuse=(False, False)),
    "gemma_prefill": dict(tout=16, tin=16, buf=1 << 14, ddw=256, reuse=(False, False)),
    #   Tout 8 的 LLM bit(历史:混合平台的 build_llm_t8.tcl 上量的,该脚本 2026-12-09 删了,纯 PS 版是 build_llm_t8_pso.tcl;DRAM 仍 256 位 → 矩阵口 128 位要过升宽转换器)。
    #     decode 三项用来定 dse.CAL_UPSIZE_L;T=5 的 prefill 是留出的(投影部分)。
    "gpt2_decode_t8":   dict(tout=8, tin=8, buf=1 << 14, ddw=256, reuse=(False, False)),
    "gpt2_prefill5_t8": dict(tout=8, tin=8, buf=1 << 14, ddw=256, reuse=(False, False)),
}

#   只有整模型实测、没有逐算子拆分的模型(逐算子表跳过它们)
TOTAL_ONLY = {"resnet20"}

# ============================ 板上实测(原始拍数 @100MHz)============================
#   每条锚点的来源(bit、固件、原始计数行、数据文件)写在 MEAS 里那一条上面;CNN 的 TCLKRAW 是 NRUN 张的和,/NRUN = 每张。
#   DeiT-S —— 纯 PS 的 zcu102_deit_pso.bit(B5 最终 head 0a148c5f 重建)+ acc_deit(交付 defs + -DPROF -DPROF_SPLIT -DCYC_PER_MS=1),
#     (formal/board/data-2026-12-06/b5cnn/dse_deit_prof_split_cyc.txt):
#     [PROF tot=28156004 || ACC 90%: mvm=18795391 ln=301916 elem=1807654 softmax=675453 || CPU 9%=2664230
#      [SPLIT proj(=mvm-attn)=18795391 attn(QK^T+AV)=3180145 gelu=731215 elemadd=1807654]]
#     6 项 + CPU = 28,156,004 = tot(自校验闭合)。
MEAS = {
    #   CNN 的锚点全部是纯 PS 平台、B5 最终 head 重建的 bit 上的数(每张图):
    #     VGG-16 32×32:cnn_pso_p32 + acc_vgg16_pc_t32(-DDATREUSE=1 -DPROF -DCYC_PER_MS=100000 -DHW_CNT,NRUN=2)
    #       [TCLKRAW tot_cyc=1914761 conv_cyc=1744673 pool_cyc=37838 NRUN=2](formal/board/data-2026-12-06/calib/vgg16_p32_hwcnt_lostdirty.txt;
    #       那一次的逐层计数器读了 0,见 §5.4.11,但总拍数照常),2/2 逐字节。
    #     MobileNetV2:cnn_pso_pdw + 交付固件 mbv2_vpad,[TCLKRAW tot_cyc=1200187 conv_cyc=788022 pool_cyc=11861 dw_cyc=280100 NRUN=1]
    #       (b5cnn/board_mobilenetv2.txt),pred=217。
    #     ResNet-50 64×32 / 32×32:交付固件(-DPROF,NRUN=2),b5cnn/board_resnet50.txt、board_resnet50_t32.txt:
    #       [TCLKRAW tot_cyc=8769940 conv_cyc=7907547 pool_cyc=285975 NRUN=2]、[TCLKRAW tot_cyc=12341232 conv_cyc=11433510 pool_cyc=283742 NRUN=2]
    "vgg16":       {"conv": 872337, "pool": 18919, "_total": 957381},
    "mobilenetv2": {"conv": 788022, "dw": 280100, "pool": 11861, "_total": 1200187},
    "resnet50":     {"conv": 3953774, "pool": 142988, "_total": 4384970},
    "resnet50_t32": {"conv": 5716755, "pool": 141871, "_total": 6170616},
    "deit_small":  {"proj": 18795391, "attn": 3180145, "gelu": 731215, "elemadd": 1807654,
                    "softmax": 675453, "ln": 301916, "_glue": 2664230, "_total": 28156004},
    #   Qwen2.5-0.5B decode —— 纯 PS 平台、B5 最终 head 的 llm_pso + acc_qwen(交付 defs + -DPROF),第一个生成 token
    #     (formal/board/data-2026-12-06/calib/qwen_prof_llm_pso.txt):
    #     [RAWcyc tot=39997675 mvm=37080589 ma=3606351 mf=23155329 mh=9932966 qkav=385943 rms=85160 ... elem=145788 ...]
    "qwen_decode": {"proj_attn": 3606351, "proj_ffn": 23155329, "proj_head": 9932966,
                    "ln": 85160, "_total": 39997675},
    #   ResNet20 —— 纯 PS 的 cnn_pso_p32f + 交付固件,[2IMG ... tot_cyc=2156560 N=20](b5cnn/board_resnet20.txt)-> 107,828 拍 / 张。
    #   ⚠这个点要连着固件的优化一起读:板上固件用了**双图通道打包 + 延迟隐藏 + GAP→pool**
    #     (docs/ResNet20-roofline-2img-packing.md)。层表 nets/resnet20.json 的前 7 层标了 pack: 2
    #     (两张图沿通道打包,和交付固件一样);不标的话「卷积式低估 + 不建模打包」两件事会互相抵消,
    #     数字吻合而建模不对 ——「吻合」和「建模正确」是两回事。
    "resnet20":    {"_total": 107828},
    #   GPT-2 small decode —— 纯 PS 的 zcu102_gpt2_pso.bit(B5 最终 head)+ 交付固件 -DPROF -DTOKCYC,
    #     prompt "The meaning of life is"(T=5),第一个 decode 步 pos 5(上下文 L=6)
    #     (formal/board/data-2026-12-06/b5cnn/dse_gpt2_prof_tokcyc.txt):
    #     [RAWcyc pos=5 tot=12839904 ma=2398908 mf=4628279 mh=2986898 ln=42075 lnpoll=37498 attn=648373 ... gelu=24868 resid=6455 ...]
    #   ⚠proj_ffn = mf − gelu:FC1 那次 mvm_f2w 带 gelu=1,GELU 在这次调用内部做(逐元素引擎),
    #     所以 mf 含 GELU;DSE 的 ffn 投影不含,必须减掉。
    #   ⚠GPT-2 的交付 defs 带 -DNO_SETTLE(settle=0),而标定锚点 DeiT/Qwen 都**有** settle。
    #     所以这一条会系统性偏低 —— 见本文件末尾与 docs/DSE-逐算子标定.md 的说明,不硬凑。
    #   ⚠加速器侧计数器稳,CPU 侧不稳:四条锚点(proj_attn/proj_ffn/proj_head/ln-poll)跨固件版本差 <1%、
    #     同一二进制跨次差 <0.03%;纯 CPU 循环(argmax、token_embed)随二进制变化可差约 10%,
    #     同一二进制跨次也可差 ±57%(机理大概是代码/数据对齐,未证,不当结论)。
    #     ⇒ 拿这些计数器下结论前,先分清它在哪一侧。
    #   ⚠⚠ln 填的是 **lnpoll(poll-only)**,不是整次调用 —— Qwen/DeiT 锚点(acc_qwen.c 的 p_rms)就是 poll-only 粒度,
    #     模型也是照它标的。混粒度会得出假结论(GPT-2 整次 / poll-only 约 1.19 倍,它是 -DNO_SETTLE;
    #     Gemma 约 4.6 倍,它每次 RMSN 还带一个 cache_wb 全刷)。
    #     整次调用是物理上更完整的成本,但 DSE 不建模 cache_wb/settle → 比较用 poll-only。
    "gpt2_decode": {"proj_attn": 2398908, "proj_ffn": 4628279 - 24868, "proj_head": 2986898,
                    "ln": 37498, "_total": 12839904},
    #   GPT-2 Tout 8 —— bits_r42_494a0c8/zcu102_llm_t8.bit(历史:混合平台的 build_llm_t8.tcl,2026-12-09 删了;升宽读路改写 494a0c8,+0.120 ns)
    #     + acc_gpt2 不带 -DTOUT16、带 -DPROF;gpt2_hw.bin(Tout 8 包)JTAG 灌,4 处回读对上;
    #     不带 -DPROF 的同一份固件 20 个 token 与 golden 相同(0.283 s/token)。原始行
    #     (formal/board/data-2026-12-03/demos/r42_gpt2_t8_prof.txt):
    #     [RAWcyc-PF T=5 tot=46994362 ma=4906637 mf=25461769 mh=5899046 ln=100569 lnpoll=95891 ... gelu=15972536 ...]
    #     [RAWcyc pos=5 tot=28697201 ma=4847751 mf=12302419 mh=5898876 ln=61103 lnpoll=56282 ... gelu=2961527 ...]
    #     与 16×16 锚点同口径:proj_ffn = mf − gelu(mf 把 GELU 包在里面),ln 取 lnpoll。
    #   2026-12-09 晚起换成纯 PS 的 llm_t8_pso(12-06 在 refac 建,DRAM 256 位)+ 同一份 12-06 固件 -DPROF(两个 token 就停,
    #     407 / 262 = golden),formal/board/data-2026-12-09/board_exp/e1_gpt2_t8_prof_llm_t8_pso.txt:
    #     [RAWcyc-PF T=5 tot=53833595 ma=4978869 mf=29565666 mh=5773160 ln=128992 lnpoll=124098 ... gelu=19924828 ...]
    #     [RAWcyc pos=5 tot=28569875 ma=4779471 mf=12924845 mh=5773120 ln=80023 lnpoll=74711 ... gelu=3772379 ...]
    #     交付的全是纯 PS,混合平台那组(上面两行)在 LN 上和纯 PS 差 33% / 29%(每个通道组的拍数本来就小),
    #     和 2026-12-09 按纯 PS 锚点拟合的 LN 四参数式不是一回事(2026-12-09-board-investigations.md §2)。
    #     CAL_UPSIZE_L 仍是混合平台标的 36(纯 PS 上重标是 33,refit_constants.txt;没改,见 DSE-逐算子标定 §5.4.17)。
    "gpt2_decode_t8": {"proj_attn": 4779471, "proj_ffn": 12924845 - 3772379, "proj_head": 5773120,
                       "ln": 74711, "_total": 28569875},
    "gpt2_prefill5_t8": {"proj_attn": 4978869, "proj_ffn": 29565666 - 19924828, "proj_head": 5773160,
                         "ln": 124098, "_total": 53833595},
    #   Gemma-3-270M decode —— B5 的 gpt2_pso(交付清单用这颗,GELU 在逐元素引擎上)+ acc_gemma(交付 defs + -DPROF),pos 6
    #     (formal/board/data-2026-12-06/calib/gemma_prof_gpt2_pso.txt):
    #     [RAWcyc pos=6 tot=32212476 ma=2555208 mf=5673264 mh=13000744 ln=548435 lnpoll=144553 ...]
    #   Gemma 的 mf **不含** gelu(GELU 是 block_decode 里独立一句,不在 mvm 调用内),proj_ffn 直接取 mf。
    #   未建模的剩余以 CPU 为主:argmax(词表 262144,CPU 扫)、rope、attn、settle、kv、embed ——
    #     Gemma 的 CPU 侧占比远不是 8%,_total 只作覆盖率的分母。
    "gemma_decode": {"proj_attn": 2555208, "proj_ffn": 5673264, "proj_head": 13000744,
                     "ln": 144553, "_total": 32212476},
    # ======================= prefill(T=63)=======================
    #   GPT-2 —— B5 的 gpt2_pso + 交付 defs -DPROF -DPROMPT64,prompt 63 token
    #     (formal/board/data-2026-12-06/calib/gpt2_prof_pf64_gpt2_pso.txt;GELU 在逐元素引擎上、注意力里没有 Q 搬运):
    #     [RAWcyc-PF T=63 tot=185273185 ma=8081597 mf=16723385 mh=2988586 ln=211708 lnpoll=207070 attn=49558414 atcpu=48119100
    #      cwb=549392/n892 cwbInAttn=449521/n732 gelu=486620 ...]
    #   proj_ffn = mf − gelu(FC1 的 gelu=1 在 mvm 调用内部做)。
    #   attn_hw = attn − atcpu − cwbInAttn = 989,793:attention() 的计时里绝大部分是 CPU 重排(atcpu,
    #     arrange_kT / prefill_pad 等,每层每头各一次)和 dcache 刷(cwbInAttn);DSE 的 attn/softmax 模型
    #     只和剩下的加速器那部分比,**不是和整个 attn 比**。
    #   cache_wb(全 dcache 回写+失效)约 600 拍/次,整档只占 tot 的 0.1% 量级 ——「dcache 刷是大头」不成立。
    #
    #   ⚠attn_hw 这一条 DSE 偏低约 20%,**没调系数**,原因两条:
    #     ① CAL_ATTN_EFF=0.44 只在 DeiT 的 T=197 上标过,T=63 的矩阵(63×64×63)小得多,
    #        每算子固定开销占比高 —— 和 ln 那个「常数项其实是被冻住的表达式」同一类问题;
    #     ② 但这里只有**一个**新形状,而且板上这一个数把 QK^T/AV 的 mvm 与 softmax 混在一起
    #        (DeiT 那边是分开的两组),不足以约束任何一个系数。
    #        按本文 §3 的规矩(≥2 个独立形状才改结构式)如实登记,不硬凑。
    #        要修它得:把 attention() 里的 mvm 与 softmax 分开计,并在第二个 T 上再取一次。
    "gpt2_prefill": {"proj_attn": 8081597, "proj_ffn": 16723385 - 486620, "proj_head": 2988586,
                     "ln": 207070, "attn_hw": 989793, "_total": 185273185},
    #   Gemma —— B5 的 gpt2_pso + acc_gemma -DPROF -DPROMPT64(formal/board/data-2026-12-06/calib/gemma_prof_pf64_gpt2_pso.txt,S63 那一行):
    #     [RAWcyc-PF T=63 tot=287497918 ma=8675990 mf=20270793 mh=13003451 ln=1146326 lnpoll=763123 ...]
    #   Gemma 的 prefill 大头在 CPU(rope、kv 写回、embed、argmax;RoPE 的 cos/sin 跨层复用见 §9.45),
    #     加速器的四条锚点只占一小部分;计数器各项之和闭合到 tot(`other` 只剩 0.03% 量级)。
    "gemma_prefill": {"proj_attn": 8675990, "proj_ffn": 20270793, "proj_head": 13003451,
                      "ln": 763123, "_total": 287497918},
}
#   ⚠Qwen 的 p_elem【不入表】:那个计数器把 SwiGLU、mvm 归约的部分和补加、rope 的
#     乘/加(还与 p_rope 重复计数)混在一起,无法归到规格里的某一个算子 —— 不硬凑,如实排除。

# ============================ Qwen decode 的层表(规格是 prefill token=64,这里按实测那一档构造)
#   Qwen2.5-0.5B:D=896、24 层、NH=14/NKV=2、HD=64、FFN=4864、vocab=151936;decode = 每步 token=1。
#   固件 acc_qwen 的三个计数器正好对应:ma = q/k/v/o 投影,mf = gate/up/down,mh = lm_head。
def qwen_decode_layers():
    D, L, NH, NKV, HD, I, V = 896, 24, 14, 2, 64, 4864, 151936
    ap, ffn, head, ln = [], [], [], []
    for b in range(L):
        ap.append(dict(name="b%d_qkv" % b, type="proj", token=1, cin=D, cout=(NH + 2 * NKV) * HD))
        ap.append(dict(name="b%d_o" % b, type="proj", token=1, cin=NH * HD, cout=D))
        ffn.append(dict(name="b%d_gate" % b, type="proj", token=1, cin=D, cout=I))
        ffn.append(dict(name="b%d_up" % b, type="proj", token=1, cin=D, cout=I))
        ffn.append(dict(name="b%d_dn" % b, type="proj", token=1, cin=I, cout=D))
        ln.append(dict(name="b%d_ln1" % b, type="ln", token=1, chin=D))
        ln.append(dict(name="b%d_ln2" % b, type="ln", token=1, chin=D))
    ln.append(dict(name="ln_f", type="ln", token=1, chin=D))
    head.append(dict(name="lm_head", type="proj", token=1, cin=D, cout=V))
    return {"proj_attn": ap, "proj_ffn": ffn, "proj_head": head, "ln": ln}


# ============================ GPT-2 small decode 的层表(token=1)
#   gpt2_layout.h: D=768、12 层、NH=12、HD=64、FFN=3072、VOCAB=50257。
#   cin 带 +1:这个固件把 bias 当成第 0 号输入通道塞进 F2W 权重(set_bias_ch),
#     所以每次投影的归约长度是 D+1 / FFN+1 —— 照固件真实调用写,不按论文公式写。
#   HEAD_COUT = ceil(VOCAB/TOUT)*TOUT = 50272(-DMULTITILE 下补齐到 16 的倍数)。
def gpt2_decode_layers(T=1, TOUT=16):
    #   T / TOUT 默认 = decode、Tout 16;Tout 8 的两条锚点用 T=1 / 5、TOUT=8。
    #   T>1 时 lm_head 仍是 token=1(只对最后一个 token 求 logits,同 prefill 那张表)。
    D, L, FFN, V = 768, 12, 3072, 50257
    HEAD_COUT = ((V + TOUT - 1) // TOUT) * TOUT
    ap, ffn, head, ln = [], [], [], []
    for b in range(L):
        #   QKV 是一次融合投影(cout=3D),c_proj 一次
        ap.append(dict(name="b%d_qkv" % b, type="proj", token=T, cin=D + 1, cout=3 * D))
        ap.append(dict(name="b%d_o" % b, type="proj", token=T, cin=D + 1, cout=D))
        ffn.append(dict(name="b%d_fc1" % b, type="proj", token=T, cin=D + 1, cout=FFN))
        ffn.append(dict(name="b%d_fc2" % b, type="proj", token=T, cin=FFN + 1, cout=D))
        ln.append(dict(name="b%d_ln1" % b, type="ln", token=T, chin=D))
        ln.append(dict(name="b%d_ln2" % b, type="ln", token=T, chin=D))
    ln.append(dict(name="ln_f", type="ln", token=T, chin=D))
    head.append(dict(name="lm_head", type="proj", token=1, cin=D, cout=HEAD_COUT))
    return {"proj_attn": ap, "proj_ffn": ffn, "proj_head": head, "ln": ln}


# ============================ Gemma-3-270M decode 的层表(token=1)
#   gemma_layout.h: D=640、18 层、NH=4/NKV=1、HD=256、QD=1024、KVD=256、FFN=2048、VOCAB=262144。
#   RMSNorm 一层有 9 次调用,而且**不是同一个 chin**:
#     input / post-attn / pre-ffn / post-ffn 各 1 次(chin=D=640),
#     外加 QK-norm 的 NH+1=5 次(chin=HD=256,q 每头一次 + k 一次)。
#     只按 chin=D 算 9 次会把 ln 估高 —— 照固件真实调用分开写。
#   lm_head 的 cout=262144(词表巨大),它单独占整 token 的 30%,是这个模型的第一大项。
def gemma_decode_layers():
    D, L, NH, HD, QD, KVD, I, V = 640, 18, 4, 256, 1024, 256, 2048, 262144
    ap, ffn, head, ln = [], [], [], []
    for b in range(L):
        ap.append(dict(name="b%d_q" % b, type="proj", token=1, cin=D, cout=QD))
        ap.append(dict(name="b%d_k" % b, type="proj", token=1, cin=D, cout=KVD))
        ap.append(dict(name="b%d_v" % b, type="proj", token=1, cin=D, cout=KVD))
        ap.append(dict(name="b%d_o" % b, type="proj", token=1, cin=QD, cout=D))
        ffn.append(dict(name="b%d_gate" % b, type="proj", token=1, cin=D, cout=I))
        ffn.append(dict(name="b%d_up" % b, type="proj", token=1, cin=D, cout=I))
        ffn.append(dict(name="b%d_dn" % b, type="proj", token=1, cin=I, cout=D))
        for tag in ("in", "pa", "pf", "po"):
            ln.append(dict(name="b%d_ln_%s" % (b, tag), type="ln", token=1, chin=D))
        for h in range(NH):
            ln.append(dict(name="b%d_qn%d" % (b, h), type="ln", token=1, chin=HD))
        ln.append(dict(name="b%d_kn" % b, type="ln", token=1, chin=HD))
    ln.append(dict(name="ln_f", type="ln", token=1, chin=D))
    head.append(dict(name="lm_head", type="proj", token=1, cin=D, cout=V))
    return {"proj_attn": ap, "proj_ffn": ffn, "proj_head": head, "ln": ln}


# ============================ prefill(T=63)的层表
#   与 decode 版同结构,只把 token 从 1 换成 PF_T;**lm_head 仍是 token=1**
#   (prefill 只对最后一个 token 求 logits —— 固件里就是 feat_get(A_LN,Tt,Tt-1,c) 然后单 token mvm)。
PF_T = 63          # 固件的长 prompt 是 63(TMAX=64 留一个生成位);DSE 规格写的是 64,差 1 个 token


def gpt2_prefill_layers():
    D, L, FFN, V, TOUT = 768, 12, 3072, 50257, 16
    HEAD_COUT = ((V + TOUT - 1) // TOUT) * TOUT
    ap, ffn, head, ln = [], [], [], []
    for b in range(L):
        ap.append(dict(name="b%d_qkv" % b, type="proj", token=PF_T, cin=D + 1, cout=3 * D))
        ap.append(dict(name="b%d_o" % b, type="proj", token=PF_T, cin=D + 1, cout=D))
        ffn.append(dict(name="b%d_fc1" % b, type="proj", token=PF_T, cin=D + 1, cout=FFN))
        ffn.append(dict(name="b%d_fc2" % b, type="proj", token=PF_T, cin=FFN + 1, cout=D))
        ln.append(dict(name="b%d_ln1" % b, type="ln", token=PF_T, chin=D))
        ln.append(dict(name="b%d_ln2" % b, type="ln", token=PF_T, chin=D))
    ln.append(dict(name="ln_f", type="ln", token=PF_T, chin=D))
    head.append(dict(name="lm_head", type="proj", token=1, cin=D, cout=HEAD_COUT))
    #   attn_hw = attention() 里**在加速器上**的那三个算子,每层每头一组:
    #     QK^T(mvm: token=T, cin=HD, cout=T)/ 因果 softmax(token=T, chin=T)/ AV(mvm: token=T, cin=T, cout=HD)
    #   板上量的是 p_attn − p_atcpu(把 copy_q/arrange_kT/pad/merge_head 那 99.4% 的 CPU 活剔掉)。
    #   字段按仓库既有约定(见 models/nets/deit_small.json):mvm 用 width_in/width_out/heads,
    #   softmax 用 token/heads —— 成本模型内部自己乘 heads,所以**每层一条**,不是每头一条。
    NH, HD = 12, 64
    at = []
    for b in range(L):
        at.append(dict(name="b%d_qk" % b, type="mvm", variant="f2w", token=PF_T,
                       width_in=HD, width_out=PF_T, heads=NH, head_dim=HD))
        at.append(dict(name="b%d_sm" % b, type="softmax", token=PF_T, heads=NH))
        at.append(dict(name="b%d_av" % b, type="mvm", variant="f2w", token=PF_T,
                       width_in=PF_T, width_out=HD, heads=NH, head_dim=HD))
    return {"proj_attn": ap, "proj_ffn": ffn, "proj_head": head, "ln": ln, "attn_hw": at}


def gemma_prefill_layers():
    D, L, NH, HD, QD, KVD, I, V = 640, 18, 4, 256, 1024, 256, 2048, 262144
    ap, ffn, head, ln = [], [], [], []
    for b in range(L):
        ap.append(dict(name="b%d_q" % b, type="proj", token=PF_T, cin=D, cout=QD))
        ap.append(dict(name="b%d_k" % b, type="proj", token=PF_T, cin=D, cout=KVD))
        ap.append(dict(name="b%d_v" % b, type="proj", token=PF_T, cin=D, cout=KVD))
        ap.append(dict(name="b%d_o" % b, type="proj", token=PF_T, cin=QD, cout=D))
        ffn.append(dict(name="b%d_gate" % b, type="proj", token=PF_T, cin=D, cout=I))
        ffn.append(dict(name="b%d_up" % b, type="proj", token=PF_T, cin=D, cout=I))
        ffn.append(dict(name="b%d_dn" % b, type="proj", token=PF_T, cin=I, cout=D))
        for tag in ("in", "pa", "pf", "po"):
            ln.append(dict(name="b%d_ln_%s" % (b, tag), type="ln", token=PF_T, chin=D))
        for h in range(NH):
            ln.append(dict(name="b%d_qn%d" % (b, h), type="ln", token=PF_T, chin=HD))
        ln.append(dict(name="b%d_kn" % b, type="ln", token=PF_T, chin=HD))
    ln.append(dict(name="ln_f", type="ln", token=PF_T, chin=D))
    head.append(dict(name="lm_head", type="proj", token=1, cin=D, cout=V))
    return {"proj_attn": ap, "proj_ffn": ffn, "proj_head": head, "ln": ln}


# ============================ 算子归类(与板上计数器的语义一一对应)============================
def op_of(layer):
    t = layer["type"]
    if t == "conv" and layer.get("depthwise"):
        return "dw"
    if t in ("conv", "fc", "convres"):
        return "conv"                        # 板上 conv_cyc 把 1×1 fc 也算进 convint8
    if t == "pool":
        return "pool"
    if t == "proj":
        return "proj"
    if t in ("mvm", "mvmtrp", "mvm_trp", "mvmf2w", "mvm_f2w"):
        return "attn"                        # QK^T / AV
    if t == "elementwise":
        return "gelu" if int(layer.get("streams", 3)) == 2 else "elemadd"
    return t                                 # ln / softmax / ...


def model_ops(name, dse):
    """返回 {op: 估算拍数} + 层数统计。"""
    cfg = CFG[name]
    if name in ("qwen_decode", "gpt2_decode", "gemma_decode",
                "gpt2_prefill", "gemma_prefill", "gpt2_decode_t8", "gpt2_prefill5_t8"):
        groups = {"qwen_decode": qwen_decode_layers,
                  "gpt2_decode": gpt2_decode_layers,
                  "gemma_decode": gemma_decode_layers,
                  "gpt2_prefill": gpt2_prefill_layers,
                  "gemma_prefill": gemma_prefill_layers,
                  "gpt2_decode_t8": lambda: gpt2_decode_layers(T=1, TOUT=8),
                  "gpt2_prefill5_t8": lambda: gpt2_decode_layers(T=5, TOUT=8)}[name]()
        agg, cnt = {}, {}
        for k, layers in groups.items():
            agg[k] = sum(dse.layer_cost(l, cfg["tout"], cfg["tin"], cfg["buf"], cfg["ddw"],
                                        cfg["reuse"])["latency"] for l in layers)
            cnt[k] = len(layers)
        return agg, cnt
    spec = json.load(io.open(os.path.join(ROOT, "models", "nets", cfg.get("net", name) + ".json"), encoding="utf-8"))
    agg, cnt = {}, {}
    for l in spec["layers"]:
        k = op_of(l)
        r = dse.layer_cost(l, cfg["tout"], cfg["tin"], cfg["buf"], cfg["ddw"], cfg["reuse"])
        lat = r["latency"]
        if cfg.get("split_to") and r.get("split_add"):
            agg[cfg["split_to"]] = agg.get(cfg["split_to"], 0) + r["split_add"]
            lat -= r["split_add"]
        agg[k] = agg.get(k, 0) + lat
        cnt[k] = cnt.get(k, 0) + 1
    return agg, cnt


def run(raw):
    os.environ["DSE_RAW"] = "1" if raw else ""
    for m in [k for k in list(sys.modules) if k == "dse"]:
        del sys.modules[m]
    import dse
    assert dse.CALIB_ON == (not raw), (dse.CALIB_ON, raw)
    rows, totals = [], []
    for name in CFG:
        agg, cnt = model_ops(name, dse)
        meas = MEAS[name]
        if name not in TOTAL_ONLY:
            for op in sorted(agg):
                mv = meas.get(op)
                if mv:
                    rows.append((name, op, cnt[op], agg[op], mv, 100.0 * (agg[op] - mv) / mv))
        # 整模型。「已建模算子之和 × (1+胶水比例)」不通用:胶水比例是在 VGG/MBv2/DeiT/Qwen 上量的(6.9~10.0%),
        #   而 GPT-2/Gemma 有一半左右的 token 落在没建模的部分(argmax 扫大词表、RoPE、GELU、
        #   attention、settle…),硬套会印出 −40% 量级的**假误差**,让人以为成本模型崩了。
        #   所以报两件事:
        #     (a) 「已建模算子之和」的误差 —— 这才是成本模型本身的检验,所有模型都有意义;
        #     (b) 「整 token」误差 + **覆盖率**,并且只有覆盖率 >= COV_MIN 的模型才计入汇总。
        acc = sum(agg.values()) if name in TOTAL_ONLY else sum(v for k, v in agg.items() if k in meas)
        if name in TOTAL_ONLY:
            meas_cov = meas["_total"]
        else:
            meas_cov = sum(v for k, v in meas.items() if not k.startswith("_") and k in agg)
        cov = float(meas_cov) / meas["_total"]
        pred = acc * (1.0 + dse.CAL_GLUE_FRAC) if not raw else acc
        totals.append((name, pred, meas["_total"], 100.0 * (pred - meas["_total"]) / meas["_total"],
                       acc, meas_cov, 100.0 * (acc - meas_cov) / meas_cov, cov))
    return rows, totals


#   覆盖率门槛:低于此值时「整 token」那一行不计入汇总(4 组之和 ×胶水 无法代表整 token)
COV_MIN = 0.85   # CNN / DeiT / Qwen 的覆盖率在 0.90 上下(MobileNetV2 89.98%,0.90 会把它误排除),
                 # GPT-2/Gemma 约 50% —— 0.85 这条线把两类分得干净且不卡边界


def main():
    ap = argparse.ArgumentParser(description="复算 dse.py 逐算子标定误差")
    ap.add_argument("--raw", action="store_true", help="未标定的纯结构估算")
    ap.add_argument("--both", action="store_true", help="标定前/后并排")
    a = ap.parse_args()

    cal_rows, cal_tot = run(False)
    raw_rows, raw_tot = run(True)
    if a.raw:
        show = [(raw_rows, raw_tot, "未标定(DSE_RAW=1)")]
    elif a.both:
        show = [(raw_rows, raw_tot, "未标定(DSE_RAW=1)"), (cal_rows, cal_tot, "逐算子标定后")]
    else:
        show = [(cal_rows, cal_tot, "逐算子标定后")]

    for rows, tot, title in show:
        print("=" * 96)
        print("== %s ==" % title)
        print("%-13s %-10s %4s %14s %14s %9s" % ("模型", "算子", "层数", "DSE 估算(拍)", "板上实测(拍)", "误差"))
        for name, op, n, est, mv, err in rows:
            print("%-13s %-10s %4d %14s %14s %+8.1f%%" % (name, op, n, f"{int(est):,}", f"{mv:,}", err))
        e = [abs(r[5]) for r in rows]
        print("  逐算子 |误差|:  最大 %.1f%%   平均 %.1f%%   (%d 个算子×模型点)"
              % (max(e), sum(e) / len(e), len(e)))
        print("  【已建模算子之和】误差(成本模型本身的检验;只列有逐算子拆分的模型 ——")
        print("    ResNet-20 板上固件没有逐算子计数器,它的「已建模之和」会拿全算子和去比含 CPU")
        print("    胶水的整 token,不是同一件事,所以只出现在下面那张整 token 表里):")
        for name, pred, mv, err, acc, mcov, errc, cov in tot:
            if name in TOTAL_ONLY:
                continue
            print("    %-13s 预测 %14s   板上 %14s   %+7.1f%%   覆盖 tot 的 %5.1f%%"
                  % (name, f"{int(acc):,}", f"{mcov:,}", errc, 100 * cov))
        ec = [abs(t[6]) for t in tot if t[0] not in TOTAL_ONLY]
        print("    -> |误差| 最大 %.1f%%   平均 %.1f%%" % (max(ec), sum(ec) / len(ec)))
        print("  【整 token】误差 = 已建模算子之和 × (1+CPU 胶水 %.0f%%):"
              % (100 * __import__("dse").CAL_GLUE_FRAC))
        hi = [t for t in tot if t[7] >= COV_MIN]
        lo = [t for t in tot if t[7] < COV_MIN]
        for name, pred, mv, err, acc, mcov, errc, cov in hi:
            print("    %-13s 预测 %14s   板上 %14s   %+7.1f%%" % (name, f"{int(pred):,}", f"{mv:,}", err))
        et = [abs(t[3]) for t in hi]
        if et:
            print("    -> 覆盖率>=%.0f%% 的 %d 个模型:|误差| 最大 %.1f%%   平均 %.1f%%"
                  % (100 * COV_MIN, len(hi), max(et), sum(et) / len(et)))
        for name, pred, mv, err, acc, mcov, errc, cov in lo:
            print("    %-13s ★不计入:覆盖率只有 %.1f%% —— 这个模型 %.1f%% 的 token 在没建模的部分"
                  % (name, 100 * cov, 100 * (1 - cov)))
            print("    %-13s   (硬套 %.0f%% 胶水会印成 %+.1f%%,那是口径错不是模型错)"
                  % ("", 100 * __import__("dse").CAL_GLUE_FRAC, err))
    if a.both or not a.raw:
        print("=" * 96)
        print("早期稿件写过 FPGA 延迟估算误差 2.1%–8.8%;现在的论文不报这个数,以上表「逐算子标定后」的实测为准。")
        buf_section()
        mx_section()


# ============================ 同一颗阵列上换权重缓存:DSE 的排序要和板上一致 ============================
#   (formal/board/data-2026-12-07/cachefix/,同一次上电、同一份固件源码只差 -DWT_CACHE_BYTES,130 张逐字节):
#     zcu102_cnn_pso_p64.bit(1 MB)    [TCLKRAW tot_cyc=108960045 conv_cyc=103356732 pool_cyc=2476759 NRUN=130]
#     zcu102_cnn_pso_p64b512.bit(512 KB)[TCLKRAW tot_cyc=113811028 conv_cyc=107225291 pool_cyc=2474831 NRUN=130]
#   留出(没进拟合):PL 平台上同一颗 64×32 + 1 MB bit,固件按 256 KB / 1 MB 切批,卷积 824,904 / 756,169 拍 / 张
#     (docs/DSE-逐算子标定.md §1.8;平台不同,只比两档的比值)。
#   这不进上面的逐算子 / 整模型误差表(那两张表的点数是论文 Table IV 的口径),单独看「缓存大小的排序对不对」。
MEAS_BUF = {(1 << 20): 103356732 / 130, (1 << 19): 107225291 / 130}
MEAS_BUF_HOLDOUT = ((1 << 18), (1 << 20), 824904 / 756169)


def buf_section():
    dse = _dse_calibrated()
    L = [l for l in dse._load_spec(os.path.join(ROOT, "models", "nets", "vgg16.json"), "vgg16")["layers"]
         if dse._normalize_layer_type(l)[1] == "conv"]

    def conv(buf):
        return sum(min(dse.layer_cost(l, 32, 64, buf, 256, r)["latency"] for r in ((False, False), (False, True))) for l in L)
    print("== 同一颗 64×32 bit 上换权重缓存:VGG-16 卷积(每张图;DSE 的排序要和板上一致)==")
    est = {b: conv(b) for b in dse.BUF_CHOICES}
    for b, mv in sorted(MEAS_BUF.items(), reverse=True):
        print("   %-7s DSE %10s   板上 %10s   %+6.1f%%" % (dse._kb(b), f"{est[b]:,}", f"{int(mv):,}", (est[b] - mv) / mv * 100))
    r_b = MEAS_BUF[1 << 19] / MEAS_BUF[1 << 20]
    r_d = est[1 << 19] / est[1 << 20]
    lo, hi, r_h = MEAS_BUF_HOLDOUT
    r_hd = est[lo] / est[hi]
    print("   512 KB / 1 MB:板上 %.3f,DSE %.3f%s" % (r_b, r_d, "" if (r_b > 1) == (r_d > 1) else "   ★排序和板上相反"))
    print("   留出 256 KB / 1 MB(2026-12-02 PL 平台):板上 %.3f,DSE %.3f%s" % (r_h, r_hd, "" if (r_h > 1) == (r_hd > 1) else "   ★排序和板上相反"))
    print("   DSE 各档:%s;最快 %s" % (",".join("%s %s" % (dse._kb(b), f"{v:,}") for b, v in sorted(est.items())),
                                    dse._kb(min(est, key=est.get))))


# ============================ MX 算子(GEMM/MX)的权重流模型 ============================
#   板上数字:zcu102_llm_mx.bit + acc_qwen.c -DMXW,Qwen2.5-0.5B 每个 token 的分段周期(测时版固件),
#     docs/MX算子-设计与验证.md §板上结果(全 MXINT8:注意力投影 164 万、FFN 1,020 万、lm_head 441 万)与
#     docs/archive/MX-4位权重实验-2026-11-24.md §6(gate/up MXFP4 + GPTQ:FFN 693 万)。文档里是万位取整的数,误差在 ±0.3% 以内。
#   固件的调用结构:每层 q / k / v / o 各调一次(注意力 4 次)、gate / up / down 各一次,lm_head 一次。
#   标定用全 MXINT8 的三段(定 CAL_MX_CALL;CAL_MX_EFF = 1 是按字节数核对出来的,不是拟合),MXFP4 那次上板留出不参与。
#   2026-12-09 起标定的三段换成交付的纯 PS bit llm_mx_pso(8 行,256 位读)+ acc_qwen -DMXW -DPROF,解码 7 行里总数居中那一行(tot = 19,275,756):
#     formal/board/data-2026-12-09/board_exp/e1_qwen_mx_prof_llm_mx_pso_8row.log(分支 mx512d 8b6b8dad,refit_constants.py / .txt)。
#     原来那组(混合平台 llm_mx.bit:164 万 / 1,020 万 / 441 万)在纯 PS 上注意力投影少 4.4%,其余两段差 0.1% 以内。
#     MXFP4 的留出仍是混合平台那次(纯 PS 上没有再量)。
#   2026-12-09 晚:标定量换成 MX 算子本身 —— 同一颗 llm_mx_pso 上的 -DQKAVSPLIT 测时版(formal/board/data-2026-12-09/board_inv/
#     i1_qwen_mx_qkav_llm_mx_pso.txt,总数居中那一行 gen id=279)的 ima / imf / imh = 三个投影窗口里进 p_mvm 的拍数。
#     窗口(上面那组 1,567,037 / 10,198,852 / 4,406,644)里注意力投影还包着 72 次 q / k / v 偏置加(约 10.9 万拍,
#     偏置加的引擎时间层表里另有逐元素层、前后的刷写进 CPU 常数),所以 CAL_MX_CALL 1340 → 310(qkav_split.py)。
MEAS_MX = {"attn": 1459415, "ffn": 10191910, "head": 4406578}
MEAS_MX_HOLDOUT = {"ffn": 6930000}


def qwen_mx_layers():
    D, L, NH, NKV, HD, I, V = 896, 24, 14, 2, 64, 4864, 151936
    attn, ffn = [], []
    for b in range(L):
        for nm, ci, co in (("q", D, NH * HD), ("k", D, NKV * HD), ("v", D, NKV * HD), ("o", NH * HD, D)):
            attn.append(dict(name="b%d_%s" % (b, nm), cls="attn", cin=ci, cout=co))
        for nm, ci, co, cl in (("gate", D, I, "gu"), ("up", D, I, "gu"), ("dn", I, D, "down")):
            ffn.append(dict(name="b%d_%s" % (b, nm), cls=cl, cin=ci, cout=co))
    head = [dict(name="lm_head", cls="head", cin=D, cout=V)]
    return {"attn": attn, "ffn": ffn, "head": head}


def _dse_calibrated():
    """main() 最后载入的是 DSE_RAW=1 的那份 dse;MX 两段要标定版,重新载入一次。"""
    os.environ["DSE_RAW"] = ""
    sys.modules.pop("dse", None)
    import dse
    assert dse.CALIB_ON
    return dse


def mx_section():
    dse = _dse_calibrated()
    tier = dse.mx_tiers(16)[0]
    g = qwen_mx_layers()

    def est(layers, fmt_of):
        return sum(dse.mx_proj_cycles(l["cin"], l["cout"], 1, fmt_of(l), tier) for l in layers)

    print("=" * 96)
    print("== MX 算子(GEMM/MX)权重流模型:Qwen2.5-0.5B 解码每 token,标定 llm_mx_pso(纯 PS)/ 留出 llm_mx.bit ==")
    print("   每行权重 = ⌈K·位宽/256⌉ 数据拍 + 缩放拍,每拍一拍(CAL_MX_EFF=%.2f);每次调用 +%d 拍(CAL_MX_CALL);激活量化 K/16 拍"
          % (dse.CAL_MX_EFF, dse.CAL_MX_CALL))
    errs = []
    for k in ("attn", "ffn", "head"):
        e = est(g[k], lambda l: "mxint8")
        err = 100.0 * (e - MEAS_MX[k]) / MEAS_MX[k]
        errs.append(abs(err))
        print("   标定 全 MXINT8 %-5s 估 %12s  板上 %12s  %+6.2f%%" % (k, f"{e:,}", f"{MEAS_MX[k]:,}", err))
    e = est(g["ffn"], lambda l: "mxfp4" if l["cls"] == "gu" else "mxint8")
    hold = 100.0 * (e - MEAS_MX_HOLDOUT["ffn"]) / MEAS_MX_HOLDOUT["ffn"]
    print("   留出 gate/up MXFP4 ffn   估 %12s  板上 %12s  %+6.2f%%" % (f"{e:,}", f"{MEAS_MX_HOLDOUT['ffn']:,}", hold))
    print("  MX 标定 |误差| 最大 %.1f%%;留出(MXFP4 gate/up)%+.1f%%" % (max(errs), hold))
    mx_token_section()


#   整 token 对账:DSE 对层表(models/nets/*.json)「解码每 token」的估计,逐项对板上测时版固件的计数器。
#   DSE 这边用 dse._Evaluator 的 decode 看法(和报告里「解码」那一行同一个函数),上下文取板上测的那一步;
#   CPU 一项是层表 cpu_per_token 里的板上实测常数(不是估计,对账表里照抄,标「实测常数」)。
#   ① Qwen2.5-0.5B 全 MXINT8:B5 的 llm_mx_pso + acc_qwen -DMXW -DPROF(formal/board/data-2026-12-06/calib/qwenmx_prof_llm_mx_pso.txt),
#      提示词 5 个 token,生成的 7 个 token 位置 5..11,[RAWcyc] 七行里总数居中的那一行(gen id=279;各项加起来正好等于总数)。
#      计数器(acc_qwen.c forward_decode):ma = q/k/v/o,mf = gate/up/down,mh = lm_head,qkav = QKᵀ / softmax / AV,
#      elem = 逐元素引擎每次调用的等待,rms = 等 RMSNorm;rope / argmax / resid / other 是 CPU(进 cpu_per_token)。
#   ② GPT-2 small FP16:B5 最终 head 重建的纯 PS bit zcu102_gpt2_pso.bit + 交付固件加 -DPROF -DTOKCYC,pos 5(上下文 6),
#      formal/board/data-2026-12-06/b5cnn/dse_gpt2_prof_tokcyc.txt。GELU 在逐元素引擎上,在 FC1 那次调用里面(mf 含 gelu)。
#      attn 计数器是 attention_decode 整段:qk + sm + av(-DTOKCYC 量出 290,952)+ CPU 胶水(acpu 344,687,其中 cache_wb 315,603)。
#      刷写那一段(GPT2_ATTN_FLUSH = lc_cwb)算到 CPU 那一行,其余留在注意力那一行。
#   2026-12-09 晚起 ① 换成 board-inv 的对照测时版(交付 8 行 llm_mx_pso + acc_qwen -DMXW -DPROF,
#      formal/board/data-2026-12-09/board_inv/i1_qwen_mx_prof_ctrl_llm_mx_pso.txt,总数居中那一行 gen id=279),
#      板上各行按 -DQKAVSPLIT 直接量的口径(2026-12-09-board-investigations.md §1):
#      投影 = 窗口 − 窗口里不进 p_mvm 的时间(同一位置拆分版量的 MX_WIN_X:偏置加、刷写、写寄存器),
#      注意力 = QKᵀ / softmax / AV 的轮询拍数(拆分版 381,660,不再是 qkav = p_mvm − 窗口:那个差值里有 argmax 在 softmax 引擎上的
#      26.6 万拍、又扣掉了窗口里的偏置加),CPU = 总数减去这几行(argmax 引擎时间在这里算一次)。
MX_TOKEN_BOARD = {"ma": 1567255, "mf": 10198821, "mh": 4406626, "qkav": 536232, "elem": 55097, "rms": 85229,
                  "resid": 38714, "rope": 855619, "argmax": 266821, "other": 1264686, "tot": 19275100}
MX_WIN_X = {"ma": 109408, "mf": 7568, "mh": 58}      # 拆分版:窗口里不进 p_mvm 的拍数(注意力投影里是 72 次偏置加)
MX_ATTN_POLL = 381660                                # 拆分版:QKᵀ 98,234 + softmax 45,112 + AV 238,314
MX_TOKEN_CTX = 8
GPT2_TOKEN_BOARD = {"ma": 2398908, "mf": 4628279, "mh": 2986898, "ln": 42075, "lnpoll": 37498, "attn": 648373,
                    "gelu": 24868, "resid": 6455, "bias": 26248, "argmax": 88234, "other": 2014434, "tot": 12839904}
GPT2_TOKEN_CTX = 6
#   注意力里的 cache 刷写:同一次运行 -DTOKCYC 的 lc_cwb(attention_decode 里每个头 3 次 cache_wb + 循环后 1 次),算到 CPU 那一行
GPT2_ATTN_FLUSH = 315603


def _token_groups(dse, name, assign, tier, ctx, group_of):
    m = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "nets", name + ".json"), encoding="utf-8"))
    obj = dse.objective_of(m, "decode")
    obj["ctx"] = ctx
    ev = dse._Evaluator(m, obj)
    _, rows = ev.total("decode", 16, 16, 1 << 14, 256, assign, tier, rows=True)
    g = {}
    for L, c in rows:
        k = group_of(L)
        g[k] = g.get(k, 0) + c["latency"]
    cpu, _ = dse.cpu_per_token(m, assign)
    return g, cpu


def _print_recon(title, rows, tot_board):
    print(title)
    print("   %-40s %12s %12s %8s" % ("部分", "DSE", "板上", "误差"))
    sd = sb = 0
    for name, d, b in rows:
        sd, sb = sd + d, sb + b
        e = ("%+7.1f%%" % (100.0 * (d - b) / b)) if b else ""
        print("   %-40s %12s %12s %s" % (name, f"{d:,}", f"{b:,}", e))
    print("   %-40s %12s %12s %+7.1f%%" % ("合计", f"{sd:,}", f"{sb:,}", 100.0 * (sd - sb) / sb))
    assert sb == tot_board, (sb, tot_board)      # 板上各项加起来必须等于总数(计数器口径闭合)
    return sd, sb


def mx_token_section():
    dse = _dse_calibrated()
    b = MX_TOKEN_BOARD
    a = {"attn": "mxint8", "ffn_gu": "mxint8", "ffn_down": "mxint8", "head": "mxint8"}

    def grp(L):
        n = L["name"]
        if n == "lm_head":
            return "head"
        if L["type"] == "proj":
            return "attn" if n.split("_")[-1] in ("q", "k", "v", "o") else "ffn"
        if L["type"] in ("mvm", "softmax"):
            return "qkav"
        return "elem"
    g, cpu = _token_groups(dse, "qwen05b", a, dse.mx_tiers(16)[0], MX_TOKEN_CTX, grp)
    x = MX_WIN_X
    acc = (b["ma"] - x["ma"]) + (b["mf"] - x["mf"]) + (b["mh"] - x["mh"]) + MX_ATTN_POLL + b["elem"] + b["rms"]
    rows = [("注意力投影 q/k/v/o(MX 算子本身)", g["attn"], b["ma"] - x["ma"]),
            ("FFN gate/up/down(MX 算子本身)", g["ffn"], b["mf"] - x["mf"]),
            ("lm_head(MX 算子本身)", g["head"], b["mh"] - x["mh"]),
            ("QKᵀ / softmax / AV(矩阵算子,轮询)", g["qkav"], MX_ATTN_POLL),
            ("RMSNorm / 逐元素(bias 加、残差、silu·mul)", g["elem"], b["elem"] + b["rms"]),
            ("CPU(RoPE / argmax 含引擎 / 嵌入 / KV 写回 / 刷写;实测常数)", cpu, b["tot"] - acc)]
    sd, sb = _print_recon("== 整 token 对账 ①:Qwen2.5-0.5B 全 MXINT8,DSE 层表 qwen05b.json 的解码 vs 板上测时版(上下文 %d)==" % MX_TOKEN_CTX,
                          rows, b["tot"])
    print("  整 token 对账 Qwen MXINT8:DSE %.1f ms,板上测时版 %.1f ms(%+.1f%%);不带测时的固件主机墙钟 0.181 s/token"
          % (sd / 1e5, sb / 1e5, 100.0 * (sd - sb) / sb))

    b = GPT2_TOKEN_BOARD

    def grp2(L):
        n = L["name"]
        if n == "lm_head":
            return "head"
        if L["type"] == "proj":
            return "attn" if n.split("_")[-1] in ("qkv", "o") else "ffn"
        if L["type"] in ("mvm", "softmax"):
            return "qkav"
        if L["type"] == "ln":
            return "ln"
        return "gelu" if "gelu" in n else "res"
    g, cpu = _token_groups(dse, "gpt2_small", None, None, GPT2_TOKEN_CTX, grp2)
    rows = [("注意力投影 qkv/o", g["attn"], b["ma"]),
            ("FFN fc1/fc2(mf − gelu)", g["ffn"], b["mf"] - b["gelu"]),
            ("lm_head", g["head"], b["mh"]),
            ("LayerNorm(等待)", g["ln"], b["lnpoll"]),
            ("注意力 QKᵀ / softmax / AV(板上含段间 CPU 零碎 29 K)", g["qkav"], b["attn"] - GPT2_ATTN_FLUSH),
            ("GELU(逐元素引擎查表;板上含前后两次 cache 刷写)", g["gelu"], b["gelu"]),
            ("残差加(整次调用)", g["res"], b["resid"]),
            ("CPU(argmax / bias 通道 / LN 前后 / 注意力里的刷写 / 其它;实测常数)", cpu,
             b["tot"] - (b["ma"] + b["mf"] + b["mh"] + b["lnpoll"] + b["attn"] + b["resid"]) + GPT2_ATTN_FLUSH)]
    sd, sb = _print_recon("== 整 token 对账 ②:GPT-2 small FP16,DSE 层表 gpt2_small.json 的解码 vs 交付固件测时版(上下文 %d)==" % GPT2_TOKEN_CTX,
                          rows, b["tot"])
    print("  整 token 对账 GPT-2 FP16:DSE %.1f ms,板上测时版 %.1f ms(%+.1f%%)" % (sd / 1e5, sb / 1e5, 100.0 * (sd - sb) / sb))


if __name__ == "__main__":
    main()
