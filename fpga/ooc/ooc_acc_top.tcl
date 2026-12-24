# ooc_acc_top.tcl -- 按【某一颗交付 bit 的宏集】把加速器顶层单独综合(out-of-context),
#   拿它真实的 LUT/FF/BRAM/DSP。用来标定 DSE 的硬件成本模型(论文的 hardware-cost 指标)。
#
# 用法(Vivado batch;不是 xsct):
#   cd fpga/ooc
#   vivado -mode batch -nojournal -nolog -source ooc_acc_top.tcl -tclargs <配置名> <输出前缀>
#     配置名 = cnn_t32 | cnn_t64 | llm_t16 | cnn_t32_dw
#   例:… -tclargs cnn_t64 C:/tmp/acc_t64   → C:/tmp/acc_t64_util.rpt
#
# 为什么要按"配置"而不是按"模块":整片 SoC 的 LUT = SoC 基座(RISC-V+外设+DMA)+ 加速器。
#   加速器那部分随【算子集合 × 阵列档】变,只有把顶层按该 bit 的宏综合一次才拿得到真值。
#   有了它,成本模型可以写成「基座 + Σ算子面积」,而不是 `Tout²×每PE常数`
#   —— 后者按方阵算 PE(Tout²),而 64×32 那颗其实是 base_Tin=64/阵列 Tout=32(不是 64×64),
#   实测差 −14.7%;也看不出多挂了一个 depthwise 算子(实测差 −22.4%)。
#   勿按俗称"64×32"猜配置,去对应 build_*.tcl 里看宏 —— 按 64×64 读会把偏差算成
#     +120%(方向都反了),见 docs/踩坑总账-开发教训汇总.md §9.30。
#   标定结果与复算脚本见 docs/DSE-逐算子标定.md §5.2 / models/verify_hwcost.py。
set CFG [expr {[llength $argv] > 0 ? [lindex $argv 0] : "cnn_t32"}]
set PFX [expr {[llength $argv] > 1 ? [lindex $argv 1] : "ooc_acc_$CFG"}]
# 调用方可以先 set SRC 再 source 本文件(scripts/rtl_netlist_sig.tcl 就这样:它让 Vivado 留在自己的输出目录里跑,
#   .Xil 不落进仓库;原因见 scripts/netlist_sig_baseline/README.md「llm_t16 opt_design 报空的 Synth 20-411」)。
if {![info exists SRC]} { set SRC [file normalize [file join [pwd] .. .. src]] }

#   每个配置 = (顶层 module, 宏列表)。宏集当初逐字抄自对应的 build_*.tcl;**宏集不改**(改了会动网表指纹基线 scripts/netlist_sig_baseline)。
#   那几份 PL DDR4 平台的构建脚本 2026-12-09 删了,下面注明纯 PS 平台上算子侧宏集相同的入口(fpga/zcu102_psddr/)。
switch -- $CFG {
  cnn_t32 {  ;# 交付 CNN bit(convint8+pool,Tout32/Tin32,DW256)= build_cnn_pso_p32.tcl(PL 版 build_cnn_from_src.tcl 已删)
    set TOP aivado_acc_flat
    set FLAT aivado_acc_flat_pc.v
    set DEFS {DRAM_WIDE TS_WIDE CI8_NARROW_ACC TOUT_T32 POOL_T32 CI8_TIN_T32 TIN_T32
              DISABLE_CONV DISABLE_ELEM DISABLE_MATRIX DISABLE_DEPTHWISE
              SOC_100MHZ UART_BIT_DIV=99 SPLIT_POW2_SHIFT
              I8_PC_GRP_FROM_DAT I8_PC_PARAM_INTERLOCK I8_DAT_ADDR} }
  cnn_t32_dw { ;# 带专用 depthwise 的 CNN bit = build_cnn_pso_pdw.tcl(PL 版 build_cnn_dw.tcl 已删)
    set TOP aivado_acc_flat
    set FLAT aivado_acc_flat_pc.v
    set DEFS {DRAM_WIDE TS_WIDE CI8_NARROW_ACC TOUT_T32 POOL_T32 CI8_TIN_T32 TIN_T32
              DISABLE_CONV DISABLE_ELEM DISABLE_MATRIX
              SOC_100MHZ UART_BIT_DIV=99 SPLIT_POW2_SHIFT
              I8_PC_GRP_FROM_DAT I8_PC_PARAM_INTERLOCK I8_DAT_ADDR} }
  cnn_t64 {  ;# 64×32 阵列 + 大权重缓存,不带三个 pcfix(2026-12-03 前的 VGG-16 交付 = bigwt 宏集;那两份 PL 脚本已删,纯 PS 的 build_cnn_pso_p64.tcl 多三个 pcfix)
    set TOP aivado_acc_flat
    set FLAT aivado_acc_flat_pc.v
    #   注意:这颗俗称"64×32"的 bit 其实是 base_Tin=64 / 阵列 Tout=32(CI8_ARR_TIN=64,
    #     CI8_ARR_TOUT=32),不是 64×64 —— DSE 按 Tout² 估 PE 数正是在这里偏了 +120%。
    set DEFS {DRAM_WIDE TS_WIDE CI8_NARROW_ACC TOUT_T32 POOL_T32 CI8_TIN_T64 TIN_T64
              CI8_ARR_TIN=64 CI8_ARR_TOUT=32 WT_BUF_LOG2_OVR=23
              DISABLE_CONV DISABLE_ELEM DISABLE_MATRIX DISABLE_DEPTHWISE
              SOC_100MHZ UART_BIT_DIV=99 SPLIT_POW2_SHIFT} }
  llm_t16 {  ;# DeiT/LLM 共用的 transformer bit(matrix+elem,Tout16,FP16)
    set TOP aivado_acc_flat
    set FLAT aivado_acc_flat.v
    set DEFS {DRAM_WIDE TS_WIDE TOUT_T16 ACC_MAXI_DW=256 MATRIX_TOUT_T16 EL_TOUT_T16
              DISABLE_CONV DISABLE_CONVINT8 POOL_T8 s_WT_BUF_LOG2BITS=17 MCIF_CREDIT_2X
              ARB_MULTI_OUTSTANDING SPLIT_MULTI_OUTSTANDING XBAR_INORDER_ID RSZ_OUT_RD_PIPE=1
              SOC_100MHZ UART_BIT_DIV=99} }
  default { puts "ERROR: 未知配置 $CFG(可选 cnn_t32 / cnn_t32_dw / cnn_t64 / llm_t16)"; exit 1 }
}

proc collect_rtl {root keep_flat} {
    set out {}
    foreach f [glob -nocomplain -directory $root *] {
        if {[file isdirectory $f]} { set out [concat $out [collect_rtl $f $keep_flat]]
        } elseif {[string match *.v $f] || [string match *.sv $f]} {
            set b [file tail $f]
            if {[string match tb_* $b] || [string match *_tb.v $b]} { continue }
            if {[string match *flash_model* $f] || [string match *04_Perip* $f]} { continue }
            if {[string match */sim/* $f] || [string match */tb/* $f]} { continue }
            if {[string match */build/* $f]} { continue }
            # 白名单:src 下三个文件都声明 module aivado_acc_flat,只留本配置要的那个
            if {[string match aivado_acc_flat*.v $b] && $b ne $keep_flat} continue
            lappend out $f
        }
    }
    return $out
}
proc vh_dirs {root} {
    set dirs {}
    foreach f [glob -nocomplain -directory $root *] {
        if {[file isdirectory $f]} { set dirs [concat $dirs [vh_dirs $f]]
        } elseif {[string match *.vh $f]} {
            set d [file dirname $f]
            if {[lsearch -exact $dirs $d] < 0} { lappend dirs $d }
        }
    }
    return $dirs
}

# elem 的激活查表(elem_silu_shim 的 $readmemh "silu_lut.hex" 等)按相对路径在综合的工作目录里找,和出 bit 时一样
#   (fpga/zcu102_psddr/build_ps_common.tcl)先从 fpga/zcu102_psddr 拷过来。找不到时 Vivado 只报一条 CRITICAL WARNING、
#   把表当全 0,查表整个被优化掉 —— OOC 面积和网表指纹里就没有这几张表。
#   拷进进程真正的工作目录(用 `.`,不用 [pwd]:ooc_op_sweep.tcl 借用本文件时把 pwd 换成了返回本目录的过程)。
set LUT_DIR [file normalize [file join $SRC .. fpga zcu102_psddr]]
if {[file normalize .] ne $LUT_DIR} {
    foreach h [glob -nocomplain -directory $LUT_DIR *_lut.hex] { file copy -force $h . }
}
read_verilog [collect_rtl $SRC $FLAT]
set_property include_dirs [vh_dirs $SRC] [current_fileset]
set cmd "synth_design -top $TOP -part xczu9eg-ffvb1156-2-e -mode out_of_context"
foreach d $DEFS { append cmd " -verilog_define $d" }
puts "INFO: $CFG -> $cmd"
eval $cmd

puts "=================== $CFG OOC utilization ==================="
report_utilization -hierarchical -file ${PFX}_util.rpt
foreach line [split [report_utilization -return_string] "\n"] {
    if {[regexp {^\| +(CLB LUTs|CLB Registers|LUT as Logic|LUT as Memory|Block RAM Tile|DSPs)} $line]} { puts $line }
}
puts "INFO: 报告 -> ${PFX}_util.rpt"
