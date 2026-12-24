//-----------------------------------------------------------------
// acc_mnist_int8.c —— MNIST 全硬件:convint8 卷积 + POOL 硬件池化(端到端)。
//
//   28×28×1 → convint8 Conv1(win1,k3 p1,CHOUT16,+ReLU,>>8) → POOL maxpool(win4) 14×14×16
//           → convint8 Conv2(win1,CHOUT16,+ReLU) → POOL maxpool(win4) 7×7×16
//           → flatten 784 → FC(→10) [CPU] → argmax [CPU]
//
//   重活(两层卷积 + 两层池化)全在加速器(convint8 + POOL)。窗口号由 WIN_CI8/WIN_POOL
//   宏定(默认布局值见下;GUI 导出子集时导出工具按 assign_ctrl_windows 自动改写这两个宏)。
//   RISC-V 只做:摆数据、跑 FC(10 输出)、argmax。
//
//   零重排:convint8 与 POOL 的 DRAM 布局同为 Tout=8 ——
//     conv 输出布局 == pool 输入布局(逐字节一致),pool 直接读 A_CONV_OUT,CPU 不搬。
//     故 POOL_TOUT=8(见下),需 POOL_TOUT=8 的 bit(POOL_T8);MI82 蓝本也冻结 Tout=8/Tin=16。
//
//   convint8 定点:out = clamp_i8(ReLU((Σ feat·W + 128) >> 层shift))。层 shift 从 MI82 蓝本
//   头逐层读(g_S1/S2/SF1..),REG16 下发;REQ_SHIFT=8 只是硬件兜底默认。
//-----------------------------------------------------------------
#include "../bm.h"

typedef signed char i8;

//=================================================================
// 数据来源:串口预灌的数据蓝本 @MNIST_BLOB_BASE(权重/图片/标签与程序解耦,
//   换数据集不用重编;蓝本 = 训练脚本 models/train_int8_cnn.py 直出的 mnist_data.bin):
//     python send_image.py ... --load mnist_data.bin@0x81000000 (续)
//                              --load mnist_int8.bin@0x80000000 --go 0x80000000
//=================================================================
// 网络结构编译期固定(静态缓冲区尺寸);蓝本头部维度用于开机校验
#define MI_C1  16
#define MI_C2  16
#define MI_FC1 120
#define MI_FC2 84
#ifndef MNIST_BLOB_BASE
#define MNIST_BLOB_BASE 0x81000000u
#endif
typedef struct {
    unsigned magic;                      // 0x4D493831 "MI81"
    unsigned n_test, c1, c2, fc1, fc2;
    unsigned s1, s2, sf1, sf2, sf3;
    struct { unsigned off, len; } seg[7]; // wq1 wq2 wf1 wf2 wf3 testx testy
} mnist_blob_hdr;
// MI82:硬件流序预排蓝本(权重已按 MAC 流序、图按 conv1 输入布局),板上零拷贝
typedef struct {
    unsigned magic;                      // 0x4D493832 "MI82"
    unsigned n_test, c1, c2, fc1, fc2;
    unsigned tout, tin;                  // 冻结的档位(校验用)
    unsigned s1, s2, sf1, sf2, sf3;
    struct { unsigned off, len; } seg[7];
} mnist_hw_hdr;
static const i8 *g_WQ1,*g_WQ2,*g_WF1,*g_WF2,*g_WF3,*g_TESTX;
static const unsigned char *g_TESTY;
static unsigned g_NTEST, g_S1, g_S2, g_SF1, g_SF2, g_SF3;
// MI82 零拷贝:预排段的物理地址 + 模式标志
static uint32_t g_hw_wq1,g_hw_wq2,g_hw_wf1,g_hw_wf2,g_hw_wf3,g_hw_testx;
static int g_hw_mode;
// 数据引用全部走别名 → 主体代码与内嵌模式共用
#define MI_WQ1    g_WQ1
#define MI_WQ2    g_WQ2
#define MI_WF1    g_WF1
#define MI_WF2    g_WF2
#define MI_WF3    g_WF3
#define MI_TESTX  g_TESTX
#define MI_TESTY  g_TESTY
#define MI_NTEST  ((int)g_NTEST)
#define MI_SHIFT1  ((int)g_S1)
#define MI_SHIFT2  ((int)g_S2)
#define MI_SHIFTF1 ((int)g_SF1)
#define MI_SHIFTF2 ((int)g_SF2)
#define MI_SHIFTF3 ((int)g_SF3)

// ========================= 算子窗口 + CSR =========================
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

// ========================= convint8 参数(Tout=8)=========================
#define C8_TOUT 8
#define C8_TIN  16
#define C8_PIN  (C8_TOUT)       // 输入像素槽 8 字节(Tout 个 INT8 全有效,紧密;对外 AXI 8*Tout 后不传0)
#define C8_POUT (C8_TOUT)       // 输出像素槽 8 字节(i8_out_pack 直通后每槽 1 组 Tout 个 INT8)
#define C8_WTDW 8

// 片上缓存容量(已查 RTL:WT_BUF_LOG2BITS=DAT_BUF_LOG2BITS=20 → (1<<20) bit = 128KB 各):
//   权重缓存 = 数据缓存 = 131072 字节(INT8)。超了必须按 CHout 拆批(软件层,见 run_convint8 / plan_conv_split)。
#define WT_CACHE_BYTES   131072
#define DAT_CACHE_BYTES  131072

// ========================= POOL 参数(Tout=8,零重排)=========================
#define POOL_TOUT 8    // =C8_TOUT:pool 与 conv 布局对齐,免 CPU 重排(需 POOL_TOUT=8 的 bit / POOL_T8)
#define POOL_PIX  (POOL_TOUT*1)     // 8 字节/像素(Tout=8 × INT8)
#define POOL_1D_DEP 16

// ========================= DRAM 工作区 =========================
#define A_CONV_IN   0x80100000u   // convint8 输入
#define A_WT        0x80300000u   // convint8 权重
#define A_CONV_OUT  0x80500000u   // convint8 输出
#define A_POOL_IN   0x80700000u   // POOL 输入
#define A_POOL_OUT  0x80900000u   // POOL 输出

// ---- convint8 输入布局: addr=base+((ci/Tout)*H*W+h*W+w)*PIN+(ci%Tout) ----
static inline void ci_in_put(uint32_t base,int H,int W,int ci,int h,int w,i8 v){
    unsigned a=base+((unsigned)(ci/C8_TOUT)*H*W+h*W+w)*C8_PIN+(ci%C8_TOUT);
    *(volatile i8*)a=v;
}
// ---- convint8 输出布局: addr=base+((co/POUT)*H*W+h*W+w)*POUT+(co%POUT) ----  (POUT=8, 紧密)
static inline i8 ci_out_get(uint32_t base,int H,int W,int co,int h,int w){
    unsigned a=base+((unsigned)(co/C8_POUT)*H*W+h*W+w)*C8_POUT+(co%C8_POUT);
    return *(volatile i8*)a;
}
// ---- POOL 布局(in/out 同): addr=base+((c/Tout)*H*W+h*W+w)*PIX+(c%Tout) ----
static inline void pl_put(uint32_t base,int H,int W,int c,int h,int w,i8 v){
    unsigned a=base+((unsigned)(c/POOL_TOUT)*H*W+h*W+w)*POOL_PIX+(c%POOL_TOUT);
    *(volatile i8*)a=v;
}
static inline i8 pl_get(uint32_t base,int H,int W,int c,int h,int w){
    unsigned a=base+((unsigned)(c/POOL_TOUT)*H*W+h*W+w)*POOL_PIX+(c%POOL_TOUT);
    return *(volatile i8*)a;
}

// 当前层权重源指针(run_convint8 设,run_convint8_batch 打子集用)。
static const i8 *_ci_wsrc;
static void print_dec(int v);   // 前置声明(诊断块提前用)
// MNIST 性能剖析:读 CPU mcycle(CSR 0xC00,每拍+1)测每层真实 FPGA cycle。
//   +define+MNIST_PROF 开启;只测第 0 张图,打印每层 start→done 的硬件 cycle。
static inline unsigned rd_mcycle(void){ unsigned c; __asm__ volatile("csrr %0, 0xC00":"=r"(c)::"memory"); return c; }
#ifdef MNIST_PROF
static unsigned _prof_t0;
#define PROF_BEG()  do{ _prof_t0 = rd_mcycle(); }while(0)
#define PROF_END(name) do{ if(n==0){ unsigned d=rd_mcycle()-_prof_t0; \
    uart_puts("[prof] " name " cyc="); print_dec((int)d); uart_puts("\n"); } }while(0)
#else
#define PROF_BEG() ((void)0)
#define PROF_END(name) ((void)0)
#endif
// 零拷贝:非0 时权重已按硬件流序预排在此地址(bin 段),打包循环跳过,CSR 直传。
//   仅整层不分批时有效(MNIST 权重不超缓存);置0=运行时打包。
static uint32_t _ci_wt_hw;   // conv 层预排权重段地址
static uint32_t _ci_in_hw;   // conv 输入零拷贝:非0=输入直接读此地址(蓝本预排图),CPU 不搬
static uint32_t _fc_wt_hw;    // FC 层预排权重段地址

// ACT 寄存器(CSR v1 的 reg16)编码:bit0=conv_relu, bit1=ew_mode, bit[6:2]=req_shift(0→HW 兜底成默认8)。
#define CI_REG16(relu,shift)  ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )

// ---- 空间卷积单批:算 CHout [co0, co0+cnt) × 输出高度块 [h_out_start, +h_out_cnt) ----
//   该批权重打包成全局 chout=co0..co0+cnt-1 的子集;输出写到 A_CONV_OUT 的 (co/32 组 + 高度块行偏移)。
//   该批配置 CHOUT=cnt(算子视角"从 0 开始的 cnt 个输出"),输出 base 偏移到 co0 组 + h_out_start 行。
//
//   Hout 分块语义(全部块内坐标,== 纯C test_hout_split/conv_split_plan 已验证):
//     - 输入 base 偏移到本块起始输入行: A_CONV_IN + in_row_start*line_stride_in
//     - 输出 base 偏移: co0 组偏移 + h_out_start*line_stride_out
//     - HIN=in_h_block(本块可见输入高度), HOUT=h_out_cnt(本块输出高度)
//     - EFFECT_PIXEL=WOUT*h_out_cnt(本块输出像素数,驱动 pack/wdma)
//     - PAD.py=py_block(首块=py,后续块=0)
//     - surface stride(IN_/OUT_SURFACE_STRIDE)仍用【整层 H/HOUT】(满图缓冲布局,通道组跨整图跳)。
//       line stride(IN_/OUT_LINE_STRIDE)不变。硬件 rd_feature_hin=hl*Sy-py_block+ky,越界=(hin<0||hin>=in_h_block)。
//   不拆时(h_out_start=0,h_out_cnt=HOUT_full,in_row_start=0,in_h_block=H,py_block=py)= 整层一次。
static void run_convint8_batch(int CHIN,int CHOUT_total,int co0,int cnt,int H,int W,int shift,int ky,int kx,int py,int px,
                               int h_out_start,int h_out_cnt,int in_row_start,int in_h_block,int py_block){
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN;
    // i8_out_pack 直通(无配对):输出按单个 Tout 组写,CHOUT pad 到 C8_POUT(=Tout=8)即可,
    //   不要求偶数个组。
    int CHOUT_PAD=((cnt+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN);
    int WT_BITS=ky*kx*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int WOUT=W, HOUT_FULL=H;     // 满图输出高度(stride 用),本块输出高度 = h_out_cnt
    // 零拷贝:整层预排权重已在 _ci_wt_hw,直接用;否则运行时打包到 A_WT。
    uint32_t wt_base = _ci_wt_hw ? _ci_wt_hw : A_WT;
    if(!_ci_wt_hw){
        int TIN_DT=(C8_TIN+C8_TOUT-1)/C8_TOUT;
        int CHOUT_DT=(CHOUT_PAD+C8_TOUT-1)/C8_TOUT;
        volatile i8 *wt=(volatile i8*)A_WT; unsigned addr=0;
        for(int cog=0;cog<CHOUT_DT;cog++)
         for(int cig=0;cig<WT_CHIN_DT_TIN;cig++)
          for(int y=0;y<ky;y++) for(int x=0;x<kx;x++)
           for(int tout=0;tout<C8_TOUT;tout++)
            for(int tio=0;tio<TIN_DT;tio++){
                for(int lane=0;lane<C8_TOUT;lane++){
                    int tin=tio*C8_TOUT+lane, lchout=cog*C8_TOUT+tout, chin=cig*C8_TIN+tin;
                    int gco=co0+lchout;
                    i8 w=(lchout<cnt && gco<CHOUT_total && chin<CHIN)
                          ? _ci_wsrc[((gco*CHIN+chin)*ky+y)*kx+x] : 0;
                    wt[addr+lane]=w;
                }
                addr+=C8_TOUT;
            }
    }
    // 输入 base 偏移到本块起始输入行(line_stride_in = C8_PIN*W)
    unsigned in_base = (_ci_in_hw ? _ci_in_hw : A_CONV_IN) + (unsigned)in_row_start*(C8_PIN*W);
    // 输出 base = co0 channel-group(组 stride=满图 H*W*POUT) + 本块起始输出行(line_stride_out = C8_POUT*WOUT)
    unsigned out_base = A_CONV_OUT + (unsigned)(co0/C8_POUT)*H*W*C8_POUT
                                   + (unsigned)h_out_start*(C8_POUT*WOUT);
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, W); CONVI8_WR(HIN, in_h_block); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, h_out_cnt);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*h_out_cnt);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0);
    CONVI8_WR(ACT, CI_REG16(1,shift));
    
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, py_block) | ACC_FLD(CONVI8_PX, px)); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, kx) | ACC_FLD(CONVI8_KY, ky));
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*W*H); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*W);                       // 输入 surface/line(surface 用满图 H)
    CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT_FULL); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);       // 输出 surface/line(surface 用满图 HOUT)
    CONVI8_WR(LAUNCH, 0x11F); CONVI8_START(CONVI8_SUBFUNC_CONV);
    int to=50000000; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0) uart_puts(" [ci8 TIMEOUT]\n");
    dcache_invalidate();
}

// ========================= 跑 convint8(缓存感知:权重超缓存自动切 CHout)=========================
//   k3 p1 s1 卷积。MNIST 层小不触发拆分;大通道层权重超 128KB 时自动按 CHout 分批(每批 ≤ 缓存)。
static int max_chout_batch(int CHIN_pad, int ky, int kx);   // 前置声明
static void run_convint8(const i8 *Wq,int CHIN,int CHOUT,int H,int W,int shift){
    _ci_wsrc = Wq;                                          // 供 run_convint8_batch 打权重子集
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN;
    int batch = max_chout_batch(CHIN_PAD, 3, 3);            // k3:每批最多多少 CHout 不超权重缓存
    if(batch % C8_POUT) batch = (batch/C8_POUT)*C8_POUT;    // 对齐到 8(C8_POUT)倍数,保证输出分组干净
    if(batch < C8_POUT) batch = C8_POUT;                    // 至少 8(C8_POUT)
    // 零拷贝:预排权重整层一份(co0=0 起),必须整层一次喂(否则第2批仍从段头读半段)。
    //   整层权重字节 = ky*kx*CHOUT_pad*CHIN_pad;超缓存才真报错(MNIST 层小,远不超)。
    if(_ci_wt_hw){
        int CHOUT_pad=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
        int wt_bytes = 3*3*CHOUT_pad*CHIN_PAD;
        if(wt_bytes > WT_CACHE_BYTES){ uart_puts("[ERR] 零拷贝 conv 整层权重超缓存\n"); for(;;){} }
        batch = CHOUT_pad;                                  // 强制整层一批
    }
    for(int co0=0; co0<CHOUT; co0+=batch){
        int cnt=(co0+batch<=CHOUT)?batch:(CHOUT-co0);
        cnt=((cnt+C8_POUT-1)/C8_POUT)*C8_POUT;              // 本批 pad 到 8(C8_POUT)
        // 不拆 Hout:h_out_start=0,h_out_cnt=HOUT(=H),in_row_start=0,in_h_block=H,py_block=py(=1)
        run_convint8_batch(CHIN,CHOUT,co0,cnt,H,W,shift,3,3,1,1, 0,H,0,H,1);
    }
}

// ========================= 智能拆分(移植 conv_split_plan.c,裸机无 malloc)=========================
//   plan_conv_split 算双维度 CHout + Hout 拆分 + 带宽最优 method;run_convint8_smart 按 plan 双层
//   循环调 run_convint8_batch(Hout 块内地址/padding == 纯C test_hout_split 已验证 bit-exact)。
//   k3 p1 s1 卷积(MNIST 形态);本工程 Tin=16,Tout=8,POUT=8,固定 WT/DAT_CACHE。
struct SplitPlan {
    int chout_slice, chout_split_times, chout_slice_last;
    int hout_first, hout_mid, hout_last, hout_split_times;
    int method;   // 0=reuse_wt(外CHout内Hout) 1=reuse_dat(外Hout内CHout)
};
static int ci_ceil_div(int a,int b){ return (a+b-1)/b; }

static struct SplitPlan plan_conv_split(int Hin,int Win,int CHin,int CHout,
                                        int Kx,int Ky,int Sx,int Sy,int Px,int Py){
    struct SplitPlan p;
    int CHin_slice = ci_ceil_div(CHin, C8_TIN);
    int out_height = (Hin+2*Py-Ky)/Sy+1;
    int overlap    = Ky - Sy;
    int dat_num_per_row = Win * CHin_slice;
    // CHout 拆分:权重缓存一次放多少输出通道(对齐 POUT=8)
    int wt_bytes_per_pout = Kx*Ky*ci_ceil_div(CHin,C8_TIN)*C8_TIN * C8_POUT;
    int n_pout = WT_CACHE_BYTES / (wt_bytes_per_pout>0?wt_bytes_per_pout:1);
    if(n_pout<1) n_pout=1;
    int chout_slice = n_pout * C8_POUT;
    if(chout_slice >= CHout){ chout_slice = ci_ceil_div(CHout,C8_POUT)*C8_POUT; p.chout_split_times=1; }
    else                     p.chout_split_times = ci_ceil_div(CHout, chout_slice);
    p.chout_slice = chout_slice;
    { int rem = CHout % chout_slice;
      p.chout_slice_last = (rem==0)? chout_slice : ci_ceil_div(rem,C8_POUT)*C8_POUT; }
    // Hout 拆分:数据缓存一次放多少输出高度
    int rows_in_cache = DAT_CACHE_BYTES / (dat_num_per_row*C8_TIN>0?dat_num_per_row*C8_TIN:1);
    if(rows_in_cache < Ky) rows_in_cache = Ky;
    int hout_first = (rows_in_cache + Py - Ky)/Sy + 1;
    int hout_mid   = (rows_in_cache - Ky)/Sy + 1;
    if(hout_mid<1) hout_mid=1;
    if(hout_first >= out_height){ p.hout_first=out_height; p.hout_split_times=1; p.hout_mid=hout_mid; p.hout_last=out_height; }
    else {
        if((out_height-hout_first)%hout_mid==0){ p.hout_split_times=(out_height-hout_first)/hout_mid+1; p.hout_last=hout_mid; }
        else { p.hout_split_times=(out_height-hout_first)/hout_mid+2; p.hout_last=(out_height-hout_first)%hout_mid; }
        p.hout_first=hout_first; p.hout_mid=hout_mid;
    }
    // 带宽最优 method
    int W_bw = Kx*Ky*CHout*CHin_slice;
    int D_bw = dat_num_per_row*Hin + dat_num_per_row*overlap*(p.hout_split_times-1);
    long bw_reuse_wt  = (long)D_bw*p.chout_split_times + W_bw;
    long bw_reuse_dat = (long)p.hout_split_times*W_bw + D_bw;
    p.method = (bw_reuse_wt <= bw_reuse_dat) ? 0 : 1;
    return p;
}

// 算第 k 个 Hout 块的:输出行起点/高度 + 输入起始行/块高度/上pad(块内坐标,== 纯C 已验证)。
static void hout_block_geom(struct SplitPlan p,int k,int OH,int Hin,int Ky,int Sy,int Py,
                            int*h_out_start,int*h_out_cnt,int*in_row_start,int*in_h_block,int*py_block){
    int hs, hc;
    if(k==0)                          { hs=0; hc=(p.hout_split_times==1)?OH:p.hout_first; }
    else if(k==p.hout_split_times-1)  { hs=p.hout_first+(k-1)*p.hout_mid; hc=p.hout_last; }
    else                              { hs=p.hout_first+(k-1)*p.hout_mid; hc=p.hout_mid; }
    if(hs+hc>OH) hc=OH-hs;
    int pyb=(k==0)?Py:0;
    int irs, ihb;
    if(k==0){
        irs=0;
        ihb=(hc-1)*Sy-pyb+(Ky-1)+1;
        if(ihb>Hin) ihb=Hin;
    }else{
        irs=hs*Sy-Py;                            // 本块首输出行窗口最上行(全局)= overlap 已含
        ihb=(hc-1)*Sy-pyb+(Ky-1)+1;
        if(irs+ihb>Hin) ihb=Hin-irs;             // 末块:底部 padding 由 (hin>=in_h_block) 触发
    }
    *h_out_start=hs; *h_out_cnt=hc; *in_row_start=irs; *in_h_block=ihb; *py_block=pyb;
}

// 智能卷积:按 plan 双层循环(method 决定外内层)调 run_convint8_batch。k3 p1 s1。
static void run_convint8_smart(const i8 *Wq,int CHIN,int CHOUT,int H,int W,int shift){
    _ci_wsrc = Wq;
    const int Kx=3,Ky=3,Sx=1,Sy=1,Px=1,Py=1;
    int OH=(H+2*Py-Ky)/Sy+1;   // == H (p1 s1)
    struct SplitPlan p=plan_conv_split(H,W,CHIN,CHOUT,Kx,Ky,Sx,Sy,Px,Py);
#ifdef SMART_FORCE_HSPLIT      // 调试:强制 Hout 分成 N 块(压块内坐标/padding 路径,小层也能验)
    { int hf=(OH+SMART_FORCE_HSPLIT-1)/SMART_FORCE_HSPLIT;
      p.hout_first=hf; p.hout_mid=hf;
      p.hout_split_times=(OH+hf-1)/hf;
      p.hout_last=OH-hf*(p.hout_split_times-1); }
#endif
#ifdef SMART_FORCE_CHSLICE     // 调试:强制 CHout slice(压双维度路径)
    { p.chout_slice=SMART_FORCE_CHSLICE;
      p.chout_split_times=(CHOUT+SMART_FORCE_CHSLICE-1)/SMART_FORCE_CHSLICE; }
#endif
    int hs,hc,irs,ihb,pyb;
    if(p.method==0){   // 外 CHout,内 Hout(权重复用)
        for(int n=0;n<p.chout_split_times;n++){
            int co0=n*p.chout_slice;
            int cnt=(n!=p.chout_split_times-1)?p.chout_slice:(CHOUT-co0);
            cnt=((cnt+C8_POUT-1)/C8_POUT)*C8_POUT;
            for(int k=0;k<p.hout_split_times;k++){
                hout_block_geom(p,k,OH,H,Ky,Sy,Py,&hs,&hc,&irs,&ihb,&pyb);
                if(hc<=0) continue;
                run_convint8_batch(CHIN,CHOUT,co0,cnt,H,W,shift,Kx,Ky,Py,Px, hs,hc,irs,ihb,pyb);
            }
        }
    }else{             // 外 Hout,内 CHout(数据复用)
        for(int k=0;k<p.hout_split_times;k++){
            hout_block_geom(p,k,OH,H,Ky,Sy,Py,&hs,&hc,&irs,&ihb,&pyb);
            if(hc<=0) continue;
            for(int n=0;n<p.chout_split_times;n++){
                int co0=n*p.chout_slice;
                int cnt=(n!=p.chout_split_times-1)?p.chout_slice:(CHOUT-co0);
                cnt=((cnt+C8_POUT-1)/C8_POUT)*C8_POUT;
                run_convint8_batch(CHIN,CHOUT,co0,cnt,H,W,shift,Kx,Ky,Py,Px, hs,hc,irs,ihb,pyb);
            }
        }
    }
}

// ========================= 跑 POOL(2×2 maxpool)=========================
// 完整 RunPool 配置算法(含宽方向 split_w_num>1 的多切块路径)。
//   W=28 时 Wout=14 > max_out_width=8 → split_w_num=2,必须按多切块算 first/middle/last,
//   按 split==1 的退化值写寄存器会让 POOL 卡死。
static void run_pool(uint32_t in_base,int CHIN,int H,int W){
    int KX=2,KY=2,SX=2,SY=2,PX=0,PY=0,P_left=PX,P_up=PY,P_right=0,P_down=0;
    int WOUT=(W+2*PX-KX)/SX+1, HOUT=(H+2*PY-KY)/SY+1;
    int overlap_x=KX-SX, overlap_y=KY-SY;
    int max_ow=(POOL_1D_DEP-KX)/SX+1;
    int split_w=(WOUT+max_ow-1)/max_ow;
    int fwo,fwi,mwo,mwi,lwo,lwi;
    if(split_w==1){ fwo=WOUT; fwi=W; }
    else          { fwo=max_ow; fwi=(fwo-1)*SX+KX-P_left; }
    mwo=max_ow; mwi=max_ow*SX+overlap_x;
    if((WOUT-fwo)%mwo==0){ split_w=(WOUT-fwo)/mwo+1; lwo=mwo; }
    else                 { split_w=(WOUT-fwo)/mwo+2; lwo=(WOUT-fwo)%mwo; }
    if(split_w==1){ lwi=fwi; lwo=fwo; }
    else          { lwi=W-fwi+overlap_x-(split_w-2)*(mwi-overlap_x); }
    int m1=mwo*KX, f1=fwo*KX-P_left, l1;
    if(lwi>=(KX+(lwo-1)*SX)){ l1=lwo*KX; P_right=0; }
    else { P_right=(KX+(lwo-1)*SX)-lwi-(split_w==1?P_left:0); l1=lwo*KX-P_right; }
    // 简单高方向(每输出行一个 tile)
    int split_h=HOUT, fhi=KY-P_up, mhi=KY, lhi=H-fhi+KY-SY-(split_h-2)*SY;
    if(lhi>mhi) lhi=mhi;
    // method=1 max
    POOL_WR(IN_BASE, in_base); POOL_WR(IN_SURFACE_STRIDE, POOL_PIX*W*H); POOL_WR(IN_LINE_STRIDE, POOL_PIX*W);   // 输入 base 可传(直接读 conv 输出,免 CPU 重排)
    POOL_WR(OUT_BASE, A_POOL_OUT);POOL_WR(OUT_SURFACE_STRIDE, POOL_PIX*WOUT*HOUT); POOL_WR(OUT_LINE_STRIDE, POOL_PIX*WOUT);
    POOL_WR(CH_DIV_TOUT, (CHIN+POOL_TOUT-1)/POOL_TOUT);
    POOL_WR(H_OUT, HOUT);
    POOL_WR(KERNEL, ACC_FLD(POOL_KX, KX) | ACC_FLD(POOL_SX, SX));
    POOL_WR(PAD, ACC_FLD(POOL_P_LEFT, P_left) | ACC_FLD(POOL_P_UP, P_up) | ACC_FLD(POOL_P_DOWN, P_down) | ACC_FLD(POOL_P_RIGHT, P_right));
    POOL_WR(WIDTH_IN, ACC_FLD(POOL_FIRST_WIDTH_IN, fwi) | ACC_FLD(POOL_MIDDLE_WIDTH_IN, mwi)); POOL_WR(LAST_WIDTH_IN, lwi);
    POOL_WR(WIDTH_OUT, ACC_FLD(POOL_FIRST_WIDTH_OUT, fwo) | ACC_FLD(POOL_MIDDLE_WIDTH_OUT, mwo)); POOL_WR(LAST_WIDTH_OUT, lwo);
    POOL_WR(RD1D, ACC_FLD(POOL_FIRST_1D_RD_NUM, f1) | ACC_FLD(POOL_MIDDLE_1D_RD_NUM, m1) | ACC_FLD(POOL_LAST_1D_RD_NUM, l1));
    POOL_WR(SPLIT, ACC_FLD(POOL_SPLIT_W_NUM, split_w) | ACC_FLD(POOL_SPLIT_H_NUM, split_h)); POOL_WR(HEIGHT_IN, ACC_FLD(POOL_FIRST_HEIGHT_IN, fhi) | ACC_FLD(POOL_MIDDLE_HEIGHT_IN, mhi)); POOL_WR(LAST_HEIGHT_IN, lhi);
    POOL_WR(OVERLAP, ACC_FLD(POOL_OVERLAP_X, overlap_x) | ACC_FLD(POOL_OVERLAP_Y, overlap_y));
    
    POOL_WR(OUT_BITS, 1);
    POOL_START(POOL_SUBFUNC_MAX);
    int to=20000000; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=POOL_DONE();
    if(to<=0) uart_puts(" [pool TIMEOUT]\n");
}

// ---- 缓存感知:算一层最多能一次算多少 CHout(权重不超片上缓存),返回 16 的倍数 ----
//   单批权重字节 = Ky·Kx·CHIN_pad·CHOUT_batch。要 ≤ WT_CACHE_BYTES。
//   CHOUT_batch 必须是 16 倍数(convint8 i8_out_pack 约束)。至少 16。
static int max_chout_batch(int CHIN_pad, int ky, int kx){
    int per16 = ky*kx*CHIN_pad*16;            // 每 16 个 CHout 的权重字节
    int n16 = WT_CACHE_BYTES / per16;          // 能放几个"16通道"
    if(n16<1) n16=1;                           // 至少 16(再小硬件也要 16;极端大 CHIN 单批 16 也可能超,但已是最小粒度)
    int b = n16*16;
    // i8_out_pack 做多对循环(+ BN 全值),单次调用支持任意 CHOUT(≤权重缓存)。
    //   默认 cap 到 C8_POUT(保守,与已验证路径一致);定义 EXPERIMENT_NO_CAP 后单次算完。
#ifndef EXPERIMENT_NO_CAP
    if(b > C8_POUT) b = C8_POUT;
#endif
#ifdef FORCE_CHOUT_BATCH                        // 调试:强制小 batch 验证拆分逻辑(默认不定义=按缓存)
    if(b>FORCE_CHOUT_BATCH) b=FORCE_CHOUT_BATCH;
#endif
    return b;
}

// ---- FC 单批:算 CHout [co0, co0+cnt) 这一段,输出写 out[co0..](全局 CHout 索引)----
static void run_fc_batch(const i8 *in, int CHIN, const i8 *W, int CHOUT_total,
                         int co0, int cnt, i8 *out, int relu, int shift){
    for(int ci=0;ci<CHIN;ci++) ci_in_put(A_CONV_IN,1,1,ci,0,0, in[ci]);
    // CHOUT pad 到 C8_POUT(=Tout=8),FC 再强制下限 16 保证偶数 Tout 组,i8_out_pack 多对循环无落单。
    int CHOUT_PAD=((cnt+C8_POUT-1)/C8_POUT)*C8_POUT; if(CHOUT_PAD<16) CHOUT_PAD=16;
    int TIN_DT=(C8_TIN+C8_TOUT-1)/C8_TOUT;
    int CHOUT_DT=(CHOUT_PAD+C8_TOUT-1)/C8_TOUT;
    int WT_CHIN_DT_TIN=(CHIN+C8_TIN-1)/C8_TIN;
    // 零拷贝:整层预排 FC 权重已在 _fc_wt_hw,直接用;否则运行时打包到 A_WT。
    uint32_t fc_wt_base = _fc_wt_hw ? _fc_wt_hw : A_WT;
    if(!_fc_wt_hw){
        volatile i8 *wt=(volatile i8*)A_WT; unsigned addr=0;
        for(int cog=0;cog<CHOUT_DT;cog++)
         for(int cig=0;cig<WT_CHIN_DT_TIN;cig++)
          for(int tout=0;tout<C8_TOUT;tout++)
           for(int tio=0;tio<TIN_DT;tio++){
                for(int lane=0;lane<C8_TOUT;lane++){
                    int tin=tio*C8_TOUT+lane;
                    int chout=cog*C8_TOUT+tout;          // 本批内 0..CHOUT_PAD-1
                    int chin =cig*C8_TIN +tin;
                    int gco = co0+chout;                  // 全局 chout
                    i8 w=(chout<cnt && gco<CHOUT_total && chin<CHIN)?W[gco*CHIN+chin]:0;
                    wt[addr+lane]=w;
                }
                addr+=C8_TOUT;
           }
    }
    dcache_flush();
    {
        int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN;
        int WT_BITS=1*1*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
        CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, 1); CONVI8_WR(HIN, 1); CONVI8_WR(WOUT, 1); CONVI8_WR(HOUT, 1);
        CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, 1);
        CONVI8_WR(IN_BASE, A_CONV_IN); CONVI8_WR(WT_BASE, fc_wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, A_CONV_OUT);
        CONVI8_WR(CHOUT_SPLIT_MINUS1, 0);
        CONVI8_WR(ACT, CI_REG16(relu,shift));
        
        CONVI8_WR(PAD, 0); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, 0x101);
        CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);
        CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*1*1); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*1);
        CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*1*1); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*1);
        CONVI8_WR(LAUNCH, 0x11F); CONVI8_START(CONVI8_SUBFUNC_CONV);
        int to=50000000; uint32_t rd=0;
        while(rd!=1&&--to>0) rd=CONVI8_DONE();
        if(to<=0) uart_puts(" [fc TIMEOUT]\n");
    }
    dcache_invalidate();
    for(int c=0;c<cnt;c++) out[co0+c] = ci_out_get(A_CONV_OUT,1,1,c,0,0);  // 本批输出
}

// ========================= FC = convint8 1×1 卷积(缓存感知 + CHout 软件拆分)=========================
//   把 FC 看成 CHIN→CHOUT 的 1×1 卷积。若权重超片上缓存,按 CHout 拆成多批,每批一次算子调用。
static void run_fc(const i8 *in, int CHIN, const i8 *W, int CHOUT, i8 *out, int relu, int shift){
    int CHIN_pad=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN;
    int batch = max_chout_batch(CHIN_pad, 1, 1);          // 一批最多算多少 CHout(不超缓存)
    // 零拷贝:预排 FC 权重整层一份,必须整层一次喂。FC 权重最大 94KB<128KB 缓存,满足。
    if(_fc_wt_hw){
        int CHOUT_pad=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT; if(CHOUT_pad<16)CHOUT_pad=16;
        int wt_bytes = CHOUT_pad*CHIN_pad;
        if(wt_bytes > WT_CACHE_BYTES){ uart_puts("[ERR] 零拷贝 FC 整层权重超缓存\n"); for(;;){} }
        batch = CHOUT;
    }
    for(int co0=0; co0<CHOUT; co0+=batch){
        int cnt = (co0+batch<=CHOUT) ? batch : (CHOUT-co0);
        run_fc_batch(in, CHIN, W, CHOUT, co0, cnt, out, relu, shift);
    }
}

static void print_dec(int v){
    char b[12]; int i=0; if(v==0){uart_putc('0');return;}
    if(v<0){uart_putc('-');v=-v;}
    while(v){b[i++]='0'+v%10;v/=10;}
    while(i)uart_putc(b[--i]);
}

// 开机自校验蓝本并解出各段指针;失败返回非0(主程序打印指引后停机,不算垃圾)
static int mnist_blob_init(void){
    unsigned magic = *(const volatile unsigned*)MNIST_BLOB_BASE;
    // ---- MI82:硬件流序预排,零拷贝(权重段地址直接给 CSR,图段直接当输入)----
    if (magic == 0x4D493832u) {
        const volatile mnist_hw_hdr *h = (const volatile mnist_hw_hdr*)MNIST_BLOB_BASE;
        if (h->c1!=MI_C1||h->c2!=MI_C2||h->fc1!=MI_FC1||h->fc2!=MI_FC2) {
            uart_puts("[ERR] MI82 维度不配\n"); return 1; }
        if (h->tout!=C8_TOUT||h->tin!=C8_TIN) {
            uart_puts("[ERR] MI82 档位(tout/tin)与程序不配——预排格式绑定档位\n"); return 1; }
        g_NTEST=h->n_test;
        g_S1=h->s1; g_S2=h->s2; g_SF1=h->sf1; g_SF2=h->sf2; g_SF3=h->sf3;
        // 权重:预排段地址 → 零拷贝(run_convint8/run_fc 检测 _ci_wt_hw/_fc_wt_hw 非0跳过打包)
        g_hw_wq1=MNIST_BLOB_BASE+h->seg[0].off; g_hw_wq2=MNIST_BLOB_BASE+h->seg[1].off;
        g_hw_wf1=MNIST_BLOB_BASE+h->seg[2].off; g_hw_wf2=MNIST_BLOB_BASE+h->seg[3].off;
        g_hw_wf3=MNIST_BLOB_BASE+h->seg[4].off;
        g_hw_testx=MNIST_BLOB_BASE+h->seg[5].off;   // 已按 conv1 输入布局预排(每图 28*28*8B)
        g_TESTY=(const unsigned char*)(MNIST_BLOB_BASE+h->seg[6].off);
        g_hw_mode=1;
        uart_puts("[blob] MI82 零拷贝 @0x81000000, n_test="); print_dec((int)g_NTEST); uart_puts("\n");
        return 0;
    }
    const volatile mnist_blob_hdr *h = (const volatile mnist_blob_hdr*)MNIST_BLOB_BASE;
    if (h->magic != 0x4D493831u) {
        uart_puts("[ERR] 0x81000000 无数据蓝本(magic 非 MI81/MI82)。先灌 mnist_data*.bin\n");
        return 1;
    }
    if (h->c1 != MI_C1 || h->c2 != MI_C2 || h->fc1 != MI_FC1 || h->fc2 != MI_FC2) {
        uart_puts("[ERR] 蓝本网络维度与程序不配(c1/c2/fc1/fc2)\n");
        return 1;
    }
    g_NTEST = h->n_test;
    g_S1 = h->s1; g_S2 = h->s2; g_SF1 = h->sf1; g_SF2 = h->sf2; g_SF3 = h->sf3;
    g_WQ1   = (const i8*)(MNIST_BLOB_BASE + h->seg[0].off);
    g_WQ2   = (const i8*)(MNIST_BLOB_BASE + h->seg[1].off);
    g_WF1   = (const i8*)(MNIST_BLOB_BASE + h->seg[2].off);
    g_WF2   = (const i8*)(MNIST_BLOB_BASE + h->seg[3].off);
    g_WF3   = (const i8*)(MNIST_BLOB_BASE + h->seg[4].off);
    g_TESTX = (const i8*)(MNIST_BLOB_BASE + h->seg[5].off);
    g_TESTY = (const unsigned char*)(MNIST_BLOB_BASE + h->seg[6].off);
    uart_puts("[blob] MI81 @0x81000000, n_test="); print_dec((int)g_NTEST); uart_puts("\n");
    return 0;
}

// CPU 缓冲(int8):pool 输出 + 三层 FC 的层间结果
static i8 p2buf[MI_C2*7*7];
static i8 fc1buf[MI_FC1], fc2buf[MI_FC2], fc3buf[10];

#ifdef HOUT_SPLIT_TEST
//-----------------------------------------------------------------
// Hout 分块硬件 bit-exact 测试:conv2 形态 14x14x16->16 k3p1s1。
//   ① 不拆(整层一次)→ ref[]   ② Hout 分块(N 块,run_convint8_batch 块内参数)→ got[]
//   逐字节比较。证明 Hout 硬件分块 == 不拆。HOUT_NBLK 控制块数(默认 2)。
//-----------------------------------------------------------------
#ifndef HOUT_NBLK
#define HOUT_NBLK 2
#endif
#define HT_H 14
#define HT_W 14
#define HT_CIN 16
#define HT_COUT 16
static i8 ht_ref[HT_COUT*HT_H*HT_W];
static i8 ht_got[HT_COUT*HT_H*HT_W];

// 填入 conv2-shaped 确定性输入(范围有意小,避免饱和把差异掩盖)
static void ht_fill_input(void){
    for(int c=0;c<HT_CIN;c++)for(int h=0;h<HT_H;h++)for(int w=0;w<HT_W;w++){
        int v=((c*37+h*11+w*7+3)%41)-20;          // [-20,20]
        ci_in_put(A_CONV_IN,HT_H,HT_W,c,h,w,(i8)v);
    }
}
static void ht_read_out(i8 *dst){
    for(int co=0;co<HT_COUT;co++)for(int h=0;h<HT_H;h++)for(int w=0;w<HT_W;w++)
        dst[(co*HT_H+h)*HT_W+w]=ci_out_get(A_CONV_OUT,HT_H,HT_W,co,h,w);
}
// 清输出区(确保比较有效,不是上一轮残留)
static void ht_clear_out(void){
    for(int co=0;co<HT_COUT;co++)for(int h=0;h<HT_H;h++)for(int w=0;w<HT_W;w++){
        unsigned a=A_CONV_OUT+((unsigned)(co/C8_POUT)*HT_H*HT_W+h*HT_W+w)*C8_POUT+(co%C8_POUT);
        *(volatile i8*)a=0;
    }
    dcache_flush();
}

int main(void){
    uart_puts("\n==== Hout-split HW bit-exact test (conv2 14x14x16->16) ====\n");
    if (mnist_blob_init()) { for(;;){} }
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    _ci_wsrc = MI_WQ2;
    const int Kx=3,Ky=3,Sy=1,Py=1,Px=1;
    int CHOUT_PAD=((HT_COUT+C8_POUT-1)/C8_POUT)*C8_POUT;  // 16

    // ① 不拆
    ht_fill_input(); ht_clear_out();
    uart_puts(" [nosplit.s]\n");
    run_convint8_batch(HT_CIN,HT_COUT,0,CHOUT_PAD,HT_H,HT_W,MI_SHIFT2,Kx,Ky,Py,Px, 0,HT_H,0,HT_H,Py);
    uart_puts(" [nosplit.d]\n");
    ht_read_out(ht_ref);

    // ② 分块路径
    ht_fill_input(); ht_clear_out();
#ifdef SMART_TEST
    // 走完整智能驱动 run_convint8_smart(用 SMART_FORCE_HSPLIT/CHSLICE 强制拆分)
    uart_puts(" [smart.s]\n");
    run_convint8_smart(MI_WQ2,HT_CIN,HT_COUT,HT_H,HT_W,MI_SHIFT2);
    uart_puts(" [smart.d]\n");
    (void)CHOUT_PAD;
#else
    // 手动 Hout 均分(直接调 run_convint8_batch,验地址/padding)
    int OH=HT_H, base=OH/HOUT_NBLK, rem=OH%HOUT_NBLK, hs=0;
    for(int b=0;b<HOUT_NBLK;b++){
        int hc=base+(b<rem?1:0); if(hc<=0)continue;
        int pyb=(b==0)?Py:0;
        int irs,ihb;
        if(b==0){ irs=0; ihb=(hc-1)*Sy-pyb+(Ky-1)+1; if(ihb>HT_H)ihb=HT_H; }
        else    { irs=hs*Sy-Py; ihb=(hc-1)*Sy-pyb+(Ky-1)+1; if(irs+ihb>HT_H)ihb=HT_H-irs; }
        uart_puts(" [blk "); print_dec(b);
        uart_puts(" hs="); print_dec(hs); uart_puts(" hc="); print_dec(hc);
        uart_puts(" irs="); print_dec(irs); uart_puts(" ihb="); print_dec(ihb);
        uart_puts(" pyb="); print_dec(pyb); uart_puts("]\n");
        run_convint8_batch(HT_CIN,HT_COUT,0,CHOUT_PAD,HT_H,HT_W,MI_SHIFT2,Kx,Ky,Py,Px, hs,hc,irs,ihb,pyb);
        hs+=hc;
    }
#endif
    ht_read_out(ht_got);

    // 比较
    int diff=0,first=-1;
    for(int i=0;i<HT_COUT*HT_H*HT_W;i++) if(ht_ref[i]!=ht_got[i]){ diff++; if(first<0)first=i; }
    uart_puts("==== Hout-split: ");
    if(diff==0) uart_puts("BIT-EXACT PASS");
    else { uart_puts("MISMATCH diff="); print_dec(diff); uart_puts(" first="); print_dec(first);
           uart_puts(" ref="); print_dec(ht_ref[first]); uart_puts(" got="); print_dec(ht_got[first]); }
    uart_puts(" ====\n");
    for(;;){}
    return 0;
}
#else
#ifdef DSE_BENCH
// DSE 校准基准:跑一批不同形状的层,每层打真硅 cycle([bench] 名 cyc=)。
//   造随机权重/输入(不管结果对错,只测 latency)。10 层整层可跑(不分批/分块)。
//   用途:多形状样本喂 DSE cost model 拟合(比只用 MNIST 5 层更泛化)。
static i8 _bench_wt[131072];   // 权重区(整层≤128KB)
static i8 _bench_in[131072];   // 输入区
static i8 _bench_out[8192];    // fc 输出
static unsigned _bench_t0;
static unsigned rd_mcyc(void){ unsigned c; __asm__ volatile("csrr %0,0xC00":"=r"(c)::"memory"); return c; }
static void bench_fill(i8 *p, int n){ unsigned s=12345; for(int i=0;i<n;i++){ s=s*1103515245u+12345u; p[i]=(i8)(s>>16); } }
// 路线A+硬件计数器:convint8 有 4 个状态寄存器做硬件性能计数(工作期间数拍,不含 CPU 轮询):
//   FSM_DAT_CYCLES=计算拍数(Roofline compute 边) · DMA_DAT_CYCLES + DMA_WT_CYCLES=访存拍数(memory 边)。
//   起跑时硬件自动清零,跑后读回 → 得纯硬件的 compute/memory 分解,是 Roofline 建模的金标准。
//   同时 rd_mcyc 测 CPU 墙钟(含轮询),对比可见轮询开销。
static void bench_prof(const char*nm){
    unsigned fsm=CONVI8_RD(FSM_DAT_CYCLES), dat=CONVI8_RD(DMA_DAT_CYCLES), wt=CONVI8_RD(DMA_WT_CYCLES), csw=CONVI8_RD(FSM_WT_CYCLES);
    uart_puts("[bench] "); uart_puts(nm);
    uart_puts(" fsm_dat="); print_dec((int)fsm);
    uart_puts(" dma_dat="); print_dec((int)dat);
    uart_puts(" dma_wt=");  print_dec((int)wt);
    uart_puts(" fsm_wt=");  print_dec((int)csw);
    uart_puts("\n");
}
static void bench_conv(const char*nm,int cin,int cout,int H,int W){
    bench_fill((i8*)A_WT, 9*((cout+7)/8*8)*((cin+15)/16*16));
    bench_fill((i8*)A_CONV_IN, ((cin+15)/16*16)*H*W);
    _ci_wt_hw = A_WT; _ci_in_hw = A_CONV_IN;
    // 清零硬件性能计数
    run_convint8(0, cin, cout, H, W, 8);
    _ci_wt_hw=0; _ci_in_hw=0;
    bench_prof(nm);                                // 读回硬件分解
}
static void bench_fc(const char*nm,int cin,int cout){
    bench_fill((i8*)A_WT, ((cout+7)/8*8)*((cin+15)/16*16));
    bench_fill(_bench_in, cin);
    _fc_wt_hw = A_WT;
    
    run_fc((const i8*)_bench_in, cin, 0, cout, _bench_out, 0, 8);
    _fc_wt_hw=0;
    bench_prof(nm);
}
// POOL 校准:读 POOL_RD(CYCLES)(本次运算的时钟数,起跑清零,不含 CPU 轮询)。
//   2×2 maxpool,形状靠 CHIN/H/W。
static void bench_pool(const char*nm,int cin,int H,int W){
    bench_fill((i8*)A_CONV_OUT, ((cin+POOL_TOUT-1)/POOL_TOUT)*POOL_PIX*H*W);   // pool 输入(随机)
    // 清零 pool 性能计数
    run_pool(A_CONV_OUT, cin, H, W);
    unsigned pc=POOL_RD(CYCLES);
    uart_puts("[bench] "); uart_puts(nm); uart_puts(" pool_cyc="); print_dec((int)pc); uart_puts("\n");
}
// MVM 校准:读 GEMM_RD(CYCLES)(本次运算的时钟数,起跑清零)。gemm 的窗口号 ACC_WIN_GEMM 在 acc_addr_map.h。
//   移植自 acc_mvm(trp)_driver_hs.c。
//   FP16 MVM:维度 TOKEN(序列长)× WIDTH_IN(reduction)× WIDTH_OUT。trp 与 f2w 转置(见 start 码/CHout)。
static void bench_mvm(const char*nm,int token,int width_in,int width_out,int is_trp){
    const int T=8, PX=16;                     // TOUT=8, PIXEL_DATA_BYTES=16
    int HEIGHT = token;                       // Win=Wout=TOKEN
    int chin  = ((width_in +T-1)/T)*T, chout = ((width_out+T-1)/T)*T;
    int cin_dt=(chin+T-1)/T, cout_dt=(chout+T-1)/T;
    int wt_chin=token, wt_chout = is_trp?width_in:width_out, wt_cout_dt=(wt_chout+T-1)/T;
    // 数据/权重预填(随机,不管结果)
    bench_fill((i8*)0x80100000u, PX*HEIGHT*cin_dt);        // DAT_IN
    bench_fill((i8*)0x80300000u, PX*wt_chin*wt_cout_dt);   // WT
    uint32_t head_cfg=(0u<<16)|1u;          // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    GEMM_WR(WT_BASE, 0x80300000u); GEMM_WR(ACT_BASE, 0x80100000u);
    GEMM_WR(ACT_HSTRIDE, PX*HEIGHT*cin_dt); GEMM_WR(ACT_GSTRIDE, PX*HEIGHT);
    GEMM_WR(OUT_BASE, 0x80500000u); GEMM_WR(OUT_HSTRIDE, PX*HEIGHT*cout_dt); GEMM_WR(OUT_GSTRIDE, PX*HEIGHT);
    GEMM_WR(WT_HSTRIDE, PX*wt_chin*wt_cout_dt); GEMM_WR(WT_GSTRIDE, PX*wt_chin);
    GEMM_WR(K, is_trp ? chin : token);            // 归约长度:abt = 通道数,aw = token 数(CSR v1 是 ch / weight_win 随模式对调)
    GEMM_WR(N, is_trp ? token : width_out);       // 输出个数:abt = key 数,aw = 输出通道数
    GEMM_WR(M, token);                            // 行数
    GEMM_WR(SCALE, is_trp?0x38000:0x3e000);          // rsqrt sentinel(近似,值不影响 latency)
    GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    // 清零性能计数
    GEMM_START(is_trp ? GEMM_SUBFUNC_ABT : GEMM_SUBFUNC_AW);                // start: trp=0x02, f2w=0x01
    int to=20000000; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=GEMM_DONE();
    unsigned pc=GEMM_RD(CYCLES);
    uart_puts("[bench] "); uart_puts(nm);
    uart_puts(to>0?" mvm_cyc=":" TIMEOUT=");
    print_dec((int)pc); uart_puts("\n");
}

// Softmax 校准(softmax 窗口,SOFTMAX_START)。每行对 TOKEN 长做 softmax(注意力矩阵 TOKEN×TOKEN)。
//   维度:ROWS=TOKEN 行,每行 TOKEN 元素(CHIN_DIV_TOUT=ceil(TOKEN/8) 通道组)。计数读 SOFTMAX_RD(CYCLES)。
//   CSR 序列移植自 acc_softmax_driver_hs.c。数据 bench_fill 预填(值不影响 latency)。
static void bench_softmax(const char*nm,int token){
    const int T=8, PX=16;
    int ROWS=token, cdt=(token+T-1)/T;
    bench_fill((i8*)0x80100000u, PX*ROWS*cdt);   // DAT_IN
    SOFTMAX_WR(MASK, 1);                                     // NEED_MASK
    SOFTMAX_WR(IN_BASE, 0x80100000u);
    SOFTMAX_WR(HSTRIDE, PX*ROWS*cdt); SOFTMAX_WR(IN_GSTRIDE, PX*ROWS);        // head 距离、通道组距离
    SOFTMAX_WR(OUT_BASE, 0x80400000u);
    SOFTMAX_WR(OUT_GSTRIDE, PX*ROWS);                                       // 输出的通道组距离
    SOFTMAX_WR(HEADS, 1);                                    // FEATURE_HEAD
    SOFTMAX_WR(N, token);                                // TOKEN
    SOFTMAX_WR(M, ROWS);                                 // ROWS
    // TOKEN-LAST_TOKEN
    SOFTMAX_WR(MASK_OFFSET, 0);                                    // LAST_TOKEN
    
    // 清零计数
    SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX);                                 // start
    int to=20000000; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=SOFTMAX_DONE();
    unsigned pc=SOFTMAX_RD(CYCLES);
    uart_puts("[bench] "); uart_puts(nm);
    uart_puts(to>0?" smax_cyc=":" TIMEOUT=");
    print_dec((int)pc); uart_puts("\n");
}

// LayerNorm 校准(ln 窗口,NORM=1 LayerNorm)。对 TOKEN 行 × CHIN 通道归一化。
//   维度:WIN=TOKEN 行,CHIN 归一化维(CHIN_DIV_TOUT=ceil(CHIN/8) 组)。计数读 LN_RD(CYCLES)。
//   CSR 序列移植自 acc_layernorm_driver_hs.c;fp20 recip 用固定合法值(不影响 latency)。
static void bench_ln(const char*nm,int token,int chin){
    const int T=8, PX=16;
    int WIN=token, cdt=(chin+T-1)/T;
    bench_fill((i8*)0x80100000u, PX*WIN*cdt);    // DAT_IN
    bench_fill((i8*)0x80200000u, PX*chin*2);     // gamma+bias(粗略够用)
    LN_WR(GB_BASE, 0x80200000u);                          // gamma/bias base
    LN_WR(IN_BASE, 0x80100000u);
    LN_WR(IN_GSTRIDE, PX*WIN*cdt); // in surface/line
    LN_WR(OUT_BASE, 0x80400000u);
    LN_WR(OUT_GSTRIDE, PX*WIN*cdt); // out surface/line
    LN_WR(N, chin);                                         // 通道数
    // HIN
    LN_WR(M, WIN);                                  // WIN=TOKEN
    LN_WR(M_VALID, token);                                // pixel_in=Height=TOKEN
    LN_WR(INV_N, 0x34000);                              // FP20(1/CHin) 合法值(latency 无关)
    LN_WR(NORM, 0);                                    // LayerNorm(CSR v1 写 1)
    // 清零计数
    LN_START(LN_SUBFUNC_NORM);                                 // start
    int to=20000000; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=LN_DONE();
    unsigned pc=LN_RD(CYCLES);
    uart_puts("[bench] "); uart_puts(nm);
    uart_puts(to>0?" ln_cyc=":" TIMEOUT=");
    print_dec((int)pc); uart_puts("\n");
}
// 以下 chpool / elem / filter 各走自己的窗口(ACC_WIN_*,acc_addr_map.h),寄存器名见 docs/csr/<算子>_csr.md。

// CHpool 校准(chpool 窗口,CHPOOL_SUBFUNC_MEAN)。通道均值池化。计数读 CHPOOL_RD(CYCLES)。
//   几何:WIN=空间元素数,CHIN=输入通道;CHOUT=WIN。CSR 移植 acc_chpool_driver_hs.c:42-57。Tout=8。
static void bench_chpool(const char*nm,int win,int chin){
    const int T=8, PIX=16;
    int chout=win, chin_dt=(chin+T-1)/T, chout_dt=(chout+T-1)/T;
    bench_fill((i8*)0x80100000u, PIX*win*chin_dt);
    CHPOOL_WR(IN_BASE, 0x80100000u); CHPOOL_WR(IN_GSTRIDE, win*PIX);       // 输入、相邻通道组的距离
    CHPOOL_WR(OUT_BASE, 0x80400000u);                                         // 输出
    CHPOOL_WR(M, win); CHPOOL_WR(N, chin); CHPOOL_WR(INV_N, acc_fp20_recip(chin));
    // (CYCLES 起跑时硬件自动清零)
    CHPOOL_START(CHPOOL_SUBFUNC_MEAN);                                         // chpool start
    int to=20000000; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=CHPOOL_DONE();
    unsigned pc=CHPOOL_RD(CYCLES);
    uart_puts("[bench] "); uart_puts(nm);
    uart_puts(to>0?" chpool_cyc=":" TIMEOUT="); print_dec((int)pc); uart_puts("\n");
}

// ElementWise 校准(elem 窗口,子功能=运算)。out[w][ch]=A op B(0加/1减/2乘)。计数读 ELEM_RD(CYCLES)。
//   几何:CHIN 通道,WIN 空间宽,Hin 高。CSR 移植 acc_elementwise_driver_hs.c:44-61。Tout=8。
static void bench_elementwise(const char*nm,int cin,int H,int W,int op){
    const int T=8;
    int chin_dt=(cin+T-1)/T;
    int line=W*T*2, surf=line*H;
    bench_fill((i8*)0x80100000u, T*2*W*H*chin_dt);
    bench_fill((i8*)0x80300000u, T*2*W*H*chin_dt);
    // EW_MODE 0/1/2
    ELEM_WR(A_BASE, 0x80100000u); ELEM_WR(IN_GSTRIDE, surf); ELEM_WR(IN_RSTRIDE, line); // A_BASE, in surf/line
    ELEM_WR(OUT_BASE, 0x80500000u); ELEM_WR(OUT_GSTRIDE, surf); ELEM_WR(OUT_RSTRIDE, line); // OUT_BASE, out surf/line
    ELEM_WR(N, cin); ELEM_WR(ROWS, H); ELEM_WR(T, W);
    ELEM_WR(B_BASE, 0x80300000u); // B_BASE
    // (CYCLES 起跑时硬件自动清零)
    ELEM_START((uint32_t)op);                                 // Elementwise_start
    int to=20000000; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=ELEM_DONE();
    unsigned pc=ELEM_RD(CYCLES);
    uart_puts("[bench] "); uart_puts(nm);
    uart_puts(to>0?" elem_cyc=":" TIMEOUT="); print_dec((int)pc); uart_puts("\n");
}

// Filter 校准(filter 窗口,3阶段 S0/S1/S2)。167-tap 1D-conv + 能量峰检。计数读 FILTER_RD(CYCLES)(每阶段起跑清零,三阶段相加)。
//   几何:dat_num 样本数,kx 核长(=167)。CSR 移植 acc_filter_verify.c:115-211。Tout=8。
#define FLT_CONV1D_TIN 21
static void bench_filter(const char*nm,int dat_num,int kx){
    const int T=8;
    int wt_num=kx, px=(wt_num-1)/2, sx=1;
    int wt_group_num=(wt_num+FLT_CONV1D_TIN-1)/FLT_CONV1D_TIN;
    int wt_slice_in_grp=(FLT_CONV1D_TIN+T-1)/T;
    int wt_tout_slice=wt_group_num*wt_slice_in_grp;
    uint32_t fp20_factor=0x06000;                 // 合法 fp20 常量(latency 无关)
    int vld_start=T-(px%T); if(vld_start==T) vld_start=0;
    int vld_end=2, LOG2_TOUT=3;
    uint32_t fmask=(1u<<LOG2_TOUT)-1;
    (void)vld_end;                            // CSR v2 只要有效起点(v1 的 vld_index 低半段没人读)
    int LINE_BUF_LEN=264, fsp=px+vld_start;
    int out_step=((LINE_BUF_LEN-2*fsp)/T)*T;
    int normal_in=out_step+2*fsp, first_in=out_step+fsp, first_out=out_step, normal_out=out_step;
    int K=(dat_num+fsp-LINE_BUF_LEN+out_step-1)/out_step;
    int Split_Times=K+1;
    int last_out=dat_num-out_step*K, last_in=dat_num-out_step*K+fsp;
    bench_fill((i8*)0x80100000u, ((dat_num+T-1)/T)*16);
    bench_fill((i8*)0x80300000u, wt_tout_slice*16);
    // (CYCLES 每阶段起跑时硬件自动清零)
    // S0: weight load
    FILTER_WR(TAPS_BASE, 0x80300000u); FILTER_WR(IN_BASE, 0); FILTER_WR(THRESHOLD, 0); FILTER_WR(IN_LEN, 0); FILTER_WR(OUT_BASE, 0); FILTER_WR(PAD_LEFT, 0); FILTER_WR(HITS_BASE, 0); FILTER_WR(OUT_LEN, 0); FILTER_WR(SLICE, 0);
    FILTER_WR(TAP_GROUPS, wt_group_num);
    FILTER_START(FILTER_SUBFUNC_S0);
    { uint32_t rd=0; int to=20000000; while(rd!=1&&--to>0) rd=FILTER_DONE(); }
    // S1: data split loop
    for(int i=0;i<Split_Times;i++){
        uint32_t mode; int Px_i, slice_in, slice_out; uint32_t fin,fout;
        if(i==0){ mode=0x1; Px_i=px; slice_in=first_in; slice_out=first_out;
                  fin=0x80100000u; fout=0x80500000u; }
        else if(i==Split_Times-1){ mode=0x4; Px_i=px; slice_in=last_in; slice_out=last_out;
                  fin=0x80100000u+(unsigned)(out_step*i-fsp)*2; fout=0x80500000u+(unsigned)(out_step*i)*2; }
        else { mode=0x2; Px_i=0; slice_in=normal_in; slice_out=normal_out;
                  fin=0x80100000u+(unsigned)(out_step*i-fsp)*2; fout=0x80500000u+(unsigned)(out_step*i)*2; }
        FILTER_WR(TAPS_BASE, 0x80300000u); FILTER_WR(IN_BASE, fin); FILTER_WR(THRESHOLD, fp20_factor); FILTER_WR(IN_LEN, (uint32_t)slice_in);
        FILTER_WR(OUT_BASE, fout); FILTER_WR(PAD_LEFT, (uint32_t)Px_i);
        FILTER_WR(HITS_BASE, 0x80700000u); FILTER_WR(TAP_GROUPS, wt_group_num);
        int slice_out_hw=((slice_out+T-1)/T)*T;
        FILTER_WR(OUT_LEN, (uint32_t)slice_out_hw); FILTER_WR(SLICE, ((mode == 0x1) ? 1u : (mode == 0x4) ? 2u : 0u) | (((uint32_t)vld_start & fmask) << 2));
        FILTER_START(FILTER_SUBFUNC_S1);
        uint32_t rd=0; int to=20000000; while(rd!=1&&--to>0) rd=FILTER_DONE();
    }
    // S2: finalize
    FILTER_WR(TAPS_BASE, 0); FILTER_WR(IN_BASE, 0); FILTER_WR(THRESHOLD, fp20_factor); FILTER_WR(IN_LEN, 0); FILTER_WR(OUT_BASE, 0); FILTER_WR(PAD_LEFT, 0);
    FILTER_WR(HITS_BASE, 0x80700000u); FILTER_WR(TAP_GROUPS, 0); FILTER_WR(OUT_LEN, 0); FILTER_WR(SLICE, 0);
    FILTER_START(FILTER_SUBFUNC_S2);
    { uint32_t rd=0; int to=20000000; while(rd!=1&&--to>0) rd=FILTER_DONE(); }
    unsigned pc=FILTER_RD(CYCLES);
    uart_puts("[bench] "); uart_puts(nm); uart_puts(" filter_cyc="); print_dec((int)pc); uart_puts("\n");
    (void)first_in;(void)normal_in;(void)first_out;(void)normal_out;(void)last_out;(void)last_in;
}
int main(void){
    uart_puts("\n==== DSE bench (multi-shape latency) ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    bench_conv("conv_s",   1,  8,  8, 8);
    bench_conv("conv_m",  16, 32, 16,16);
    bench_conv("conv_l",  32, 64, 16,16);
    bench_conv("conv_w",  16, 16, 32,32);
    bench_conv("conv_88",64, 64,  8, 8);    // run_convint8 硬编 k3,即 conv 8x8 k3(有效样本)
    bench_fc("fc_s",   64,  32);
    bench_fc("fc_m",  256,  64);
    bench_fc("fc_w",  512, 128);
    bench_fc("fc_d", 1024,  64);
    bench_fc("fc_sq", 128, 128);
    // POOL 校准层(2×2 maxpool,不同 CHIN/H/W)
    bench_pool("pool_s",  8,  8, 8);
    bench_pool("pool_m", 16, 28,28);   // MNIST conv1→pool1 同规模
    bench_pool("pool_l", 16, 56,56);
    bench_pool("pool_c", 64, 14,14);   // 多通道
    bench_pool("pool_t", 16, 14,14);   // MNIST conv2→pool2 同规模
    // MVM 校准层(matrix,FP16):单头合法域(MAX_CH_per_HEAD=8):
    //   F2W → WIDTH_OUT 必须=8, 自由 = TOKEN(=HEIGHT=WIDTH_IN reduction)
    //   TRP → WIDTH_IN  必须=8, 自由 = TOKEN, WIDTH_OUT(=TOKEN)
    //   成本 ≈ a*(H*ci_dt*co_dt) + b(填充/排空)。多 TOKEN 点分离 slope/intercept。
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;   // matrix 同 verify 用 model_sw=0
    bench_mvm("f2w_16",  16,  16,  8, 0);   // F2W: WIDTH_IN=TOKEN, WIDTH_OUT=8
    bench_mvm("f2w_24",  24,  24,  8, 0);
    bench_mvm("f2w_32",  32,  32,  8, 0);
    bench_mvm("f2w_48",  48,  48,  8, 0);
    bench_mvm("f2w_64",  64,  64,  8, 0);
    bench_mvm("f2w_96",  96,  96,  8, 0);
    bench_mvm("trp_16",  16,   8, 16, 1);   // TRP: WIDTH_IN=8, WIDTH_OUT=TOKEN
    bench_mvm("trp_24",  24,   8, 24, 1);
    bench_mvm("trp_32",  32,   8, 32, 1);
    bench_mvm("trp_48",  48,   8, 48, 1);
    bench_mvm("trp_64",  64,   8, 64, 1);
    bench_mvm("trp_96",  96,   8, 96, 1);
    // 约束(板上实测):"双大"MVM(ci_dt>1 且 co_dt>1)硬件不支持单头跑——width_out=64 时挂死;
    //   且 H*ci_dt*co_dt 模型外推失败(p16 实测686 vs 外推543 差-21%;p32 实测1068 vs 1734 差+62%;
    //   同 Hcico=128 单头只491 → Hcico 不足以定成本)。→ 投影必须拆成【多个单头】跑(head_dim=8),
    //   每头是单头 f2w(width_out=8),即已标定的 f2w_64 形状(1714 cyc,公式吻合)。故 DSE 里投影
    //   = n_heads × 单头 f2w,不建"双大"MVM。以下两点保留仅作外推失败的实证记录(勿删)。
    bench_mvm("f2w_p16",  32,  16, 16, 0);   // ci_dt=2 co_dt=2(外推失败实证)
    bench_mvm("f2w_p32",  32,  32, 32, 0);   // ci_dt=4 co_dt=4(外推失败实证)
    // Softmax 校准(注意力矩阵每行 softmax,TOKEN×TOKEN):变 token
    bench_softmax("sm_16",  16);
    bench_softmax("sm_32",  32);
    bench_softmax("sm_48",  48);
    bench_softmax("sm_64",  64);
    bench_softmax("sm_96",  96);
    bench_softmax("sm_128",128);
    // LayerNorm 校准(TOKEN 行 × CHIN 归一化维):变 token(固定 chin)+ 变 chin(固定 token)
    bench_ln("ln_t16",  16,  32);
    bench_ln("ln_t32",  32,  32);
    bench_ln("ln_t64",  64,  32);
    bench_ln("ln_t128",128,  32);
    bench_ln("ln_c16",  64,  16);
    bench_ln("ln_c64",  64,  64);
    bench_ln("ln_c128", 64, 128);
    // chpool/elementwise/filter 校准——实测硬件 CYCLES 对比 DSE 结构式公式
    bench_chpool("chp_s",   64, 16);
    bench_chpool("chp_m",  128, 32);
    bench_chpool("chp_v",  250, 32);   // driver/tb 原生验证配置
    bench_chpool("chp_l",  500, 64);
    bench_elementwise("ew_s",   16,  8,  8, 0);
    bench_elementwise("ew_m",   64,  1, 64, 0);   // driver 原生规模
    bench_elementwise("ew_l",  128, 16, 16, 0);
    bench_elementwise("ew_w",   64, 32, 32, 0);
    bench_filter("flt_s",  1000, 167);
    bench_filter("flt_m",  5000, 167);
    bench_filter("flt_v", 10000, 167);   // driver/tb 原生验证配置
    uart_puts("==== bench done ====\n");
    sim_exit(0);
    for(;;){}
}
#else
int main(void){
    uart_puts("\n==== Aivado MNIST INT8 (convint8 + POOL all-HW) ====\n");
    if (mnist_blob_init()) { for(;;){} }
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    int correct=0;
    int NLOOP = MI_NTEST;
#ifdef MNIST_NTEST
    if(MNIST_NTEST<NLOOP) NLOOP=MNIST_NTEST;
#endif

#ifdef MN_DBG
#define DBG(s) uart_puts(s)
#else
#define DBG(s) ((void)0)
#endif
    for(int n=0;n<NLOOP;n++){
        // ---------- conv1: 输入 28×28×1 ----------
        if(g_hw_mode){
            // 真零拷贝:图已在蓝本里按 conv1 输入布局预排,加速器直接读蓝本地址,CPU 不搬!
            _ci_in_hw = g_hw_testx + (unsigned)n*28*28*C8_PIN;   // 输入直接指蓝本第 n 张图
            _ci_wt_hw = g_hw_wq1;                                // 权重段地址 → 零拷贝
        } else {
            for(int h=0;h<28;h++) for(int w=0;w<28;w++)
                ci_in_put(A_CONV_IN,28,28,0,h,w, MI_TESTX[n*28*28+h*28+w]);
        }
        DBG(" [c1.s]\n"); PROF_BEG(); run_convint8(MI_WQ1, 1, MI_C1, 28, 28, MI_SHIFT1); PROF_END("conv1"); DBG(" [c1.d]\n");
        _ci_wt_hw=0; _ci_in_hw=0;   // 复位:conv2 输入用工作区                            // 复位(下面层各自设)
        dcache_flush();
        // 零重排:conv 输出布局(Tout=8)== pool 输入布局,pool 直接读 A_CONV_OUT,CPU 不搬!
        DBG(" [p1.s]\n"); PROF_BEG(); run_pool(A_CONV_OUT, MI_C1, 28, 28); PROF_END("pool1"); DBG(" [p1.d]\n");   // → A_POOL_OUT 14×14×16
        dcache_invalidate();

        // ---------- conv2: 输入 14×14×16 ----------
        // 零重排:pool 输出布局(Tout=8)== conv 输入布局,conv2 直接读 A_POOL_OUT!
        _ci_in_hw = A_POOL_OUT;
        if(g_hw_mode) _ci_wt_hw=g_hw_wq2;
        DBG(" [c2.s]\n"); PROF_BEG(); run_convint8(MI_WQ2, MI_C1, MI_C2, 14, 14, MI_SHIFT2); PROF_END("conv2"); DBG(" [c2.d]\n");
        _ci_wt_hw=0; _ci_in_hw=0;
        dcache_flush();
        // 零重排:pool2 直接读 conv2 输出 A_CONV_OUT。
        DBG(" [p2.s]\n"); PROF_BEG(); run_pool(A_CONV_OUT, MI_C2, 14, 14); PROF_END("pool2"); DBG(" [p2.d]\n");
        dcache_invalidate();

        // ---------- flatten 7*7*16 → 类 LeNet-5 三层 FC(都 convint8 1×1)→ argmax ----------
        // flatten = c*49 + h*7 + w(与训练 torch flatten [C,H,W] 一致)
        for(int c=0;c<MI_C2;c++) for(int h=0;h<7;h++) for(int w=0;w<7;w++)
            p2buf[(c*7+h)*7+w] = pl_get(A_POOL_OUT,7,7,c,h,w);
        int FLAT=7*7*MI_C2;
        if(g_hw_mode) _fc_wt_hw=g_hw_wf1;
        DBG(" [fc1.s]\n"); PROF_BEG(); run_fc(p2buf, FLAT,   MI_WF1, MI_FC1, fc1buf, 1, MI_SHIFTF1); PROF_END("fc1"); DBG(" [fc1.d]\n"); // 784→120 ReLU
        if(g_hw_mode) _fc_wt_hw=g_hw_wf2;
        DBG(" [fc2.s]\n"); PROF_BEG(); run_fc(fc1buf, MI_FC1,MI_WF2, MI_FC2, fc2buf, 1, MI_SHIFTF2); PROF_END("fc2"); DBG(" [fc2.d]\n"); // 120→84  ReLU
        if(g_hw_mode) _fc_wt_hw=g_hw_wf3;
        DBG(" [fc3.s]\n"); PROF_BEG(); run_fc(fc2buf, MI_FC2,MI_WF3, 10,     fc3buf, 0, MI_SHIFTF3); PROF_END("fc3"); DBG(" [fc3.d]\n"); // 84→10
        _fc_wt_hw=0;
        int best=0, bestv=-1000;
        for(int co=0;co<10;co++) if(fc3buf[co]>bestv){bestv=fc3buf[co];best=co;}
        uart_puts("img "); print_dec(n);
        uart_puts(": pred="); print_dec(best);
        uart_puts(" truth="); print_dec(MI_TESTY[n]);
        uart_puts(best==MI_TESTY[n]?" OK\n":" X\n");
        if(best==MI_TESTY[n]) correct++;
    }
    uart_puts("==== MNIST INT8 accuracy: "); print_dec(correct);
    uart_puts("/"); print_dec(NLOOP); uart_puts(" ====\n");
    sim_exit(correct);        // 仿真自收工:tb 检测魔术地址结束,code=正确张数
    return 0;
}
#endif // DSE_BENCH
#endif // HOUT_SPLIT_TEST
