#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_dse_lean.py [--full] —— DSE 的 Python 实现(models/dse.py)和 Lean 模型(formal/AivadoFormal/Dse.lean,
读通路那一段在 DseRd.lean)逐项对拍。

    python scripts/check_dse_lean.py          # 快档(check_all 用):成本 / 预算 / 档位 / 选型全导,层延迟只导一部分网格
    python scripts/check_dse_lean.py --full   # 全量,同 formal/dse/run_dse_check.sh(约 26 万项)

做法:formal/dse/dse_dump.py 用这个 Python 把 dse.py 对 models/nets/*.json 的结果导成文本,
`i8ref dse-check`(formal/Main.lean)用 Dse.lean / DseRd.lean 里定理用的那几个函数逐项重算、逐项比,一项对不上就 FAIL。
选择本身由 Lean 编出来的程序重做、和 Python 逐字节比的是 scripts/check_dse_select_lean.py(改进清单第 32 条)。
改了 dse.py 的式子或常数,要同步改 Dse.lean(并重证那里的定理),否则这一项会红 —— 这正是它的用处:
  论文里「Python 的 DSE 与 Lean 模型逐项一致」那句话靠它维持。

Lean 工具链:Windows 上在 WSL 里(`wsl -e bash -lc ...`,`~/.elan`),Linux 上在本机。没有 lake → 退出 2(SKIP),
并印出怎么装 / 怎么跑。第一次跑要编译整个 formal/ 库(多核约 30 秒)。
"""
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FORMAL = os.path.join(ROOT, "formal")


def _posix(p):
    """Windows 路径 → WSL 路径(C:\\dir -> /mnt/c/dir);别用 `wsl wslpath`,它会吃掉反斜杠(doctor.py 同一条)。"""
    if os.name != "nt":
        return p
    p = os.path.abspath(p)
    return "/mnt/" + p[0].lower() + p[2:].replace("\\", "/")


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    full = "--full" in sys.argv[1:]
    if os.name == "nt" and not shutil.which("wsl"):
        print("SKIP: 没有 WSL —— Lean 工具链装在 WSL 里(formal/README.md 第 8 节)。")
        return 2
    if os.name != "nt" and not shutil.which("bash"):
        print("SKIP: 没有 bash。")
        return 2
    tmp = tempfile.mkdtemp(prefix="dse_lean_")
    try:
        dump = os.path.join(tmp, "dse_dump.txt")
        cmd = [sys.executable, os.path.join(FORMAL, "dse", "dse_dump.py"), dump] + ([] if full else ["--fast"])
        r = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
        if r.returncode != 0:
            print(r.stdout + r.stderr)
            print("FAIL: dse_dump.py 没跑完")
            return 1
        print(r.stdout.strip())
        #   42 = 没有 lake(SKIP);lake build 失败照实报 FAIL(Dse.lean 证不过也算)
        script = ("source ~/.elan/env 2>/dev/null; cd '%s' || exit 1; command -v lake >/dev/null || exit 42; "
                  "set -o pipefail; lake build i8ref 2>&1 | grep -E '^(error|warning: .*sorry)|Build completed' | tail -20 || exit 43; "
                  "lake exe i8ref dse-check '%s'" % (_posix(FORMAL), _posix(dump)))
        run = (["wsl", "-e", "bash", "-lc", script] if os.name == "nt" else ["bash", "-lc", script])
        r = subprocess.run(run, capture_output=True, text=True, encoding="utf-8", errors="replace")
        out = (r.stdout or "") + (r.stderr or "")
        if r.returncode == 42:
            print("SKIP: 找不到 lake(Lean 4 工具链)。装法见 formal/README.md 第 8 节(elan,lean-toolchain 里的版本);"
                  "装好后:cd formal && lake build && bash dse/run_dse_check.sh")
            return 2
        print(out.strip())
        if r.returncode == 43:
            print("FAIL: formal/ 编不过(Dse.lean 或别的定理证不过)")
            return 1
        ok = r.returncode == 0 and "与 Python 不一致 0 项" in out
        print("PASS" if ok else "FAIL: dse.py 和 Dse.lean 对不上 —— 改了 dse.py 的式子 / 常数就要同步改 Dse.lean")
        return 0 if ok else 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
