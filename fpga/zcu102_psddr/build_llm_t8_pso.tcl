# build_llm_t8_pso.tcl —— 纯 PS 平台上的 Tout 8 transformer bit(llm_t8):build_llm_pso.tcl 去掉 TOUT_T16 / MATRIX_TOUT_T16 / EL_TOUT_T16,
#   其余宏逐字相同。不是交付 bit:只给 DSE 的 Tout 8 锚点(models/verify_calib.py 的 gpt2_decode_t8 / gpt2_prefill5_t8)在纯 PS 平台上重测用
#   (混合平台上的对应脚本 build_llm_t8.tcl 2026-12-09 删了)。DRAM 仍是 256 位,矩阵口 128 位过升宽转换器(DSE-逐算子标定 §1.7 / §1.9)。
#
#   用法:fpga/zcu102_psddr/run_cnn_ps.ps1 -Cfg llm_t8     (出 llm_t8_pso/zcu102_llm_t8_pso.bit)
set CFG     llm_t8
set FLAT    aivado_acc_flat.v
set NO_CONV 1
set DEFS [list \
    -verilog_define DRAM_WIDE \
    -verilog_define TS_WIDE \
    -verilog_define ACC_MAXI_DW=256 \
    -verilog_define DISABLE_CONV \
    -verilog_define DISABLE_CONVINT8 \
    -verilog_define POOL_T8 \
    -verilog_define s_WT_BUF_LOG2BITS=17 \
    -verilog_define MCIF_CREDIT_2X \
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
set TAG  llm_t8_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
