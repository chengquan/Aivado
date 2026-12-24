//-----------------------------------------------------------------
// acc_filter_driver_hs.c
//-----------------------------------------------------------------
// Self-checking Filter (1D-conv + energy peak-detect) test.
// FAITHFUL port of upstream sim_filter (tasks_driver_Filter.vh + upstream yokatta_soc_tb.sv).
//
// Pipeline:
//   1) CONV1D : out[i] = sum_{k<WT_NUM} dat[Sx*i+k-Px] * wt[k]   (edge-padded)
//   2) Filter : square -> group-sum-25 (400) -> A[i]=sum 40, B[i][j]=sum 2 sliding
//               -> emit index where B*20 >= A*1.8
//
// tb pass criterion is on the CONV1D output (dat_out vs software, rel>1% & abs>1).
// Filter indices are reported, not hard-compared (mirrors the tb).
//
// Fixed geometry (matches our RTL: CONV1D_LINE_BUF_LEN=264, Tout=8, CONV1D_Tin=21):
//   DAT_IN_NUM=10000, WT_NUM=167, Kx=167, Sx=1, Px=83
//   wt_group_num=ceil(167/21)=8, slice_in_group=ceil(21/8)=3, WT_Tout_slice_num=24
//   split table (264,Tout8): first_in=176/out=88/bias=0; other_bias=88;
//                            normal_in=264/out=88; Split_Times=113; last_in=232/out=144
// Filter reg block bias = 128, reg+1=done.
//-----------------------------------------------------------------
#include "../bm.h"

#ifndef TOUT
#define TOUT      8
#endif
// LOG2_TOUT = log2(TOUT): T4->2, T8->3, T16->4, T32->5 (用于 vld_index 位域宽,跟 RTL LOG2_TOUT=$clog2(TOUT))
#if   TOUT==4
#define LOG2_TOUT 2
#elif TOUT==16
#define LOG2_TOUT 4
#elif TOUT==32
#define LOG2_TOUT 5
#else
#define LOG2_TOUT 3
#endif
#define CONV1D_TIN 21
#ifndef DAT_IN_NUM
#define DAT_IN_NUM 10000   // -DDAT_IN_NUM=<N> 可缩规模快验(须与 tb FL_DAT_NUM 同步;几何公式自动跟)
#endif
#define DAT_OUT_NUM DAT_IN_NUM
#define WT_NUM    167
#define KX        WT_NUM
#define SX        1
#define PX        ((WT_NUM-1)/2)     // 83
#define WT_GROUP_NUM            ((WT_NUM+CONV1D_TIN-1)/CONV1D_TIN)      // 8
#define WT_SLICE_IN_GROUP       ((CONV1D_TIN+TOUT-1)/TOUT)             // 3
#define WT_TOUT_SLICE_NUM       (WT_GROUP_NUM*WT_SLICE_IN_GROUP)       // 24
#define DAT_IN_NUM_DIV_TOUT     ((DAT_IN_NUM+TOUT-1)/TOUT)            // 1250

#define MAX_DAT_DW 16
#define PIXEL 16   // AXI_DAT_WIDTH/8

#define DAT_IN_BASE    0x80100000u
#define WT_IN_BASE     0x80300000u
#define DAT_OUT_BASE   0x80500000u
#define INDEX_OUT_BASE 0x80700000u

// 控制窗口:每个算子一个,窗口号 ACC_WIN_FILTER 在 acc_addr_map.h;寄存器名见 docs/csr/filter_csr.md。
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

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
static uint32_t f32bits(float f){ union{float f;uint32_t u;}x; x.f=f; return x.u; }
// float -> FP20 (1-6-13), mirrors real_to_FP20
static uint32_t float_to_fp20(float f){
    uint32_t b=f32bits(f);
    unsigned s=(b>>31)&1, e=(b>>23)&0xff, frac=b&0x7fffff;
    unsigned o_e,o_m;
    if(e<84){ s=0; o_e=0; o_m=0; }
    else if(e>=159){ o_e=0x3e; o_m=0x1fff; }
    else if(e>=97){ o_e=e-96; unsigned mt=(frac>>9)&1?frac+0x400:frac; o_m=(mt>>10)&0x1fff; }
    else { o_e=0; unsigned r=97-e; unsigned im=(1u<<23)|frac; unsigned c=(im>>(9+r))&1;
           unsigned im1=c?(im>>r)+0x400:(im>>r); o_m=(im1>>10)&0x1fff; }
    return (s<<19)|((o_e&0x3f)<<13)|(o_m&0x1fff);
}

// ----- DRAM layout -----
// data: dat_in_mem[i] packs 8 samples; word at DAT_IN_BASE + (i*4 + sub)*4 ; sample s -> i=s/8 lane s%8
static void dat_put(int s,u16 v){ *(volatile u16*)(DAT_IN_BASE + (unsigned)(s/TOUT)*PIXEL + (s%TOUT)*2)=v; }
static u16 out_get(int s){ return *(volatile u16*)(DAT_OUT_BASE + (unsigned)(s/TOUT)*PIXEL + (s%TOUT)*2); }
// weight: tap t -> group=t/21, within=t%21, slice=within/8, lane=within%8 ; mem slot=group*3+slice
static void wt_put(int t,u16 v){
    int g=t/CONV1D_TIN, w=t%CONV1D_TIN, sl=w/TOUT, lane=w%TOUT;
    unsigned slot=(unsigned)g*WT_SLICE_IN_GROUP + sl;
    *(volatile u16*)(WT_IN_BASE + slot*PIXEL + lane*2)=v;
}

static float g_wt[WT_NUM];
static float g_dat[DAT_IN_NUM];
// golden conv1d is 10000x167 soft-float MACs -> too slow to compute fully on the
// FPU-less core. Instead verify a sampled set of output positions (hardware still
// processes ALL 10000 points; we just check a representative subset).
#define NSAMP 64
static int   samp_idx[NSAMP];
static float samp_golden[NSAMP];

static void run_filter_hw(void){
    uint32_t rdata;
    float factor=18.0f/200.0f;   // 1.8/20
    uint32_t fp20_factor=float_to_fp20(factor);

    // ---- S0: weight load ----
    FILTER_WR(TAPS_BASE, WT_IN_BASE);
    FILTER_WR(IN_BASE, 0); FILTER_WR(THRESHOLD, 0); FILTER_WR(IN_LEN, 0); FILTER_WR(OUT_BASE, 0); FILTER_WR(PAD_LEFT, 0); FILTER_WR(HITS_BASE, 0); FILTER_WR(OUT_LEN, 0); FILTER_WR(SLICE, 0);
    FILTER_WR(TAP_GROUPS, WT_GROUP_NUM);
    FILTER_START(FILTER_SUBFUNC_S0);          // Filter_wt_start
    rdata=0; while(rdata!=1) rdata=FILTER_DONE();

    // ---- S1: data split loop (Tout-generic split table) ----
    // 拆分平铺由三个 Tout 相关量派生(全部与 RTL 一致):
    //   vld_start = Tout-(PX%Tout)  → first_start_point fsp = PX+vld_start(对齐到 Tout 边界,供首片 pad 槽对齐)。
    //   每片 out_step(=normal_dat_out_num)与 out_bias(=out_step*i) 必须是 Tout 的整数倍,
    //     否则 wdma 的 fout_addr 字节地址(=out_bias*2)不落在像素(=Tout 个 lane)边界上,
    //     256-bit 写 beat 被非对齐处理 → 后续片整体前移 Tout 个样本(实测 T16 从样本 80 起 hw[i]=golden[i+16])。
    //   in_bias(i)=out_step*i - fsp(首片对齐关系的推广);normal_in=out_step+2*fsp 须 <= 行缓冲。
    //   T8 : fsp=88, out_step=88, normal_in=264, first_in=176, Split_Times=113, last_in=232/out=144(== 文件头的拆分表)。
    //   T16: fsp=96, out_step=96, normal_in=288(行缓冲 288), first_in=192, Split_Times=104, last_in=208/out=112。
    // vld_start = Tout-(PX%Tout):首片左 pad 把第一个有效像素对齐到 Tout 边界。
    //   不能写成常数 TOUT-3:那只在 PX%Tout==3 时成立(T8:83%8=3, T16:83%16=3);
    //   T32 下 PX%32=19 → 应为 32-19=13。通式对三档都成立。
    int vld_start=TOUT-(PX%TOUT), vld_end=2;
    if(vld_start==TOUT) vld_start=0;   // PX 恰为 Tout 整数倍时无需左移
    // CSR v2:mode.slice = {有效起点 vld_start[4:0], 片的位置[1:0]}。
    //   位域宽 = LOG2_TOUT(T8→3, T16→4),必须随 Tout 走,否则 T16 下 vld_start/end 被截位错位。
    uint32_t fmask = (1u<<LOG2_TOUT)-1;
    (void)vld_end;                            // CSR v2 只要有效起点(v1 的 vld_index 低半段没人读)

    // 行缓冲长度(须与 TOP_defines.vh 的 CONV1D_LINE_BUF_LEN 完全一致)。
    //   T16/T32 都用 288(288=9*32,既是 16 也是 32 的整数倍);T8 用 264。
    const int LINE_BUF_LEN = (TOUT==16 || TOUT==32) ? 288 : 264;
    const int fsp        = PX + vld_start;                       // first_start_point
    const int out_step   = ((LINE_BUF_LEN - 2*fsp)/TOUT)*TOUT;   // 每片有效输出数(Tout 整数倍)
    const int normal_dat_in_num  = out_step + 2*fsp;             // 普通片输入数(<= LINE_BUF_LEN)
    const int first_dat_in_num   = out_step + fsp;               // 首片(左 pad)输入数
    const int first_dat_out_num  = out_step;
    const int normal_dat_out_num = out_step;
    // 末片:K = ceil((DAT_OUT_NUM + fsp - LINE_BUF_LEN)/out_step),吸收余数,Px=PX + x_last 右 pad。
    const int K = (DAT_OUT_NUM + fsp - LINE_BUF_LEN + out_step - 1)/out_step;
    const int Split_Times = K + 1;
    const int last_dat_out_num = DAT_OUT_NUM - out_step*K;       // 末片真实输出数(已是 Tout 整数倍)
    const int last_dat_in_num  = DAT_OUT_NUM - out_step*K + fsp; // 末片输入数(<= LINE_BUF_LEN)

    for(int i=0;i<Split_Times;i++){
        uint32_t mode; int Px_i, slice_in, slice_out;
        uint32_t fin_addr, fout_addr;
        // 通用:out_bias(i)=out_step*i,in_bias(i)=out_step*i - fsp(首片 i==0 时 in_bias=0,左侧由 pad 补)。
        if(i==0){ mode=0x1; Px_i=PX; slice_in=first_dat_in_num; slice_out=first_dat_out_num;
                  fin_addr=DAT_IN_BASE; fout_addr=DAT_OUT_BASE; }
        else if(i==Split_Times-1){ mode=0x4; Px_i=PX; slice_in=last_dat_in_num; slice_out=last_dat_out_num;
                  fin_addr=DAT_IN_BASE + (unsigned)(out_step*i - fsp)*(MAX_DAT_DW/8);
                  fout_addr=DAT_OUT_BASE + (unsigned)(out_step*i)*(MAX_DAT_DW/8); }
        else { mode=0x2; Px_i=0; slice_in=normal_dat_in_num; slice_out=normal_dat_out_num;
                  fin_addr=DAT_IN_BASE + (unsigned)(out_step*i - fsp)*(MAX_DAT_DW/8);
                  fout_addr=DAT_OUT_BASE + (unsigned)(out_step*i)*(MAX_DAT_DW/8); }

        FILTER_WR(TAPS_BASE, WT_IN_BASE);
        FILTER_WR(IN_BASE, fin_addr);
        FILTER_WR(THRESHOLD, fp20_factor);
        FILTER_WR(IN_LEN, (uint32_t)slice_in);
        FILTER_WR(OUT_BASE, fout_addr);
        FILTER_WR(PAD_LEFT, (uint32_t)Px_i);
        FILTER_WR(HITS_BASE, INDEX_OUT_BASE);
        FILTER_WR(TAP_GROUPS, WT_GROUP_NUM);
        // cal 每攒满 TOUT 个 out 才吐一个输出像素;若本片 out 数非 TOUT 整数倍,尾部不足一组
        //   永不成像 → wdma 等不到最后像素而死锁(Tout=16 下 88 非 16 整数倍即此症)。
        //   解法:把交给 HW 的 out 数向上取整到 TOUT 的倍数(多算的尾部 out 是真实但冗余的卷积值,
        //   会被下一片以真实 out_bias=88 覆盖,故结果不受影响)。out_bias(fout_addr)仍用真实片长。
        //   Tout=8:88/144 本就整除 → 不变。Tout=16:88→96,144 已是 16 倍 → 144。
        int slice_out_hw = ((slice_out + TOUT - 1) / TOUT) * TOUT;
        FILTER_WR(OUT_LEN, (uint32_t)slice_out_hw);
        FILTER_WR(SLICE, ((mode == 0x1) ? 1u : (mode == 0x4) ? 2u : 0u) | (((uint32_t)vld_start & fmask) << 2));   // 片的位置 + 有效起点
        FILTER_START(FILTER_SUBFUNC_S1);          // Filter_S1_start
        if((i&0xF)==0){ uart_puts("  S1 split="); uart_puthex(i); uart_puts("\n"); }
        rdata=0; while(rdata!=1) rdata=FILTER_DONE();
    }
    uart_puts("S1 loop done, entering S2\n");

    // ---- S2: finalize / flush index ----
    FILTER_WR(TAPS_BASE, 0); FILTER_WR(IN_BASE, 0);
    FILTER_WR(THRESHOLD, fp20_factor);
    FILTER_WR(IN_LEN, 0); FILTER_WR(OUT_BASE, 0); FILTER_WR(PAD_LEFT, 0);
    FILTER_WR(HITS_BASE, INDEX_OUT_BASE);
    FILTER_WR(TAP_GROUPS, 0); FILTER_WR(OUT_LEN, 0); FILTER_WR(SLICE, 0);
    FILTER_START(FILTER_SUBFUNC_S2);              // Filter_S2_start
    rdata=0; while(rdata!=1) rdata=FILTER_DONE();
    uart_puts("Filter HW done!\n");
}

// ---- handshake mailboxes (match tb_soc_filter.v) ----
#define HS_INPUT_READY  0x80FFFF00u
#define HS_DONE         0x80FFFF04u
#define HS_MAGIC        0xCAFEF00Du
static inline void     mb_write(uint32_t a, uint32_t v){ *(volatile uint32_t*)a = v; }
static inline uint32_t mb_read (uint32_t a){ return *(volatile uint32_t*)a; }

int main(void){
    // Handshake driver: the TB fills input data + weights into DRAM and computes
    // the golden; this program only runs the 3-stage Filter HW (S0 wt-load, S1
    // 113-split data loop, S2 finalize) and signals done.
    uart_puts("\n==== Aivado Filter driver (tb computes golden) ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    uart_puts("waiting for tb to load input + weights...\n");
    mb_write(HS_DONE, 0);
    dcache_flush();
    while(mb_read(HS_INPUT_READY) != HS_MAGIC) dcache_invalidate();
    uart_puts("input ready (loaded by tb).\n");

    run_filter_hw();
    dcache_flush();

    mb_write(HS_DONE, HS_MAGIC);
    dcache_flush();
    uart_puts("==== driver done, tb will compare ====\n");
    for(;;){}
    return 0;
}
