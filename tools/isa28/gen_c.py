#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""从 isa28.py 编码表生成 C 头 isa28_rt.h(软件运行时:SECDED 检/纠 + 28→32 逆映射)。
用途:①bootloader/SBI 原子与非对齐模拟器读转码内核/用户指令时先经 isa28_dec28()
还原;②scrub/修复例程(与 examples/isa28_repair.c 内嵌版同源,建议后者改 include 本头)。
单一真相源:改编码只改 isa28.py 的 CLASSES,重跑本脚本与 gen_rtl.py。"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from isa28 import CLASSES, _CHK, _DATA_SLOTS, _PHYS
import io
import sys

#   ★Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

#   ★2026-09-25:可选第一个参数 = 输出路径。守卫 scripts/check_generated_artifacts.py
#     用它把结果写到临时目录再与入库产物逐字节比对 —— 判据不去动 src/ 本身。
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "isa28_rt.h")

L = []
def emit(s=""): L.append(s)

emit("/* isa28_rt.h —— ISA-28 软件运行时(SECDED + 逆映射)")
emit(" * ★由 tools/isa28/gen_c.py 自动生成,勿手改★ */")
emit("#ifndef ISA28_RT_H")
emit("#define ISA28_RT_H")
emit("#include <stdint.h>")
emit()
emit("/* 逻辑码字位 → 物理位(64-bit 取指字内) */")
emit("static const uint8_t isa28_phys[64] = {")
emit("    " + ", ".join(str(_PHYS[j]) for j in range(64)))
emit("};")
emit()
emit("/* 检一个 8B 对齐取指字。返回 0=干净 1=单位错已纠(raw 已更新) -1=不可纠 */")
emit("static inline int isa28_secded_fix(uint64_t *raw)")
emit("{")
emit("    uint32_t syn = 0, par = 0, j;")
emit("    for (j = 0; j < 64; j++) {")
emit("        uint32_t b = (uint32_t)((*raw >> isa28_phys[j]) & 1u);")
emit("        par ^= b;")
emit("        if (j >= 1 && b) syn ^= j;")
emit("    }")
emit("    if (!par && !syn) return 0;")
emit("    if (par) { *raw ^= (uint64_t)1u << isa28_phys[syn & 63]; return 1; }")
emit("    return -1;")
emit("}")
emit()
emit("/* 取指字 → 两条 28-bit 编码(须先 isa28_secded_fix) */")
emit("static inline void isa28_split(uint64_t raw, uint32_t *a28, uint32_t *b28)")
emit("{")
emit("    uint64_t d = 0; uint32_t i;")
emit("    static const uint8_t slots[56] = {")
emit("        " + ", ".join(str(s) for s in _DATA_SLOTS))
emit("    };")
emit("    for (i = 0; i < 56; i++)")
emit("        d |= ((raw >> isa28_phys[slots[i]]) & 1u) ? (1ull << i) : 0;")
emit("    *a28 = (uint32_t)(d & 0x0fffffffu);")
emit("    *b28 = (uint32_t)(d >> 28);")
emit("}")
emit()
emit("/* 28-bit → 标准 RV32(逆映射)。返回 0=成功 -1=非法编码 */")
emit("static inline int isa28_dec28(uint32_t v, uint32_t *inst)")
emit("{")
emit("    uint32_t w, tag8 = (v >> 20) & 0xffu;")
first = True
for name, tag, tl, tpl, bits, _m in CLASSES:
    lo = tag << (8 - tl)
    hi = lo + (1 << (8 - tl)) - 1
    n = len(bits)
    cond = ("tag8 >= 0x%02xu && tag8 <= 0x%02xu" % (lo, hi)) if hi != lo \
           else ("tag8 == 0x%02xu" % lo)
    emit("    %s (%s) { /* %s */" % ("if" if first else "} else if", cond, name))
    first = False
    emit("        w = 0x%08xu;" % tpl)
    for i, p in enumerate(bits):
        emit("        w |= ((v >> %d) & 1u) << %d;" % (27 - tl - i, p))
    pad = 28 - tl - n
    if pad > 0:
        emit("        if (v & 0x%xu) return -1;   /* pad 非零 */" % ((1 << pad) - 1))
emit("    } else return -1;")
emit("    *inst = w;")
emit("    return 0;")
emit("}")
emit()
emit("/* 便捷:按虚/物理地址读一条转码指令并还原(地址所在 8B 对,addr 可 4B 对齐)。")
emit(" * 返回 0=成功;-1=码字损坏或编码非法。用于 SBI 模拟器解码 mepc 处指令。 */")
emit("static inline int isa28_fetch_std(uint32_t addr, uint32_t *inst)")
emit("{")
emit("    uint64_t raw = *(volatile uint64_t *)(addr & ~7u);")
emit("    uint32_t a28, b28;")
emit("    if (isa28_secded_fix(&raw) < 0) return -1;")
emit("    isa28_split(raw, &a28, &b28);")
emit("    return isa28_dec28((addr & 4u) ? b28 : a28, inst);")
emit("}")
emit()
emit("#endif /* ISA28_RT_H */")

#   ★2026-09-25：必须显式 encoding/newline —— 原生 Windows Python 默认 cp1252，
#     写含中文注释的生成文件会抛 UnicodeEncodeError，而 open(p,"w") 在抛之前
#     **已经把文件截成 0 字节**：在 Windows 上跑一次这个生成器，就毁掉 src/ 里
#     那份入库 RTL（单一真相源）。newline 同样必要，否则生成物变 CRLF、整文件 diff。
with io.open(OUT, "w", encoding="utf-8", newline="\n") as f:
    f.write("\n".join(L) + "\n")
print("生成 %s (%d 行)" % (OUT, len(L)))
