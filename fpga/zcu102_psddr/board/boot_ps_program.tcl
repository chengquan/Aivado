# boot_ps_program.tcl —— 起 PS(FSBL 把 PS-DDR 拉起来)再烧 PL 的 bit,不灌任何权重。
#
#   usage:  xsct boot_ps_program.tcl <bit> [psu_init.tcl]
#
# 给纯 PS 平台上的 CNN bit(build_cnn_pso_<档>.tcl,的交付)用:CNN 的权重包小(几 MB 到 30 MB),烧完 bit 以后由
# `python aivado.py deploy <模型>` 经串口装载器直接写进 PS-DDR,不走 SD 卡。
# 顺序和 load_jtag_any.tcl 相同,只是去掉了灌权重那一步:FSBL -> 烧 bit -> psu_init -> 解除 PS/PL 隔离。
# psu_init.tcl 默认取 bit 同目录下的那份(build_cnn_ps.tcl 把它导出在 bit 旁边),没有就用 board_env.tcl 里的默认位置
# (fpga/zcu102_psddr/psu_init.tcl);也可以显式给。各颗 PS 平台 bit 导出的 psu_init.tcl 逐字相同(PS 配置是同一套)。
if {[llength $argv] < 1} { puts "usage: xsct boot_ps_program.tcl <bit> \[psu_init.tcl\]"; exit 1 }
source [file join [file dirname [file normalize [info script]]] board_env.tcl]
set BIT [file normalize [lindex $argv 0]]
if {[llength $argv] > 1} { set PSU_INIT [file normalize [lindex $argv 1]] } else {
    set cand [file join [file dirname $BIT] psu_init.tcl]
    if {[file exists $cand]} { set PSU_INIT $cand }
}
need_file $BIT      "build it with: python aivado.py build <model> --for-deploy  (or fpga/zcu102_psddr/run_cnn_ps.ps1 -Cfg <cfg> -Plat only)"
need_file $PSU_INIT $PSU_HINT
need_file $FSBL     "tracked in the repo -- restore it with: git checkout -- fpga/zcu102_psddr/board/fsbl.elf"
puts "STEP: bit = $BIT ; psu_init = $PSU_INIT"
fsbl_ddr_up 8000
program_pl $BIT
puts "STEP: ready -- run python aivado.py deploy <model>"
exit
