# build_llm_mx_pso.tcl —— 纯 PS 平台上的 bit(mx档):transformer 16×16 + MX 算子(8 行 × 64 路,读口一拍 512 位,Qwen MXINT8 权重)。
#   交付给:mx_selftest、qwen05b_mx。
#   MX_ROWS=8:提示里最多 8 个 token 共用一遍权重流(1 行时每个 token 把权重流读一遍),
#     见 docs/rtl-cleanup/2026-12-08-MX-rows.md。缺省 1 在 src/operator/group/matrix/MATRIX_defines.vh。
#   MX_RD_DW=512 + ACC_MX_RD512(2026-12-09 起交付,owner 决定):MX 算子读口一拍 512 位(两份乘加,docs/rtl-cleanup/2026-12-09-MX-lane.md),
#     读经 src/soc/axi_rd_2path.v 拆两条 256 位链走 PS 的 HP2 / HP3(MX_HP23 让 block design 开这两个口),写口照旧走 HP0;
#     权重包按 512 位布局打(MX_DW=512 python3 models/pack_qwen_mx.py),上板用这颗 bit 自己导出的 psu_init.tcl。
#     见 docs/多HP口-MX512-2026-12-09.md(Qwen MX 0.192 → 0.114 s/token)。
#   以前还有混合平台版 build_llm_mx.tcl(老的 256 位读口、1 行;2026-12-09 随混合平台删了)。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`
#   来核对「DSE 选的 / 实际烧的」。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_llm_mx_pso.tcl     (出 zcu102_llm_mx_pso.bit)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     mx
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
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set MX_HP23 1
set TAG  llm_mx_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
