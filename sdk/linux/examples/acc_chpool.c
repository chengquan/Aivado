//-----------------------------------------------------------------
// acc_chpool.c — Linux userspace Channel-Pooling self-check.
// Linux port of sdk/baremetal/examples/acc_chpool_verify.c.
//   - CSR via /dev/aivado_operator mmap (<OP>_WR / <OP>_RD from acc_csr.h)
//   - feature/output buffers in the driver's DMA pool (physical base from ioctl)
//   - software golden = channel mean; compare hardware output element-wise.
//-----------------------------------------------------------------
#include "../acc_operator.h"

#define TOUT              8
#define PIXEL_DATA_BYTES  16

#define WIN    8
#define CHIN   32
#define CHOUT  WIN
#define CHIN_DIV_TOUT   ((CHIN  + TOUT - 1) / TOUT)
#define CHOUT_DIV_TOUT  ((CHOUT + TOUT - 1) / TOUT)

// buffer offsets within the DMA pool
#define DAT_IN_OFF    0x00100000u
#define DAT_OUT_OFF   0x00300000u

#define IN_LINE_STRIDE     (WIN * PIXEL_DATA_BYTES)
#define IN_SURFACE_STRIDE  (IN_LINE_STRIDE * 1)
#define OUT_LINE_STRIDE    (1 * PIXEL_DATA_BYTES)
#define OUT_SURFACE_STRIDE (OUT_LINE_STRIDE * 1)


static volatile uint8_t *in_v, *out_v;       // CPU virtual pointers into DMA pool
static uint32_t in_phys, out_phys;           // physical addrs given to the HW

static void map_put(int w, int ch, u16 v){
    unsigned off = (ch/TOUT)*IN_SURFACE_STRIDE + w*TOUT*2 + (ch%TOUT)*2;
    *(volatile u16 *)(in_v + off) = v;
}
static u16 map_get_out(int ch){
    unsigned off = (ch/TOUT)*OUT_SURFACE_STRIDE + 0*TOUT*2 + (ch%TOUT)*2;
    return *(volatile u16 *)(out_v + off);
}

static void run_chpool(void){
    uint32_t rdata = 0;
    CHPOOL_WR(IN_BASE, in_phys);
    CHPOOL_WR(IN_GSTRIDE, IN_LINE_STRIDE);
    CHPOOL_WR(OUT_BASE, out_phys);
    CHPOOL_WR(M, WIN);
    CHPOOL_WR(N, CHIN);
    CHPOOL_WR(INV_N, acc_fp20_recip(CHIN));   // 1/n(FP20);CSR v1 写死 1/32
    CHPOOL_START(CHPOOL_SUBFUNC_MEAN);   // Buf_init, Pool_start
    int timeout = 50000000;
    while (rdata != 1 && --timeout > 0) rdata = CHPOOL_DONE();
    printf(timeout > 0 ? "Pool_done!\n" : "Pool TIMEOUT\n");
}

int main(void){
    printf("\n==== Aivado CHpool (Linux) self-checking test ====\n");
    if (yacc_open()) return 1;
    printf("DMA pool phys=0x%lx size=0x%lx\n", yacc_dma_phys, yacc_dma_size);

    in_v  = yacc_dma + DAT_IN_OFF;   in_phys  = (uint32_t)(yacc_dma_phys + DAT_IN_OFF);
    out_v = yacc_dma + DAT_OUT_OFF;  out_phys = (uint32_t)(yacc_dma_phys + DAT_OUT_OFF);

    acc_csr_wr(0, ACC_MODEL_SW, 0);   // operator datapath

    static float golden[WIN];
    for (int w = 0; w < WIN; w++) {
        float sum = 0.0f;
        for (int ch = 0; ch < CHIN; ch++) {
            float x = (float)((w*7 + ch*3) % 64) / 32.0f;
            u16 h = float_to_half(x);
            map_put(w, ch, h);
            sum += half_to_float(h);
        }
        golden[w] = sum / (float)CHIN;
    }
    for (int i = 0; i < 64; i++) *(volatile uint32_t *)(out_v + i*4) = 0;

    printf("input + golden ready\n");
    run_chpool();

    int errors = 0;
    for (int ch = 0; ch < CHOUT; ch++) {
        float hw = half_to_float(map_get_out(ch));
        float sw = golden[ch];
        float diff = hw - sw, rel = diff / (sw + 1e-6f);
        int bad = ((rel>0.01f)||(rel<-0.01f)) && ((diff>0.01f)||(diff<-0.01f));
        printf("  ch=%d hw=%.4f sw=%.4f %s\n", ch, hw, sw, bad?"MISMATCH":"ok");
        if (bad) errors++;
    }
    printf(errors==0 ? "==== CHpool VERIFY PASS ====\n" : "==== CHpool VERIFY FAIL ====\n");
    return errors ? 1 : 0;
}
