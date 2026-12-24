# build_cnn_pso_p32fb64.tcl —— 纯 PS 平台上的 bit(p32fb64 档):CNN 32×32 + POOL_AVG_FLOOR + 64 KB 权重缓存,不带三个修复。
#   交付给:resnet20(256 KB 的 p32f 是对照,models/deploy/resnet20_buf256.json)。重标后的 DSE 给 ResNet-20 选的是 32×32 / 64 KB
#   (没有一层要分批,五档缓存估的延迟一样,取 BRAM 最少的:估 41 个 RAMB36,256 KB 97.5 个,省 56.5 个)。
#   板上确认过「一样快」:20 张 2,153,157 对 2,152,253 拍(差 0.04%),BRAM 41 对 83.5 个 tile(formal/board/data-2026-12-07/buf32/)。
#   和 build_cnn_pso_p32f.tcl(交付给 resnet20,256 KB = RTL 缺省)只差一个宏:WT_BUF_LOG2_OVR=19
#   (2^19 位 = 64 KB = 2,048 行 × 32 字节;conv_shell.v 的 WT_BUF_LOG2BITS 是权重 SRAM 总位数的 log2),激活缓存和交付那颗一样用默认值。
#   固件不用改:交付的 acc_r20pack 每次调用整层权重一次装进来,最大的是 64→64 的 3×3 层,9×64×64 = 36,864 字节(1,152 行),装得下。
#   models/dse_to_build.py 的 CNN_RECIPES 不登记这一颗:它是 ResNet-20 的 floor 变体,别的网选 64 KB 要落到 p32 脚本 + WT_BUF_LOG2_OVR=19。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_cnn_pso_p32fb64.tcl     (出 zcu102_cnn_pso_p32fb64.bit)
#         或 powershell -File run_cnn_ps.ps1 -Cfg p32fb64(在 cnn_pso_p32fb64/ 子目录里建)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p32fb64
set FLAT    aivado_acc_flat_pc.v
set NO_CONV 0
set DEFS [list \
    -verilog_define DRAM_WIDE \
    -verilog_define TS_WIDE \
    -verilog_define CI8_NARROW_ACC \
    -verilog_define TOUT_T32 \
    -verilog_define POOL_T32 \
    -verilog_define DISABLE_CONV \
    -verilog_define DISABLE_ELEM \
    -verilog_define DISABLE_MATRIX \
    -verilog_define SOC_100MHZ \
    -verilog_define UART_BIT_DIV=99 \
    -verilog_define SPLIT_POW2_SHIFT \
    -verilog_define CI8_TIN_T32 \
    -verilog_define TIN_T32 \
    -verilog_define WT_BUF_LOG2_OVR=19 \
    -verilog_define DISABLE_DEPTHWISE \
    -verilog_define POOL_AVG_FLOOR \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  cnn_pso_p32fb64
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
