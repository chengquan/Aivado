# Aivado Accelerator — Conv / Conv_Res (Convolution) Operator Operation & Configuration Guide

**FP16 feature × INT4 weight 2D convolution; conv_res adds a residual (ResAdd) on top of the convolution result.**

> Applies to: `src/operator/ops/conv/`. CSR @ `0x96000000`, control window `ACC_WIN_CONVFP` (window 0 on the shipped SoC).
> The most configuration-heavy operator.

---

## 1. What It Computes

```
conv:     out[ho][wo][co] = Σ_ky Σ_kx Σ_ci feat[hi][wi][ci] · (signed)Wq[co][ci][ky][kx]
conv_res: out[ho][wo][co] = (above) + res[ho][wo][co]
   hi = Sy·ho + ky − Py,  wi = Sx·wo + kx − Px ;  out-of-bounds feat=0 (zero padding)
```
- **feature / res / out are FP16; weights are INT4 (signed, [-8,7], used directly as integers in the MAC)**.
- No BN, no ReLU (in this configuration). conv_res's ResAdd is an element-wise add (ew_mode=0).
- **ECC is already a no-op** (CONV_BUF's ECC output is left dangling); write plain feature / packed weight directly.

---

## 2. Register Configuration

Full generated table: a document that is not in this release. From C (`acc_csr.h`): write the registers with `CONVFP_WR(REG, v)`,
pick the engines in `LAUNCH`, start with `CONVFP_START(CONVFP_SUBFUNC_CONV)`, poll `CONVFP_DONE()` with a timeout.
conv and conv_res **differ by only 2 registers**:

| Register (offset) | conv | conv_res | Meaning |
|---|---|---|---|
| `CHIN` (0x80) | CHIN_PAD_TIN | same | CHin (aligned to Tin=16) |
| `WIN` / `HIN` (0x84 / 0x88) | WIN / HIN | same | input width/height |
| `WOUT` / `HOUT` (0x8C / 0x90) | WOUT / HOUT | same | output width/height |
| `CHOUT` (0x94) | CHOUT_PAD | same | CHout (aligned to Tout=8) |
| `EFFECT_PIXEL` (0x98) | WOUT·HOUT | same | |
| `IN_BASE` / `WT_BASE` (0x40 / 0x44) | DAT_IN_BASE / WT_BASE | same | feature / weight address |
| `WT_SIZE_BITS` (0x9C) | WT_SIZE_IN_BITS | same | = Kx·Ky·CHout_pad·CHin_pad_tin·4 |
| `OUT_BASE` (0x48) | DAT_OUT_BASE | same | output address |
| `ACT` (0xC4) | 0 | 0 | `conv_relu[0]`, `ew_mode[1]` |
| `PAD` / `STRIDE` / `KERNEL` | `ACC_FLD(CONVFP_PX, px) \| ACC_FLD(CONVFP_PY, py)` … | same | padding / stride / kernel |
| `BN_BASE` (0x4C) | 0 | 0 | |
| **`RESADD_BASE`** (0x50) | **0** | **RES_BASE** | ResAdd address |
| `POST_RELU` (0xCC) | 0 | 0 | `resadd_relu[0]`, `bn_relu[1]` |
| `IN_SURFACE_STRIDE` / `IN_LINE_STRIDE` | DAT_IN_SURFACE / LINE_STRIDE | same | |
| `OUT_SURFACE_STRIDE` / `OUT_LINE_STRIDE` | DAT_OUT_SURFACE / LINE_STRIDE | same | |
| **`LAUNCH`** (0xC0) | **`0x11F`** | **`0x51F`** | engines to start |

`LAUNCH` bits: `[0]dma_DAT [1]dma_WT [2]buf_init [3]fsm_dat [4]fsm_wt [8]wdma [10]ResAdd`.
conv `0x11F` = bits 0,1,2,3,4,8; conv_res `0x51F` = plus bit10 (ResAdd). Then `CONVFP_START(CONVFP_SUBFUNC_CONV)` starts them.
Before B4 the same mask was written to reg33, and writing it was the start.

> **To switch from conv to conv_res, you only need to**: write RES_BASE to `RESADD_BASE`, and `0x51F` to `LAUNCH`. Everything else is identical.
> Read back: `STATUS.err` = 1 with status `CFG_ERR` ≠ 0 means a configuration error (reuse without a loaded buffer, zero sizes …);
> `DMA_DAT_CYCLES` … `FSM_WT_CYCLES` count each engine's busy clocks of the last run.

---

## 3. Data / Weight Layout

**feature / res / out** (FP16, channel-group, lane=Tout=8):
```
word = (ch/Tout)·H·W + h·W + w ;  byte = base + word·16 + (ch%Tout)·2
```

**weight** (INT4, 6-D packed into a 32-bit word):
```
6-D order: [choutg][ching][ky][kx][tout][tin_out], each word = WT_DW·Tout = 32 bit
within a word: lane(0..Tout-1) holds the weight of tin = tin_out·Tout+lane
  chout = choutg·Tout + tout ;  chin = ching·Tin + tin
  w = (chout<CHout && chin<CHin) ? Wq[chout][chin][ky][kx] : 0
  word |= (w & 0xF) << (lane·WT_DW)     // INT4 = signed, & 0xF takes the low 4 bits
```

---

## 4. Verification Flow

`tb/tb_soc_conv/` (plain conv) and `tb/tb_soc_convres/` (conv_res):
```bash
cd tb/tb_soc_convres && ./build_run_convres.sh   # conv_res
cd tb/tb_soc_conv     && ./build.sh && ...        # conv (driver compiled with -DCONV_RES_MODE=0)
```
The driver `acc_convres_driver_hs.c` uses the macro `CONV_RES_MODE` (1=conv_res, 0=conv). The tb generates INT4 weights
(6-D packed) + FP16 feature (+ res for conv_res) + golden, the driver configures the registers and runs the hardware, and the tb compares and `$display`s.
Tolerance: `(|rel|>3%) and (|abs|>0.03)` (convolution accumulation has larger FP16 rounding, so the threshold is relaxed to 0.03).

> **Already verified**: small tile (CHin16, CHout8, Win/Hin4, K2, S1, P0 → Wout/Hout3):
> both conv and conv_res report `result small error` (PASS), 0 large error.

> ⚠️ **Important fix**: the tb's FP16 encoder `sm_real_to_fp16` originally used an unsized exponent expression
> `{ds, (de-1023+127), df}` in its concatenation, and Verilator squeezed the sign bit out → **negative numbers were encoded as positive**. conv_res (with lots of negative
> convolutions / negative residuals) exposed it first. Fix: use an explicit `bit [7:0] e8`. All operator tbs have synced this fix and re-verified as passing.

---

*Related: `acc_convres_driver_hs.c` (macro switches conv/conv_res); `tb/tb_soc_conv/`, `tb/tb_soc_convres/`.
See docs/ for each operator's companion documentation.*
