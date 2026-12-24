#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""test_gen_csr.py —— scripts/gen_csr.py 的自检。

    python scripts/test_gen_csr.py

做三件事:
  1. scripts/csr/specs/ 下每份描述都过校验,并且能生成 .v / .h / .md;
  2. 仓库里的生成物(各算子目录的 <名字>_csr.v、sdk 的 .h、docs/csr/)和现在生成的一样(gen_csr.py --check);
  3. 生成的 dw_csr.v + scripts/csr/tb_dw_csr.v 用 iverilog 跑,最后一行必须是 PASS
     (start / done / err / busy / CYCLES / FMT 检查 / 只读与保留地址 / AXI 错拍)。
iverilog 优先用本机的,没有就试 WSL 里的;都没有则退出码 2(check_all 记 SKIP)。
"""
import glob
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_csr  # noqa: E402


def to_wsl(p):
    p = os.path.abspath(p).replace("\\", "/")
    if len(p) > 1 and p[1] == ":":
        p = "/mnt/%s%s" % (p[0].lower(), p[2:])
    return p


def run_iverilog(srcs, workdir):
    out = os.path.join(workdir, "tb.vvp")
    if shutil.which("iverilog") and shutil.which("vvp"):
        cmds = [["iverilog", "-g2012", "-o", out] + srcs, ["vvp", "-n", out]]
    elif shutil.which("wsl"):
        chk = subprocess.run(["wsl", "-e", "bash", "-lc", "which iverilog"], capture_output=True, text=True)
        if chk.returncode != 0:
            return None
        cmds = [["wsl", "-e", "iverilog", "-g2012", "-o", to_wsl(out)] + [to_wsl(s) for s in srcs],
                ["wsl", "-e", "vvp", "-n", to_wsl(out)]]
    else:
        return None
    r = subprocess.run(cmds[0], capture_output=True, text=True, encoding="utf-8", errors="replace")
    if r.returncode != 0:
        return "COMPILE ERROR\n" + r.stdout + r.stderr
    r = subprocess.run(cmds[1], capture_output=True, text=True, encoding="utf-8", errors="replace")
    return r.stdout + r.stderr


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    bad = 0
    specs = sorted(glob.glob(os.path.join(ROOT, "scripts", "csr", "specs", "*.json")))
    if not specs:
        print("FAIL: scripts/csr/specs/ 下没有描述")
        return 1
    with tempfile.TemporaryDirectory(prefix="gen_csr_") as tmp:
        for p in specs:
            try:
                s = gen_csr.load_spec(p)
            except gen_csr.SpecError as e:
                print("FAIL %s: %s" % (os.path.basename(p), e))
                bad += 1
                continue
            for ext, fn in ((".v", gen_csr.gen_rtl), (".h", gen_csr.gen_header), (".md", gen_csr.gen_md)):
                with open(os.path.join(tmp, "%s_csr%s" % (gen_csr.name_of(s), ext)), "w", encoding="utf-8", newline="\n") as f:
                    f.write(fn(s))
            print("OK   生成 %s_csr.v/.h/.md" % gen_csr.name_of(s))

        r = subprocess.run([sys.executable, os.path.join(ROOT, "scripts", "gen_csr.py"), "--check"],
                           capture_output=True, text=True, encoding="utf-8", errors="replace")
        print(("OK  " if r.returncode == 0 else "FAIL") + " 仓库里的生成物: " + (r.stdout.strip().splitlines() or [""])[0])
        bad += r.returncode != 0

        log = run_iverilog([os.path.join(tmp, "dw_csr.v"), os.path.join(ROOT, "scripts", "csr", "tb_dw_csr.v")], tmp)
        if log is None:
            print("SKIP iverilog 不在本机也不在 WSL,单元测试没跑")
            return 1 if bad else 2
        last = log.strip().splitlines()[-1] if log.strip() else ""
        lines = [ln for ln in log.strip().splitlines() if ln.startswith(("PASS", "FAIL"))]
        ok = bool(lines) and lines[-1] == "PASS"
        print(("OK  " if ok else "FAIL") + " tb_dw_csr: " + (lines[-1] if lines else last))
        if not ok:
            print(log)
        bad += not ok
    print("PASS" if bad == 0 else "FAIL %d" % bad)
    return 1 if bad else 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
