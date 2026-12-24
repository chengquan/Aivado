#!/usr/bin/env python3
"""mx_mutate.py <仓库根> <输出目录> <变异名> —— MX 算子对拍的反向对照(run_mx_neg.sh 调用;formal/README.md §2.20 / §2.21 / §5.21):
把 src/operator 里对拍要用的几处(GEMM 的 MX 档 ops/mx、它 include 的 MATRIX_defines.vh、common、tb_common)
拷到 <输出目录>/operator,对其中一个文件做一处改动(每个变异的原文必须恰好出现一次,否则报错退出),
打印改动前后的那一段。<输出目录> 当 SRCROOT 传给 formal/cosim/run_mx.sh。
原文只取能唯一定位的一小段(不含对齐用的空格),这样 scripts/rtl_format.py 重排空白之后变异仍然落得上。

  AQTIE    激活量化:平局不取偶(guard 一有就进位)          AQSAT   正数夹到 126          AQNEG   负数夹到 −127
  AQCLAMP  激活量化:右移位数夹到 9(应当是 13)           LMAX    规格化数的 floor(log2) 少 1(共享指数错)
  FP4TAB   MXFP4 查表:码 5 → 5(应当是 6)                I8SIGN  MXINT8 权重当无符号数
  SHWRAP   行内右移:位数不夹到 63(超过就回绕)           G16     点积左移 15 位(应当是 16)
  E2OFF    MXINT8 出口的指数偏移 281(应当是 282)         TMAXTREE 行内最大值的比较树漏掉最后 4 块
  TOFPTIE  出口:平局不取偶      TOFPSTK  出口:sticky 只看高 7 位      TOFPSUB  次正规的门槛差一位      TOFPINF  上溢的门槛差一位
  握手:
  CREDIT   收权重拍不看输出 FIFO 的信用          TMNEXT  取 T_max 永远取队头(不提前看下一项)
  TMPUSH   行的 T_max 在第一个缩放拍就入队       ABADDR  激活缓存的写地址错一行
  RQ4K     读突发不在 4 KB 边界断开              WLAST   每个 token 的最后一笔写都当成整次调用的最后一笔
  元素译码(FP4TAB / I8SIGN)在共享格式库的 fmt_elem_dec.v 里,出口(TOFP*)在 fmt_acc_to_fp16.v 里:MX 档直接例化这两个件。
  TMNEXT 是等价的改动:「取下一项」那一支在当前的权重流格式下走不到(MxFlow.lean 的 mxt_next_unreachable),
  所以它 31 组都不报 FAIL 是对的,run_mx_neg.sh 的总判据因它为 FAIL(formal/README.md 的反向对照表)。
"""
import io
import os
import shutil
import sys

root, out, name = sys.argv[1], sys.argv[2], sys.argv[3]
src = os.path.join(root, "src", "operator")
dst = os.path.join(out, "operator")

MX = "ops/mx/"
QE, QL = MX + "mx_core_quant_elem.v", MX + "mx_core_quant_lval.v"
QU, SC, MC = MX + "mx_core_quant.v", MX + "mx_core_scale.v", MX + "mx_core_mac.v"
RD, PO = MX + "mx_dma_rd.v", MX + "mx_post.v"
ED, TF = "common/fmt/fmt_elem_dec.v", "common/fmt/fmt_acc_to_fp16.v"
M = {
    "AQTIE": (QE, "{11'b0, grd & (stk | qt[0])}", "{11'b0, grd}"),
    "AQSAT": (QE, "((m > 17'd127) ? 8'd127 : m[7:0])", "((m > 17'd126) ? 8'd126 : m[7:0])"),
    "AQNEG": (QE, "s ? ((m > 17'd128) ? 8'd128 : m[7:0])", "s ? ((m > 17'd127) ? 8'd127 : m[7:0])"),
    "AQCLAMP": (QE, "(r_raw > 9'sd13) ? 9'sd13 : r_raw", "(r_raw > 9'sd9) ? 9'sd9 : r_raw"),
    "LMAX": (QL, "({2'b0, e} + 7'd49)", "({2'b0, e} + 7'd48)"),
    "FP4TAB": (ED, "3'd5:    mag = 9'd6;", "3'd5:    mag = 9'd5;"),
    "I8SIGN": (ED, "wv = {{11{code[7]}}, code};", "wv = {11'b0, code};"),
    "SHWRAP": (MC, "dd0[9] ? 6'd0 : (dd0 > 10'd63) ? 6'd63 : dd0[5:0];", "dd0[9] ? 6'd0 : dd0[5:0];"),
    "G16": (MC, "(HAS_M5 && is_m5) ? (p0x <<< 11) : (p0x <<< 16);", "(HAS_M5 && is_m5) ? (p0x <<< 11) : (p0x <<< 15);"),   # 非 M5 那一支(12-08 多行之后的写法)
    "E2OFF": (PO, "is_i8 ? 9'd282 : 9'd277;", "is_i8 ? 9'd281 : 9'd277;"),
    "TMAXTREE": (SC, "max9(max9(m8[36 +: 9], m8[45 +: 9]), max9(m8[54 +: 9], m8[63 +: 9]));", "max9(max9(m8[36 +: 9], m8[45 +: 9]), m8[54 +: 9]);"),
    "TOFPTIE": (TF, "q3 + {11'b0, g3 & (k3 | q3[0])};", "q3 + {11'b0, g3};"),
    "TOFPSTK": (TF, "rgt ? (|t[AW-2:0]) : 1'b0;", "rgt ? (|t[AW-2:AW-8]) : 1'b0;"),
    "TOFPSUB": (TF, "(-13'sd24 - e2r)", "(-13'sd23 - e2r)"),
    "TOFPINF": (TF, "else if (be >= 13'sd31) out_h", "else if (be >= 13'sd32) out_h"),
    # ---- 握手 ----
    "CREDIT": (PO, "assign credit_ok = (of_cnt <= 3'd2);", "assign credit_ok = 1'b1;"),
    "TMNEXT": (MC, "tm_use = tm_pop ? tm_next[QW*gr +: QW] : tm_head[QW*gr +: QW];", "tm_use = tm_head[QW*gr +: QW];"),   # 按行组索引(12-08)
    "TMPUSH": (SC, "tm_push = ts3_v & ts3_last;", "tm_push = ts3_v & ts3_first;"),
    "ABADDR": (QU, "ab_waddr <= ablk[SAW-1:1];", "ab_waddr <= ablk[SAW-1:1] + 1'b1;"),   # 地址宽度改成 SAW(12-08)
    "RQ4K": (RD, "(rq_rem < {24'b0, to4k}) ? rq_rem[7:0] : to4k;", "(rq_rem < 32'd128) ? rq_rem[7:0] : 8'd128;"),
    "WLAST": (PO, "w_last  = (w_left == w_gn) & w_glast & w_rlast;", "w_last  = w_glast;"),   # 按组写回之后的写法(12-08)
}
if name == "list":
    print(" ".join(M))
    sys.exit(0)
if name not in M:
    sys.exit("unknown mutation " + name)
if os.path.exists(out):
    shutil.rmtree(out)
for sub in ("ops/mx", "common", "tb_common"):
    shutil.copytree(os.path.join(src, sub), os.path.join(dst, sub))
os.makedirs(os.path.join(dst, "group", "matrix"), exist_ok=True)   # 下一行要往这个目录拷 MATRIX_defines.vh
shutil.copy(os.path.join(src, "group", "matrix", "MATRIX_defines.vh"), os.path.join(dst, "group", "matrix"))
f, old, new = M[name]
p = os.path.join(dst, f)
s = io.open(p, encoding="utf-8").read()
if s.count(old) != 1:
    sys.exit("mutation %s: pattern found %d times in %s (need exactly 1): %r" % (name, s.count(old), f, old[:60]))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new))
sys.stdout.buffer.write(("  %s\n  - %s\n  + %s\n" % (f, old.strip()[:120], new.strip()[:120])).encode("utf-8"))
