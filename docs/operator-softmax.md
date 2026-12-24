
# Aivado Accelerator — Softmax Operator Operation & Configuration Guide

**A hardware operator for causal-masked Attention Softmax, attached to the Aivado SoC**

This document explains the **compute model**, **register configuration**, and **data layout** of the Softmax operator in the Aivado accelerator, and provides directly reproducible **configuration examples** and a **co-verification flow**.

> Applies to: `src/operator/ops/softmax/`. The accelerator CSRs are attached to
> `0x96000000` via the SoC bus (PERIPH6, native AXI4-Lite). Softmax is a member of the matrix group with its own control window `ACC_WIN_SOFTMAX`.

---

## 1. What this operator computes

A per-row **causal-masked softmax**, i.e. that one step inside Transformer causal attention:

```
For row w (0-based):
  no_mask_len = need_mask ? (last_token + w + 1) : Token   // row w only sees the first (w+1) tokens
  x[c] = (c < no_mask_len) ? input[w][c] : -65504          // fill the masked tail with -∞(≈-65504)
  in_max = max over c in [0, Token)                         // row-wide max (including masked -65504)
  y[c]   = exp(x[c] - in_max) / Σ_c exp(x[c] - in_max)      // row-wide softmax
```

- **Data type**: both input and output are **FP16** (IEEE-754 half, 1-5-10).
- **Internal precision**: exp is computed via piecewise approximation into **FP20** (1-6-13, bias 31); the sum uses an FP20 adder tree; `1/Σ` uses the fast reciprocal square root `rsqrt(sum²)`. So the hardware output has a few percent of approximation error relative to the ideal `exp` (which stays within the verification tolerance).

---

## 2. Compute model (key: 32-rows/burst tiling + remainder + channel padding)

This is something you **must understand** before configuring, otherwise the addresses/strides will be computed wrong.

### Row dimension: tiled by 32 rows (burst)

The total row count `Height` (= register `w_in`, usually = Token) is split into several **bursts of 32 rows each**
(`AXI_BURST_LEN_SOFTMAX = 32`). `one_div_exp_sum` internally has exactly 32 slots, corresponding to the 32 rows within one burst.

```
number of blocks = ((Height-1) >> 5) + 1
rows per block = 32 for a full block; last block = ((Height-1) & 31) + 1   // remainder, may be < 32
global row number pixel_addr = burst index * 32 + row offset within the block
```

The last tile is **not padded with rows**: the DMA issues requests precisely with `cmd_len = rows in this tile - 1`, reading only that many remainder rows. The hardware finishes the last tile correctly via `out_cnt == rows in this tile - 1`.

| Token | Tiles | Rows per tile |
|---|---|---|
| 64  | 2 | 32, 32 |
| 63  | 2 | 32, **31** |
| 250 | 8 | 32×7, **26** |

### Channel dimension: padded to a multiple of Tout, filled with -65504

The channel count is rounded up to a multiple of `Tout = 8`: `CHin = ceil(Token/8) * 8`. The extra padding channels
(`[Token, CHin)`) **must be filled with `16'hfbff` (= -65504) in the input data**; the hardware mask logic also fills positions where `channel ≥ valid length` with -65504, so that their `exp(-65504-max) ≈ 0` and softmax is unaffected.

> Example: Token=63 → CHin=64, column 63 is padding; the input is filled with `0xfbff`, and the output reads back as 0.

---

## 3. Register configuration

Softmax has its own control window **`ACC_WIN_SOFTMAX`** (window 6 on the shipped SoC; the number comes from `acc_addr_map.h`).
Registers are byte offsets inside the window; the generated table is a document that is not in this release.
From C use `acc_csr.h`: `SOFTMAX_WR(REG, v)`, `SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX)`, `SOFTMAX_DONE()`.

| Register (offset) | Meaning | Typical value (Token=250, Head=4) |
|---|---|---|
| `IN_BASE` (0x40) | input feature DRAM base | `0x80100000` |
| `HEAD_STRIDE` (0x44) | bytes per head = `Pixel·Win·Hin·CHin_div_Tout` (input and output share it) | `128000` |
| `IN_LINE_STRIDE` (0x48) | bytes per channel group = `Pixel·Win·Hin` | `4000` |
| `OUT_BASE` (0x4C) | output feature DRAM base | `0x80400000` |
| `OUT_LINE_STRIDE` (0x50) | same as `IN_LINE_STRIDE` (output side) | `4000` |
| `CH_DIV_TOUT` (0x80) | `ceil(Token/Tout)` | `32` |
| `HEAD_IN` (0x84) | number of heads | `4` |
| `TOKEN_IN` (0x88) | Token (softmax length) | `250` |
| `W_IN` (0x8C) | rows per head (square attention = Token) | `250` |
| `LAST_TOKEN` (0x90) | tokens already in the KV cache (0 without KV cache) | `0` |
| `MASK` (0xC0) | `need_mask[0]`: 1 = causal mask | `1` |
| `CTRL` (0x00) | start: `SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX)` | — |

Read back: `STATUS` (0x04) `done[0]` = softmax + write-back DMA finished (`SOFTMAX_DONE()`), `err[1]` = the start was refused
(no done follows, so always poll with a timeout); `CYCLES` (0x0C) = clocks of the last run; `ARGMAX` (0x14) = `{max FP16, argmax}`.

> Before B4 Softmax shared the Matrix registers (base 192, start = reg17 bit3). The old output head stride (reg7) and
> `effect_pixel` (reg13) had no reader in the RTL and are gone.

Constants (from `TOP_defines.vh`): `Tout = 8`, `MAX_DAT_DW = 16` (FP16),
`Pixel_Data_Bytes = Tout·MAX_DAT_DW/8 = 16`, `AXI_BURST_LEN_SOFTMAX = 32`.

### How to compute the strides (be sure to follow this)

Let `Pixel = 16`, `Hin = 1`, `CHin_div_Tout = ceil(Token/8)`, `Win = Height`:

```
HEAD_STRIDE                     = Pixel * Win * Hin * CHin_div_Tout
IN_LINE_STRIDE / OUT_LINE_STRIDE = Pixel * Win * Hin
```

Token=250 → `CHin_div_Tout=32`, head_stride = `16*250*1*32 = 128000`, line_stride = `16*250 = 4000`.

---

## 4. Data layout (mapped feature, Hin=1)

Input / output are laid out in DRAM in **channel-group-major** order. The 16-bit FP16 byte offset of position
`(head h, row w, channel ch)`:

```
byte = base
     + h  * (Pixel * Win * Hin * CHin_div_Tout)      // head span (= head_stride)
     + (ch / Tout) * (Pixel * Win * Hin)             // channel-group span (= line_stride)
     + w  * (Tout * 2)                                // within a row: Tout FP16 values per row = 16 bytes
     + (ch % Tout) * 2;                               // lane within the group
```

Bare-metal C form:

```c
#define TOUT             8
#define PIXEL_DATA_BYTES 16
#define CHIN_DIV_TOUT    ((TOKEN + TOUT - 1) / TOUT)
#define GROUP_SPAN       (PIXEL_DATA_BYTES * ROWS * 1)              // = line_stride
#define HEAD_SPAN        (PIXEL_DATA_BYTES * ROWS * 1 * CHIN_DIV_TOUT) // = head_stride

static void map_put(uint32_t base, int h, int w, int ch, uint16_t v){
    unsigned off = h*HEAD_SPAN + (ch/TOUT)*GROUP_SPAN + w*TOUT*2 + (ch%TOUT)*2;
    *(volatile uint16_t*)(base + off) = v;
}
```

> Padding channels (`ch ∈ [Token, CHin)`) must be filled with `0xfbff` (-65504); do not leave garbage.

---

## 5. Configuration example (bare-metal driver, Token=250 / Head=4)

For the complete version, refer to `sdk/baremetal/examples/acc_softmax_driver_hs.c`. The core sequence:

```c
#include "acc_addr_map.h"   // ACC_CSR_BASE, ACC_WIN_<op>(windows of this SoC)
#include "acc_csr.h"        // <OP>_WR / <OP>_START / <OP>_DONE + every <op>_csr.h

#define TOKEN 250
#define HEAD  4
#define ROWS  TOKEN
#define TOUT  8
#define PIX   16
#define CHIN_DIV_TOUT  ((TOKEN+TOUT-1)/TOUT)        // 32
#define IN_SURF   (PIX*ROWS*1*CHIN_DIV_TOUT)        // 128000
#define IN_LINE   (PIX*ROWS*1)                      // 4000

int run_softmax(void){
    *(volatile uint32_t*)(ACC_CSR_BASE + 0x400) = 0;   // model_sw = 0 (operator datapath)

    SOFTMAX_WR(MASK,            1);               // need_mask = 1
    SOFTMAX_WR(IN_BASE,         0x80100000);
    SOFTMAX_WR(HEAD_STRIDE,     IN_SURF);         // 128000
    SOFTMAX_WR(IN_LINE_STRIDE,  IN_LINE);         // 4000
    SOFTMAX_WR(OUT_BASE,        0x80400000);
    SOFTMAX_WR(OUT_LINE_STRIDE, IN_LINE);         // 4000
    SOFTMAX_WR(CH_DIV_TOUT,     CHIN_DIV_TOUT);   // 32
    SOFTMAX_WR(HEAD_IN,         HEAD);            // 4
    SOFTMAX_WR(TOKEN_IN,        TOKEN);           // 250
    SOFTMAX_WR(W_IN,            ROWS);            // 250
    SOFTMAX_WR(LAST_TOKEN,      0);
    SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX);

    int to = 20000000;                            // a refused start sets STATUS.err and never done
    while (!SOFTMAX_DONE() && --to > 0) ;
    return to > 0 ? 0 : (int)SOFTMAX_RD(STATUS);
}
```

> **Cache coherence (shared DRAM)**: 0x80000000..0x83FFFFFF is the write-back cache region. After the CPU finishes writing the input it must
> `dcache_flush()` (CSR 0x3a0: write back and invalidate the whole cache) before starting, otherwise the accelerator reads stale 0; and it must not
> touch the input / output until done. Then no stale copy of the output can be in the cache and the CPU reads it directly. The
> `dcache_invalidate()` before reading is only a marker: CSR 0x3a2 acts on ONE line, on the current bits the line the CPU touched last
> (dirty or not), so `bm.h` makes it drop nothing (2026-12-06). See `sdk/baremetal/bm.h`.

### Parameters for other scales

| Scenario | Token | Head | need_mask | CHin_div_Tout | head/line stride |
|---|---|---|---|---|---|
| Production square attention | 250 | 4 | 1 | 32 | 128000 / 4000 |
| Non-multiple-of-32 | 63 | 1 | 1 | 8 | 16·63·8 / 16·63 = 8064 / 1008 |
| Single-element debug | 64 | 1 | 1 | 8 | 16·64·8 / 16·64 = 8192 / 1024 |

`last_token > 0` (KV-cache mode): `need_mask` is still 1,
and the valid length of each row = `last_token + w + 1`.

---

## 6. Verification flow (co-simulation, seconds-scale)

`tb/tb_soc_softmax/` is a dedicated co-verification platform whose output format matches sim_softmax (VCS) line by line:

- **testbench (SV)**: uses `$random` to generate the input and write it into DRAM; uses ideal `$exp` to compute golden (then FP16-quantized, exactly consistent with the original tb); reads the hardware output back from DRAM, compares element by element and prints with `$display`.
- **bare-metal driver** (`acc_softmax_driver_hs.c`): waits for the tb to fill the input → configures the 17 registers → runs the hardware → writes the done flag.
- The two handshake through a DRAM mailbox (`0x80FFFF00` INPUT_READY / `0x80FFFF04` SMAX_DONE).

Run:

```bash
cd tb/tb_soc_softmax
./build_run_softmax.sh          # build tb (8 threads) + driver, run the co-verification
# To change the size: edit SM_TOKEN/SM_FEAT_HEAD in tb_soc_softmax.v +
#         TOKEN/FEATURE_HEAD in acc_softmax_driver_hs.c, keep them consistent, then rerun
```

Output (v2 style):

```
small error! dat_out_hardware[head 0][H 0][W 0][CH 0]=  0.998047, 	 dat_out_software=  1.000000, 	 relative_error= -0.001953
...
	  result small error        ← all within tolerance = PASS
```

Tolerance criterion (consistent with the original tb): only `(|rel| > 1%) and (|abs| > 0.01)` counts as a large error.

> **Verified**: Token = 63 / 64 / 250 all give `result small error` (PASS) at full scale, with padding, and across burst boundaries; the hardware output matches the v2 software reference line by line.

---

## 7. Common pitfalls

| Symptom | Cause / fix |
|---|---|
| Output all 0 | No cache flush/invalidate; or model_sw not set to 0; or the base address is not in shared DRAM (>=0x80000000) |
| done never becomes 1 | `STATUS.err` = 1: the start was refused (subfunc / FMT not supported). Otherwise wrong stride/Token/Height stalls the DMA; check the §3 stride formulas |
| Padding column non-0 | The input padding channel was not filled with `0xfbff`; CHin must be `ceil(Token/8)*8` |
| Small scale "computes wrong" | A very small Token + an incorrect golden amplifies the approximation error → it's a verification-method problem, not an operator problem; verify with the §6 co-verification tb (same-source `$random` + ideal `$exp` + FP16 quantization) |
| head_stride/line_stride confusion | head_stride includes the `CHin_div_Tout` factor, line_stride does not; see §3 |

---

*Related: registers `src/operator/ops/softmax/softmax_csr.v` (generated); operator source
`src/operator/ops/softmax/`; SDK examples `sdk/baremetal/examples/acc_softmax_driver_hs.c`,
`acc_softmax_verify.c`; verification platform `tb/tb_soc_softmax/`.*
