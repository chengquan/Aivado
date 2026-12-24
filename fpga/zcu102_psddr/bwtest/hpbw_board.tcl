# hpbw_board.tcl —— xsct:FSBL 拉起 PS-DDR → 烧 HP 带宽实验的 bit → 解除 PS/PL 隔离 → 把 PL0 时钟设成 300 MHz(IOPLL/5/1)并读回核对。
#   用法:xsct hpbw_board.tcl <bit>
#   板上用的 FSBL 是最小 PS 配置建的(PL0 关着),所以 PL0 时钟这一条要自己写;只写这一个寄存器,别的 PS 时钟不动。
source [file join [file dirname [file normalize [info script]]] .. board board_env.tcl]
set BIT [file normalize [lindex $argv 0]]
set PSU [file join [file dirname [file normalize [info script]]] psu_init.tcl]
need_file $BIT "build it: cd fpga/zcu102_psddr/bwtest && vivado -mode batch -source build_hpbw.tcl"
need_file $PSU "exported next to the bit by build_hpbw.tcl"
fsbl_ddr_up 8000
fpga -file $BIT
source $PSU
targets -set -nocase -filter {name =~ "*PSU*"}
psu_ps_pl_isolation_removal
mask_write 0XFF5E00C0 0x013F3F07 0x01010500
after 100
set pl0  [lindex [mrd -value 0xFF5E00C0] 0]
set io   [lindex [mrd -value 0xFF5E0020] 0]
set fb   [expr {($io >> 8) & 0x7F}]
set div2 [expr {($io >> 16) & 0x1}]
set iomhz [expr {33.3333 * $fb / (1 + $div2)}]
set d0 [expr {($pl0 >> 8) & 0x3F}]
set d1 [expr {($pl0 >> 16) & 0x3F}]
puts [format "STEP: PL0_REF_CTRL=0x%08x IOPLL_CTRL=0x%08x -> IOPLL %.1f MHz, PL0 = %.2f MHz" $pl0 $io $iomhz [expr {$iomhz / $d0 / $d1}]]
puts "STEP: ready"
exit
