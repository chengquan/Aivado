#!/usr/bin/env python3
"""op_sweep.py —— 算子表征扫描:每个算子在它的参数空间里逐点做 Vivado out-of-context 综合,记资源和墙钟时间。

    python scripts/op_sweep.py --out <dir>                                          # 全部点,3 路并行,断点续跑
    python scripts/op_sweep.py --out <dir> --list                                   # 只列出要跑哪些点
    python scripts/op_sweep.py --out <dir> --only convint8,pool --jobs 2            # 只跑某几个算子
    python scripts/op_sweep.py --out <dir> --phase 1                                # 只跑第 1 阶段(每个算子的并行度一维)
    python scripts/op_sweep.py --out <dir> --report                                 # 不跑,只从 csv 出汇总表
    python scripts/op_sweep.py --out <dir> --check-cal                              # 不跑,和 models/dse.py 现有的标定值对
    python scripts/op_sweep.py --out <dir> --export fpga/ooc/op_sweep_<日期>.csv   # 每个点一行的干净 csv

参数空间取 DSE 实际枚举的那些(models/dse.py):
    阵列档   INT8 卷积 / 浮点卷积:(Tout, Tin) = (8,16) (16,16) (16,32) (32,32) (32,64) —— Tout 8 ~ 32、Tin ∈ {Tout, 2·Tout}、Tin ≥ 16;
             矩阵 / 逐元素 / 池化 / depthwise:Tout = 8 / 16 / 32(这些算子没有 Tin 这一维)
    片上缓存 BUF_CHOICES = 64 KB … 1 MB(总位数 2^19 … 2^23);卷积的权重缓存和激活缓存一起定,矩阵算子定数据缓存
    DRAM 位宽不扫:它只改加速器顶层的位宽转换,不改算子本身
    卷积的激活缓存一块 SRAM 最多 4096 行(RTL 的外部口地址固定 12 位),更大的容量由 tcl 自动分成几块
每个点一条 Vivado 命令(fpga/ooc/ooc_op_sweep.tcl),各用各的工作目录和 TEMP。结果一点一行追加进 <out>/op_sweep.csv
(已经有成功记录的点跳过,所以可以中断了再跑)。墙钟 = 这条 Vivado 命令从起到退的秒数,含启动。

阶段(按这个顺序排队,时间不够时后面的可以不跑):
    1  每个算子的并行度一维(缓存用 RTL 默认值)+ 整个加速器的四个配置(和 dse.py 现有的标定值对)
    2  INT8 卷积、矩阵算子的缓存这一维
    3  浮点卷积的缓存这一维(交付的 bit 都不带浮点卷积,排最后)

只读 src/,不改任何 RTL;不在仓库里留构建产物(都在 --out 下)。
"""
import argparse
import csv
import os
import re
import shutil
import subprocess
import sys
import threading
import time

try:
    sys.stdout.reconfigure(encoding="utf-8")
except Exception:
    pass

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, ".."))
TCL = os.path.join(REPO, "fpga", "ooc", "ooc_op_sweep.tcl")
SRC = os.path.join(REPO, "src")

ARRAYS = [(8, 16), (16, 16), (16, 32), (32, 32), (32, 64)]     # dse.py:Tout 8 ~ 32,Tin ∈ {Tout, 2·Tout},Tin ≥ TIN_MIN = 16
TOUTS = [8, 16, 32]
BUFL2 = [19, 20, 21, 22, 23]                                    # dse.py BUF_CHOICES = 64 KB … 1 MB
ACC_CFGS = ["cnn_t32", "cnn_t64", "cnn_t32_dw", "llm_t16"]      # fpga/ooc/ooc_acc_top.tcl

FIELDS = ["op", "tout", "tin", "buf_log2", "phase", "ok", "wall_s", "lut", "lut_logic", "lut_mem", "ff", "dsp",
          "bram_tile", "ramb36", "ramb18", "started", "tag"]


def conv_default_wt_l2(tout):
    """INT8 卷积权重缓存的 RTL 默认值(conv_shell.v):Tout ≤ 16 → 20,≤ 32 → 21。激活缓存默认 20。"""
    return 20 if tout <= 16 else 21


def points():
    """全部点,按阶段排好。每个点 = dict(op, tout, tin, buf_log2, phase)。buf_log2 = 0 表示 RTL 默认。"""
    p = []
    # ---- 阶段 1:并行度一维 ----
    for t, i in ARRAYS:
        p.append(dict(op="convint8", tout=t, tin=i, buf_log2=0, phase=1))
    for t in TOUTS:
        p.append(dict(op="matrix", tout=t, tin=t, buf_log2=0, phase=1))
        p.append(dict(op="elem", tout=t, tin=t, buf_log2=0, phase=1))
        p.append(dict(op="elem_gelu", tout=t, tin=t, buf_log2=0, phase=1))
        p.append(dict(op="pool", tout=t, tin=t, buf_log2=0, phase=1))
        p.append(dict(op="depthwise", tout=t, tin=t, buf_log2=0, phase=1))
    p.append(dict(op="mx", tout=16, tin=16, buf_log2=0, phase=1))
    p.append(dict(op="convdw", tout=32, tin=32, buf_log2=0, phase=1))
    p.append(dict(op="convint8_ref", tout=32, tin=32, buf_log2=0, phase=1))
    for c in ACC_CFGS:
        p.append(dict(op="acc_top:" + c, tout=0, tin=0, buf_log2=0, phase=1))
    for t, i in ARRAYS:
        p.append(dict(op="convfp", tout=t, tin=i, buf_log2=0, phase=1))
    # ---- 阶段 2:缓存这一维(INT8 卷积、矩阵)----
    #   INT8 卷积:默认 = 权重 20 / 21(按档)、激活 20;两样都取 b 的那个点只有在 Tout ≤ 16 且 b = 20 时和默认重合,那个点不重跑
    for b in BUFL2:
        for t, i in ARRAYS:
            if b == 20 and conv_default_wt_l2(t) == 20:
                continue
            p.append(dict(op="convint8", tout=t, tin=i, buf_log2=b, phase=2))
    #   矩阵:数据缓存默认 20,b = 20 和默认重合
    for b in BUFL2:
        if b == 20:
            continue
        for t in TOUTS:
            p.append(dict(op="matrix", tout=t, tin=t, buf_log2=b, phase=2))
    # ---- 阶段 3:浮点卷积的缓存这一维(默认 20 / 20)----
    for b in BUFL2:
        if b == 20:
            continue
        for t, i in ARRAYS:
            p.append(dict(op="convfp", tout=t, tin=i, buf_log2=b, phase=3))
    for q in p:
        q["tag"] = "%s_t%di%d_b%d" % (q["op"].replace(":", "-"), q["tout"], q["tin"], q["buf_log2"])
    return p


def parse_util(path):
    """从 report_utilization 的平铺报告里取 6 个数。"""
    want = {"CLB LUTs": "lut", "LUT as Logic": "lut_logic", "LUT as Memory": "lut_mem", "CLB Registers": "ff",
            "DSPs": "dsp", "Block RAM Tile": "bram_tile", "RAMB36/FIFO": "ramb36", "RAMB18": "ramb18"}
    out = {}
    if not os.path.exists(path):
        return out
    for ln in open(path, encoding="utf-8", errors="replace"):
        m = re.match(r"^\|\s+([A-Za-z0-9 /*]+?)\*?\s+\|\s+([\d.]+)\s+\|", ln)
        if not m:
            continue
        k = m.group(1).strip()
        if k in want and want[k] not in out:
            out[want[k]] = m.group(2)
    return out


def load_done(csv_path):
    done = {}
    if os.path.exists(csv_path):
        for r in csv.DictReader(open(csv_path, encoding="utf-8", newline="")):
            done[r["tag"]] = r
    return done


def run_point(q, out, vivado, worker, timeout_s):
    wdir = os.path.join(out, "work", q["tag"])
    os.makedirs(wdir, exist_ok=True)
    tmp = os.path.join(out, "tmp_w%d" % worker)
    os.makedirs(tmp, exist_ok=True)
    rpt_dir = os.path.join(out, "rpt")
    os.makedirs(rpt_dir, exist_ok=True)
    pfx = os.path.join(rpt_dir, q["tag"]).replace("\\", "/")
    env = dict(os.environ, TEMP=tmp, TMP=tmp)
    cmd = [vivado, "-mode", "batch", "-nojournal", "-log", os.path.join(out, "log", q["tag"] + ".log"),
           "-source", TCL, "-tclargs", q["op"], str(q["tout"]), str(q["tin"]), str(q["buf_log2"]),
           SRC.replace("\\", "/"), pfx]
    os.makedirs(os.path.join(out, "log"), exist_ok=True)
    started = time.strftime("%Y-%m-%dT%H:%M:%S")
    t0 = time.time()
    rc = -1
    try:
        with open(os.path.join(out, "log", q["tag"] + ".out"), "w", encoding="utf-8", errors="replace") as fo:
            pr = subprocess.run(cmd, cwd=wdir, env=env, stdout=fo, stderr=subprocess.STDOUT, timeout=timeout_s)
        rc = pr.returncode
    except subprocess.TimeoutExpired:
        rc = -9
    wall = time.time() - t0
    flat = pfx + ("_flat.rpt" if q["op"].startswith("acc_top:") else "_util.rpt")
    res = parse_util(flat) if rc == 0 else {}
    ok = int(rc == 0 and "lut" in res)
    row = dict(q, ok=ok, wall_s="%.0f" % wall, started=started)
    row.update(res)
    return row


def summarize(csv_path):
    rows = list(load_done(csv_path).values())
    by = {}
    for r in rows:
        op = "acc_top" if r["op"].startswith("acc_top:") else r["op"]
        by.setdefault(op, []).append(r)
    print("%-13s %5s %5s %10s %8s %8s" % ("算子", "点数", "成功", "墙钟和(h)", "最短(s)", "最长(s)"))
    tot_n = tot_ok = 0
    tot_s = 0.0
    for op in sorted(by):
        rs = by[op]
        ws = [float(r["wall_s"]) for r in rs]
        n_ok = sum(int(r["ok"]) for r in rs)
        print("%-13s %5d %5d %10.2f %8.0f %8.0f" % (op, len(rs), n_ok, sum(ws) / 3600, min(ws), max(ws)))
        tot_n += len(rs)
        tot_ok += n_ok
        tot_s += sum(ws)
    print("%-13s %5d %5d %10.2f" % ("合计", tot_n, tot_ok, tot_s / 3600))


def export(csv_path, dest):
    """每个点只留最后一次的记录(重跑过的点 csv 里有几行),按排队顺序写一份干净的 csv。"""
    done = load_done(csv_path)
    rows = [done[q["tag"]] for q in points() if q["tag"] in done]
    with open(dest, "w", encoding="utf-8", newline="") as f:
        w = csv.DictWriter(f, fieldnames=FIELDS, extrasaction="ignore", lineterminator="\n")
        w.writeheader()
        w.writerows(rows)
    print("写出 %s:%d 个点" % (dest, len(rows)))


def check_cal(csv_path):
    """扫出来的数对 models/dse.py 里现有的标定值(那些值来自 2026-09 那批 OOC 报告)。只打印,不改 dse.py。"""
    sys.path.insert(0, os.path.join(REPO, "models"))
    import dse
    d = load_done(csv_path)

    def g(tag, k):
        r = d.get(tag)
        return float(r[k]) if r and r.get(k) else None

    def line(what, cal, new):
        if new is None:
            print("  %-46s 标定 %9s   扫描 没有这个点" % (what, cal))
        else:
            print("  %-46s 标定 %9g   扫描 %9g   差 %+7g (%+.2f%%)" % (what, cal, new, new - cal, 100.0 * (new - cal) / cal if cal else 0))

    print("整个加速器(CAL_ACC_LUT / CAL_ACC_LUT_WITH_OPS / CAL_ACC_RES):")
    for cfg, key, key4 in [("cnn_t32", ("int8", 32, 32), ("int8", 32, 32, ())),
                           ("cnn_t64", ("int8", 32, 64), ("int8", 32, 64, ())),
                           ("cnn_t32_dw", None, ("int8", 32, 32, ("depthwise",))),
                           ("llm_t16", ("fp16", 16, 16), ("fp16", 16, 16, ()))]:
        tag = "acc_top-%s_t0i0_b0" % cfg
        lut = dse.CAL_ACC_LUT[key] if key else dse.CAL_ACC_LUT_WITH_OPS[key4]
        line(cfg + " LUT", lut, g(tag, "lut"))
        res = dse.CAL_ACC_RES[key4]
        line(cfg + " FF", res["ff"], g(tag, "ff"))
        line(cfg + " DSP", res["dsp"], g(tag, "dsp"))
        line(cfg + " BRAM36(tile)", res["bram36"], g(tag, "bram_tile"))
    print("单个算子(CAL_OP_LUT_*):")
    line("convint8 32×32,ooc_ci8 的宏集(convint8_ref)", dse.CAL_OP_LUT_BASE_CONVINT8, g("convint8_ref_t32i32_b0", "lut"))
    line("depthwise Tout 32", dse.CAL_OP_LUT_ADD["depthwise"], g("depthwise_t32i32_b0", "lut"))
    line("convdw 32×32", dse.CAL_OP_LUT_SWAP["convdw"], g("convdw_t32i32_b0", "lut"))
    print("DSP 的式子 soc_dsp_cost = Tout·Tin + %g + %g·Tout,对「INT8 卷积 + 池化 + SoC 基座 %d」:"
          % (dse.DSP_BASE_INT8_A, dse.DSP_BASE_INT8_B, dse.CAL_SOC_BASE_RES["int8"]["dsp"]))
    for t, i in ARRAYS:
        c, p = g("convint8_t%di%d_b0" % (t, i), "dsp"), g("pool_t%di%d_b0" % (t, t), "dsp")
        model = dse.soc_dsp_cost_prec("int8", t, i)
        line("%d×%d(Tin×Tout)" % (i, t), model, None if c is None or p is None else c + p + dse.CAL_SOC_BASE_RES["int8"]["dsp"])


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", required=True, help="输出目录(不要放在仓库或 OneDrive 下)")
    ap.add_argument("--jobs", type=int, default=3, help="同时跑几条 Vivado(默认 3)")
    ap.add_argument("--vivado", default=os.environ.get("VIVADO") or shutil.which("vivado") or "vivado",
                    help="vivado 可执行文件(默认取环境变量 VIVADO,否则 PATH 里的 vivado)")
    ap.add_argument("--only", help="只跑这些算子(逗号隔开;acc_top 指四个整加速器配置)")
    ap.add_argument("--phase", help="只跑这些阶段(逗号隔开,1 / 2 / 3)")
    ap.add_argument("--timeout", type=int, default=3 * 3600, help="单点超时秒数(默认 3 小时)")
    ap.add_argument("--list", action="store_true", help="只列点,不跑")
    ap.add_argument("--report", action="store_true", help="只从已有 csv 出汇总")
    ap.add_argument("--check-cal", action="store_true", help="不跑,把扫出来的数和 models/dse.py 现有的标定值对一遍")
    ap.add_argument("--export", metavar="CSV", help="不跑,把每个点最后一次的记录写成一份干净的 csv")
    a = ap.parse_args()

    out = os.path.abspath(a.out)
    os.makedirs(out, exist_ok=True)
    csv_path = os.path.join(out, "op_sweep.csv")
    if a.report or a.check_cal or a.export:
        if a.report:
            summarize(csv_path)
        if a.check_cal:
            check_cal(csv_path)
        if a.export:
            export(csv_path, a.export)
        return 0

    pts = points()
    if a.only:
        keep = set(a.only.split(","))
        pts = [q for q in pts if q["op"] in keep or (q["op"].startswith("acc_top:") and "acc_top" in keep)]
    if a.phase:
        ph = {int(x) for x in a.phase.split(",")}
        pts = [q for q in pts if q["phase"] in ph]
    done = load_done(csv_path)
    todo = [q for q in pts if not (q["tag"] in done and done[q["tag"]]["ok"] == "1")]
    print("点数 %d,其中已有成功记录 %d,要跑 %d" % (len(pts), len(pts) - len(todo), len(todo)))
    if a.list:
        for q in pts:
            print("  phase %d  %-22s Tout %2d Tin %2d buf %2d  %s" % (q["phase"], q["op"], q["tout"], q["tin"], q["buf_log2"],
                                                                     "done" if q not in todo else ""))
        return 0

    lock = threading.Lock()
    it = iter(todo)
    t_all = time.time()

    def worker(k):
        while True:
            with lock:
                q = next(it, None)
            if q is None:
                return
            row = run_point(q, out, a.vivado, k, a.timeout)
            with lock:
                new = not os.path.exists(csv_path)
                with open(csv_path, "a", encoding="utf-8", newline="") as f:
                    w = csv.DictWriter(f, fieldnames=FIELDS, extrasaction="ignore")
                    if new:
                        w.writeheader()
                    w.writerow(row)
                print("[%s] w%d %-28s ok=%s %5ss LUT %s FF %s DSP %s BRAM %s" % (
                    time.strftime("%H:%M:%S"), k, row["tag"], row["ok"], row["wall_s"], row.get("lut", "-"),
                    row.get("ff", "-"), row.get("dsp", "-"), row.get("bram_tile", "-")), flush=True)

    ths = [threading.Thread(target=worker, args=(k,)) for k in range(a.jobs)]
    for t in ths:
        t.start()
    for t in ths:
        t.join()
    el = time.time() - t_all
    with open(os.path.join(out, "runs.txt"), "a", encoding="utf-8") as f:
        f.write("%s jobs=%d points=%d elapsed_s=%.0f\n" % (time.strftime("%Y-%m-%dT%H:%M:%S"), a.jobs, len(todo), el))
    print("本次并行跑完用时 %.2f h" % (el / 3600))
    summarize(csv_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
