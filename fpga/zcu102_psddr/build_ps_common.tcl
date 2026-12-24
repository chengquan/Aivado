# build_ps_common.tcl —— PS-DDR 平台上各颗 bit 的公共体:PS 块、RTL 收集、IP、约束、实现策略。不单独交付,由入口脚本 source:
#
#   入口(都在本目录,输出 zcu102_<TAG>.bit;平台只有一种:纯 PS):
#     CNN   build_cnn_pso_p32.tcl / _p32f / _p64 / _pdw / _fuse 等(CNN 交付就是这几颗)
#           build_cnn_pso_p64rd512.tcl(研究,不交付:_p64 + 卷积权重 512 位经 HP2 / HP3,CONV_HP23)
#     LLM   build_deit_pso.tcl(DeiT / ViT / TinyStories)、build_llm_pso.tcl(Qwen)、build_gpt2_pso.tcl(GPT-2 / Gemma)、build_llm_mx_pso.tcl(Qwen MXINT8)、
#           build_llm_mx_nv_pso.tcl(同上,MX 档多编进 NVFP4)、build_llm_mx_f6_pso.tcl(同上,多编进 MXFP6 E2M3)
#           build_llm_t8_pso.tcl / build_deit_t8_pso.tcl(Tout 8 研究档,论文 Tout 8 实验 / DSE 锚点)
#     Linux build_linux_pso.tcl(板上起 biRISC-V Linux,/dev/aivado_operator + acc_demo)
#   入口只写四件事:档位名 CFG、平铺顶层 FLAT(白名单)、要不要裁掉卷积目录 NO_CONV、宏集 DEFS(逐字列出 ——
#   scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`);其余全在这里。
#   GELU_PIPE7 直接写进宏集(不靠环境变量)。
#
#   纯 PS 平台:板上不用 PL DDR4,SoC 的 0x8000_0000.. 和 0xC000_0000.. 两段都经 S_AXI_HP0 进 PS-DDR
#     (axi_cdc256 100 → 300 MHz,axi_dwconv 256 → 128 位;fpga_rtl_psonly/axi_router_psonly.v),0x8F00_0000 是装载器 ROM。
#     板级 RTL(顶层、路由、装载器 ROM axi4_bram.v)全在 fpga_rtl_psonly/,约束 zcu102_psonly.xdc。
#     PL DDR4 平台(MIG)和混合平台 2026-12-09 删掉了(改进清单 §22 第 26 条),scripts/check_no_pl_ddr.py 守着不让它回来。
#   也能直接跑本文件(只限 CNN 档):CNN_PS_CFG=<p32|p32f|p64|pdw|fuse>;宏集等从 build_cnn_pso_<档>.tcl 里取(只读它前半段,见 CNN_PS_DEFS_ONLY)。
#   输出在当前目录。几颗可以在不同目录里并行建(脚本按自己的位置找 RTL、IP、约束和 .hex;run_cnn_ps.ps1 就是这么做的)。
#   前置:先在本目录跑 gen_ips_psddr.tcl。
set HERE [file dirname [file normalize [info script]]]
if {![info exists CFG]} {
    set CFG [expr {[info exists env(CNN_PS_CFG)] ? $env(CNN_PS_CFG) : ""}]
    if {$CFG ni {p32 p32f p64 pdw fuse}} { puts "ERROR: CNN_PS_CFG 要是 p32 p32f p64 pdw fuse 之一(现在是 '$CFG')"; exit 1 }
}
#   平台只有纯 PS 一种。PLAT 变量留着只为认出旧入口 / 旧环境变量写的别的值并拒绝(不悄悄换平台)。
if {![info exists PLAT]} { set PLAT [expr {[info exists env(CNN_PS_PLAT)] ? $env(CNN_PS_PLAT) : "only"}] }
if {$PLAT ne "only"} { puts "ERROR: 只有纯 PS 平台(PLAT only);PL DDR4 / 混合平台 2026-12-09 已删(现在是 '$PLAT')"; exit 1 }
if {![info exists TAG]} { set TAG "cnn_pso_$CFG" }
if {![info exists DEFS]} {
    set CNN_PS_DEFS_ONLY 1
    source [file join $HERE build_cnn_pso_$CFG.tcl]
    unset CNN_PS_DEFS_ONLY
}
if {![info exists FLAT]}    { set FLAT aivado_acc_flat_pc.v }
if {![info exists NO_CONV]} { set NO_CONV 0 }
set TOP zcu102_top_psonly
set SYNTH_ONLY [expr {[info exists env(SYNTH_ONLY)] ? $env(SYNTH_ONLY) : 0}]

set PART xczu9eg-ffvb1156-2-e
set SRC  [file normalize [file join $HERE .. .. src]]
create_project -in_memory -part $PART
set bp [get_board_parts -quiet xilinx.com:zcu102:part0:3.4]
if {[llength $bp]==0} { set bp [lindex [lsort [get_board_parts -quiet *zcu102*]] end] }
if {$bp eq ""} { error "no ZCU102 board file" }
set_property board_part $bp [current_project]
puts "INFO: cfg = $CFG ; plat = $PLAT ; top = $TOP ; board_part = $bp ; SRC = $SRC"

# ---- PS 块:HP0 进 PS-DDR(按需再开 HP2 / HP3)----
create_bd_design ps_sys
set ps [create_bd_cell -type ip -vlnv [lindex [get_ipdefs -quiet *:zynq_ultra_ps_e:*] end] zynq_ps]
apply_bd_automation -rule xilinx.com:bd_rule:zynq_ultra_ps_e -config {apply_board_preset "1"} [get_bd_cells zynq_ps]
set_property -dict [list \
    CONFIG.PSU__USE__M_AXI_GP0 {0} CONFIG.PSU__USE__M_AXI_GP1 {0} CONFIG.PSU__USE__M_AXI_GP2 {0} \
    CONFIG.PSU__USE__S_AXI_GP2 {1} CONFIG.PSU__SAXIGP2__DATA_WIDTH {128} \
    CONFIG.PSU__USE__IRQ0 {0} CONFIG.PSU__USE__IRQ1 {0} \
    CONFIG.PSU__FPGA_PL0_ENABLE {1} CONFIG.PSU__CRL_APB__PL0_REF_CTRL__FREQMHZ {100} \
] [get_bd_cells zynq_ps]
make_bd_intf_pins_external [get_bd_intf_pins zynq_ps/S_AXI_HP0_FPD]
make_bd_pins_external      [get_bd_pins zynq_ps/saxihp0_fpd_aclk]
make_bd_pins_external      [get_bd_pins zynq_ps/pl_clk0]
make_bd_pins_external      [get_bd_pins zynq_ps/pl_resetn0]
# multi-hp 研究(入口设 MX_HP23 1,宏 ACC_MX_RD512):再开 HP2 / HP3(S_AXI_GP4 / GP5,128 位),MX 算子的 512 位读拆两路走它们;其余入口不碰这一段
# GEMM_HP23(宏 ACC_GEMM_WT_RD512,GEMM 宽装载走同一条 512 位读口)和 MX_HP23 开的是同一对口
# CONV_HP23(宏 ACC_CONV_WT_RD512,INT8 卷积的权重宽装载走同一条 512 位读口)也是同一对口
if {[info exists GEMM_HP23] && $GEMM_HP23} { set MX_HP23 1 }
if {[info exists CONV_HP23] && $CONV_HP23} { set MX_HP23 1 }
# HP23 = 平台通用的名字(models/platform_rd.json 的 tcl_vars_512,DSE 导出的 recipe 写它),也是同一对口
if {[info exists HP23] && $HP23} { set MX_HP23 1 }
if {[info exists MX_HP23] && $MX_HP23} {
    set_property -dict [list CONFIG.PSU__USE__S_AXI_GP4 {1} CONFIG.PSU__SAXIGP4__DATA_WIDTH {128} \
                             CONFIG.PSU__USE__S_AXI_GP5 {1} CONFIG.PSU__SAXIGP5__DATA_WIDTH {128}] [get_bd_cells zynq_ps]
    foreach hp {2 3} {
        make_bd_intf_pins_external [get_bd_intf_pins zynq_ps/S_AXI_HP${hp}_FPD]
        make_bd_pins_external      [get_bd_pins zynq_ps/saxihp${hp}_fpd_aclk]
    }
    assign_bd_address
    puts "INFO: block design 开了 HP2 / HP3(S_AXI_GP4 / GP5)"
}
# multi-hp 研究(入口设 WT_HP3 1,宏 ACC_WT_HP3):再开 HP3(S_AXI_GP5,128 位),矩阵组的权重读走它;其余入口不碰这一段
if {[info exists WT_HP3] && $WT_HP3 && [info exists MX_HP23] && $MX_HP23} { puts "ERROR: WT_HP3 和 MX_HP23 都要接 HP3,只能开一个"; exit 1 }
if {[info exists WT_HP3] && $WT_HP3} {
    set_property -dict [list CONFIG.PSU__USE__S_AXI_GP5 {1} CONFIG.PSU__SAXIGP5__DATA_WIDTH {128}] [get_bd_cells zynq_ps]
    make_bd_intf_pins_external [get_bd_intf_pins zynq_ps/S_AXI_HP3_FPD]
    make_bd_pins_external      [get_bd_pins zynq_ps/saxihp3_fpd_aclk]
    assign_bd_address
    puts "INFO: block design 开了 HP3(S_AXI_GP5)"
}
validate_bd_design
generate_target all [get_files ps_sys.bd]
make_wrapper -files [get_files ps_sys.bd] -top -import
set psu [glob -nocomplain [get_property DIRECTORY [current_project]]/*.gen/sources_1/bd/ps_sys/ip/*/psu_init.tcl]
if {$psu ne ""} { file copy -force [lindex $psu 0] ./psu_init.tcl; puts "INFO: psu_init.tcl -> [file normalize ./psu_init.tcl]" }

# ---- RTL:从 src 递归收集;平铺顶层只留入口指定的 FLAT(CNN aivado_acc_flat_pc.v / _fuse.v,transformer aivado_acc_flat.v)----
proc collect_rtl {root} {
    set out {}
    foreach f [glob -nocomplain -directory $root *] {
        if {[file isdirectory $f]} { set out [concat $out [collect_rtl $f]]
        } elseif {[string match *.v $f] || [string match *.sv $f]} {
            set b [file tail $f]
            if {[string match tb_* $b] || [string match *_tb.v $b]} continue
            if {[string match */sim/* $f] || [string match */tb/* $f] || [string match */build/* $f]} continue
            if {[string match *flash_model* $f] || [string match *04_Perip* $f]} continue
            if {$::NO_CONV && [string match */ops/conv/* $f]} continue ;# transformer 裁 conv
            if {[string match *aivado_acc_flat*.v $b] && $b ne $::FLAT} continue  ;# 白名单:src 下三个文件都定义 module aivado_acc_flat
            lappend out $f
        }
    }
    return $out
}
set rtl_files [collect_rtl $SRC]
puts "INFO: 从 src 收集 RTL = [llength $rtl_files] 个"
read_verilog $rtl_files
#   板级 RTL:纯 PS 顶层 zcu102_top_psonly、路由 axi_router_psonly、装载器 ROM axi4_bram
read_verilog [glob [file join $HERE fpga_rtl_psonly *.v]]
set IPS {axi_cdc axi_cdc256 axi_dwconv}
foreach ip $IPS { read_ip [file join $HERE ip_repo $ip $ip.xci] }
#   测量用的构建(例:formal/board/build_cnn_pdw_lat_pso.tcl,板上量 DDR 延迟)可以在入口里多给两样,交付入口都不设:
#     EXTRA_RTL      额外读的 .v(列表)
#     PRE_SYNTH_TCL  综合前执行的一段 tcl(生成测量用的 IP 等);POST_BIT_TCL 写完 bit 后执行(write_debug_probes 等)
if {[info exists EXTRA_RTL]}     { read_verilog $EXTRA_RTL }
if {[info exists PRE_SYNTH_TCL]} { eval $PRE_SYNTH_TCL }

proc vh_dirs {root} {
    set dirs {}
    foreach f [glob -nocomplain -directory $root *] {
        if {[file isdirectory $f]} { set dirs [concat $dirs [vh_dirs $f]]
        } elseif {[string match *.vh $f] || [string match *_defs.v $f] || [string match *_defines.v $f]} {
            set d [file dirname $f]
            if {[lsearch -exact $dirs $d] < 0} { lappend dirs $d }
        }
    }
    return $dirs
}
set incdirs [vh_dirs $SRC]
set_property include_dirs $incdirs [current_fileset]
read_xdc [file join $HERE zcu102_psonly.xdc]
# 装载器 ROM(axi4_bram 的 MEM_INIT_FILE "loader_init.hex")按相对路径在综合的工作目录里找;在子目录里建时先拷过来,
# 否则 ROM 是空的、开机跑飞(综合只给一条 CRITICAL WARNING,不报错)。打包位宽 256(TS_WIDE 档),与本目录那份相同。
#   LLM 那几颗还要 elem 的激活查表(gelu_lut.hex / gelu_new_lut.hex / silu_lut.hex,同样按相对路径找),所以本目录的 .hex 全拷。
if {[file normalize [pwd]] ne [file normalize $HERE]} { foreach h [glob [file join $HERE *.hex]] { file copy -force $h . } }
if {![file exists loader_init.hex]} { puts "ERROR: 当前目录没有 loader_init.hex"; exit 1 }
# ROM 位宽 = 板级顶层的 DW:TS_WIDE → 256,TS_DW64 → 64(窄平台,tracker 27),都不带 → 128。本目录那份 loader_init.hex 是 256 位打包的,
#   DW 不是 256 时在工作目录里重新打包(一个 256 位条目拆成 256 / DW 个,低位先;@ 下标同比放大)。
#   宽度对不上不报错:$readmemh 把窄值零扩展,CPU 取到 0 → 异常(踩坑总账 §9.72),所以这里必须对上。
#   重新打包只写工作目录里那一份:在本目录里直接建会改掉入库的文件,拒绝。
set ROM_DW [expr {[lsearch -exact $DEFS TS_WIDE] >= 0 ? 256 : ([lsearch -exact $DEFS TS_DW64] >= 0 ? 64 : 128)}]
proc repack_loader_hex {path dw} {
    set ratio [expr {256 / $dw}]
    set nib [expr {$dw / 4}]
    set f [open $path]; set lines [split [read $f] "\n"]; close $f
    set out [list "// ${dw}-bit packed from the 256-bit loader_init.hex (build_ps_common.tcl repack_loader_hex)"]
    foreach ln $lines {
        set t [string trim $ln]
        if {$t eq "" || [string match //* $t]} continue
        if {[string index $t 0] eq "@"} { scan [string range $t 1 end] %x a; lappend out [format "@%x" [expr {$a * $ratio}]]; continue }
        if {[string length $t] != 64} { puts "ERROR: loader_init.hex 有一行不是 256 位:$t"; exit 1 }
        for {set k 0} {$k < $ratio} {incr k} {
            set hi [expr {64 - $k * $nib - 1}]
            lappend out [string range $t [expr {$hi - $nib + 1}] $hi]
        }
    }
    set f [open $path w]; puts $f [join $out "\n"]; close $f
}
if {$ROM_DW != 256} {
    if {[file normalize [pwd]] eq [file normalize $HERE]} {
        puts "ERROR: DW = $ROM_DW 的 bit 要在子目录里建(要重新打包 loader_init.hex,不能改本目录那份入库的)"; exit 1
    }
    repack_loader_hex loader_init.hex $ROM_DW
    puts "INFO: loader_init.hex 按 DW = $ROM_DW 重新打包"
}

# ---- 宏集:在入口脚本里(上面已取到 DEFS)----
puts "INFO: defines = $DEFS"
synth_design -top $TOP {*}$DEFS -include_dirs $incdirs -retiming
report_utilization -file post_synth_util_$TAG.rpt
# FMT 寄存器的扇出(docs/B6-逐算子精度-设计.md §3.4,只读网表):判定 python scripts/check_fmt_fanout.py post_synth_fmtfanout_$TAG.txt <这颗的格式宏>
source [file join $HERE .. .. scripts fmt_fanout.tcl]
fmt_fanout_report post_synth_fmtfanout_$TAG.txt
puts "=== PS $CFG ($PLAT) SYNTH OK ==="
if {$SYNTH_ONLY} { puts "=== SYNTH_ONLY done ==="; return }

set soc_clk [get_clocks -quiet -of_objects [get_pins -quiet u_mmcm_soc/CLKOUT0]]
if {[llength $soc_clk]>0} { set_clock_groups -asynchronous -group $soc_clk }
opt_design
set dh [get_debug_cores -quiet dbg_hub]
if {[llength $dh]>0} {
    catch { set_property C_CLK_INPUT_FREQ_HZ 50000000 $dh }
    catch { set_property C_ENABLE_CLK_DIVIDER false $dh }
    implement_debug_core
}
# HP0 那条 256 位链(cdc256 + dwconv)圈在靠近 PS 的时钟区域里 —— LLM 那颗收敛靠的就是这个 Pblock
set pb_cells [get_cells -quiet -hier -filter \
    {(NAME =~ "*g_hp256.u_cdc256_hp*" || NAME =~ "*g_hp256.u_dwidth_conv_hp*" || NAME =~ "*u_cdc256_mx*" || NAME =~ "*u_dwidth_conv_mx*" || NAME =~ "*u_cdc256_hp3*" || NAME =~ "*u_dwidth_conv_hp3*") && IS_PRIMITIVE}]
puts "INFO: pblock 要圈的叶子单元数 = [llength $pb_cells]"
if {[llength $pb_cells] >= 1000} {
    create_pblock pb_hp256
    add_cells_to_pblock pb_hp256 $pb_cells
    resize_pblock pb_hp256 -add {CLOCKREGION_X1Y0:CLOCKREGION_X1Y2}
    set_property IS_SOFT FALSE [get_pblocks pb_hp256]
} else {
    puts "WARNING: 只匹配到 [llength $pb_cells] 个,不建 Pblock"
}
place_design -directive ExtraTimingOpt
puts "INFO: post-place WNS = [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]] ns"
phys_opt_design -directive AggressiveExplore
route_design -directive AggressiveExplore
phys_opt_design -directive AggressiveExplore
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "INFO: post-route WNS = $wns ns"
report_utilization    -file post_route_util_$TAG.rpt
report_timing_summary -file post_route_timing_$TAG.rpt
report_power          -file post_route_power_$TAG.rpt
write_checkpoint -force post_route_$TAG.dcp
write_bitstream -force zcu102_$TAG.bit
if {[info exists POST_BIT_TCL]} { eval $POST_BIT_TCL }
puts "INFO: === PS $CFG ($PLAT) BUILD DONE, WNS=$wns, bit=[file normalize zcu102_$TAG.bit] ==="
