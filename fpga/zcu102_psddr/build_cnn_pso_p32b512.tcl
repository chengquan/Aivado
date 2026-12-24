# build_cnn_pso_p32b512.tcl —— 纯 PS 平台上的 bit(p32b512 档):CNN 32×32 阵列 + 512 KB 权重缓存,三个 per-channel 修复。
#   不交付;给 models/deploy/vgg16_t32_buf512.json(VGG-16)和 resnet50_t32_buf512.json(ResNet-50)。加:
#   重标后的 DSE 在 32×32 阵列上给这两个模型选的是 512 KB(VGG-16 估 869,450 拍、256 KB 920,224;ResNet-50 估 5,842,761、
#   256 KB 5,901,005),交付的 p32 那颗是 256 KB。32×32 换缓存从没在板上比过(512 KB 更快是外推),这一颗用来在板上比。
#   和 build_cnn_pso_p32.tcl(交付给 vgg16_t32、resnet50_t32,256 KB = RTL 缺省)只差一个宏:WT_BUF_LOG2_OVR=22
#   (2^22 位 = 512 KB;conv_shell.v 的 WT_BUF_LOG2BITS 是权重 SRAM 总位数的 log2),激活缓存和交付那颗一样用默认值。
#   固件要按 512 KB 切批:VGG-16 用 -DWT_CACHE_BYTES=524288,ResNet-50 用 models/fw_specs/resnet50_t32_buf512.json 生成的那份。
#   models/dse_to_build.py 的 CNN_RECIPES 没有登记这一颗(32×32 档 recipe 仍指 p32);上板比完再决定改不改。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_cnn_pso_p32b512.tcl     (出 zcu102_cnn_pso_p32b512.bit)
#         或 powershell -File run_cnn_ps.ps1 -Cfg p32b512(在 cnn_pso_p32b512/ 子目录里建)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p32b512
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
    -verilog_define WT_BUF_LOG2_OVR=22 \
    -verilog_define DISABLE_DEPTHWISE \
    -verilog_define I8_PC_GRP_FROM_DAT \
    -verilog_define I8_PC_PARAM_INTERLOCK \
    -verilog_define I8_DAT_ADDR \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  cnn_pso_p32b512
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
