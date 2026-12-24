#!/usr/bin/env python3
"""frozen_regress.py -- one frozen commit, every co-simulation tier, mode and negative control (tracker §22 row 48).

Runs in WSL / Linux (python3), from any directory; the repository is the tree this file lives in.

    python3 scripts/frozen_regress.py --list                 # print the job list (the enumeration in the record)
    python3 scripts/frozen_regress.py -j 6 --csv OUT.csv     # run everything, 6 lines in parallel
    python3 scripts/frozen_regress.py --only conv_a,mx --csv OUT.csv
    python3 scripts/frozen_regress.py --resume --csv OUT.csv # skip jobs already PASS in OUT.csv

A *line* is a list of jobs that share one private output directory (one compiled simulator per build
configuration) and therefore run one after another; lines run in parallel (-j).  Every job:
  - runs `bash -c <cmd>` from the repository root with OUT=<work>/<line> (plus its own env), under `timeout`;
  - writes its full output to <work>/logs/<id>.log;
  - appends one CSV row: id, line, group, operator, tier, mode, kind, expect, rc, verdict, outputs, runs,
    cycles, wall_s, start, cmd.
Verdict: the runner's exit code is the criterion (formal/cosim/cosim_verdict.sh: a missing PASS line, a zero
count or a crash is non-zero).  expect=pass -> PASS iff rc == 0; expect=fail (a negative control run directly,
not through a *_neg.sh runner) -> PASS iff rc != 0 and not a timeout.  rc 124 (timeout) is TIMEOUT and is
re-run once (environmental failures are retried once, real failures are not).
`outputs` = sum of "lean_*: N ops, M outputs" counts in the log; `runs` = number of such result lines;
`cycles` = best-effort (last "cycles"/"done @" number), empty when the bench does not print one.

The job list below is the enumeration of docs/rtl-cleanup/2026-12-10-frozen-regression.md §2 and, for the tracker-59 run on
tag frozen-1210, docs/rtl-cleanup/2026-12-10-frozen-regression-2.md §2: keep them in step.
"""
import argparse, csv, os, re, shlex, subprocess, sys, threading, time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# ---- tier macro sets (fpga/zcu102_psddr/build_cnn_pso_p32.tcl / _p64.tcl; formal/cosim/run_conv_w4_layers.sh) ----
PCFIX = "-DI8_PC_GRP_FROM_DAT -DI8_PC_PARAM_INTERLOCK -DI8_DAT_ADDR -DSPLIT_POW2_SHIFT"
P32 = "-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 -DCI8_NARROW_ACC " + PCFIX
P64 = "-DTOUT_T32 -DCI8_TIN_T64 -DTIN_T64 -DCI8_ARR_TIN=64 -DCI8_ARR_TOUT=32 -DCI8_NARROW_ACC -DWT_BUF_LOG2_OVR=23 " + PCFIX
W4 = "-DTB_WT_INT4 -DCONV_WT_FMT_SET=16'h0001"
LLMQ = 'TAG=_q EXTRA_DEFS="-DMCIF_CREDIT_2X -DGELU_PIPE7 -DLEAN_QRAM"'
FAB2 = ('TAG=_f2 FABRIC_SRCS="$PWD/src/soc/axi_rd_4kb_split.v $PWD/src/soc/axi_arb_wide.v" '
        'EXTRA_DEFS="-DMCIF_CREDIT_2X -DGELU_PIPE7 -DLEAN_QRAM -DLEAN_SOC_FABRIC -DARB_MULTI_OUTSTANDING -DSPLIT_MULTI_OUTSTANDING"')

W4ENV = 'VGG_NPZ="${AIVADO_MODEL_DIR:?set AIVADO_MODEL_DIR (the models directory with vgg16_pc_w4.npz, resnet50_pc_w4.npz, imagenette2-320/)}/vgg16_pc_w4.npz" R50_NPZ="$AIVADO_MODEL_DIR/resnet50_pc_w4.npz" '
JOBS = []   # dicts


def q(s):
    """Quote a value for `bash -c` (macro sets contain 16'h0001 / 8'h02: never paste them inside hand-written quotes)."""
    return shlex.quote(s)


def J(line, jid, group, op, tier, mode, cmd, kind="pos", expect="pass", timeout=3600):
    # 2026-12-10 (frozen regression D3): eight jobs had a macro with ' inside a single-quoted TIER='...' and died in 0 s (rc 2).
    #   Every command must at least tokenize like bash would; an unbalanced quote stops the driver at import time.
    try:
        shlex.split(cmd)
    except ValueError as e:
        sys.exit("frozen_regress.py: job %s: command does not parse (%s): %s" % (jid, e, cmd))
    JOBS.append(dict(line=line, id=jid, group=group, op=op, tier=tier, mode=mode, cmd=cmd,
                     kind=kind, expect=expect, timeout=timeout))


C = "bash formal/cosim/"

# ======================= 1. full-SoC operator benches =======================
J("soc", "soc_regress_all", "soc", "11 SoC operator benches", "per-bench default", "regress_all",
  "bash tb/regress_all.sh", timeout=4 * 3600)
J("soc", "soc_regress_more", "soc", "13 other benches", "per-bench default", "regress_more",
  "bash tb/regress_more.sh", timeout=3 * 3600)
J("soc", "soc_qspi", "soc", "QSPI / flash boot", "-", "run_qspi_all", "bash tb/tb_soc/run_qspi_all.sh", timeout=3600)

#   2026-12-10 (dw-burst): regress_more's convdw_e2e runner (src/operator/ops/convdw/tb/run_convdw_e2e.sh) was repaired: it drops the
#   WT_RD_DW parameter and the nine M_AXI_WT_* pins when it swaps the DUT (D9), so soc_regress_more covers it again and the private
#   copy the frozen run used (soc_convdw_e2e_fix) is gone.  soc_convdw_e2e runs the repository runner on its own.
J("soc_fix", "soc_convdw_e2e", "soc", "Fused conv+dw shell (regress_more convdw_e2e)", "default", "fuse_en=0 vs conv_shell",
  "bash src/operator/ops/convdw/tb/run_convdw_e2e.sh")

# ======================= 2. Lean co-simulation =======================
MVM_TIER_SETS = [0, 1, 10, 11, 12, 13, 15, 17, 23, 24, 30, 31, 32, 36, 39, 41]
MVM_T16_SETS = [0, 1] + list(range(10, 25)) + list(range(30, 42)) + [43, 44, 47, 48, 49]
SM_SETS, LN_SETS, CP_SETS = range(0, 6), range(0, 8), range(0, 2)
ST4 = 'STALLS="0 60" SEEDS="1 2"'
ELEM_ST = 'STALLS="0 40 90" SEEDS="1 2"'

# --- matrix family + filter + elementwise, tiers 8 / 16 / 32 (formal/README.md §5.9 tier tables) ---
for T in (8, 16, 32):
    ln = "mtx_t%d" % T
    tv = "" if T == 16 else "TOUT=%d " % T
    for s in MVM_TIER_SETS:
        J(ln, "mvm_t%d_s%d" % (T, s), "lean", "GEMM", "Tout %d" % T, "set %d" % s,
          '%sMVMSET=%d STALLS="0 60" %srun_mvm.sh' % (tv, s, C))
    for s in SM_SETS:
        J(ln, "softmax_t%d_s%d" % (T, s), "lean", "Softmax", "Tout %d" % T, "set %d" % s, "%s%s %srun_softmax.sh %d" % (tv, ST4, C, s))
    for s in LN_SETS:
        J(ln, "ln_t%d_s%d" % (T, s), "lean", "LayerNorm", "Tout %d" % T, "set %d" % s, "%s%s %srun_ln.sh %d" % (tv, ST4, C, s))
    for s in CP_SETS:
        J(ln, "chpool_t%d_s%d" % (T, s), "lean", "Channel pooling", "Tout %d" % T, "set %d" % s, "%s%s %srun_chpool.sh %d" % (tv, ST4, C, s))
    for s in ((0, 1, 4, 6) if T != 32 else (0, 1, 4)):
        pl = "PARTIAL_LAST=1 " if T == 32 else ""
        J(ln, "filter_t%d_s%d" % (T, s), "lean", "Filter", "Tout %d" % T, "set %d" % s, "%s%s%s %srun_filter.sh %d" % (tv, pl, ST4, C, s))
    for s in (0, 1, 4, 8):
        J(ln, "elem_t%d_s%d" % (T, s), "lean", "Elementwise", "Tout %d" % T, "set %d (mode 0-3)" % s, "%s%s %srun_elem.sh %d" % (tv, ELEM_ST, C, s))
J("mtx_t8", "elem_t8_gelu10", "lean", "Elementwise", "Tout 8", "ELEM_GELU set 10",
  'TOUT=8 TAG=_gelu EXTRA_DEFS=-DELEM_GELU LUT=fpga/zcu102_psddr/gelu_lut.hex %s %srun_elem.sh 10' % (ELEM_ST, C))

# --- deployed tier (Tout 16): every set of every operator, default build ---
L16 = "mtx16_all"
for s in MVM_T16_SETS:
    if s in MVM_TIER_SETS:
        continue           # already in mtx_t16
    J(L16, "mvm_t16_s%d" % s, "lean", "GEMM", "Tout 16", "set %d" % s, 'MVMSET=%d STALLS="0 60" %srun_mvm.sh' % (s, C))
for s in (42, 46):
    J(L16, "mvm_t16_refuse%d" % s, "lean", "GEMM", "Tout 16", "set %d (start check refuses)" % s, "MVMSET=%d %srun_mvm.sh" % (s, C))
for s in (6,):
    J(L16, "softmax_t16_s%d" % s, "lean", "Softmax", "Tout 16", "set %d" % s, "%s %srun_softmax.sh %d" % (ST4, C, s))
for s in (8, 9):
    J(L16, "ln_t16_s%d" % s, "lean", "LayerNorm", "Tout 16", "set %d" % s, "%s %srun_ln.sh %d" % (ST4, C, s))
J(L16, "chpool_t16_s2", "lean", "Channel pooling", "Tout 16", "set 2", "%s %srun_chpool.sh 2" % (ST4, C))
for s in (2, 3, 5):
    J(L16, "filter_t16_s%d" % s, "lean", "Filter", "Tout 16", "set %d" % s, "%s %srun_filter.sh %d" % (ST4, C, s))
J(L16, "filter_t16_s4_wstall", "lean", "Filter", "Tout 16", "set 4, write channel nearly stopped",
  'STALLS="120 125 127" SEEDS="1 2" %srun_filter.sh 4' % C)
for s in (2, 3, 5, 6, 7):
    J(L16, "elem_t16_s%d" % s, "lean", "Elementwise", "Tout 16", "set %d" % s, "%s %srun_elem.sh %d" % (ELEM_ST, C, s))
J(L16, "elem_t16_vla9", "lean", "Elementwise", "Tout 16", "ELEM_VLA set 9 (modes 4-7)",
  'TAG=_vla EXTRA_DEFS=-DELEM_VLA STALLS="0 60 120" %srun_elem.sh 9' % C)
J(L16, "elem_t16_gelu10", "lean", "Elementwise", "Tout 16", "ELEM_GELU set 10",
  'TAG=_gelu EXTRA_DEFS=-DELEM_GELU LUT=fpga/zcu102_psddr/gelu_lut.hex %s %srun_elem.sh 10' % (ELEM_ST, C))
J(L16, "elem_t16_gelu11", "lean", "Elementwise", "Tout 16", "ELEM_GELU set 11 (in place, DeiT shape)",
  'TAG=_gelu EXTRA_DEFS=-DELEM_GELU LUT=fpga/zcu102_psddr/gelu_lut.hex PLUS=+inplace=1 %srun_elem.sh 11' % C)

# --- deployed LLM macro set + queueing DRAM; SoC fabric (split + arbiter) ---
LQ = "mtx16_q"
QPLUS = 'PLUS="+rgap=0 +rlat=4 +arstall=60 +awstall=60 +blat=20"'
for s in (0, 22, 30, 31, 32, 33, 34, 35, 37, 43, 44):
    J(LQ, "mvm_q_s%d" % s, "lean", "GEMM", "Tout 16 (LLM bit macros, queueing DRAM)", "set %d" % s, "MVMSET=%d %s %s %srun_mvm.sh" % (s, LLMQ, QPLUS, C))
for op, sc in (("Softmax", "run_softmax.sh 0"), ("LayerNorm", "run_ln.sh 0"), ("Filter", "run_filter.sh 0"),
               ("Elementwise", "run_elem.sh 0"), ("Channel pooling", "run_chpool.sh 0")):
    J(LQ, "%s_q" % sc.split()[0][4:-3], "lean", op, "Tout 16 (LLM bit macros, queueing DRAM)", "set 0", "%s %s %s%s" % (LLMQ, QPLUS, C, sc))
J(LQ, "ln_q_wearly", "lean", "LayerNorm", "Tout 16 (LLM bit macros)", "early WREADY downstream", '%s XBAR=1 PLUS="+wearly=1" %srun_ln.sh' % (LLMQ, C))
J(LQ, "mvm_fabric", "lean", "Interconnect (split + arbiter)", "Tout 16 + SoC fabric", "set 0, CPU traffic 40", '%s PLUS="+rgap=0 +cpu=40" %srun_mvm.sh' % (FAB2, C))
J(LQ, "mvm_fabric_s37", "lean", "Interconnect (split + arbiter)", "Tout 16 + SoC fabric", "set 37, CPU traffic 40", 'MVMSET=37 %s PLUS="+rgap=0 +cpu=40" %srun_mvm.sh' % (FAB2, C))
J(LQ, "mvm_berr_r", "lean", "GEMM", "Tout 16", "bus-error injection (read)", 'PLUS="+rerr_beat=40 +expect_berr=1" %srun_mvm.sh' % C)
J(LQ, "mvm_berr_b", "lean", "GEMM", "Tout 16", "bus-error injection (write response)", 'PLUS="+berr_resp=1 +expect_berr=1" %srun_mvm.sh' % C)

# --- GEMM 512-bit wide intake (two rows per beat) and head prefetch ---
G5 = "gemm_rd512"
G512_SETS = [0, 1] + list(range(10, 25)) + list(range(31, 48)) + [49]
for s in G512_SETS:
    J(G5, "mvm_r512_s%d" % s, "lean", "GEMM", "Tout 16, rd512", "set %d" % s, 'MVMSET=%d TAG=_r512 EXTRA_DEFS="-DACC_GEMM_WT_RD512" %srun_mvm.sh' % (s, C))
for s in G512_SETS:
    J(G5, "mvm_r512pf_s%d" % s, "lean", "GEMM", "Tout 16, rd512 + prefetch 2", "set %d" % s,
      'MVMSET=%d TAG=_r512p EXTRA_DEFS="-DACC_GEMM_WT_RD512 -DGEMM_WT_PREFETCH=2" %srun_mvm.sh' % (s, C))
for s in (0, 37, 41):
    J(G5, "mvm_r512_stall_s%d" % s, "lean", "GEMM", "Tout 16, rd512", "set %d, stalls 40/100 x 2 seeds" % s,
      'MVMSET=%d TAG=_r512 EXTRA_DEFS="-DACC_GEMM_WT_RD512" STALLS="40 100" SEEDS="1 2" %srun_mvm.sh' % (s, C))

# --- pooling, tiers 32 / 16 / 8 ---
for T in (32, 16, 8):
    ln = "pool" if T == 32 else "pool_t%d" % T
    for fl in (0, 1):
        for s in (0, 1, 2):
            J(ln, "pool_t%d_f%d_s%d" % (T, fl, s), "lean", "Pooling", "Tout %d" % T, "set %d%s" % (s, ", avg floor" if fl else ""),
              "T=%d FLOOR=%d %srun_pool.sh %d" % (T, fl, C, s))
for s in (3, 4, 7, 8, 9, 10):
    J("pool", "pool_t32_s%d" % s, "lean", "Pooling", "Tout 32", "set %d" % s, "%srun_pool.sh %d" % (C, s))
J("pool", "pool_t32_stallr", "lean", "Pooling", "Tout 32", "set 0, read stalls 20/60/110 x 2", 'STALLR="20 60 110" SEEDS="1 2" %srun_pool.sh 0' % C)
J("pool", "pool_t32_stallrw", "lean", "Pooling", "Tout 32", "set 1, read 0/40/100 x write 0/40 x 2", 'STALLR="0 40 100" STALLW="0 40" SEEDS="1 2" %srun_pool.sh 1' % C)
J("pool", "pool_t32_stallw", "lean", "Pooling", "Tout 32", "set 0, write stalls 20/60 x 2", 'STALLW="20 60" SEEDS="1 2" %srun_pool.sh 0' % C)
J("pool", "pool_t32_stallw_heavy", "lean", "Pooling", "Tout 32", "set 0, write stalls 100/120 x 2 (S22 fixed)", 'STALLW="100 120" SEEDS="1 2" %srun_pool.sh 0' % C)
J("pool", "pool_t32_rgap0", "lean", "Pooling", "Tout 32", "set 3, back-to-back read bursts", "RGAP=0 %srun_pool.sh 3" % C)
J("pool", "pool_t32_arb1", "lean", "Pooling + arbiter", "Tout 32", "set 0, arbiter, B late 24", 'ARB=1 PLUS="+blat=24" %srun_pool.sh 0' % C)
J("pool", "pool_t32_arb1_rlat16", "lean", "Pooling + arbiter", "Tout 32", "set 0, arbiter, rlat 16, B late 48", 'ARB=1 RLAT=16 PLUS="+blat=48" %srun_pool.sh 0' % C)
J("pool", "pool_t32_arb2", "lean", "Pooling + arbiter", "Tout 32", "set 0, arbiter multi-outstanding", "ARB=2 %srun_pool.sh 0" % C)
J("pool", "pool_t32_berr", "lean", "Pooling", "Tout 32", "bus-error injection", 'PLUS="+rerr_beat=20 +expect_berr=1" %srun_pool.sh 0' % C)

# --- depthwise, tiers 32 / 16 / 8 ---
for T in (32, 16, 8):
    ln = "dw" if T == 32 else "dw_t%d" % T
    for s in (0, 1, 2, 3, 4, 6):   # set 6 = bursts over 128 beats at Tout 16 / 8 (D1, fixed in dw-burst)
        J(ln, "dw_t%d_s%d" % (T, s), "lean", "Depthwise", "Tout %d" % T, "set %d" % s, "T=%d %srun_dw.sh %d" % (T, C, s))
J("dw", "dw_t32_s3_rlat30w80", "lean", "Depthwise", "Tout 32", "set 3, rlat 30, write stall 63%", "RLAT=30 STALLW=80 %srun_dw.sh 3" % C)
J("dw", "dw_t32_s4_arbserial", "lean", "Depthwise + arbiter", "Tout 32", "set 4, arbiter, serial R/W, rlat 20", 'ARB=1 RLAT=20 PLUS="+blat=11 +serial=1" %srun_dw.sh 4' % C)
J("dw", "dw_t32_berr", "lean", "Depthwise", "Tout 32", "bus-error injection", 'PLUS="+rerr_beat=20 +expect_berr=1" %srun_dw.sh 0' % C)

# --- fused conv + depthwise shell ---
FU = "fuse"
J(FU, "fuseq_default", "lean", "Fused conv+dw", "Tout 32", "fuse 8x8", "%srun_fuseq.sh" % C)
J(FU, "fuseq_fuse56", "lean", "Fused conv+dw", "Tout 32", "fuse 56x56, rlat 1/30 x wstall 0/80/124", 'MODE=fuse SHAPE="56 56" RLAT="1 30" WSTALL="0 80 124" %srun_fuseq.sh' % C)
J(FU, "fuseq_solo112", "lean", "Fused conv+dw", "Tout 32", "dw solo 112x112, rlat 1/4", 'MODE=solo SHAPE="112 112" RLAT="1 4" %srun_fuseq.sh' % C)
J(FU, "fuseq_mixed", "lean", "Fused conv+dw", "Tout 32", "mixed", "MODE=mixed %srun_fuseq.sh" % C)
J(FU, "fuseq_reuse", "lean", "Fused conv+dw", "Tout 32", "reuse", "MODE=reuse %srun_fuseq.sh" % C)
J(FU, "fuseq_4x4x64", "lean", "Fused conv+dw", "Tout 32", "fuse 4x4x64 (one stripe, two groups)", 'MODE=fuse SHAPE="4 4 64" %srun_fuseq.sh' % C)
J(FU, "fuseq_refuse_8x8x64", "lean", "Fused conv+dw", "Tout 32", "8x8x64 refused", 'REFUSE=1 MODE=fuse SHAPE="8 8 64" %srun_fuseq.sh' % C)
J(FU, "fuseq_fab_solo", "lean", "Fused conv+dw + fabric", "Tout 32", "solo 112x112 with split + arbiter, B late 24",
  'FAB=1 PLUS="+blat=24" MODE=solo SHAPE="112 112" RLAT=16 %srun_fuseq.sh' % C)
J(FU, "fuseq_fab_fuse", "lean", "Fused conv+dw + fabric", "Tout 32", "fuse 64x64 with split + arbiter, B late 1000",
  'FAB=1 PLUS="+blat=1000" MODE=fuse SHAPE="64 64" RLAT=16 %srun_fuseq.sh' % C)
J(FU, "fuseq_awlock", "lean", "Fused conv+dw", "Tout 32", "solo 112x112, each write waits B, B late 40 (S24 fixed)",
  'PLUS="+awlock=2 +blat=40" MODE=solo SHAPE="112 112" RLAT=16 %srun_fuseq.sh' % C)
J(FU, "fuseq_berr", "lean", "Fused conv+dw", "Tout 32", "bus-error injection", 'PLUS="+rerr_beat=20 +expect_berr=1" %srun_fuseq.sh' % C)

# --- INT8 convolution: tiers 16x8 (Tin x Tout default), 32x32, 64x32; modes; 512-bit weight intake ---
CA = "conv_a"
def conv(jid, tier, mode, tierdefs, extra="", line=CA):
    t = (tierdefs + " " + extra).strip()
    J(line, jid, "lean", "INT8 convolution", tier, mode, ("TIER=%s " % q(t) if t else "") + "%srun_conv.sh" % C)
conv("conv_16x8", "16x8", "per-channel requant", "")
conv("conv_16x8_pc0relu", "16x8", "per-layer shift + ReLU", "", "-DTB_PC_MODE=0 -DTB_RELU=1")
conv("conv_16x8_tail21", "16x8", "tail group 21 (compact)", "", "-DTB_CHOUT=21 -DTB_CHOUT_REG=21 -DTB_WT_COMPACT_TAIL")
conv("conv_32x32", "32x32", "per-channel requant", P32)
conv("conv_32x32_pc0", "32x32", "per-layer shift + ReLU", P32, "-DTB_PC_MODE=0 -DTB_RELU=1")
conv("conv_32x32_tail69", "32x32", "tail group 69 (compact)", P32, "-DTB_CHOUT=69 -DTB_CHOUT_REG=69 -DTB_WT_COMPACT_TAIL")
conv("conv_32x32_int4", "32x32", "INT4 weights", P32, W4)
conv("conv_32x32_int4_tail21", "32x32", "INT4 weights, tail 21", P32, W4 + " -DTB_CHOUT=21 -DTB_CHOUT_REG=21 -DTB_WT_COMPACT_TAIL")
conv("conv_32x32_rd512", "32x32", "rd512 weight port", P32, "-DTB_WT_RD512")
conv("conv_32x32_rd512_int4", "32x32", "rd512 + INT4", P32, "-DTB_WT_RD512 " + W4)
conv("conv_64x32", "64x32", "per-channel requant", P64)
conv("conv_64x32_pc0", "64x32", "per-layer shift + ReLU", P64, "-DTB_PC_MODE=0 -DTB_RELU=1")
conv("conv_64x32_int4", "64x32", "INT4 weights", P64, W4)
conv("conv_64x32_tail69", "64x32", "tail group 69 (compact)", P64, "-DTB_CHOUT=69 -DTB_CHOUT_REG=69 -DTB_WT_COMPACT_TAIL")
conv("conv_64x32_rd512", "64x32", "rd512 weight port", P64, "-DTB_WT_RD512")
conv("conv_64x32_rd512_int4", "64x32", "rd512 + INT4", P64, "-DTB_WT_RD512 " + W4)
J(CA, "conv_32x32_berr", "lean", "INT8 convolution", "32x32", "bus-error injection",
  "TIER=%s PLUS=\"+rerr_beat=40 +expect_berr=1\" %srun_conv.sh" % (q(P32), C))
for wt in ("0", "1"):
    J(CA, "conv_flat_64x32_wt512_%s" % wt, "soc-flat", "INT8 convolution (generated flat top)", "64x32", "rd512=%s" % wt,
      "WT512=%s bash src/operator/ops/conv/tb/run_e2e_flat.sh" % wt)
J(CA, "conv_flat_64x32_wt512_stall", "soc-flat", "INT8 convolution (generated flat top)", "64x32", "rd512, +lean_stall=60 +wt_lat=20",
  'WT512=1 PLUS="+lean_stall=60 +wt_lat=20" bash src/operator/ops/conv/tb/run_e2e_flat.sh')

CB = "conv_b"
J(CB, "flow_16x8", "lean", "INT8 convolution", "16x8", "handshake monitors, stalls 0/20/60/110 x 3 seeds", "%srun_flow.sh" % C)
J(CB, "flow_32x32", "lean", "INT8 convolution", "32x32", "handshake monitors, stalls 0/60/110 x 2", "TIER=%s STALLS=\"0 60 110\" SEEDS=\"1 2\" %srun_flow.sh" % (q(P32), C))
J(CB, "flow_64x32", "lean", "INT8 convolution", "64x32", "handshake monitors, stalls 0/60/110 x 2", "TIER=%s STALLS=\"0 60 110\" SEEDS=\"1 2\" %srun_flow.sh" % (q(P64), C))
J(CB, "flow_32x32_int4", "lean", "INT8 convolution", "32x32", "INT4, handshake monitors", 'TIER=%s STALLS="0 60 110" SEEDS="1 2" %srun_flow.sh' % (q(P32 + " " + W4), C))
J(CB, "flowq_16x8", "lean", "INT8 convolution", "16x8", "queueing DRAM, rgap 1/0 x rlat 1/4/12", 'RGAP="1 0" RLAT="1 4 12" %srun_flowq.sh' % C)
J(CB, "flowq_32x32_fab", "lean", "INT8 convolution + fabric", "32x32", "queueing DRAM + split + arbiter", "FAB=1 RGAP=\"1 0\" RLAT=\"1 12\" TIER=%s %srun_flowq.sh" % (q(P32), C))
J(CB, "flowq_64x32_fab", "lean", "INT8 convolution + fabric", "64x32", "queueing DRAM + split + arbiter", "FAB=1 RGAP=\"1 0\" RLAT=\"1 12\" TIER=%s %srun_flowq.sh" % (q(P64), C))
J(CB, "flowq_32x32_rd512", "lean", "INT8 convolution", "32x32", "rd512 weight port, 7 monitors", "TIER=%s STALLS=\"0 60\" SEEDS=\"1 2\" %srun_flowq.sh" % (q(P32 + " -DTB_WT_RD512"), C))
J(CB, "flowq_64x32_rd512", "lean", "INT8 convolution", "64x32", "rd512 weight port, 7 monitors", "TIER=%s STALLS=\"0 60\" SEEDS=\"1 2\" %srun_flowq.sh" % (q(P64 + " -DTB_WT_RD512"), C))
J(CB, "conv_w4_layers", "lean", "INT8 convolution", "32x32 + 64x32", "real VGG-16 / ResNet-50 INT4 layer slices", W4ENV + "%srun_conv_w4_layers.sh" % C, timeout=3 * 3600)

# --- FP16 convolution: five tiers (full matrix) + sets ---
J("convfp_tiers", "convfp_tiers_full", "lean", "FP16 convolution", "8/16 16/16 16/32 32/32 32/64", "full matrix (sets 0/2/3/5 x stalls + CHin)",
  "%srun_convfp_tiers.sh" % C, timeout=4 * 3600)
CF = "convfp"
for s in (0, 1, 2, 3, 4, 9):
    J(CF, "convfp_s%d" % s, "lean", "FP16 convolution", "16/16", "set %d" % s, 'STALLS="0 40 100 124" SEEDS="1 2" %srun_convfp.sh %d' % (C, s))
J(CF, "convfp_q", "lean", "FP16 convolution", "16/16", "queueing DRAM", 'QRAM=1 PLUS="+rgap=0 +rlat=30 +blat=40" %srun_convfp.sh' % C)
J(CF, "convfp_reuse_t32", "lean", "FP16 convolution", "32/32", "set 5 reuse, stalls", 'TOUT=32 TIN=32 STALLS="0 40 90" SEEDS="1 2" %srun_convfp.sh 5' % C)
J(CF, "convfp_chin25_t8", "lean", "FP16 convolution", "8/16", "CHin 25 unpadded", "TOUT=8 TIN=16 %srun_convfp.sh 125" % C)
#   set 10: op 1 has weight length 0 -> CFG_ERR 08, and the op itself still gives the right result.
#   set 11: op 1 has Kx = 0.  On f157310b this was recorded in CFG_ERR 10 (cfg_err[4]) and the op never finished (D5); since dw-burst
#   the FP16 start check refuses a zero kernel / stride / CHin / Hin / Win: op 1 must be refused and write nothing, op 0 is checked
#   normally (+refuse_mask=2), and no op latches a CFG_ERR.
J(CF, "convfp_cfgerr_s10", "lean", "FP16 convolution", "16/16", "set 10 weight length 0: CFG_ERR 08", 'EXPECT_ERR="1:08" %srun_convfp.sh 10' % C)
J(CF, "convfp_cfgerr_s11", "lean", "FP16 convolution", "16/16", "set 11 Kx 0: op 1 refused by the start check", 'PLUS="+refuse_mask=2 +maxpolls=3000" %srun_convfp.sh 11' % C)

# --- MX engine: Lean cosim rows 1 / 8 (256-bit port); unit bench 256 / 512 x rows; 512 two-path with Lean monitor ---
J("mx", "mx_rows1_quick", "lean", "MX engine", "1 row, 256-bit", "quick", 'TAG=_r1 EXTRA_DEFS="-DMX_ROWS=1" %srun_mx.sh quick' % C)
J("mx", "mx_rows1_full", "lean", "MX engine", "1 row, 256-bit", "full", 'TAG=_r1 EXTRA_DEFS="-DMX_ROWS=1" %srun_mx.sh full' % C)
J("mx", "mx_rows8_quick", "lean", "MX engine", "8 rows, 256-bit", "quick", 'TAG=_r8 EXTRA_DEFS="-DMX_ROWS=8" %srun_mx.sh quick' % C)
J("mx", "mx_rows8_full", "lean", "MX engine", "8 rows, 256-bit", "full", 'TAG=_r8 EXTRA_DEFS="-DMX_ROWS=8" %srun_mx.sh full' % C)
J("mx", "mx_rows3_quick", "lean", "MX engine", "3 rows, 256-bit", "quick", 'TAG=_r3 EXTRA_DEFS="-DMX_ROWS=3" %srun_mx.sh quick' % C)
MXMODES = "quick full nv f6 f8 m8 m5 all4 all6 all7 kmax zero perf nvperf f6perf aperf".split()
for dw, rows in ((256, 1), (256, 8), (512, 1), (512, 8), (512, 3)):
    ln = "mxacc_%d_r%d" % (dw, rows)
    for m in MXMODES:
        if dw == 512 and rows == 3 and m.endswith("perf"):
            continue
        J(ln, "mxacc_%d_r%d_%s" % (dw, rows, m), "unit-ref", "MX engine (vs Python reference)", "%d rows, %d-bit" % (rows, dw), m,
          "MX_ROWS=%d MX_RD_DW=%d bash src/operator/ops/mx/tb/run_mx_acc.sh %s" % (rows, dw, m))
J("rd2p", "rd2p_quick_full_nv", "lean", "MX engine 512 two-path + axi_rd_2path", "8 rows, 512-bit (2 x 256)", "quick full nv",
  "%srun_rd2p.sh quick full nv" % C, timeout=3 * 3600)
J("rd2p", "mxacc_512_2path_berr", "unit-ref", "MX engine 512 two-path", "8 rows, 512-bit", "read-error injection on path 0",
  'MX_ROWS=8 MX_RD_DW=512 MX_TB_2PATH=1 XPLUS="+rerr_path=0 +rerr_beat=4 +expect_berr=1" bash src/operator/ops/mx/tb/run_mx_acc.sh quick')

# --- interconnect and units ---
J("rsz", "rsz_504", "lean", "Interconnect (width resizer)", "14 width pairs", "504 runs", "%srun_rsz.sh" % C, timeout=3 * 3600)
U = "units"
J(U, "xbar", "lean", "Interconnect (3-master crossbar)", "-", "stalls x seeds", "%srun_xbar.sh" % C)
#   2026-12-10 (m08-check): the crossbar ports behind a width resizer (AW_ONLY_GRANT); run_xbar.sh has every bit 0.
#   Four widths (up 64->128, down 256->128, pass 128, up 32->256) x 3 stalls x 3 seeds; also in tb/regress_more.sh.
J(U, "xbar_awonly", "unit-ref", "Interconnect (crossbar + width resizer, AW_ONLY_GRANT)", "4 width pairs", "stalls x seeds",
  "bash tb/tb_xbar_awonly/run.sh")
J(U, "wsplit", "lean", "Interconnect (4 KB split)", "-", "max lens x stalls x seeds", "%srun_wsplit.sh" % C)
J(U, "arb2_rr", "lean", "Interconnect (512 read arbiter)", "-", "7 modes", "%srun_arb2_rr.sh" % C)
J(U, "fp_200k", "lean", "FP library", "-", "200k rows per instance", "%srun_fp.sh 200000" % C)
J(U, "fp2_200k", "lean", "FP library (rest)", "-", "19 instances x 200k", "%srun_fp2.sh 200000" % C)
J(U, "requant", "lean", "INT8 requant", "-", "-", "%srun_requant.sh" % C)
J(U, "gelu", "lean", "GELU unit", "-", "all 65536 inputs, 5 / 7 stages", "%srun_gelu.sh" % C)
J(U, "i4dq", "lean", "INT4 dequant", "-", "unit bench", "%srun_i4dq.sh" % C)
J(U, "dma_nest", "lean", "Common DMA loop", "-", "900 random ops", "%srun_dma_nest.sh" % C)
J(U, "fmt_mac_full", "unit-ref", "Format library (fmt_mac_array)", "all formats x trims", "full", "bash src/operator/common/fmt/tb/run_fmt_mac.sh full", timeout=3 * 3600)
J(U, "silu_lut", "lean", "SiLU table", "-", "table vs formula", "python3 formal/cosim/silu_lut_check.py")

# --- start-check refusals ---
J("refuse", "refuse_10", "lean", "Start checks (10 register sets)", "Tout 16", "every op refused, nothing written", "%srun_refuse.sh" % C)

# ======================= 3. negative controls =======================
N1 = "neg_a"
#   OLDSPLIT swaps in the pre-split resizer from git d301d714; WSL git cannot read this Windows worktree, so the file is
#   exported beforehand on the Windows side (`git show d301d714:src/operator/common/axi/axi_width_resizer.v > <file>`).
J(N1, "neg_rsz", "neg", "Interconnect (width resizer)", "-", "20 mutants + 1 positive",
  'RSZ_OLD_FILE="${RSZ_OLD_FILE:?export the d301d714 axi_width_resizer.v (see comment)}" T="$OUT/t" %srun_rsz_neg.sh' % C, timeout=3 * 3600)
J(N1, "neg_dma", "neg", "Common DMA loop", "-", "5 mutants", "%srun_dma_neg.sh" % C, timeout=3 * 3600)   # ~1 h under load
J(N1, "neg_i4dq", "neg", "INT4 dequant", "-", "5 mutants", "%srun_i4dq_neg.sh" % C)
J(N1, "neg_poolrd", "neg", "Pooling read cmds", "-", "4 mutants", "%srun_poolrd_neg.sh" % C)
J(N1, "neg_dwfetch", "neg", "Depthwise fetch", "-", "8 mutants", "%srun_dwfetch_neg.sh" % C)
N2 = "neg_b"
J(N2, "neg_convfp", "neg", "FP16 convolution", "several tiers", "17 mutants", 'T="$OUT/t" %srun_convfp_neg.sh' % C, timeout=3 * 3600)
#   convfp_mutate.py used upper-case CORE/ FSM/ POST/ BUF/ DMA/ (D2); repaired in dw-burst, so neg_convfp runs the repository tool.
J(N2, "neg_cfetch", "neg", "Conv activation fetch", "-", "5 mutants", "%srun_cfetch_neg.sh" % C)
J(N2, "neg_wfetch", "neg", "Conv weight fetch", "-", "3 mutants", "%srun_wfetch_neg.sh" % C)
J(N2, "neg_elem_vla", "neg", "Elementwise VLA", "-", "4 mutants", 'T="$OUT/t" %srun_elem_vla_neg.sh' % C)
N3 = "neg_c"
J(N3, "neg_mx", "neg", "MX engine", "1 row", "21 mutants (TMNEXT equivalent)", 'T="$OUT/t" %srun_mx_neg.sh' % C, timeout=3 * 3600)
#   mx_mutate.py (G16 TMNEXT ABADDR WLAST) and mxrd_mutate.py (PAGE GSTRIDE) were re-pointed at the multi-row MX RTL in dw-burst (D4).
J(N3, "neg_mxrd", "neg", "MX read DMA", "3 rows", "4 mutants", "%srun_mxrd_neg.sh" % C)
J(N3, "neg_rd2p", "neg", "axi_rd_2path", "512 two-path", "9 mutants", "%srun_rd2p_neg.sh" % C)
J("neg_mxmut", "neg_mx_mut_all", "neg", "MX engine (unit bench)", "256 / 512", "ocp nv f6 e4 m5 lane groups", "bash src/operator/ops/mx/tb/run_mx_mut.sh all", timeout=5 * 3600)
J("neg_fmt", "neg_fmt", "neg", "Format library", "-", "fmt_mutate.py all", 'python3 formal/cosim/fmt_mutate.py "$OUT/fm"', timeout=4 * 3600)
NM = "neg_direct"
#   fmt_mutate.py now places each mutant copy under <out>/<mutant>/fmt/ (D7, repaired in dw-burst).
J(NM, "neg_flow_noinit", "neg", "INT8 convolution", "16x8", "+lean_no_init (buf_init missing)", 'EXTRA="+lean_no_init" KEEP_GOING=1 STALLS="0" SEEDS="1" %srun_flow.sh' % C, expect="fail")
for s in (6, 7, 8):
    J(NM, "neg_convfp_s%d" % s, "neg", "FP16 convolution", "16/16", "set %d reuse premise violated (must not finish)" % s,
      'EXPECT=FAIL PLUS="+maxpolls=4000" %srun_convfp.sh %d' % (C, s))
J(NM, "dw_t32_s5_stride", "lean", "Depthwise", "Tout 32", "set 5 non-compact row stride (pre-f256e002: wrong; now falls back to one row per read)", "%srun_dw.sh 5" % C)
J(NM, "fuseq_py2", "lean", "Fused conv+dw", "Tout 32", "bottom padding 2 (premise 39 case; passes on this RTL)", 'MODE=fuse PY=2 SHAPE="16 16" %srun_fuseq.sh' % C)
J(NM, "neg_conv_scale_err", "neg", "INT8 convolution", "32x32", "TENSOR only, pc_mode 1 written: cfg_err expected",
  "TIER=%s %srun_conv.sh" % (q(P32 + " -DCONV_WT_SCALE_SET=8'h02 -DTB_NO_PC_PATH -DTB_EXPECT_SCALE_ERR"), C))
J(NM, "neg_conv_wt_misalign", "neg", "INT8 convolution", "32x32 rd512", "weight base +32 bytes: refused",
  "TIER=%s %srun_conv.sh" % (q(P32 + " -DTB_WT_RD512 -DTB_WT_BASE_REG=32'h80300020 -DTB_EXPECT_REFUSE"), C))
J(NM, "neg_conv_w4_layers", "neg", "INT8 convolution", "32x32 + 64x32", "NEG=1: INT4-packed slice on an INT8 build must mismatch", W4ENV + 'NEG=1 CASES="vgg:4" %srun_conv_w4_layers.sh' % C)   # the runner itself exits 0 when the INT8 build is caught mismatching
J(NM, "neg_mvm_noberr_old", "neg", "GEMM", "Tout 16", "berr expected but injected on clean path (judge must look)", 'PLUS="+expect_berr=1" %srun_mvm.sh' % C, expect="fail")
J(NM, "neg_cosim_exit", "neg", "cosim exit-code judge", "-", "check_cosim_exit.py", "python3 scripts/check_cosim_exit.py")
#   tb_xbar_awonly negative controls (run.sh exits 0 only when at least one run fails): blind mutant M08 (grant ignores
#   AW_ONLY_GRANT) on the up-size port, and the pre-2026-12-10 formula (width < bus) on a down-size port.
J(NM, "neg_xbar_awonly_m08", "neg", "Interconnect (crossbar AW_ONLY_GRANT)", "64->128", "M08: grant ignores the bit (must hang)",
  "MUT=m08 EXPECT=FAIL CONFIGS=64:128 bash tb/tb_xbar_awonly/run.sh")
J(NM, "neg_xbar_awonly_oldrule", "neg", "Interconnect (crossbar AW_ONLY_GRANT)", "256->128", "old formula width < bus (must hang)",
  "AWO_RULE=lt EXPECT=FAIL CONFIGS=256:128 bash tb/tb_xbar_awonly/run.sh")
CX = "cex"
for tgt in ("gemm-wtbuf", "zero-dims", "dw-stride"):
    J(CX, "cex_frozen_%s" % tgt, "lean", "Counterexample search (%s)" % tgt, "frozen tree", "budget 60, no cex expected",
      'python3 formal/cosim/cex_search.py %s --out "$OUT/%s" --budget 60 && grep -q "no counterexample found" "$OUT/%s/report.json"' % (tgt, tgt, tgt), timeout=3 * 3600)
for tgt, rev in (("gemm-wtbuf", "823073cf^"), ("zero-dims", "b8aa76ad^"), ("dw-stride", "f256e002^")):
    J(CX, "neg_cex_prefix_%s" % tgt, "neg", "Counterexample search (%s)" % tgt, "pre-fix RTL %s" % rev, "must find >= 1 cex",
      # the tar is made beforehand on the Windows side (`git archive --format=tar -o <OUT>/%s.tar %s src formal/cosim tb scripts/gen_csr.py
      #   scripts/csr models/gen_addr_map.py gui/ops_builtin.json`): WSL git cannot read a worktree whose gitdir is a Windows path
      'test -s "$OUT/%s.tar" && echo "pre-fix tree %s" && python3 formal/cosim/cex_search.py %s --tar "$OUT/%s.tar" --out "$OUT/pre_%s" --budget 60 --max-cex 1 > "$OUT/pre_%s.txt" 2>&1;'
      ' cat "$OUT/pre_%s.txt" | tail -30; grep -qE "CEX-SEARCH [a-z-]+: [1-9][0-9]* counterexample" "$OUT/pre_%s.txt"'
      % (tgt, rev, tgt, tgt, tgt, tgt, tgt, tgt), timeout=3 * 3600)

# --- zero-field start checks (tracker 59 additions; scripts/frozen_regress_zero.sh) ---
#   run_refuse.sh (refuse_10) covers INT8 16x8 and FP16 16/16 with one set of 7 zero fields each.  Here the INT8 +zero_field runs at
#   the other tiers / masks, and the two pre-fix controls: INT8 on 378abdaf (= 54cb3484^, no INT8 zero-field check) and FP16 on
#   d43b1e52 (= 8f1c91d0^, no FP16 start check).  The two tars are made beforehand on the Windows side:
#     git archive -o <work>/out/neg_zf/i8_pre.tar 378abdaf src ;  git archive -o <work>/out/refuse/fp_pre.tar d43b1e52 src
ZF = "bash scripts/frozen_regress_zero.sh"
for zid, zt, zdefs, zmask in (("zf_i8_32x32", "32x32", P32, "2"), ("zf_i8_64x32", "64x32", P64, "2"),
                              ("zf_i8_32x32_int4", "32x32 INT4", P32 + " " + W4, "2"), ("zf_i8_16x8_m5", "16x8", "", "5")):
    J("zf", zid, "lean", "INT8 convolution (start check)", zt, "+zero_field=1..7, refuse_mask %s" % zmask,
      "%s i8 %s %s" % (ZF, q(zdefs) if zdefs else "''", zmask), timeout=3 * 3600)
J("neg_zf", "neg_zero_i8", "neg", "INT8 convolution (start check)", "16x8", "pre-fix RTL 378abdaf: 7 zero fields must fail",
  '%s i8neg "$OUT/i8_pre.tar"' % ZF, timeout=3 * 3600)
J("refuse", "neg_zero_fp", "neg", "FP16 convolution (start check)", "16/16", "7 zero fields: refused on frozen RTL, fail on pre-fix d43b1e52",
  '%s fpneg "$OUT/fp_pre.tar" "$OUT/convfp_vectors_1/convfp_ops.txt"' % ZF, timeout=3 * 3600)

# --- gap jobs (tracker 67, branch cosim-gaps): the four operator-instance configurations of delivered manifests that no job above
#   ran (scripts/check_cosim_coverage.py).  Same runners and the same Lean / Python comparison as the nearest jobs; they ran on the
#   frozen-1210 tree (docs/rtl-cleanup/2026-12-10-frozen-regression-2.md §10, record ...-frozen-regression-2-gaps.csv).
#   (1) ResNet-20 bit: 32x32 INT8, 512-bit weight port, 64 KB weight buffer (WT_BUF_LOG2_OVR=19; build_cnn_pso_p32fb64rd512.tcl).
#       The bench's default layer has 32 KB of weights; *_fill raises CHout to 224 = 57,344 B in one call (87.5 % of the buffer, below
#       it as the firmware premise requires: models/dse_to_build.py buffer_defines), so the top address bit is exercised.
#   (2) VGG-16 INT4 bit: 64x32 INT4, 512-bit port, 512 KB buffer (WT_BUF_LOG2_OVR=22; build_cnn_pso_p64b512.tcl).
#       *_fill: CHout 1920 = 491,520 B of INT4 weights in one call (93.75 %).
#   (3) GPT-2 / Gemma-3 bits: elementwise Tout 16 with ELEM_GELU + ELEM_GELU_NEW (gelu_new_lut.hex; build_gpt2_pso.tcl), sets 10 / 11.
#   (4) mx_selftest_f6 bit: MX 8 rows, 512-bit port split by axi_rd_2path, format mask 0x1880 (MXFP6): run_rd2p.sh mode f6.
GP = "gap"
P32B64 = P32 + " -DWT_BUF_LOG2_OVR=19"
P64B512 = P64.replace("-DWT_BUF_LOG2_OVR=23", "-DWT_BUF_LOG2_OVR=22")
assert P64B512 != P64
conv("conv_32x32_rd512_b64k", "32x32", "rd512 weight port, 64 KB weight buffer", P32B64, "-DTB_WT_RD512", line=GP)
conv("conv_32x32_rd512_b64k_fill", "32x32", "rd512, 64 KB buffer, CHout 224 (57,344 B weights)", P32B64,
     "-DTB_WT_RD512 -DTB_CHOUT=224", line=GP)
J(GP, "flowq_32x32_rd512_b64k", "lean", "INT8 convolution", "32x32", "rd512, 64 KB buffer, 7 monitors",
  "TIER=%s STALLS=\"0 60\" SEEDS=\"1 2\" %srun_flowq.sh" % (q(P32B64 + " -DTB_WT_RD512"), C))
conv("conv_64x32_rd512_int4_b512k", "64x32", "rd512 + INT4, 512 KB weight buffer", P64B512, "-DTB_WT_RD512 " + W4, line=GP)
conv("conv_64x32_rd512_int4_b512k_fill", "64x32", "rd512 + INT4, 512 KB buffer, CHout 1920 (491,520 B weights)", P64B512,
     "-DTB_WT_RD512 " + W4 + " -DTB_CHOUT=1920", line=GP)
GPE = "gap_elem"
GELUNEW = 'TAG=_gelun EXTRA_DEFS="-DELEM_GELU -DELEM_GELU_NEW" LUT=fpga/zcu102_psddr/gelu_new_lut.hex'
J(GPE, "elem_t16_gelunew10", "lean", "Elementwise", "Tout 16", "ELEM_GELU_NEW set 10", "%s %s %srun_elem.sh 10" % (GELUNEW, ELEM_ST, C))
J(GPE, "elem_t16_gelunew11", "lean", "Elementwise", "Tout 16", "ELEM_GELU_NEW set 11 (in place)",
  "%s PLUS=+inplace=1 %srun_elem.sh 11" % (GELUNEW, C))
#   negative control: the gelu_new build checked against the Lean vectors of the *other* table (gelu_lut.hex) must mismatch
#   (37,038 of the 65,536 entries differ), so the gelu_new jobs really test the gelu_new table that was compiled in.
J(GPE, "neg_gelunew_wrongtable", "neg", "Elementwise", "Tout 16", "ELEM_GELU_NEW build vs gelu_lut.hex vectors (must mismatch)",
  'TAG=_gelun EXTRA_DEFS="-DELEM_GELU -DELEM_GELU_NEW" LUT=fpga/zcu102_psddr/gelu_lut.hex %srun_elem.sh 10' % C, expect="fail")
J(GPE, "rd2p_f6","lean", "MX engine 512 two-path + axi_rd_2path", "8 rows, 512-bit (2 x 256)", "f6 (MXFP6, mask 0x1880)",
  "%srun_rd2p.sh f6" % C, timeout=3 * 3600)

# ======================= 4/5. Lean build and DSE agreement (check_all runs from PowerShell, not here) =======================
J("lean", "lake_build", "lean-proof", "All Lean proofs", "-", "lake build", "cd formal && . ~/.elan/env && lake build", timeout=3 * 3600)
J("lean", "dse_lean_full", "dse", "DSE <-> Lean agreement", "-", "full (--full)", "python3 scripts/check_dse_lean.py --full", timeout=4 * 3600)
J("lean", "dse_select_lean", "dse", "DSE selection re-derived in Lean", "-", "check_dse_select_lean", "python3 scripts/check_dse_select_lean.py", timeout=3600)
J("lean", "second_gen", "lean-proof", "Second generator (FlexiGen VersaCore + hls4ml Dense)", "-", "check_second_gen.py",
  "python3 scripts/check_second_gen.py", timeout=2 * 3600)


for _j in JOBS:   # negative controls: group "neg" (runners whose own verdict is "every mutant caught") or expect=fail/any
    if _j["group"] == "neg" or _j["id"].startswith("neg_"):
        _j["kind"] = "neg"

# ======================= driver =======================
FIELDS = ["id", "line", "group", "operator", "tier", "mode", "kind", "expect", "rc", "verdict", "outputs", "runs",
          "cycles", "wall_s", "start", "cmd"]
RE_OUT = re.compile(r"lean_[a-z0-9]+: (\d+) ops, (\d+) outputs")
RE_CYC = re.compile(r"(?:[Cc]ycles?\s*[=:]\s*|done @\s*)(\d+)|(\d+)\s*cycles")
lock = threading.Lock()


def parse(text):
    outs = [int(m.group(2)) for m in RE_OUT.finditer(text)]
    cyc = ""
    for m in RE_CYC.finditer(text):
        cyc = m.group(1) or m.group(2)
    return (sum(outs) if outs else ""), (len(outs) if outs else ""), cyc


def run_job(j, work, csvp, attempt=1):
    out = os.path.join(work, "out", j["line"])
    os.makedirs(out, exist_ok=True)
    logp = os.path.join(work, "logs", j["id"] + ("" if attempt == 1 else ".retry") + ".log")
    env = dict(os.environ, OUT=out)
    t0 = time.time()
    start = time.strftime("%Y-%m-%d %H:%M:%S")
    with open(logp, "w", encoding="utf-8", errors="replace") as lf:
        lf.write("# %s\n# cmd: %s\n# OUT=%s\n" % (j["id"], j["cmd"], out))
        lf.flush()
        p = subprocess.run(["timeout", str(j["timeout"]), "bash", "-c", j["cmd"]], cwd=REPO, env=env,
                           stdout=lf, stderr=subprocess.STDOUT)
    rc = p.returncode
    wall = round(time.time() - t0, 1)
    text = open(logp, encoding="utf-8", errors="replace").read()
    outputs, runs, cyc = parse(text)
    if rc == 124:
        verdict = "TIMEOUT"
    elif j["expect"] == "pass":
        verdict = "PASS" if rc == 0 else "FAIL"
    elif j["expect"] == "fail":
        verdict = "PASS" if rc != 0 else "FAIL"
    else:
        verdict = "RC%d" % rc     # outcome recorded, judged in the record
    row = dict(id=j["id"] + ("" if attempt == 1 else "#retry"), line=j["line"], group=j["group"], operator=j["op"],
               tier=j["tier"], mode=j["mode"], kind=j["kind"], expect=j["expect"], rc=rc, verdict=verdict,
               outputs=outputs, runs=runs, cycles=cyc, wall_s=wall, start=start, cmd=j["cmd"])
    with lock:
        new = not os.path.exists(csvp)
        with open(csvp, "a", newline="", encoding="utf-8") as f:
            w = csv.DictWriter(f, fieldnames=FIELDS)
            if new:
                w.writeheader()
            w.writerow(row)
        print("%-8s %-40s rc=%-4s %7.1fs  %s" % (verdict, row["id"], rc, wall, j["line"]), flush=True)
    if verdict == "TIMEOUT" and attempt == 1:
        run_job(j, work, csvp, attempt=2)


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser()
    ap.add_argument("-j", type=int, default=6)
    ap.add_argument("--csv", default="/tmp/frz/results.csv")
    ap.add_argument("--work", default="/tmp/frz")
    ap.add_argument("--only", default="", help="comma-separated line names")
    ap.add_argument("--skip", default="", help="comma-separated line names to skip")
    ap.add_argument("--ids", default="", help="comma-separated job ids")
    ap.add_argument("--resume", action="store_true")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--no-lake-prep", action="store_true", help="do not build formal/ (lake build i8ref) before the lines start")
    a = ap.parse_args()
    jobs = JOBS
    if a.only:
        keep = set(a.only.split(","))
        jobs = [j for j in jobs if j["line"] in keep]
    if a.skip:
        drop = set(a.skip.split(","))
        jobs = [j for j in jobs if j["line"] not in drop]
    if a.ids:
        keep = set(a.ids.split(","))
        jobs = [j for j in jobs if j["id"] in keep]
    if a.list:
        for j in jobs:
            print("%-14s %-34s %-8s %-36s %-26s %s" % (j["line"], j["id"], j["kind"], j["op"], j["tier"], j["mode"]))
        print("%d jobs, %d lines" % (len(jobs), len({j["line"] for j in jobs})))
        return
    done = set()
    if a.resume and os.path.exists(a.csv):
        for r in csv.DictReader(open(a.csv, encoding="utf-8")):
            if r["verdict"] in ("PASS",) or r["verdict"].startswith("RC"):
                done.add(r["id"].split("#")[0])
    os.makedirs(os.path.join(a.work, "logs"), exist_ok=True)
    lines = {}
    for j in jobs:
        if j["id"] not in done:
            lines.setdefault(j["line"], []).append(j)
    order = sorted(lines, key=lambda l: -sum(x["timeout"] for x in lines[l]))   # long lines first
    sem = threading.Semaphore(a.j)
    t_all = time.time()
    # 2026-12-10 (frozen regression 2): on a fresh tree (no formal/.lake) every line's first Lean co-simulation ran
    #   `lake build i8ref` in the same formal/ at the same time; nine racing builds (224 lean processes, load ~460) made no
    #   progress in an hour and every first job timed out.  Build the Lean side once, serially, before any line starts.
    if lines and not a.no_lake_prep:
        t0 = time.time()
        r = subprocess.run(["bash", "-c", "cd formal && . ~/.elan/env && lake build i8ref"], cwd=REPO,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
        print("lake build i8ref (once, before the lines): rc=%d, %.0f s" % (r.returncode, time.time() - t0), flush=True)
        if r.returncode != 0:
            sys.exit(r.stdout[-3000:])

    def run_line(name):
        with sem:
            for j in lines[name]:
                run_job(j, a.work, a.csv)
    ts = [threading.Thread(target=run_line, args=(n,)) for n in order]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    print("ALL DONE in %.0f s" % (time.time() - t_all))


if __name__ == "__main__":
    main()
