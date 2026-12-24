# build_deit_mx_pso.tcl —— 纯 PS 平台上的 bit(deit_mx档):DeiT 那颗(transformer 16×16,带硬件 GELU 多项式 ELEM_GELU)+ MX 算子
#   (8 行 × 64 路,读口一拍 512 位,MXINT8 / MXFP4 两种权重)。
#   交付给:deit_small_mx(全 MXINT8)、vit_small_mx(FFN 两层 MXFP4、注意力 MXINT8)(2026-12-09 改进清单第 28 条)。
#     MXFP4 本来就在交付掩码里(MX_WT_FMT_SET 缺省 = MXINT8 | MXFP4),不加面积。
#   宏集 = build_deit_pso.tcl 的宏集 + MX 的四个(ACC_MX_OP、MX_ROWS=8、MX_RD_DW=512、ACC_MX_RD512),MX_HP23 开 HP2 / HP3。
#   DSE 给 DeiT / ViT 的层表(precision 段、weight_format = "dse")推荐的就是这一颗(models/dse_to_build.py 的 MX_FAMILY_RECIPE)。
#   还没建过、没上板;权重包按 512 位布局打(MX_DW=512)。记录:docs/rtl-cleanup/2026-12-09-prec-impl.md。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`
#   来核对「DSE 选的 / 实际烧的」。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_deit_mx_pso.tcl     (出 zcu102_deit_mx_pso.bit)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板用这颗 bit 自己导出的 psu_init.tcl(开了 HP2 / HP3)。
set CFG     deit_mx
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
    -verilog_define ELEM_GELU \
    -verilog_define SOC_100MHZ \
    -verilog_define UART_BIT_DIV=99 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set MX_HP23 1
set TAG  deit_mx_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
