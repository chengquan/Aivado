//-----------------------------------------------------------------
// acc_convres_driver_hs.c
//-----------------------------------------------------------------
// Self-checking FP16xINT4 2D-conv + residual-add test.
// FAITHFUL port of upstream sim_MVM_conv_res
// (task_FP16INT4_conv_res.vh + FP16INT4_activation_tasks.vh + upstream yokatta_soc_tb.sv).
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
#include "../bm.h"
#include "../irq.h"   // 中断(可选):-DUSE_IRQ 走中断,默认轮询

#ifndef CONV_RES_MODE
#define CONV_RES_MODE 1   // 1=conv_res(+ResAdd), 0=plain conv
#endif
// 阵列并行度 Tout 可编译期覆盖:-DTOUT=16 跟 RTL 的 +define+TOUT_T16 配套。
//   不传 → 默认 8。下面所有 *_DIV_TOUT / *_PAD / lane 打包都从 TOUT 派生,自动跟。
#ifndef TOUT
#define TOUT  8
#endif
#ifndef TIN
#define TIN   16   // 须 = RTL base_Tin(TIN_T8/16/32)。Tout32 时 base_Tin=32 → 必须 -DTIN=32 + +define+TIN_T32
#endif
#define TIN_DIV_TOUT  ((TIN+TOUT-1)/TOUT)   // 2

#define CHIN   16
#define CHOUT  TOUT   // CHout 取一整组(=Tout):Tout=8→8, Tout=16→16。避开"通道不满一组"的 padding 边界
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

// 像素字节槽 = Tout 个通道 × 2 字节(FP16)= HW 的 Pixel_Data_Bytes(AXI_DAT_WIDTH>>3)。
//   Tout=8→16, Tout=16→32。必须随 Tout,否则行/面 stride 与 HW 突发内像素步长不一致(Tout=16 错位)。
#define PIXEL (TOUT*2)

#define DAT_IN_BASE   0x80100000u
#define WT_BASE       0x80300000u
#define RES_BASE      0x80400000u
#define DAT_OUT_BASE  0x80500000u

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

// conv 控制窗口:默认布局 = 窗口 0(ACC_WIN_CONVFP,acc_addr_map.h)。GUI 导出显式指定「CSR 窗口」时,
//   导出工程带它自己的 acc_addr_map.h。寄存器名见 docs/csr/convfp_csr.md。
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
ACC_DONE_FN(CONVFP_DONE()==1)   /* 中断/轮询共用的 done 判断 */

typedef unsigned short u16;
static float half_to_float(u16 h){
    unsigned s=(h>>15)&1,e=(h>>10)&0x1f,m=h&0x3ff; float v;
    if(e==0){ v=(float)m/1024.0f; for(int i=0;i<14;i++) v/=2.0f; }
    else if(e==0x1f){ v=1e30f; }
    else { v=1.0f+(float)m/1024.0f; int ee=(int)e-15;
           if(ee>=0) for(int i=0;i<ee;i++) v*=2.0f; else for(int i=0;i<-ee;i++) v/=2.0f; }
    return s?-v:v;
}
static u16 float_to_half(float f){
    unsigned s=0; if(f<0){s=1;f=-f;} if(f==0.0f) return (u16)(s<<15);
    int e=0; while(f>=2.0f){f/=2.0f;e++;} while(f<1.0f){f*=2.0f;e--;}
    int exp=e+15; if(exp<=0) return (u16)(s<<15); if(exp>=31) return (u16)((s<<15)|(0x1f<<10));
    unsigned m=(unsigned)((f-1.0f)*1024.0f+0.5f); if(m>=1024){m=0;exp++;}
    return (u16)((s<<15)|((exp&0x1f)<<10)|(m&0x3ff));
}

// ---- feature/out/res: General_Map_Feature_Data (Hin>=1) ----
// mem[Hin*Win*(chin/Tout) + hin*Win + win], lane = chin%Tout
static void feat_put(int hin,int win,int chin,u16 v){
    unsigned mem = (unsigned)(chin/TOUT)*HIN*WIN + hin*WIN + win;
    *(volatile u16*)(DAT_IN_BASE + mem*PIXEL + (chin%TOUT)*2)=v;
}
static void res_put(int hout,int wout,int chout,u16 v){
    unsigned mem = (unsigned)(chout/TOUT)*HOUT*WOUT + hout*WOUT + wout;
    *(volatile u16*)(RES_BASE + mem*PIXEL + (chout%TOUT)*2)=v;
}
static u16 out_get(int hout,int wout,int chout){
    unsigned mem = (unsigned)(chout/TOUT)*HOUT*WOUT + hout*WOUT + wout;
    return *(volatile u16*)(DAT_OUT_BASE + mem*PIXEL + (chout%TOUT)*2);
}

// ---- weight: Map_Weight_Tout packing ----
// 6-D order: [choutg][ching][ky][kx][tout][tin_out], 每个逻辑权重字 = WT_DW*Tout 位。
// within: lane tin(0..Tout-1)放 weight_reorg[..][tout][tin_out*Tout+tin]。
// Tout=8 时 WT_DW*Tout=32 位(刚好一个 uint32);Tout=16 时 = 64 位 → 必须写 WT_WORDS=(WT_DW*Tout/32)
//   个连续 32bit 字;只写一个 uint32 会截掉 lane 8..15(高通道权重丢失/错乱)。
#define WT_WORDS  ((WT_DW*TOUT + 31)/32)   // 每逻辑权重字占几个 32bit:Tout=8→1, Tout=16→2
static int8_t Wq[CHOUT][CHIN][KY][KX];   // signed INT4 stored in int8
static void build_weight_dram(void){
    volatile uint32_t *wt = (volatile uint32_t*)WT_BASE;
    unsigned addr=0;
    for(int cog=0; cog<CHOUT_DIV_TOUT; cog++)
     for(int cig=0; cig<WT_CHIN_DIV_TIN; cig++)
      for(int ky=0; ky<KY; ky++)
       for(int kx=0; kx<KX; kx++)
        for(int tout=0; tout<TOUT; tout++)
         for(int tio=0; tio<TIN_DIV_TOUT; tio++){
            uint32_t word[WT_WORDS];
            for(int i=0;i<WT_WORDS;i++) word[i]=0;
            for(int lane=0; lane<TOUT; lane++){
                int tin = tio*TOUT + lane;
                int chout = cog*TOUT + tout;
                int chin  = cig*TIN  + tin;
                int8_t w = (chout<CHOUT && chin<CHIN) ? Wq[chout][chin][ky][kx] : 0;
                int bit = lane*WT_DW;                       // 该 lane 在逻辑字内的起始 bit
                word[bit>>5] |= ((uint32_t)(w & 0xF)) << (bit & 31);  // 跨 32bit 字正确落位
            }
            for(int i=0;i<WT_WORDS;i++) wt[addr++]=word[i];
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
    CONVFP_WR(IN_BASE, DAT_IN_BASE);
    CONVFP_WR(WT_BASE, WT_BASE);
    CONVFP_WR(WT_SIZE_BITS, WT_SIZE_IN_BITS);
    CONVFP_WR(OUT_BASE, DAT_OUT_BASE);
    CONVFP_WR(ACT, (0u<<1)|0u);          // {ew_mode=0(add), relu_en=0}
    CONVFP_WR(PAD, ACC_FLD(CONVFP_PY, PY) | ACC_FLD(CONVFP_PX, PX));
    CONVFP_WR(STRIDE, ACC_FLD(CONVFP_SX, SX) | ACC_FLD(CONVFP_SY, SY));
    CONVFP_WR(KERNEL, ACC_FLD(CONVFP_KX, KX) | ACC_FLD(CONVFP_KY, KY));
    CONVFP_WR(REUSE, (0u<<1)|0u);          // {dat_reuse=0, wt_reuse=0}
    CONVFP_WR(BN_BASE, 0);                   // BN_base
    CONVFP_WR(RESADD_BASE, CONV_RES_MODE ? RES_BASE : 0);   // ResAdd_base (conv:0)
    CONVFP_WR(POST_RELU, 0);                   // {BN_relu, ResAdd_relu}
    CONVFP_WR(IN_SURFACE_STRIDE, DAT_IN_SURFACE_STRIDE);
    CONVFP_WR(IN_LINE_STRIDE, DAT_IN_LINE_STRIDE);
    CONVFP_WR(OUT_SURFACE_STRIDE, DAT_OUT_SURFACE_STRIDE);
    CONVFP_WR(OUT_LINE_STRIDE, DAT_OUT_LINE_STRIDE);
    // start bits [0]dma_DAT [1]dma_WT [2]buf_init [3]fsm_dat [4]fsm_wt
    //            [8]wdma [10]ResAdd  -> 0b10100011111 = 0x51F  (tb 101_0001_1111)
    CONVFP_WR(LAUNCH, CONV_RES_MODE ? 0x51F : 0x11F); CONVFP_START(CONVFP_SUBFUNC_CONV);  // conv_res:0x51F  conv:0x11F
    // 等完成:wait_acc_done() = 默认轮询(CONVFP_DONE()) / -DUSE_IRQ 时 wfi 等中断(op_done_o[0])。
    (void)rdata;
    int ok = wait_acc_done(acc_is_done);
    uart_puts(ok?"CONVRES done!\n":"CONVRES TIMEOUT\n");
}

// ---- handshake mailboxes (match tb_soc_conv*.v) ----
#define HS_INPUT_READY  0x80FFFF00u
#define HS_DONE         0x80FFFF04u
#define HS_MAGIC        0xCAFEF00Du
static inline void     mb_write(uint32_t a, uint32_t v){ *(volatile uint32_t*)a = v; }
static inline uint32_t mb_read (uint32_t a){ return *(volatile uint32_t*)a; }

int main(void){
    uart_puts(CONV_RES_MODE ? "\n==== Aivado conv_res driver (tb golden) ====\n"
                            : "\n==== Aivado conv driver (tb golden) ====\n");
    irq_setup();   // USE_IRQ 时初始化中断;默认轮询时为空操作
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    uart_puts("waiting for tb to load feature + weights + res...\n");
    mb_write(HS_DONE, 0); dcache_flush();
    while(mb_read(HS_INPUT_READY) != HS_MAGIC) dcache_invalidate();
    uart_puts("input ready (loaded by tb).\n");
    run_convres();
    dcache_flush();
    mb_write(HS_DONE, HS_MAGIC); dcache_flush();
    uart_puts("==== driver done, tb will compare ====\n");
    for(;;){}
    return 0;
}
