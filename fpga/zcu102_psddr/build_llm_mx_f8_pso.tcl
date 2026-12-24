# build_llm_mx_f8_pso.tcl —— 纯 PS 平台上的 bit(mx_f8 档):build_llm_mx_pso.tcl 那颗 + GEMM 的 MX 档多编进 FP8 E4M3 按通道
#   (MX_WT_FMT_SET = MXINT8 | MXFP4 | FP8 E4M3 按通道 = 16'h1090;B6-4,docs/B6-逐算子精度-设计.md §2.3)。
#   研究用:还没有上板的清单;单元台 run_mx_acc.sh f8 和 mx_mac_ref.py 逐位一致。不替换交付的 mx 档:那颗的掩码是默认值,网表不变。
#   宏集与 build_llm_mx_pso.tcl 逐字相同(起含 MX_ROWS=8,阵列 8 行),只多最后一个宏。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`
#   来核对「DSE 选的 / 实际烧的」。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_llm_mx_f8_pso.tcl     (出 zcu102_llm_mx_f8_pso.bit)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
#   2026-12-09:交付的 MX 宏集换成读口 512 位(MX_RD_DW=512 + ACC_MX_RD512,读经 HP2 / HP3),这颗研究 bit 跟着换(入口 = 交付宏集 + 格式掩码);上板用它自己导出的 psu_init.tcl。
set CFG     mx_f8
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
    -verilog_define GELU_PIPE7 \
    -verilog_define MX_WT_FMT_SET=16'h1090 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set MX_HP23 1
set TAG  llm_mx_f8_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
