# Aivado Accelerator — Filter (CONV1D + Peak Detection) Operator Operation and Configuration Guide

**167-tap 1D convolution + energy peak-detection hardware operator.**

> Applies to: `src/operator/ops/filter/`. CSR @ `0x96000000`, control window `ACC_WIN_FILTER` (window 9 on the shipped SoC; filter is a member of the elem group).
> Filter is the most configuration-heavy operator in this set: **three stages + S1 data 113-iteration split loop**.

---

## 1. What It Computes

Two pipeline stages:
1. **CONV1D** (167-tap FP16, Sx=1, Px=83, edge-clamp padding):
   ```
   out[i] = Σ_{k=0..166} dat[clamp(Sx·i + k − Px)] · wt[k]      i=0..9999
   Boundary: win<0 → dat[0]; win≥10000 → dat[9999]
   ```
2. **Peak detection** (runs an energy sliding window over the conv output and emits peak indices) — the indices are only printed by the hardware and are **not compared bit-for-bit**.

What verification compares is the **CONV1D output** (10000 points).

---

## 2. Register Configuration (Three Stages)

Full generated table: a document that is not in this release. The stage is the start's subfunc (`acc_csr.h`):

| Stage | start | Meaning |
|---|---|---|
| S0 (weight load) | `FILTER_START(FILTER_SUBFUNC_S0)` | Filter_wt_start |
| S1 (data split, 113 iterations, written every time) | `FILTER_START(FILTER_SUBFUNC_S1)` | Filter_S1_start |
| S2 (finalize / flush index) | `FILTER_START(FILTER_SUBFUNC_S2)` | Filter_S2_start |

After each stage, poll `FILTER_DONE()` (with a timeout; a refused start sets `STATUS.err` and never done).

**Registers written by each S1 split** (`FILTER_WR(REG, v)`):
| Register | Meaning | Register | Meaning |
|---|---|---|---|
| `WT_BASE` | weight base | `INDEX_OUT_BASE` | index output base |
| `IN_BASE` | feature in (per-slice address) | `WT_TOUT_SLICE_NUM` | = 24 |
| `FACTOR` | `FP20(1.8/20)` = **0x36e14** | `WT_GROUP_NUM` | = 8 |
| `SLICE_DAT_IN_NUM` | input slice length | `SLICE_DAT_OUT_NUM` | output slice length |
| `OUT_BASE` | feature out (per-slice address) | `CFG` | `(vld_index<<3)\|mode` = `(0x2a<<3)\|mode` |
| `PX` | first/last split = 83, middle = 0 | | |

> Before B4 filter shared the ElementWise registers (base 128, start = reg17 bit 1/2/3). The old `Kx` (reg7) and `Sx` (reg8)
> were never read by the RTL (the tap count is `CONV1D_Tin × wt_group_num`, the stride is fixed at 1) and are gone.

**split table** (LINE_BUF_LEN=264, Tout=8; total `Split_Times=113`):
- first split (i=0): mode=0x1, Px=83, in=176, out=88, in_bias=0
- middle (i=1..111): mode=0x2, Px=0, in=264, out=88, in_bias=88·(i−1)
- last split (i=112): mode=0x4, Px=83, in=232, out=144
- per-slice addresses: `fin = DAT_IN + (88·(i−1))·2` (i≥1); `fout = DAT_OUT + (88·i)·2`

`vld_index = ((Tout−3)&7)<<3 | (2&7) = (5<<3)|2 = 0x2a`.

> For the complete three-stage driver, see `sdk/baremetal/examples/acc_filter_driver_hs.c::run_filter_hw()`
> (directly reuse the already-verified split logic; do not hand-copy it).

---

## 3. Data / Weight Layout

- **Data** (10000 samples, linear): `byte = DAT_IN + (s/8)·16 + (s%8)·2`.
- **Output** (same layout): `byte = DAT_OUT + (i/8)·16 + (i%8)·2`.
- **Weights** (167 taps): one group per 21 taps; within a group, sliced into 3 slices across 8 lanes:
  ```
  slot = (t/21)·3 + (t%21)/8 ;  lane = (t%21)%8
  byte = WT_IN + slot·16 + lane·2
  lanes beyond 167 within a group are padded with 0
  ```

base: `DAT_IN=0x80100000`, `WT_IN=0x80300000`, `DAT_OUT=0x80500000`, `INDEX_OUT=0x80700000`.

---

## 4. Verification Flow

`tb/tb_soc_filter/`:
```bash
cd tb/tb_soc_filter
./build_run_filter.sh
```
The tb generates 10000 data + 167 weights (`$random`, 1 peak per 80 samples) + computes the conv1d golden (10000 points),
the driver runs the three hardware stages, and the tb compares the conv output and `$display`s. Tolerance: `(|rel|>1%) and (|abs|>1)`.
(For the 10000 points, only large-error lines are printed to avoid an oversized log; the index is printed by hardware and not compared.)

> **Verified**: DAT_NUM=10000, WT_NUM=167 → `result small error` (PASS), 0 large errors, about 2 seconds.

---

## 5. Common Pitfalls

| Symptom | Cause |
|---|---|
| done hangs | split table / fin/fout per-slice address computed wrong; S1 must loop 113 times |
| weights misaligned | weight layout is three-tier group(21)/slice(8), not linear; pad 0 beyond 167 |
| FP20_factor wrong | must be `FP20(1.8/20)=FP20(0.09)=0x36e14` |
| `CFG` wrong | `{vld_index=0x2a, mode}`, packed as `(0x2a<<3)\|mode` |
| wrong stage | the stage is the subfunc: `FILTER_SUBFUNC_S0 / S1 / S2` (before B4: reg17 = 0x2 / 0x4 / 0x8) |

---

*Related: `acc_filter_driver_hs.c`; `tb/tb_soc_filter/`. Companions: [Softmax](operator-softmax.md) /
[LayerNorm](operator-layernorm.md) / [ElementWise](operator-elementwise.md) /
[CHpool](operator-chpool.md).*
