//-----------------------------------------------------------------
// acc_mvm.c — Linux userspace MVM (matrix-multiply, "afterF2W") self-check.
// Linux port of sdk/baremetal/examples/acc_mvm_verify.c.
//   - CSR via /dev/aivado_operator mmap (<OP>_WR / <OP>_RD from acc_csr.h)
//   - feature/weight/output buffers in the driver's DMA pool (physical base from ioctl)
//   - software golden = sum_chin feat*W; compare hardware output element-wise.
//
// FAITHFUL port of upstream sim_MVM_afterF2W (tasks_driver_DDR_MVM_afterF2W.vh
// + upstream yokatta_soc_tb.sv).  Same dimension model, same register sequence,
// same DDR layout tasks — only the sizes are shrunk for fast simulation.
//
// Dimension model (mirrors the tb's `defines):
//   Tout = 8,  Pixel_Data_Bytes = AXI_DAT_WIDTH/8 = 16
//   last_token = 0
//   Token      = TOKEN              (we use a small value)
//   Height = Win = Wout = Token-last_token = TOKEN
//   Hin = Hout = 1
//   Width_in  = Token              (reduction length over chin)
//   Width_out = MAX_CH_per_HEAD = CHOUT (output channels, one Tout group)
//   CHin  = ceil(Width_in /Tout)*Tout
//   CHout = ceil(Width_out/Tout)*Tout
//   WT_CHin  = Token (= reduction), WT_CHout = Width_out
//   Feature_Head = Weight_Head = 1
//
// Math (F2W_RunMVMFP16_soft):
//   out[wout][chout] = sum_{chin<Token} feature[win=wout][chin] * Wt[chin][chout]
//-----------------------------------------------------------------
#include "../acc_operator.h"

#define TOUT      8
#define TOKEN     16          // sim-shrunk (tb uses 250)
#define LAST_TOKEN 0
#define HEIGHT    (TOKEN - LAST_TOKEN)   // Win = Wout
#define WIDTH_IN  TOKEN
#define WIDTH_OUT 8           // = MAX_CH_per_HEAD

#define CHIN   (((WIDTH_IN  + TOUT-1)/TOUT)*TOUT)   // padded reduction ch
#define CHOUT  (((WIDTH_OUT + TOUT-1)/TOUT)*TOUT)   // padded output ch (=8)
#define CHIN_DIV_TOUT  ((CHIN  + TOUT-1)/TOUT)
#define CHOUT_DIV_TOUT ((CHOUT + TOUT-1)/TOUT)
#define WT_CHIN  TOKEN                              // weight row count
#define WT_CHOUT WIDTH_OUT
#define WT_CHOUT_DIV_TOUT ((WT_CHOUT + TOUT-1)/TOUT)

#define PIXEL_DATA_BYTES 16

// buffer offsets within the DMA pool
#define DAT_IN_OFF    0x000000u
#define WT_OFF        0x100000u
#define DAT_OUT_OFF   0x200000u

// strides (exactly the tb's `defines, with Hin=Hout=1)
#define DAT_IN_HEAD_STRIDE   (PIXEL_DATA_BYTES * HEIGHT * 1 * CHIN_DIV_TOUT)
#define DAT_IN_LINE_STRIDE   (PIXEL_DATA_BYTES * HEIGHT * 1)
#define WT_IN_HEAD_STRIDE    (PIXEL_DATA_BYTES * WT_CHIN * WT_CHOUT_DIV_TOUT)
#define WT_IN_LINE_STRIDE    (PIXEL_DATA_BYTES * WT_CHIN)
#define DAT_OUT_HEAD_STRIDE  (PIXEL_DATA_BYTES * HEIGHT * 1 * CHOUT_DIV_TOUT)
#define DAT_OUT_LINE_STRIDE  (PIXEL_DATA_BYTES * HEIGHT * 1)


static volatile uint8_t *dat_in_v, *wt_v, *dat_out_v;   // CPU virtual pointers into DMA pool
static uint32_t dat_in_p, wt_p, dat_out_p;              // physical addrs given to the HW

// ---- DDR layout tasks (mirror basic_tasks.vh / tasks_driver_DDR_MVM_afterF2W.vh) ----
// General_Map_Feature_Data: mem[Height*Width*(chin/Tout)+win] , lane=chin%Tout
// Hin=1, Height(map arg)=Hin=1, Width=Win=HEIGHT(token positions).
// => byte off = (Win*(chin/Tout) + win)*16 + (chin%Tout)*2
static void feat_put(volatile uint8_t *base,int win,int chin,u16 v){
    unsigned mem = (unsigned)(chin/TOUT)*HEIGHT + win;
    *(volatile u16*)(base + mem*16 + (chin%TOUT)*2)=v;
}
// General_DeMap_Feature_Data on output: mem[Wout*Hout*(chout/Tout)+wout], lane=chout%Tout
static u16 out_get(volatile uint8_t *base,int wout,int chout){
    unsigned mem = (unsigned)(chout/TOUT)*HEIGHT + wout;
    return *(volatile u16*)(base + mem*16 + (chout%TOUT)*2);
}
// General_Map_Wt_F2W_Data: mem[WT_CHin*(chout/Tout)+chin], lane=chout%Tout
static void wt_put(volatile uint8_t *base,int chin,int chout,u16 v){
    unsigned mem = (unsigned)(chout/TOUT)*WT_CHIN + chin;
    *(volatile u16*)(base + mem*16 + (chout%TOUT)*2)=v;
}

static void run_mvm(void){
    uint32_t rdata=0;
    // head_cfg = (Feature_Head/Weight_Head-1)*65536 + dat_head*256 + wt_head
    //          = 0 + 1*256 + 1  (single head)
    uint32_t head_cfg = (0u<<16) | 1u;   // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    GEMM_WR(WT_BASE, wt_p);
    GEMM_WR(ACT_BASE, dat_in_p);
    GEMM_WR(ACT_HSTRIDE, DAT_IN_HEAD_STRIDE);
    GEMM_WR(ACT_GSTRIDE, DAT_IN_LINE_STRIDE);
    GEMM_WR(OUT_BASE, dat_out_p);
    GEMM_WR(OUT_HSTRIDE, DAT_OUT_HEAD_STRIDE);
    GEMM_WR(OUT_GSTRIDE, DAT_OUT_LINE_STRIDE);
    GEMM_WR(WT_HSTRIDE, WT_IN_HEAD_STRIDE);
    GEMM_WR(WT_GSTRIDE, WT_IN_LINE_STRIDE);
    // EXACTLY as the tb's RunDDR_MVM_afterF2W:
    GEMM_WR(N, WIDTH_OUT);              // n = 输出个数
    GEMM_WR(K, TOKEN);                  // k = 归约长度
    GEMM_WR(M, TOKEN - LAST_TOKEN);     // m = 行数
    GEMM_WR(SCALE, 0x3e000);                // FP16_rsqrt sentinel
    GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25));
    GEMM_WR(BIAS_BASE, 0);                       // Out_to_BRAM, In_from_BRAM = 0
    GEMM_START(GEMM_SUBFUNC_AW);                    // start
    int timeout=50000000;
    while(rdata!=1 && --timeout>0) rdata=GEMM_DONE();
    printf(timeout>0?"MVM done!\n":"MVM TIMEOUT\n");
}

int main(void){
    printf("\n==== Aivado MVM (afterF2W, Linux) self-checking test ====\n");
    if (yacc_open()) return 1;
    printf("DMA pool phys=0x%lx size=0x%lx\n", yacc_dma_phys, yacc_dma_size);

    dat_in_v  = yacc_dma + DAT_IN_OFF;   dat_in_p  = (uint32_t)(yacc_dma_phys + DAT_IN_OFF);
    wt_v      = yacc_dma + WT_OFF;       wt_p      = (uint32_t)(yacc_dma_phys + WT_OFF);
    dat_out_v = yacc_dma + DAT_OUT_OFF;  dat_out_p = (uint32_t)(yacc_dma_phys + DAT_OUT_OFF);

    acc_csr_wr(0, ACC_MODEL_SW, 0);

    // weights Wt[chin][chout] (chin over Token, chout over WIDTH_OUT)
    static float W[TOKEN][WIDTH_OUT];
    for(int ci=0;ci<TOKEN;ci++)
        for(int co=0;co<WIDTH_OUT;co++){
            float w=(float)(((ci*3+co*5)%16))/16.0f - 0.5f;  // ~[-0.5,0.5)
            u16 h=float_to_half(w); wt_put(wt_v,ci,co,h);
            W[ci][co]=half_to_float(h);
        }

    // feature[win][chin] + golden out[wout][chout] = sum_chin feat*W
    static float golden[HEIGHT][WIDTH_OUT];
    for(int win=0;win<HEIGHT;win++){
        float xs[TOKEN];
        for(int ci=0;ci<TOKEN;ci++){
            float x=(float)(((win*7+ci*3)%16))/16.0f;   // [0,1)
            u16 h=float_to_half(x); feat_put(dat_in_v,win,ci,h);
            xs[ci]=half_to_float(h);
        }
        for(int co=0;co<WIDTH_OUT;co++){
            float acc=0;
            for(int ci=0;ci<TOKEN;ci++) acc+=xs[ci]*W[ci][co];
            golden[win][co]=acc;
        }
    }
    // zero output region
    for(int i=0;i<HEIGHT*16/4 + 64;i++) *(volatile uint32_t*)(dat_out_v+i*4)=0;
    printf("feature + weights + golden ready\n");

    run_mvm();

    int errors=0;
    for(int wout=0;wout<HEIGHT;wout++)
        for(int co=0;co<WIDTH_OUT;co++){
            float hw=half_to_float(out_get(dat_out_v,wout,co));
            float sw=golden[wout][co];
            float diff=hw-sw, rel=diff/(sw>=0?sw+1e-6f:sw-1e-6f);
            int bad=((rel>0.02f)||(rel<-0.02f)) && ((diff>0.02f)||(diff<-0.02f));
            if(bad){
                errors++;
                if(errors<=12){
                    printf("  MISMATCH w=%d co=%d hw=%.4f sw=%.4f\n",wout,co,hw,sw);
                }
            }
        }
    printf("checked = %d\n", HEIGHT*WIDTH_OUT);
    printf(errors==0 ? "==== MVM VERIFY PASS ====\n" : "==== MVM VERIFY FAIL ====\n");
    return errors?1:0;
}
