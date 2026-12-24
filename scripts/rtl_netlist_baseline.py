#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""rtl_netlist_baseline.py —— 按一组固定配置给加速器顶层拍网表指纹(scripts/rtl_netlist_sig.tcl),
存成基线,供算子重构的各批次比对「电路没变」。

    python scripts/rtl_netlist_baseline.py --list
    python scripts/rtl_netlist_baseline.py --out <目录> [--jobs 2] [配置名 ...]
    python scripts/rtl_netlist_baseline.py --out <目录> --root <另一个工作副本> llm_t16

不给配置名就跑全部。每个配置一次 Vivado batch(6-15 分钟,约 8 GB 内存);--jobs 控制同时几个
(机器是共用的,默认 1,最多建议 2)。每个配置输出 <out>/<名字>_sig.txt / _optsig.txt / _util.rpt /
_optutil.rpt,外加 <out>/runtimes.txt 记每个配置的耗时和退出码。

配置为什么是这八个(详见 docs/算子重构-模板与路线.md「网表指纹配置」一节):
  cnn_t32 / cnn_t32_dw / cnn_t64 / llm_t16   四颗交付 bit 的宏集(取自 fpga/ooc/ooc_acc_top.tcl)
  flat_all       aivado_acc_flat.v + DRAM_WIDE:唯一编进 ops/conv 和非逐通道 INT8 卷积的配置
  llm_t16_notout llm_t16 去掉全局 TOUT_T16、只留矩阵档位宏 MATRIX_TOUT_T16:
                 矩阵的 Tout 档位只能从 MATRIX_TOUT_T16(旧名 MX_TOUT_T16)来,档位宏改名时漏改一处就会改变这份网表
                 (llm_t16 有全局 TOUT_T16 兜底,继承桥会把漏改掩盖掉)
  llm_mx_t16     交付 bit llm_mx_pso 的宏集(fpga/zcu102_psddr/build_llm_mx_pso.tcl):唯一编进 GEMM 的 MX 档(ACC_MX_OP)
  cnn_t32_fuse   交付 bit cnn_pso_fuse 的宏集(build_cnn_pso_fuse.tcl,平铺顶层 aivado_acc_flat_fuse.v):唯一编进融合卷积 convdw

比对用 scripts/rtl_netlist_cmp.py cmp <基线 _sig.txt> <新 _sig.txt>。
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

LLM_T16_NOTOUT = ["DRAM_WIDE", "TS_WIDE", "ACC_MAXI_DW=256", "MATRIX_TOUT_T16", "EL_TOUT_T16",
                  "DISABLE_CONV", "DISABLE_CONVINT8", "POOL_T8", "s_WT_BUF_LOG2BITS=17", "MCIF_CREDIT_2X",
                  "ARB_MULTI_OUTSTANDING", "SPLIT_MULTI_OUTSTANDING", "XBAR_INORDER_ID", "RSZ_OUT_RD_PIPE=1",
                  "SOC_100MHZ", "UART_BIT_DIV=99"]

#   下面两个配置的宏集逐字抄自对应的 build_*_pso.tcl(改那边的宏集要同步改这里)
LLM_MX_T16 = ["DRAM_WIDE", "TS_WIDE", "TOUT_T16", "ACC_MAXI_DW=256", "MATRIX_TOUT_T16", "EL_TOUT_T16",
              "DISABLE_CONV", "DISABLE_CONVINT8", "POOL_T8", "s_WT_BUF_LOG2BITS=17", "MCIF_CREDIT_2X", "ACC_MX_OP",
              "MX_ROWS=8", "MX_RD_DW=512", "ACC_MX_RD512", "ARB_MULTI_OUTSTANDING", "SPLIT_MULTI_OUTSTANDING", "XBAR_INORDER_ID", "RSZ_OUT_RD_PIPE=1",
              "SOC_100MHZ", "UART_BIT_DIV=99", "GELU_PIPE7"]
CNN_T32_FUSE = ["DRAM_WIDE", "TS_WIDE", "CI8_NARROW_ACC", "TOUT_T32", "POOL_T32", "CI8_TIN_T32", "TIN_T32",
                "DISABLE_CONV", "DISABLE_ELEM", "DISABLE_MATRIX", "SOC_100MHZ", "UART_BIT_DIV=99", "SPLIT_POW2_SHIFT",
                "POOL_AVG_FLOOR", "I8_PC_GRP_FROM_DAT", "I8_PC_PARAM_INTERLOCK", "I8_DAT_ADDR"]

#   名字 -> rtl_netlist_sig.tcl 的 -tclargs 尾部(<仓库根> <前缀> 之后的部分)
CONFIGS = {
    "cnn_t32":        ["cfg", "cnn_t32"],
    "cnn_t32_dw":     ["cfg", "cnn_t32_dw"],
    "cnn_t64":        ["cfg", "cnn_t64"],
    "llm_t16":        ["cfg", "llm_t16"],
    "flat_all":       ["flat", "aivado_acc_flat.v", "DRAM_WIDE"],
    "llm_t16_notout": ["flat", "aivado_acc_flat.v"] + LLM_T16_NOTOUT,
    "llm_mx_t16":     ["flat", "aivado_acc_flat.v"] + LLM_MX_T16,
    "cnn_t32_fuse":   ["flat", "aivado_acc_flat_fuse.v"] + CNN_T32_FUSE,
}


def find_vivado(given):
    """--vivado > 环境变量 VIVADO > PATH 上的 vivado(与 scripts/op_sweep.py 同一套约定)。"""
    exe = given or os.environ.get("VIVADO") or shutil.which("vivado") or shutil.which("vivado.bat")
    if not exe:
        sys.exit("找不到 vivado:放进 PATH,或用 --vivado / 环境变量 VIVADO 指给它(Windows 上指 vivado.bat)")
    return exe


def work_dir(out, name):
    """每个配置自己的 Vivado 工作目录(cwd)。rtl_netlist_sig.tcl 会把 *_lut.hex 拷进 cwd、Vivado 也在 cwd 下建 .Xil;
    --jobs 2 时两个配置共用输出目录做 cwd,同一个 gelu_lut.hex 被两边同时拷,后拷的那个报 permission denied、
    整个配置十几秒就失败。所以每个配置用自己的工作目录。指纹文件照旧写在输出目录(前缀是绝对路径)。"""
    return os.path.join(out, name + "_work")


def run_one(vivado, root, out, name, log_lock, results):
    pfx = os.path.join(out, name)
    wd = work_dir(out, name)
    os.makedirs(wd, exist_ok=True)
    cmd = [vivado, "-mode", "batch", "-nojournal", "-nolog",
           "-source", os.path.join(root, "scripts", "rtl_netlist_sig.tcl"),
           "-tclargs", root, pfx] + [d.replace("=", ":", 1) for d in CONFIGS[name]]
    #   NAME=VAL 写成 NAME:VAL 传:Windows 的 vivado.bat 会把 = 当参数分隔符(rtl_netlist_sig.tcl 再换回 =)
    t0 = time.time()
    for attempt in (1, 2):
        with open(pfx + "_vivado.log", "w", encoding="utf-8", errors="replace") as lf:
            rc = subprocess.call(cmd, stdout=lf, stderr=subprocess.STDOUT, cwd=wd)
        # opt_design 偶发以一条没有正文的「ERROR: [Synth 20-411]」退出(综合已经成功):Vivado 重开
        #   .Xil/…/realtime/ 下自己的临时脚本时文件被别的进程占着(retry_open_fs.log 里有记录)。
        #   与网表无关,同一命令重跑就过 —— 只对这一种失败自动重跑一次。见 scripts/netlist_sig_baseline/README.md。
        if rc != 0 and attempt == 1:
            #   只认行首的这条错误:日志开头会回显 rtl_netlist_sig.tcl 的源码,里面的注释也写着这串字,
            #     只看「在不在日志里」的话,任何失败都会被当成它重跑一遍
            with open(pfx + "_vivado.log", encoding="utf-8", errors="replace") as lf:
                if re.search(r"^ERROR: \[Synth 20-411\]", lf.read(), re.M):
                    with log_lock:
                        print("%-16s opt_design 报空的 Synth 20-411,重跑一次" % name, flush=True)
                    continue
        break
    dt = time.time() - t0
    ok = rc == 0 and os.path.isfile(pfx + "_sig.txt") and os.path.isfile(pfx + "_optsig.txt")
    with log_lock:
        results[name] = (rc, dt, ok)
        print("%-16s rc=%d %6.1f min %s" % (name, rc, dt / 60, "OK" if ok else "FAILED"), flush=True)


def main():
    #   输出常被重定向到文件(后台跑);Windows 上那时 stdout 是 cp1252,中文提示会让打印的线程抛异常、那个配置的结果丢掉
    #     (例如碰上 opt_design 的空 Synth 20-411 时,重跑提示印不出来,线程退出,就不会重跑)。所以先把两路都设成 UTF-8
    for _s in (sys.stdout, sys.stderr):
        try:
            _s.reconfigure(encoding="utf-8")
        except (AttributeError, ValueError):
            pass
    ap = argparse.ArgumentParser()
    ap.add_argument("names", nargs="*")
    ap.add_argument("--out")
    ap.add_argument("--root", default=ROOT, help="被综合的工作副本(默认本仓库)")
    ap.add_argument("--jobs", type=int, default=1)
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--vivado", help="vivado 可执行文件(默认环境变量 VIVADO,再找 PATH)")
    a = ap.parse_args()
    if a.list:
        for k, v in CONFIGS.items():
            print("%-16s %s" % (k, " ".join(v)))
        return 0
    if not a.out:
        ap.error("要给 --out")
    names = a.names or list(CONFIGS)
    bad = [n for n in names if n not in CONFIGS]
    if bad:
        ap.error("未知配置: %s" % ", ".join(bad))
    out = os.path.abspath(a.out)
    os.makedirs(out, exist_ok=True)
    vivado = find_vivado(a.vivado)
    root = os.path.abspath(a.root)
    lock, results, pending, running = threading.Lock(), {}, list(names), []
    while pending or running:
        running = [t for t in running if t.is_alive()]
        while pending and len(running) < max(1, a.jobs):
            n = pending.pop(0)
            t = threading.Thread(target=run_one, args=(vivado, root, out, n, lock, results))
            t.start()
            running.append(t)
        time.sleep(5)
    with open(os.path.join(out, "runtimes.txt"), "a", encoding="utf-8") as f:
        for n in names:
            rc, dt, ok = results[n]
            f.write("%-16s rc=%d %6.1f min %s jobs=%d\n" % (n, rc, dt / 60, "OK" if ok else "FAILED", a.jobs))
    return 0 if all(results[n][2] for n in names) else 1


if __name__ == "__main__":
    sys.exit(main())
