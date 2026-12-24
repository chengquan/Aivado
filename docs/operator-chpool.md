# Aivado Accelerator — CHpool (Channel Pooling) Operator: Operation & Configuration Guide

**Channel mean-pooling hardware operator. At each spatial position it averages over CHin channels; the means of WIN positions become the CHOUT channels of a 1×1 output.**

> Applies to: `src/operator/group/matrix/` (CHpool is a member of the matrix group). CSR @ `0x96000000`, control window `ACC_WIN_CHPOOL`.

---

## 1. What It Computes

```
For each spatial position w:
  out_mean[w] = (1/CHin) · Σ_ch in[w][ch]          // mean over all channels at this position
Output layout: WIN out_mean values -> the CHOUT (=WIN) channels of the 1x1 output
  out[h=0][w=0][ch=w] = out_mean[w]                // mean of position w -> output channel w
```
In other words, it pools `[W][CHin]` down to `[1][1][W]` (a W→CH transpose plus a per-channel mean). Pure mean, no weights.

---

## 2. Register Configuration

chpool has its own control window **`ACC_WIN_CHPOOL`** (window 8 on the shipped SoC; the number comes from `acc_addr_map.h`).
Full generated table: a document that is not in this release. From C: `CHPOOL_WR(REG, v)` / `CHPOOL_START(CHPOOL_SUBFUNC_MEAN)` / `CHPOOL_DONE()`.

| Register (offset) | Meaning | Typical value (WIN=250, CHin=32) |
|---|---|---|
| `IN_BASE` (0x40) | input base | `0x80100000` |
| `IN_LINE_STRIDE` (0x44) | bytes between channel groups = `Pixel·Win` | `4000` |
| `OUT_BASE` (0x48) | output base | `0x80400000` |
| `WIN` (0x80) | spatial width (number of positions) | `250` |
| `CH_DIV_TOUT` (0x84) | `ceil(CHin/Tout)` | `4` |
| start | `CHPOOL_START(CHPOOL_SUBFUNC_MEAN)` | — |

Read back `STATUS` (0x04): `done[0]` (`CHPOOL_DONE()`), `err[1]` = the start was refused (no done follows; poll with a timeout); `CYCLES` (0x0C).

> Before B4 chpool shared the Matrix registers (base 192, start = reg17 bit6 `0x40`). The input surface stride, the output
> strides and `CHout_div_Tout` (old reg4 / 7 / 8 / 11) had no reader in the RTL and are gone: the output is always
> `Wout = 1`, packed at `Pixel` bytes per channel group.

---

## 3. Data Layout

**Input** (`[W][CHin]`, Hin=1, channel-group):
```
byte = in_base + (ch/Tout)*(Pixel·Win) + w*(Tout·2) + (ch%Tout)*2
```

**Output** (`[1][1][CHout]`, Wout=1, each channel is the mean of one position):
```
byte = out_base + (ch/Tout)*(Pixel·1) + 0 + (ch%Tout)*2      // ch = original position w
```

```c
static void map_put(uint32_t b,int w,int ch,uint16_t v){      // input
    *(volatile uint16_t*)(b + (ch/TOUT)*(PIX*WIN) + w*TOUT*2 + (ch%TOUT)*2) = v;
}
static uint16_t map_get_out(uint32_t b,int ch){               // output (ch = position w)
    return *(volatile uint16_t*)(b + (ch/TOUT)*(PIX*1) + (ch%TOUT)*2);
}
```

---

## 4. Configuration Example

Full version in `sdk/baremetal/examples/acc_chpool_driver_hs.c`:

```c
#include "acc_addr_map.h"   // ACC_CSR_BASE, ACC_WIN_<op>(windows of this SoC)
#include "acc_csr.h"        // <OP>_WR / <OP>_START / <OP>_DONE + every <op>_csr.h
#define WIN 250
#define CHIN 32
#define CHIN_DIV_TOUT  ((CHIN+7)/8)    // 4
#define IN_LINE  (16*WIN)              // 4000

int run_chpool(void){
    CHPOOL_WR(IN_BASE,        0x80100000);
    CHPOOL_WR(IN_LINE_STRIDE, IN_LINE);
    CHPOOL_WR(OUT_BASE,       0x80400000);
    CHPOOL_WR(WIN,            WIN);
    CHPOOL_WR(CH_DIV_TOUT,    CHIN_DIV_TOUT);
    CHPOOL_START(CHPOOL_SUBFUNC_MEAN);

    int to = 20000000;                 // a refused start sets STATUS.err and never done
    while (!CHPOOL_DONE() && --to > 0) ;
    return to > 0 ? 0 : (int)CHPOOL_RD(STATUS);
}
```

Input range (matching the sim_CH_pool tb): `($random%128)/256` ∈ [0, 0.5).

---

## 5. Verification Flow

`tb/tb_soc_chpool/`:
```bash
cd tb/tb_soc_chpool
./build_run_chpool.sh
```
The tb generates the input plus a golden reference (channel mean, FP16-quantized), the driver configures the registers and runs the hardware, and the tb reads back, compares, and `$display`s (v2 style).
Tolerance: `(|rel|>1%) and (|abs|>0.01)`.

> **Verified**: WIN=250, CHin=32 → `result small error` (PASS), 0 large error, error 0.000000.

---

*Related: `acc_chpool_driver_hs.c`; `tb/tb_soc_chpool/`. Companion docs: [Softmax](operator-softmax.md) /
[LayerNorm](operator-layernorm.md) / [ElementWise](operator-elementwise.md).*
