#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_dse_select_lean.py —— DSE 的整套选择(第一段 + 读通路宽度 + dse_to_build.pick_rd)由 Lean 编出来的程序重做一遍,
和 models/dse.py 的选择逐字节比(改进清单第 32 条)。

    python scripts/check_dse_select_lean.py

做法:formal/dse/dse_table.py 把 dse.py 对 models/nets/*.json(两块板子)的候选表导出来 —— 每条候选的目标值、C_LUTeq、
预算、档(Python 算的数),再截下 build_config 走一遍时 pick_rd 的每次调用;同时写一份 Python 自己的选择(答案)。
`lake exe dseselect`(formal/DseSelectMain.lean)只读表:读通路合不合法(rd_in_tree / rd_default_ok / array.read_half)
由 Lean 自己判,两段选择用 DseRd.tableSelect / tablePickRd(定理 DseRd.tableSelect_spec:返回的合法、在最好的 (1 + δ)
倍以内、更窄的合法位宽没有一条在 (1 + δ) 以内),印出来的和答案逐字节相同才 PASS。

为什么只当检查、不放进生成流程:Lean 工具链在 Windows 上要走 WSL(`wsl -e bash -lc ...`,第一次编译约 30 秒),
GUI / CLI 的生成路径在纯 Windows 上也要能跑;所以生成照旧由 Python 选,这一项保证两边选的一样。

代价式子本身(目标值、面积)和 Lean 模型对不对得上,是 scripts/check_dse_lean.py 的事(DseRd.lean 的 Z / V / W 行)。
没有 lake → 退出 2(SKIP)。
"""
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FORMAL = os.path.join(ROOT, "formal")


def _posix(p):
    """Windows 路径 → WSL 路径(C:\\dir -> /mnt/c/dir)。"""
    if os.name != "nt":
        return p
    p = os.path.abspath(p)
    return "/mnt/" + p[0].lower() + p[2:].replace("\\", "/")


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    if os.name == "nt" and not shutil.which("wsl"):
        print("SKIP: 没有 WSL —— Lean 工具链装在 WSL 里(formal/README.md 第 8 节)。")
        return 2
    if os.name != "nt" and not shutil.which("bash"):
        print("SKIP: 没有 bash。")
        return 2
    tmp = tempfile.mkdtemp(prefix="dse_select_")
    try:
        tab, ans, got = (os.path.join(tmp, n) for n in ("table.txt", "python.txt", "lean.txt"))
        r = subprocess.run([sys.executable, os.path.join(FORMAL, "dse", "dse_table.py"), tab, ans],
                           capture_output=True, text=True, encoding="utf-8", errors="replace")
        if r.returncode != 0:
            print(r.stdout + r.stderr)
            print("FAIL: dse_table.py 没跑完")
            return 1
        print(r.stdout.strip())
        script = ("source ~/.elan/env 2>/dev/null; cd '%s' || exit 1; command -v lake >/dev/null || exit 42; "
                  "set -o pipefail; lake build dseselect 2>&1 | grep -E '^(error|warning: .*sorry)|Build completed' | tail -20 || exit 43; "
                  "lake exe dseselect '%s' > '%s'" % (_posix(FORMAL), _posix(tab), _posix(got)))
        run = (["wsl", "-e", "bash", "-lc", script] if os.name == "nt" else ["bash", "-lc", script])
        r = subprocess.run(run, capture_output=True, text=True, encoding="utf-8", errors="replace")
        out = ((r.stdout or "") + (r.stderr or "")).strip()
        if r.returncode == 42:
            print("SKIP: 找不到 lake(Lean 4 工具链)。装法见 formal/README.md 第 8 节。")
            return 2
        if out:
            print(out)
        if r.returncode == 43:
            print("FAIL: formal/ 编不过(DseRd.lean 或别的定理证不过)")
            return 1
        if r.returncode != 0:
            print("FAIL: lake exe dseselect 退出码 %d" % r.returncode)
            return 1
        a = open(ans, "rb").read()
        g = open(got, "rb").read()
        la, lg = a.decode("utf-8").splitlines(), g.decode("utf-8").splitlines()
        nc = sum(1 for x in la if x.startswith("C "))
        nflag = sum(len(x.split()[2]) for x in la if x.startswith("S ") and len(x.split()) > 2)
        npr = sum(1 for x in la if x.startswith("P "))
        if a == g:
            print("dseselect: %d 块的两段选择(selectable / sel_all 各一次,%d 次)、%d 个合法性标记、%d 次 pick_rd —— "
                  "与 Python 逐字节相同" % (nc, 2 * nc, nflag, npr))
            print("PASS")
            return 0
        bad = [(i + 1, x, y) for i, (x, y) in enumerate(zip(la, lg)) if x != y]
        for ln, x, y in bad[:10]:
            print("  第 %d 行  Python: %s\n          Lean:   %s" % (ln, x[:160], y[:160]))
        if len(la) != len(lg):
            print("  行数不同:Python %d、Lean %d" % (len(la), len(lg)))
        print("FAIL: Lean 的选择和 dse.py 不一样(%d 行)—— 改了 _rd_pick / rd_in_tree / pick_rd 就要同步改 DseRd.lean" % len(bad))
        return 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
