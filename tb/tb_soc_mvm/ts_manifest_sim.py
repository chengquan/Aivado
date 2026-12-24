#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ts_manifest_sim.py —— 拿一份部署清单(缺省 models/deploy/tinystories.json),在 SoC 仿真台 tb/tb_soc_mvm 里
把**交付的那份固件**整段跑一遍,按清单自己的 until / expect 判(和板上 fpga/board/runcap.ps1 同一判据)。
2026-12-09 TinyStories 搬到纯 PS 平台时写的(docs/rtl-cleanup/2026-12-09-pl-ddr-rm-ts.md);没上板之前,这就是它的证据。

步骤(全在 WSL 里跑:Verilator >= 5、xPack riscv-none-elf-gcc,都是 build_qwen.sh / build.sh 自己找的那一套):
  1. 台:按清单 bit_build 里那个入口 tcl(如 fpga/zcu102_psddr/build_deit_pso.tcl)的 -verilog_define 编 tb_soc_mvm。
     只去掉板级顶层才读的几个(DRAM_WIDE / TS_WIDE / ACC_MAXI_DW / SOC_*MHZ:src/ 里没人读,TS_WIDE 换成 DRAM_DW=256),
     build.sh 自己加的五个(TOUT_T16 / MATRIX_TOUT_T16 / EL_TOUT_T16 / DISABLE_CONV / DISABLE_CONVINT8)要求 tcl 里也有,
     其余逐个原样传(EXTRA_DEFS),再加 TB_DRAM_256M(固件的 KV / 权重地址在 72 MB 之外)。
  2. 固件:照清单 firmware_build 里那条 build_qwen.sh 命令编到工作目录,md5 必须等于清单的 firmware_md5 ——
     仿真跑的就是交付那一份,不是另编的仿真版。
  3. 镜像:ELF → +IMAGE(scripts/make_hex.py);清单的 loads → +DISK(字寻址 hex,按装载地址);
     elem 激活表(fpga/zcu102_psddr/*_lut.hex,$readmemh 按相对路径找)拷进工作目录。
  4. 跑:串口输出里出现 until 那一行就停(结束本脚本自己起的仿真进程);+MAX_CYCLES 兜底。
  5. 判:until 出现、expect 每一行都出现 → 退出 0;否则 1(构建 / 固件 md5 / 镜像出错也是 1)。

usage(在仓库根目录,WSL):
  python3 tb/tb_soc_mvm/ts_manifest_sim.py [--manifest models/deploy/tinystories.json] [--work /tmp/ts_sim]
      [--tb-root <放 src/ 和 tb/ 的根;缺省本仓库。拷到 WSL 的 /tmp 下编会快很多>] [--no-build]
      [--max-cycles 600000000] [--threads 4] [--jobs 2]
"""
import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
MEM_BASE = 0x80000000
#   板级顶层 / 平台才读的宏:src/ 里没有读者(TS_WIDE 由 DRAM_DW=256 代替)
BOARD_ONLY = re.compile(r"^(DRAM_WIDE|TS_WIDE|ACC_MAXI_DW=.*|SOC_\d+MHZ)$")
#   tb/tb_soc_mvm/build.sh 自己就传的(TOUT_DW=16 时):要求 bit 的宏集里也有,否则台和 bit 不是一个配置
BUILD_SH_OWN = ("TOUT_T16", "MATRIX_TOUT_T16", "EL_TOUT_T16", "DISABLE_CONV", "DISABLE_CONVINT8")

for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass


def die(msg):
    print("★FAIL " + msg)
    sys.exit(1)


def bit_defines(man):
    """清单 bit_build 里那个入口 tcl 的 -verilog_define(按出现顺序)。"""
    bb = man.get("bit_build", "")
    m = re.search(r"cd\s+(fpga/\S+?)\s*&&.*?-source\s+(\S+\.tcl)", bb)
    if not m:
        die("清单的 bit_build 里找不到 `cd fpga/... && vivado ... -source <入口>.tcl`:%r" % bb[:120])
    tcl = os.path.join(ROOT, m.group(1), m.group(2))
    if not os.path.exists(tcl):
        die("入口 tcl 不在:%s" % tcl)
    defs = re.findall(r"-verilog_define\s+(\S+)", open(tcl, encoding="utf-8").read())
    return os.path.relpath(tcl, ROOT).replace(os.sep, "/"), defs


def tb_config(defs):
    if "TS_WIDE" not in defs:
        die("bit 的宏集里没有 TS_WIDE(256 位 DRAM 路);本台只按 DRAM_DW=256 编")
    miss = [d for d in BUILD_SH_OWN if d not in defs]
    if miss:
        die("tb_soc_mvm/build.sh 固定传 %s,而 bit 的宏集里没有 %s —— 台和 bit 不是一个配置" % (" ".join(BUILD_SH_OWN), " ".join(miss)))
    extra = [d for d in defs if not BOARD_ONLY.match(d) and d not in BUILD_SH_OWN] + ["TB_DRAM_256M"]
    return " ".join("+define+" + d for d in extra)


def build_tb(tb_root, extra_defs, threads, jobs):
    env = dict(os.environ, DRAM_DW="256", TOUT_DW="16", EXTRA_DEFS=extra_defs, SIM_THREADS=str(threads), VL_JOBS=str(jobs))
    log = os.path.join(tb_root, "tb", "tb_soc_mvm", "build", "ts_manifest_sim_build.log")
    os.makedirs(os.path.dirname(log), exist_ok=True)
    print("[tb] bash tb/tb_soc_mvm/build.sh   (根 %s;EXTRA_DEFS=%s;SIM_THREADS=%s VL_JOBS=%s;日志 %s)"
          % (tb_root, extra_defs, threads, jobs, log), flush=True)
    t0 = time.time()
    with open(log, "w") as f:
        r = subprocess.run(["bash", os.path.join(tb_root, "tb", "tb_soc_mvm", "build.sh")], cwd=tb_root, env=env,
                           stdout=f, stderr=subprocess.STDOUT)
    if r.returncode != 0:
        die("台编不过(rc=%d),看 %s" % (r.returncode, log))
    print("[tb] 编好了(%.0f s)" % (time.time() - t0), flush=True)


def tb_binary(tb_root, extra_defs):
    #   和 build.sh 的 Mdir 命名一样:build_vl_dw256_v16_<EXTRA_DEFS 只留字母数字、转小写>
    suf = "_" + re.sub(r"[^0-9A-Za-z]", "", extra_defs).lower()
    p = os.path.join(tb_root, "tb", "tb_soc_mvm", "build_vl_dw256_v16" + suf, "tb_soc_mvm")
    if not os.path.exists(p):
        die("台的可执行文件不在:%s(先不带 --no-build 跑一次)" % p)
    return p


def build_firmware(man, work):
    fb = man.get("firmware_build", "")
    m = re.search(r"build_qwen\.sh\s+([A-Za-z0-9_]+)\s+'([^']*)'", fb)
    if not m:
        die("清单的 firmware_build 里找不到 build_qwen.sh <名字> '<宏>':%r" % fb[:120])
    name, defs = m.group(1), m.group(2)
    print("[fw] bash sdk/baremetal/build_qwen.sh %s '%s' %s %s" % (name, defs, name, work), flush=True)
    r = subprocess.run(["bash", "sdk/baremetal/build_qwen.sh", name, defs, name, work], cwd=ROOT,
                       capture_output=True, text=True, encoding="utf-8", errors="replace")
    elf, bn = os.path.join(work, name + ".elf"), os.path.join(work, name + ".bin")
    if r.returncode != 0 or not os.path.exists(bn):
        die("固件编不过:%s" % ((r.stdout + r.stderr).strip().splitlines() or ["?"])[-1])
    got = hashlib.md5(open(bn, "rb").read()).hexdigest()
    want = man.get("firmware_md5", "")
    print("[fw] md5 %s(清单 %s)" % (got, want), flush=True)
    if got != want:
        die("编出来的固件 md5 和清单的 firmware_md5 不一样 —— 仿真跑的就不是交付那一份")
    return elf


def hexlines(addr, data):
    if (addr - MEM_BASE) % 4:
        die("装载地址 %#x 不是 4 字节对齐" % addr)
    data = data + b"\0" * (-len(data) % 4)
    out = ["@%x" % ((addr - MEM_BASE) // 4)]
    for i in range(0, len(data), 4):
        out.append("%08x" % int.from_bytes(data[i:i + 4], "little"))
    return out


def make_images(man, elf, work):
    img = os.path.join(work, "image.hex")
    r = subprocess.run([sys.executable, os.path.join(ROOT, "scripts", "make_hex.py"), elf, img, "0x80000000"],
                       capture_output=True, text=True, encoding="utf-8", errors="replace")
    if r.returncode != 0:
        die("make_hex.py 失败:%s" % (r.stdout + r.stderr).strip()[-200:])
    lines = []
    for L in man.get("loads", []):
        fp = os.path.join(ROOT, L["file"])
        if not os.path.exists(fp):
            die("装载项 %s 的文件不在:%s(生成:%s)" % (L["tag"], L["file"], str(man.get("blob_build", "?")).split("   ")[0]))
        addr = int(L["addr"], 16)
        data = open(fp, "rb").read()
        if not (MEM_BASE <= addr and addr + len(data) <= MEM_BASE + 0x10000000):
            die("装载项 %s [%#x, %#x) 不在仿真台 DRAM(TB_DRAM_256M:0x80000000..0x8FFFFFFF)里" % (L["tag"], addr, addr + len(data)))
        lines += hexlines(addr, data)
        print("[img] %s: %s -> %#x(%d 字节)" % (L["tag"], L["file"], addr, len(data)), flush=True)
    disk = os.path.join(work, "disk.hex")
    with open(disk, "w") as f:
        f.write("\n".join(lines) + "\n")
    for h in ("gelu_lut.hex", "gelu_new_lut.hex", "silu_lut.hex"):
        src = os.path.join(ROOT, "fpga", "zcu102_psddr", h)
        if os.path.exists(src):
            shutil.copy(src, work)
    return img, disk


def run(tb, img, disk, work, until, max_cycles):
    argv = [tb, "+IMAGE=" + img, "+DISK=" + disk, "+MAX_CYCLES=%d" % max_cycles, "+PROGRESS=10000000"]
    log = os.path.join(work, "sim.log")
    print("[sim] (cd %s && %s) > %s" % (work, " ".join(argv), log), flush=True)
    t0 = time.time()
    p = subprocess.Popen(argv, cwd=work, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    #   buf = 串口字节流。台自己的进度行 "[tb_soc] cycle N\n" 会插在半个词中间(+PROGRESS 不看串口打到哪),
    #   收到就从 buf 里剔掉,until / expect 按剔掉以后的判;sim.log 和屏幕上照原样。
    buf, last_cyc, seen = bytearray(), 0, False
    with open(log, "wb") as f:
        while True:
            c = p.stdout.read(1)
            if not c:
                break
            f.write(c)
            buf += c
            sys.stdout.buffer.write(c)          # 原样转出(固件打的中文是 UTF-8)
            if c == b"\n":
                sys.stdout.buffer.flush()
                m = re.search(rb"\[tb_soc\] cycle (\d+)\n$", bytes(buf[-64:]))
                if m:
                    last_cyc = int(m.group(1))
                    del buf[len(buf) - len(m.group(0)):]   # 台的进度行不是串口输出,剔掉再判
                if seen:
                    break
            if not seen and until and buf.endswith(until.encode()):
                seen = True
    if p.poll() is None:
        p.terminate()
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
    wall = time.time() - t0
    print("\n[sim] 停在 %s;墙钟 %.0f s;最后一个进度点 cycle %d(+PROGRESS 每 1000 万拍一个)"
          % ("until 那一行之后" if seen else "仿真自己结束(MAX_CYCLES 或 $finish)", wall, last_cyc), flush=True)
    return buf.decode("utf-8", errors="replace")


def main():
    ap = argparse.ArgumentParser(description="部署清单的固件在 tb_soc_mvm 里整段跑,按清单 until / expect 判")
    ap.add_argument("--manifest", default="models/deploy/tinystories.json")
    ap.add_argument("--work", default="/tmp/ts_manifest_sim")
    ap.add_argument("--tb-root", default=ROOT)
    ap.add_argument("--no-build", action="store_true")
    ap.add_argument("--max-cycles", type=int, default=600000000)
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--jobs", type=int, default=2)
    a = ap.parse_args()
    import json
    man = json.load(open(os.path.join(ROOT, a.manifest), encoding="utf-8-sig"))
    os.makedirs(a.work, exist_ok=True)
    tcl, defs = bit_defines(man)
    extra = tb_config(defs)
    print("[cfg] 清单 %s:bit %s,入口 %s" % (a.manifest, man.get("bit"), tcl), flush=True)
    if not a.no_build:
        build_tb(a.tb_root, extra, a.threads, a.jobs)
    tb = tb_binary(a.tb_root, extra)
    elf = build_firmware(man, os.path.abspath(a.work))
    img, disk = make_images(man, elf, a.work)
    out = run(tb, img, disk, a.work, man.get("until", ""), a.max_cycles)
    bad = 0
    if man.get("until") and man["until"] not in out:
        print("[verdict] FAIL: until %r 没出现" % man["until"])
        bad += 1
    for e in man.get("expect", []):
        ok = e in out
        bad += not ok
        print("[verdict] %s  %r" % ("ok     " if ok else "MISSING", e))
    for pat in (r"\[TTFT_RAW cycles=\d+\]", r"\[TS_DECODE cycles=\d+ tokens=\d+\]"):
        m = re.search(pat, out)
        if m:
            print("[cycles] " + m.group(0))
    print("[verdict] %s" % ("PASS" if bad == 0 else "FAIL"))
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
