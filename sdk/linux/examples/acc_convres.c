//-----------------------------------------------------------------
// acc_convres.c — Linux userspace FP16xINT4 2D-conv + residual-add self-check.
// Linux port of sdk/baremetal/examples/acc_convres_verify.c.
//   - CSR via /dev/aivado_operator mmap (<OP>_WR / <OP>_RD from acc_csr.h)
//   - feature/weight/residual/output buffers in the driver's DMA pool
//     (physical base from ioctl; CPU touches the mmapped virtual pointer).
//
// MECHANICAL port: all math, register sequence, dimensions, layout, golden
// are byte-for-byte identical to the bare-metal version. Only memory/register
// access is changed: absolute DRAM bases -> non-overlapping pool offsets, and
// CSR base-address programming uses the physical pool addresses.
//
// NOTE on ECC: the integrated CONV_BUF.v instantiates ECC decoders but their
// outputs are dangling (DAT_buf_out/WT_buf_out use the RAW SRAM words, lines
// 470/815). So the ECC path is already a no-op -> we write PLAIN feature
// (General_Map_Feature_Data) and PLAIN packed weights (Map_Weight_Tout, the
// commented "else" path memory[WT/4+i]=wt_mem[i]) to DRAM, no ECC/SEU.
//
// Math:
//   conv[chout][hout][wout] = sum_{ky,kx,chin} feat[hin][win][chin] * Wt[chout][chin][ky][kx]
//     hin=Sy*hout+ky-Py, win=Sx*wout+kx-Px ; INT4 weight used as signed int.
//   out = conv + Res_Add        (EW_MODE=0 add, RELU_EN=0)
//
// Conv reg block is bias 0 (regs 2..33), reg+1=done.
//-----------------------------------------------------------------
#include "../acc_operator.h"

#define TOUT  8
#define TIN   16
#define TIN_DIV_TOUT  ((TIN+TOUT-1)/TOUT)   // 2

#define CHIN   16
#define CHOUT  8
#define WIN    4
#define HIN    4
#define KX     2
#define KY     2
#define SX     1
#define SY     1
#define PX     0
#define PY     0
#define PLEFT  0
#define PRIGHT 0
#define WOUT  ((WIN+PLEFT+PRIGHT-KX)/SX+1)   // 3
#define HOUT  ((HIN+2*PY-KY)/SY+1)           // 3

#define CHIN_DIV_TOUT   ((CHIN+TOUT-1)/TOUT)    // 2
#define CHOUT_DIV_TOUT  ((CHOUT+TOUT-1)/TOUT)   // 1
#define WT_CHIN_DIV_TIN ((CHIN+TIN-1)/TIN)      // 1
#define CHOUT_PAD  (CHOUT_DIV_TOUT*TOUT)
#define CHIN_PAD_TIN (WT_CHIN_DIV_TIN*TIN)

#define PIXEL 16

// buffer offsets within the DMA pool (map of absolute bare-metal DRAM bases:
// 0x80100000/0x80300000/0x80400000/0x80500000 -> non-overlapping pool offsets)
#define DAT_IN_OFF   0x000000u
#define WT_OFF       0x100000u
#define RES_OFF      0x200000u
#define DAT_OUT_OFF  0x300000u

// conv strides (upstream yokatta_soc_tb.sv): surface = whole CHin-group plane, line = one row
#define DAT_IN_SURFACE_STRIDE  (PIXEL*WIN*HIN)
#define DAT_IN_LINE_STRIDE     (PIXEL*WIN)
#define DAT_OUT_SURFACE_STRIDE (PIXEL*WOUT*HOUT)
#define DAT_OUT_LINE_STRIDE    (PIXEL*WOUT)
#define RES_SURFACE_STRIDE     (PIXEL*WOUT*HOUT)
#define RES_LINE_STRIDE        (PIXEL*WOUT)

// weight size (bits) = Kx*Ky*CHout_pad*CHin_pad_tin*WT_DW
#define WT_DW 4
#define WT_SIZE_IN_BITS (KX*KY*CHOUT_PAD*CHIN_PAD_TIN*WT_DW)


// CPU virtual pointers into the DMA pool, and physical addrs given to the HW
static volatile uint8_t *dat_in_v, *wt_v, *res_v, *dat_out_v;
static uint32_t dat_in_p, wt_p, res_p, dat_out_p;

// ---- feature/out/res: General_Map_Feature_Data (Hin>=1) ----
// mem[Hin*Win*(chin/Tout) + hin*Win + win], lane = chin%Tout
static void feat_put(int hin,int win,int chin,u16 v){
    unsigned mem = (unsigned)(chin/TOUT)*HIN*WIN + hin*WIN + win;
    *(volatile u16*)(dat_in_v + mem*16 + (chin%TOUT)*2)=v;
}
static void res_put(int hout,int wout,int chout,u16 v){
    unsigned mem = (unsigned)(chout/TOUT)*HOUT*WOUT + hout*WOUT + wout;
    *(volatile u16*)(res_v + mem*16 + (chout%TOUT)*2)=v;
}
static u16 out_get(int hout,int wout,int chout){
    unsigned mem = (unsigned)(chout/TOUT)*HOUT*WOUT + hout*WOUT + wout;
    return *(volatile u16*)(dat_out_v + mem*16 + (chout%TOUT)*2);
}

// ---- weight: Map_Weight_Tout packing into 32-bit words ----
// 6-D order: [choutg][ching][ky][kx][tout][tin_out], each addr = WT_DW*Tout=32 bits.
// within an addr: lane tin (0..Tout-1) holds weight_reorg[..][tout][tin_out*Tout+tin].
// weight_in[chout][chin][ky][kx], chout=choutg*Tout+tout, chin=ching*Tin+tin.
static int8_t Wq[CHOUT][CHIN][KY][KX];   // signed INT4 stored in int8
static void build_weight_dram(void){
    volatile uint32_t *wt = (volatile uint32_t*)wt_v;
    unsigned addr=0;
    for(int cog=0; cog<CHOUT_DIV_TOUT; cog++)
     for(int cig=0; cig<WT_CHIN_DIV_TIN; cig++)
      for(int ky=0; ky<KY; ky++)
       for(int kx=0; kx<KX; kx++)
        for(int tout=0; tout<TOUT; tout++)
         for(int tio=0; tio<TIN_DIV_TOUT; tio++){
            uint32_t word=0;
            for(int lane=0; lane<TOUT; lane++){
                int tin = tio*TOUT + lane;
                int chout = cog*TOUT + tout;
                int chin  = cig*TIN  + tin;
                int8_t w = (chout<CHOUT && chin<CHIN) ? Wq[chout][chin][ky][kx] : 0;
                word |= ((uint32_t)(w & 0xF)) << (lane*WT_DW);   // 4-bit lane
            }
            wt[addr++] = word;
         }
}

static void run_convres(void){
    uint32_t rdata=0;
    CONVFP_WR(CHIN, CHIN_PAD_TIN);         // CHin (= WT_CHin_Padding_with_Tin)
    CONVFP_WR(WIN, WIN);
    CONVFP_WR(HIN, HIN);
    CONVFP_WR(WOUT, WOUT);
    CONVFP_WR(HOUT, HOUT);
    CONVFP_WR(CHOUT, CHOUT_PAD);            // CHout (= CHout_Padding)
    CONVFP_WR(EFFECT_PIXEL, WOUT*HOUT);            // effect_pixel
    CONVFP_WR(IN_BASE, dat_in_p);
    CONVFP_WR(WT_BASE, wt_p);
    CONVFP_WR(WT_SIZE_BITS, WT_SIZE_IN_BITS);
    CONVFP_WR(OUT_BASE, dat_out_p);
    CONVFP_WR(ACT, (0u<<1)|0u);          // {ew_mode=0(add), relu_en=0}
    CONVFP_WR(PAD, ACC_FLD(CONVFP_PY, PY) | ACC_FLD(CONVFP_PX, PX));
    CONVFP_WR(STRIDE, ACC_FLD(CONVFP_SX, SX) | ACC_FLD(CONVFP_SY, SY));
    CONVFP_WR(KERNEL, ACC_FLD(CONVFP_KX, KX) | ACC_FLD(CONVFP_KY, KY));
    CONVFP_WR(REUSE, (0u<<1)|0u);          // {dat_reuse=0, wt_reuse=0}
    CONVFP_WR(BN_BASE, 0);                   // BN_base
    CONVFP_WR(RESADD_BASE, res_p);               // ResAdd_base
    CONVFP_WR(POST_RELU, 0);                   // {BN_relu, ResAdd_relu}
    CONVFP_WR(IN_SURFACE_STRIDE, DAT_IN_SURFACE_STRIDE);
    CONVFP_WR(IN_LINE_STRIDE, DAT_IN_LINE_STRIDE);
    CONVFP_WR(OUT_SURFACE_STRIDE, DAT_OUT_SURFACE_STRIDE);
    CONVFP_WR(OUT_LINE_STRIDE, DAT_OUT_LINE_STRIDE);
    // start bits [0]dma_DAT [1]dma_WT [2]buf_init [3]fsm_dat [4]fsm_wt
    //            [8]wdma [10]ResAdd  -> 0b10100011111 = 0x51F  (tb 101_0001_1111)
    CONVFP_WR(LAUNCH, 0x51F); CONVFP_START(CONVFP_SUBFUNC_CONV);               // Res conv path start
    int timeout=50000000;
    while(rdata!=1 && --timeout>0) rdata=CONVFP_DONE();
    printf(timeout>0?"CONVRES done!\n":"CONVRES TIMEOUT\n");
}

int main(void){
    printf("\n==== Aivado conv_res (FP16xINT4 + ResAdd) self-checking test ====\n");
    if (yacc_open()) return 1;
    printf("DMA pool phys=0x%lx size=0x%lx\n", yacc_dma_phys, yacc_dma_size);

    dat_in_v  = yacc_dma + DAT_IN_OFF;   dat_in_p  = (uint32_t)(yacc_dma_phys + DAT_IN_OFF);
    wt_v      = yacc_dma + WT_OFF;       wt_p      = (uint32_t)(yacc_dma_phys + WT_OFF);
    res_v     = yacc_dma + RES_OFF;      res_p     = (uint32_t)(yacc_dma_phys + RES_OFF);
    dat_out_v = yacc_dma + DAT_OUT_OFF;  dat_out_p = (uint32_t)(yacc_dma_phys + DAT_OUT_OFF);

    acc_csr_wr(0, ACC_MODEL_SW, 0);   // operator datapath

    // weights: signed INT4 in [-8,7]
    for(int co=0;co<CHOUT;co++)
     for(int ci=0;ci<CHIN;ci++)
      for(int ky=0;ky<KY;ky++)
       for(int kx=0;kx<KX;kx++)
        Wq[co][ci][ky][kx] = (int8_t)(((co + ci*2 + ky*3 + kx*5) % 9) - 4);  // -4..4
    build_weight_dram();

    // feature[hin][win][chin], FP16
    static float feat[HIN][WIN][CHIN];
    for(int hi=0;hi<HIN;hi++)
     for(int wi=0;wi<WIN;wi++)
      for(int ci=0;ci<CHIN;ci++){
        float x=(float)(((hi*5+wi*3+ci*7)%16))/32.0f;   // [0,0.5)
        u16 h=float_to_half(x); feat_put(hi,wi,ci,h);
        feat[hi][wi][ci]=half_to_float(h);
      }

    // residual[hout][wout][chout], FP16
    static float res[HOUT][WOUT][CHOUT];
    for(int ho=0;ho<HOUT;ho++)
     for(int wo=0;wo<WOUT;wo++)
      for(int co=0;co<CHOUT;co++){
        float x=(float)(((ho*3+wo*7+co*5)%16))/16.0f - 0.4f;
        u16 h=float_to_half(x); res_put(ho,wo,co,h);
        res[ho][wo][co]=half_to_float(h);
      }

    // golden conv + res
    static float golden[HOUT][WOUT][CHOUT];
    for(int co=0;co<CHOUT;co++)
     for(int ho=0;ho<HOUT;ho++)
      for(int wo=0;wo<WOUT;wo++){
        float acc=0;
        for(int ky=0;ky<KY;ky++)
         for(int kx=0;kx<KX;kx++)
          for(int ci=0;ci<CHIN;ci++){
            int hi=SY*ho+ky-PY, wi=SX*wo+kx-PX;
            float d = (hi<0||hi>=HIN||wi<0||wi>=WIN) ? 0.0f : feat[hi][wi][ci];
            acc += d * (float)Wq[co][ci][ky][kx];
          }
        golden[ho][wo][co] = acc + res[ho][wo][co];     // EW add
      }

    for(int i=0;i<HOUT*WOUT*CHOUT_DIV_TOUT*16/4 + 64;i++) *(volatile uint32_t*)(dat_out_v+i*4)=0;
    printf("feature + weights + res + golden ready\n");

    run_convres();

    int errors=0;
    for(int ho=0;ho<HOUT;ho++)
     for(int wo=0;wo<WOUT;wo++)
      for(int co=0;co<CHOUT;co++){
        float hw=half_to_float(out_get(ho,wo,co));
        float sw=golden[ho][wo][co];
        float diff=hw-sw, rel=diff/(sw>=0?sw+1e-6f:sw-1e-6f);
        int bad=((rel>0.03f)||(rel<-0.03f)) && ((diff>0.03f)||(diff<-0.03f));
        if(bad){
            errors++;
            if(errors<=16){
                printf("  MISMATCH h=%d w=%d co=%d hw=%.4f sw=%.4f\n",
                       ho, wo, co, hw, sw);
            }
        }
      }
    printf("checked = %d\n", HOUT*WOUT*CHOUT);
    printf(errors==0 ? "==== CONVRES VERIFY PASS ====\n" : "==== CONVRES VERIFY FAIL ====\n");
    return errors?1:0;
}
