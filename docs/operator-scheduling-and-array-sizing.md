> Note: the `s_CONV` in this document (the matrix-multiply core) is now named **GEMM** (directory `src/operator/ops/gemm/`, modules renamed to the `gemm_` prefix); for the old/new name mapping see a document that is not in this release. This document records the state at that time, and the body text is left unchanged.

# Aivado Accelerator Operators — Scheduling Timing & Array Configurability Analysis

> ★2026-07-04 update: The accelerator has been **flattened in hierarchy**. The former two layers `yokatta_acc_wrapper.v` + `acc_Nop_top` (acc_4op_top / acc_5op_top) are merged into a single layer `src/operator/top/aivado_acc_flat.v` (instantiated directly by soc.v). Below, wherever "wrapper" refers to the accelerator shell layer and "acc top / acc_4op_top" refers to the generator top level, both now land in the same flattened top `aivado_acc_flat` (produced directly by the generator gen_acc_top.py; there is no longer a separate wrapper file). The instantiation chain CPU→wrapper→acc top is now the single layer CPU→aivado_acc_flat.

> ★2026-07-08 update: ① The directory numbering has been reordered, and the paths below have been refreshed to the new numbering (ops/conv/group/elem/group/matrix/04_CONV_INT8/ops/pool; shared components under common/ as fp/mcif/misc/axi/04_Perip). ② The four operators are now self-contained + truly parameterized: operator-level defines have been moved out of TOP_defines.vh into each operator's private defines (CONV_FP16_defines.vh/ELEM_defines.vh/MATRIX_defines.vh/CONV_INT8_defines.vh; s_CONV_defines has been merged into MATRIX_defines), and TOP_defines.vh now retains only the defines required by shared components. Operator defines mentioned below as being in TOP_defines.vh/s_CONV_defines.vh should be cross-referenced accordingly. (Operator self-containment is complete.)

> Purpose: Before actually making the array/cache "resizable", first fully internalize the **compute-flow scheduling timing inside each operator**
> (how data enters, how pipeline stages align, how accumulation boundaries are set, how back-pressure is computed, where the size coupling lives).
> This document is the battle map for the subsequent "change Tout/Tin + data-flow adaptation" work. Source root: `src/operator/`.
>
> Reading order: first read §1 the general timing framework (the alignment mechanism shared by all conv-class operators), then the per-operator differences,
> and finally §7 the "array-change total coupling table". All conclusions come with file:line references.

---

## 0. Global Size Knobs (`TOP_defines.vh`)

| Define | Value | Meaning | What derives from it |
|---|---|---|---|
| `Tout` | 8 (can be **8/16/32**) | Output/vector parallelism = number of main-array rows | Almost everything (referenced by 150 files) |
| `base_Tin` | 16 (can be **8/16/32**) | Input parallelism = inner-product length | Cache width, adder-tree depth |
| `Tn` | `Tout/2` = 4 | Number of systolic vector columns | Column count, `Systolic_Delay` |
| `Tb` | 1 | Batch tile | AXI width |
| `MAX_DAT_DW` | 16 | **FP16** activation bit-width | FP16 operator cache width, AXI width |
| `I8_DAT_DW` | 8 | **INT8** activation bit-width (convint8 only) | convint8 cache width, external AXI width |
| `MAX_WT_DW` | 4 | INT4 weight bit-width (weights of FP16 operators) | FP16 operator weight-cache width |
| `I8_WT_DW` | 8 | INT8 weight bit-width (convint8) | convint8 weight-cache width |
| `AXI_DAT_WIDTH` | `MAX_DAT_DW*Tout*Tb` = 128 | FP16 operator on-chip data-bus width | DMA/cache/FIFO |
| `AXI_BURST_LEN` | 32 | DMA burst length | All rdma/wdma loops |

**Key fact**: Bit-widths are almost all derived from the above defines via `$clog2`, and cache depths use the formula `(total capacity)/parallelism/bit-width`,
so **changing Tout/base_Tin makes cache sizes automatically re-compute in tandem** — this is the scaling capability the original author reserved. The real difficulty is not
"computing new sizes", but the **few timing/data-organization points that hard-code the assumption "Tout is 8"** (see §7).

### 0.1 Array-Tier Status (2026-06-29)
- **Tout / base_Tin can each be 8 / 16 / 32** (compile-time `+define+TOUT_T8/T16/T32` + `+define+TIN_T8/T16/T32`),
  forming a **two-dimensional array tier**. Constraint: **`base_Tin ≤ 2*Tout`** (the inner-product-length / output-parallelism ratio = Tin/Tout is the accumulation factor; too large would overflow).
- **convint8 has 5 array tiers verified all bit-exact**: `8×8 / 16×8 / 16×16 / 32×16 / 32×32` (notation `Tin×Tout`).
- **FP16 conv array tiers measured (2026-06-30, using the plain conv tb `tb_soc_conv +CONV`, golden without res)**:
  - ✅ **16×8 (ratio=2, default) PASS**; ✅ **16×16 (ratio=1, base_Tin=16) PASS**; ✅ **8×8 (base_Tin=8) PASS (fixed, see below)**.
  - ~~❌ 8×8 hardware output ≈0~~ — **fixed**: `FIM_exp_compare_Tin` was originally missing a `TIN==8` branch → exp_max dangling = 0 →
    FP20 exponent underflow → conv≈0. Created `common/fp/FPCINT_mac/pip1_processing/FIM_exp_compare_8in.v` (mirroring 16in: 2 groups×4 + merge)
    + added an `if(TIN==8)` branch to `FIM_exp_compare_Tin.v`. After the fix conv@8×8 is bit-exact PASS, and the default tier has zero regression.
    Hard evidence: probe 16×8 `exp_max_i=13` (correct) vs 8×8 `exp_max_i=0` (dangling). A pre-existing bug, not introduced by per-op-ization.
  - ⚠️ **Lesson (debugging blood-and-tears)**: We once used `tb_soc_convres` and measured 16×16/8×8 both "mismatch", **misjudging it as a generic ratio=1 bug**.
    Real cause: **the golden of convres adds a residual (res), but the manual run used `-DCONV_RES_MODE=0` (pure conv, no res fed) →
    hardware computes pure conv (correct 1.6875), while convres golden expects conv+res (1.288) → they don't match, and it's not an array error.** Switching to the plain
    conv tb (golden without res) made 16×16 PASS immediately. **Corrected conclusion: it is not a ratio=1 bug, it is a base_Tin=8-specific bug.**
  - **The real problem at the time 【★later fixed (2026-06-30): FIM_exp_compare_8in + the TIN==8 branch landed, conv 8/16/32 all bit-exact; the investigation log below is archival only】**: **FP16 conv outputs ≈0 when base_Tin=8**. The differential axis = base_Tin=8
    (16×16 has the same ratio=1 but base_Tin=16 and is fine). **MACPROBE probe (+MACPROBE in tb_soc_conv, a since-removed debug scaffold) eliminated stages one by one:**
    - Feed path ✅ normal: `BUF2MAC_dat`/`BUF2MAC_wt` entering the array are nonzero and structurally normal (ruling out the guess that data/weights ≈0).
    - The systolic array body itself ✅ produces valid output: `Conv_out_dat_vld` fires normally 9 times (same timing as 16×8), **it does not fire when not valid**.
    - ❌ **Localized: the FP16/FP20 value of `Conv_out_dat` has 【scrambled exponents】**. Differentiating 16×8(PASS) vs 8×8(FAIL) at the same output position:
      16×8 = correct golden (1.6875/-2.7188/...), 8×8 = **same sign but smaller by ~2^-13, and each lane has a different ratio** (0.000256/...).
      **Each lane having a different ratio (2^-12.7~2^-15.5) shows this is not a clean 2^k shift; it is exponent normalization computed as garbage.**
    - **Root-cause direction (investigate from here next)**: the FP20 exponent computation in `common/fp/FPCINT_mac/pip3_processing/FIM_pip3_processing.v`
      (line 48/58 `result_e_tmp = exp_max_i - zero_cnt + 1 + INT_DW + LOG2_TIN + scale_e + 1`).
      LOG2_TIN already tracks TIN correctly (T8=3/T16=4), but `zero_cnt` (leading-zero count, width `$clog2(TREE_O_DW)`) or `exp_max_i`
      seem to be miscomputed when TREE_O_DW shrinks with LOG2_TIN (T8 is 1 bit fewer than T16) → normalization-shift scrambling. **Next probe target: in pip3
      print `zero_cnt`/`exp_max_i`/`add_result_i`/`result_e_tmp`, and compare against 16×8 to find which value is off at T8.**
    - Note: this bug is unrelated to base_Tin per-op-ization (differential: my RTL is bit-identical to the pre-change original RTL at every tier; and the uniform tier is driven by the global define,
      equivalent to per-op TIN). **Also: this round did fix one real per-op bug** — `ops/conv/CONV_TOP.v` was missing the `.TIN(TIN)` connection to `Systolic_TOP`
      (the convint8 side passed it, conv missed it); the uniform tier masked it, and a mixed tier (Tin≠global) would blow up. The `.TIN(TIN)` has been added.
  - **Reproduce PASS**: `tb_soc_conv`, compile with `+define+TOUT_T16 +define+TIN_T16`; driver `-DTOUT=16 -DTIN=16`; run `+CONV`.
    **Reproduce FAIL**: same as above but with `+define+TIN_T8` (default Tout8) + driver `-DTOUT=8 -DTIN=8`.
  - **GUI/legal-tier impact**: the "legal tiers 8×8/..." in `gui/acc_nodes.py` **does not hold for the 8×8 tier of FP16 conv** (other tiers OK);
    until fixed, avoid base_Tin=8 for conv (i.e. avoid 8×8). The 8×8 of convint8 is fine (independent INT8 MAC).
- **Bit-width auto-tracks Tout**: FP16 operator external AXI = `MAX_DAT_DW(16)*Tout`; convint8 external AXI = `I8_DAT_DW(8)*Tout`
  (historically convint8 mistakenly used 16*Tout, wasting half the activation-read bandwidth; narrowed to 8*Tout on 2026-06-29, see §14).
- **"Accumulation" (accumulating multiple narrow AXI beats into one full group) depends on the `base_Tin/Tout` ratio, independent of the data type (FP16/INT8)**:
  one group = base_Tin elements; one narrow AXI beat holds Tout; so accumulate `base_Tin/Tout` beats to assemble one group (the `kk` loop of dat2buf,
  the `WRITE_FACTOR` of wt2buf). When Tin=Tout (e.g. 8×8), accumulate 1 beat = no accumulation; when Tin=2*Tout (e.g. 16×8), accumulate 2 beats.

---

## 1. General Timing Framework: Fixed-Latency Pipeline + shift_reg Alignment (the heart of conv-class operators)

All conv-class operators (FP16 Conv / INT8 Conv / Matrix s_CONV) share the same scheduling skeleton. **Understand it,
and you understand 70% of the timing.**

### 1.1 It's not stage-by-stage handshake, it's "fixed latency + control-signal delay alignment"

In the whole chain `FSM issues address → cache read → systolic array → accumulator`, **there is only one real handshake**:
FSM↔cache (`rd_feature_data_vld & rd_feature_data_rdy`, `fsm_dat.v`). After that **everything is fixed latency**,
no back-pressure. Data travels its latency, the control signal is delayed by shift_reg by **the same number of cycles**, and finally **lands at the accumulator on the same cycle**.

Two alignment latencies (`TOP_defines.vh`):
- `TOTAL_BUF_RD_LATENCY = BUF_ADDR_LATENCY+1 = 4` (cache-address pipeline 3 + SRAM read 1) — **hard-coded 4**
- `MAC_LATENCY = Add_Tree_Delay + DSP_Delay + Systolic_Delay`
  = `(log2_base_Tin+5) + 2 + (Tout/Tn)` = `9 + 2 + 2` = **13** (FP16 Conv)

### 1.2 Accumulation Boundary — the one to understand most, the one to fear changing most (verified against `Accumulation_Delay2clk.v` source)

How the partial sums of one output pixel are accumulated relies entirely on three signals:
```verilog
if(CHinKyKxWout_loop_end_i & dat_vld_i)  load_new_data<=1;   // whole round wraps up → clear for next pixel
else if(Wout_loop_end_i & dat_vld_i)     load_new_data<=0;   // enter accumulation
adder_in_0[j] = load_new_data ? 0 : tp_memory[addr];          // clear or fetch back old partial sum
tp_memory[addr] <= adder_out[j];                              // write back
Conv_out_dat_vld <= (dat_vld & CHinKyKx_max_now) delayed by 1 more cycle;    // emit only at wrap-up
```
**The reason it can be correct is entirely**: `CHinKyKx_max_now` ("the last partial product of this pixel has arrived") is delayed **exactly MAC_LATENCY cycles** in `Systolic_TOP.v` by
`generate_vld_shift #(.DEPTH(MAC_LATENCY))`, arriving at the accumulator on exactly the same cycle as the last
partial product emitted by the array. **Off by one cycle → clear/wrap-up fires at the wrong moment → partial sums are computed wrong, and silently (compiles, runs wrong, hard to find).**

### 1.3 Credit Back-Pressure (credit)

- `FSM_CREDIT_NUM = Tout+1 = 9` (at most 9 outputs in flight)
- `CACC_OUT_DEP = FSM_CREDIT_NUM + MAC_LATENCY + CACC_LATENCY = 9+13+2 = 24` (output FIFO depth)
- The FSM issues on credit; a credit is returned only when the output FIFO dequeues (`credit_vld`).
- **Both formulas contain Tout/MAC_LATENCY → they re-compute automatically when Tout changes** (good news).

### 1.4 Weight-Residency Shift Change

`wt_reg1[Tout]` loads one entry per cycle (`wt_cnt` 0→Tout-1, full in Tout cycles), promoted to `wt_reg2`; each column is fed
by a **depth=column-index** shift_reg with staggered timing. `Wout_loop_start` triggers the shift change. Note `wt_load_cnt[1:0]` is **hard-coded 2 bits**,
assuming the pipeline is exactly 2 stages (`Tout/Tn==2`).

### 1.5 Which Delays Auto-Track Tout, Which Will Silently Misalign

| Auto-tracks (safe 🟢) | Needs manual / will misalign (🟡🔴) |
|---|---|
| systolic-column shift_reg depth `Tout/Tn-n` | `wt_load_cnt[1:0]` hard-coded (overflows if `Tout/Tn>2`) 🟡 |
| `MAC_LATENCY` control shift_reg (uses define) | `TOTAL_BUF_RD_LATENCY` hard-coded 4 🟡 |
| `tp_memory[Tout]`, `addr[Tout-1:0]` | any shift_reg that writes `MAC_LATENCY`/13 as a **literal** 🔴 |
| `FSM_CREDIT_NUM`, `CACC_OUT_DEP` | (must confirm nobody hard-codes delay constants) |
| adder-tree depth `log2_base_Tin` | |

**Conclusion**: as long as `Tn=Tout/2` is maintained and all alignment shift_regs reference the define (not hard-coded 13), the timing alignment of FP16 Conv
**can keep up with Tout changes**.

---

## 2. FP16 Conv (`ops/conv/`) — the Master Template

Weight-resident systolic array, `Tout=8` rows × `Tn=4` columns, each PE computes a `base_Tin=16` inner product.

**Data flow**:
```
DRAM ─┬─[DMA_dat]→ DAT buf(256b) ─┐
      └─[DMA_wt] → WT buf(64b)   ─┤  fsm_dat/fsm_wt issue addresses (4-cycle delay)
                                   ↓
                          systolic array (MAC_LATENCY=13 cycles)
                                   ↓
                  accumulate (FP20, §1.2 boundary) → ReLU → FIFO (depth 24)
                                   ↓
                  ACTIVATION (optional BN/ResAdd) → wdma → DRAM
```
**FSM loop nesting** (`fsm_dat.v`, outer→inner): `chout → p (pixel stripe) → chin → ky → kx → pp`.
**Alignment**: see §1.1–1.4. This is the standard master template for all conv-class operators.

---

## 3. INT8 Conv (`04_CONV_INT8/`) — Mirror of the Master Template, Different Wrap-up

The skeleton is a **complete mirror** of FP16 Conv (the same load_new_data accumulation + MAC_LATENCY alignment); the differences are all in **wrap-up** and
**loop order**:

### 3.1 MAC-Latency Alignment
`INT8INT8_mac_top.v`: the integer core natively has `CORE_DELAY=6`, padded by `OUT_PAD=4` stages → `TOTAL_DELAY=10`,
**aligned with FP16's MAC_LATENCY** (the cycle count assumed by the control shift_reg). Changing Tout itself does not break alignment, but changing `base_Tin`
(which changes `Add_Tree_Delay`) makes this fixed pad mismatch.

### 3.2 requantize (combinational, 0 cycles)
`i8_requantize.v`: four steps all combinational — round bias → arithmetic right-shift 8 (`I8_REQ_SHIFT`) → ReLU gate → saturate to [-128,127].
Directly follows the accumulator's combinational output. `Accumulation_Delay2clk.v` added 1 register stage (project Bug3 fix: `tp_out_q`) to align vld.

### 3.3 ⚠️ `i8_out_pack` Two-Phase Buffer — the No. 1 Array-Configurability Roadblock
Two-phase FSM: **Phase-A** buffers the whole stripe of group0 (`buf0[0..N-1]`, N=min(Tout, remaining pixels));
**Phase-B** pairs each element of group1 with buf0, emitting 128b tightly-packed (16 INT8) beats.
**Hard constraint**: `i8_out_pack.v:17` hard-codes **`CHout_div_Tout==2`** (exactly 2 groups of 8 channels fill 16 bytes).
Coupled with the FSM moving `chout` **to the inner layer** (two adjacent groups are separated in time by one stripe, exactly buffered+paired by pack).
**Change Tout → pack never waits for the second group → deadlock.** This is the only point that needs a **logic rewrite** (not a define change) when changing Tout.

### 3.4 ResAdd Dual-Stream Alignment
`ResAdd_rdma.v` issues residual reads by `p(outer)→chout(middle)→intra-stripe burst(inner)`, using `conv_CHout_div_Tout_full`
(the **full** channel-group count, not halved); in `Activation_ResAdd_top.v`, `hs_fifo` (depth 32 = burst length) buffers, and `ResAdd_op`
computes only when s0(conv) and s1(residual) are vld on the same cycle (dual-stream vld/rdy handshake). Bugs A/B/C all occurred here and are now aligned.

### 3.5 Channel-Count Halving
`CONV_TOP.v`: `CHout_div_2Tout` (halved, for the wdma after pack) vs `CHout_div_Tout` (full, for the residual rdma).
Halved because pack produces 2× dense beats.

---

## 4. Matrix / s_CONV (`group/matrix/s_CONV/`) — the "Small" Systolic Array

An independent second systolic array, **with its own parameters, but bound tightly to the global Tout**:
- `s_Tin = Tout = 8`, `s_Tn = Tout/2 = 4` (`s_CONV_defines.vh`) — **note: s_Tin directly equals Tout**.
- `s_MAC_LATENCY = s_Add_Tree_Delay(s_log2_Tin+2=5) + s_DSP_Delay(1) + s_Systolic_Delay(Tout/s_Tn=2)` = **8 cycles**.
- Weight-cache budget `1<<16` (64KB, 512 deep), **different from the global `1<<20`**; data cache `1<<20` (8192 deep).

**Scheduling**: same as the §1 master template (load_new_data accumulation + `generate_vld_shift #(.DEPTH(s_MAC_LATENCY))` alignment).
**Trans vs FWtrans**: only swaps the CHin/CHout roles (loop bounds/addresses); **timing alignment is independent of the mode**.
**Normalization**: in F2W_mode, `s_Accumulation` at the end multiplies by `FP20_rsqrt`, adding ~3 cycles.
**Configurability**: because `s_Tin=Tout`, changing the global Tout simultaneously changes this small array; its own shift_reg depths derived from the `s_*` defines
will track, but the `s_MAC_LATENCY` chain (`s_Tn→s_Systolic_Delay→s_MAC_LATENCY`) is cascaded and must be kept consistent as a whole.

---

## 5. Matrix / Softmax · LayerNorm · CHpool (non-systolic, mutually exclusive at run time)

They share the rdma/wdma mux of `MATRIX_TOP.v` (one-hot, only one runs at any moment).

### 5.1 Softmax (`Softmax/`) — three **sequential** stages, coupled via register arrays
`stage1_start=stage0_done; stage2_start=stage1_done` (`SOFTMAX_TOP.v`) — **strictly sequential, not pipelined**.
- **S0 find max**: `Tout_Comparator_Argmax_FP16`, latency `COMP_DELAY1 = log2_Tout = 3` cycles; each pixel's max is stored into a register array (indexed by `w_cnt`).
- **S1 exp+sum**: `exp(x-max)` (~2 cycles) → `FP20_Tout_Acc` (`log2_Tout=3` cycles) → `FP20_recip_sqrt` (5 cycles). Total ~12 cycles.
- **S2 divide**: `Tout`-way parallel FP20 multiply (1 cycle) → FP20→FP16.
- Output FIFO depth `Softmax_delay=5`. Single-pixel end-to-end ~20 cycles.
- **Tout coupling**: the S0/S1 tree depths = `log2_Tout` (auto-tracks); `AXI_BURST_LEN_SOFTMAX=32` determines the S0 register-array size.

### 5.2 LayerNorm (`LN/`) — three **sequential** stages, coupled via mem2/mem3
- **S0**: load scale/bias into mem2/mem3.
- **S1**: `FP16_Tout_Acc` sum + `FP16_Square_Tout_Acc` sum-of-squares (each `log2_Tout` cycles) → variance → `FP20_recip_sqrt` (`LN_stage1_delay=Sqrt_delay+2=7` cycles); {mean, 1/√var} written into SRAM.
- **S2**: **second pass** re-reads the original token from DRAM, reads {mean, rstd} from SRAM, computes `(x-μ)·rstd·w+b`.
- Throughout uses `MAX_Matrix_FP_DW=20` (FP20) accumulation — **precision coupling; dropping to FP16 overflows**.

### 5.3 CHpool (`CH_Pool/`) — single-stage, reduce along channels
`CHpool_mean_acc`: the same load_new_data accumulation mechanism, accumulating along CHin (`CH_acc_max_now` boundary),
~3 cycles per element (add + multiply recip + convert). `AXI_BURST_LEN_CHPool = Tout` → output is packed by Tout positions.

---

## 6. Elementwise + Filter (`group/elem/`)

### 6.1 Elementwise (mandatory core) — pure handshake + credit, two depth-3 FIFOs decouple it
`rdma → FIFO(3) → dat2buf (8-way parallel FP16 add/sub/mul, each 1 register cycle) → FIFO(3) → wdma`.
`credit_vld = dat2wdma_vld & dat2wdma_rdy` (`ElementWise_CTRL_TOP.v`).
**Dual-operand alignment**: rdma reads A (cnt=0), B (cnt=1) in order; A's burst first enters the depth-32 FIFO to stage, and when B arrives
A's FIFO output is gate-released **on the same cycle** → each element's ALU gets A and B on the same cycle. **It's not the same beat, it's FIFO re-alignment.**

### 6.2 Filter (removable) — S0/S1/S2 have independent starts, can overlap, share the MCIF (priority mux)
The three stages have independent starts, **not strictly sequential** (can overlap), but share the MCIF for serialization; S1→S2 are coupled via an Acc25 buffer.
- **S0**: load the 1D convolution weights into BRAM (8×336b).
- **S1**: line_buf (264 deep) sliding window + **21-tap FP16 MAC** (`FP16FP16_MAC_21ACC_DELAY=log2(21)+1+1=6` cycles); dat_fsm/wt_fsm issue reads in lockstep. Outputs the convolution result + the squared value.
- **S2**: squared values are accumulated in groups of 25 into acc25_buf (512×20b) → cal_A reads 10 pattern thresholds → cal_B → compare produces the filtered index. cal_A/cal_B are **sequential** (B_start=A_done).
- **Strong coupling**: `CONV1D_Tin=21` hard-codes the MAC latency (shift_reg depth 6) and the weight-BRAM width 336;
  `LINE_BUF_LEN=264` is computed for `Tin=21, Tout=8` sliding window — ~~when Tout→16, 264 is not enough and it deadlocks~~【★resolved: ELEM_defines added a T16/T32→288 branch + `LB_SLOTS=ceil(LINE_BUF_LEN/TOUT)` rounding up, filter is bit-exact at all tiers】;
  acc25=512, `25×400`, and the 10 patterns are all hard-coded.

---

## 7. ★Array-Change (Tout/Tin) Total Coupling Table — the Battle Checklist for Future Rework

Sorted by danger level. 🟢=auto-tracks, 🟡=needs manual change (mechanical), 🔴=needs logic rewrite / may deadlock.

| # | Coupling point | File | Consequence after Tout 8→16 | Level |
|---|---|---|---|---|
| 1 | ~~**`i8_out_pack` hard-codes `CHout_div_Tout==2`**~~ **【resolved】** | `04_CONV_INT8/Activation/i8_out_pack.v` | ~~pack never waits for the second group → deadlock~~ → added a `grp_pair` multi-pair loop + INT8 narrow-AXI pass-through (drop pairing); convint8 is now bit-exact at all 8/16/32 tiers (§10.1, §14) | ~~🔴~~ ✅ |
| 2 | ~~**Filter `LINE_BUF_LEN=264` (computed for Tin=21/Tout=8)**~~ **【resolved】** | `group/elem` defines + `Filter_S1_buf.v` | ~~sliding window not enough → deadlock~~ → ELEM_defines added a T16/T32→288 branch + `LB_SLOTS` rounding up, filter is bit-exact at 16/32 | ~~🔴~~ ✅ |
| 3 | **any shift_reg that writes `MAC_LATENCY`/`13` as a literal** | to be audited (the master template uses the define; the mirror/small arrays need per-item confirmation) | control and data **silently misalign**, partial sums computed wrong | 🔴 |
| 4 | `wt_load_cnt[1:0]` hard-coded 2 bits (assumes `Tout/Tn==2`) | `*/MAC/Systolic_Control.v` | counter overflows when `Tout/Tn>2` | 🟡 |
| 5 | per-operator top-level SRAM-port bit-width literals such as `mem*_waddr[11:0]` | `*/CONV_BUF.v`, `s_CONV_BUF.v`, each TOP | cache depth changed, port doesn't match; change to `[`log2_*_DEPTH-1:0]` | 🟡 |
| 6 | `$clog2(1)=0 → [-1:0]` degeneration (when `*_BRAM_NUM=1`) | `wt_buf_ctrl.v` etc. | some tiers make the bank count 1 and hit the mine (INT8 already stepped on it, worked around with a mask) | 🟡 |
| 7 | `s_Tin=Tout` binding + `s_MAC_LATENCY` cascade | `s_CONV_defines.vh` | changing Tout also changes the small array; `s_Tn→s_Systolic_Delay→s_MAC_LATENCY` must be consistent as a whole | 🟡 |
| 8 | `TOTAL_BUF_RD_LATENCY` hard-coded 4 | `TOP_defines.vh:140` | changing Tout has no effect; but if SRAM read latency changes it misaligns | 🟡 |
| 9 | `T22NM` real SRAM-macro bank splitting hard-coded (2/4 banks, 2048 deep, `addr[11]` selects bank) | `*/CONV_BUF.v` tapeout branch | depth change requires recomputing the bank mapping; **simulation unaffected** (the behavioral center_buf tracks the define) | 🔴 (tapeout only) |
| 10 | systolic-column shift_reg depth `Tout/Tn-n`, `tp_memory[Tout]`, adder tree `log2_base_Tin`, `FSM_CREDIT_NUM`, `CACC_OUT_DEP` | each MAC/accumulator | **auto-recompute** | 🟢 |

### 7.1 Feasibility Summary of Tier Configurability

- **Cache size tracks Tout/Tin**: 🟢 formula-driven, automatic. Changing parallelism auto-scales the cache; this is free.
- **Changing Tout for FP16 Conv / Elementwise / Matrix (Softmax/LN/CHpool/s_CONV)**: 🟡 medium — pull the few nails #4/#5/#6/#7
  (mostly bit-width define-ization) + per-operator re-run verification. The timing-alignment mechanism itself is parameterized and can track.
  - ✅ **Resolved (2026-06-30): layernorm / mvmtrp / filter all PASS at global 16** (the old mismatch was a
    stale-build misjudgment; all operators bit-exact at all legal tiers, see the internal development records-3.3).
- **Changing Tout for INT8 Conv**: ✅ **done (originally marked 🔴, now resolved)** — `i8_out_pack` (#1) got the multi-pair loop + narrow-AXI pass-through,
  and convint8 is verified bit-exact at 8×8/16×8/16×16/32×16/32×32 (§14).
- **Changing Tout for Filter**: ✅ **done (originally marked 🔴, now resolved)** — `LINE_BUF_LEN` (#2) got the tier branch + `LB_SLOTS` rounding, and filter is bit-exact at 8/16/32.
- **Changing base_Tin**: 🟡🔴 — it entangles the adder-tree depth + the OUT_PAD mismatch of the INT8 MAC (§3.1), broader than changing Tout.
- **Real SRAM-macro tapeout mode**: 🔴 but **can be left untouched if only doing simulation-tier switching**.

### 7.2 Suggested Order of Progress (avoid changing everything at once)

1. **First verify the whole chain "still runs after tuning"**: pick **FP16 Conv** (no pack constraint, the cleanest), first factor the SRAM-capacity baseline
   into a single parameter (`BUF_KB`) + define-ize the SRAM-port bit-widths (#5), keep Tout unchanged, re-run PASS.
2. **Then try Tout 8↔16 on FP16 Conv**: pull #4/#5/#6, audit #3 (confirm no literal delays), re-run PASS per tier.
3. **Spread to Elementwise / Matrix** (mind the #7 cascade of s_CONV, and the FP20 precision of Softmax/LN).
4. **Finally tackle the pack rewrite of INT8 (#1) and the LINE_BUF of Filter (#2)**, plus base_Tin.

---

## Appendix: Key File Index

| Operator | Top level | Scheduling core | Accumulation/wrap-up | Own defines |
|---|---|---|---|---|
| FP16 Conv | `ops/conv/CONV_TOP.v` | `FSM/fsm_dat.v`, `MAC/Systolic_TOP.v` | `MAC/Accumulation_Delay2clk.v` | `TOP_defines.vh` |
| INT8 Conv | `04_CONV_INT8/CONV_TOP.v` | `FSM/fsm_dat.v`, `int8_mac/INT8INT8_mac_top.v` | `MAC/Accumulation_Delay2clk.v`, `Activation/i8_out_pack.v` | `CONV_INT8_defines.vh` |
| Matrix s_CONV | `group/matrix/s_CONV/s_CONV_TOP.v` | `MAC/s_Systolic_TOP.v` | `MAC/s_Accumulation_Delay2clk.v` | `s_CONV_defines.vh` |
| Softmax | `ops/softmax/SOFTMAX_TOP.v` | `Softmax_S0/S1/S2_top.v` | `FP20_Tout_Acc`, `FP20_recip_sqrt` | `TOP_defines.vh` (COMP_DELAY1 etc.) |
| LayerNorm | `ops/ln/LN_TOP.v` | `stage1/LN_dat_sum_and_square.v` | `stage1/LN_variance_calculation.v` | `TOP_defines.vh` (LN_stage1_delay) |
| CHpool | `ops/chpool/CHPOOL_TOP.v` | `CHpool_mean_acc.v` | `CHpool_mean_acc.v` | `TOP_defines.vh` |
| Elementwise | `ops/elem/ElementWise_CTRL_TOP.v` | `Elementwise_rdma/dat2buf.v` | `Elementwise_dat2buf.v` | `TOP_defines.vh` |
| Filter | `ops/filter/Filter_CTRL_TOP.v` | `Filter_S1_cal.v` (21-tap MAC) | `Filter_S2_Acc25.v` | `TOP_defines.vh` (CONV1D_*) |

---

## 8. ★Implementation Milestone: FP16 Conv Tout Configurable + Adaptive-Width Interconnect (2026-06-26)

Following the §7 battle checklist, "array size configurable" was actually landed and verified. This section records **how it was changed, what pits were hit, and the verification results**.

### 8.1 What Was Changed (three categories, none touching the operator-core compute logic)
1. **Tout compile-time tiering** (`TOP_defines.vh`): `Tout` is made overridable by `+define+TOUT_T4/T8/T16` (default 8);
   `MULTI_WT_BUF` is changed from the original `ifndef Tout4` to the equivalent `ifndef TOUT_T4`. Array/cache/MAC-latency were already `generate`+`$clog2`
   driven, so changing this one define makes them scale accordingly.
2. **Adaptive-width AXI converter** (new `axi_width_resizer.v`): as Tout grows → the operator's external M_AXI width = `AXI_DAT_WIDTH`
   = `MAX_DAT_DW*Tout*Tb` (Tout=8→128, Tout=16→256), while the SoC interconnect is fixed at 128 → without conversion it deadlocks.
   `axi_width_resizer #(.S_DW, .M_DW)` picks one of three: equal-width **pass-through** / S_DW>M_DW **downsize** (write splits into RATIO narrow beats,
   read reassembles) / S_DW<M_DW upsize (placeholder unimplemented, not used on this platform). It is **unconditionally instantiated** in the flattened top `aivado_acc_flat.v` (the former wrapper layer, now flattened in)
   (`S_DW=ACC_DW=AXI_DAT_WIDTH, M_DW=128`) — equal-width self-pass-through, wider self-downsize. **This is the core building block of the "dynamic interconnect".**
3. **Software-side data layout tracks Tout** (driver C + tb, **not the operator RTL**):
   - **Weight packing**: a weight logical word = `WT_DW*Tout` bits (Tout=8→32, Tout=16→64). The original code hard-stuffed it into one 32-bit word,
     so at Tout=16 lanes 8-15 overflowed and were lost → changed to writing `WT_WORDS=(WT_DW*Tout/32)` consecutive 32-bit words.
   - **Pixel byte stride**: `PIXEL = Tout*2` (= HW's `Pixel_Data_Bytes=AXI_DAT_WIDTH>>3`), Tout=16→32 bytes.
     The original hard-coded 16 → at Tout=16 the row/plane stride misaligned with the HW intra-burst stride.
   - The test case uses `CHout = Tout` (a whole group, avoiding the "channels don't fill a group" padding boundary).

### 8.2 Verification Results (`tb_soc_conv`, full SoC + baremetal-driver cooperation)
| Tier | Path | Result |
|---|---|---|
| **Tout=8** | resizer pass-through | ✅ PASS, 0 large error (zero regression) |
| **Tout=16** | resizer downsize (256→128) | ✅ PASS, 0 large error |
| Tout=4 | MULTI_WT_BUF-off degenerate path | ❌ Verilator internal error (`center_buf`'s `log2_DEPTH` is X under degenerate params) — **known-issue**, edge tier not passing |

### 8.3 Key Pits (for reproduction/continuation reference)
- **The root cause is not in the operator core**: at Tout=16 the compute is entirely correct (the accumulator emits the correct result); it gets stuck at ① the external bus width (→ resizer solves it)
  ② the software-side data layout (weight packing/pixel stride). Only layer-by-layer probing (done chain → wr_beats → accumulator output → converter unpacking
  → wt_reg2 dump) localized it to weight packing losing the high channels. **Passing lint ≠ running correctly; you must run the full SoC for real + prove it with probes.**
- **Test-script pit**: when running different tiers in parallel, the temporary runner used a same-named driver hex, overwriting each other → false regression (T8 reported 72 errors).
  Fix: hex/input names carry the tier (`run_conv_tier.sh` distinguishes by `$TIER`).
- **f-string escaping**: in `export_project.py`'s run_sim template, `find ... {}` must be written `{{}}` inside an f-string.

### 8.4 GUI Integration (done)
Added a global "Array Tout" dropdown to the toolbar (8/16); on export, passes `+define+TOUT_T16` per the selection (same mechanism as the sub-function trimming DISABLE_*,
injected in the verilator line of `_write_run_sim`). `gui/acc_app.py` `_export` reads the dropdown → `export(tout_tier=...)`.

### 8.5 This Is Step 1 of the "Dynamic Interconnect IP"
`axi_width_resizer` is a parameterized, adaptive-width sizer = the width-conversion part of Vivado AXI SmartConnect. **Next**:
- Step 2: `acc_axi_interconnect #(.N_MST, .MST_DW_LIST, .BUS_DW)` — automatically instantiate a resizer per operator master by its bit-width
  + connect to `axi_xbar_Nto1` for arbitration.
- Step 3: `gen_acc_top.py`/GUI compute `MST_DW_LIST` from each node's Tout to generate this interconnect → truly "mixed-tier operator plug-and-play".

### 8.6 New/Changed Files
- New: `src/operator/axi_width_resizer.v` (unified sizer; supersedes and deletes the transitional `axi_width_wide2narrow.v`).
- Changed: `TOP_defines.vh` (Tout overridable), `aivado_acc_flat.v` (flattened top, instantiates resizer; was `yokatta_acc_wrapper.v` at the time),
  `tb/tb_soc_conv/tb_soc_conv.v` (CR_TOUT tracks tier + weight packing + pixel stride),
  `sdk/baremetal/examples/acc_convres_driver_hs.c` (TOUT overridable + weight packing + PIXEL tracks Tout),
  `gui/acc_app.py`+`gui/export_project.py` (Tout-tier dropdown + export pass-through).

---

## 9. ★Dynamic AXI Interconnect (Vivado-SmartConnect-like, 2026-06-26)

The adaptive-width sizer of §8 is wrapped into a **dynamic AXI interconnect**: N operator masters (each with its own width) → each path automatically goes through
width conversion → unified-bus-width arbitration → DRAM. Goal = the GUI drags operators of different Tout tiers, and an adapted interconnect is auto-generated (like the
"width-adaptation + arbitration" of Vivado AXI SmartConnect). **All three steps implemented and verified in full SoC (Tout=8/16 both PASS, 0 large error).**

### 9.1 Three Modules (bottom-up)
1. **`axi_width_resizer.v`** (§8) — single-path width conversion: `#(.S_DW, .M_DW)`, equal-width pass-through / S>M downsize / S<M upsize (placeholder).
2. **`acc_axi_interconnect.v`** (new) — `#(.N_MST, .ID_WIDTH, .MST_DW, .BUS_DW)`: genvar instantiates a resizer per operator master
   (MST_DW→BUS_DW), then connects to `axi_xbar_Nto1` (BUS_DW) to arbitrate into a single M_AXI. Slave side is flattened,
   same style as `axi_xbar_Nto1` → directly replaceable.
3. **`gen_acc_top.py`** — the data interconnect changes from a bare `axi_xbar_Nto1` to generating an `acc_axi_interconnect`
   (`MST_DW=BUS_DW=M_AXI_DATA_WIDTH`). The GUI/CLI top-level generation uses it automatically.

### 9.2 Verification (`tb_soc_conv` full SoC)
- **Tout=8**: each operator 256? No — MST_DW=BUS_DW=128, resizer all pass-through → drop-in equivalent → PASS, 0 large error.
- **Tout=16**: MST_DW=BUS_DW=256 (pass-through inside the interconnect) → 256 out of the acc top → wrapper's resizer 256→128 → PASS.

### 9.3 Current Status vs Full "Mixed Tier"
- **Now**: `MST_DW` is a **single parameter** (all operators same Tout, same width). This is already the correct **structure** of a dynamic interconnect, and is verified
  as a drop-in for the existing xbar.
- **To support "each operator a different Tout" (true mixed tier)**: change `MST_DW` to a per-master parameter array (SV `parameter` array +
  generate per-path pick), and let each operator core support its own independent Tout define. The structure is ready; this is a parameterization extension, not a rewrite.

### 9.4 Known Redundancy (future optimization, not a bug)
At Tout=16 there are currently **two layers of resizer**: inside `acc_axi_interconnect` each path is MST_DW=BUS_DW=256 pass-through, then the wrapper does
256→128 downsize. Functionally correct (both verified), but one extra pass-through layer. **Optimization direction**: fix BUS_DW at 128, pull all resizing into
the interconnect (256→128 per path), and the acc top is 128 externally with no wrapper resizing. This requires changing the acc top's external M_AXI width +
wrapper + re-verification, **so this step was not done** (the current state is usable; changing the architecture requires full re-verification, not worth risking here).

### 9.5 GUI-Configurable Converter IP (like dragging IP in Vivado)
The GUI (`gui/acc_nodes.py`) added an **`AxiResizerNode`** (display name "AXI width converter axi_width_resizer"):
- Dragged out from the toolbar "Add Operator ▾" menu, with an input port (operator M_AXI / S_DW) + an output port (bus M_AXI / M_DW);
- Two dropdowns **configure the two-end widths** `S_DW` / `M_DW` (64/128/256/512), equal-width=pass-through, S>M=downsize, S<M=upsize;
- On export (`gui/acc_app.py` `_export`), summarize the resizer nodes on the canvas into the report (which S_DW→M_DW path, which mode).
- Corresponds to RTL = `axi_width_resizer`, already auto-instantiated per operator by `acc_axi_interconnect`; dragging this IP is used to
  **explicitly annotate/confirm** the conversion path (visualization + documentation); the actual RTL is generated by the interconnect.

### 9.6 New/Changed Files
- New: `src/operator/acc_axi_interconnect.v`, `src/operator/axi_width_resizer.v`.
- Changed: `src/operator/top/gen_acc_top.py` (generates the interconnect) + the regenerated flattened top `aivado_acc_flat.v` (was `acc_4op_top.v` at the time);
  `gui/acc_nodes.py` (AxiResizerNode) + `gui/acc_app.py` (register node + export summary).
- Reused: `axi_xbar_Nto1.v` (the original arbitration component).

---

## 10. ★Per-Operator Independent Tout (true mixed tier) + per-op external converter (2026-06-26)

This step lands all the "future work" listed in §9.3/§9.4: **all four operator cores parameterized to independent Tout**, the generator instantiating each operator
by its own tier + inserting an `axi_width_resizer` **outside** the operator, all uniformly received onto the SoC's 128-bit bus. This implemented what the user wanted:
"if an operator is 256, directly connect a 256→128 converter out from it in the GUI; each operator's array/buf size is configurable like Vivado,
then pick the converter of the right size by the final AXI width."

### 10.1 Operator-Core Parameterization (four cores, all zero-regression PASS)
Each operator core changes the original global `` `Tout `` define into a **module parameter** (default = `` `Tout ``, externally overridable), threaded through the hierarchy:
- **Conv** (`ops/conv/`, ~29 files): `conv_shell.v` adds `parameter CONV_TOUT = ` `Tout`, `CONV_TOP #(.TOUT(CONV_TOUT))`, each submodule `#(parameter TOUT=` `Tout)` + localparam.
- **Elem** (`group/elem/`, ~18 files): `ELEM_TOUT` → `ElementWise_TOP #(.TOUT(...))`.
- **Matrix** (`group/matrix/`, ~61 files): `MATRIX_TOUT` → `MATRIX_TOP #(.TOUT(...))`, including the whole s_CONV/LN/Softmax/CH_Pool subtree; Softmax's Argmax is parameterized via `.NUM/.log2_NUM`.
- **ConvInt8** (`04_CONV_INT8/`, 30 files): `CONVINT8_TOUT` → `CONV_TOP_i8 #(.TOUT(...))`.
  - ✅ **The original "restriction" is resolved** (2026-06-29, see §14): the two-phase pairing in `i8_out_pack.v`, originally hard-coding `CHout_div_Tout==2`,
    has been changed to a **`grp_pair` multi-pair loop** + **INT8 narrow-AXI pass-through afterwards (drop pairing, one group per cycle like FP16 with no pack)**.
    convint8 now supports Tout 8/16/32 (GUI node `tout_configurable=True`, dropdown 8/16/32), verified bit-exact at 8×8/16×8/16×16/32×16/32×32.
    All four cores are Tout-configurable.

**Verification (per-core full SoC zero regression, default Tout=8 = bit-identical to the original define)**:
Conv/Elem/Matrix each parameterized in their own worktree → merged → full SoC re-run (conv/softmax) 0 large error;
ConvInt8 ran `tb_soc_convint8` producing **INT8 CONV PASS (bit-exact)**.

### 10.2 Generator: per-op width + external resizer → unified bus (`gen_acc_top.py`)
The data path changes from "bare `axi_xbar_Nto1` / single-parameter `acc_axi_interconnect`" to **per-operator expansion**:
1. Each operator is instantiated by its own tier: `<Mod> #(.M_AXI_DATA_WIDTH(<op_dw>), .<OP>_TOUT(<t>))`,
   where `op_dw = 16*t` (Tout=8→128, Tout=16→256). **Only operators explicitly overridden per-op pass `<OP>_TOUT`**;
   un-overridden ones inherit the global define `` `Tout ``, and use width `` `AXI_DAT_WIDTH `` (→ bit-identical to the default/pure-global tier, zero regression).
2. Each operator **externally** connects to an `axi_width_resizer #(.S_DW(op_dw), .M_DW(bus width))`: equal-width pass-through / wider downsize.
   **The narrowing happens outside the operator; the operator's internal interface is not narrowed at all** (an explicit user requirement).
3. After each path is received onto the unified bus width, flatten into a single `axi_xbar_Nto1` (bus width) for arbitration → out to DRAM.
4. Auxiliary signals (awlock/cache/prot/qos/ar*) **bypass the resizer** and connect directly to the xbar (equivalent to the original `acc_axi_interconnect`).

The bus width = top-level parameter `M_AXI_DATA_WIDTH` (wrapper passes `ACC_DW = ` `AXI_DAT_WIDTH`); in the pure-global tier everything is equal-width,
in mixed tier the global is pressed to 8 (bus 128), and individual operators at 16 (256) are received to 128 via their own converter.

CLI: `gen_acc_top.py --keys conv,... --tout '{"conv":16}'`.

### 10.3 Verification Results (including mixed-tier **functional-level** end-to-end PASS)
- **Default all 8 (no override)**: `tb_soc_convres` full SoC (CPU→aivado_acc_flat flattened top→per-op resizer→128 xbar→DRAM)
  → **result small error** (within FP16 tolerance, 0 large error) = **zero regression PASS**. Each path's resizer S_DW==M_DW pass-through.
- **Global tier 16** (all operators 16, bus 256): `tb_soc_conv +TOUT_T16` → **result small error PASS**.
- **★Mixed tier conv=16 / others 8 / bus 128 (functional-level end-to-end PASS)**: run through with a per-op-aware tb
  (`gen_acc_top.py --tout '{"conv":16}'` generates the top + driver `-DTOUT=16 -DCONV_RES_MODE=0` + tb `+define+CONV_OP_T16`
  makes conv pack by 16 while the global define stays 8) → conv emits 256→external converter 256→128→128 xbar→DRAM,
  **driver reports DONE → result small error** (0 large error).

  **The 3 bugs localized and fixed on the way to a passing mixed tier (none in the operator compute core, all in the "operator→AXI" glue layer):**
  1. **MCIF write FIFO hard-coded 128** (`mcif/mcif_wr_1w.v`'s `wr_dat_fifo` + the packet width uses the global `` `AXI_DAT_WIDTH ``,
     not `M_AXI_DATA_WIDTH`) → conv@16's 256-bit output **can't be written into the MCIF**, not a single AW is issued.
     Fix: all MCIF internal widths track `M_AXI_DATA_WIDTH` (`AXI_MCIF_conv/elem/matrix.v` + `mcif_wr_1w.v`),
     the write-path width chain consistent up to 256. **This unlocked write initiation** (wideAW starts to appear).
  2. **The converter's W-FIFO jumps the gun** (an intermediate version put W into an 8-deep FIFO, fully decoupling AW/W) → W data pours into the FIFO earlier than AW,
     scrambling the MCIF's nonposted pairing FIFO (`cur_burst_len` read as 0 → **premature WLAST** → AW/WLAST mismatch
     → the done source `wr_rsp_complete` never asserts) → conv writes its 9 beats yet "never dones", and the driver waits forever.
     Fix: the `axi_width_resizer` downsize write path is changed back to **strict per-burst** (W is pinned to "the one currently-latched AW";
     no W is accepted before an AW is obtained; the wide W of one AW is fully split and emitted, B is received, before accepting the next) → the MCIF side has strict 1:1 AW/WLAST
     → done asserts normally. (On this platform there is single outstanding, so strict per-burst does not hurt throughput.)
  3. (prior) Tout=16 software-side weight packing/pixel stride (driver C + tb) — see §8.3, just derive from Tout.

  **Debugging key**: the layer-by-layer probe method localized it — CSB config OK → read (weight/feature) OK (narrowRbeats fully correct) →
  **write initiation** stuck (MCIF 128 bottleneck) → after the fix write initiation works, but **done does not assert** → probed to MCIF `noposted_data_ch` stuck at 0
  + a spurious WLAST at `cur_blen=0` → pinned it to the converter's W jumping the gun and scrambling nonposted pairing.
  **Comparison method**: global tier 16 (converter pass-through, PASS) vs mixed tier (converter downsize, hangs), comparing S-AW/WLAST/nonposted cycle-by-cycle,
  the two have the same AW moment, only the mixed tier has nonposted stuck at 0 + early WLAST, directly pointing at the converter's W timing.

### 10.4 Export + GUI Pass-through (`export_project.py` / `acc_app.py` / `acc_nodes.py`)
- The GUI operator nodes (Conv/Elem/Matrix/ConvInt8, `tout_configurable=True`) have an "Array Tout" dropdown (now **8/16/32**) + display that tier's external AXI width
  (FP16 operator = `16*Tout`; **convint8 = `8*Tout`**, since 2026-06-29, see §14.2). The original "locked at 8" restriction of ConvInt8 is resolved.
- `_op_options` collects each node's `tout` → `_export` extracts `op_tout={key:tout}` → `export(..., op_tout=)`.
- `export()`: **if any per-op override !=8 → the global tier is forced to normalize to 8** (bus 128, each operator received to 128 via a converter by its own tier,
  the resizer only downsizes, never upsizes), and the non-8 operators go through `--tout`; the pure-global-tier-16, no-override old usage is unaffected.
- CLI: `export_project.py --keys ... --tout-tier 8 --tout '{"conv":16}'`.

### 10.5 The §9.4 Redundancy Is Eliminated
The "two-layer resizer redundancy at Tout=16" mentioned in §9.4 is eliminated in per-op mixed mode: the global is pressed to 8 → the wrapper's outer resizer is 128→128
pass-through (zero overhead), and the narrowing is pulled into the operator-external per-op converter (256→128). The pure-global tier still retains the original wrapper-resizer path (compatibility).

### 10.6 New/Changed Files
- Changed: the four operator cores (`ops/conv/`, `group/elem/`, `group/matrix/`, `04_CONV_INT8/` each module + the corresponding `Yokatta_acc_*.v` shell) got Tout parameters.
- Changed: **`mcif/`** (`AXI_MCIF_conv/elem/matrix.v` + `mcif_wr_1w.v`) — the internal write/read FIFO + packet width changed from the global
  `` `AXI_DAT_WIDTH `` to track `M_AXI_DATA_WIDTH` (the key fix for mixed-tier write initiation, bug#1).
- Changed: **`axi_width_resizer.v`** downsize (g_down) write path = strict per-burst (W pinned to the current AW, bug#2 fix);
  the g_pass pass-through branch untouched (default/global-tier zero regression).
- Changed: `src/operator/top/gen_acc_top.py` (per-op width + external resizer + `--tout`) + the regenerated flattened top `aivado_acc_flat.v` (was `acc_4op_top.v` at the time).
- Changed: `gui/export_project.py` (`op_tout` pass-through + global-tier normalization + `--tout`/`--tout-tier`), `gui/acc_app.py` (`_export` extracts `op_tout`).
- Test: `tb/tb_soc_conv/tb_soc_conv.v` added `+define+CONV_OP_T16` (per-op aware: conv packs by 16, global define stays 8) + RSZ0_PROBE debug probe.
- Reused: `axi_xbar_Nto1.v` (`acc_axi_interconnect.v` is no longer instantiated by the generator, kept in reserve).

### 10.7 Three-Tier Full-SoC Verification Matrix (final)
| Tier | Bus width | conv resizer | Result |
|---|---|---|---|
| Default all 8 | 128 | g_pass pass-through | result small error (zero regression) ✅ |
| Global tier 16 | 256 | g_pass pass-through (wrapper g_down to 128) | result small error ✅ |
| Mixed tier conv=16/others 8 | 128 | **g_down 256→128** | result small error ✅ |

### 10.8 Up-size write paths need AW-only grant in the data xbar (2026-09-22)
The matrix above covers pass-through and down-size but never an **up-size write** (operator narrower than the bus),
and that case deadlocked: `axi_xbar_Nto1` grants a write only when AW **and** W are valid together (added 2026-08-06
against another deadlock), while the `g_up` branch of `axi_width_resizer` presents W only after its AW handshake.
Fix: `axi_xbar_Nto1` has a per-master `AW_ONLY_GRANT` mask; masters with that bit set are granted on AW alone.
Every flat top (hand-written `aivado_acc_flat.v` and the generated ones) sets it automatically, bit *k* =
"operator *k*'s width != bus width" (until 2026-12-10 it was "<"; the `g_down` branch also presents W only after
its AW handshake, so a down-size port hung — see the internal development records), and exposes it as two top-level parameters:

| Parameter | Default | Meaning |
|---|---|---|
| `XBAR_AW_ONLY_AUTO` | 1 | 1 = derive the mask from the widths; 0 = use `XBAR_AW_ONLY_MASK` |
| `XBAR_AW_ONLY_MASK` | 0 | explicit mask, bit *k* = master *k* |

Masters disabled with `DISABLE_*` always get 0. All six delivered bitstreams elaborate to an all-zero mask, so their
logic is unchanged; the INT8 conv full-SoC testbench (Tout 8 on a 128-bit bus) now passes bit-exact.

---

## 11. ★Per-Operator On-Chip Cache Independently Configurable (2026-06-26)

Extends "per-operator configurable" from array size (Tout) to **on-chip cache capacity**: each operator's data/weight SRAM size can be set independently like configuring a Vivado IP, defaulting to the original define value (zero regression). Each of the four operators is zero-regression PASS in full SoC simulation.

### 11.1 Each Operator's Cache (structurally different, classified as-is)
| Operator | Data cache | Weight cache | Verification tb |
|---|---|---|---|
| **Conv** | `CONV_DAT_BUF_LOG2BITS` (total capacity) + `CONV_DAT_BRAM_NUM` (count) | `CONV_WT_BUF_LOG2BITS` (count tracks Tout, not exposed) | convres ✅ |
| **ConvInt8** | `CONVINT8_DAT_BUF_LOG2BITS` + `_BRAM_NUM` | `CONVINT8_WT_BUF_LOG2BITS` | convint8 bit-exact ✅ |
| **Matrix** | `MATRIX_S_DAT_BUF_LOG2BITS` (s_CONV, default 1<<20) | `MATRIX_S_WT_BUF_LOG2BITS` (default **1<<16**, smaller than data) | mvm ✅ |
| **Elem** | **no private data cache** (AUX_BRAM is a shared component; Elem only exports a mode flag, does not instantiate it) | Filter weight BRAM `ELEM_FILTER_WT_MAX_NUM` (default 256) | filter ✅ |

The pattern: make the `(1<<N)` total-bit budget a `*_BUF_LOG2BITS` parameter; the Tout-linked BRAM count is derived from TOUT and not exposed; thread into BUF/DMA/FSM + SRAM `.DEPTH`; default = original define → zero regression.
Matrix pass-through chain: shell → MATRIX_TOP → s_CONV_CTRL_TOP → s_CONV_TOP (the agent threaded to ctrl, the MATRIX_TOP + shell two levels patched by hand).

### 11.2 Generator/Export/GUI Pass-through
- `gen_acc_top.py`: OP_LIBRARY adds `cache_params={GUI-key:RTL-param-name}` per operator; `--buf '{"conv":{"dat_buf_log2bits":21,...}}'`.
- Export: `export(...,op_buf=)` → `--buf`. GUI nodes declare `cache_spec`, and `cache_values()` collects only non-default items (zero regression).
- ★Export bug (fixed; the top was named `acc_<N>op_top.v` at the time, now flattened to `aivado_acc_flat.v`): after export generated the configured top into `interconnect/`, it then copied all of the source-tree `top/*.v` in →
  the same-named top in the source tree (possibly a mixed-tier one used in some sim run) would 【overwrite】 the just-generated configured top → the GUI-configured params didn't land in the exported project.
  Fix: the copy loop skips the top file produced by the generator (the regex at the time `^acc_\d+op_top.*\.v$`, after flattening corresponds to `aivado_acc_flat.v`).

## 13. ★Mixed-Tier Support in the Exported Project (2026-06-26, found and fixed while verifying the Prjall exported project)

After the GUI configured conv to Tout=16 and exported the project, `run_sim.sh conv/convres` were all wrong (the other 8 operators PASS). The core RTL is byte-for-byte = main, and the same RTL in main PASSes → the problem is in the **export tool + tb**, not the RTL. Three independent defects:

### 13.1 Defect ①: run_sim did not pass per-op Tout to the tb/driver (`export_project.py`)
The exported top is `Conv_acc #(.CONV_TOUT(16))` (hardware 16), but when `run_sim.sh` compiled the tb/driver it **did not pass the mixed-tier defines** →
the tb golden computed by Tout=8, the driver packed by 8 → hardware 16 vs software 8 → all wrong.
Fix (`_write_run_sim` collects `eff_tout`): when conv is configured 16 and global is 8, the conv/convres driver adds `-DTOUT=16`,
the tb compile adds `+define+CONV_OP_T16`, and the plain-conv trigger define is changed to `+CONV` (the original mistakenly used `+CONVRES`).
And **the build directory is distinguished by the tb define** (`build_vl_defineCONV_OP_T16` vs `build_vl`), otherwise switching functions picks up a stale binary.

### 13.2 Defect ②: AXI_MCIF_conv module-name conflict (MODDUP, `export_project.py`)
`MCIF_OP_HINT` made both conv and convint8 claim `mcif/AXI_MCIF_conv.v`, each copying a copy into `op_conv/mcif/`,
`op_convint8/mcif/`, with the **same module name**. On a clean rebuild verilator reports MODDUP, and it wrongly links INT8's `FPCINT_mac`
into FP16 conv → C++ `has no member` compile failure/wrong result. (Main has only one shared MCIF, no such problem;
the README's old assumption "conv and convint8 are mutually exclusive and don't coexist" — in reality a 4-operator export made them coexist.)
Fix (step 2d): when conv+convint8 coexist, rename that convint8 MCIF module to `AXI_MCIF_conv_i8` + synchronously change the convint8 shell instantiation.

### 13.3 Defect ③: tb_soc_convres lacks mixed-tier support (`tb/tb_soc_convres.v`)
Even with the defines passed correctly, convres was still all wrong. Root cause (comparing against the already-PASSing `tb_soc_conv`):
- **weight packing hard-stuffs 16 lane×4bit=64bit into one 32-bit word → lanes 8..15 truncated** (the main bug).
  Fix: `CR_WT_WORDS=((CR_WT_DW*CR_TOUT+31)/32)` (Tout=8→1, 16→2), place across 32-bit words by `wword[bitp>>5]`, write CR_WT_WORDS consecutive words.
- `CR_TOUT` hard-coded 8 → add a `` `ifdef CONV_OP_T16 `` branch; `CR_CHOUT=CR_TOUT` (was hard-coded 8).
- address stride `*16` hard-coded → `*(CR_TOUT*2)` (Tout=8→16 equivalent, 16→32).
All are bit-identical by default at Tout=8 (zero-regression re-test PASS). **Lesson: every tb of every operator needs its own mixed-tier support added; you can't assume changing the core is enough.**

### 13.4 Exported-Project Verification Matrix (after the three-defect fix)
| Function | Default-tier export | Mixed-tier conv@16 export |
|---|---|---|
| conv (plain) | ✅ | ✅ result small error |
| convres | ✅ (zero regression) | ✅ result small error |
| elementwise/filter/softmax/chpool/layernorm/mvm/mvmtrp | ✅ ×7 | ✅ ×7 (Tout=8 unaffected) |
| convint8 | ✅ 144/144 | ✅ 144/144 (clean build passes after the MCIF rename) |

---

## 14. ★INT8 conv Narrow-AXI Tightening + GUI Unified Width Converter + AXI IP Centralization (2026-06-29, commit ac1a0c7)

This round has three parts: ① INT8 conv external AXI `16*Tout`→`8*Tout` tightening (halves the activation-read bandwidth); ② GUI refactor (unified width
converter node + fully manual width tuning + convint8 narrow-AXI display + 32 tier + configurable BUS_DW); ③ RTL refactor (generic AXI IP
centralized into `common/axi/`, delete `axi_width_128to32.v` and replace with the unified `axi_width_resizer`). **All bit-exact verified + pushed to GitHub.**

### 14.1 INT8 conv External AXI 16*Tout→8*Tout (halves the activation-read bandwidth)
- **Root cause**: INT8 conv was derived from FP16 conv, and the external AXI **mistakenly used FP16's `MAX_DAT_DW(=16)`**; INT8 activations are only 8-bit,
  and should use `I8_DAT_DW(=8)`. Each module's AXI_DW = `8*Tout` (was `16*Tout`), so the activation DRAM-read bandwidth is halved.
- **★Key insight (easy to get wrong)**: activations are 8-bit (halved), but **an FP16 operator's weights are INT4 (4-bit); after switching to INT8 the weights instead double (4→8)**.
  Activation/weight AXI demand go in opposite directions — but in this round's actual implementation **the whole external M_AXI is uniformly `8*Tout` (`I8_AXI_DAT_WIDTH`), shared by activation/weight**
  (differing from this document's earlier speculation of "splitting into two AXI parameters").
- **Changes**:
  - the activation dat2buf already accumulates at `8*Tout` (ready-made, the `kk` loop by base_Tin/Tout);
  - the weight wt2buf's `MULTI_WT_BUF` branch was originally one row per beat with no accumulation; **added `dff_line` accumulation**
    (`WRITE_FACTOR = WT_BRAM_NUM*128/AXI_DW`, unified across three tiers);
  - the output `i8_out_pack` originally paired 2 groups to fill 16*Tout; narrowed, it now **passes through** (one group per cycle, like FP16 with no pack);
  - **CONV_BUF weight-SRAM port mem1 width** = `WT_BRAM_NUM*128` (the accumulated whole-group width);
  - MCIF/shell/each module AXI_DW = `8*Tout`.
- **Residual bug fix**: ACTIVATION_TOP's wdma channel-group count merged with `|` polluted the full value (`2|4=6`), changed to the full value `conv_CHout_div_Tout_full`.
- **Verification (all bit-exact)**: self-contained `tb_convint8` 5 array tiers (8×8/16×8/16×16/32×16/32×32), `tb_soc_convint8`,
  MNIST all-hardware pred correct, exported project 288/288.
- **Leftover (does not affect default tier/MNIST)**: at high tiers (Tout16/32) the external weight-SRAM port width is potentially inconsistent — the shell `conv_shell.v` mem7
  port is still = `AXI_DAT_WIDTH(16*Tout)`, while CONV_BUF mem1 is now = `WT_BRAM_NUM*128`; at Tout8 both = 128, consistent (hence default/MNIST OK).
  Currently all tbs have `model_sw=0` and don't go through the external SRAM-port data path, so function is unaffected. If a high tier really uses the external weight SRAM (model_sw=1) in future,
  the shell mem7 + gen_acc_top mem7 dw need to be changed to match CONV_BUF mem1. (INT8 activation-bandwidth tightening is complete.)

### 14.2 GUI Refactor (unified width converter + fully manual width + 32 tier + BUS_DW)
- **Unified width converter node**: the GUI originally had 5 mutually-different width converter nodes (per-op resizer / wrapper resizer /
  dma-wide / cpu-upsizer / 128to32), **all merged into a shared base class `_WidthResizerBase`** — "a width converter is just a width converter",
  corresponding to the same RTL `axi_width_resizer #(.S_DW,.M_DW)` (equal-width pass-through / S>M downsize / S<M upsize).
- **Fully-manual-width philosophy**: a width mismatch **does not auto-disconnect, only warns**, backstopped by the "🔧 Check AXI Params" compile-style check
  (the user tunes the width themselves like Vivado, and the tool only checks at the end).
- **convint8 node externally displays `8*Tout`** (no longer 16*Tout); the Tout dropdown adds the **32 tier (8/16/32)** + a **base_Tin dropdown (8/16/32)**;
  a **width badge annotation** is added beside the port (without changing the port name — NodeGraphQt uses the port name as the connection dictionary key, and renaming causes KeyError).
- **Configurable BUS_DW**: the data crossbar's `data_dw` + the resizer's `M_DW` are manually tunable, the whole chain
  `gen_acc_top --bus-dw` + wrapper + export tracks it.

### 14.3 RTL Refactor: Generic AXI IP Centralized into `common/axi/`
- The generic AXI interconnect IP is all centralized into **`src/operator/common/axi/`**:
  `axi_width_resizer.v` / `acc_axi_interconnect.v` / `axi_xbar_Nto1.v` (N→1 data arbitration) / `axi_lite_xbar_1toN.v` (1→N control distribution).
- **Delete `axi_width_128to32.v`**, replace with `axi_width_resizer #(.S_DW(128),.M_DW(32),.FORCE_ID_HI(1))`
  (`FORCE_ID_HI` replicates the ID-routing behavior of the original 128to32). That is, **128→32 is just a special case of the resizer** (BUS_DW→32).
- Wherever earlier docs/sections mentioned `axi_width_128to32`, it now = `axi_width_resizer` (the S_DW=128/M_DW=32 special case).
  Wherever the 【source path】 of `axi_width_resizer.v` / `acc_axi_interconnect.v` / `axi_xbar_Nto1.v` is mentioned, it is now under `common/axi/`
  (the old paths written in earlier sections such as `src/operator/axi_width_resizer.v` have been migrated here).

---

*Generated 2026-06-25, §8/§9/§10 (per-operator independent Tout convergence + mixed-tier functional-level PASS) added 2026-06-26,
§11 (per-operator cache configurable)/§12 (mixed-tier latent regression bug chain)/§13 (exported-project mixed-tier support) added 2026-06-26,
§14 (INT8 narrow-AXI tightening + GUI unified converter + AXI IP centralized into common/axi) added 2026-06-29.
This document is the basis for the array-configurable + dynamic-interconnect + cache-configurable + exportable-verification rework; when reworking, cross-check point by point and re-run verification per operator,
and 【re-testing must run the mixed tier, not only the default/global tier; every tb needs its own mixed-tier support added】 (latent regressions only expose in the mixed tier).*
