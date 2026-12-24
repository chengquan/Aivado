#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""gen_gui_hier —— 生成【与 GUI 画布层次绝对一致】的次顶层 RTL(纯 Python,不用 yosys)。

层次对应关系(而非"拍平"):GUI 画布上每个节点 ↔ 生成 RTL 顶层里每个实例,1:1。
  产物两文件(可直接顶替原嵌套的 biriscv_soc.v + soc.v + aivado_acc_flat*.v 三件):
    - biriscv_soc.v : 次顶层(= FPGA 工程的次顶层;板级顶层 zcu102_top_* 在其外,含 DDR4/MMCM/引脚)。
        顶层实例 = RiscvSoc(见下) + SoC 仲裁器 axi4_arb + 加速器各算子/位宽转换器/crossbar/
        片上 SRAM(acc_sram)/DMA 末级/读4KB拆分器/宽仲裁器 …… 每个都对应一个 GUI 节点。
        DRAM 是【端口】(mem_* AXI master),不是实例(DDR4 控制器在板级顶层外面)。
    - RiscvSoc.v : 把 CPU 核 + 调试 + 片内外设(uart/spi/gpio/timer/qspi/intc)+ CSR 分发
        (axi4_lite_tap/retime)+ boot(qe/boot/xip)抽成一个子模块 = GUI 的 RiscvSoc 节点。
        UART 必引;SPI/GPIO 跟 GUI 的 Keep 复选框联动(不勾 = +DISABLE_SPI/DISABLE_GPIO)。

做法:①inline_soc.flatten 把 biriscv_soc←soc←aivado_acc_flat 三层结构内联成一层扁平 biriscv_soc
     (按 defines 解 ifdef、声明提顶消 use-before-declare 截断);
     ②extract_soc.extract 反抽出 RiscvSoc 子模块(自动算端口边界+方向),得两级层次。
Vivado 综合与嵌套层次版逐颗对上(CNN 档实测 DSP=1165 完全一致,LUT 差 <0.1%,功能等价)。

用法:
  python gen_gui_hier.py <src_root> <dest_dir> [--defines A,B,C] [--acc-file rel/path.v]
"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import inline_soc as _inl
import extract_soc as _ext

# RiscvSoc 子模块 = 这些顶层实例(CPU 核 + 调试 + 片内外设 + CSR 分发 + boot)。其余留次顶层。
DEFAULT_GROUP = [
    "u_core", "u_debug",
    "u_soc__u_intc", "u_soc__u_uart", "u_soc__u_timer", "u_soc__u_axi_tap",
    "u_soc__u_spi", "u_soc__u_retime", "u_soc__u_gpio", "u_soc__u_qspi",
    "u_qe", "u_boot", "u_xip",
]

# 影响【顶层内联结构】的 define(只有这些改变扁平层次;TOUT/TIN/DRAM_DW 等在叶子 IP 里,综合时
#   +define 传入,不影响本层次)。据构建配方原样传入即可(多传无害,inline 只认结构相关的)。
STRUCTURAL_DEFINES = ("CI8_NARROW_ACC", "DISABLE_CONV", "DISABLE_CONVINT8",
                      "DISABLE_ELEM", "DISABLE_MATRIX", "DISABLE_SPI", "DISABLE_GPIO")


def gen(src_root, defines, dest_dir,
        acc_file="src/operator/top/aivado_acc_flat_pc.v", group=None, write_readme=True):
    """生成两级层次到 dest_dir。返回 (biriscv_path, riscvsoc_path, stats)。
    defines: 可迭代的 define 名集合(构建配方里的 define 列表,原样传;只有结构相关的会被用到)。"""
    group = list(group or DEFAULT_GROUP)
    defset = set(d.split("=")[0].strip() for d in defines)   # 去掉 =VAL,只留名
    flat = _inl.flatten(src_root, defset, acc_file)
    top, sub, stats = _ext.extract(flat, group, "RiscvSoc", src_root)
    os.makedirs(dest_dir, exist_ok=True)
    bpath = os.path.join(dest_dir, "biriscv_soc.v")
    rpath = os.path.join(dest_dir, "RiscvSoc.v")
    open(bpath, "w", encoding="utf-8", newline="").write(top)
    open(rpath, "w", encoding="utf-8", newline="").write(sub)
    if write_readme:
        _write_readme(dest_dir, defset, stats, group)
    return bpath, rpath, stats


def _write_readme(dest_dir, defset, stats, group):
    struct = sorted(d for d in defset if d in STRUCTURAL_DEFINES)
    txt = f"""# GUI 层次一致的次顶层 RTL(gui_hier)

本目录两文件由 gen_gui_hier.py 生成,层次 = GUI 画布(每个顶层实例 ↔ 每个 GUI 节点,1:1):

- **biriscv_soc.v** —— FPGA 工程的【次顶层】。板级顶层 zcu102_top_*(DDR4/MMCM/物理引脚)在其外。
  DRAM 是端口(mem_* AXI master),不是实例。
- **RiscvSoc.v** —— CPU 核 + 调试 + 片内外设(uart/spi/gpio/timer/qspi/intc)+ CSR 分发 + boot,
  抽成一个子模块 = GUI 的 RiscvSoc 节点。

## 用法(顶替原嵌套三件)
把本目录的 biriscv_soc.v + RiscvSoc.v 加入综合文件表,**排除**原嵌套的
`src/soc/biriscv_soc.v`、`src/soc/soc.v`、`src/operator/top/aivado_acc_flat*.v` 三件,
其余(叶子 IP:CPU/算子/AXI/外设)照旧。综合 -top zcu102_top_*,+define 与原构建一致。

## 等价性
纯 Python 结构内联/反抽(**不用 yosys**),Vivado 综合逐颗对上原嵌套版
(CNN 档实测 DSP=1165 完全一致,LUT 差 <0.1%,功能等价)。

结构相关 define:{struct or '(无)'}
抽取统计:{stats}
RiscvSoc 组实例:{', '.join(group)}
"""
    open(os.path.join(dest_dir, "README.md"), "w", encoding="utf-8").write(txt)


if __name__ == "__main__":
    import argparse
    try:
        sys.stdout.reconfigure(encoding="utf-8"); sys.stderr.reconfigure(encoding="utf-8")
    except Exception:
        pass
    ap = argparse.ArgumentParser(description="生成 GUI 层次一致的次顶层 RTL(biriscv_soc + RiscvSoc)")
    ap.add_argument("src_root", help="源码根(含 src/soc、src/operator)")
    ap.add_argument("dest_dir", help="产物目录")
    ap.add_argument("--defines", default="", help="逗号分隔 define 名(构建配方 defines,原样传)")
    ap.add_argument("--acc-file", default="src/operator/top/aivado_acc_flat_pc.v")
    a = ap.parse_args()
    defs = [d for d in a.defines.replace(" ", "").split(",") if d]
    bpath, rpath, stats = gen(a.src_root, defs, a.dest_dir, acc_file=a.acc_file)
    print("生成:", bpath)
    print("生成:", rpath)
    print("统计:", stats)
