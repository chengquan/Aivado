#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""deit_t8_sim.py —— DeiT-Small 在 SoC 仿真台 tb/tb_soc_mvm 里跑:Tout 8(研究清单 deit_small_t8.json,bit build_deit_t8_pso.tcl)
或 Tout 16(交付清单 deit_small.json,bit build_deit_pso.tcl)。2026-12-09 DeiT Tout 8 搬到纯 PS 平台时写的
(docs/rtl-cleanup/2026-12-09-pl-ddr-rm-deit8.md);没上板之前,这就是那颗 bit + 那份固件的证据。

  run   --tout 8|16 --mode layer|full --work <目录>
        layer:固件加 -DSIM_LAYER,只跑第 0 个 encoder block(输入 x0 由仿真台预置),退出时把激活区 dump 出来,
              第 0 层输出存成 <目录>/layer0_out.npy([T, D] 的 FP16 位型)并打印它的 md5 和 [SIM_LAYER cycles=N];
        full: 整次前向(12 个 block + 分类头),按清单的 expect(top-5 的 cls / logit*100)判。
  cmp   <Tout 8 的 layer 目录> <Tout 16 的 layer 目录>
        两档的第 0 层输出逐元素比(相同的个数、ULP 差的分布),再各自和 FP32 参考(numpy,同一份 FP16 权重)比相对 L2 误差。

步骤(都在 WSL 里跑:Verilator >= 5、xPack riscv-none-elf-gcc;编台时内存紧就 --jobs 2):
  1. 台:清单 bit_build 里那个入口 tcl 的 -verilog_define,去掉板级顶层才读的(DRAM_WIDE / TS_WIDE / ACC_MAXI_DW / SOC_*MHZ,
     TS_WIDE 换成 DRAM_DW=256)和 build.sh 自己传的(DISABLE_CONV / DISABLE_CONVINT8 / 三个档位宏),其余原样 EXTRA_DEFS,
     再加 TB_DRAM_256M;TOUT_DW = --tout(8 时 build.sh 给的 TOUT_T8 / EL_TOUT_T8 / MATRIX_TOUT_T8 就是缺省档,和 bit 不带档位宏等价)。
  2. 固件:先按清单 firmware_build(生成器给的宏)编一份,md5 必须等于清单的 firmware_md5;仿真版只多三处:
     -DVIT_LAYOUT=<仿真版图>(和清单的版图头只差 WT_BLOB_BASE:0xC0000000 → 0x8A000000,仿真台 DRAM 只有 0x80000000..0x8FFFFFFF)、
     -DSIM_LUT_PRELOADED(GELU / Q 缩放两张表由仿真台预置,公式同 gelu_lut_init,逐步 float32)、layer 模式再加 -DSIM_LAYER。
  3. 镜像:x0 → 0x85000000(A_X),权重包 → 0x8A000000,两张表 → 0x87000000 / 0x87020000;elem 的 GELU 查表 gelu_lut.hex 拷进工作目录。
  4. 判:layer 看 [SIM_LAYER done] 和 dump;full 看清单 until 和 expect 每一行。

usage(仓库根目录,WSL):
  python3 tb/tb_soc_mvm/deit_t8_sim.py run --tout 8 --mode layer --work /tmp/deit8_l8 [--tb-root /tmp/deit8_root] [--no-build]
      [--blob <权重包;缺省清单里的 models/...,AIVADO_MODELS=<目录> 换目录>] [--threads 4] [--jobs 2] [--max-cycles N]
  python3 tb/tb_soc_mvm/deit_t8_sim.py cmp /tmp/deit8_l8 /tmp/deit8_l16
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time

import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
MEM_BASE, A_BASE, A_STRIDE = 0x80000000, 0x85000000, 0x100000
WT_SIM = 0x8A000000                       # 仿真台里放权重包的地方(板上是 0xC0000000 的 PS-DDR 窗口)
GELU_LUT, QSCALE_LUT = 0x87000000, 0x87020000   # vit_encoder.c.tmpl 的 GELU_LUT_ADDR / QSCALE_LUT_ADDR
DUMP_WORDS = 16 * A_STRIDE // 4           # A_BASE 起 16 个缓冲
T, D, NH, HD, FFN = 197, 384, 6, 64, 1536
MANIFEST = {8: "models/deploy/deit_small_t8.json", 16: "models/deploy/deit_small.json"}
LAYOUT_JSON = {8: "models/deit_small_hw_layout.json", 16: "models/deit_small_hw16_layout.json"}
BOARD_ONLY = re.compile(r"^(DRAM_WIDE|TS_WIDE|ACC_MAXI_DW=.*|SOC_\d+MHZ)$")
BUILD_SH_OWN = ("DISABLE_CONV", "DISABLE_CONVINT8")
TIER = ("TOUT_T16", "MATRIX_TOUT_T16", "EL_TOUT_T16")

for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass


def die(msg):
    print("★FAIL " + msg, flush=True)
    sys.exit(1)


def sh(cmd, **kw):
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, encoding="utf-8", errors="replace", **kw)


# ------------------------------------------------------------------------------------------------ 台
def tb_extra(man, tout):
    m = re.search(r"cd\s+(fpga/\S+?)\s*&&.*?-source\s+(\S+\.tcl)", man.get("bit_build", ""))
    if not m:
        die("清单 bit_build 里找不到 `cd fpga/... && vivado ... -source <入口>.tcl`")
    tcl = os.path.join(m.group(1), m.group(2))
    defs = re.findall(r"-verilog_define\s+(\S+)", open(os.path.join(ROOT, tcl), encoding="utf-8").read())
    have = [d for d in TIER if d in defs]
    if (tout == 16) != (len(have) == 3) or (tout == 8 and have):
        die("%s 的档位宏 %s 和 --tout %d 对不上" % (tcl, have, tout))
    if "TS_WIDE" not in defs or any(d not in defs for d in BUILD_SH_OWN):
        die("%s 没有 TS_WIDE / DISABLE_CONV / DISABLE_CONVINT8,本台只按 256 位 DRAM、不带卷积编" % tcl)
    extra = [d for d in defs if not BOARD_ONLY.match(d) and d not in BUILD_SH_OWN and d not in TIER] + ["TB_DRAM_256M"]
    return tcl, " ".join("+define+" + d for d in extra)


def build_tb(tb_root, tout, extra, threads, jobs):
    env = dict(os.environ, DRAM_DW="256", TOUT_DW=str(tout), EXTRA_DEFS=extra, SIM_THREADS=str(threads), VL_JOBS=str(jobs))
    log = os.path.join(tb_root, "tb", "tb_soc_mvm", "build", "deit_t8_sim_build_t%d.log" % tout)
    os.makedirs(os.path.dirname(log), exist_ok=True)
    print("[tb] DRAM_DW=256 TOUT_DW=%d EXTRA_DEFS='%s' SIM_THREADS=%d VL_JOBS=%d bash tb/tb_soc_mvm/build.sh   (根 %s,日志 %s)"
          % (tout, extra, threads, jobs, tb_root, log), flush=True)
    t0 = time.time()
    with open(log, "w") as f:
        r = subprocess.run(["bash", os.path.join(tb_root, "tb", "tb_soc_mvm", "build.sh")], cwd=tb_root, env=env,
                           stdout=f, stderr=subprocess.STDOUT)
    if r.returncode != 0:
        die("台编不过(rc=%d),看 %s" % (r.returncode, log))
    print("[tb] 编好了(%.0f s)" % (time.time() - t0), flush=True)


def tb_binary(tb_root, tout, extra):
    suf = "_" + re.sub(r"[^0-9A-Za-z]", "", extra).lower()
    p = os.path.join(tb_root, "tb", "tb_soc_mvm", "build_vl_dw256_v%d%s" % (tout, suf), "tb_soc_mvm")
    if not os.path.exists(p):
        die("台的可执行文件不在:%s(先不带 --no-build 跑一次)" % p)
    return p


# ------------------------------------------------------------------------------------------------ 固件
def fw_defs(man):
    m = re.search(r"build_qwen\.sh\s+(acc_deit)\s+'([^']*)'(?:\s+([A-Za-z0-9_]+))?", man.get("firmware_build", ""))
    if not m:
        die("清单 firmware_build 里找不到 build_qwen.sh acc_deit '<宏>'")
    return m.group(2).split(), m.group(3) or "acc_deit"


def build_fw(defs, name, work):
    r = sh(["bash", "sdk/baremetal/build_qwen.sh", "acc_deit", " ".join(defs), name, work])
    bn = os.path.join(work, name + ".bin")
    if r.returncode != 0 or not os.path.exists(bn):
        die("固件编不过:%s" % ((r.stdout + r.stderr).strip().splitlines() or ["?"])[-1])
    return os.path.join(work, name + ".elf"), hashlib.md5(open(bn, "rb").read()).hexdigest()


def sim_layout(defs, work):
    """清单用的版图头 → 仿真版图(只换 WT_BLOB_BASE)。返回仿真版图的绝对路径。"""
    lay = "deit_layout.h"
    for d in defs:
        if d.startswith("-DVIT_LAYOUT="):
            lay = d.split("=", 1)[1]
    txt = open(os.path.join(ROOT, "sdk", "baremetal", "examples", lay), encoding="utf-8").read()
    pat = r"#define WT_BLOB_BASE 0xC0000000u"
    if txt.count(pat) != 1:
        die("%s 里没有恰好一处 %r" % (lay, pat))
    out = os.path.join(work, "sim_" + lay)
    open(out, "w", encoding="utf-8", newline="\n").write(txt.replace(pat, "#define WT_BLOB_BASE 0x%08Xu" % WT_SIM))
    return lay, out


# ------------------------------------------------------------------------------------------------ 镜像
def _f2h_trunc(f):
    """固件的 f2h:截断尾数,指数 <= 0 冲成 ±0,>= 31 成 ±inf。"""
    b = f.astype(np.float32).view(np.uint32)
    s = (b >> 16) & 0x8000
    e = ((b >> 23) & 0xFF).astype(np.int64) - 127 + 15
    m = b & 0x7FFFFF
    h = s | (np.clip(e, 0, 31).astype(np.uint32) << 10) | (m >> 13)
    h = np.where(e <= 0, s, np.where(e >= 31, s | 0x7C00, h))
    return h.astype(np.uint16)


def vit_luts():
    """gelu_lut_init 的两张表:逐步 float32,运算顺序同 C 源码(RV32 软浮点每步 IEEE 就近舍入、无 FMA)。
    同 prec-impl 分支 models/mx/mx_layer_check.py 的 vit_luts(那边整层仿真用过)。"""
    f = np.float32
    x = np.arange(65536, dtype=np.uint32).astype(np.uint16).view(np.float16).astype(np.float32)
    with np.errstate(all="ignore"):
        z = x * f(0.70710678)
        az = np.abs(z)
        sgn = np.where(z < 0, f(-1.0), f(1.0)).astype(np.float32)
        az = np.where(az > f(1.769), f(1.769), az).astype(np.float32)
        u = (az - f(1.769)).astype(np.float32)
        L = (sgn * ((f(-0.2888) * u) * u + f(1.0))).astype(np.float32)
        g = (f(0.5) * (f(1.0) + L)).astype(np.float32)
        gelu = _f2h_trunc(x * g)
        qs = _f2h_trunc(x * f(0.125))     # SCALE_F = 1/sqrt(HD) = 0.125
    return gelu, qs


def hexlines(addr, data):
    w = np.frombuffer(data + b"\0" * (-len(data) % 4), "<u4")
    return ["@%x" % ((addr - MEM_BASE) // 4)] + ["%08x" % v for v in w]


def load_file(man, tag, blob):
    L = [x for x in man["loads"] if x["tag"] == tag][0]
    if tag == "weights" and blob:
        return blob, int(L["addr"], 16)
    p = L["file"]
    if tag == "weights" and os.environ.get("AIVADO_MODELS"):
        p = os.path.join(os.environ["AIVADO_MODELS"], os.path.basename(p))
    return os.path.join(ROOT, p), int(L["addr"], 16)


def make_images(man, elf, work, blob):
    img = os.path.join(work, "image.hex")
    r = sh([sys.executable, os.path.join(ROOT, "scripts", "make_hex.py"), elf, img, "0x80000000"])
    if r.returncode != 0:
        die("make_hex.py 失败:%s" % (r.stdout + r.stderr).strip()[-200:])
    xp, xa = load_file(man, "x0", None)
    wp, wa = load_file(man, "weights", blob)
    if xa != A_BASE or wa != 0xC0000000:
        die("清单的装载地址不是 x0@0x85000000 / weights@0xC0000000(%#x / %#x)" % (xa, wa))
    for p in (xp, wp):
        if not os.path.exists(p):
            die("装载文件不在:%s" % p)
    gelu, qs = vit_luts()
    lines = hexlines(A_BASE, open(xp, "rb").read()) + hexlines(GELU_LUT, gelu.tobytes()) + hexlines(QSCALE_LUT, qs.tobytes())
    lines += hexlines(WT_SIM, open(wp, "rb").read())
    disk = os.path.join(work, "disk.hex")
    open(disk, "w").write("\n".join(lines) + "\n")
    shutil.copy(os.path.join(ROOT, "fpga", "zcu102_psddr", "gelu_lut.hex"), work)
    print("[img] x0 %s -> %#x;权重 %s -> %#x(板上 %#x);GELU / Q 缩放表 -> %#x / %#x"
          % (os.path.relpath(xp, ROOT), A_BASE, wp, WT_SIM, wa, GELU_LUT, QSCALE_LUT), flush=True)
    return img, disk


# ------------------------------------------------------------------------------------------------ 跑
def run_sim(tb, argv_extra, work, until, stop_after_until):
    argv = [tb, "+IMAGE=" + os.path.join(work, "image.hex"), "+DISK=" + os.path.join(work, "disk.hex"),
            "+PROGRESS=10000000"] + argv_extra
    log = os.path.join(work, "sim.log")
    print("[sim] (cd %s && %s) > %s" % (work, " ".join(argv), log), flush=True)
    t0 = time.time()
    p = subprocess.Popen(argv, cwd=work, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    buf, seen = bytearray(), False
    with open(log, "wb") as f:
        while True:
            c = p.stdout.read(1)
            if not c:
                break
            f.write(c)
            buf += c
            sys.stdout.buffer.write(c)
            if c == b"\n":
                sys.stdout.buffer.flush()
                m = re.search(rb"\[tb_soc\] cycle (\d+)\n$", bytes(buf[-64:]))
                if m:
                    del buf[len(buf) - len(m.group(0)):]     # 台的进度行不是串口输出
                if seen and stop_after_until:
                    break
            if not seen and buf.endswith(until.encode()):
                seen = True
    if p.poll() is None:
        p.terminate()
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
    print("\n[sim] 墙钟 %.0f s" % (time.time() - t0), flush=True)
    return buf.decode("utf-8", errors="replace")


def unfeat(words_u16, base_off, tout, Tt, C):
    """特征图 [C/tout][Tt][tout](字节偏移 base_off 起)→ [Tt, C]。"""
    n = Tt * C
    a = words_u16[base_off // 2: base_off // 2 + n]
    return a.reshape(C // tout, Tt, tout).transpose(1, 0, 2).reshape(Tt, C)


def read_dump(path):
    toks = [t for t in open(path).read().split() if not t.startswith("@") and not t.startswith("//")]
    return np.array([int(t, 16) for t in toks], dtype="<u4").view("<u2")


def cmd_run(a):
    man = json.load(open(os.path.join(ROOT, MANIFEST[a.tout]), encoding="utf-8-sig"))
    os.makedirs(a.work, exist_ok=True)
    work = os.path.abspath(a.work)
    tcl, extra = tb_extra(man, a.tout)
    print("[cfg] 清单 %s:bit %s(入口 %s);--tout %d --mode %s" % (MANIFEST[a.tout], man["bit"], tcl, a.tout, a.mode), flush=True)
    if not a.no_build:
        build_tb(a.tb_root, a.tout, extra, a.threads, a.jobs)
    tb = tb_binary(a.tb_root, a.tout, extra)
    defs, name = fw_defs(man)
    _, md5 = build_fw(defs, name, work)
    print("[fw] 清单那份(%s):md5 %s,清单记 %s" % (" ".join(defs), md5, man.get("firmware_md5")), flush=True)
    if md5 != man.get("firmware_md5"):
        die("清单 firmware_build 编出来的固件和 firmware_md5 不一样")
    lay, simlay = sim_layout(defs, work)
    sdefs = [d for d in defs if not d.startswith("-DVIT_LAYOUT=")] + ["-DVIT_LAYOUT=" + simlay, "-DSIM_LUT_PRELOADED"]
    if a.mode == "layer":
        sdefs.append("-DSIM_LAYER")
    elf, smd5 = build_fw(sdefs, name + "_sim_" + a.mode, work)
    print("[fw] 仿真版(%s 换成 sim_%s,WT_BLOB_BASE=%#x;+SIM_LUT_PRELOADED%s):md5 %s"
          % (lay, lay, WT_SIM, " +SIM_LAYER" if a.mode == "layer" else "", smd5), flush=True)
    make_images(man, elf, work, a.blob)
    plus = ["+MAX_CYCLES=%d" % a.max_cycles]
    if a.mode == "layer":
        plus += ["+DUMP=" + os.path.join(work, "dump.hex"), "+DUMP_BASE=%x" % A_BASE, "+DUMP_WORDS=%d" % DUMP_WORDS]
        out = run_sim(tb, plus, work, "[SIM_LAYER done]", False)
        cyc = re.search(r"\[SIM_LAYER cycles=(\d+)\]", out)
        if "[SIM_LAYER done]" not in out or not os.path.exists(os.path.join(work, "dump.hex")):
            die("没跑完(没有 [SIM_LAYER done] 或没有 dump),看 %s/sim.log" % work)
        if "[BERR" in out:
            die("固件报了总线错误([BERR]),看 %s/sim.log" % work)
        mem = read_dump(os.path.join(work, "dump.hex"))
        y = unfeat(mem, 0, a.tout, T, D)                           # A_X = A_BASE + 0
        np.save(os.path.join(work, "layer0_out.npy"), y)
        f = y.view(np.float16)
        print("[layer] 第 0 层输出 [%d, %d]:md5(行主序 FP16)%s;非有限值 %d 个;|y| 最大 %.4g"
              % (T, D, hashlib.md5(np.ascontiguousarray(y).tobytes()).hexdigest(), int((~np.isfinite(f)).sum()),
                 float(np.abs(f.astype(np.float32)).max())))
        print("[cycles] 第 0 个 block:%s 拍(固件 mcycle 差)" % (cyc.group(1) if cyc else "?"))
        print("[verdict] PASS(跑完、有 dump;对不对看 cmp)")
        return 0
    out = run_sim(tb, plus, work, "==== %s ====" % man["until"], True)
    bad = 0
    if man["until"] not in out:
        print("[verdict] FAIL: until %r 没出现" % man["until"])
        bad += 1
    for e in man.get("expect", []):
        ok = e in out
        bad += not ok
        print("[verdict] %s  %r" % ("ok     " if ok else "MISSING", e))
    m = re.search(r"\[PROF tot=(\d+)ms", out)
    if m:
        print("[cycles] PROF tot=%sms(CYC_PER_MS=100000 → 约 %s 拍)" % (m.group(1), format(int(m.group(1)) * 100000, ",")))
    print("[verdict] %s" % ("PASS" if bad == 0 else "FAIL"))
    return 0 if bad == 0 else 1


# ------------------------------------------------------------------------------------------------ 比
def f2w_unpack(blob, seg, tout, chin, cout):
    """pack_deit.reshape_f2w 的逆:→ (chin+1, cout),最后一行是折进去的偏置。"""
    cp, kp = -(-cout // tout) * tout, -(-(chin + 1) // tout) * tout
    a = np.frombuffer(blob, "<u2", count=seg["len"] // 2, offset=seg["off"]).view(np.float16)
    return a.reshape(cp // tout, kp, tout).transpose(1, 0, 2).reshape(kp, cp)[:chin + 1, :cout].astype(np.float64)


def ref_layer0(x, blob, lay, tout):
    from math import erf
    L = lay["layout"]

    def vec(name):
        return np.frombuffer(blob, "<u2", count=D, offset=L[name]["off"]).view(np.float16).astype(np.float64)

    def lin(h, name, chin, cout):
        W = f2w_unpack(blob, L[name], tout, chin, cout)
        return h @ W[:chin] + W[chin]

    def ln(h, g, b):
        mu = h.mean(-1, keepdims=True)
        var = ((h - mu) ** 2).mean(-1, keepdims=True)
        return (h - mu) / np.sqrt(var + 1e-6) * g + b
    h = ln(x, vec("l0_ln1g"), vec("l0_ln1b"))
    qkv = lin(h, "l0_qkv", D, 3 * D)
    o = np.zeros((T, D))
    for hh in range(NH):
        q = qkv[:, hh * HD:(hh + 1) * HD]
        k = qkv[:, D + hh * HD:D + (hh + 1) * HD]
        v = qkv[:, 2 * D + hh * HD:2 * D + (hh + 1) * HD]
        s = q @ k.T * HD ** -0.5
        p = np.exp(s - s.max(-1, keepdims=True))
        o[:, hh * HD:(hh + 1) * HD] = (p / p.sum(-1, keepdims=True)) @ v
    x = x + lin(o, "l0_proj", D, D)
    h = ln(x, vec("l0_ln2g"), vec("l0_ln2b"))
    f = lin(h, "l0_fc1", D, FFN)
    f = 0.5 * f * (1 + np.vectorize(erf)(f / np.sqrt(2)))
    return x + lin(f, "l0_fc2", FFN, D)


def ordered(u16):
    u = u16.astype(np.int64)
    return np.where(u & 0x8000, -(u & 0x7FFF), u)


def cmd_cmp(a):
    y8, y16 = np.load(os.path.join(a.w8, "layer0_out.npy")), np.load(os.path.join(a.w16, "layer0_out.npy"))
    same = int((y8 == y16).sum())
    du = np.abs(ordered(y8) - ordered(y16))
    print("[cmp] Tout 8 vs Tout 16 第 0 层输出:%d / %d 个逐位相同(%.1f%%);ULP 差 最大 %d、平均 %.3f;差 1 ULP 的 %d 个"
          % (same, y8.size, 100.0 * same / y8.size, int(du.max()), float(du.mean()), int((du == 1).sum())))
    hist = np.bincount(np.minimum(du, 8).reshape(-1))
    print("[cmp] ULP 差分布(0,1,2,...,>=8):%s" % hist.tolist())
    lay = json.load(open(os.path.join(ROOT, LAYOUT_JSON[8])))
    blob = open(a.blob or os.path.join(os.environ.get("AIVADO_MODELS", os.path.join(ROOT, "models")), "deit_small_hw.bin"), "rb").read()
    x0 = np.fromfile(os.path.join(ROOT, "models", "deit_small_x0_t8.bin"), "<u2")
    x = x0.reshape(D // 8, T, 8).transpose(1, 0, 2).reshape(T, D).view(np.float16).astype(np.float64)
    ref = ref_layer0(x, blob, lay, 8)
    for tag, y in (("Tout 8", y8), ("Tout 16", y16)):
        h = y.view(np.float16).astype(np.float64)
        e = np.linalg.norm(h - ref) / np.linalg.norm(ref)
        print("[cmp] %-7s 对 FP32 参考:相对 L2 误差 %.3e,最大绝对误差 %.4g(|参考| 最大 %.4g)"
              % (tag, e, float(np.abs(h - ref).max()), float(np.abs(ref).max())))
    h8, h16 = y8.view(np.float16).astype(np.float64), y16.view(np.float16).astype(np.float64)
    print("[cmp] Tout 8 对 Tout 16:相对 L2 差 %.3e" % (np.linalg.norm(h8 - h16) / np.linalg.norm(h16)))
    return 0


def main():
    ap = argparse.ArgumentParser(description="DeiT-Small 在 tb_soc_mvm 里跑(Tout 8 / 16;第 0 层或整次前向)")
    sp = ap.add_subparsers(dest="cmd", required=True)
    r = sp.add_parser("run")
    r.add_argument("--tout", type=int, choices=(8, 16), default=8)
    r.add_argument("--mode", choices=("layer", "full"), default="layer")
    r.add_argument("--work", required=True)
    r.add_argument("--tb-root", default=ROOT)
    r.add_argument("--no-build", action="store_true")
    r.add_argument("--blob")
    r.add_argument("--max-cycles", type=int, default=400000000)
    r.add_argument("--threads", type=int, default=4)
    r.add_argument("--jobs", type=int, default=2)
    c = sp.add_parser("cmp")
    c.add_argument("w8")
    c.add_argument("w16")
    c.add_argument("--blob")
    a = ap.parse_args()
    return cmd_run(a) if a.cmd == "run" else cmd_cmp(a)


if __name__ == "__main__":
    sys.exit(main())
