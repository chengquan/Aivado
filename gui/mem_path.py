"""mem_path.py —— GUI 里「DRAM」到底接到哪块内存的唯一说法。

DRAM 节点、DRAM 配置对话框、DSE 窗口都引这里(英文在 gui/i18n.py)。单独一个模块,免得 acc_nodes 和 acc_common 互相 import。
内容照 ZCU102 纯 PS 平台的板级顶层写(fpga/zcu102_psddr/fpga_rtl_psonly/zcu102_top_psonly.v,
地址划分在同目录的 axi_router_psonly.v;CNN 交付 bit 都在这个平台上);HP0 的 4.69 GB/s 是带宽测试 bit 的实测(docs/性能优化与问题定位-台账.md )。
板级顶层的地址划分一改,这几句(和 i18n.py 里对应的英文)要跟着改。
"""

MEM_PATH_NODE_NAME = 'DRAM 端口 · AXI master(→ 板级:PS DDR4 经 HP0)'
MEM_PATH_NODE_DESC = '次顶层 biriscv_soc 的 DRAM AXI master 端口;内存控制器在板级顶层(画布外面)。ZCU102 用 PS DDR4:主仓库交付的 CNN bit(纯 PS 平台,zcu102_top_psonly.v)把 SoC 的全部 DRAM 地址都经 S_AXI_HP0(128 位 @300 MHz,单口实测 4.69 GB/s)送进 PS DDR4(0x8000_0000 起 → PS 0x4000_0000 起,程序和栈在这一段、走 CPU cache;0xC000_0000 起 1 GiB → PS 0x0 起,权重、输入和激活在这一段),板上不用 PL DDR4。加速器一侧的上限 = DRAM_DW × SoC 时钟(256 位 × 100 MHz = 3.2 GB/s)。Genesys2:PL DDR3。地址 32b / 数据 = DRAM_DW(32/64/128/256 可配)'
MEM_PATH_DIALOG = '<b>接到哪块内存</b>(板级顶层决定,画布外):ZCU102 用 <b>PS DDR4 · HP0</b>(128 位 @300 MHz,单口实测 4.69 GB/s)—— 主仓库交付的 CNN bit 是纯 PS 平台,程序、栈、权重、输入、激活全在 PS DDR4,板上不用 PL DDR4;加速器一侧上限 = DRAM_DW × 100 MHz(256 位 = 3.2 GB/s)。Genesys2 只有 PL DDR3。'
MEM_PATH_DSE = '内存:ZCU102 全部在 PS DDR4(经 HP0);加速器侧上限 DRAM_DW × 100 MHz'
