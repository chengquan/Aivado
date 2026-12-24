# Verification Flow and Golden Data Generation

> This document explains: how operators are verified, how the golden (software reference) is generated, which .c files to use, and the pass/fail rules.
> Read it together with the internal development records §3 (reproduction commands).

---

## 0. In One Sentence

Every operator is verified with **full-SoC co-simulation**: the tb uses `$random` to fabricate inputs and writes them into DRAM → the hardware computes (the CPU runs the baremetal driver to configure the CSR and launch the accelerator) → **the tb independently computes a golden once using SystemVerilog `real`/integer arithmetic according to the operator's mathematical definition** → it reads back the hardware output and compares element by element. The golden is a **pure software reference that does not pass through any RTL under test**, so it can genuinely check whether the hardware is correct.

---

## 1. Two Verification Schemes (the difference = where the golden is computed)

| Scheme | .c file | Where the golden is computed | Status |
|---|---|---|---|
| **Handshake version** | `acc_<op>_driver_hs.c` | in the tb (.v) | ★current (fast) |
| Self-check version | `acc_<op>_verify.c` | the driver computes it itself on the CPU | early scheme, now superseded |

- **Handshake version**: the baremetal driver **only configures the CSR + launches the hardware + reports DONE; it does not compute the golden**. The tb is responsible for fabricating inputs, computing the golden, and comparing. The two synchronize via a **mailbox handshake**. This is the path all verification takes now.
- **Self-check version**: the driver computes the golden itself on the CPU (biRISC-V) using software floating point and then compares — slow (thousands of software-float MACs), kept only for reference.

### Full .c list (`sdk/baremetal/examples/`)
| Operator | Handshake driver | Self-check |
|---|---|---|
| conv | (reuses) `acc_convres_driver_hs.c` + `-DCONV_RES_MODE=0` | `acc_convres_verify.c` |
| convres | `acc_convres_driver_hs.c` | `acc_convres_verify.c` |
| elementwise | `acc_elementwise_driver_hs.c` | `acc_elementwise_verify.c` |
| filter | `acc_filter_driver_hs.c` | `acc_filter_verify.c` |
| softmax | `acc_softmax_driver_hs.c` | `acc_softmax_verify.c` |
| chpool | `acc_chpool_driver_hs.c` | `acc_chpool_verify.c` |
| layernorm | `acc_layernorm_driver_hs.c` | `acc_layernorm_verify.c` |
| mvm | `acc_mvm_driver_hs.c` | `acc_mvm_verify.c` |
| mvmtrp | `acc_mvmtrp_driver_hs.c` | `acc_mvmtrp_verify.c` |
| convint8 | `acc_convint8_driver_hs.c` (self-contained tb computes the golden, integer) | — |

(The CFG version `acc_basic_driver_hs.c` + `tb_soc_basic` was deleted along with the CFG hardware when it was removed; the old non-handshake `acc_softmax_driver.c` and the orphaned standalone tests (acc_chpool_test/acc_yokatta_test, etc.) were all cleaned up on 2026-07-08.)

---

## 1.5 ⚠️⚠️ Top pitfall: when changing the Tout / base_Tin tier, RTL · driver · tb must all be configured consistently at the same time

> **This is the pitfall we've stepped in the most times, so it gets its own section.** Symptom: a pile of `large error` / `mismatch` shows up, and it **looks like the RTL is computing wrong**,
> but the real cause is that **the parallelism tier of some part of the verification scaffolding wasn't kept in sync**, so the golden and the hardware are fed data in inconsistent layouts.
> During diagnosis it is extremely easy to misjudge this as a "hardware bug / this tier isn't supported". **A single unconfigured spot = everything wrong.**

Parallelism has two macros: `Tout` (output parallelism, `TOUT_T8/16/32`) and `base_Tin` (input parallelism, `TIN_T8/16/32`).
To change either tier, **the following three places must all be changed to the same value together — none can be omitted**:

| # | Component | Example of how to set base_Tin=8 | Consequence of missing it |
|---|---|---|---|
| 1 | **RTL** (when compiling the tb binary) | `+define+TIN_T8` (`build.sh` uses `TIN_DW=8`) | array dimensions wrong |
| 2 | **baremetal driver** (when compiling the .c) | `-DTIN=8` (must = RTL; the driver defaults to `#define TIN 16`) | CSR/weight reshuffling computed as 16 |
| 3 | **tb golden/weight generation** (localparam in the .v) | in the tb, `CR_TIN`/`CI_TIN` must follow the `TIN_T*` macro | golden laid out as 16 |

Tout is analogous: ① `+define+TOUT_T16` ② driver `-DTOUT=16` ③ tb `CR_TOUT`/`CI_TOUT` follow `TOUT_T16`.

### Why all three sides must be configured (the principle)
- The driver and tb **reshuffle the weights into 6 dimensions `[cog][cig][ky][kx][tout][tio]`** and write them into DRAM; the layout order is decided by the `base_Tin/Tout`
  ratio (the accumulation ratio). ratio=2 (e.g. 16×8) and ratio=1 (e.g. 8×8) have **completely different byte layouts** (the cig/tio nesting swaps).
- The hardware reads this weight block according to the `base_Tin` it was compiled with. **If the three sides' ratios disagree → the weight layout the hardware reads ≠ the layout the golden assumes → everything wrong.**
- The CSR register values (e.g. `CHin_PAD_TIN`) are actually identical in some tiers, so you **cannot judge "everything's fine" from "the CSR is the same"** — the pitfall is in the layout.

### History of pain (2026-06, during the base_Tin per-op work, this actually happened)
Diagnosing "8×8 computes wrong" took several rounds, and **every round we dug in it was scaffolding misconfiguration, not the RTL**:
1. The RTL was compiled with `+define+TIN_T8`, but the driver missed `-DTIN=8` → the driver reshuffled the weights as 16 → 72 errors;
2. After adding the driver `-DTIN=8`, the **tb's `CR_TIN` (convres) / `CI_TIN` (convint8) was hardcoded to 16** → golden laid out as 16 → still wrong;
3. After changing the tb's `CR_TIN`/`CI_TIN` to follow the `TIN_T*` macro, **the three sides finally agreed → `INT8 CONV PASS (bit-exact)`**.

> **Lesson**: we once misjudged based on "the original RTL is also wrong at the same tier" as "8×8 is a pre-existing defect / unsupported" — wrong. The original RTL was also wrong only because
> **it used the same misconfigured driver/tb**. Once all three sides were configured consistently, 8×8 worked perfectly. **Stop convicting the RTL based on a "misconfigured environment".**

### Pitfalls in `tb_soc_convint8/build_run_convint8.sh` — **both fixed 2026-09-25**, kept here as history
- ~~The BIN path only concatenates `_v$TOUT_DW` and misses `_ti$TIN_DW`~~ → **fixed**: the path is now
  `build_vl$DW_SUF$TOUT_SUF$TIN_SUF$WTECC_SUF`, so `TIN_DW` is addressable at all (before the fix that
  knob was effectively unusable — it looked for a directory `build.sh` never wrote).
- ~~The driver compilation misses `-DTIN`~~ → **fixed**: the runner now passes `-DTIN=$TIN_DW`, and the
  driver's `TIN` became `#ifndef`-guarded so the define actually takes effect (it used to be hardcoded 16,
  which also made `-DTOUT=32` express an **illegal** array config, since `Tout <= Tin` requires `Tin >= 32`).
- Still true, and worth remembering: use an **absolute path** for the hex (a relative path gets concatenated
  wrong under the tb cwd, `$readmem file not found` → silently hangs waiting for input).
- ★New constraint discovered while fixing these (the internal development records): a tier is only legal when
  **`DRAM_DW >= 4*Tout`** (INT8) / **`>= 8*Tout`** (FP16), because one burst is `AXI_BURST_LEN(128)` beats
  and AXI's ARLEN is 8 bits (256 beats max). `build.sh` now refuses illegal combinations before compiling.
  Measured: `DRAM_DW=64 TOUT_DW=16` and `DRAM_DW=256 TOUT_DW=32 TIN_DW=32` both `PASS (bit-exact)`.

## 1.6 ⚠️⚠️ Second pitfall: don't hand-roll the verilator command — **use `build.sh`**, otherwise you miss compile macros (2026-06-30, hard lesson)

> **The symptom is invariably "the simulation hangs"**: after the driver prints up to `input ready (loaded by tb)` it **never emits `done`**,
> and the CPU utilization is either maxed (spinning to MAX_CYCLES) or 0 (dead-waiting on a hardware flag). It looks like the RTL is stuck / this tier isn't supported,
> **but it's all because a `+define` was missing when hand-rolling the verilator command instead of using `build.sh`**. The source is fine from start to finish.

This full verification round stepped in **three** missing-macro pitfalls, all with the same root cause — **the macros that `build.sh` carries were dropped when hand-rolling**:

| Missing macro | Consequence | How it was found |
|---|---|---|
| **`+define+ACC_TOP_5OP`** | The flattened top level `aivado_acc_flat` degrades from the 5-operator version to the 4-operator version → **the accelerator has no Pool module at all**! The pool driver's CSR writes go into the void → dead wait. The binary is ~120KB smaller than normal (one fewer operator, its MACs DCE'd away) | Comparing `build_vl_sw/*__verFiles.dat` revealed the agent's build had this macro and mine didn't |
| **`+POOL` / `+CONVINT8` / `+FILTER` / `+MVM` …** (runtime plusarg) | Each tb's co-simulation block is gated on `if ($test$plusargs("<OP>"))`, with **no default**. Not passing it → the tb doesn't feed data → the driver waits forever | Comparing the run logs of "hang" vs "PASS": the hung one lacks the generating lines before `[xx-tb] input ready` |
| Using the **heavyweight full-SoC tb** to run convint8 high tiers (32×16/32×32) | The biRISC-V + full-peripheral `tb_soc_convint8` is so slow at large tiers it looks hung (20 minutes with no output) | The docs long stated that convint8 goes through the **self-contained `tb_convint8`** (directly instantiates `ConvInt8_acc`+`dram128`, no CPU, seconds), and running that gives bit-exact immediately |

> **Iron rules**:
> 1. **If you can use `build.sh`, use `build.sh`** (it already carries `+define+SIM_SELFTEST +define+ACC_TOP_5OP` + the DRAM tier).
>    If you must hand-roll, first `grep verilator tb/<tb>/build.sh` and copy its `+define` flags verbatim, every single one.
> 2. **When running, pass the per-operator `+<OP>` plusarg** (`+POOL`/`+CONVINT8`/`+FILTER`/`+MVM`/`+MVMTRP`/`+ELEMENTWISE`/`+LAYERNORM`/`+CHPOOL`/`+SOFTMAX`).
> 3. **For convint8 verification use the self-contained `tb_convint8`**; don't use `tb_soc_convint8` to run large tiers.
> 4. **A hang ≠ an RTL bug**: first suspect a missing macro / missing plusarg / wrong tb choice, **don't convict the RTL based on a "hung environment"** (same as §1.5).

### Extra pitfall for pool switching Tout independently (2026-06-30)
pool uses an **independent `POOL_*` namespace**, and its tier-switching macro is **pool's private `POOL_T{8,16,32}`**, which **must not reuse the global `TOUT_T*`**
(the latter would change the whole SoC's `` `Tout `` → bus width/array scale all change). But just changing `POOL_Tout` is not enough:
in the flattened top level `aivado_acc_flat`, pool's external AXI port was **originally hardwired to the global `` `AXI_DAT_WIDTH ``**; it must be changed to pool's private `` `POOL_AXI_DAT_WIDTH ``,
letting the per-op `axi_width_resizer` automatically up-/down-sample (Tout8→64bit takes the `g_up` up-sampling path, Tout32→256bit takes the `g_down` down-sampling path,
Tout16→128bit passes through). Once fixed, pool is **bit-exact at 8/16/32**.
(Note: the "up-size not implemented" at the top of `axi_width_resizer.v` is a **stale comment**; the `g_up` branch was actually implemented long ago, used to connect the RISC-V 32-bit core to a wide DRAM.)

---

## 2. Handshake Mechanism (how the driver ↔ tb synchronize)

The mailbox = a few fixed addresses in DRAM that the driver writes and the tb reads (and vice versa):
```c
#define HS_INPUT_READY  0x80FFFF00u   // the tb writes MAGIC after filling the inputs, the driver waits for it
#define HS_DONE         0x80FFFF04u   // the driver writes MAGIC after the hardware run, the tb waits for it and then compares
#define HS_MAGIC        0xCAFEF00Du
```
**Timing**:
1. tb: `$random` fabricates inputs → backdoor-writes them into DRAM → writes `HS_INPUT_READY=MAGIC`.
2. driver: polls until `HS_INPUT_READY==MAGIC` → configures the CSR registers → asserts start → waits for hardware done → writes `HS_DONE=MAGIC`.
3. tb: waits until `HS_DONE==MAGIC` → computes the golden + reads back the hardware output and compares → prints PASS/FAIL.

---

## 3. How the Golden Is Generated (the core, using mvm as the example)

The code is in the `MVM_COSIM` block of `tb/tb_soc_mvm/tb_soc_mvm.v`. Three steps:

### ① Fabricate random inputs, quantize them, and backdoor-write DRAM
```verilog
// weights W[ci][co]=($random%128)/128 ; feature=($random%128)/256
wv = real'($random()%128)/real'(1<<7);     // real number
h  = sm_real_to_fp16(wv);                  // quantize to FP16
mv_put16(mv_wt_addr(ci,co), h);            // backdoor write to DRAM (the hardware reads it later)
mv_W[ci][co] = sm_fp16_to_real(h);         // ★the tb keeps its own "quantized-back true value"
```
**★Key trick**: what the tb stores is `sm_fp16_to_real(sm_real_to_fp16(original value))` — i.e. "the real number after quantizing to FP16 and restoring".
This way the inputs the tb uses to compute the golden and the FP16 inputs the hardware reads are **bit-for-bit the same copy**, ruling out false errors caused by "input quantization"
and only checking whether the hardware **computation** is correct.

### ② After the hardware finishes, compute the golden with SV reals per the mathematical definition
```verilog
// golden out[wo][co] = Σ_chin feat[wo][chin] * W[chin][co]
mv_acc = 0;
for(int ci=0; ci<MV_TOKEN; ci++)
    mv_acc = mv_acc + mv_xs[ci]*mv_W[ci][co];   // real-number accumulation (pure software, does not touch the RTL under test)
mv_sw = sm_fp16_to_real(sm_real_to_fp16(mv_acc)); // the result is also quantized back to FP16 (same format as the hardware output)
```

### ③ Read back the hardware output and compare the relative error
```verilog
mv_hw  = sm_fp16_to_real(mv_get16(mv_out_addr(wo,co)));  // backdoor read of the output written by the hardware
mv_diff= mv_hw - mv_sw;
mv_rel = mv_diff/(mv_sw + 0.000001);
// ★Verdict: relative error |rel|>0.01 and absolute error |diff|>0.01 → large error (FAIL)
if((mv_rel>0.01||mv_rel<-0.01) && (mv_diff>0.01||mv_diff<-0.01))
    $display("large error! ... relative_error=%f", mv_rel);
else
    $display("small error! ...");   // within tolerance = FP16 rounding, normal
// all small → prints "result small error" = PASS; any large → "result mismatch"
```
**Pass/fail rule**: it only counts as a large error when **both `|relative error|>0.01` and `|absolute error|>0.01`** (avoiding misjudging values near 0 due to a small absolute difference).
All small = PASS.

### Quantization functions
`sm_real_to_fp16` / `sm_fp16_to_real` (each matrix-family tb carries its own, e.g. `tb_soc_mvm.v` around line 740):
convert between SV `real` (double precision) ↔ FP16 (16-bit), software implementations that emulate hardware FP16's rounding/flush-to-zero.

---

## 4. Golden Formulas for Each Operator (all computed with reals/integers inside each tb.v)

| Operator | golden mathematical definition | Comparison |
|---|---|---|
| **mvm** | `out = Σ feat·W` (matrix multiply) | FP16 tolerance |
| **mvmtrp** | `out = (Σ feat·Wᵀ) / √WIDTH_IN` (transpose + 1/√d normalization, d = the real reduction length) | FP16 tolerance |
| **softmax** | `out = exp(x−max) / Σexp` | FP16 tolerance |
| **layernorm** | `out = (x−μ)/√(var+ε)·γ + β` (μ/var reduce along the channel) | FP16 tolerance |
| **chpool** | `out = Σx / N` (mean along the channel) | FP16 tolerance |
| **conv / convres** | 2D convolution (+ optional ResAdd residual) | FP16 tolerance |
| **elementwise** | element-wise two-operand operation | FP16 tolerance |
| **filter** | 167-tap 1D convolution + square/compare screening | FP16 tolerance |
| **convint8** | INT8×INT8→INT32 accumulate → requantize (arithmetic right shift + saturate + ReLU) → INT8 | **integer bit-exact** |

### convint8 is special: integer, bit-level exact
convint8 is a pure integer path; the golden is computed with integers inside the self-contained tb (`tb_soc_convint8.v`), and its `ci_requant()` function is **bit-level identical** to the hardware
`i8_requantize.v`. The comparison uses `===` (full equality), not floating-point tolerance → it outputs `INT8 CONV PASS (bit-exact)`.

---

## 4.5 Array Size Tout=8 vs 16: What Differs During Verification

**Tout is not just changing a number** — it changes **the physical layout of data in DRAM**, so both the tb and the driver must "follow the tier",
and the two must agree, otherwise one lays out as 8 while the other reads as 16 → all addresses wrong → false FAIL. There are 4 differences:

### ① Compile macros must be given in pairs (tb and driver must be at the same tier)
| Tier | tb compile adds | driver compile adds | Meaning |
|---|---|---|---|
| **Global 8** (default) | (nothing) | (nothing, default 8) | all cores Tout=8, bus 128 |
| **Global 16** | `+define+TOUT_T16` | `-DTOUT=16` | all cores Tout=16, bus 256 |
| **Mixed tier** (e.g. matrix=16) | `+define+MATRIX_OP_T16` (per-op) | `-DTOUT=16` | only that operator 16, global tier=8, bus 128 + resizer |

> ★**Pairing** is an iron rule: if the tb adds `TOUT_T16` but the driver doesn't add `-DTOUT=16` (or vice versa) → one is 16 and one is 8 →
> the data layouts don't match → everything wrong. The earlier exported g16 self-test that missed the driver `-DTOUT=16` was exactly this pitfall (fixed, see
> the internal development records).

### ② Pixel stride (PIXEL_DATA_BYTES) changes with Tout
Each "pixel slot" in DRAM holds Tout lanes (each lane one FP16 = 2 bytes):
```c
#define PIXEL_DATA_BYTES (TOUT*2)   // Tout=8→16 bytes; Tout=16→32 bytes
```
On the tb side the counterpart is `*_PIXEL_BYTES = *_TOUT*FP_DW/8`. **The same sample is at a different DRAM address for 8 vs 16** —
so the tb's address functions for writing inputs and reading outputs (`*_feat_addr`/`*_out_addr`) all use `(s/TOUT)*PIXEL_BYTES + (s%TOUT)*2`,
and once TOUT changes all the addresses change.

### ③ Channel count padded up to a multiple of Tout
```c
#define CHOUT (((WIDTH_OUT + TOUT-1)/TOUT)*TOUT)   // round up to a multiple of TOUT
```
When Tout=8 it's padded to a multiple of 8, when Tout=16 to a multiple of 16. The padded channels are **zero-filled** (they don't participate in real computation).
> ★A bug hid here: mvmtrp's golden normalization mistakenly used the padded `CHIN` (16) instead of the real reduction length `WIDTH_IN` (8)
> → off by √2 when Tout=16 (fixed in `356c9f3`). **Padded channels only occupy addresses; they must not change the effective length of the normalization/sum.**

### ④ Some operators have Tout-specific geometric reshuffling (must be verified separately)
- **filter**: line-buffer length `CONV1D_LINE_BUF_LEN` 8→264 / 16→288; the split-table out_step must be a multiple of Tout
  (`c539716`/`521b853`).
- **convint8**: the old constraint that "`i8_out_pack` needs `CHout=2×TOUT` to fill a tight pack" has been lifted (2026-06-29 INT8 narrow-AXI
  tightening: `i8_out_pack` changed to a `grp_pair` multi-pair loop + a pass-through de-pairing after the narrow AXI). convint8 now supports **Tout 8/16/32**,
  verified 8×8 / 16×8 / 16×16 / 32×16 / 32×32 all bit-exact; external AXI = `8*Tout` (narrow; FP16 operators are `16*Tout`).
- So verifying the 16 tier is not as simple as "run the 8 one again with a macro changed"; each operator's 16 tier was verified independently.

### The golden itself is independent of Tout
**Note**: the golden's **mathematical formula** (Σ feat·W, etc.) is independent of Tout — Tout only affects **parallelism and data placement**, not
"what the correct result is". So the 8 and 16 goldens are computed with the same set of formulas; only the **address layout** of the input/output changes with Tout.
(That mvmtrp bug is an exception: the normalization length was polluted by the Tout padding; that was a bug, not the design.)

### Verification matrix (every operator runs these tiers)
| | Global 8 | Global 16 | Mixed tier |
|---|---|---|---|
| what changes | baseline | tb+`TOUT_T16` / driver+`-DTOUT=16` | tb+`<OP>_OP_T16` / driver+`-DTOUT=16` |
| what to verify | zero regression (must be bit-for-bit identical to before) | the 16 tier computes correctly | correct computation on the resizer down-sampling path |

### All-operators-all-tiers verified status (2026-06-30, 10 operators × all legal tiers, all bit-exact PASS)
| Operator | Type | Verified tiers | Notes |
|---|---|---|---|
| conv | FP16 | 8×8 / 16×8 / 16×16 / 32×16 / 32×32 | base_Tin per-op, accumulation ratio 1/2 |
| convint8 | INT8 | 8×8 / 16×8 / 16×16 / 32×16 / 32×32 | high tiers use the self-contained `tb_convint8` (seconds), low tiers the SoC tb |
| mvm / mvmtrp | FP16 | Tout 8 / 16 / 32 | Tin=Tout locked; mvm Tout32 requires adding a `TOUT_T32` branch to the tb |
| filter | FP16 | Tout 8 / 16 / 32 | Tout tiers only |
| elementwise / layernorm / chpool | FP16 | Tout 8 / 16 / 32 | **no Tin concept** (element-wise/channel-wise, no reduction edge); Tout32 requires adding the tb `TOUT_T32` |
| softmax | FP16 | Tout 8 / 16 / 32 | Tout32 requires adding the tb `TOUT_T32` |
| pool | INT8 | Tout 8 / 16 / 32 | pool's private `POOL_T*` macro + the flattened top level `aivado_acc_flat` switched to `` `POOL_AXI_DAT_WIDTH `` (see §1.6) |

> **The three "no Tin" operators (elem/layernorm/chpool)**: they only have Tout, no second parallelism dimension (they don't do cross-input-channel MAC reduction),
> so only the Tout tier is verified. **The operators with Tin**: conv/convint8 (independently configurable, can be = N×Tout), mvm/mvmtrp (Tin=Tout locked).

---

## 4.6 DRAM Data Width DRAM_DW=32/64/128/256: What Differs During Verification

> See `docs/dram-width-wide-path.md` for details. Here we only cover the **verification differences**.

DRAM width is **another dimension orthogonal to Tout**: Tout changes the operator's internal parallelism, DRAM_DW changes the off-chip DRAM's AXI data-port width.

### ① The golden is completely unchanged (key)
DRAM_DW is only the **beat width of off-chip memory transfer**; it doesn't change any operator's mathematical result. Moreover the tb computes the golden through the
**`u_dram.mem[]` backdoor** (always a 32-bit word array) for writes/reads, and `axi4_ram_wide` uses the same
32-bit word array internally at any DATA_WIDTH → **not a single line of golden-generation logic needs to change**, and all four tiers share the same golden.

### ② Compile macros: the wide tiers must be given DRAM_DW + DRAM_WIDE in pairs
```bash
DRAM_DW=128 ./build.sh verilator        # → +define+DRAM_DW=128 +define+DRAM_WIDE,Mdir=build_vl_dw128
DRAM_DW=128 ./build_run_<op>.sh         # selects build_vl_dw128 and runs it
```
- `DRAM_DW=32` (default, not passed): takes the original 32-bit path, **bit-for-bit equivalent to before the change** (zero-regression baseline).
- `>32`: additionally `+define+DRAM_WIDE`, which turns off the tb probes that are only valid at the 32-bit final stage (`g_dma32.u_dma_downsizer`).

### ③ Datapath: the 32 tier vs the wide tiers have different structures
| | DRAM_DW=32 | DRAM_DW>32 |
|---|---|---|
| accelerator final stage | `axi_width_resizer #(.S_DW(128),.M_DW(32),.FORCE_ID_HI(1))` (the original `axi_width_128to32`, deleted and replaced by a resizer special case) → 32-bit `axi4_arb` | `axi_width_resizer` (128→DRAM_DW, `u_dma_wide`) → **`axi_rd_4kb_split u_acc_rd_split`** (read-burst 4KB-boundary splitter) → wide arb in1 (bypasses the 32b arb) |
| CPU side | goes directly into the 32-bit `axi4_arb` | goes through `axi_width_resizer` (32→DRAM_DW) to widen |
| merge | 32-bit `axi4_arb` (4→1) | `axi_arb_wide` (2→1, DRAM_DW) |
| DRAM model | `axi4_ram_wide` (DATA_WIDTH=32, ≡ original ram) | `axi4_ram_wide` (DATA_WIDTH=DRAM_DW) |

### Verification matrix (DRAM_DW dimension)
| | 32 | 64 / 128 / 256 |
|---|---|---|
| what to verify | zero regression (bit-for-bit identical to before the change) | correct computation on the accelerator wide path + CPU widen path (0 large error) |
| already measured | all 10 operators PASS | softmax all four tiers PASS; mvm @128 PASS |

> **Probe-path pitfall**: the wrapper's `generate ... : g_dma32` adds a scope layer to `u_dma_downsizer`,
> so the tb reference must use `u_dut.u_soc.u_operator.g_dma32.u_dma_downsizer` (already unified), and only inside `` `ifndef DRAM_WIDE ``.

---

## 5. How to Run (commands)

Single operator in the main repo (verdict `result small error`=PASS): see the internal development records §3.1.
Exported project: `cd <exported-project> && bash run_sim.sh <operator>` (comes with its own README).
convint8: `cd tb/tb_soc_convint8 && rm -rf build_vl && ./build_run_convint8.sh convint8`
(look for `INT8 CONV PASS (bit-exact)`).

**★Avoiding the pitfall**: after changing the source you must `rm -rf build_vl*` to force a rebuild, otherwise you run a stale binary + a new hex → false errors.
(Each DRAM_DW tier has its own independent `build_vl_dw<N>/` and they don't overwrite each other; but after changing the RTL, every tier in use must be rebuilt. This round's softmax @32
first "PASS" was exactly a stale binary — after changing the wrapper to add the `g_dma32` scope I didn't delete the old `build_vl/` and ran the pre-change binary.)

---

## 6. Why This Verification Is Trustworthy

1. **The golden doesn't touch the RTL under test**: it's computed in pure SV software, so if the hardware is wrong the golden won't follow it wrong.
2. **Inputs are bit-for-bit same-sourced**: the tb and the hardware read the same quantized FP16, ruling out input-quantization interference and only verifying computation.
3. **Full-SoC co-simulation**: it's not a standalone test of an operator core, it's the CPU running a real driver to configure the CSR → real hardware → comparison, verifying the AXI/MCIF/CSR paths together.
4. **The error shape exposes the root cause** (practical experience): uniform √2/2× = wrong normalization/sum width; upper-half lane constant 0 = 128bit truncation;
   garbage from W0 = wrong MAC/input width (see the internal development records for diagnostic methodology).
