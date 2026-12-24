#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_rtl_forks.py —— 守卫:fork 出来的近似副本不许**单边漂移**。

    python scripts/check_rtl_forks.py            # 有一边改了另一边没改 -> 非零退出
    python scripts/check_rtl_forks.py --list     # 把每对的差异行数也列出来
    python scripts/check_rtl_forks.py --update   # 重新登记(改动**有意**只落在一边时用)

为什么不是「把副本合并掉」
  能合并的 fork 优先合并(登记表当前为空,见 main() 里空表的那一支);由 scripts/gen_csr.py
  从规格生成的 <op>_csr.v 不登记,见 _generated()。合并的代价是实打实的:要改例化、动网表
  层次名(本仓库的 ILA 探针、Pblock 都按实例路径写)、重跑算子台和一次综合对资源。
  而重复的**真危害不是行数,是副本会悄悄漂移**(例:一份漏了 DISABLE 守卫 -> VGG 64x32 的
  WNS 从 +0.003 掉到 -1.385;「重写版 != 交付树那份」-> golden 全对但慢 13%)。
  危害用一个守卫就能消掉,所以先消危害,合并留作可选。

判据:**两份文件之间的 diff 本身**要稳定。
  改了一边没改另一边 -> diff 变 -> FAIL,并点名另一边。
  两边改成一样 -> diff 不变 -> 自动 PASS,不用来动这个文件。
  这条判据的好处是它**不关心改了什么**,只关心「两边有没有一起改」。

家族而不是两两
  六份 exp_compare 两两是 15 对,登记成「中心 <-> 其余」只要 5 对。
  中心 = 与同家族其余平均相似度最高的那份(--update 自己算)。

它不保证什么
  只保证副本不单边漂移。副本本身**内容是对的吗**,它一个字都不说 —— 那是算子台和板级 golden 的事。
"""
import argparse
import difflib
import hashlib
import io
import json
import os
import subprocess
import sys
from itertools import combinations

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REG = os.path.join(ROOT, "scripts", "rtl_forks.json")

THRESHOLD = 0.85      # 相似度门槛:再低就不算「同一份东西的两个副本」了
MIN_LINES = 150       # 太短的文件(端口壳、常量表)天然像,不值得登记
KEEP_FLOOR = 0.60     # 已登记的对:相似度掉到门槛以下但仍高于这个数,继续守着(见 cmd_update)
#   为什么也扫 fpga/:以前导出模板和交付树各有一份 PL DDR4 板级顶层(2026-12-09 两份都删了),445 行只差 11 行 —— 正是文件头说的
#     「重写版 != 交付树那份」那一类,只扫 src/ 的话板级顶层不在守卫里。
SCAN = ["src/*.v", "fpga/*.v", "models/pack_*.py", "models/train_*.py"]


def _tracked(pats):
    # 已登记 + 还没登记但没被忽略的文件(提交之前也能 --update),只留工作区里真有的(删了还没提交的不算)
    out = subprocess.run(["git", "ls-files", "--cached", "--others", "--exclude-standard"] + pats,
                         cwd=ROOT, stdout=subprocess.PIPE)
    return sorted({f for f in out.stdout.decode("utf-8", "replace").splitlines()
                   if f.strip() and os.path.isfile(os.path.join(ROOT, f))})


def _body(rel):
    """文件按行读出来做比较。
       ★Verilog 的行先去掉全部空格和 tab 再比。只去行尾空白的话,「排版」会被当成漂移:
         scripts/rtl_format.py 把声明按列对齐,两份副本各自的列宽不同,原本逐字相同的行就成了「差异」
         (Yokatta_acc_conv 那一对从 283 行涨到 445 行,而代码 token 一个没变)。守卫要管的是内容有没有
         单边改动,不是列对得齐不齐。Python 文件的缩进有语义,仍然只去行尾空白。"""
    p = os.path.join(ROOT, rel)
    lines = io.open(p, encoding="utf-8", errors="replace").read().split("\n")
    if rel.endswith((".v", ".sv", ".vh", ".svh")):
        lines = [l.replace(" ", "").replace("\t", "") for l in lines]
        while lines and lines[-1] == "":      # 文件末尾有没有换行、有几个空行,不算差异
            lines.pop()
        return lines
    return [l.rstrip() for l in lines]


def _diff(a_lines, b_lines):
    """两份之间的 diff(只留 +/- 行)。返回 (sha256, 行数)。
       ★用 diff 本身而不是文件内容做判据:一起改 -> diff 不变 -> 自动放行。"""
    d = [x for x in difflib.unified_diff(a_lines, b_lines, n=0)
         if x[:1] in "+-" and x[:3] not in ("+++", "---")]
    return hashlib.sha256("\n".join(d).encode("utf-8")).hexdigest(), len(d)


def _generated(rel):
    """生成文件(第一行写着「由 scripts/gen_*.py ... 生成」)不算 fork:它们的异同由各自的源头
       (例如 scripts/csr/specs/<op>.json)决定,只改一个算子的规格是正常的,不是单边漂移。"""
    try:
        with io.open(os.path.join(ROOT, rel), encoding="utf-8", errors="replace") as f:
            head = f.readline()
    except OSError:
        return False
    if "由 scripts/gen_" in head and "生成" in head:
        return True
    # 平铺顶层的镜像(src/operator/top/aivado_acc_flat_*.v)由 gen_acc_top.py 按不同的 --keys 生成,
    #   文件头写着重生成命令;它们和生成器逐字节一致由 check_generated_artifacts.py 守着,不算 fork
    return rel.replace("\\", "/").startswith("src/operator/top/aivado_acc_flat_")


def discover():
    """扫出家族,返回 [(hub, member)]。只在 --update 时跑(两两比较较慢)。"""
    files = [f for f in _tracked(SCAN)
             if "/tb" not in f and not os.path.basename(f).startswith("tb_") and not _generated(f)]
    cache = {}
    for f in files:
        b = _body(f)
        if len(b) >= MIN_LINES:
            cache[f] = b

    sim = {}
    for a, b in combinations(sorted(cache), 2):
        A, B = cache[a], cache[b]
        if abs(len(A) - len(B)) > max(len(A), len(B)) * 0.4:
            continue
        sm = difflib.SequenceMatcher(None, A, B, autojunk=False)
        if sm.quick_ratio() < THRESHOLD:
            continue
        r = sm.ratio()
        if THRESHOLD <= r < 1.0:
            sim[(a, b)] = r

    parent = {}

    def find(x):
        parent.setdefault(x, x)
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    for a, b in sim:
        parent[find(a)] = find(b)

    fam = {}
    for f in {x for p in sim for x in p}:
        fam.setdefault(find(f), []).append(f)

    pairs = []
    for members in fam.values():
        members = sorted(members)

        def avg(m):
            vs = [sim.get((min(m, o), max(m, o))) for o in members if o != m]
            vs = [v for v in vs if v]
            return sum(vs) / len(vs) if vs else 0

        hub = max(members, key=avg)
        for m in members:
            if m != hub:
                pairs.append((hub, m))
    return sorted(pairs)


def cmd_update():
    print("扫描 fork 家族(相似度 >=%.0f%%、>=%d 行)…" % (THRESHOLD * 100, MIN_LINES))
    pairs = discover()
    #   已登记的对【不因为文件变短而掉出守卫】。MIN_LINES 是给"新发现"用的门槛(太短的文件
    #     天然像),不是给已登记的对用的:文件删掉注释、变短之后,两两之间的差异可能一行没变,
    #     却落到行数门槛以下;不特殊处理的话,跑 --update 会把这些对悄悄丢出守卫,而且没有任何提示。
    #     所以:原登记表里的对,只要两个文件都还在、而且仍然 >= 相似度门槛,就原样保留。
    kept = 0
    kept_low = []
    if os.path.exists(REG):
        have = {frozenset(p) for p in pairs}
        in_family = {f for p in pairs for f in p}
        for r in json.load(io.open(REG, encoding="utf-8")).get("pairs", []):
            hub, mem = r["hub"], r["member"]
            if frozenset((hub, mem)) in have:
                continue
            if hub in in_family and mem in in_family:
                continue            # 两个文件都还在新发现的家族里,只是中心换了:以新发现的为准
            if not all(os.path.exists(os.path.join(ROOT, f)) for f in (hub, mem)):
                continue            # 文件没了:那是真的该清掉
            A, B = _body(hub), _body(mem)
            ratio = difflib.SequenceMatcher(None, A, B, autojunk=False).ratio()
            if ratio >= THRESHOLD:
                pairs.append((hub, mem)); kept += 1
            elif ratio >= KEEP_FLOOR:
                #   已登记的对也【不因为一边先被清理而掉出守卫】。例如只清了 ops/conv 一侧的死代码
                #     (04_CONV_INT8 那侧的清理还没拿到网表证明),四对 01<->04 的相似度落到 85% 以下:
                #     不特殊处理的话它们会被悄悄丢掉,而一对文件并不会因为一边先瘦了身就不再是拷贝。
                #     相似度门槛是给"新发现"用的;已登记的对放宽到 KEEP_FLOOR,并且点名打印。
                pairs.append((hub, mem)); kept_low.append((hub, mem, ratio))
        pairs.sort()
    if kept:
        print("  另保留 %d 对已登记、但现在短于 %d 行的(相似度仍达标)" % (kept, MIN_LINES))
    for hub, mem, ratio in kept_low:
        print("  另保留已登记、相似度暂时低于门槛的一对(%.0f%%): %s <-> %s" % (ratio * 100, hub, mem))
    rows = []
    for hub, mem in pairs:
        h, n = _diff(_body(hub), _body(mem))
        rows.append({"hub": hub, "member": mem, "diff_sha256": h, "diff_lines": n})
    io.open(REG, "w", encoding="utf-8", newline="\n").write(
        json.dumps({"threshold": THRESHOLD, "min_lines": MIN_LINES, "pairs": rows},
                   indent=1, sort_keys=True) + "\n")
    fams = len({r["hub"] for r in rows})
    print("登记 %d 对(%d 个家族)-> %s" % (len(rows), fams, os.path.relpath(REG, ROOT)))
    return 0


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="fork 副本不许单边漂移(守卫)")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--update", action="store_true", help="重新登记(有意只改一边时)")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    if a.update:
        return cmd_update()

    if not os.path.exists(REG):
        print("★没有 %s —— 先跑 `python scripts/check_rtl_forks.py --update` 登记一次。"
              % os.path.relpath(REG, ROOT))
        return 1
    reg = json.load(io.open(REG, encoding="utf-8"))
    pairs = reg["pairs"]
    if not pairs:
        # 登记表是空的。空表不能当成「通过」(会变成永绿灯),
        #   所以这时每次都扫一遍:出现新的近似副本就失败,让人决定是合并还是 --update 登记。
        found = discover()
        if found:
            print("★登记表是空的,但扫出了新的近似副本(相似度 >= %.0f%%、>= %d 行):" % (THRESHOLD * 100, MIN_LINES))
            for item in found:
                print("  %s  <->  %s" % (item[0], item[1]))
            print("合并它们,或确认要保留时 `python scripts/check_rtl_forks.py --update` 登记。")
            print("FAIL")
            return 1
        print("fork 副本漂移:登记表是空的,扫了一遍也没有近似副本")
        print("PASS")
        return 0

    bad, gone, ok = [], [], 0
    for r in pairs:
        hub, mem = r["hub"], r["member"]
        if not (os.path.exists(os.path.join(ROOT, hub)) and
                os.path.exists(os.path.join(ROOT, mem))):
            gone.append(r)
            continue
        h, n = _diff(_body(hub), _body(mem))
        if h != r["diff_sha256"]:
            bad.append((r, n))
        else:
            ok += 1
            if a.list:
                print("  OK   差 %4d 行  %s  <->  %s" % (n, hub, mem))

    fams = len({r["hub"] for r in pairs})
    print("\nfork 副本漂移:%d 对 / %d 个家族,%d 对未变" % (len(pairs), fams, ok))
    for r, n in bad:
        print("  ★漂移  %s" % r["hub"])
        print("          %s" % r["member"])
        print("          两者之间的差异 %d 行 -> %d 行。"
              "多半是改了其中一个、忘了另一个。" % (r["diff_lines"], n))
        print("          确认两边都该改 -> 一起改;确认只改一边 -> "
              "`python scripts/check_rtl_forks.py --update` 重新登记,并在 commit 里说清为什么。")
    for r in gone:
        print("  ⚠登记的文件不在了:%s / %s —— 跑 --update 清理" % (r["hub"], r["member"]))
    if bad or gone:
        print("FAIL")
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
