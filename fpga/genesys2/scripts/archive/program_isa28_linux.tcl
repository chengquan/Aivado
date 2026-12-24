# 一键 JTAG 烧写 ISA28 全系统 Linux 版 bit(窗口 0x80000000..0x84000000,BIT_DIV=24=1M baud)
open_hw_manager
connect_hw_server
open_hw_target
current_hw_device [lindex [get_hw_devices] 0]
# ★2026-09-22:bit 路径不再写死开发机路径(别的机器跑不了)。优先级:
#   命令行 -tclargs <bit>  >  环境变量 BIT  >  下面的历史默认值(开发机,行为与以前一致)。
set BIT "C:/qsoc_fpga/stage2/genesys2_isa28_linux.bit"
if {[info exists env(BIT)]} { set BIT $env(BIT) }
if {[info exists argv] && [llength $argv] > 0} { set BIT [lindex $argv 0] }
set_property PROGRAM.FILE $BIT [current_hw_device]
program_hw_devices [current_hw_device]
puts ">>> 烧写完成: genesys2_isa28_linux.bit (全系统 ISA28: SBI+内核+用户态全转码)"
close_hw_manager
quit
