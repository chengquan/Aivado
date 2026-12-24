# build_ts_isa28.tcl  (派生自 build_stage2.tcl) —— 阶段②(DDR3+装载器)非工程模式构建,在 stage2 staging 目录跑。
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
    if {[string match "*aivado_acc_flat_pc*" $line]} { continue }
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

# BIT_DIV 用默认 24 → 50MHz/25 = 2M baud(装载 11MB 镜像 ~70s)
synth_design -top genesys2_top_ddr -part $PART \
    -verilog_define DRAM_WIDE \
    -verilog_define POOL_T8 \
    -verilog_define SOC_50MHZ \
    -verilog_define UART_BIT_DIV=49 \
    -verilog_define TOUT_T16 \
    -verilog_define DISABLE_CONVINT8 \
    -verilog_define DISABLE_CONV \
    -verilog_define s_WT_BUF_LOG2BITS=17 \
    -verilog_define ISA28 \
    -verilog_define {ISA28_WIN_BASE=32'h80000000} \
    -verilog_define {ISA28_WIN_END=32'h84000000} \
    -include_dirs $incdirs
# ★DISABLE_CONVINT8:编译期裁掉 INT8 卷积(脉动阵列,逻辑大户 ~几千 LUT)。TinyStories LLM
#   全程不用 convint8;裁掉腾出的空间用于 elem/matrix 加宽到 Tout16(否则 UTLZ-1 面积超限)。
#   aivado_acc_flat.v 中 u_convint8 换空窗 stub(CPU 误访窗口1 仍能 AXI-Lite 握手不挂死)、
#   u_rsz_1 一并裁 + b_*[1]/mem6_7/done[1] tie-off。不加本 define 则 5 算子全例化(零回归)。
# ★TOUT_T16(广播,ZCU102 正典姿势,2026-08-25 起):一个旗子经各算子 defines 的继承桥
#   fan-out 成 MX_/EL_TOUT_T16,且全局 `Tout=16 → ACC_DW=统一总线=256,soc.v 传宏使
#   u_rsz_out 恒等直通,elem/matrix 全程零降位。板级实测 62ms/token(混合姿势
#   MX_+EL_ 两旗+总线128 为 91ms——那是 Genesys 才容得下的旧姿势,ZCU102 会 elem 死锁)。
#   ★注意:生成版顶层的 MX_/EL_AXI_DAT_WIDTH 链必须带 TOUT_T* 全局兜底(生成器现版有)
#   ——flat top 比算子 defines 先编译,继承桥救不了它;老版链(else→8)广播下会重演
#   壳128/核256 截断(Synth 8-689 一查便知)。
# ★50MHz 档:MMCM 改 ÷18=50MHz(genesys2_top_ddr.v);UART_BIT_DIV=49 保持 1M baud
#   (50M/50=1M,host 仍 --baud 1000000)。全算子档回 25MHz 时删本 define(默认 24)。
# (要走 J17 免外接适配器的 BSCAN 调试,在上面加一行 -verilog_define FPGA_BSCAN_JTAG,
#  并注意该模式下 PMOD JTAG 引脚不用;OpenOCD 配置见 openocd_genesys2.cfg 注释)
report_utilization -file post_synth_util.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file post_synth_hier.rpt

opt_design
place_design -directive Explore
phys_opt_design -directive AggressiveExplore
route_design -directive Explore
phys_opt_design -directive AggressiveExplore
report_utilization    -file ts_isa28_util.rpt
report_timing_summary -file ts_isa28_timing.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "INFO: post-route WNS = $wns ns"
# ★2026-10-02 补齐「每次 build 留 post-route dcp + util/timing/power」(用户硬性要求)。
#   漏了的代价:bit 出了却无法事后换角重分析时序、无法对照资源/功耗 ——
#   当年 build_cnn.tcl 只出 bit 不出 dcp 就吃过一次。守卫:scripts/check_build_artifacts.py
report_utilization    -file post_route_util_genesys2_ts_isa28.rpt
write_checkpoint -force post_route_genesys2_ts_isa28.dcp
report_power -file post_route_power_genesys2_ts_isa28.rpt
write_bitstream -force genesys2_ts_isa28.bit
puts "INFO: bitstream = [file normalize genesys2_ts_isa28.bit]"
