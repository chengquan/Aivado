# build_stage2_tout16.tcl  (派生自 build_stage2.tcl) —— 阶段②(DDR3+装载器)非工程模式构建,在 stage2 staging 目录跑。
# 布局:rtl.f rtl/ fpga_rtl/{axi4_bram,axi_router2,genesys2_top_ddr}.v
#      genesys2_stage2.xdc loader_init.hex ip_repo/{mig_ddr3,axi_cdc}/*.xci
set PART xc7k325tffg900-2

set fp [open "rtl.f" r]
set rtl_files {}
while {[gets $fp line] >= 0} {
    set line [string trim $line]
    if {$line eq "" || [string match "#*" $line]} { continue }
    if {[string match "*flash_model*" $line]} { continue }
    if {[string match "*04_Perip*" $line]} { continue }
    lappend rtl_files $line
}
close $fp
read_verilog $rtl_files
read_verilog [glob fpga_rtl/*.v]

read_ip ip_repo/mig_ddr3/mig_ddr3.xci
read_ip ip_repo/axi_cdc/axi_cdc.xci

proc vh_dirs {root} {
    set dirs {}
    foreach f [glob -nocomplain -directory $root *] {
        if {[file isdirectory $f]} {
            set dirs [concat $dirs [vh_dirs $f]]
        } elseif {[string match *.vh $f] || [string match *_defs.v $f] || [string match *_defines.v $f]} {
            set d [file dirname $f]
            if {[lsearch -exact $dirs $d] < 0} { lappend dirs $d }
        }
    }
    return $dirs
}
set incdirs [vh_dirs rtl]
set_property include_dirs $incdirs [current_fileset]

read_xdc genesys2_stage2.xdc

# UART_BIT_DIV=49 → 50MHz/50 = 1M baud（host --baud 1000000；见下方 50MHz 档说明）
# ★2026-10-02 补 SOC_50MHZ:本脚本传了 UART_BIT_DIV=49(50MHz 档的值)却**不传档位宏**,
#   旁边注释让人去「手改 genesys2_top_ddr.v 的 MMCM ÷18」—— 照脚本原样跑出来是
#   **25MHz 配 49 = 500k baud**(host 要 1M,对不上),而且手改 RTL 违反「src/ 单一真相源」。
#   档位宏本来就存在,直接传它。守卫:scripts/check_mmcm_divide.py 的判据④⑤。
synth_design -top genesys2_top_ddr -part $PART \
    -verilog_define DRAM_WIDE \
    -verilog_define POOL_T8 \
    -verilog_define UART_BIT_DIV=49 \
    -verilog_define MATRIX_TOUT_T16 \
    -verilog_define EL_TOUT_T16 \
    -verilog_define DISABLE_CONVINT8 \
    -verilog_define SOC_50MHZ \
    -include_dirs $incdirs
# ★DISABLE_CONVINT8:编译期裁掉 INT8 卷积(脉动阵列,逻辑大户 ~几千 LUT)。TinyStories LLM
#   全程不用 convint8;裁掉腾出的空间用于 elem/matrix 加宽到 Tout16(否则 UTLZ-1 面积超限)。
#   aivado_acc_flat.v 中 u_convint8 换空窗 stub(CPU 误访窗口1 仍能 AXI-Lite 握手不挂死)、
#   u_rsz_1 一并裁 + b_*[1]/mem6_7/done[1] tie-off。不加本 define 则 5 算子全例化(零回归)。
# ★EL_TOUT_T16:elem(ElementWise)算子也跑 Tout16(256bit/16-lane),与 matrix 同布局。
#   用于 TinyStories reduction 分块部分和的【硬件累加】(elem 原地加,替代 CPU 软浮点,
#   顺带根治 matrix done 早报致 chunk 丢失的竞态)。elem 私有位宽 EL_AXI_DAT_WIDTH 在
#   aivado_acc_flat.v 顶层对称接线;不加本 define 则 elem 退回 Tout8,全硬件累加失效。
# ★50MHz 档:MMCM 改 ÷18=50MHz(genesys2_top_ddr.v);UART_BIT_DIV=49 保持 1M baud
#   (50M/50=1M,host 仍 --baud 1000000)。全算子档回 25MHz 时删本 define(默认 24)。
# (要走 J17 免外接适配器的 BSCAN 调试,在上面加一行 -verilog_define FPGA_BSCAN_JTAG,
#  并注意该模式下 PMOD JTAG 引脚不用;OpenOCD 配置见 openocd_genesys2.cfg 注释)
report_utilization -file post_synth_util.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file post_synth_hier.rpt

opt_design
place_design
route_design
report_utilization    -file post_route_util.rpt
report_timing_summary -file post_route_timing.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "INFO: post-route WNS = $wns ns"
# ★2026-10-02 补齐「每次 build 留 post-route dcp + util/timing/power」(用户硬性要求)。
#   漏了的代价:bit 出了却无法事后换角重分析时序、无法对照资源/功耗 ——
#   当年 build_cnn.tcl 只出 bit 不出 dcp 就吃过一次。守卫:scripts/check_build_artifacts.py
write_checkpoint -force post_route_genesys2_linux.dcp
report_power -file post_route_power_genesys2_linux.rpt
write_bitstream -force genesys2_linux.bit
puts "INFO: bitstream = [file normalize genesys2_linux.bit]"
