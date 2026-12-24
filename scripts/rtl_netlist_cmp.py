#!/usr/bin/env python3
"""比两份网表指纹(scripts/rtl_netlist_sig.tcl 的输出),判断一次 RTL 重构有没有改变综合出来的电路。

    python scripts/rtl_netlist_cmp.py cmp  <改前 _sig.txt 或 _optsig.txt> <改后的同一种>
    python scripts/rtl_netlist_cmp.py hier <改前 _optutil.rpt> <改后 _optutil.rpt> [--self]

cmp   先看两个文件是否逐字节相同;不同的话,把每个 LUT 的真值表按「输入置换」归一化之后再比一次。
      综合器可以把同一个逻辑函数按不同的输入引脚顺序接到 LUT 上,真值表的字面值就不同,但电路是同一个。
      归一化 = 在 n! 种输入排列里取数值最小的那张真值表(函数的 P 等价类代表元)。
      结论三选一:IDENTICAL(逐字节相同)/ IDENTICAL after canonicalisation / DIFFERENT。
      只有前两种算「电路没变」。退出码:相同 0,不同 1。

hier  cmp 报 DIFFERENT 时用来找差在哪:对比两份分层资源报告,列出 LUT / 触发器个数变了的实例。
      先不带 --self 看全部行。--self 只列「有子模块的模块」自身那一行(报告里形如 "(模块名)" 的行),
      用来把父模块自己的差别从子模块的累计里分出来。**叶子模块在报告里没有这一行**,
      差别落在叶子模块上时 --self 会报「0 行有差别」—— 那不表示没有差别。
      另外两条限制:① 差别显示在哪个模块,不等于原因在哪个模块(删掉甲模块一根没人读的端口,
      LUT 个数变的可能是它的兄弟模块);② 有的差别只是 LUT 的函数不同、个数不变,hier 完全看不出来,
      只能把改动按文件分组二分。逐例记录见 docs/rtl-cleanup/2026-11-18/ 的 A / D / E 三份开头。

它不证明的事:指纹是直方图,不是同构判定 —— 两个不同的电路理论上可以有相同的指纹;
也盖不到没有被那个综合配置编进去的代码。它是「没有发现差别」的强证据,不是形式等价证明。
"""
import collections
import itertools
import re
import sys

_canon_cache = {}


def canon(n, init):
    """n 输入 LUT 的真值表 init,在全部输入排列下的最小值。"""
    key = (n, init)
    if key in _canon_cache:
        return _canon_cache[key]
    best = None
    size = 1 << n
    for perm in itertools.permutations(range(n)):
        t = 0
        for idx in range(size):
            if (init >> idx) & 1:
                j = 0
                for b in range(n):
                    if (idx >> b) & 1:
                        j |= 1 << perm[b]
                t |= 1 << j
        if best is None or t < best:
            best = t
    _canon_cache[key] = best
    return best


def load_sig(path):
    cells, luts = {}, collections.Counter()
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            p = line.split()
            if not p:
                continue
            if p[0] == "LUTINIT":
                m = re.match(r"LUT(\d):(\d+)'h([0-9A-Fa-f]+)", p[1])
                if not m:
                    sys.exit("%s: 读不懂这一行(文件可能还没写完): %s" % (path, line.strip()))
                n = int(m.group(1))
                luts[(n, canon(n, int(m.group(3), 16)))] += int(p[2])
            else:
                cells[" ".join(p[:-1])] = int(p[-1])
    if not cells:
        sys.exit("%s: 没有任何 CELL 行,不是指纹文件或综合失败了" % path)
    return cells, luts


def cmd_cmp(a_path, b_path):
    with open(a_path, "rb") as fa, open(b_path, "rb") as fb:
        #   换行统一成 LF 再比:Windows 上 Vivado 写的是 CRLF,入库的基线(scripts/netlist_sig_baseline/)是 LF
        if fa.read().replace(b"\r\n", b"\n") == fb.read().replace(b"\r\n", b"\n"):
            print("IDENTICAL(逐字节相同)")
            return 0
    a_c, a_l = load_sig(a_path)
    b_c, b_l = load_sig(b_path)
    bad = 0
    for k in sorted(set(a_c) | set(b_c)):
        if a_c.get(k) != b_c.get(k):
            bad += 1
            print("  %-22s %s -> %s" % (k, a_c.get(k), b_c.get(k)))
    dl = [(k, a_l.get(k, 0), b_l.get(k, 0)) for k in set(a_l) | set(b_l) if a_l.get(k, 0) != b_l.get(k, 0)]
    if dl:
        bad += 1
        moved = sum(abs(x - y) for _, x, y in dl) // 2
        print("  LUT 函数(归一化后): %d 类个数不同,约 %d 个 LUT" % (len(dl), moved))
        for (n, t), x, y in sorted(dl, key=lambda r: -abs(r[1] - r[2]))[:8]:
            print("     LUT%d %0*X : %d -> %d" % (n, (1 << n) // 4, t, x, y))
    if bad:
        print("DIFFERENT(归一化后仍不同 —— 没有证明电路相同;用 hier 子命令看差在哪个实例)")
        return 1
    print("IDENTICAL after canonicalisation(字面不同,按 LUT 输入置换归一化后相同)")
    return 0


def load_util(path):
    """Vivado `report_utilization -hierarchical` 的表:缩进表示层次,每两格一层。"""
    rows, stack = {}, []
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            if not line.startswith("|") or "Instance" in line or "---" in line:
                continue
            cols = line.rstrip("\n").split("|")[1:-1]
            if len(cols) < 6:
                continue
            raw = cols[0]
            name = raw.strip()
            depth = (len(raw) - len(raw.lstrip(" ")) - 1) // 2
            stack = stack[:depth] + [name]
            # "(模块名)" 这种行是该模块自身(不含子模块)的用量
            key = "/".join(stack[:-1]) + "/(self)" if name.startswith("(") else "/".join(stack)
            try:
                vals = [int(c.strip()) for c in cols[2:]]
            except ValueError:
                continue
            rows[key] = (cols[1].strip(), vals)
    return rows


def cmd_hier(a_path, b_path, only_self):
    a, b = load_util(a_path), load_util(b_path)
    out = []
    for k in sorted(set(a) | set(b)):
        va, vb = a.get(k), b.get(k)
        if va is None or vb is None:
            out.append((k, "只在%s" % ("改前" if vb is None else "改后"), (va or vb)[1][:5]))
        elif va[1] != vb[1] and (not only_self or k.endswith("(self)")):
            out.append((k, va[0], [y - x for x, y in zip(va[1], vb[1])][:5]))
    print("实例(末四级) | 模块 | 差值 [TotalLUT, LogicLUT, LUTRAM, SRL, FF]")
    for k, m, d in out:
        print("%-95s %-28s %s" % ("/".join(k.split("/")[-4:])[-95:], m[:28], d))
    print("%d 行有差别" % len(out))
    return 1 if out else 0


def main():
    for s in (sys.stdout, sys.stderr):      # Windows 控制台默认代码页印不出中文
        if hasattr(s, "reconfigure"):
            s.reconfigure(encoding="utf-8", errors="replace")
    a = sys.argv[1:]
    if len(a) == 3 and a[0] == "cmp":
        return cmd_cmp(a[1], a[2])
    if len(a) in (3, 4) and a[0] == "hier" and (len(a) == 3 or a[3] == "--self"):
        return cmd_hier(a[1], a[2], len(a) == 4)
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
