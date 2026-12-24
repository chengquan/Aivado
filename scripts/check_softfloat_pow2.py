#!/usr/bin/env python3
# -*- coding: utf-8 -*-
r"""check_softfloat_pow2.py —— 守卫:裸机固件里不得对【逐元素数据访问】做
软浮点乘以一个【2 的幂】常数。

    python scripts/check_softfloat_pow2.py          # 有违规就非零退出
    python scripts/check_softfloat_pow2.py --list   # 把扫到的所有软浮点缩放都列出来(含不违规的)

为什么有这条(踩坑总账 §9.44):
  乘 2 的幂(如 1/√64 = 2⁻³)在 FP16 上可以直接改指数字段(`scale_eighth` 这类小助手),
  而软浮点 `f2h(h2f(x)*C)` 慢得多。同一函数里两支只改了一支时最容易漏,例如:

      if(Tt==1){ ... d[i]=scale_eighth(s[c0+i]); }      // no soft-float
      else for(...) feat_put(dst,..., f2h(h2f(feat_get(src,...))*SCALE_F));   // ← 软浮点

  代价实测(`acc_gpt2.c` 的 `copy_q_scaled` prefill 支):**313 拍/元素**(同样访存的邻居只要 ~60),
  占 T=63 prefill 的 **32.1%**;改成指数移位后 TTFT −20~24%,而且**逐位等价可证明**
  (2 的幂在 FP16 上是无舍入的指数移位;`scale_eighth` 对次正规/0/inf/nan 回落到同一段软浮点)。

判据(刻意做成**无豁免表**的 —— 豁免表会烂):
  一行同时满足下面三条才算违规:
    (1) 形如 `f2h(h2f(<X>)*<C>)`(或 `*<C>` 在前)—— 即一次软浮点缩放;
    (2) `<C>` 是**2 的幂**:字面量,或同文件 `#define` 成 2 的幂的浮点字面量
        (不是 2 的幂就不是这条判据管的事 —— 那种要用查表,另说,见 --list 的提示);
    (3) `<X>` 是一次**逐元素数据访问**:`feat_get(...)` 或带下标的数组/指针读
        (`a[i]`、`*(p+i)`)。
  第 (3) 条正是「per-element 热循环」与「scale_* 小助手里的罕见回落路径」的分界:
  后者作用在**标量形参**上(`return f2h(h2f(h)*SCALE_F);`),不带下标 -> 天然不命中,
  **不需要写进任何豁免名单**。

负对照:把 `acc_gpt2.c` 那一行改成
  `feat_put(dst,Tt,t,d, f2h(h2f(feat_get(src,Tt,t,c0+d))*SCALE_F));` -> FAIL、退出码 1;
  改回 `scale_eighth(...)` -> PASS。

范围:`sdk/baremetal/**/*.c|*.h` 里**入库**的文件(只看仓库里的东西,
  判据的取材范围本身也是判据的一部分 —— 见 §9.43)。
"""
import argparse
import io
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

#   f2h( h2f( X ) * C )  与  f2h( C * h2f( X ) )
#   X 允许嵌套一层括号(feat_get(a,b,c) 这种),用非贪婪 + 手写配平更稳,这里用两段式:
RE_SCALE_A = re.compile(r"f2h\s*\(\s*h2f\s*\((?P<x>.*?)\)\s*\*\s*(?P<c>[A-Za-z_]\w*|[0-9][0-9eE.+\-fF]*)\s*\)")
RE_SCALE_B = re.compile(r"f2h\s*\(\s*(?P<c>[A-Za-z_]\w*|[0-9][0-9eE.+\-fF]*)\s*\*\s*h2f\s*\((?P<x>.*?)\)\s*\)")
#   ⚠ 这里必须 re.M —— 否则 `^...$` 只在整份文件的头尾匹配,
#     一个 #define 都收不到,所有缩放都被判成「未判定」。
RE_DEFINE = re.compile(r"^\s*#\s*define\s+(\w+)\s+\(?\s*([0-9][0-9eE.+\-]*)[fF]?\s*\)?\s*(?://|/\*|$)",
                       re.M)
#   逐元素数据访问:feat_get(...) / kv_get(...) / 任意 ident[...] / *(ptr+...)
RE_ELEM = re.compile(r"\b(?:feat_get|kv_get|kK_get)\s*\(|\w\s*\[[^\]]+\]|\*\s*\(\s*\w+\s*\+")


def tracked_sources():
    out = subprocess.run(["git", "-c", "core.quotepath=false", "ls-files", "--",
                          "sdk/baremetal/*.c", "sdk/baremetal/*.h",
                          "sdk/baremetal/**/*.c", "sdk/baremetal/**/*.h"],
                         cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if out.returncode != 0:
        return []
    rels = sorted(set(l for l in out.stdout.decode("utf-8", "replace").splitlines() if l.strip()))
    return [r for r in rels if os.path.exists(os.path.join(ROOT, r))]


def is_pow2(text, defines):
    """字面量或同文件 #define 的浮点值是不是 2 的幂(含 2^-k)。"""
    v = defines.get(text, text)
    try:
        f = float(str(v).rstrip("fF"))
    except (TypeError, ValueError):
        return None                      # 解析不出来:既不判违规也不当合规,--list 里报「未知」
    if f <= 0:
        return None
    #   2 的幂 <=> 二进制尾数只有一位
    import math
    e = math.log2(f)
    return abs(e - round(e)) < 1e-12


def collect_defines(files):
    """全工程的 #define 浮点常量表。
       必须跨文件收集:`SCALE_F 0.125f` 这类常数定义在 `*_layout.h` 里,只在**同文件**里找
       #define 的话,大部分缩放会被判成「常数解析不出来」而静默放过(其中可能有真违规)。
       「解析不出来」= 没判,而没判绝不能显示成合规(同 §9.29/§9.40)。"""
    d = {}
    for p in files:
        txt = io.open(os.path.join(ROOT, p), encoding="utf-8", errors="replace").read()
        for k, v in RE_DEFINE.findall(txt):
            d.setdefault(k, v)
    return d


def scan(path, defines):
    """返回 [(行号, 行, C 名, C 是不是 2 的幂, 是不是逐元素访问)]"""
    txt = io.open(os.path.join(ROOT, path), encoding="utf-8", errors="replace").read()
    hits = []
    for i, ln in enumerate(txt.splitlines(), 1):
        if "f2h" not in ln or "h2f" not in ln:
            continue
        for rx in (RE_SCALE_A, RE_SCALE_B):
            for m in rx.finditer(ln):
                c, x = m.group("c"), m.group("x")
                hits.append((i, ln.strip(), c, is_pow2(c, defines), bool(RE_ELEM.search(x))))
    return hits


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="裸机固件:逐元素的软浮点 2 的幂缩放守卫")
    ap.add_argument("--list", action="store_true", help="把扫到的所有软浮点缩放都列出来")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

    files = tracked_sources()
    if not files:
        print("跳过:git ls-files 没给出 sdk/baremetal 下的源文件")
        return 2
    defines = collect_defines(files)
    bad, unknown, total = [], [], 0
    for p in files:
        for line, text, c, pow2, elem in scan(p, defines):
            total += 1
            if pow2 is None:
                #   没判定出来 = 没判。绝不静默放过 —— 那就是这条守卫自己的永绿灯。
                unknown.append((p, line, c))
            elif pow2 and elem:
                bad.append((p, line, text, c))
            elif a.list:
                if not pow2:
                    why = ("常数 %s = %s 不是 2 的幂(这条判据不管;要提速得用查表,"
                           "DeiT 的 QSCALE_LUT 就是那条路)" % (c, defines.get(c, c)))
                else:
                    why = "作用在标量上,不是逐元素访问(scale_* 小助手里的罕见回落路径,合规)"
                print("  合规  %s:%d  %s" % (p, line, why))
    print("扫了 %d 个入库固件源文件(%d 个浮点 #define),%d 处软浮点缩放,违规 %d 处,未判定 %d 处"
          % (len(files), len(defines), total, len(bad), len(unknown)))
    for p, line, c in unknown:
        print("  ★未判定 %s:%d  常数 %r 查不到浮点定义 —— **没判就不能算合规**。" % (p, line, c))
        print("      -> 要么把它 #define 成浮点字面量,要么在本脚本里说明它为什么不归这条判据管。")
    for p, line, text, c in bad:
        print("  ★%s:%d  对逐元素数据访问做软浮点乘 %s(2 的幂)" % (p, line, c))
        print("      %s" % text[:120])
        print("      -> 2 的幂在 FP16 上是**无舍入的指数移位**:照 acc_gpt2.c 的 scale_eighth /")
        print("         acc_qwen.c 的 h_scale8 / acc_gemma.c 的 h_scale16 写一个小助手,")
        print("         指数在正常区间就只改指数、其余回落到同一段软浮点 —— 逐位等价且快 4 倍。")
        print("         实测代价:313 拍/元素 vs 82 拍/元素(踩坑总账 §9.44)。")
    if not bad:
        print("  没有违规(--list 可看那 %d 处分别为什么合规)" % total)
    return 1 if (bad or unknown) else 0


if __name__ == "__main__":
    sys.exit(main())
