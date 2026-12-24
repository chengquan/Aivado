#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""doctor.py —— `aivado doctor`:这台机器上,Aivado 的哪几件事现在就能做?

    python aivado.py doctor          # 逐项探测 + 按「能力」汇总
    python aivado.py doctor -v       # 连找到的路径/版本一起打出来

为什么要有这个:不先探测,缺什么只能**一条命令一条命令地撞**出来 ——
  跑 `quickstart` 才知道没 Verilator,跑 `generate` 后进导出树才知道没 RISC-V 工具链,
  跑 `deploy` 才知道板子没插,跑 `gui` 才知道没 PySide6。每次只能发现一个。
  这里一次说完:**哪几件事现在就能做、哪几件不能、以及不能的那件要装什么。**

它只**探测**,不修不装:所有安装命令都只打印出来,由人自己决定。
判据是「真去找那个可执行/模块」,不是「查一个写死的路径表」——
  仓库里已有的定位器(`verilator_env.sh` / `riscv_env.sh`)就是按
  「环境变量 → PATH → 已知安装位置」找的,这里沿用同一套顺序,别另立一张表。
退出码恒为 0:「这台机器缺东西」不是仓库的错,不该让自检变红
  (`scripts/check_all.py` 查的是仓库本身,两回事)。
"""
import argparse
import glob
import io
import os
import platform
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WIN = os.name == "nt"
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from aivado_i18n import T  # noqa: E402  中英输出(默认中文;AIVADO_LANG=en 出英文)
from prepare_model import BIT_TIME, BIT_ROUTES  # noqa: E402  出 bit 的时长和两条路:全仓库只留这一种说法


#   `wsl -- bash -c "...$VAR..."` 会把 `$VAR` 吃成空:`wsl --` 先对命令行做一遍自己的展开。
#     实测(PowerShell 与 Python 都一样):
#         wsl    bash -c 'X=hi; echo "[$X]"'   -> []
#         wsl -- bash -c 'X=hi; echo "[$X]"'   -> []
#         wsl -e bash -c 'X=hi; echo "[$X]"'   -> [hi]   ✓
#         wsl -- bash -c 'X=hi; echo "[\$X]"'  -> [hi]   ✓(自己转义)
#     ⇒ 本文件一律走 `wsl -e`。(把代码写进**脚本文件**再 `wsl -e bash x.sh` 也不受影响 ——
#       变量在文件里,不在命令行上。所以仓库里的 run_*.sh 不受影响。)
WSL = ["wsl", "-e"]

#   这两个相对路径**写成独立常量**,让它们在源码里逐字出现 —— 不是风格洁癖:
#     `scripts/check_portable_paths.py` 会扫脚本里引用的仓库文件是否真的存在,而写成
#     `'. "%s/sdk/baremetal/riscv_env.sh"'` 时它从 `%s/sdk/...` 里抠出的是 `s/sdk/...`
#     → 报 MISSING(假阳性)。拆开之后它能正确解析,于是**顺带校验了这两个文件在**。
ENV_VERILATOR = "src/operator/tb_common/verilator_env.sh"
ENV_RISCV = "sdk/baremetal/riscv_env.sh"


def _run(cmd, timeout=20):
    """跑一条命令拿 stdout+stderr;失败返回 None(绝不抛)。"""
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                           encoding="utf-8", errors="replace")
        return ((r.stdout or "") + (r.stderr or "")).strip()
    except (OSError, subprocess.SubprocessError):
        return None


def _wsl_root():
    r"""本仓库在 WSL 里的路径(C:\dir -> /mnt/c/dir)。从 ROOT 算,不写死开发机。
    ★别用 `wsl wslpath`:传参时反斜杠会被吃掉,路径变成 C:Users<name>…。"""
    return "/mnt/" + ROOT[0].lower() + ROOT[2:].replace("\\", "/")


def _first_line(s):
    return (s or "").splitlines()[0].strip() if s else ""


# ============================== 逐项探测 ==============================
#   每个探测返回 (ok, 一句话, 细节) —— ok=True/False/None(None=有但不确定)
def probe_python():
    v = sys.version_info
    ok = v >= (3, 8)
    return ok, "Python %d.%d.%d" % v[:3], sys.executable


def probe_bash():
    p = shutil.which("bash")
    if not p:
        return False, T("bash 没找到", "bash not found"), ""
    return True, T("bash 有", "bash found"), p


def probe_wsl():
    if not WIN:
        return None, T("非 Windows,不需要 WSL", "not Windows, WSL not needed"), ""
    if not shutil.which("wsl"):
        return False, T("WSL 没找到", "WSL not found"), ""
    out = _run(WSL + ["bash", "-lc", "echo ok; uname -r"])
    if out and "ok" in out:
        return True, T("WSL 可用", "WSL works"), _first_line(out.replace("ok", "").strip())
    return False, T("WSL 在但起不来", "WSL is installed but does not start"), (out or "")[:80]


def probe_verilator():
    """按 verilator_env.sh 同样的顺序找:环境变量 → PATH → nix store。
    ★Windows 上 Verilator 是 Linux 可执行,只能在 WSL 里跑 —— 所以这里**在 WSL 里探**。"""
    #   路径一律从 ROOT 算,**不写死开发机**(check_portable_paths.py 查的就是这个)。
    base = _wsl_root() if WIN else ROOT
    sh = ('. "' + base + "/" + ENV_VERILATOR + '" >/dev/null 2>&1; '
          '"$VERILATOR" --version 2>&1 | head -1')
    out = _run((WSL + ["bash", "-c", sh]) if WIN else ["bash", "-c", sh], timeout=60)
    m = re.search(r"Verilator\s+([0-9]+)\.([0-9]+)", out or "")
    if not m:
        return False, T("Verilator 没找到(要 ≥5.0)", "Verilator not found (need ≥5.0)"), (out or "")[:80]
    major = int(m.group(1))
    return (major >= 5), "Verilator %s.%s%s" % (m.group(1), m.group(2),
                                                "" if major >= 5 else T("(太旧,要 ≥5.0)", " (too old, need ≥5.0)")), ""


def probe_riscv():
    """裸机 RISC-V 工具链。两套三元组并存,沿用 riscv_env.sh 的找法。"""
    base = _wsl_root() if WIN else ROOT
    sh = ('. "' + base + "/" + ENV_RISCV + '" >/dev/null 2>&1; '
          '"${RV}gcc" --version 2>&1 | head -1')
    out = _run((WSL + ["bash", "-c", sh]) if WIN else ["bash", "-c", sh], timeout=60)
    #   判据必须认**三元组**,不能只认 "gcc":RV 为空时 `"${RV}gcc"` 就是宿主机的 gcc
    #     (报 "gcc (Ubuntu 11.4.0...)"),只认 "gcc" 会把宿主 gcc 当成裸机工具链 —— 假阳性。
    low = (out or "").lower()
    if out and ("riscv" in low or "none-elf" in low):
        return True, _first_line(out)[:62], ""
    if out and "gcc" in low:
        return False, T("只找到宿主机 gcc,不是裸机 RISC-V 工具链", "only the host gcc found, not a bare-metal RISC-V toolchain"), \
            _first_line(out)[:70]
    return False, T("裸机 RISC-V 工具链没找到", "bare-metal RISC-V toolchain not found"), (out or "")[:80]


def probe_vivado():
    p = shutil.which("vivado") or shutil.which("vivado.bat")
    if not p:
        cands = sorted(glob.glob("C:/AMDDesignTools/*/Vivado/bin/vivado.bat")
                       + glob.glob("C:/Xilinx/Vivado/*/bin/vivado.bat"))
        p = cands[-1] if cands else None
    if not p:
        return False, T("Vivado 没找到", "Vivado not found"), ""
    m = re.search(r"(20\d\d\.\d)", p)
    return True, "Vivado %s" % (m.group(1) if m else T("(版本未知)", "(version unknown)")), p


def probe_xsct():
    p = shutil.which("xsct") or shutil.which("xsct.bat")
    if not p:
        cands = sorted(glob.glob("C:/AMDDesignTools/*/Vitis/bin/xsct.bat"))
        p = cands[-1] if cands else None
    return (bool(p), T("xsct 有", "xsct found") if p else T("xsct 没找到(上板要用)", "xsct not found (needed for the board)"), p or "")


def probe_gui_deps():
    import importlib.util
    miss = [m for m in ("PySide6", "NodeGraphQt") if importlib.util.find_spec(m) is None]
    if miss:
        return False, T("缺 %s", "missing %s") % ", ".join(miss), sys.executable
    return True, T("PySide6 + NodeGraphQt 都在", "PySide6 + NodeGraphQt present"), sys.executable


def probe_serial():
    """有哪些串口 —— 上板要用。不开口、不碰板子,只列名字。
    ★aivado.py 的 `deploy --check` 拿「串口:」(英文 "serial ports: ")后面那串当端口列表,改措辞要两边一起改。"""
    if not WIN:
        ports = sorted(glob.glob("/dev/ttyUSB*") + glob.glob("/dev/ttyACM*"))
        return (bool(ports), (T("串口:", "serial ports: ") + " ".join(ports)) if ports else T("没有串口", "no serial port"), "")
    out = _run(["powershell.exe", "-NoProfile", "-Command",
                "[System.IO.Ports.SerialPort]::GetPortNames() -join ' '"])
    ports = (out or "").split()
    if not ports:
        return False, T("没有串口(板子没插/没上电,或驱动没装)", "no serial port (board not plugged in / not powered, or no driver)"), ""
    return True, T("串口:", "serial ports: ") + " ".join(sorted(ports)), ""


def probe_weights():
    """有几个模型的固件和权重已经在盘上 —— 决定能不能上板跑真模型。
    判据和 `python aivado.py prepare --all` 是同一个(prepare_model.summary 的 data_ready:固件和全部数据文件都在;
    bit 不算在这里,deploy 不烧 bit)。有一个模型齐了,这一项就算「能」;缺的那些单列出来。
    返回的第 4 个值是给 main() 汇总用的 (齐了的, 没齐的, 清单有问题的)。"""
    import prepare_model as pm
    if not os.path.isdir(pm.DEPLOY):
        return None, T("找不到 models/deploy/", "models/deploy/ not found"), ""
    have, miss, bad = [], [], []
    for name, _m, _items, summ, err in pm.collect_all():
        if err:
            bad.append(name)
        elif summ["data_ready"]:
            have.append(name)
        else:
            miss.append(name)
    WEIGHTS_STATE[:] = [have, miss, bad]
    total = len(have) + len(miss) + len(bad)
    if not total:
        return None, T("models/deploy/ 里没有清单", "no manifest under models/deploy/"), ""
    msg = T("%d / %d 个模型的固件和权重在盘上", "firmware + weights on disk for %d of %d models") % (len(have), total)
    detail = ""
    if miss or bad:
        detail = T("齐了的:%s;没齐的:%s%s。逐项:python aivado.py prepare --all",
                   "ready: %s; not ready: %s%s. Item by item: python aivado.py prepare --all") % (
            ",".join(have) or T("无", "none"), ",".join(miss) or T("无", "none"),
            (T(";清单有问题的:", "; bad manifests: ") + ",".join(bad)) if bad else "")
    return (True if have else False), msg, detail


WEIGHTS_STATE = [[], [], []]        # probe_weights 填:[齐了的, 没齐的, 清单有问题的]


PROBES = [
    ("python",    probe_python,    T("跑本仓库所有 Python 工具", "run all Python tools in this repo")),
    ("bash",      probe_bash,      T("跑 .sh 脚本", "run .sh scripts")),
    ("wsl",       probe_wsl,       T("Windows 上跑 Verilator / 编裸机固件", "Verilator / bare-metal firmware builds on Windows")),
    ("verilator", probe_verilator, T("RTL 仿真(≥5.0)", "RTL simulation (≥5.0)")),
    ("riscv-gcc", probe_riscv,     T("编裸机驱动/固件", "build the bare-metal driver/firmware")),
    ("vivado",    probe_vivado,    T("综合出 bit", "synthesize a bitstream")),
    ("xsct",      probe_xsct,      T("烧 bit / 灌权重", "program the bit / load weights")),
    ("gui-deps",  probe_gui_deps,  T("算子画布 GUI", "operator-canvas GUI")),
    ("serial",    probe_serial,    T("上板跑(UART)", "run on the board (UART)")),
    ("weights",   probe_weights,   T("上板跑真模型的权重 blob", "weight blobs for running real models on the board")),
]

#   ---- 能力 = 需要哪几项都为真(这张表是本脚本的结论,别和上面的探测混在一起)----
CAPS = [
    (T("① 解析式 DSE / 生成整套工程", "① analytical DSE / generate a full project"), ["python"],
     "python aivado.py dse models/nets/resnet20.json --brief\n"
     "     python aivado.py generate models/nets/resnet20.json work/resnet20_soc"),
    (T("② 一条命令走完 DSE→生成→RTL 仿真对 golden", "② one command: DSE → generate → RTL simulation vs. golden"),
     ["python", "bash", "verilator", "riscv-gcc"],
     "python aivado.py quickstart"),
    (T("③ 导出工程里逐算子跑仿真", "③ per-operator simulation inside an exported project"), ["bash", "verilator", "riscv-gcc"],
     "cd work/resnet20_soc && bash run_sim.sh"),
    #   出 bit 有两条路(仓库里某个模型的 / 导出工程自己的),两条路各管什么、要多久,都引 prepare_model 里那一句
    #     (全仓库只留一种说法)。导出工程那条路第一次要先生成存储控制器和 axi_cdc 的 IP。
    (T("④ 综合出 bit", "④ synthesize a bitstream"),
     ["vivado"],
     T("python aivado.py build <模型> --for-deploy --dry-run   # 仓库里某个模型的 bit(部署清单认这一颗);去掉 --dry-run 才真的启动 Vivado\n"
       "     cd work/resnet20_soc && bash fpga/zcu102/scripts/run_stage2.sh --stage-only   # 导出工程自己的 bit:先只摆 staging 验路径,\n"
       "                                              # 去掉 --stage-only 才综合(首次须先生成 axi_cdc 等板级 IP,脚本头注列了前置)\n"
       "     时长:" + BIT_TIME,
       "python aivado.py build <model> --for-deploy --dry-run   # the bit of a model in this repo (the one the manifests expect); drop --dry-run to really start Vivado\n"
       "     cd work/resnet20_soc && bash fpga/zcu102/scripts/run_stage2.sh --stage-only   # an exported project's own bit: stage files first to check paths,\n"
       "                                              # drop --stage-only to synthesize (first generate the axi_cdc board IPs; see the script header)\n"
       "     duration: " + BIT_TIME)),
    (T("⑤ 上板跑真模型", "⑤ run real models on the board"), ["xsct", "serial", "weights"],
     T("python aivado.py prepare --all                     # 每个模型的 bit / 固件 / 权重在不在,缺的怎么补\n"
       "     python aivado.py deploy <模型> --check            # 不碰板子,只核对(含串口)\n"
       "     python aivado.py deploy <模型>                    # 先按 prepare 给的命令把 bit 烧上",
       "python aivado.py prepare --all                     # bit / firmware / weights per model, and how to get what is missing\n"
       "     python aivado.py deploy <model> --check           # checks only, does not touch the board (serial port included)\n"
       "     python aivado.py deploy <model>                   # program the bit first with the command prepare prints")),
    (T("⑥ 算子画布 GUI", "⑥ operator-canvas GUI"), ["gui-deps"], "python aivado.py gui"),
]

FIX = {
    "verilator": T("WSL 里装 Verilator ≥5.0(apt 的通常太旧;nix/oss-cad-suite 都行)。"
                   "已装但不在 PATH:VERILATOR=/path/to/verilator",
                   "install Verilator ≥5.0 in WSL (apt's is usually too old; nix / oss-cad-suite both work). "
                   "Installed but not on PATH: VERILATOR=/path/to/verilator"),
    "riscv-gcc": T("xPack riscv-none-elf-gcc(本仓库交付固件的 md5 就是用它重编出来的)。"
                   "已装但不在默认位置:RV=/path/to/<triple>- ",
                   "xPack riscv-none-elf-gcc (the shipped firmware md5s were reproduced with it). "
                   "Installed somewhere else: RV=/path/to/<triple>- "),
    "wsl":       T("wsl --install -d Ubuntu-22.04(Windows 上 Verilator/裸机工具链都在 WSL 里)",
                   "wsl --install -d Ubuntu-22.04 (on Windows, Verilator and the bare-metal toolchain live in WSL)"),
    "vivado":    T("装 AMD Vivado(本仓库用 2025.2);只做 DSE/仿真的话不需要它",
                   "install AMD Vivado (this repo uses 2025.2); not needed for DSE / simulation only"),
    "xsct":      T("随 AMD Vitis 一起装;只有上板才需要", "comes with AMD Vitis; only needed for the board"),
    "gui-deps":  'winget install Python.Python.3.12 && '
                 'py -3.12 -m pip install PySide6-Essentials NodeGraphQt "setuptools<81"'
                 + T("  (★必须**原生 Windows** 的 Python;WSL/WSLg 那条路是死的)",
                     "  (★must be a **native Windows** Python; WSL/WSLg does not work)"),
    "serial":    T("插上板子并上电;这块板是 CP2108 四口 USB-UART,固件那一路是**第 4 个**口",
                   "plug in and power the board; it has a 4-port CP2108 USB-UART, the firmware UART is the **4th** port"),
    "bash":      T("Windows 上随 Git for Windows 一起装", "on Windows it comes with Git for Windows"),
}


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(prog="python aivado.py doctor", description=T("探测这台机器能做 Aivado 的哪几件事", "probe which Aivado tasks this machine can do"))
    ap.add_argument("-v", "--verbose", action="store_true", help=T("连路径/版本一起打", "also print paths / versions"))
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    os.chdir(ROOT)

    print("=" * 74)
    print(T("aivado doctor —— 这台机器(%s %s)", "aivado doctor -- this machine (%s %s)") % (platform.system(), platform.release()))
    print("=" * 74)
    res = {}
    for name, fn, why in PROBES:
        try:
            ok, msg, detail = fn()
        except Exception as e:                      # 探测本身绝不能把命令搞崩
            ok, msg, detail = False, T("探测出错:%s", "probe failed: %s") % e, ""
        res[name] = bool(ok)
        mark = "  OK " if ok else ("  ?? " if ok is None else "  -- ")
        print("%s%-11s %-46s %s" % (mark, name, msg, why))
        if a.verbose and detail:
            print("              %s" % detail)

    print("\n" + "-" * 74)
    print(T("能做什么:", "What this machine can do:"))
    missing_any = set()
    for cap, need, how in CAPS:
        lack = [n for n in need if not res.get(n)]
        if lack:
            missing_any.update(lack)
            print("  ✗ %s" % cap)
            print(T("      缺:%s", "      missing: %s") % ", ".join(lack))
        else:
            print("  ✓ %s" % cap)
            print("      %s" % how)
        if "weights" in need:
            have, miss, bad = WEIGHTS_STATE
            if have or miss or bad:
                #   和 `prepare --all` 末尾印的是同一句(prepare_model.overall):固件 + 权重齐了几份、连 bit 也在盘上的几份,分开说。
                import prepare_model as _pm
                print("      " + _pm.overall()[0])
    print("-" * 74)
    tools = sorted(n for n in missing_any if n in FIX)
    if tools:
        print(T("要装 / 要接的东西:", "To install or plug in:"))
        for n in tools:
            print("  %-11s %s" % (n, FIX[n]))
    have, miss, bad = WEIGHTS_STATE
    if miss or bad:
        print(T("要生成的文件(不是安装):", "Files to generate (not an install):"))
        print(T("  %d 个模型的固件或权重不在盘上:%s", "  firmware or weights are not on disk for %d model(s): %s")
              % (len(miss) + len(bad), ", ".join(miss + bad)))
        print(T("  权重是生成物、按政策不入库。`python aivado.py prepare --all` 列出每个模型还差哪个文件、用哪条命令生成;"
                "大权重第一次灌进板上的 DDR 之后一直在,之后用 --skip-weights。",
                "  Weights are generated files and by policy not in the repo. `python aivado.py prepare --all` lists the missing "
                "files per model and the command that generates each; large weights stay in the board's DDR after the first "
                "load, use --skip-weights after that."))
    if not tools and not (miss or bad):
        print(T("这台机器上全部能力都能跑。", "Everything works on this machine."))
    print(BIT_ROUTES)
    print(T("\n★本命令只探测,不装不改。它查的是**这台机器**;仓库自身的自检是"
            "`python aivado.py check`(两回事)。",
            "\n★This command only probes; it installs and changes nothing. It checks **this machine**; "
            "the repo's own self-checks are `python aivado.py check` (a different thing)."))
    return 0                                       # 恒 0:缺工具不是仓库的错


if __name__ == "__main__":
    sys.exit(main())
