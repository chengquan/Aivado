# 一键 JTAG 烧写硬件 per-channel bias 版 bit(LN-fold bias + 修两个跨tile挂死)
# 用法: vivado.bat -mode batch -source C:\qsoc_fpga\program_hwbias.tcl
open_hw_manager
connect_hw_server
open_hw_target
current_hw_device [lindex [get_hw_devices] 0]
# ★2026-09-22:bit 路径不再写死开发机路径(别的机器跑不了)。优先级:
#   命令行 -tclargs <bit>  >  环境变量 BIT  >  下面的历史默认值(开发机,行为与以前一致)。
#   ★2026-09-25:去掉最后那个【开发机默认值】。留着它的坏处不是"别人跑不了",而是
#     **别人会静默地烧错东西**(或者拿着一个不存在的路径去猜),而这一步是真往板子上写。
#     优先级:命令行 -tclargs <bit>  >  环境变量 BIT  >  $env(S2)/genesys2_wtbuf17.bit
#     (S2 就是 run_stage2.sh 的 staging 变量,同一套名字);三个都没有就报错退出,不猜。
set BIT ""
if {[info exists env(S2)]} { set BIT [file join $env(S2) genesys2_wtbuf17.bit] }
if {[info exists env(BIT)]} { set BIT $env(BIT) }
if {[info exists argv] && [llength $argv] > 0} { set BIT [lindex $argv 0] }
if {$BIT eq "" || ![file exists $BIT]} {
    puts "ERROR: 找不到要烧的 bit。三种指定方式(任一):"
    puts "  vivado -mode batch -source [info script] -tclargs <path-to-genesys2_wtbuf17.bit>"
    puts "  BIT=<path> vivado -mode batch -source [info script]"
    puts "  S2=<staging 目录> vivado -mode batch -source [info script]"
    puts "  (bit 由 fpga/genesys2/scripts/run_stage2.sh 综合出来,落在 \$S2 里)"
    exit 1
}
set_property PROGRAM.FILE $BIT [current_hw_device]
program_hw_devices [current_hw_device]
puts ">>> 烧写完成: genesys2_linux.bit (硬件 per-channel bias / LN-fold)"
close_hw_manager
quit
