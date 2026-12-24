# Aivado Accelerator — LayerNorm Operator Operation and Configuration Guide

**Per-token LayerNorm / RMSNorm hardware operator, attached to the Aivado SoC**

This document explains the **computation formula**, **register configuration**, and **data layout**
(including gamma/bias weights) of the LayerNorm operator in the Aivado accelerator, and provides a reproducible
**configuration example** and **co-verification flow**.

> Applies to: `src/operator/ops/ln/`. The accelerator CSR is attached to the SoC bus at `0x96000000`
> (PERIPH6, native AXI4-Lite). LayerNorm is a member of the matrix group with its own control window `ACC_WIN_LN`.
> Paired with the Softmax document; see [operator-softmax.md](operator-softmax.md).

---

## 1. What this operator computes

Per-token (per-row) normalization over the feature dimension (channel), i.e. the Transformer's LayerNorm:

```
For row w (the CHin-dimensional vector of one token):
  mean      = (1/CHin) · Σ_c x[c]
  variance  = (1/CHin) · Σ_c x[c]²  −  mean²            // E[x²] − E[x]²
  rstd      = 1 / sqrt(variance + 1e-6)                 // epsilon = 1e-6
  y[c]      = (x[c] − mean) · rstd · gamma[c] + bias[c]  // LayerNorm
            =  x[c]         · rstd · gamma[c] + bias[c]  // RMSNorm (mean not subtracted)
```

- **Data type**: input / output / gamma / bias are all **FP16** (IEEE-754 half).
- **gamma (scale) and bias (shift) are per-channel (per-CHin)**, supplied by the weight region pointed to by `WT_BASE`.
- **Mode**: `NORM` = 1 → LayerNorm (subtract mean); = 3 → RMSNorm (do not subtract mean).
- **Internal precision**: the sum/sum² accumulation and the `1/sqrt` approximation use FP20 (1-6-13, bias 31), giving a
  few percentage points of approximation error relative to ideal floating point (within the verification tolerance).

> Dimension mapping: each **token → one row (W / Height)**, the **hidden dimension to be normalized → channel (CHin)**.
> That is, H=1, W=Token(250), C=CHin(32); one norm is performed over each token's 32-dimensional vector.

---

## 2. Register configuration

LayerNorm has its own control window **`ACC_WIN_LN`** (window 7 on the shipped SoC; the number comes from `acc_addr_map.h`).
Full generated table: a document that is not in this release. From C: `LN_WR(REG, v)` / `LN_START(LN_SUBFUNC_NORM)` / `LN_DONE()`.

| Register (offset) | Meaning | Typical value (Token=250, CHin=32) |
|---|---|---|
| `WT_BASE` (0x40) | **gamma + bias** weight DRAM base | `0x80200000` |
| `IN_BASE` (0x44) | input feature base | `0x80100000` |
| `IN_SURFACE_STRIDE` (0x48) | = `Pixel·Win·Hin` | `4000` |
| `IN_LINE_STRIDE` (0x4C) | = `Pixel·Win` | `4000` |
| `OUT_BASE` (0x50) | output base | `0x80400000` |
| `OUT_SURFACE_STRIDE` (0x54) | same as `IN_SURFACE_STRIDE` | `4000` |
| `OUT_LINE_STRIDE` (0x58) | same as `IN_LINE_STRIDE` | `4000` |
| `CH_DIV_TOUT` (0x80) | `ceil(CHin/Tout)` | `4` |
| `H_IN` (0x84) | height (=1) | `1` |
| `ORIGINAL_W_IN` (0x88) | width (= token count = Height) | `250` |
| `ORIGINAL_PIXEL_IN` (0x8C) | = Height (pixels normalized per pass) | `250` |
| `RECIP_CH` (0x90) | **FP20 encoding of `1/CHin`** | `0x34000` (CHin=32) |
| `NORM` (0xC0) | `layer_norm_mode[0]` / `rms_mode[1]`: LayerNorm = `1`, RMSNorm = `3` | `1` |
| start | `LN_START(LN_SUBFUNC_NORM)` | — |

Read back `STATUS` (0x04): `done[0]` (`LN_DONE()`), `err[1]` = the start was refused (no done follows; poll with a timeout);
`CYCLES` (0x0C) = clocks of the last run.

> Before B4 LN shared the Matrix registers (base 192, start = reg17 bit5 `0x20`). The old reg14
> `LN_CH_burst_times_minus1` was never read by the RTL; it is gone (register and port).

Constants: `Tout = 8`, `MAX_DAT_DW = 16` (FP16), `Pixel_Data_Bytes = 16`, `epsilon = 1e-6`.

### `RECIP_CH`: the FP20 value of 1/CHin

`RECIP_CH` is the FP20 (1-6-13, bias 31) encoding of the normalization scalar `1/CHin`, **not a pointer**. Algorithm (see
`acc_layernorm_driver_hs.c::real_to_FP20`, ported from the SDK `layernorm.c`):

```
1/CHin → FP32 bits → real_to_FP20 → 20-bit
CHin=32: 1/32 = 2^-5 → FP32 0x3D000000 → FP20 exp=122-96=26(0x1A), mant=0 → 0x34000
```

### stride

```
IN/OUT_SURFACE_STRIDE = Pixel * Win * Hin     // Hin=1 → = line
IN/OUT_LINE_STRIDE    = Pixel * Win
```
Token=250 → both = `16*250 = 4000`.

---

## 3. Data layout

### Input / output feature (mapped, Hin=1)

Same channel-group-first layout as Softmax. The FP16 byte offset for position `(row w, channel ch)`:

```
byte = base
     + (ch / Tout) * (Pixel * Win * Hin)   // channel-group span (= line_stride)
     + w  * (Tout * 2)                       // within a row: Tout FP16 values per row
     + (ch % Tout) * 2;                      // lane within the group
```

C form:
```c
#define TOUT 8
#define GROUP_SPAN (PIXEL_DATA_BYTES * ROWS * 1)   // = line_stride
static void map_put(uint32_t base, int w, int ch, uint16_t v){
    unsigned off = (ch/TOUT)*GROUP_SPAN + w*TOUT*2 + (ch%TOUT)*2;
    *(volatile uint16_t*)(base + off) = v;
}
```

> LN's padding channels (when CHin is not a multiple of Tout) are padded with **0** (not Softmax's -65504).
> In this example CHin=32 is an integer multiple of Tout, so there is no padding.

### gamma / bias weight layout (key)

The weight region pointed to by `WT_BASE` is **split into two segments** (not interleaved):

```
seg 0 = gamma(weight) : CHin_div_Tout 128-bit words
seg 1 = bias          : CHin_div_Tout 128-bit words (immediately after gamma)

byte offset = wt_base + (seg*CHin_div_Tout + ch/Tout) * 16 + (ch%Tout)*2
          seg=0 → gamma[ch],  seg=1 → bias[ch]
```

C form:
```c
#define CHIN_DIV_TOUT ((CHIN+TOUT-1)/TOUT)   // 4
static void wt_put(uint32_t base, int seg, int ch, uint16_t v){  // seg 0=gamma,1=bias
    unsigned off = (seg*CHIN_DIV_TOUT + ch/TOUT)*16 + (ch%TOUT)*2;
    *(volatile uint16_t*)(base + off) = v;
}
```

---

## 4. Configuration example (baremetal driver)

Full version in `sdk/baremetal/examples/acc_layernorm_driver_hs.c`. Core:

```c
#include "acc_addr_map.h"   // ACC_CSR_BASE, ACC_WIN_<op>(windows of this SoC)
#include "acc_csr.h"        // <OP>_WR / <OP>_START / <OP>_DONE + every <op>_csr.h

#define TOKEN 250
#define CHIN  32
#define WIN   TOKEN
#define PIX   16
#define CHIN_DIV_TOUT ((CHIN+7)/8)            // 4
#define IN_SURF (PIX*WIN*1)                   // 4000
#define IN_LINE (PIX*WIN)                     // 4000

int run_layernorm(void){
    uint32_t fp20_recip_ch = real_to_FP20(float_to_u32(1.0f/(float)CHIN));  // 0x34000

    LN_WR(WT_BASE,            0x80200000);    // gamma seg0 + bias seg1
    LN_WR(IN_BASE,            0x80100000);
    LN_WR(IN_SURFACE_STRIDE,  IN_SURF);
    LN_WR(IN_LINE_STRIDE,     IN_LINE);
    LN_WR(OUT_BASE,           0x80400000);
    LN_WR(OUT_SURFACE_STRIDE, IN_SURF);
    LN_WR(OUT_LINE_STRIDE,    IN_LINE);
    LN_WR(CH_DIV_TOUT,        CHIN_DIV_TOUT); // 4
    LN_WR(H_IN,               1);
    LN_WR(ORIGINAL_W_IN,      WIN);           // 250
    LN_WR(ORIGINAL_PIXEL_IN,  TOKEN);         // 250
    LN_WR(RECIP_CH,           fp20_recip_ch); // FP20(1/CHin)
    LN_WR(NORM,               1);             // 1 = LayerNorm, 3 = RMSNorm
    LN_START(LN_SUBFUNC_NORM);

    int to = 20000000;                        // a refused start sets STATUS.err and never done
    while (!LN_DONE() && --to > 0) ;
    return to > 0 ? 0 : (int)LN_RD(STATUS);
}
```

> **Order**: first fill the input feature + gamma/bias into DRAM → `dcache_flush()` → configure registers → poll done
> → `dcache_invalidate()` → read output. For cache coherency of the shared DRAM, see section 5 of the Softmax document.

### Input data range (consistent with the sim_layernorm tb)

| Data | Generation | Range |
|---|---|---|
| input feature | `($random%1024)/1024` | (−1, 1) |
| gamma | `($random%1024)/8192` | (−1/8, 1/8) |
| bias | `($random)/2^26` | approx. ±32 |

### RMSNorm

Writing `NORM` = 3 (`layer_norm_mode` + `rms_mode`) switches to RMSNorm (`y[c]=x[c]·rstd·gamma[c]+bias[c]`, without subtracting mean), as the delivered Qwen / Gemma firmware does. All other configuration is unchanged.

---

## 5. Verification flow (co-simulation, seconds-scale)

`tb/tb_soc_layernorm/` is the dedicated co-verification platform for LayerNorm (same structure as `tb_soc_softmax/`):

- **testbench (SV)**: `$random` generates input + gamma + bias and writes them into DRAM; the golden result is computed with the
  `Run_LN_Soft` formula (then FP16-quantized); the hardware output is read back from DRAM, compared element-by-element, and printed via `$display`.
- **baremetal driver** (`acc_layernorm_driver_hs.c`): waits for the tb to finish filling → configures the 17 registers → runs the hardware →
  writes the done flag.
- DRAM mailbox handshake (`0x80FFFF00` / `0x80FFFF04`).

Run:
```bash
cd tb/tb_soc_layernorm
./build_run_layernorm.sh        # build tb (8 threads) + driver, run the co-verification
# To change the size: edit LN_TOKEN/LN_CHIN in tb_soc_layernorm.v +
#         TOKEN/CHIN in acc_layernorm_driver_hs.c, keep them consistent, then rerun
```

Output (v2 style, one line per element):
```
small error! dat_out_hardware[batch 0][H 0][W 0][CH 0]=  0.xxxxxx, 	 dat_out_software=  0.xxxxxx, 	 relative_error= ...
...
	  result small error        ← all within tolerance = PASS
```

Tolerance criterion (consistent with the original tb): only `(|rel| > 1%) and (|abs| > 0.01)` counts as a large error.

---

## 6. Common pitfalls

| Symptom | Cause / Fix |
|---|---|
| Output all 0 | cache not flushed/invalidated; model_sw not set to 0; base not in shared DRAM |
| done never becomes 1 | `STATUS.err` = 1: the start was refused. Otherwise stride/CHin/Win misconfigured, or `RECIP_CH` (1/CH) computed wrong |
| Output globally shifted/scaled | gamma/bias segment order wrong (seg0=gamma, seg1=bias); or gamma/bias not filled into wt_base |
| `RECIP_CH` filled wrong | must be `real_to_FP20(float_to_u32(1.0f/CHin))`; for CHin=32 it is `0x34000` |
| start does not trigger | LN has its own window: write `LN_START(...)` to `ACC_WIN_LN`, not to another operator's window |
| mean not subtracted | `NORM` written wrong: 1 = LayerNorm (subtract mean), 3 = RMSNorm (do not subtract) |

---

*Related: operator source `src/operator/ops/ln/`; registers `ln_csr.v` (generated);
SDK reference `Yokatta/sdk/.../ACC_YOKATTA_16x16/layernorm.c`;
reference project `Yokatta_SoC/sim_layernorm/install/tb/tasks_LN.vh`;
verification platform `tb/tb_soc_layernorm/`, driver `sdk/baremetal/examples/acc_layernorm_driver_hs.c`.*
