//-----------------------------------------------------------------------------------------------------
// acc_vgg16_pc_t64.c —— VGG-16(CIFAR-100,INT8,逐输出通道重量化)在 64×32 阵列上跑 13 层卷积 + 5 层最大池化
//
// 跑在哪:   ZCU102,64×32 阵列 + 1 MB 权重缓存、带三个 per-channel 修复的纯 PS bit。
//           INT4 权重(交付,2026-12-09 起):zcu102_cnn_pso_p64w4.bit(CONV_WT_FMT_SET=16'h0001),清单 models/deploy/vgg16.json;
//           INT8 权重(研究对照):zcu102_cnn_pso_p64.bit,清单 models/deploy/vgg16_int8.json。
// 怎么编:   INT4:bash sdk/baremetal/build_qwen.sh acc_vgg16_pc_t64 '-DNRUN=130 -DWT_CACHE_BYTES=1048576 -DC8_WTDW=4' acc_vgg16_pc_t64_w4_n130
//           INT8:bash sdk/baremetal/build_qwen.sh acc_vgg16_pc_t64 '-DNRUN=130 -DWT_CACHE_BYTES=1048576'(都在 WSL 里编)
// 权重包:   "VGP1" @0x81000000,由 models/pack_vgg16_pc_t64.py 生成(Tin=64 布局,和 32×32 的包不能互换);
//           INT4 的包头第 4 个字是 4,-DC8_WTDW=4 的固件不是 4 就停
// 判据:     每张图最后的 512 个卷积特征和权重包里的整数参考逐字节相同,末行
//           「VGG-PC feat byte-exact: N/N -> PASS」;三层分类头在主机上跑(70.8%),不在板上。
// 开机先做: 用 CKIMG 那张图逐层核对(输出几行 L* conv OK/MISS,只用来定位,不算判据)。
//
// 主要的宏:
//   NRUN=n              核对前 n 张图(默认 2,交付清单用 130)
//   WT_CACHE_BYTES=b    固件按多大的权重缓存切批;要和 bit 的 WT_BUF_LOG2_OVR 一致(1 MB 那颗用 1048576)
//   DATREUSE=0/1        同一层的第 2 批权重起复用激活缓存(REUSE.dma_dat_reuse,默认 1)
//   PROF                计时;CYC_PER_MS 配 100 MHz 时用 100000
//   HW_CNT              逐层读卷积算子的四个活动计数器(CSR 34..37),配 PROF 用
//   BATCH_INFER / NB    跨图批处理:每批权重装一次、NB 张图复用(REUSE.dma_wt_reuse)
//   DIAG_L8 / DIAG_BATCH / DBGCFG_PRINT   只用于测量和定位的旁路,交付构建不带
// 这份固件踩过的坑和板测数字:docs/VGG-16-CIFAR100-上板部署与调试.md、docs/CNN-64x32-array-exploration.md、
//   docs/性能优化与问题定位-台账.md。
//-----------------------------------------------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;
#define BLOB_BASE DDR_DATA(0x81000000u)
#define HBUF0 DDR_DATA(0x80100000u)
#define HBUF1 DDR_DATA(0x80300000u)
#define C8_TOUT 32
#define C8_TIN  64      /* 64×32 阵列:Tin = 64,Tout = 32(池化仍按 32) */
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#ifndef C8_WTDW
#define C8_WTDW 8       /* 权重位宽:8 = INT8 权重;-DC8_WTDW=4 = INT4 权重档的 bit(CONV_WT_FMT_SET=16'h0001)+ W4 blob */
#endif
#define POOL_TOUT C8_TOUT   /* 池化的通道组宽度,必须等于 bit 的 POOL_T*(这里 32);写错时第 2 层起全错(踩坑总账 VGG 一节) */
#define POOL_PIX  (POOL_TOUT*1)
#define POOL_1D_DEP 16
#ifndef WT_CACHE_BYTES
#define WT_CACHE_BYTES 262144   /* 默认 256 KB(WT_BUF_LOG2BITS = 21 的 bit);交付的 1 MB 那颗用 -DWT_CACHE_BYTES=1048576。
                                   必须装得下 512 通道层的一组权重(147,456 字节),否则第 8 ~ 12 层错 */
#endif
#define PARAM_ROW (5*C8_TOUT)        /* per-group param bytes = BEATS(5)*8*TOUT/8 (matches conv_pc_paramdma; Tout8=40, Tout16=80) */
/* 窗口号取自 acc_addr_map.h(交付的那份:convi8=1、pool=4)。
   导出工程的地址图按实际例化的算子紧排(convint8=0、pool=1),写死的窗口号在那上面
   写错算子;编给导出工程时加 -DACC_WIN_CONVI8=0u -DACC_WIN_POOL=1u(值见导出目录里的 acc_addr_map.h)。 */
#include "acc_addr_map.h"
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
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
static int g_nb;                    // 算子调用次数:run_ci8_pc_r 每次加 1(不带 PROF 也计,开销可以忽略)
#ifdef HW_CNT
//   卷积算子的四个活动计数器(DMA_DAT / DMA_WT / FSM_DAT / FSM_WT_CYCLES)每次 START 清零,所以每次调用算完就读、累加在这里;
//   只在每层末读一次的话,调用多于一次的层只剩最后一次调用的计数(台账 §2)。
static uint32_t g_hcnt[4];
#endif
static int g_wt_reuse=0;            // 写进 REUSE.dma_wt_reuse:权重留在缓存里,跨图批处理用
static uint32_t g_ph_flush,g_ph_csr,g_ph_hw,g_ph_inval;   // 最后一次调用各阶段的拍数(不带 PROF 也记,DIAG_L8 打印)
#ifdef PROF
static uint32_t p_conv,p_pool;
static uint32_t g_tflush,g_thw,g_tinval;   // 每次调用分三段累计:写回缓存 / 硬件(启动到 done)/ 作废缓存
static uint32_t p_layer[13];        // 逐层累计时间(含这一层的所有批)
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
static void run_ci8_pc_r(uint32_t in_base,uint32_t wt_base,uint32_t out_base,int CHIN,int CHOUT,
                       int Hin,int Win,uint32_t param_base,int dat_reuse){
    g_nb++;                          // 计一次算子调用
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN, CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN), WT_BITS=3*3*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int HOUT=(Hin+2-3)+1, WOUT=(Win+2-3)+1;
    PB(_c);
    uint32_t _pf=prof_now(); dcache_flush(); g_ph_flush=prof_now()-_pf;
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, Win); CONVI8_WR(HIN, Hin); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0); CONVI8_WR(ACT, CI_REG16(1,0)|CI_PCBIT); // 16: relu + pc_mode;14 拆分趟数 = 1
    CONVI8_WR(PAD, 0x101); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, 0x303);           // Py Px Sx Sy Kx Ky:3×3、步长 1、补 1
    CONVI8_WR(REUSE, (dat_reuse?0x2u:0u)|(g_wt_reuse?0x1u:0u)); CONVI8_WR(BN_BASE, param_base); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);  // 25: bit1 复用激活、bit0 复用权重;26 参数表基址
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*Win*Hin); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*Win); CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);   // 输入 / 输出的通道组和行步长
    uint32_t _ph=prof_now(); CONVI8_WR(LAUNCH, 0x11Fu); CONVI8_START(CONVI8_SUBFUNC_CONV);
    { int tc=200000000; while(CONVI8_DONE()!=0 && --tc>0){} }    // 先等 done 清零(命令被接下),否则可能读到上一次留下的 done = 1
    int to=200000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=CONVI8_DONE();   // 再等 done 置位(算完)
    g_ph_hw=prof_now()-_ph;
    if(to<=0){ uart_puts("[ci8 TIMEOUT] cfg_err(reg39)="); uart_puthex(CONVI8_RD(CFG_ERR)); uart_puts("\n"); for(;;){} }   // CFG_ERR = 配置错误状态寄存器(说明这次启动的配置哪里硬件处理不了;没有它的老 bit 读回 0)
    uint32_t _pi=prof_now(); dcache_invalidate(); g_ph_inval=prof_now()-_pi; PE(p_conv,_c);   // 计一次完整的卷积调用(配置 + 运行 + 作废缓存)
    //  这些累加放在 dcache_invalidate() 之后,计时口径含作废缓存。bm.h 的 dcache_invalidate() 不丢任何行(老 bit 的
    //   `csrw 0x3a2` 会丢 CPU 最后碰过的那一行,见 bm.h、台账 §2),所以累加放在它前后都不会丢计数。
#ifdef HW_CNT
    g_hcnt[0]+=CONVI8_RD(DMA_DAT_CYCLES); g_hcnt[1]+=CONVI8_RD(DMA_WT_CYCLES); g_hcnt[2]+=CONVI8_RD(FSM_DAT_CYCLES); g_hcnt[3]+=CONVI8_RD(FSM_WT_CYCLES);
#endif
#ifdef DBGCFG_PRINT
    // 第一次调用后读回几个配置寄存器(期望 r2/3/4 = 0x20、r29 = 0x8000、r30 = 0x400)。放在计时区外面:
    //   计时区里有串口打印会把卷积时间吹大几倍(踩坑总账「计时区内不放 UART」)。
    if(g_nb==1){
        uart_puts("[DBGCFG] r2="); print_hex(CONVI8_RD(CHIN)); uart_puts(" r3="); print_hex(CONVI8_RD(WIN));
        uart_puts(" r4="); print_hex(CONVI8_RD(HIN)); uart_puts(" r29="); print_hex(CONVI8_RD(IN_SURFACE_STRIDE));
        uart_puts(" r30="); print_hex(CONVI8_RD(IN_LINE_STRIDE)); uart_puts(" r7="); print_hex(CONVI8_RD(CHOUT)); uart_puts("\n");
    }
#endif
}
static void run_ci8_pc(uint32_t in_base,uint32_t wt_base,uint32_t out_base,int CHIN,int CHOUT,
                       int Hin,int Win,uint32_t param_base){
    run_ci8_pc_r(in_base,wt_base,out_base,CHIN,CHOUT,Hin,Win,param_base,0);   // 不复用激活
}
#ifndef DATREUSE
#define DATREUSE 1     // 1 = 同一层第 2 批权重起复用激活缓存,不从 DDR 重读;0 = 每批都重读(对照用)
#endif
// 3x3 s1 p1 conv, auto CHout-tiled; slices BOTH the weights and the per-channel param table per batch.
static void run_conv_pc(uint32_t in,uint32_t wt,uint32_t out,int CHIN,int CHOUT,int H,int W,uint32_t param){
    int CHIN_DT=(CHIN+C8_TIN-1)/C8_TIN, per_cog=CHIN_DT*(C8_TIN/C8_TOUT)*3*3*C8_TOUT*C8_TOUT*C8_WTDW/8;   // 一个输出通道组的权重字节(INT4 一半)
    int full=(CHOUT/C8_TOUT)*per_cog;
    if(full<=WT_CACHE_BYTES){ run_ci8_pc(in,wt,out,CHIN,CHOUT,H,W,param); return; }
    int group_out=C8_POUT*H*W, batch=(WT_CACHE_BYTES/per_cog)*C8_TOUT;
    if(batch<C8_TOUT) batch=C8_TOUT;
    // Avoid a trailing single-group batch (cnt == TOUT): the per-channel parameter alignment needs chout_bias
    //   to advance (>= 2 groups) for pc_chb_prev to track; a lone group leaves it stale and picks wrong parameters.
    while(batch>2*C8_TOUT && (CHOUT%batch)==C8_TOUT) batch-=C8_TOUT;
    // Activation reuse: every output-channel batch reads the same input. Without reuse each call reloads it
    //   from DDR (dma_dat.v, gated only by ~dma_dat_reuse in CONV_DMA.v); batches 2..N keep what batch 0 loaded.
    //   Nothing else touches the activation buffer between the calls. The weights differ per batch, so
    //   weight reuse stays off.
    for(int co0=0;co0<CHOUT;co0+=batch){
        int cnt=(co0+batch<=CHOUT)?batch:(CHOUT-co0);
        run_ci8_pc_r(in, wt+(unsigned)(co0/C8_TOUT)*per_cog, out+(unsigned)(co0/C8_TOUT)*group_out,
                   CHIN, cnt, H,W, param+(unsigned)(co0/C8_TOUT)*PARAM_ROW, (DATREUSE && co0>0));   // 参数表按批切;第 2 批起复用激活
    }
}
static void run_pool(uint32_t in_base,uint32_t out_base,int CHIN,int H,int W){
    int KX=2,KY=2,SX=2,SY=2,P_left=0,P_up=0,P_right=0,P_down=0;
    int WOUT=(W-KX)/SX+1, HOUT=(H-KY)/SY+1, overlap_x=KX-SX, overlap_y=KY-SY;
    int max_ow=(POOL_1D_DEP-KX)/SX+1, split_w=(WOUT+max_ow-1)/max_ow;
    int fwo,fwi,mwo,mwi,lwo,lwi;
    if(split_w==1){ fwo=WOUT; fwi=W; } else { fwo=max_ow; fwi=(fwo-1)*SX+KX-P_left; }
    mwo=max_ow; mwi=max_ow*SX+overlap_x;
    if((WOUT-fwo)%mwo==0){ split_w=(WOUT-fwo)/mwo+1; lwo=mwo; } else { split_w=(WOUT-fwo)/mwo+2; lwo=(WOUT-fwo)%mwo; }
    if(split_w==1){ lwi=fwi; lwo=fwo; } else { lwi=W-fwi+overlap_x-(split_w-2)*(mwi-overlap_x); }
    int m1=mwo*KX, f1=fwo*KX-P_left, l1;
    if(lwi>=(KX+(lwo-1)*SX)){ l1=lwo*KX; P_right=0; } else { P_right=(KX+(lwo-1)*SX)-lwi-(split_w==1?P_left:0); l1=lwo*KX-P_right; }
    int split_h=HOUT, fhi=KY-P_up, mhi=KY, lhi=H-fhi+KY-SY-(split_h-2)*SY; if(lhi>mhi) lhi=mhi;
    PB(_p);
    dcache_flush();
    // 池化算子的寄存器(字段名见 docs/CSR-寄存器表.md 的 pool 一节)
    // pooling_method = 1(最大)
    POOL_WR(IN_BASE, in_base); POOL_WR(IN_SURFACE_STRIDE, POOL_PIX*W*H); POOL_WR(IN_LINE_STRIDE, POOL_PIX*W);           // 输入:基址、通道组步长、行步长
    POOL_WR(OUT_BASE, out_base); POOL_WR(OUT_SURFACE_STRIDE, POOL_PIX*WOUT*HOUT); POOL_WR(OUT_LINE_STRIDE, POOL_PIX*WOUT); // 输出:基址、通道组步长、行步长
    POOL_WR(CH_DIV_TOUT, (CHIN+POOL_TOUT-1)/POOL_TOUT); POOL_WR(H_OUT, HOUT); // 通道组数、h_in、h_out、w_in、w_out
    POOL_WR(KERNEL, ACC_FLD(POOL_KX, KX) | ACC_FLD(POOL_SX, SX)); // 窗口和步长
    POOL_WR(PAD, ACC_FLD(POOL_P_LEFT, P_left) | ACC_FLD(POOL_P_UP, P_up) | ACC_FLD(POOL_P_DOWN, P_down) | ACC_FLD(POOL_P_RIGHT, P_right));   // 四边补零
    POOL_WR(WIDTH_IN, ACC_FLD(POOL_FIRST_WIDTH_IN, fwi) | ACC_FLD(POOL_MIDDLE_WIDTH_IN, mwi)); POOL_WR(LAST_WIDTH_IN, lwi); POOL_WR(WIDTH_OUT, ACC_FLD(POOL_FIRST_WIDTH_OUT, fwo) | ACC_FLD(POOL_MIDDLE_WIDTH_OUT, mwo)); POOL_WR(LAST_WIDTH_OUT, lwo);   // 横向切块:块数、首 / 中 / 末块的输入、输出宽
    POOL_WR(RD1D, ACC_FLD(POOL_FIRST_1D_RD_NUM, f1) | ACC_FLD(POOL_MIDDLE_1D_RD_NUM, m1) | ACC_FLD(POOL_LAST_1D_RD_NUM, l1));                           // 1D 缓冲的读地址上限(首 / 中 / 末块)
    POOL_WR(SPLIT, ACC_FLD(POOL_SPLIT_W_NUM, split_w) | ACC_FLD(POOL_SPLIT_H_NUM, split_h)); POOL_WR(HEIGHT_IN, ACC_FLD(POOL_FIRST_HEIGHT_IN, fhi) | ACC_FLD(POOL_MIDDLE_HEIGHT_IN, mhi)); POOL_WR(LAST_HEIGHT_IN, lhi);       // 纵向切块:块数、首 / 中 / 末块的输入高
    POOL_WR(OVERLAP, ACC_FLD(POOL_OVERLAP_X, overlap_x) | ACC_FLD(POOL_OVERLAP_Y, overlap_y));                         // 窗口重叠
    // 2D 缓冲的读地址上限
    POOL_WR(OUT_BITS, 1); POOL_START(POOL_SUBFUNC_MAX);                                          // Tin_factor = 1;启动
    int to=40000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=POOL_DONE();
    if(to<=0){ uart_puts("[pool TIMEOUT]\n"); for(;;){} }
    dcache_invalidate(); PE(p_pool,_p);   // 计一次完整的池化调用(配置 + 运行 + 作废缓存)
}

// 跨图批处理(权重驻留):外层按权重批、内层按图。每批权重只在第一张图时装(wt_reuse = 0),后面 N-1 张图复用(wt_reuse = 1);
//   激活每张图各读各的(dat_reuse = 0)。结果和逐图跑逐字节相同:参数表的组号每次调用由权重 DMA 的启动复位,不受 wt_reuse 影响。
//   深层(权重大于缓存)的权重读取摊到 N 张图上,板测约快 2.2 倍(docs/CNN-64x32-array-exploration.md)。
static void batched_conv(uint32_t *in,uint32_t *out,int NB,uint32_t wt,int CHIN,int CHOUT,int H,int W,uint32_t param){
    int CHIN_DT=(CHIN+C8_TIN-1)/C8_TIN, per_cog=CHIN_DT*(C8_TIN/C8_TOUT)*3*3*C8_TOUT*C8_TOUT*C8_WTDW/8;
    int full=(CHOUT/C8_TOUT)*per_cog, group_out=C8_POUT*H*W, batch;
    if(full<=WT_CACHE_BYTES) batch=CHOUT;                                  // 整层权重装得下:一批
    else { batch=(WT_CACHE_BYTES/per_cog)*C8_TOUT; if(batch<C8_TOUT) batch=C8_TOUT;
           while(batch>2*C8_TOUT && (CHOUT%batch)==C8_TOUT) batch-=C8_TOUT; }  // 避免最后剩一组(见 run_conv_pc)
    for(int co0=0;co0<CHOUT;co0+=batch){
        int cnt=(co0+batch<=CHOUT)?batch:(CHOUT-co0);
        for(int k=0;k<NB;k++){
            g_wt_reuse=(k>0);   // 第一张图装这批权重,其余复用
            run_ci8_pc_r(in[k], wt+(unsigned)(co0/C8_TOUT)*per_cog, out[k]+(unsigned)(co0/C8_TOUT)*group_out,
                         CHIN, cnt, H, W, param+(unsigned)(co0/C8_TOUT)*PARAM_ROW, 0);   // 不复用激活(每张图不同)
        }
    }
    g_wt_reuse=0;
}
static void batched_pool(uint32_t *in,uint32_t *out,int NB,int CHIN,int H,int W){
    for(int k=0;k<NB;k++) run_pool(in[k], out[k], CHIN, H, W);   // 池化没有权重,逐图跑
}
typedef struct { unsigned magic, N, NCLS, pad; struct{unsigned off,len;} seg[43]; } vgp_hdr;
// per conv: CHIN, CHOUT, Hin. c0 CHIN padded to 16.
static const int CV[13][3]={ {64,64,32},{64,64,32},{64,128,16},{128,128,16},{128,256,8},{256,256,8},{256,256,8},   /* 第 0 层的 3 个输入通道补到 Tin = 64 */
                             {256,512,4},{512,512,4},{512,512,4},{512,512,2},{512,512,2},{512,512,2} };

int main(void){
    uart_puts("\n==== Aivado VGG-16 PER-CHANNEL INT8 (CIFAR-100, pc_mode, 13 conv tiled + 5 pool) ====\n");
    const volatile vgp_hdr *hd=(const volatile vgp_hdr*)BLOB_BASE;
    if(hd->magic!=0x56475031u){ uart_puts("[ERR] no VGP1 blob\n"); for(;;){} }
    //   头的第 4 个字是权重位宽:0 = INT8(原来的 blob),4 = INT4(pack_vgg16_pc.py 的 W4)。和固件的 C8_WTDW 不一致就停,
    //   不然 INT4 的 bit 读 INT8 的权重(或反过来)会安静地算错。
#if C8_WTDW == 4
    if(hd->pad != 4u){ uart_puts("[ERR] blob is not an INT4-weight (W4) blob\n"); for(;;){} }
    uart_puts("[INT4 weights: CONV_WT_FMT_SET=16'h0001 bit + W4 blob]\n");
#endif
    int N=hd->N;
    uint32_t seg[43]; for(int i=0;i<43;i++) seg[i]=BLOB_BASE+hd->seg[i].off;
    uint32_t param[13]; for(int i=0;i<13;i++) param[i]=seg[13+i];
    uint32_t testx=seg[26], gfeat=seg[29];
    int img_bytes=((C8_TIN+C8_POUT-1)/C8_POUT)*C8_POUT*32*32;  // 每张打包图像 = 补到 Tin 的通道数 × 32 × 32 字节(和打包脚本的 img_group 一致)
    // ---- 逐层定位:用 CKIMG 那张图逐层跑,和权重包里的逐层检查点 seg[30+i](池化之前)比 ----
    #define CKIMG 124
#ifdef DIAG_L8
    // 诊断:反复跑第 8 层(512→512,4×4,2.36 MB 权重,几乎只受权重带宽限制),量每次多少拍 → 有效带宽。
    //   第 8 层权重 = 512*512*9 = 2,359,296 字节;有效带宽 = 2359296 / 每次拍数,名义上限 32 B/拍(256 位)。
    uart_puts("[DIAG_L8] timing L8 (512x512, 2.36MB wt, 16 batch)\n");
    { const int REPS=200;
#ifdef PROF
      g_thw=0;                          // pure accelerator start->done (excl CPU cache glue)
#endif
      uint32_t t0=prof_now();
      for(int rep=0; rep<REPS; rep++)
        run_conv_pc(HBUF0, seg[8], HBUF1, CV[8][0],CV[8][1],CV[8][2],CV[8][2], param[8]);
      uint32_t dt=prof_now()-t0;
      uart_puts("[DIAG_L8] REPS="); print_dec(REPS);
      uart_puts(" per_L8_loop_cyc="); print_dec((int)(dt/REPS)); uart_puts("\n");
      // 最后一次调用的各阶段:写回缓存 / 硬件(读 + 算)/ 作废缓存各多少拍
      uart_puts("[DIAG_L8 last-batch] flush="); print_dec((int)g_ph_flush);
      uart_puts(" hw_read+compute="); print_dec((int)g_ph_hw);
      uart_puts(" inval="); print_dec((int)g_ph_inval);
      uart_puts(" | 16 batch/L8; hwBpc(x10)=");
      print_dec((int)(g_ph_hw?1474560u/g_ph_hw:0));   // 147456B*10/hw_cyc = eff B/cyc x10
      uart_puts("\n"); }
    uart_puts("[DIAG_L8 done]\n");
    sim_exit(0);
#endif
#ifdef DIAG_BATCH
    // 只量第 8 层(512×512,4×4)两种跑法的每图拍数:
    //   (A)逐图跑:每张图都读全部 2.36 MB 权重;(B)批处理:每批权重装一次、8 张图复用。
    //   1 MB 缓存时每批约 7 组、第 8 层分 3 批。输入用 HBUF0 里的任意数据,只看时间。
    { const int CHIN=CV[8][0], CHOUT=CV[8][1], H=CV[8][2], W=CV[8][2]; const int NIMG=8;
      int CHIN_DT=(CHIN+C8_TIN-1)/C8_TIN, per_cog=CHIN_DT*(C8_TIN/C8_TOUT)*3*3*C8_TOUT*C8_TOUT*C8_WTDW/8;
      int group_out=C8_POUT*H*W, batch=(WT_CACHE_BYTES/per_cog)*C8_TOUT;
      if(batch<C8_TOUT) batch=C8_TOUT;
      while(batch>2*C8_TOUT && (CHOUT%batch)==C8_TOUT) batch-=C8_TOUT;
      // (A) 非批处理:N 张图,每图读全部权重
      uint32_t ta=prof_now();
      for(int img=0; img<NIMG; img++)
        run_conv_pc(HBUF0, seg[8], HBUF1, CHIN, CHOUT, H, W, param[8]);
      uint32_t nb_per=(prof_now()-ta)/NIMG;
      // (B) 批处理:每 tile 载一次权重,N 张图复用
      uint32_t tb=prof_now();
      for(int co0=0; co0<CHOUT; co0+=batch){
        int cnt=(co0+batch<=CHOUT)?batch:(CHOUT-co0);
        for(int img=0; img<NIMG; img++){
          g_wt_reuse=(img>0);   // 第一张图装这批权重,其余复用
          run_ci8_pc_r(HBUF0, seg[8]+(unsigned)(co0/C8_TOUT)*per_cog,
                       HBUF1+(unsigned)(co0/C8_TOUT)*group_out,
                       CHIN, cnt, H, W, param[8]+(unsigned)(co0/C8_TOUT)*PARAM_ROW, 0);  // 不复用激活
        }
      }
      g_wt_reuse=0;
      uint32_t b_per=(prof_now()-tb)/NIMG;
      uart_puts("[BATCH L8 N=8 batch="); print_dec(batch);
      uart_puts("] nonbatch_per_img="); print_dec((int)nb_per);
      uart_puts(" batched_per_img="); print_dec((int)b_per);
      uart_puts(" speedup(x100)="); print_dec((int)(b_per?nb_per*100/b_per:0)); uart_puts("\n"); }
    uart_puts("[DIAG_BATCH done]\n");
    sim_exit(0);
#endif
    { uint32_t buf[2]={HBUF0,HBUF1}; int cur=0;
      uint32_t ckx=testx+(unsigned)CKIMG*img_bytes;
      // 打印几个基址(段 26 的偏移、测试图、核对图、每张图的字节数),地址算错时一眼能看出来
      uart_puts("[DBGADDR] seg26off="); print_hex(hd->seg[26].off);
      uart_puts(" testx="); print_hex(testx);
      uart_puts(" ckx="); print_hex(ckx);
      uart_puts(" imgB="); print_hex((uint32_t)img_bytes); uart_puts("\n");
      // CPU 直接读第 0 层参数表的前 5 个字(期望第一个是 0x318C5F18):CPU 读对而加速器算错,问题在加速器的读通路;
      //   CPU 也读错,问题在灌数据、缓存或地址。
      dcache_invalidate();
      uart_puts("[DBGPARAM] param0="); print_hex(param[0]); uart_puts(" w:");
      for(int w=0;w<5;w++){ uart_puts(" "); print_hex(*(volatile uint32_t*)(param[0]+w*4)); } uart_puts("\n");
      run_conv_pc(ckx, seg[0], buf[0], CV[0][0],CV[0][1],CV[0][2],CV[0][2], param[0]);
      for(int i=0;i<13;i++){
        if(i==3){  // verify L3's INPUT (buf[cur]=L2 output) is still byte-exact right before L3 runs
            int CHP2=((CV[2][1]+C8_POUT-1)/C8_POUT)*C8_POUT, sp2=CV[2][2], nb2=(CHP2/C8_POUT)*sp2*sp2*C8_POUT;
            uint32_t g2=seg[30+2]; int okin=1;
            for(int b=0;b<nb2;b++){ if(*(volatile i8*)(buf[cur]+b)!=*(volatile i8*)(g2+b)){ okin=0;
                uart_puts("  L3-INPUT MISS @"); print_dec(b); uart_puts(" hw="); print_dec(*(volatile i8*)(buf[cur]+b));
                uart_puts(" gold="); print_dec(*(volatile i8*)(g2+b)); uart_puts("\n"); break; } }
            uart_puts("L3 input (=L2 out) recheck "); uart_puts(okin?"OK":"CORRUPTED"); uart_puts("\n");
        }
        if(i>0){ run_conv_pc(buf[cur], seg[i], buf[cur^1], CV[i][0],CV[i][1],CV[i][2],CV[i][2], param[i]); cur^=1; }
        int CHP=((CV[i][1]+C8_POUT-1)/C8_POUT)*C8_POUT, sp=CV[i][2], nb=(CHP/C8_POUT)*sp*sp*C8_POUT;
        uint32_t g=seg[30+i]; int ok=1;
        // 第 0 层:角上的像素(0,0)(补零最多)和内部像素(16,16)(不补零)各打 32 个通道的「板上:参考」。
        //   只有角错 → 补零 / 激活缓冲的问题;都错 → 计算或权重的问题。像素(16,16)的下标 = (16*32+16)*32。
        if(i==0){ uart_puts("[L0 corner(0,0) hw:g]");
          for(int b=0;b<32;b++){ uart_puts(" "); print_dec(*(volatile i8*)(buf[cur]+b));
            uart_puts(":"); print_dec(*(volatile i8*)(g+b)); } uart_puts("\n");
          uart_puts("[L0 inner(16,16) hw:g]"); int ib=(16*32+16)*32;
          for(int b=0;b<32;b++){ uart_puts(" "); print_dec(*(volatile i8*)(buf[cur]+ib+b));
            uart_puts(":"); print_dec(*(volatile i8*)(g+ib+b)); } uart_puts("\n");
          // 第 0 层全部输出的和与非零个数:两者都对得上而逐字节不同 → 值对、位置错(写回布局);差很多 → 值算错。
          long hsum=0,gsum=0; int hnz=0,gnz=0;
          for(int b=0;b<nb;b++){ i8 hv=*(volatile i8*)(buf[cur]+b), gv=*(volatile i8*)(g+b);
            hsum+=hv; gsum+=gv; if(hv)hnz++; if(gv)gnz++; }
          uart_puts("[L0STAT nb="); print_dec(nb); uart_puts("] hw sum="); print_dec((int)hsum);
          uart_puts(" nz="); print_dec(hnz); uart_puts(" | gold sum="); print_dec((int)gsum);
          uart_puts(" nz="); print_dec(gnz); uart_puts("\n"); }
        for(int b=0;b<nb;b++){ if(*(volatile i8*)(buf[cur]+b)!=*(volatile i8*)(g+b)){ ok=0;
            uart_puts("  L"); print_dec(i); uart_puts(" MISS @"); print_dec(b);
            uart_puts(" hw="); print_dec(*(volatile i8*)(buf[cur]+b)); uart_puts(" gold="); print_dec(*(volatile i8*)(g+b)); uart_puts("\n"); break; } }
        uart_puts("L"); print_dec(i); uart_puts(" conv "); uart_puts(ok?"OK":"MISS"); uart_puts("\n");
        if(i==1||i==3||i==6||i==9||i==12){ run_pool(buf[cur], buf[cur^1], CV[i][1], CV[i][2], CV[i][2]); cur^=1;
          // 第 1 层池化的输出(= 第 2 层的输入)在(0,0)和(4,4)的前 16 个通道,用来区分错在池化还是第 2 层卷积。
          //   软件参考(第 124 张图):(0,0) = [15,23,12,2,35,21,0,39,50,4,51,19,56,29,69,29]
          //                          (4,4) = [0,16,0,31,45,0,0,18,66,10,0,33,33,0,24,45](下标 2176)
          if(i==1){ uart_puts("[POOL1(0,0) hw]"); for(int b=0;b<16;b++){ uart_puts(" "); print_dec(*(volatile i8*)(buf[cur]+b)); }
            uart_puts("\n[POOL1(4,4) hw]"); for(int b=0;b<16;b++){ uart_puts(" "); print_dec(*(volatile i8*)(buf[cur]+2176+b)); } uart_puts("\n"); }
        }
      }
    }
#ifdef BATCH_INFER
    // 批处理推理(-DBATCH_INFER):NB 张图一起逐层走,每批权重装一次。和参考逐字节比,另报墙钟。
    #ifndef NB
    #define NB 8
    #endif
    { uint32_t A[NB], Bb[NB];
      for(int k=0;k<NB;k++){ A[k]=DDR_DATA(0x83000000u)+(unsigned)k*0x40000u; Bb[k]=A[k]+0x20000u; }  // 每张图两块 128 KB 乒乓缓冲,放在权重包后面
      uint32_t inp[NB]; for(int k=0;k<NB;k++) inp[k]=testx+(unsigned)k*img_bytes;
      uint32_t *cur=A, *oth=Bb, *tmp;
#ifdef PROF
      // (A)对照:同样 NB 张图逐图跑完整网络(层内照常复用激活),同一次运行里比,避免两次运行的差别。
      p_conv=0; p_pool=0; uint32_t _nt0=prof_now();
      for(int k=0;k<NB;k++){
          uint32_t _pk=prof_now();
          uint32_t b2[2]={HBUF0,HBUF1}; int c2=0;
          run_conv_pc(inp[k], seg[0], b2[0], CV[0][0],CV[0][1],CV[0][2],CV[0][2], param[0]);
          for(int i=1;i<13;i++){
              run_conv_pc(b2[c2], seg[i], b2[c2^1], CV[i][0],CV[i][1],CV[i][2],CV[i][2], param[i]); c2^=1;
              if(i==1||i==3||i==6||i==9||i==12){ int H=CV[i][2]; run_pool(b2[c2], b2[c2^1], CV[i][1], H, H); c2^=1; }
          }
          uart_puts("  nb_img"); print_dec(k); uart_puts("_cyc="); print_dec((int)(prof_now()-_pk)); uart_puts("\n");
      }
      uint32_t _nte=prof_now();
      uart_puts("[NONBATCH tot_cyc="); print_dec((int)(_nte-_nt0));
      uart_puts(" conv_cyc="); print_dec((int)p_conv); uart_puts(" NB="); print_dec(NB);
      uart_puts(" per_img="); print_dec((int)((_nte-_nt0)/NB)); uart_puts("]\n");
      // (B) 批处理
      p_conv=0; p_pool=0; uint32_t _bt0=prof_now(); uart_puts("BTCLK0\n");
#endif
      batched_conv(inp, cur, NB, seg[0], CV[0][0],CV[0][1],CV[0][2],CV[0][2], param[0]);   // 第 0 层:输入是图像
      for(int i=1;i<13;i++){
          batched_conv(cur, oth, NB, seg[i], CV[i][0],CV[i][1],CV[i][2],CV[i][2], param[i]);
          tmp=cur;cur=oth;oth=tmp;
          if(i==1||i==3||i==6||i==9||i==12){ int H=CV[i][2];
              batched_pool(cur, oth, NB, CV[i][1], H, H); tmp=cur;cur=oth;oth=tmp; }
      }
#ifdef PROF
      uint32_t _bte=prof_now(); uart_puts("BTCLK1\n");
      uart_puts("[BATCH tot_cyc="); print_dec((int)(_bte-_bt0));
      uart_puts(" conv_cyc="); print_dec((int)p_conv); uart_puts(" pool_cyc="); print_dec((int)p_pool);
      uart_puts(" NB="); print_dec(NB); uart_puts(" per_img="); print_dec((int)((_bte-_bt0)/NB)); uart_puts("]\n");
#endif
      int okc=0;
      for(int k=0;k<NB;k++){
          uint32_t h=cur[k], g=gfeat+(unsigned)k*512; int ok=1;
          for(int b=0;b<512;b++){ i8 hv=*(volatile i8*)(h+b), gv=*(volatile i8*)(g+b);
              if(hv!=gv){ ok=0; uart_puts("  Bimg"); print_dec(k); uart_puts(" MISS @"); print_dec(b);
                  uart_puts(" hw="); print_dec(hv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); break; } }
          if(ok) okc++;
          if(k<4||!ok){ uart_puts("Bimg"); print_dec(k); uart_puts(": "); uart_puts(ok?"OK":"MISS"); uart_puts("\n"); }
      }
      uart_puts("==== BATCH feat byte-exact: "); print_dec(okc); uart_puts("/"); print_dec(NB);
      uart_puts(" -> "); uart_puts(okc==NB?"PASS":"FAIL"); uart_puts(" ====\n");
      sim_exit(okc==NB?0:1);
    }
#endif
    uart_puts("---- per-image final-feature check ----\n");
    uart_puts("N="); print_dec(N); uart_puts("  (per-image 512 conv-features byte-exact vs golden)\n");
    int feat_ok=0, shown_img=0;
#ifndef NRUN
#define NRUN 2                         // 默认核对前 2 张;-DNRUN=130 核对全部
#endif
#ifdef PROF
    p_conv=0; p_pool=0;                // 清零:不算上面逐层定位那一遍
    uint32_t _tot0=prof_now();
    uart_puts("TCLK0\n");              // 计时起点(主机也按这一行打时间戳)
#endif
#ifdef HW_CNT
    /* The conv operator's activity counters (CSR 34..37: activation DMA, weight DMA, data-side FSM, weight-side FSM),
       summed over every call of a layer (g_hcnt above) and over the images; printed after the timed loop. */
    static uint32_t hc[13][6];
#define HC_BEG { } int _hn=g_nb; uint32_t _hc0[4]={g_hcnt[0],g_hcnt[1],g_hcnt[2],g_hcnt[3]}; uint32_t _ht=prof_now();
#define HC_END(i) { hc[i][0]+=prof_now()-_ht; for(int _k=0;_k<4;_k++) hc[i][1+_k]+=g_hcnt[_k]-_hc0[_k]; hc[i][5]+=(uint32_t)(g_nb-_hn); }
#else
#define HC_BEG
#define HC_END(i)
#endif
    for(int n=0;n<NRUN;n++){
        uint32_t buf[2]={HBUF0,HBUF1}; int cur=0;
        { LTIME_BEG HC_BEG run_conv_pc(testx+(unsigned)n*img_bytes, seg[0], buf[0], CV[0][0],CV[0][1],CV[0][2],CV[0][2], param[0]); HC_END(0); LTIME_END(0); }
        for(int i=1;i<13;i++){
            { LTIME_BEG HC_BEG run_conv_pc(buf[cur], seg[i], buf[cur^1], CV[i][0],CV[i][1],CV[i][2],CV[i][2], param[i]); HC_END(i); LTIME_END(i); } cur^=1;
            if(i==1||i==3||i==6||i==9||i==12){ int H=CV[i][2];
                run_pool(buf[cur], buf[cur^1], CV[i][1], H, H); cur^=1; }
        }
        uint32_t h=buf[cur];                                   // 最后的 1×1×512 特征
        uint32_t g=gfeat+(unsigned)n*512;
        int ok=1;
        for(int b=0;b<512;b++){ i8 hv=*(volatile i8*)(h+b), gv=*(volatile i8*)(g+b);
            if(hv!=gv){ ok=0; if(shown_img<3){ uart_puts("  img"); print_dec(n); uart_puts(" MISS @"); print_dec(b);
                uart_puts(" hw="); print_dec(hv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); } } }
        if(ok) feat_ok++; else shown_img++;
        if(n<4 || !ok || (n%50)==49){ uart_puts("img "); print_dec(n); uart_puts(": features "); uart_puts(ok?"OK":"MISS");
            uart_puts("  (ok so far "); print_dec(feat_ok); uart_puts("/"); print_dec(n+1); uart_puts(")\n"); }
    }
#ifdef PROF
    uint32_t _totend=prof_now(); uart_puts("TCLK1\n");   // 计时终点
    uart_puts("[TCLKRAW tot_cyc="); print_dec((int)(_totend-_tot0)); uart_puts(" conv_cyc="); print_dec((int)p_conv);
    uart_puts(" pool_cyc="); print_dec((int)p_pool); uart_puts(" NRUN="); print_dec(NRUN); uart_puts("]\n");
#ifdef HW_CNT
    for(int i=0;i<13;i++){
        uart_puts("HC L"); print_dec(i); uart_puts(" "); print_dec(CV[i][0]); uart_puts("->"); print_dec(CV[i][1]);
        uart_puts(" h"); print_dec(CV[i][2]); uart_puts(" cyc="); print_dec((int)hc[i][0]); uart_puts(" calls="); print_dec((int)hc[i][5]);
        uart_puts(" dd="); print_dec((int)hc[i][1]); uart_puts(" dw="); print_dec((int)hc[i][2]);
        uart_puts(" fd="); print_dec((int)hc[i][3]); uart_puts(" fw="); print_dec((int)hc[i][4]); uart_puts("\n");
    }
#endif
    uart_puts("[SEG conv拆分 raw_cyc: hw(start->done)="); print_dec((int)g_thw);
    uart_puts(" flush="); print_dec((int)g_tflush); uart_puts(" inval="); print_dec((int)g_tinval);
    uart_puts(" glue(CSR+prof)="); print_dec((int)((int)p_conv-(int)g_thw-(int)g_tflush-(int)g_tinval)); uart_puts("]\n");
    { uint32_t tot=_totend-_tot0, acc=p_conv+p_pool, cpu=(tot>acc)?(tot-acc):0;
      uart_puts("\n[PROF VGG-16 NRUN="); print_dec(NRUN); uart_puts(" tot="); pms(tot);
      uart_puts(" per-img="); pms(NRUN?tot/(uint32_t)NRUN:tot);
      uart_puts(" || ACC "); print_dec((int)((unsigned long long)acc*100/(tot?tot:1)));
      uart_puts("%: conv="); pms(p_conv); uart_puts(" pool="); pms(p_pool);
      uart_puts(" || CPU(bytecheck+glue) "); print_dec((int)((unsigned long long)cpu*100/(tot?tot:1))); uart_puts("%="); pms(cpu); uart_puts("]\n"); }
    uart_puts("[PROF per-layer 2run累计(ms÷4=真实; batch数; CHIN/CHOUT/Hin):\n");
    for(int i=0;i<13;i++){ uart_puts("  L"); print_dec(i); uart_puts("="); pms(p_layer[i]);
        uart_puts(" ["); print_dec(pl_raw[i]); uart_puts("b "); print_dec(CV[i][0]); uart_puts("/"); print_dec(CV[i][1]); uart_puts("/"); print_dec(CV[i][2]); uart_puts("]\n"); }
#endif
    acc_berr_report();   // 有总线错误时在结束行之前打一行 [BERR];没有时不打
    uart_puts("==== VGG-PC feat byte-exact: "); print_dec(feat_ok); uart_puts("/"); print_dec(NRUN);
    uart_puts("  ->  "); uart_puts(feat_ok==NRUN?"PASS":"FAIL"); uart_puts(" ====\n");
    uart_puts("accuracy: (host runs 3-layer head on these features -> 70.8% sim)\n");
    finish_to_loader(feat_ok==NRUN?0:1);   // 跑完回驻留的装载器:不用重烧 bit 就能再跑下一个固件
}
