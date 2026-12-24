// acc_vgg_family.h -- AUTO-EXTRACTED drivers for the VGG plain-conv-stack family (from acc_vgg16_pc_t32.c).
//   Include AFTER bm.h. per-channel convint8 (run_ci8_pc/run_conv_pc) + pooling (run_pool) + vgp_hdr.
#ifndef ACC_VGG_FAMILY_H
#define ACC_VGG_FAMILY_H
#include "acc_addr_map.h"   // GUI-sourced CSR base + per-op windows (ACC_WIN_*/ACC_WIN_SPAN)
typedef signed char i8;
#define BLOB_BASE 0x81000000u
#define HBUF0 0x80100000u
#define HBUF1 0x80300000u
#define C8_TOUT 32
#define C8_TIN  32
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#define POOL_TOUT C8_TOUT   /* 必须 = C8_TOUT = 硬件 POOL_T*(32);写成 16 时池化按 16 宽步长读 32 宽数据 → 读错窗/通道 → L2 起全错 */
#define POOL_PIX  (POOL_TOUT*1)
#define POOL_1D_DEP 16
#ifndef WT_CACHE_BYTES
#define WT_CACHE_BYTES 262144   /* 256KB,匹配 Tout32 权重 buffer(WT_BUF_LOG2BITS=21)。128KB 装不下 CHIN=512 层一组权重(per_cog=147456)→L8-L12 错。可 -DWT_CACHE_BYTES 覆盖(配大缓存 bit 测 batch 数↓) */
#endif
#define PARAM_ROW (5*C8_TOUT)        /* per-group param bytes = BEATS(5)*8*TOUT/8 (matches conv_pc_paramdma; Tout8=40, Tout16=80) */
#define CI_REG16(relu,shift) ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
#define CI_PCBIT (1u<<7)
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }
static void print_hex(uint32_t v){ uart_puts("0x"); for(int i=28;i>=0;i-=4){ int d=(v>>i)&0xF; uart_putc(d<10?('0'+d):('a'+d-10)); } }
// ---- PROF: accelerator conv + pool vs CPU ----
#ifndef CYC_PER_MS
#define CYC_PER_MS 25000u
#endif
static inline uint32_t prof_now(void){ uint32_t c; __asm__ volatile("csrr %0,0xc00":"=r"(c)); return c; }
static void pms(uint32_t cyc){ print_dec((int)(cyc/CYC_PER_MS)); uart_puts("ms"); }
static int g_nb;                    // per-op(batch)计数,run_ci8_pc 每次+1(无 PROF 也有,开销可忽略)
static int g_wt_reuse=0;            // DIAG:OR 进 REUSE.dma_wt_reuse—— 测 weight-stationary 批处理
#ifdef PROF
static uint32_t p_conv,p_pool;
static uint32_t g_tflush,g_thw,g_tinval;   // per-op 分段:dcache_flush / 硬件(start→done) / dcache_invalidate
static uint32_t p_layer[13];        // 逐层累计时间(含该层所有 batch)
static uint32_t pl_cyc[13]; static int pl_raw[13];  // 该层 raw 周期 + batch 数快照
#define PB(v) uint32_t v=prof_now()
#define PE(a,v) a+=prof_now()-v
#define LTIME_BEG uint32_t _l=prof_now(); g_nb=0;
#define LTIME_END(i) do{ p_layer[i]+=prof_now()-_l; pl_raw[i]=g_nb; }while(0)
#else
#define PB(v)
#define PE(a,v)
#define LTIME_BEG
#define LTIME_END(i)
#endif

// conv with per-channel requant (pc_mode on, param table @param_base). 3x3 s1 p1, relu.
#include "acc_ops_vgg.h"  // generated operator library (run_ci8_pc_r + run_pool)
static void run_ci8_pc(uint32_t in_base,uint32_t wt_base,uint32_t out_base,int CHIN,int CHOUT,
                       int Hin,int Win,uint32_t param_base){
    run_ci8_pc_r(in_base,wt_base,out_base,CHIN,CHOUT,Hin,Win,param_base,0);   // 默认不复用
}
#ifndef DATREUSE
#define DATREUSE 1     // 1=复用输入act(2nd+ CHout tile 不重载 DDR);0=baseline 每 tile 重载。-DDATREUSE=0 建基线
#endif
// 3x3 s1 p1 conv, auto CHout-tiled; slices BOTH the weights and the per-channel param table per batch.
static void run_conv_pc(uint32_t in,uint32_t wt,uint32_t out,int CHIN,int CHOUT,int H,int W,uint32_t param){
    int CHIN_DT=(CHIN+C8_TIN-1)/C8_TIN, per_cog=CHIN_DT*(C8_TIN/C8_TOUT)*3*3*C8_TOUT*C8_TOUT;
    int full=(CHOUT/C8_TOUT)*per_cog;
    if(full<=WT_CACHE_BYTES){ run_ci8_pc(in,wt,out,CHIN,CHOUT,H,W,param); return; }
    int group_out=C8_POUT*H*W, batch=(WT_CACHE_BYTES/per_cog)*C8_TOUT;
    if(batch<C8_TOUT) batch=C8_TOUT;
    // avoid a trailing SINGLE-group batch (cnt==TOUT): the per-channel alignment needs chout_bias to
    //   advance (>=2 groups) so pc_chb_prev tracks; a lone group leaves it stale -> wrong params.
    while(batch>2*C8_TOUT && (CHOUT%batch)==C8_TOUT) batch-=C8_TOUT;
    // DAT-REUSE: every CHout-tile op re-reads the SAME full input activation from DDR
    //   (dma_dat.v:42-159, gated only by CONV_DMA.v:132 ~dma_dat_reuse). Batches 2..N reuse the
    //   dat buffer left by batch 0 -> skip the redundant activation DDR reload. Weights differ per
    //   tile so wt_reuse stays 0. `in` is identical for all batches, nothing evicts the buffer between.
    for(int co0=0;co0<CHOUT;co0+=batch){
        int cnt=(co0+batch<=CHOUT)?batch:(CHOUT-co0);
        run_ci8_pc_r(in, wt+(unsigned)(co0/C8_TOUT)*per_cog, out+(unsigned)(co0/C8_TOUT)*group_out,
                   CHIN, cnt, H,W, param+(unsigned)(co0/C8_TOUT)*PARAM_ROW, (DATREUSE && co0>0));   // param slice per batch; reuse act on 2nd+ (DATREUSE=1)
    }
}

typedef struct { unsigned magic, N, NCLS, pad; struct{unsigned off,len;} seg[43]; } vgp_hdr;
// per conv: CHIN, CHOUT, Hin. c0 CHIN padded to 16.
#endif // ACC_VGG_FAMILY_H
