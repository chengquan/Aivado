# gen_ips_psddr.tcl —— 用 Tcl 建出板级顶层要的三个 IP 并综合出 dcp:
#     axi_cdc    = AXI 时钟域转换器 128 位(SoC 时钟 ↔ S_AXI_HP 时钟)
#     axi_cdc256 = 同上 256 位(TS_WIDE 的顶层)
#     axi_dwconv = AXI 位宽转换 256 → 128(axi_cdc256 之后接 HP 的 128 位口)
#   各 build_*.tcl 的 read_ip 前必须先跑一次:cd fpga/zcu102_psddr && vivado -mode batch -source gen_ips_psddr.tcl
#   ip_repo/ 整个目录都是生成物,不进 git(`python aivado.py build` 发现缺了会自己先跑本脚本)。
#
#   2026-12-18 之前仓库里存着三份 .xci(Vivado 的 IP 配置文件),本脚本 read_ip 它们。那样每生成一次,Vivado 都把板卡名和
#   校验值写回 .xci,克隆下来一建 bit 工作区就显示有修改。现在参数直接写在下面,.xci 由 create_ip 现场生成。
#   和原来三份 .xci 的对照(Vivado 2025.2):生成的 .xci 逐字段相同(962 / 962 / 830 个字段),综合出的 dcp 单元清单相同
#   (2,254 / 3,128 / 2,222 个单元)。
#   ★下面的时钟频率(*_CLK.FREQ_HZ)不能省:不写的话 axi_dwconv 综合出来的网表不一样。
#   PL DDR4 的 MIG IP(ddr4_0)2026-12-09 随 PL DDR 平台一起删了。
create_project -in_memory -part xczu9eg-ffvb1156-2-e
# 设 ZCU102 board_part(与 build_ps_common.tcl 同一套板卡查找);板卡文件不是 3.4 的机器取装着的最新一版
set bp [get_board_parts -quiet xilinx.com:zcu102:part0:3.4]
if {[llength $bp]==0} { set bp [lindex [lsort [get_board_parts -quiet *zcu102*]] end] }
set_property board_part $bp [current_project]
puts "INFO: board_part = $bp"
#   每行:模块名  IP 名  IP 版本  参数
set specs {
    axi_cdc    axi_clock_converter  2.1 {CONFIG.ADDR_WIDTH 32 CONFIG.DATA_WIDTH 128 CONFIG.ID_WIDTH 4 CONFIG.SI_CLK.FREQ_HZ 50000000 CONFIG.MI_CLK.FREQ_HZ 300000000}
    axi_cdc256 axi_clock_converter  2.1 {CONFIG.ADDR_WIDTH 32 CONFIG.DATA_WIDTH 256 CONFIG.ID_WIDTH 4 CONFIG.SI_CLK.FREQ_HZ 50000000 CONFIG.MI_CLK.FREQ_HZ 300000000}
    axi_dwconv axi_dwidth_converter 2.1 {CONFIG.ADDR_WIDTH 32 CONFIG.SI_DATA_WIDTH 256 CONFIG.MI_DATA_WIDTH 128 CONFIG.SI_ID_WIDTH 4 CONFIG.SI_CLK.FREQ_HZ 300000000}
}
file mkdir ip_repo
foreach {name ipdef ver cfg} $specs {
    file delete -force ip_repo/$name                 ;# 重生:上一次的生成物先删掉,create_ip 不覆盖已有的目录
    create_ip -name $ipdef -vendor xilinx.com -library ip -version $ver -module_name $name -dir ip_repo
    set_property -dict $cfg [get_ips $name]
    generate_target all [get_ips $name]
    synth_ip [get_ips $name]
    puts "INFO: $name created + synthesized"
}
puts "=== GEN_IPS_PSDDR OK: 3 个 IP 已生成+综合 ==="
