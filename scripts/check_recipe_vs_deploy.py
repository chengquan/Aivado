#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_recipe_vs_deploy.py —— DSE 推荐的 build recipe,要和【真正烧上板的那颗 bit】对得上。

    python scripts/check_recipe_vs_deploy.py       # 全查
    python scripts/check_recipe_vs_deploy.py -v    # 连 defines 的逐项差异一起打

为什么要有这个:`models/dse_to_build.py` 的 `build_config()` 自称
  「把 dse.py 选出的 (precision, Tout) 映射到我们**板验过的** build recipe」,而
  `models/deploy/*.json` 记的是**实际烧上板、跑出文档里那些延迟数字**的 bit。
  两处都自称权威,本检查把它们对起来。典型的指偏:transformer 模型部署的是 `_mo` 那颗
  (多笔在途 fabric),而 recipe 指向不带 `_mo` 的那颗 —— 有人把 recipe 指偏时它会红。

  差的那几个宏不是可有可无的:`build_llm_from_src_mo.tcl` 的注释写着
  「**三修缺一不可**(板级实证):只开 arb+split 两修 → GPT-2 板上 60s 静默挂死」,
  三修 = `ARB_MULTI_OUTSTANDING` / `SPLIT_MULTI_OUTSTANDING` / `XBAR_INORDER_ID`;
  再加 `RSZ_OUT_RD_PIPE=1` 才是 GPT-2 那 15% 的真凶
  (见 docs/from-src-fabric性能缺口-定位与修复.md)。照 DSE 的 recipe 建出来的 bit **能跑,
  但比交付那颗慢**(DeiT 325ms vs 305ms)—— 跟着流程走的人复现不出文档里的延迟。

判据:对每个既有 net 规格、又有部署清单的模型:
  ① `build_config()['recipe']` 那个 tcl **真正 `write_bitstream` 出来的 .bit**
     必须等于清单里 `bit` 那颗(按文件名比);
  ② 两边的 `-verilog_define` 集合必须一致;
  ③ **DSE 选的算子集(`keys`)== 真正进了那颗 bit 的算子集**。
     「bit 里有哪些算子」不是 defines 直接写的,而是【那个 tcl 用的平铺顶层例化了谁】减去
     【被条件编译关掉的】(按 define 集对 `ifdef/ifndef/elsif` 求值,见 check_operator_guards.scan_cond)。
     两边 defines 完全一致、①② 都绿时,这类不一致照样可能存在。
     ⚠ 这条只说"多/少了哪个算子",**不判断该怎么修**(加宏 / 让 build tcl 读生成工程的 rtl.f),
     那是设计决定。
  用"tcl 到底产出哪颗 bit"而不是比文件名像不像:`build_deit_from_src.tcl` 的名字是
    `build_deit_from_src_mo.tcl` 的前缀,按包含关系比会把这两颗**不同的 bit** 判成一样 ——
    而它俩差的正是上面那三个宏,也正是本检查要抓的东西。

退出码:0=通过(含"已记账"),1=有**未登记**的不一致。

负对照:把 `vit_small` 从 `KNOWN_OPEN` 里摘掉 -> 立刻变成「未登记的不一致」并 FAIL、
  exit=1。**这证明那两张登记表不是万能绿灯**:登记一条要写理由,而不写就会红。

它看不见什么:
  - 只比 recipe 产出的 bit 名与 define 集合,**不验建出来的 bit 真能跑**(那要 Vivado + 板子);
  - 不判断哪个 recipe "更好" —— 它只要求"DSE 说的"和"实际烧的"是同一件事;
  - tcl 里用环境变量追加的 define(如 `GELU_PIPE7=1 vivado ...`)不算在内,那是构建时选项。
"""
import argparse
import glob
import io
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "models"))

#   ---- 两类已登记的不一致。两类都不判失败,但**只有第一类是安静的** ----
#   第一类:**有意为之**,理由成立,不需要谁再去动它。
KNOWN_OK = {
    #   CNN 六份交付清单烧的是**纯 PS 平台**那几颗(fpga/zcu102_psddr/zcu102_cnn_pso_<档>.bit),
    #     DSE 的 CNN recipe 指纯 PS 的入口脚本 build_cnn_pso_<档>.tcl。DSE 不推荐 PL DDR4 平台,
    #     那几颗 bit 没有清单可比。
    #   2026-12-09 起 VGG-16 / ResNet-50 交付 INT4 权重(GPTQ,top-1 掉得在 0.5 个点以内;精度搜索见 models/nets/<模型>.json 的
    #     precision 段),bit 是 p64w4 / p32w4(= p64 / p32 + CONV_WT_FMT_SET=16'h0001);INT8 的四份改名成 *_int8 做对照,
    #     SPEC_EXTRA 给它们钉 weight_format = "int8",DSE 就按 INT8 选(和 INT4 之前的交付同一颗)。
    "vgg16":
        "DSE 的 recipe 是 build_cnn_pso_p64w4b512rd512.tcl(64×32 + INT4 权重档 + 512 KB + 平台 512 + 卷积 512),清单烧的是 "
        "zcu102_cnn_pso_p64w4rd512.bit(同样的阵列、权重档和读通路,1 MB),宏集比 DSE 多三个 per-channel 修复(DSE 不建模的构建侧开关,"
        "INT8 那颗也带着)。缓存:DSE 给 VGG-16 选 512 KB(估 404,806 拍 / 张),交付 1 MB(估 406,092,只差 0.3%,在模型误差以内;"
        "INT8 时板上 512 KB 反而慢 4.5%,vgg16_buf512.json),这颗 bit 和 ResNet-50 共用(ResNet-50 DSE 选的就是 1 MB),固件不用按 512 KB 重切批。"
        "要不要单给 VGG-16 建 512 KB 那颗是 owner 的选择(docs/重建清单-2026-12-09.md;2026-12-09 DSE 定稿)。",
    "resnet50":
        "recipe 和清单都是 64×32 + 1 MB + INT4 权重档 + 平台 512 + 卷积 512 那颗(zcu102_cnn_pso_p64w4rd512.bit,与 vgg16 共用,"
        "2026-12-09 DSE 定稿),宏集只多三个 per-channel 修复(DSE 不建模的构建侧开关;ResNet-50 正是靠它们才不需要固件绕开,docs/ResNet-50-上板.md)。",
    "vgg16_int8":
        "INT8 对照清单(2026-12-09 之前交付的那份,板验过的 zcu102_cnn_pso_p64.bit)。2026-12-09 DSE 定稿起 INT8 下 DSE 的 recipe 多一条"
        "卷积 512 装载(build_cnn_pso_p64rd512.tcl,清单 vgg16_rd512.json,统一重建时一起建);这份留在 256 位那颗上做对照。"
        "宏集另比 DSE 多三个 per-channel 修复(I8_PC_GRP_FROM_DAT / I8_PC_PARAM_INTERLOCK / I8_DAT_ADDR,DSE 不建模的构建侧开关)。",
    "resnet50_int8":
        "INT8 对照清单:同 vgg16_int8,留在板验过的 zcu102_cnn_pso_p64.bit 上;INT8 下 DSE 的 recipe(+ 卷积 512)是 resnet50_rd512.json。"
        "宏集另多三个 DSE 不建模的 per-channel 修复。",
    "mobilenetv2":
        "DSE 推荐融合档 build_cnn_pso_fuse.tcl(纯 PS 平台,2026-12-05 板验:融合版固件 pred=217、1,093,239 拍),"
        "交付烧的是 zcu102_cnn_pso_pdw.bit(不融合,1,198,732 拍;PL 平台上对应 zcu102_cnn_dw.bit)。"
        "owner 的决定:融合只快 8.6%(纯 PS 上 8.8%),撑不起换交付面 —— 融合那颗没有独立的 convint8 / depthwise,"
        "交付固件在上面挂死,要换固件(见 dse_to_build.py 该处注释与 docs/archive/交接-融合算子ConvDW-2026-09-13.md)。",
    "vgg16_t32":
        "这条是 VGG 的 **32×32(Tin=32)** 档的 INT4 交付(zcu102_cnn_pso_p32w4.bit = p32 + CONV_WT_FMT_SET=16'h0001),"
        "DSE 搜出来的是 Tout=32/base_Tin=64(`vgg16.json`,p64w4rd512),两者本来就不该一样。钉在 32×32 时 DSE 在 INT4 下选 512 KB + 卷积 512"
        "(估 523,908 拍 / 张;256 位装载时 512 KB 621,233、256 KB 637,030);bit 照 INT8 那颗用 256 KB、256 位装载(32×32 档是对照,"
        "2026-12-09 DSE 定稿没给它加宽装载,docs/重建清单-2026-12-09.md),和 INT8 对照的 vgg16_t32_int8 只差权重档。",
    "resnet50_t32":
        "ResNet-50 的 **32×32(Tin=32)** 档的 INT4 交付(zcu102_cnn_pso_p32w4.bit),DSE 搜出来的是 64×32(`resnet50.json`,p64w4)。"
        "钉在 32×32 时 DSE 在 INT4 下选 512 KB + 卷积 512(估 5,154,732 拍 / 张),bit 照 INT8 那颗用 256 KB、256 位装载(32×32 档是对照)。",
    "vgg16_t32_int8":
        "INT8 对照清单(2026-12-09 之前的 vgg16_t32)。"
        "这条是 VGG 的 **32×32(Tin=32)** 档(zcu102_cnn_pso_p32.bit),而 DSE 搜出来的是 Tout=32/base_Tin=64 —— "
        "那是 `vgg16_int8.json`(zcu102_cnn_pso_p64.bit),两者本来就不该一样。"
        "这一档保留是因为 `models/verify_calib.py` 里 VGG 的逐算子板级锚点就是在 32×32 上量的(PL 平台)。"
        "钉在 32×32 时 DSE 选 512 KB;2026-12-07 板上 512 KB(zcu102_cnn_pso_p32b512.bit)913,282 拍 / 张,256 KB 971,602,"
        "快 6.0%(DSE 估 5.5%)(formal/board/data-2026-12-07/buf32/)。",
    "resnet50_t32_int8":
        "INT8 对照清单(2026-12-09 之前的 resnet50_t32)。"
        "这条是 ResNet-50 的 **32×32(Tin=32)** 档(zcu102_cnn_pso_p32.bit),DSE 搜出来的是 Tout=32/base_Tin=64(清单 `resnet50_int8`)。"
        "留着它是做对照:同一份生成固件在两档阵列上都板验过;逐算子标定的 ResNet-50 逐层计数器也是在 32×32 上量的"
        "(docs/ResNet-50-上板.md、docs/DSE-逐算子标定.md §1.10)。"
        "钉在 32×32 时 DSE 选 512 KB;2026-12-07 板上 512 KB(zcu102_cnn_pso_p32b512.bit)6,155,911 拍 / 张,256 KB 6,161,915,"
        "快 0.1%(DSE 估 1.0%),方向一致(formal/board/data-2026-12-07/buf32/)。",
    "resnet20":
        "交付烧的是 `floor` 变体加卷积 512 装载那颗(zcu102_cnn_pso_p32fb64rd512.bit,2026-12-09 DSE 定稿):多一个 `POOL_AVG_FLOOR`,"
        "用来屏蔽 pool 的 round 行为,好让 GAP-on-pool 与整数参考**逐字节**一致(docs/ResNet20-roofline-2img-packing.md);也不带三个 "
        "per-channel 修复。那是**固件侧优化配套的构建开关**,DSE 不建模它,recipe 落到 build_cnn_pso_p32.tcl + recipe_note"
        "(WT_BUF_LOG2_OVR=19、ACC_CONV_WT_RD512)。DSE 选 32×32 + 64 KB + 平台 512 + 卷积 512:估 96,839 拍 / 张,256 位 100,277(快 3.4%);"
        "unified_best 的报告里 64×32 + 卷积 512 再快 0.1%(96,752),build_config 按 256 位平台选阵列(pick),读通路在 32×32 那一档重选"
        "(dse_to_build.pick_rd 的 tin)。256 位那颗(板验过)是对照 resnet20_rd256.json;64 KB 对 256 KB 的板上对照见 resnet20_buf256.json。",
    "resnet20_pc":
        "2026-12-15 起交付的 ResNet-20 逐通道 INT8(66.44%,owner 定;逐张量的 resnet20.json 留着对照)。烧的是 32×32 + 256 KB 的 "
        "zcu102_cnn_pso_p32.bit:逐通道重量化(固件 run_ci8_pcr,pc_mode = 1)要 I8_PC_GRP_FROM_DAT / I8_PC_PARAM_INTERLOCK / I8_DAT_ADDR "
        "三个 per-channel 修复,DSE 的 recipe(和 resnet20 一样:32×32 + 64 KB + 平台 512 + 卷积 512)那颗没有。DSE 不建模逐通道重量化"
        "(同 vgg16_int8 那几条「DSE 不建模的构建侧开关」),现成带这三个宏的 32×32 只有 p32;要 64 KB + 512 位装载 + 三个宏的那颗得另建,"
        "owner 没要。板上 1.559 ms/张(formal/board/data-2026-12-15/resnet20_pc/)。",
    "vgg16_rd512":
        "INT8 下 DSE 的 recipe 就是这颗(build_cnn_pso_p64rd512.tcl → zcu102_cnn_pso_p64rd512.bit,2026-12-09 DSE 定稿),"
        "宏集只多三个 DSE 不建模的 per-channel 修复(同 vgg16_int8)。",
    "resnet50_rd512":
        "同 vgg16_rd512:INT8 下 DSE 的 recipe(p64rd512),宏集只多三个 per-channel 修复。",
    "vgg16_w4_b512":
        "VGG-16 现行 DSE 的精确选择(owner 2026-12-10 定加建,docs/重建清单-2026-12-09.md §11):DSE 的 recipe 就是清单这颗 build_cnn_pso_p64w4b512rd512.tcl → "
        "zcu102_cnn_pso_p64w4b512rd512.bit(64×32 + INT4 + 512 KB + 平台 512 + 卷积 512);宏集只多三个 DSE 不建模的 per-channel 修复(同 vgg16)。",
    "vgg16_w4_rd256":
        "DSE 排序实验的研究清单(改进清单第 53 条,docs/rtl-cleanup/2026-12-10-dse-validation.md §8):SPEC_FIXED 钉了平台 256 位、1 MB 缓存,"
        "DSE 的 recipe 就是清单这颗 build_cnn_pso_p64w4.tcl → zcu102_cnn_pso_p64w4.bit;宏集只多三个 DSE 不建模的 per-channel 修复(同 vgg16)。",
    "gpt2_small":
        "FP16 对照(2026-12-09 起交付的是精度搜索选的 gpt2_small_mx.json)。DSE 定稿起 FP16 下 DSE 的 recipe 多一条 GEMM 一拍两行"
        "(build_gpt2_rd512_pso.tcl,解码估快 30%,清单 gpt2_small_rd512.json,统一重建时一起建);这份留在板验过的 256 位 zcu102_gpt2_pso.bit 上做对照。",
    "tinystories":
        "2026-12-09 PL DDR 删掉后搬到纯 PS(docs/rtl-cleanup/2026-12-09-pl-ddr-rm.md):用现成的 zcu102_deit_pso.bit,不为它另建 bit"
        "(统一重建只做一次)。DSE 定稿把 GEMM 512 放开以后,FP16 下 DSE 给 TinyStories 选 GEMM 一拍两行,DeiT / ViT 这一族没有对应的"
        "rd512 入口(DeiT / ViT 自己 FP16 不选 512);清单仍烧 256 位的 deit_pso,和 DSE 推荐差一条加宽装载,owner 要的话再加入口。",
    "gemma3_270m":
        "FP16 对照(交付的是 gemma3_270m_mx.json),同 gpt2_small:FP16 下 DSE 的 recipe 是 build_gpt2_rd512_pso.tcl(gemma3_270m_rd512.json),"
        "这份留在板验过的 zcu102_gpt2_pso.bit 上。",
    "qwen05b":
        "FP16 对照(Qwen Instruct 交付的是 MXINT8 512 的 qwen05b_mx.json)。DSE 定稿起 FP16 下 DSE 的 recipe 多一条 GEMM 一拍两行"
        "(build_llm_rd512_pso.tcl,清单 qwen05b_rd512.json,统一重建时一起建);这份留在板验过的 256 位 zcu102_llm_pso.bit 上(HF 回归等都用它)。",
    "qwen05b_base":
        "FP16 对照(Qwen base 交付的是 MXINT8 的 qwen05b_base_mx.json),同 qwen05b:FP16 下 DSE 的 recipe 是 build_llm_rd512_pso.tcl,"
        "这份留在板验过的 zcu102_llm_pso.bit 上。",
}

#   第二类:**已知、但没解决**,很可能只是陈旧。每次运行都显著打出来,不让它安静地烂掉。
#   ⚠ 这一类不是"接受",是"记账"。要么改 build_config(),要么挪进 KNOWN_OK 并写明理由。
#   这张表**为空**(2026-12-09 晚 DeiT / ViT 的窄平台短暂登记过:流式引擎的窄平台模型按协同仿真重标以后 DSE 改回 256,撤掉):每个模型的 recipe 与交付 bit 都对得上(2026-12-09 研究用的三份 MX 清单短暂登记过:读口位宽没跟上交付,当天跟上后撤掉)(transformer 指 `build_deit_from_src_mo.tcl` /
#     `build_llm_from_src_mo.tcl`;vgg16 走以前的 t64 大权重缓存那份,宏集逐字一致 —— 这几份 2026-12-09 随 PL DDR4 平台删了)。
#   不再命中的条目不能留在表里:留着它,本检查就对"把 recipe 又指回非 _mo"失明
#     (负对照会被当成"已记账"吞掉)。死条目 = 永绿灯。
#   pool 不进 transformer bit:pool_shell 包在 `ifdef ACC_TOP_5OP` 下,那个宏只有
#     `tb/tb_soc_pool/build.sh` 定义、所有 build tcl 都没有;算子集判据按 define 集求值,不会误报。
KNOWN_OPEN = {}
KNOWN_OPEN_NOTE = [
    "共同点:照 DSE 推荐的 recipe 建出来的 bit,和交付/跑出文档里那些数字的**不是同一颗**。",
    "也就是说:**跟着流程走的人复现不出文档里的数字**。每条的具体差别写在 KNOWN_OPEN 里。",
    "改不改、怎么改(换 recipe,还是把交付 bit 的宏并进 build_config)需要 owner 定,"
    "所以这里只记账、不擅自改映射。见 docs/TODO.md 的 Open bugs。",
]

#   平铺顶层里的模块名 -> DSE `keys` 用的算子名(两边命名不同,显式对一次)
OP_OF_MODULE = {
    "conv_shell": "conv", "conv_shell": "convint8",
    "elem_group": "elem", "matrix_group": "matrix", "pool_shell": "pool",   # B4:elem / matrix 是组
    "dw_shell": "depthwise", "convdw_shell": "convdw", "mx_shell": "mx",
}

#   net 规格与部署清单不同名时的对应
SPEC_ALIAS = {"vgg16_t32": "vgg16",
              "resnet50_t32": "resnet50",   # 同一个 ResNet-50 的 32×32 档(清单 resnet50 是 DSE 选的 64×32)
              "vgg16_int8": "vgg16",        # INT8 对照(2026-12-09 之前交付的),规格上再加 SPEC_EXTRA 的 weight_format
              "resnet50_int8": "resnet50",
              "vgg16_t32_int8": "vgg16",
              "resnet50_t32_int8": "resnet50",
              "qwen05b_base": "qwen05b",   # 同一结构、只换权重(aivado new 出的 base 版),bit 与 qwen05b 相同
              "qwen05b_mx": "qwen05b",     # 同一个 Qwen,MXINT8 权重:规格上再加 SPEC_EXTRA 的字段
              "mx_selftest_nv": "qwen05b", # B6-2:编进 NVFP4 的那颗 = Qwen 选了 MXINT8 + NVFP4 时 DSE 推荐的 bit
              "mx_selftest_f6": "qwen05b", # B6-3:编进 MXFP6 E2M3 的那颗 = Qwen 选了 MXINT8 + MXFP6 E2M3 时 DSE 推荐的 bit
              "qwen05b_mx_nv4": "qwen05b", # B6-2:Qwen 的 gate/up 用 NVFP4,其余 MXINT8(同 mx_selftest_nv 那颗)
              #   改进清单第 28 条:每个模型按精度容差交付最快的那档精度。规格(层表)不变,清单另加
              #   weight_format "dse"(SPEC_EXTRA):每类投影的格式由层表 precision 段的 DSE 精度搜索选
              "gpt2_small_mx": "gpt2_small", "gemma3_270m_mx": "gemma3_270m",
              "deit_small_mx": "deit_small", "vit_small_mx": "vit_small",
              "qwen05b_base_mx": "qwen05b_base",   # base 的 precision 段用它自己的 ppl(qwen05b_base.json)
              #   2026-12-09 DSE 定稿:宽装载缺省可选以后,FP16 / INT8 下 DSE 的 recipe 就是原来那几份研究清单的 bit
              "gpt2_small_rd512": "gpt2_small", "gemma3_270m_rd512": "gemma3_270m", "qwen05b_rd512": "qwen05b",
              "vgg16_rd512": "vgg16", "resnet50_rd512": "resnet50",
              #   2026-12-10 DSE 硬件排序实验(改进清单第 53 条)的研究清单:同一个模型,钉住的硬件见 SPEC_FIXED
              "vgg16_w4_rd256": "vgg16", "deit_small_mx256": "deit_small",
              #   2026-12-10 owner 定加建:VGG-16 现行 DSE 的精确选择(512 KB),规格不变、不钉硬件
              "vgg16_w4_b512": "vgg16",
              "gpt2_small_mx256": "gpt2_small", "gpt2_small_p64": "gpt2_small", "gpt2_small_rd512_p64": "gpt2_small",
              "gpt2_small_mx_p64": "gpt2_small", "gpt2_small_mx256_p64": "gpt2_small",
              "resnet20_pc": "resnet20"}     # 2026-12-15:同一个 ResNet-20,INT8 逐通道权重(KNOWN_OK 里写了为什么烧 p32)
#   清单相对它的 net 规格多出的字段(规格文件本身不动)
#   mx_selftest_nv 这一条防的是:build tcl 漏了 MX_WT_FMT_SET 时建出来的是交付掩码的 bit;
#     对上 DSE 的宏集(dse_to_build 会写 MX_WT_FMT_SET=16'h3080)就能拦住。
SPEC_EXTRA = {"qwen05b_mx": {"weight_format": "mxint8"},
              "vgg16_int8": {"weight_format": "int8"},          # 钉 INT8:不钉时精度搜索选 INT4(交付的 vgg16 / resnet50)
              "resnet50_int8": {"weight_format": "int8"},
              "vgg16_t32_int8": {"weight_format": "int8"},
              "resnet50_t32_int8": {"weight_format": "int8"},
              "mx_selftest_nv": {"weight_format": ["mxint8", "nvfp4"]},
              "mx_selftest_f6": {"weight_format": ["mxint8", "mxfp6_e2m3"]},
              "qwen05b_mx_nv4": {"weight_format": ["mxint8", "nvfp4"]},
              "gpt2_small_mx": {"weight_format": "dse"}, "gemma3_270m_mx": {"weight_format": "dse"},
              "deit_small_mx": {"weight_format": "dse"}, "vit_small_mx": {"weight_format": "dse"},
              "qwen05b_base_mx": {"weight_format": "dse"},
              "vgg16_rd512": {"weight_format": "int8"}, "resnet50_rd512": {"weight_format": "int8"},
              "deit_small_mx256": {"weight_format": "dse"}, "gpt2_small_mx256": {"weight_format": "dse"},
              "gpt2_small_mx_p64": {"weight_format": "dse"}, "gpt2_small_mx256_p64": {"weight_format": "dse"}}
#   清单烧的 bit 是**钉住某些硬件**时 DSE 的选择(研究清单:DSE 排序实验里排第 2、3 ... 的那几档),
#     就把钉住的硬件写在这里,build_config(规格, 钉住的硬件) 的 recipe / 宏集 / 算子集要和清单那颗逐项对上(①②③ 照常查,
#     不是豁免)。键 = dse.unified_best 的 fixed_hw(rd = 平台位宽,buf = 卷积权重缓存字节)。固件那边(规格变体的 fixed_hw)
#     要和这里相同,scripts/check_llm_fwgen.py ⑥ 核对。
SPEC_FIXED = {"vgg16_w4_rd256": {"rd": 256, "buf": 1048576},
              "deit_small_mx256": {"rd": 256}, "gpt2_small_mx256": {"rd": 256}, "gpt2_small_mx256_p64": {"rd": 256},
              "gpt2_small_p64": {"rd": 256}}


def tcl_text(path, _seen=None):
    """这个 tcl 的正文,**连同它 `source` 进来的同目录 tcl**(只跟字面文件名,`$X.tcl` 这种不跟)。

    ★为什么要跟 source:纯 PS 平台的 CNN recipe 是「入口 + 公共体」两层 ——
      `fpga/zcu102_psddr/build_cnn_pso_<档>.tcl` 只写档位和宏集,再 `source build_cnn_ps.tcl`;
      平铺顶层的白名单和 `write_bitstream` 都在公共体里。只读入口,读不出它产出哪颗 bit、用哪个顶层。
    """
    p = os.path.normpath(os.path.join(ROOT, path))
    if not os.path.exists(p):
        return None
    _seen = set() if _seen is None else _seen
    if p in _seen:
        return ""
    _seen.add(p)
    t = io.open(p, encoding="utf-8", errors="replace").read()
    parts = [t]
    for m in re.finditer(r"^[ \t]*source\s[^\n]*?([A-Za-z0-9_.-]+\.tcl)\]?[ \t]*$", t, re.M):
        sub = os.path.dirname(path) + "/" + m.group(1)
        if os.path.exists(os.path.join(ROOT, sub)):
            parts.append(tcl_text(sub, _seen))
    return "\n".join(parts)


def tcl_defines(path):
    t = tcl_text(path)
    if t is None:
        return None
    return set(re.findall(r"-verilog_define\s+([A-Za-z_][A-Za-z0-9_]*(?:=\S+)?)", t))


def tcl_flat_top(path):
    """这个 tcl 用哪个平铺顶层 —— 从它自己的白名单那行解析(`... $b ne "aivado_acc_flat*.v"`)。

    ★src/ 下三个文件都声明 `module aivado_acc_flat`,构建脚本靠这行留一个、跳过其余。
      所以"这颗 bit 的算子集"要从**它留的那个**顶层去数,不能按家族猜。
    """
    t = tcl_text(path)
    if t is None:
        return None
    m = re.search(r'ne\s+"(aivado_acc_flat[A-Za-z_]*\.v)"', t)
    #   纯 PS 平台的入口脚本把白名单写成变量:入口里 `set FLAT aivado_acc_flat_pc.v`,公共体里 `$b ne $::FLAT`
    m = m or re.search(r"^\s*set\s+FLAT\s+(aivado_acc_flat[A-Za-z_]*\.v)\s*$", t, re.M)
    return ("src/operator/" + m.group(1)) if m else None


def ops_in_bit(top_rel, defines):
    """那颗 bit 里**真有**哪些算子 = 顶层例化的 − 被 DISABLE_* 关掉的。拿不到返回 None。

    共用 check_operator_guards.py 的 ifdef 解析器,不另写一份(那边已经处理了
    `ifdef/ifndef/else/endif` 嵌套)。
    """
    top = os.path.join(ROOT, top_rel or "")
    if not top_rel or not os.path.exists(top):
        return None
    sys.path.insert(0, os.path.join(ROOT, "scripts"))
    import check_operator_guards as og
    got = set()
    #   用 scan_cond + cond_active 按**给定的 define 集真正求值**,而不是只看 DISABLE_*。
    #     只看 `ifndef DISABLE_*` 会漏掉 **opt-in** 条件 ——
    #     `aivado_acc_flat.v` 里 pool_shell 包在 `` `ifdef ACC_TOP_5OP `` 下(那个宏只有仿真台定义,
    #     所有 build tcl 都没有),所以 pool **不进任何交付 bit**,不能把它当"必进"。
    for _line, mod, conds in og.scan_cond(top):
        key = OP_OF_MODULE.get(mod)
        if key is None:
            continue
        if not og.cond_active(conds, defines):
            continue
        got.add(key)
    return got


def tcl_writes_bit(path):
    """这个 tcl 到底 write_bitstream 出哪个 .bit —— 判据用它,而不是猜文件名(见文件头)。"""
    t = tcl_text(path)
    if t is None:
        return None
    m = re.findall(r"write_bitstream[^\n]*?([A-Za-z0-9_.${}-]+\.bit)", t)
    if not m:
        return None

    #   公共体写的是 `zcu102_$TAG.bit`,TAG 由入口脚本字面给出(`set TAG  cnn_pso_p64`):按正文里**第一处**字面 set 代进去
    #     (入口排在前面;公共体里那句是 `if {![info exists TAG]} { set TAG [expr ...] }`,不是字面 set,不会被认)。
    #     代不出来就原样返回 —— 带着 `$` 的名字和清单对不上,比对会红,不会误绿。
    def _val(v):
        s = re.search(r"^[ \t]*set\s+%s\s+([A-Za-z0-9_.-]+)[ \t]*$" % re.escape(v), t, re.M)
        return s.group(1) if s else None
    return re.sub(r"\$\{?(\w+)\}?", lambda x: _val(x.group(1)) or x.group(0), m[0])


def manifest_entry(m):
    """清单 bit_build 那条命令用的构建入口(tcl 路径;读不出返回 None)。只看命令本身(三个空格前那段):
    `vivado ... -source build_x.tcl` 取 build_x.tcl;`run_cnn_ps.ps1 -Cfg c` 取 CNN 的 build_cnn_pso_c.tcl / transformer 的 build_c_pso.tcl。"""
    cmd = str(m.get("bit_build") or "").split("   ")[0]
    s = re.search(r"(build_[A-Za-z0-9_]+\.tcl)", cmd)
    if s:
        return "fpga/zcu102_psddr/" + s.group(1)
    s = re.search(r"-Cfg\s+(\w+)", cmd)
    if not s:
        return None
    for cand in ("fpga/zcu102_psddr/build_cnn_pso_%s.tcl" % s.group(1), "fpga/zcu102_psddr/build_%s_pso.tcl" % s.group(1)):
        if os.path.exists(os.path.join(ROOT, cand)):
            return cand
    return None


def check_entries():
    """④ 每份清单 bit_build 那个入口真的 write_bitstream 出清单的 bit(2026-12-09 DSE 定稿加:统一重建之前很多 bit 还不存在,
    清单标 pending-rebuild,能核对的就是「入口 → bit 名」这一段)。返回不一致的 [(清单, 说明)]。"""
    bad = []
    for f in sorted(glob.glob(os.path.join("models", "deploy", "*.json"))):
        name = os.path.basename(f)[:-5]
        if name.startswith("check_"):
            continue
        m = json.load(io.open(f, encoding="utf-8"))
        bit = os.path.basename(m.get("bit") or "")
        ent = manifest_entry(m)
        made = tcl_writes_bit(ent) if ent else None
        if not bit:
            continue
        if made != bit:
            bad.append((name, "bit_build 的入口 %s 产出 %s,清单烧的是 %s" % (ent or "(读不出)", made or "(读不出)", bit)))
        elif str(m.get("verified", "")).startswith("pending-rebuild") and m.get("bit_md5"):
            bad.append((name, "标了 pending-rebuild 却记着 bit_md5(重建后上板验过再填)"))
    return bad


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="DSE recipe == 实际烧的 bit")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    os.chdir(ROOT)
    import dse_to_build

    bad, n, hit_ok, hit_open = [], 0, [], []
    print("%-14s %-40s %s" % ("模型", "DSE 推荐 recipe", "部署清单烧的 bit"))
    print("-" * 96)
    for f in sorted(glob.glob(os.path.join("models", "deploy", "*.json"))):
        name = os.path.basename(f)[:-5]
        if name.startswith("check_"):
            continue
        spec_p = os.path.join("models", "nets", SPEC_ALIAS.get(name, name) + ".json")
        if not os.path.exists(spec_p):
            print("%-14s (没有对应的 net 规格,跳过)" % name)
            continue
        n += 1
        spec = json.load(io.open(spec_p, encoding="utf-8"))
        spec.update(SPEC_EXTRA.get(name, {}))
        cfg = dse_to_build.build_config(spec, SPEC_FIXED.get(name))
        rec, want = cfg["recipe"], set(cfg["defines"])
        bit = json.load(io.open(f, encoding="utf-8")).get("bit", "")
        made = tcl_writes_bit(rec)
        same = (made is not None) and (made == os.path.basename(bit))
        got = tcl_defines(rec)
        dmis = (got is not None) and (want != got)
        #   ③ 算子集:DSE 的 keys vs 那颗 bit 里真有的
        keys = set(cfg["keys"])
        top = tcl_flat_top(rec)
        inbit = ops_in_bit(top, got or set())
        omis = (inbit is not None) and (keys != inbit)
        agree = same and not dmis and not omis
        why_ok, why_open = KNOWN_OK.get(name), KNOWN_OPEN.get(name)

        mark = ""
        if not agree:
            mark = "   ⚠已记账" if why_open else ("   (有意为之)" if why_ok else "   ★未登记")
        print("%-14s %-40s %s%s" % (name, rec, bit, mark))
        if not agree and why_ok:
            hit_ok.append(name)
            print("      %s" % why_ok)
        elif not agree and why_open:
            hit_open.append(name)
            print("      ⚠ %s" % why_open)
        elif not agree and not same:
            bad.append((name, "recipe 产出的是 %s,而清单烧的是 %s"
                        % (made or "(读不出 write_bitstream)", os.path.basename(bit))))
        elif not agree and dmis:
            bad.append((name, "defines 对不上 —— DSE 多出 {%s};recipe 多出 {%s}"
                        % (",".join(sorted(want - got)) or "-",
                           ",".join(sorted(got - want)) or "-")))
        elif not agree:
            bad.append((name, "算子集对不上 —— DSE 要 {%s},bit 里实际是 {%s};"
                              "多带 {%s}%s"
                        % (",".join(sorted(keys)), ",".join(sorted(inbit)),
                           ",".join(sorted(inbit - keys)) or "-",
                           (",缺 {%s}" % ",".join(sorted(keys - inbit)))
                           if keys - inbit else "")))
        if a.verbose and got is not None:
            print("      defines: DSE 多出 %s / tcl 多出 %s"
                  % (",".join(sorted(want - got)) or "-", ",".join(sorted(got - want)) or "-"))
            if inbit is not None:
                print("      算子集: DSE 要 %s / bit 里 %s  (顶层 %s)"
                      % (",".join(sorted(keys)), ",".join(sorted(inbit)),
                         os.path.basename(top or "?")))

    print("")
    print("比了 %d 个模型:%d 处有意为之,%d 处【已知未解决】,%d 处未登记"
          % (n, len(hit_ok), len(hit_open), len(bad)))

    #   登记表自己校验 —— **不再命中任何东西的条目必须删掉**。
    #     注释拦不住人,所以由代码校验:留着陈旧的 KNOWN_OPEN 条目时,负对照(把 recipe 指回非 _mo)
    #     会**照样 PASS**,因为回归被当成"已记账"吞掉了。死条目 = 永远不会红的灯(§9.34)。
    #     修法就是删那一行,不是加豁免。
    stale = []
    for tbl, name_, hits in (("KNOWN_OK", "有意为之", hit_ok),
                             ("KNOWN_OPEN", "已知未解决", hit_open)):
        reg = KNOWN_OK if tbl == "KNOWN_OK" else KNOWN_OPEN
        dead = sorted(set(reg) - set(hits))
        for d in dead:
            stale.append((tbl, d))
    if stale:
        print("")
        print("★登记表里有【不再命中】的条目 —— 它现在只是一盏不会红的灯,删掉它:")
        for tbl, d in stale:
            print("    %-11s 里的 %r:这个模型现在 recipe 与交付 bit 是一致的(或它已不在清单里)"
                  % (tbl, d))
        print("  -> 直接把那一行从 %s 删掉。留着它,以后这个模型真出问题时本检查会沉默。"
              % ",".join(sorted({t for t, _ in stale})))
        bad = list(bad) + [("(登记表)", "%d 条陈旧条目" % len(stale))]
    if hit_open:
        print("")
        print("⚠ 已知未解决(不判失败,但每次都打出来):%s" % ",".join(hit_open))
        for line in KNOWN_OPEN_NOTE:
            print("   " + line)
    ent_bad = check_entries()
    npend = sum(1 for f in glob.glob(os.path.join("models", "deploy", "*.json"))
                if str(json.load(io.open(f, encoding="utf-8")).get("verified", "")).startswith("pending-rebuild"))
    print("")
    print("④ 清单 bit_build 的入口 → bit 名:%s(%d 份标 pending-rebuild,等 2026-12-09 统一重建,docs/重建清单-2026-12-09.md)"
          % ("全部对上" if not ent_bad else "%d 处对不上" % len(ent_bad), npend))
    bad = list(bad) + [(n, w) for n, w in ent_bad]
    if bad:
        print("")
        print("★未登记的不一致:")
        for name, why in bad:
            print("    %-14s %s" % (name, why))
        print("  -> 要么把 build_config() 指向真正交付的那颗(并同步 defines),"
              "要么登记进 KNOWN_OK / KNOWN_OPEN 并写明为什么。")
        print("FAIL")
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
