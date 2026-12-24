# build_gpt2_mx256_pso.tcl —— 纯 PS 平台上的 bit(gpt2_mx256 档,**研究 / 排序实验,不交付**):GPT-2 那颗(transformer 16×16,elem 查 gelu_new 表)
#   + MX 算子(8 行 × 64 路,读口一拍 **256 位**,MXINT8 / MXFP4 两种权重)。
#   = build_gpt2_mx_pso.tcl 去掉 512 位读口的两个宏(MX_RD_DW=512、ACC_MX_RD512)和 tcl 变量 MX_HP23(不开 HP2 / HP3,MX 读口走平台的 256 位),
#     其余宏逐字相同。MX_RD_DW 缺省就是 256(mx_shell),所以宏集里不写它。
#   为什么建它:DSE 硬件排序实验(改进清单第 53 条,owner 2026-12-10 选完整档;docs/rtl-cleanup/2026-12-10-dse-validation.md §8)。
#     DSE 对 GPT-2 的排序里,MX 8 行 + 读口 256 位排第 3(只比读口 512 位的交付那颗慢),是「预测接近最优」的那一档;
#     只有真建一颗才能在板上量到它(读口位宽是硬件,固件模拟不了)。行数 4 / 2 / 1 的点在这颗上用固件分批模拟(-DMX_CHUNK)。
#   跑在它上面的清单:gpt2_small_mx256、gpt2_small_mx256_p64(GPT-2 qkv / o / up / down MXINT8;权重包 models/gpt2_mx256.bin)。权重包按 256 位布局打(MX_DW=256),和 512 位那份不能互换。
#   还没建过、没上板。时序风险低:读口 256 位就是 2026-12-08 之前 llm_mx 那几颗的接法(读口 256 位、1 行那颗 WNS +0.057 ns,
#     8 行那颗 +0.136 ns);比交付的 512 位那颗少一条 axi_rd_2path 和 HP2 / HP3。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`
#   来核对「DSE 选的 / 实际烧的」。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_gpt2_mx256_pso.tcl     (出 zcu102_gpt2_mx256_pso.bit)
#         或 powershell -File run_cnn_ps.ps1 -Cfg gpt2_mx256(在 gpt2_mx256_pso/ 子目录里建,几颗并行时用它)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/load_sd_any.tcl gpt2mx2
set CFG     gpt2_mx256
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
set TAG  gpt2_mx256_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
