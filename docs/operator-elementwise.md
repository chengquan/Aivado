# Aivado Accelerator — ElementWise Operator: Operation & Configuration Guide

**Element-wise add / sub / mul hardware operator, attached to the Aivado SoC**

Performs `out = A op B` element-wise over two feature maps A and B. This is the simplest operator (pure FP16 arithmetic, no exp / reciprocal / weights).

> Applies to: `src/operator/group/elem/`. The CSR is mapped onto the SoC bus at `0x96000000`.
> elem is a member of the elem group (with filter) and has its own control window `ACC_WIN_ELEM`.

---

## 1. What It Computes

```
out[h][w][ch] = A[h][w][ch]  op  B[h][w][ch]
   op: 0 = add (A+B), 1 = sub (A-B), 2 = mul (A*B)
```
- A / B / out are all **FP16**. Element-wise with no cross-element dependency — the cleanest correctness check.

---

## 2. Register Configuration

elem has its own control window **`ACC_WIN_ELEM`** (window 2 on the shipped SoC; the number comes from `acc_addr_map.h`).
Full generated table: a document that is not in this release. From C: `ELEM_WR(REG, v)` / `ELEM_START(sf)` / `ELEM_DONE()`.

| Register (offset) | Meaning | Typical value |
|---|---|---|
| `A_BASE` (0x40) | input A base | `0x80100000` |
| `IN_SURFACE_STRIDE` (0x44) | = `Pixel·Win·Hin` (A and B share it) | `2048` (Win=64) |
| `IN_LINE_STRIDE` (0x48) | = `Pixel·Win` (A and B share it) | `2048` |
| `OUT_BASE` (0x4C) | output base | `0x80500000` |
| `OUT_SURFACE_STRIDE` (0x50) | same as `IN_SURFACE_STRIDE` | `2048` |
| `OUT_LINE_STRIDE` (0x54) | same as `IN_LINE_STRIDE` | `2048` |
| `B_BASE` (0x58) | **input B base** | `0x80300000` |
| `CH_DIV_TOUT` (0x80) | `ceil(CHin/Tout)` | `8` (CHin=64) |
| `HIN` (0x84) | height | `1` |
| `WIN` (0x88) | width | `64` |
| start | `ELEM_START(sf)`: `ELEM_SUBFUNC_ADD` (0) / `SUB` (1) / `MUL` (2) / `ACT_MUL` (3) … | `ELEM_SUBFUNC_ADD` |

The operation is the start's subfunc (CTRL[7:4]); the old `mode` register (reg2) is gone, and so is the old `mode_io`
(reg13, BRAM vs DMA), which the RTL never read. Read back `STATUS` (0x04): `done[0]` (`ELEM_DONE()`), `err[1]` = the start
was refused (e.g. an `ELEM_VLA` subfunc on a build without it; no done follows, poll with a timeout); `CYCLES` (0x0C).

> Before B4 this was the ElementWise block at base 128 (start = reg17 `0x01`), sharing its registers with filter.

`Pixel_Data_Bytes = Tout·MAX_DAT_DW/8 = 16`. stride = `Pixel·Win` (Hin=1 → surface = line).

---

## 3. Data Layout

A / B / out all use the same channel-group layout (Hin=1):

```
byte = base + (ch/Tout)*(Pixel·Win) + w*(Tout·2) + (ch%Tout)*2
```

```c
#define TOUT 8
#define SURF (PIXEL_DATA_BYTES * WIN * 1)   // = surface_stride
static void map_put(uint32_t base,int w,int ch,uint16_t v){
    *(volatile uint16_t*)(base + (ch/TOUT)*SURF + w*TOUT*2 + (ch%TOUT)*2) = v;
}
```

---

## 4. Configuration Example

See the full version in `sdk/baremetal/examples/acc_elementwise_driver_hs.c`:

```c
#include "acc_addr_map.h"   // ACC_CSR_BASE, ACC_WIN_<op>(windows of this SoC)
#include "acc_csr.h"        // <OP>_WR / <OP>_START / <OP>_DONE + every <op>_csr.h
#define WIN 64
#define CHIN 64
#define CHIN_DIV_TOUT ((CHIN+7)/8)        // 8
#define SURF (16*WIN*1)                   // 2048

int run_ew(void){
    ELEM_WR(A_BASE,             0x80100000);
    ELEM_WR(IN_SURFACE_STRIDE,  SURF);
    ELEM_WR(IN_LINE_STRIDE,     SURF);
    ELEM_WR(OUT_BASE,           0x80500000);
    ELEM_WR(OUT_SURFACE_STRIDE, SURF);
    ELEM_WR(OUT_LINE_STRIDE,    SURF);
    ELEM_WR(B_BASE,             0x80300000);
    ELEM_WR(CH_DIV_TOUT,        CHIN_DIV_TOUT);
    ELEM_WR(HIN,                1);
    ELEM_WR(WIN,                WIN);
    ELEM_START(ELEM_SUBFUNC_ADD);           // the operation is the subfunc

    int to = 20000000;                      // a refused start sets STATUS.err and never done
    while (!ELEM_DONE() && --to > 0) ;
    return to > 0 ? 0 : (int)ELEM_RD(STATUS);
}
```

Input range (matching the sim_elementwise tb): A, B = `($random%1024)/1024` ∈ (−1, 1).

---

## 5. Verification Flow

`tb/tb_soc_elementwise/` (same structure as tb_soc_softmax):

```bash
cd tb/tb_soc_elementwise
./build_run_elementwise.sh
```

The tb generates A, B + golden (`A op B`, FP16-quantized); the driver configures the registers and runs the hardware; the tb reads back, compares, and `$display`-prints (v2 style). Tolerance: `(|rel|>1%) and (|abs|>1)` (ElementWise uses an absolute threshold of **1**, because the value range is relatively large).

> **Verified**: Win=64, CHin=64, mode=add → `result small error` (PASS), 0 large error, error 0.000000.
> Change the subfunc (`ELEM_START(...)` and tb `EW_MODE`) to test sub/mul.

---

*Related: `src/operator/group/elem/`; `acc_elementwise_driver_hs.c`; `tb/tb_soc_elementwise/`.
Companion docs: [Softmax](operator-softmax.md) / [LayerNorm](operator-layernorm.md).*

---

## ★2026-07-15 Addendum: EL_TOUT_T16 tier / in-place safety / LLM accumulation use case

- **EL_TOUT_T16 private tier**: elem can independently run Tout16 (256bit/16-lane), decoupled from the global Tout (following the matrix MATRIX_TOUT_T16 pattern; the top-level aivado_acc_flat.v EL_AXI_DAT_WIDTH is wired symmetrically; the synthesis tcl / build.sh passes `+define+EL_TOUT_T16`). Verified in both simulation and on board (4096/4096 zero error, Tout8 zero regression).
- **★in-place safety (measured)**: OUT==A (or OUT==B) in-place accumulation is safe — the data dependency of elem's streaming credit pipeline guarantees "write OUT[k] happens after read A[k]". At 64×64, pushed against the burst boundary, zero error. You can do `out = out + B` without a scratch buffer.
- **LLM use cases**: ① hardware accumulation of MVM reduction block partial sums (replacing CPU soft-float, and eliminating the done early-report race at its root); ② residual add (res 278→3ms). Byte-for-byte identical layout to the matrix feature (stride=PIX*T, Hin=1, Win=T, Cin/Tout = number of channel groups), fed directly with zero reshape.
- **Approximate adder**: appx_FP16addFP16 truncates the +1 guard bit, ~1LSB drift; random testing measures rel_err=0, but along an accumulation chain it occasionally flips the argmax; when bit-for-bit consistency is required, fall back to CPU.
- **CSR window**: address = `ACC_CSR_BASE + ACC_WIN_ELEM × 0x40000 + offset`; use `ELEM_WR` from `acc_csr.h` instead of computing it (B4; before B4 it was window 2 + the 128+ register bias).
