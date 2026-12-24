# Aivado Accelerator — MVM (Matrix-Vector Multiply) Operator Operation and Configuration Guide

**Matrix-vector multiply hardware operator, two variants: MVM_afterF2W and MVM_afterTRP.**

> Applies to: `src/operator/group/matrix/` (MVM is the `gemm` operator of the matrix group). CSR @ `0x96000000`, control window `ACC_WIN_GEMM`.

---

## 1. What It Computes

```
out[wout][chout] = Σ_{chin=0..CHin-1} feature[win=wout][chin] · W[chin][chout]
```
- **reduction dim = Width_in = Token** (summed over chin), **output dim = Width_out = CHout**.
- Difference between F2W and TRP: weight layout + how the reduction/output dimensions are taken + whether the `1/sqrt` factor is applied (see §4).

---

## 2. Register Configuration

gemm has its own control window **`ACC_WIN_GEMM`** (window 3 on the shipped SoC; the number comes from `acc_addr_map.h`).
Full generated table: a document that is not in this release. From C: `GEMM_WR(REG, v)` / `GEMM_START(sf)` / `GEMM_DONE()` (`acc_csr.h`).

| Register (offset) | F2W value | TRP value |
|---|---|---|
| `WT_BASE` (0x40) | `0x80300000` | same |
| `IN_BASE` / `IN_SURFACE_STRIDE` / `IN_LINE_STRIDE` (0x44..0x4C) | feature in base / head stride / line stride | same |
| `OUT_BASE` / `OUT_SURFACE_STRIDE` / `OUT_LINE_STRIDE` (0x50..0x58) | feature out base / head stride / line stride | same |
| `WT_HEAD_STRIDE` (0x5C) | `Pixel·WT_CHin·WT_CHout_div_Tout` | same formula |
| `WT_LINE_STRIDE` (0x60) | `Pixel·WT_CHin` | same formula |
| `CH` (0x80) | `WIDTH_OUT` (=8, CHout) | **`CHin`** (differs for TRP!) |
| `WEIGHT_WIN` (0x84) | `Token` | same |
| `FEATURE_WIN` (0x88) | `Token` | same |
| `HEADS` (0x8C) | `weight_head[7:0]` + `head_ratio_minus1[23:16]`; single head = `1` | same |
| `SCALE` (0xC0) | `0x3e000` (not applied, pure MAC) | **`FP20(1/sqrt(Width_in))`** (applied!) |
| `POST` (0xC4) | `gelu_en[0]` / `bias_en[1]`, here `0` | same |
| start | **`GEMM_START(GEMM_SUBFUNC_F2W)`** | **`GEMM_START(GEMM_SUBFUNC_TRP)`** |

Read back `STATUS` (0x04): `done[0]` (`GEMM_DONE()`), `err[1]` = the start was refused (no done follows; poll with a timeout).
`CYCLES` (0x0C) = clocks of the last run. INT4 weights are selected with `FMT` (`wt = GEMM_FMT_INT4`), not a mode bit.

> Before B4 this was the Matrix block at base 192 (start = reg17 `0x01` F2W / `0x02` TRP, `head_cfg` in reg15).

Dimensions (small test used for verification): Token=16, Width_out=8, Tout=8, Hin=Hout=1, single head, CHin=ceil(Token/8)·8.
`Pixel_Data_Bytes=16`, `WT_CHin`: F2W uses Token, TRP uses CHin.

---

## 3. Data / Weight Layout

128-bit/word, Tout=8 lanes, `lane=(ch%Tout)·2B`:

```
feature: word = (chin/Tout)·Height + win ;  byte = DAT_IN + word·16 + (chin%Tout)·2
output : word = (chout/Tout)·Height + wout;  byte = DAT_OUT + word·16 + (chout%Tout)·2
weight (F2W): word = (chout/Tout)·WT_CHin + chin ; byte = WT + word·16 + (chout%Tout)·2
weight (TRP): wt_put(chout, chin) transposed —— word = (chin/Tout)·WT_CHin + chout
```

> TRP's weights are stored **transposed** (`Wt[chout][chin]`), and the final result is multiplied by `1/sqrt(Width_in)`.

---

## 4. Configuration Example (F2W)

Full version in `sdk/baremetal/examples/acc_mvm_driver_hs.c`:

```c
#include "acc_addr_map.h"   // ACC_CSR_BASE, ACC_WIN_<op>(windows of this SoC)
#include "acc_csr.h"        // <OP>_WR / <OP>_START / <OP>_DONE + every <op>_csr.h
// dims: TOKEN=16, WIDTH_OUT=8, HEIGHT=16, WT_CHIN=16, Tout=8
int run_mvm(void){
    GEMM_WR(WT_BASE,            0x80300000);
    GEMM_WR(IN_BASE,            0x80100000);
    GEMM_WR(IN_SURFACE_STRIDE,  DAT_IN_HEAD_STRIDE);
    GEMM_WR(IN_LINE_STRIDE,     DAT_IN_LINE_STRIDE);
    GEMM_WR(OUT_BASE,           0x80500000);
    GEMM_WR(OUT_SURFACE_STRIDE, DAT_OUT_HEAD_STRIDE);
    GEMM_WR(OUT_LINE_STRIDE,    DAT_OUT_LINE_STRIDE);
    GEMM_WR(WT_HEAD_STRIDE,     WT_IN_HEAD_STRIDE);
    GEMM_WR(WT_LINE_STRIDE,     WT_IN_LINE_STRIDE);
    GEMM_WR(CH,                 WIDTH_OUT);       // F2W: CHout (TRP: CHin)
    GEMM_WR(WEIGHT_WIN,         TOKEN);
    GEMM_WR(FEATURE_WIN,        TOKEN);
    GEMM_WR(SCALE,              0x3e000);         // F2W sentinel (TRP: FP20(1/sqrt(Width_in)))
    GEMM_WR(HEADS,              ACC_FLD(GEMM_WEIGHT_HEAD, 1));   // single head
    GEMM_WR(POST,               0);
    GEMM_START(GEMM_SUBFUNC_F2W);                 // TRP: GEMM_SUBFUNC_TRP

    int to = 20000000;                            // a refused start sets STATUS.err and never done
    while (!GEMM_DONE() && --to > 0) ;
    return to > 0 ? 0 : (int)GEMM_RD(STATUS);
}
```

Input ranges (consistent with the sim tb): feature `($random%128)/256` ∈ [0,0.5); weight `($random%128)/128` ∈ [0,1).

---

## 5. Verification Flow

`tb/tb_soc_mvm/` (F2W):
```bash
cd tb/tb_soc_mvm
./build_run_mvm.sh
```
The tb generates feature + weights + golden (`Σ feat·W`, FP16-quantized), the driver configures the registers and runs the hardware, and the tb compares and `$display`s. Tolerance: `(|rel|>1%) and (|abs|>0.01)`.

> **Verified**: MVM_afterF2W, Token=16, Width_out=8 → `result small error` (PASS), 0 large error, error 0.000000.
> The TRP variant (`CH`=CHin, `SCALE`=FP20(1/sqrt(Win)), subfunc `TRP`, transposed weights, golden multiplied by 1/sqrt(Win)) is in `tb/tb_soc_mvmtrp/`.

---

*Related: `acc_mvm_driver_hs.c`; `tb/tb_soc_mvm/`. See docs/ for the companion documents of each operator.*
