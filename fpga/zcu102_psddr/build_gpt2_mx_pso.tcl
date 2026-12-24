# build_gpt2_mx_pso.tcl —— 纯 PS 平台上的 bit(gpt2_mx档):GPT-2 那颗(transformer 16×16,elem 查 gelu_new 表)+ MX 算子
#   (8 行 × 64 路,读口一拍 512 位,MXINT8 / MXFP4 两种权重)。
#   交付给:gpt2_small_mx、gemma3_270m_mx(2026-12-09 改进清单第 28 条:每个模型用最快、精度又过线的格式;两者的 GELU 都是 tanh 式,
#     和 FP16 时一样共用一颗)。宏集 = build_gpt2_pso.tcl 的宏集 + build_llm_mx_pso.tcl 比 LLM 那颗多的四个
#     (ACC_MX_OP、MX_ROWS=8、MX_RD_DW=512、ACC_MX_RD512),MX_HP23 让 block design 开 HP2 / HP3(MX 读口经 axi_rd_2path 拆两路走它们)。
#   DSE 给 GPT-2 / Gemma 的层表(precision 段、weight_format = "dse")推荐的就是这一颗(models/dse_to_build.py 的 MX_FAMILY_RECIPE)。
#   还没建过、没上板;权重包按 512 位布局打(MX_DW=512)。记录:docs/rtl-cleanup/2026-12-09-prec-impl.md。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`
#   来核对「DSE 选的 / 实际烧的」。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_gpt2_mx_pso.tcl     (出 zcu102_gpt2_mx_pso.bit)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板用这颗 bit 自己导出的 psu_init.tcl(开了 HP2 / HP3)。
set CFG     gpt2_mx
set FLAT    aivado_acc_flat.v
set NO_CONV 1
set DEFS [list \
    -verilog_define DRAM_WIDE \
    -verilog_define TS_WIDE \
    -verilog_define TOUT_T16 \
    -verilog_define ACC_MAXI_DW=256 \
    -verilog_define MATRIX_TOUT_T16 \
    -verilog_define EL_TOUT_T16 \
    -verilog_define DISABLE_CONV \
    -verilog_define DISABLE_CONVINT8 \
    -verilog_define POOL_T8 \
    -verilog_define s_WT_BUF_LOG2BITS=17 \
    -verilog_define MCIF_CREDIT_2X \
    -verilog_define ACC_MX_OP \
    -verilog_define MX_ROWS=8 \
    -verilog_define MX_RD_DW=512 \
    -verilog_define ACC_MX_RD512 \
    -verilog_define ARB_MULTI_OUTSTANDING \
    -verilog_define SPLIT_MULTI_OUTSTANDING \
    -verilog_define XBAR_INORDER_ID \
    -verilog_define RSZ_OUT_RD_PIPE=1 \
    -verilog_define SOC_100MHZ \
    -verilog_define UART_BIT_DIV=99 \
    -verilog_define ELEM_GELU \
    -verilog_define ELEM_GELU_NEW \
    -verilog_define GELU_PIPE7 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set MX_HP23 1
set TAG  gpt2_mx_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
