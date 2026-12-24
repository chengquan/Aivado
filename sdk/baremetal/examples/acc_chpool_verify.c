//-----------------------------------------------------------------
// acc_chpool_verify.c
//-----------------------------------------------------------------
// Self-checking Channel-Pooling test on the BiRISC-V SoC.
// Mirrors the original upstream sim_CH_pool methodology:
//   1. build a known FP16 input feature map in shared DRAM (mapped layout),
//   2. compute a SOFTWARE golden = channel-mean (sum over CHin / CHin),
//   3. run the accelerator (CSR program + start + poll done),
//   4. read the hardware output back and COMPARE against golden with the
//      same tolerance the original tb used (rel err >1% AND abs err >0.01).
//
// FP16 is IEEE-754 half (1-5-10), matching rtl/operator/common/fp. We do the
// float<->half conversion in software (no hardware FP on this core).
//
// Uses a small problem size (Win x CHin) so the sim finishes quickly while
// still exercising the full operator + DMA datapath.
//-----------------------------------------------------------------
#include "../bm.h"
#include "acc_addr_map.h"
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

//============ accelerator constants ============
#define TOUT              8
#define MAX_DAT_DW        16
#define PIXEL_DATA_BYTES  16      // (MAX_DAT_DW*TOUT)/8 = 16 bytes per mapped pixel group

//============ small CHpool problem ============
#define WIN    8         // spatial width  (Hin=1)
#define CHIN   32        // input channels  -> pooled to a single mean per (h,w)
#define CHOUT  WIN       // CHpool maps WIN positions to CHOUT channels of the 1x1 output
#define CHIN_DIV_TOUT   ((CHIN  + TOUT - 1) / TOUT)   // 4
#define CHOUT_DIV_TOUT  ((CHOUT + TOUT - 1) / TOUT)   // 1

#define DAT_IN_BASE_ADDR   0x80100000u
#define DAT_OUT_BASE_ADDR  0x80400000u

// mapped strides (bytes), per SDK Malloc_Feature: line=W*Tout*2, surface=line*H
#define IN_LINE_STRIDE     (WIN * PIXEL_DATA_BYTES)
#define IN_SURFACE_STRIDE  (IN_LINE_STRIDE * 1)
#define OUT_LINE_STRIDE    (1 * PIXEL_DATA_BYTES)
#define OUT_SURFACE_STRIDE (OUT_LINE_STRIDE * 1)

//============ CSR helpers ============

//============ IEEE-754 half <-> float (software) ============
typedef unsigned short u16;

static float half_to_float(u16 h)
{
    unsigned sign = (h >> 15) & 1;
    unsigned exp  = (h >> 10) & 0x1f;
    unsigned man  = h & 0x3ff;
    float val;
    if (exp == 0) {                       // subnormal / zero
        val = (float)man / 1024.0f;
        // 2^-14
        for (int i = 0; i < 14; i++) val /= 2.0f;
    } else if (exp == 0x1f) {             // inf/nan -> treat as large
        val = (man ? 0.0f : 1e30f);
    } else {
        val = 1.0f + (float)man / 1024.0f;
        int e = (int)exp - 15;
        if (e >= 0) for (int i = 0; i < e; i++)  val *= 2.0f;
        else        for (int i = 0; i < -e; i++) val /= 2.0f;
    }
    return sign ? -val : val;
}

static u16 float_to_half(float f)
{
    unsigned sign = 0;
    if (f < 0) { sign = 1; f = -f; }
    if (f == 0.0f) return (u16)(sign << 15);
    // normalize into [1,2) tracking exponent
    int e = 0;
    while (f >= 2.0f) { f /= 2.0f; e++; }
    while (f <  1.0f) { f *= 2.0f; e--; }
    int exp = e + 15;
    if (exp <= 0)  return (u16)(sign << 15);       // underflow -> 0
    if (exp >= 31) return (u16)((sign << 15) | (0x1f << 10)); // overflow -> inf
    unsigned man = (unsigned)((f - 1.0f) * 1024.0f + 0.5f);
    if (man >= 1024) { man = 0; exp++; }           // mantissa rounded up to 2.0
    return (u16)((sign << 15) | ((exp & 0x1f) << 10) | (man & 0x3ff));
}

static inline float fabsf_(float x) { return x < 0 ? -x : x; }

//============ mapped-layout helpers (Tout-interleaved, FP16=2 bytes) ============
// Store one channel value (FP16) at mapped position (w, ch) of a 1-row feature.
static void map_put(uint32_t base, int w, int ch, u16 v)
{
    // dst byte = (ch/Tout)*surface_stride + w*Tout*2 + (ch%Tout)*2   (Hin=1)
    unsigned off = (ch / TOUT) * IN_SURFACE_STRIDE + w * TOUT * 2 + (ch % TOUT) * 2;
    *(volatile u16 *)(base + off) = v;
}
// Read one output channel value (FP16) at mapped position (ch) of the 1x1 output.
static u16 map_get_out(uint32_t base, int ch)
{
    unsigned off = (ch / TOUT) * OUT_SURFACE_STRIDE + 0 * TOUT * 2 + (ch % TOUT) * 2;
    return *(volatile u16 *)(base + off);
}

static void run_chpool(void)
{
    uint32_t rdata = 0;
    CHPOOL_WR(IN_BASE, DAT_IN_BASE_ADDR);
    CHPOOL_WR(IN_GSTRIDE, IN_LINE_STRIDE);
    CHPOOL_WR(OUT_BASE, DAT_OUT_BASE_ADDR);
    CHPOOL_WR(M, WIN);
    CHPOOL_WR(N, CHIN);
    CHPOOL_WR(INV_N, acc_fp20_recip(CHIN));   // 1/n(FP20),n = CHIN
    CHPOOL_START(CHPOOL_SUBFUNC_MEAN);   // Buf_init, Pool_start
    int timeout = 5000000;
    while (rdata != 1 && --timeout > 0) rdata = CHPOOL_DONE();
    uart_puts(timeout > 0 ? "Pool_done!\n" : "Pool TIMEOUT\n");
}

int main(void)
{
    uart_puts("\n==== Aivado CHpool self-checking test ====\n");

    // operator datapath mode
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    // 1) Build FP16 input in shared DRAM + 2) compute golden channel-mean.
    //    input[w][ch] = a small deterministic pattern in [0,2).
    static float golden[WIN];
    for (int w = 0; w < WIN; w++) {
        float sum = 0.0f;
        for (int ch = 0; ch < CHIN; ch++) {
            float x = (float)((w * 7 + ch * 3) % 64) / 32.0f;   // 0..~2
            u16 h = float_to_half(x);
            map_put(DAT_IN_BASE_ADDR, w, ch, h);
            sum += half_to_float(h);          // accumulate the actually-stored value
        }
        golden[w] = sum / (float)CHIN;        // CHpool = channel mean
    }
    // clear output region
    for (int i = 0; i < 64; i++) *(volatile uint32_t *)(DAT_OUT_BASE_ADDR + i*4) = 0;

    // Push CPU-written input (and the output clear) from D-cache to DRAM so the
    // accelerator DMA sees real data, not stale cache contents.
    dcache_flush();
    uart_puts("input + golden ready (cache flushed)\n");

    // 3) run accelerator
    run_chpool();

    // Drop stale cache lines so we read what the accelerator wrote to DRAM.
    dcache_invalidate();

    // 4) read back hardware output and compare (CHOUT channels = WIN means)
    int errors = 0;
    for (int ch = 0; ch < CHOUT; ch++) {
        float hw = half_to_float(map_get_out(DAT_OUT_BASE_ADDR, ch));
        float sw = golden[ch];
        float diff = hw - sw;
        float rel  = diff / (sw + 0.000001f);
        int bad = ((rel > 0.01f) || (rel < -0.01f)) &&
                  ((diff > 0.01f) || (diff < -0.01f));
        uart_puts("  ch="); uart_puthex(ch);
        uart_puts(" hw*1000="); uart_puthex((uint32_t)(hw * 1000.0f));
        uart_puts(" sw*1000="); uart_puthex((uint32_t)(sw * 1000.0f));
        uart_puts(bad ? "  MISMATCH\n" : "  ok\n");
        if (bad) errors++;
    }
    uart_puts(errors == 0 ? "==== CHpool VERIFY PASS ====\n"
                          : "==== CHpool VERIFY FAIL ====\n");
    for (;;) { }
    return 0;
}
