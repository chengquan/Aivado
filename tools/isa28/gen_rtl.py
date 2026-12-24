#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""从 isa28.py 的编码表生成 src/core/isa28_fetch_dec.v(取指出口 SECDED+逆映射)。
单一真相源:改编码只改 isa28.py 的 CLASSES,然后重跑本脚本。"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from isa28 import CLASSES, _CHK, _DATA_SLOTS, _PHYS
import io
import sys

#   ★2026-09-25:可选第一个参数 = 输出路径。守卫 scripts/check_generated_artifacts.py
#     用它把结果写到临时目录再与入库产物逐字节比对 —— 判据不去动 src/ 本身。
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "..", "src", "core", "isa28_fetch_dec.v")

L = []
def emit(s=""): L.append(s)

emit("//-----------------------------------------------------------------")
emit("// isa28_fetch_dec —— 取指字 SECDED 纠错 + ISA-28 → RV32 逆映射(纯组合)")
emit("// ★由 tools/isa28/gen_rtl.py 从 isa28.py 编码表自动生成,勿手改★")
emit("// raw_i : 转码后的 64-bit 取指字(2×28bit 编码 + 8 校验容器位)")
emit("// inst_o: 还原的两条标准 RV32 指令(低 32 位=低地址)")
emit("// fatal 时 inst_o 强制 0(非法指令 → 陷入,软件金源重灌)")
emit("//-----------------------------------------------------------------")
emit("module isa28_fetch_dec")
emit("(")
emit("     input  [63:0] raw_i         // 取指字:两条 28 位编码 + 8 位校验(见上面的说明)")
emit("    ,output [63:0] inst_o        // 还原的两条 RV32 指令,低 32 位是低地址那条")
emit("    ,output        corrected_o   // 单位错已纠(含校验位自身)")
emit("    ,output        fatal_o       // 双位错/编码非法")
emit(");")
emit()
emit("// 物理位 → 逻辑码字位(固定重排线网)")
lg_bits = ", ".join("raw_i[%d]" % _PHYS[j] for j in range(63, -1, -1))
emit("wire [63:0] lg_w = {%s};" % lg_bits)
emit()
emit("// Hamming syndrome(6 位)+ 总奇偶")
for i in range(6):
    terms = " ^ ".join("lg_w[%d]" % j for j in range(1, 64) if (j >> i) & 1)
    emit("wire syn%d_w = %s;" % (i, terms))
emit("wire [5:0] syn_w = {syn5_w, syn4_w, syn3_w, syn2_w, syn1_w, syn0_w};")
emit("wire       par_w = ^lg_w;")
emit()
emit("// 单位错纠正(par=1 时按 syndrome 位置翻回;syn=0 → 错在奇偶位本身)")
emit("wire [63:0] fx_w  = par_w ? (lg_w ^ (64'h1 << syn_w)) : lg_w;")
emit("wire        dbl_w = ~par_w & (|syn_w);   // 双位错")
emit()
emit("// 提取 2×28-bit 数据(备用位 fx_w[63] 恒 0,破坏即 fatal)")
d_bits = ", ".join("fx_w[%d]" % s for s in reversed(_DATA_SLOTS))
emit("wire [55:0] dat_w = {%s};" % d_bits)
emit("wire [27:0] a28_w = dat_w[27:0];")
emit("wire [27:0] b28_w = dat_w[55:28];")
emit()
emit("// 28-bit → 标准 RV32 逆映射(前缀码 tag 译码 + 模板 OR 字段散射)")
emit("function [32:0] dec28;   // {bad, inst32}")
emit("    input [27:0] v;     // 一条 28 位编码的指令")
emit("    reg   [31:0] w;")
emit("    reg          bad;")
emit("begin")
emit("    w = 32'h0; bad = 1'b0;")
emit("    casez (v[27:20])")
for name, tag, tl, tpl, bits, _m in CLASSES:
    pat = format(tag, "0%db" % tl) + "?" * (8 - tl)
    n = len(bits)
    emit("    8'b%s: begin // %s" % (pat, name))
    emit("        w = 32'h%08x;" % tpl)
    for i, p in enumerate(bits):
        emit("        w[%d] = v[%d];" % (p, 27 - tl - i))
    pad = 28 - tl - n
    if pad > 0:
        emit("        bad = |v[%d:0];" % (pad - 1))
    emit("    end")
emit("    default: bad = 1'b1;")
emit("    endcase")
emit("    dec28 = {bad, w};")
emit("end")
emit("endfunction")
emit()
emit("wire [32:0] da_w = dec28(a28_w);")
emit("wire [32:0] db_w = dec28(b28_w);")
emit()
emit("assign corrected_o = par_w;")
emit("assign fatal_o     = dbl_w | fx_w[63] | da_w[32] | db_w[32];")
emit("assign inst_o      = fatal_o ? 64'h0 : {db_w[31:0], da_w[31:0]};")
emit()
emit("endmodule")

#   ★2026-09-25：必须显式 encoding/newline —— 原生 Windows Python 默认 cp1252，
#     写含中文注释的生成文件会抛 UnicodeEncodeError，而 open(p,"w") 在抛之前
#     **已经把文件截成 0 字节**：在 Windows 上跑一次这个生成器，就毁掉 src/ 里
#     那份入库 RTL（单一真相源）。newline 同样必要，否则生成物变 CRLF、整文件 diff。
with io.open(OUT, "w", encoding="utf-8", newline="\n") as f:
    f.write("\n".join(L) + "\n")
print("生成 %s (%d 行)" % (os.path.normpath(OUT), len(L)))
