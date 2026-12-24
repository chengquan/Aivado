#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""test_rtl_netlist_baseline.py —— rtl_netlist_baseline.py 的 --jobs 2 不许两个配置共用 Vivado 工作目录。

假的 Vivado(替换 subprocess.call):在 cwd 里用独占方式建 gelu_lut.hex(模仿 rtl_netlist_sig.tcl 的 file copy),
停 0.3 秒再删,然后写出两个指纹文件。两个配置并行跑,共用 cwd 时第二个独占创建就失败 -> rc=1。
负对照:把 run_one 的 cwd 改成输出目录 -> 本测试 FAIL。
"""
import os
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import rtl_netlist_baseline as B  # noqa: E402


def fake_call(cmd, stdout=None, stderr=None, cwd=None):
    pfx = cmd[cmd.index("-tclargs") + 2]
    hexf = os.path.join(cwd, "gelu_lut.hex")
    try:
        fd = os.open(hexf, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
    except FileExistsError:
        return 1
    time.sleep(0.3)
    os.close(fd)
    os.remove(hexf)
    for suf in ("_sig.txt", "_optsig.txt"):
        open(pfx + suf, "w").close()
    return 0


def main():
    try:   # Windows 控制台默认 cp1252 / 936,打印中文或 ★ 会抛 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    B.subprocess.call = fake_call
    names = list(B.CONFIGS)[:2]
    with tempfile.TemporaryDirectory() as out:
        lock, results = threading.Lock(), {}
        ts = [threading.Thread(target=B.run_one, args=("vivado", B.ROOT, out, n, lock, results)) for n in names]
        for t in ts:
            t.start()
        for t in ts:
            t.join()
        ok = all(results[n][2] for n in names)
        dirs = {B.work_dir(out, n) for n in names}
    print("两个配置并行:%s;工作目录 %d 个" % ("都过" if ok else "有失败", len(dirs)))
    print("PASS" if ok and len(dirs) == len(names) else "FAIL")
    return 0 if ok and len(dirs) == len(names) else 1


if __name__ == "__main__":
    sys.exit(main())
