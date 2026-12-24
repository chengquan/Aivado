//-----------------------------------------------------------------
// acc_mnist_int8.c(Linux 用户态版)—— MNIST 全硬件:convint8 + POOL。
//
//   由 sdk/baremetal/examples/acc_mnist_int8.c 机械移植(算法零改动,改动仅四类):
//     ① CSR 经 /dev/aivado_operator mmap(CONVI8_WR / POOL_WR ...,窗口号见 acc_addr_map.h);
//     ② 数据 buffer 全部落在驱动 4MB DMA 池(phys=yacc_dma_phys,加速器 DMA
//        用物理地址,CPU 经 dma_virt() 的非缓存映射读写同一块);
//     ③ dcache_flush/invalidate → 空操作(映射本身 pgprot_noncached,天然一致);
//     ④ uart_puts/putc → stdio。
//   裸机版算法改动时,本文件按上面四类差异同步移植。
//   跑法:mkdisk.sh 编进虚拟磁盘 → Linux 里 /opt/acc_mnist_int8;期望 16/20。
//-----------------------------------------------------------------
#include "../acc_operator.h"
#include <string.h>
#include <fcntl.h>
#include <unistd.h>

//=================================================================
// 数据来源(Linux 版,运行时自动选):
//   优先  文件蓝本 /opt/mnist_data.bin(或 argv[1] 指定;格式同裸机蓝本 MI81,
//         由 models/make_mnist_blob.py 生成,随虚拟磁盘下发)——换数据集只换文件;
//   文件缺失或维度不配时报错退出(无内嵌数据)。
//=================================================================
typedef struct {
    unsigned magic;                      // 0x4D493831 "MI81"
    unsigned n_test, c1, c2, fc1, fc2;
    unsigned s1, s2, sf1, sf2, sf3;
    struct { unsigned off, len; } seg[7]; // wq1 wq2 wf1 wf2 wf3 testx testy
} mnist_blob_hdr;

static void uart_putc(char c){ putchar(c); }
static void uart_puts(const char*s){ fputs(s,stdout); fflush(stdout); }
static void dcache_flush(void){}       /* DMA 池映射非缓存,无需刷 */
static void dcache_invalidate(void){}
static void sim_exit(unsigned int code){ (void)code; }  /* 裸机魔术退出,Linux 下无义 */
static void print_dec(int v);

//-----------------------------------------------------------------
// acc_mnist_int8.c —— MNIST 全硬件:convint8 卷积 + POOL 硬件池化(端到端)。
//
//   28×28×1 → convint8 Conv1(win1,k3 p1,CHOUT16,+ReLU,>>8) → POOL maxpool(win4) 14×14×16
//           → convint8 Conv2(win1,CHOUT16,+ReLU) → POOL maxpool(win4) 7×7×16
//           → flatten 784 → FC(→10) [CPU] → argmax [CPU]
//
//   重活(两层卷积 + 两层池化)全在加速器(convint8 + POOL)。窗口号由 WIN_CI8/WIN_POOL
//   宏定;GUI 导出子集时导出工具按 assign_ctrl_windows 自动改写这两个宏(裸机+Linux 两份都改)。
//   RISC-V 只做:摆数据、跑 FC(10 输出)、argmax。
//
//   零重排(与裸机版统一,POOL_TOUT=C8_TOUT=8):MNIST 中 pool 必须与 conv 同档(串联,
//     布局须对齐)。conv 输出布局 == pool 输入布局(逐字节一致),pool 直接读 A_CONV_OUT、
//     conv2 直接读 A_POOL_OUT,CPU 免层间重排。故需配 【POOL_T8 的 bit】(与裸机一致,
//     GUI 一个 bit 两版通用);MI82 蓝本也冻结 conv Tout=8/Tin=16。
//
//   convint8 定点:out = clamp_i8(ReLU((Σ feat·W + 128) >> 8))。REQ_SHIFT=8 硬编码。
//-----------------------------------------------------------------
// (bm.h 由下方 Linux 兼容层替代)
// 网络结构编译期固定(静态缓冲区尺寸);蓝本头部维度用于校验
#define MI_C1  16
#define MI_C2  16
#define MI_FC1 120
#define MI_FC2 84

// 运行时数据指针:来自文件蓝本(/opt/mnist_data.bin,mkdisk 随磁盘下发)
static const signed char *g_WQ1, *g_WQ2, *g_WF1, *g_WF2, *g_WF3, *g_TESTX;
static const unsigned char *g_TESTY;
static int g_NTEST, g_S1, g_S2, g_SF1, g_SF2, g_SF3;
// MI82 硬件流序预排蓝本头 + 零拷贝段物理地址(DMA 池内)
typedef struct { unsigned magic,n_test,c1,c2,fc1,fc2,tout,tin,s1,s2,sf1,sf2,sf3;
                 struct{unsigned off,len;}seg[7]; } mnist_hw_hdr;
static uint32_t g_hw_wq1,g_hw_wq2,g_hw_wf1,g_hw_wf2,g_hw_wf3,g_hw_testx;
static int g_hw_mode;
static uint32_t _ci_wt_hw, _fc_wt_hw;   // 当前层零拷贝权重段物理地址(0=运行时打包)
static uint32_t _ci_in_hw;              // conv 输入零拷贝:非0=输入直接读此地址(零重排:上层输出/蓝本预排图),CPU 不搬

// 加载文件蓝本;失败返回非0(主程序报错退出,数据必须随磁盘就位)
static int mnist_blob_load(const char *path){
    // ---- MI82:真·零拷贝——read() 直接把文件读进已 mmap 的 DMA 池,加速器原地读,无二次 memcpy。
    //   (fread/malloc 得到的是内核管的普通内存,加速器访问不到,还得再 memcpy 进池,所以用 open+read。)
    {
        int fd = open(path, O_RDONLY);
        if (fd < 0) return 1;
        // 先读头(校验 magic/维度),头对了再把整文件 read 进 DMA 池
        mnist_hw_hdr hd;
        if (read(fd, &hd, sizeof(hd)) == (ssize_t)sizeof(hd) && hd.magic == 0x4D493832u) {
            if (hd.c1!=MI_C1||hd.c2!=MI_C2||hd.fc1!=MI_FC1||hd.fc2!=MI_FC2){
                printf("[blob] MI82 维度不配\n"); close(fd); return 5; }
            if (hd.tout!=8||hd.tin!=16){
                printf("[blob] MI82 档位(tout/tin)不配——预排绑定档位\n"); close(fd); return 6; }
            uint32_t blob_phys = (uint32_t)yacc_dma_phys + 0x300000u;   // DMA 池尾部空区
            volatile unsigned char *dst = (volatile unsigned char*)dma_virt(blob_phys);
            lseek(fd, 0, SEEK_SET);                                     // 回到文件头,整体读进池
            ssize_t got, total=0;
            while ((got = read(fd, (void*)(dst+total), 65536)) > 0) total += got;
            close(fd);
            g_hw_wq1=blob_phys+hd.seg[0].off; g_hw_wq2=blob_phys+hd.seg[1].off;
            g_hw_wf1=blob_phys+hd.seg[2].off; g_hw_wf2=blob_phys+hd.seg[3].off;
            g_hw_wf3=blob_phys+hd.seg[4].off;
            g_hw_testx=blob_phys+hd.seg[5].off;                         // 预排图(每图 28*28*8B)
            g_TESTY=(const unsigned char*)dma_virt(blob_phys+hd.seg[6].off);  // 标签也在池里,CPU 经映射读
            g_NTEST=(int)hd.n_test;
            g_S1=(int)hd.s1; g_S2=(int)hd.s2; g_SF1=(int)hd.sf1; g_SF2=(int)hd.sf2; g_SF3=(int)hd.sf3;
            g_hw_mode=1;
            printf("[blob] %s MI82 真零拷贝(read→池+0x300000), n_test=%d\n", path, g_NTEST);
            return 0;
        }
        close(fd);   // 非 MI82,走 MI81 路径(fopen+malloc)
    }
    // ---- MI81:原始张量,运行时打包(fopen 到普通内存即可,不涉加速器直读)----
    FILE *f = fopen(path, "rb");
    if (!f) return 1;
    fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);
    if (sz < (long)sizeof(mnist_blob_hdr)) { fclose(f); return 2; }
    unsigned char *buf = malloc(sz);
    if (!buf || fread(buf, 1, sz, f) != (size_t)sz) { fclose(f); free(buf); return 3; }
    fclose(f);
    const mnist_blob_hdr *h = (const mnist_blob_hdr*)buf;
    if (h->magic != 0x4D493831u) { printf("[blob] %s: magic 非 MI81/MI82\n", path); free(buf); return 4; }
    if (h->c1 != MI_C1 || h->c2 != MI_C2 || h->fc1 != MI_FC1 || h->fc2 != MI_FC2) {
        printf("[blob] %s: 网络维度与程序不配\n", path); free(buf); return 5;
    }
    g_WQ1   = (const signed char*)(buf + h->seg[0].off);
    g_WQ2   = (const signed char*)(buf + h->seg[1].off);
    g_WF1   = (const signed char*)(buf + h->seg[2].off);
    g_WF2   = (const signed char*)(buf + h->seg[3].off);
    g_WF3   = (const signed char*)(buf + h->seg[4].off);
    g_TESTX = (const signed char*)(buf + h->seg[5].off);
    g_TESTY = (const unsigned char*)(buf + h->seg[6].off);
    g_NTEST = (int)h->n_test;
    g_S1=(int)h->s1; g_S2=(int)h->s2; g_SF1=(int)h->sf1; g_SF2=(int)h->sf2; g_SF3=(int)h->sf3;
    printf("[blob] %s 已加载, n_test=%d\n", path, g_NTEST);
    return 0;
}


typedef signed char i8;

// ========================= 算子窗口 + CSR =========================
// 寄存器访问用 acc_csr.h 的 CONVI8_WR / POOL_WR(../acc_operator.h 把它们指到 mmap 出来的窗口上)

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

// ========================= POOL 参数(Tout=8,零重排,与裸机版统一)=========================
// MNIST 硬约束:pool 必须与 conv 同档(串联,布局须对齐)。故 POOL_TOUT 绑定到 C8_TOUT(=8),
//   pool 直接读 conv 输出、conv2 直接读 pool 输出,CPU 免层间重排(见 main 循环)。需配 POOL_T8 的 bit。
#define POOL_TOUT C8_TOUT
#define POOL_PIX  (POOL_TOUT*1)     // 8 字节/像素(Tout=8 × INT8)
#define POOL_1D_DEP 16

// ========================= DRAM 工作区 =========================
#define A_CONV_IN   ((uint32_t)yacc_dma_phys+0x010000u)   // convint8 输入(偏移非0:池基址=仿真魔术退出地址,写字0会误触 $finish)
#define A_WT        ((uint32_t)yacc_dma_phys+0x090000u)   // convint8 权重(打包批 ≤128KB)
#define A_CONV_OUT  ((uint32_t)yacc_dma_phys+0x110000u)   // convint8 输出
#define A_POOL_IN   ((uint32_t)yacc_dma_phys+0x190000u)   // POOL 输入
#define A_POOL_OUT  ((uint32_t)yacc_dma_phys+0x210000u)   // POOL 输出

// ---- convint8 输入布局: addr=base+((ci/Tout)*H*W+h*W+w)*PIN+(ci%Tout) ----
static inline void ci_in_put(uint32_t base,int H,int W,int ci,int h,int w,i8 v){
    unsigned a=base+((unsigned)(ci/C8_TOUT)*H*W+h*W+w)*C8_PIN+(ci%C8_TOUT);
    *(volatile i8*)dma_virt(a)=v;
}
// ---- convint8 输出布局: addr=base+((co/POUT)*H*W+h*W+w)*POUT+(co%POUT) ----  (POUT=8, 紧密)
static inline i8 ci_out_get(uint32_t base,int H,int W,int co,int h,int w){
    unsigned a=base+((unsigned)(co/C8_POUT)*H*W+h*W+w)*C8_POUT+(co%C8_POUT);
    return *(volatile i8*)dma_virt(a);
}
// ---- POOL 布局(in/out 同): addr=base+((c/Tout)*H*W+h*W+w)*PIX+(c%Tout) ----
static inline void pl_put(uint32_t base,int H,int W,int c,int h,int w,i8 v){
    unsigned a=base+((unsigned)(c/POOL_TOUT)*H*W+h*W+w)*POOL_PIX+(c%POOL_TOUT);
    *(volatile i8*)dma_virt(a)=v;
}
static inline i8 pl_get(uint32_t base,int H,int W,int c,int h,int w){
    unsigned a=base+((unsigned)(c/POOL_TOUT)*H*W+h*W+w)*POOL_PIX+(c%POOL_TOUT);
    return *(volatile i8*)dma_virt(a);
}

// 当前层权重源指针(run_convint8 设,run_convint8_batch 打子集用)。
static const i8 *_ci_wsrc;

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
    // 打包本批权重(全局 chout = co0+局部):build_ci_weight 是整层版,这里直接打子集
    if(!_ci_wt_hw){
        int TIN_DT=(C8_TIN+C8_TOUT-1)/C8_TOUT;
        int CHOUT_DT=(CHOUT_PAD+C8_TOUT-1)/C8_TOUT;
        volatile i8 *wt=(volatile i8*)dma_virt(A_WT); unsigned addr=0;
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
    // 输入 base 偏移到本块起始输入行(line_stride_in = C8_PIN*W);零重排:_ci_in_hw 非0 时直读该地址(上层输出)
    unsigned in_base = (_ci_in_hw ? _ci_in_hw : A_CONV_IN) + (unsigned)in_row_start*(C8_PIN*W);
    // 输出 base = co0 channel-group(组 stride=满图 H*W*POUT) + 本块起始输出行(line_stride_out = C8_POUT*WOUT)
    unsigned out_base = A_CONV_OUT + (unsigned)(co0/C8_POUT)*H*W*C8_POUT
                                   + (unsigned)h_out_start*(C8_POUT*WOUT);
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, W); CONVI8_WR(HIN, in_h_block); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, h_out_cnt);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*h_out_cnt);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, (_ci_wt_hw?_ci_wt_hw:A_WT)); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0);
    CONVI8_WR(ACT, CI_REG16(1,shift));
    
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, py_block) | ACC_FLD(CONVI8_PX, px)); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, kx) | ACC_FLD(CONVI8_KY, ky));
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*W*H); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*W);                       // 输入 surface/line(surface 用满图 H)
    CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT_FULL); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);       // 输出 surface/line(surface 用满图 HOUT)
    CONVI8_WR(LAUNCH, 0x11F); CONVI8_START(CONVI8_SUBFUNC_CONV);
#ifdef MN_DBG
    int to=3000000;
#else
    int to=50000000;
#endif
    uint32_t rd=0;
    while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0) uart_puts(" [ci8 TIMEOUT]\n");
#ifdef MN_DBG
    else { uart_puts(" [ci8 ok polls_left="); print_dec(to); uart_puts("]"); }
#endif
    dcache_invalidate();
}

// ========================= 跑 convint8(缓存感知:权重超缓存自动切 CHout)=========================
//   k3 p1 s1 卷积。MNIST 层小不触发拆分;大通道层权重超 128KB 时自动按 CHout 分批(每批 ≤ 缓存)。
static int max_chout_batch(int CHIN_pad, int ky, int kx);   // 前置声明
static void run_convint8(const i8 *Wq,int CHIN,int CHOUT,int H,int W,int shift){
    _ci_wsrc = Wq;                                          // 供 run_convint8_batch 打权重子集
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN;
    int batch = max_chout_batch(CHIN_PAD, 3, 3);            // k3:每批最多多少 CHout 不超权重缓存
    if(_ci_wt_hw){  // 零拷贝:整层预排权重必须整层一次喂(超缓存才报错)
        int CHOUT_pad=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
        if(3*3*CHOUT_pad*CHIN_PAD > WT_CACHE_BYTES){ printf("[ERR] 零拷贝 conv 超缓存\n"); exit(1); }
        batch=CHOUT_pad;
    }
    if(batch % C8_POUT) batch = (batch/C8_POUT)*C8_POUT;    // 对齐到 8(POUT)倍数,保证输出分组干净
    if(batch < C8_POUT) batch = C8_POUT;                    // 至少 8
    for(int co0=0; co0<CHOUT; co0+=batch){
        int cnt=(co0+batch<=CHOUT)?batch:(CHOUT-co0);
        cnt=((cnt+C8_POUT-1)/C8_POUT)*C8_POUT;              // 本批 pad 到 8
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
#ifdef MN_DBG
    int to=2000000;
#else
    int to=20000000;
#endif
    uint32_t rd=0;
    while(rd!=1&&--to>0) rd=POOL_DONE();
    if(to<=0) uart_puts(" [pool TIMEOUT]\n");
#ifdef MN_DBG
    else { uart_puts(" [pool ok polls_left="); print_dec(to); uart_puts("]"); }
#endif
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
    // CHOUT pad 到 C8_POUT(=Tout=8,FC 再强制下限 16):保证偶数个 Tout 组,i8_out_pack 多对循环无落单。
    int CHOUT_PAD=((cnt+C8_POUT-1)/C8_POUT)*C8_POUT; if(CHOUT_PAD<16) CHOUT_PAD=16;
    int TIN_DT=(C8_TIN+C8_TOUT-1)/C8_TOUT;
    int CHOUT_DT=(CHOUT_PAD+C8_TOUT-1)/C8_TOUT;
    int WT_CHIN_DT_TIN=(CHIN+C8_TIN-1)/C8_TIN;
    if(!_fc_wt_hw){   // 打包本批权重(零拷贝时跳过,直传预排段)
        volatile i8 *wt=(volatile i8*)dma_virt(A_WT); unsigned addr=0;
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
        CONVI8_WR(IN_BASE, A_CONV_IN); CONVI8_WR(WT_BASE, (_fc_wt_hw?_fc_wt_hw:A_WT)); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, A_CONV_OUT);
        CONVI8_WR(CHOUT_SPLIT_MINUS1, 0);
        CONVI8_WR(ACT, CI_REG16(relu,shift));
        
        CONVI8_WR(PAD, 0); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, 0x101);
        CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);
        CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*1*1); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*1);
        CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*1*1); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*1);
        CONVI8_WR(LAUNCH, 0x11F); CONVI8_START(CONVI8_SUBFUNC_CONV);
#ifdef MN_DBG
        int to=3000000;
#else
        int to=50000000;
#endif
        uint32_t rd=0;
        while(rd!=1&&--to>0) rd=CONVI8_DONE();
        if(to<=0) uart_puts(" [fc TIMEOUT]\n");
#ifdef MN_DBG
        else { uart_puts(" [fc ok polls_left="); print_dec(to); uart_puts("]"); }
#endif
    }
    dcache_invalidate();
    for(int c=0;c<cnt;c++) out[co0+c] = ci_out_get(A_CONV_OUT,1,1,c,0,0);  // 本批输出
}

// ========================= FC = convint8 1×1 卷积(缓存感知 + CHout 软件拆分)=========================
//   把 FC 看成 CHIN→CHOUT 的 1×1 卷积。若权重超片上缓存,按 CHout 拆成多批,每批一次算子调用。
static void run_fc(const i8 *in, int CHIN, const i8 *W, int CHOUT, i8 *out, int relu, int shift){
    int CHIN_pad=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN;
    int batch = max_chout_batch(CHIN_pad, 1, 1);          // 一批最多算多少 CHout(不超缓存)
    if(_fc_wt_hw){  // 零拷贝:FC 整层一次(权重≤94KB<128KB)
        int CHOUT_pad=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT; if(CHOUT_pad<16)CHOUT_pad=16;
        if(CHOUT_pad*CHIN_pad > WT_CACHE_BYTES){ printf("[ERR] 零拷贝 FC 超缓存\n"); exit(1); }
        batch=CHOUT;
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
        *(volatile i8*)dma_virt(a)=0;
    }
    dcache_flush();
}

int main(void){
    uart_puts("\n==== Hout-split HW bit-exact test (conv2 14x14x16->16) ====\n");
    if(yacc_open()) return 1;
    acc_csr_wr(0, ACC_MODEL_SW, 0);   /* 算子数据通路模式 */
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
    return 0;
}
#else
int main(int argc, char **argv){
    uart_puts("\n==== Aivado MNIST INT8 (convint8 + POOL all-HW) ====\n");
    if(yacc_open()) return 1;   // 必须先开 DMA 池:MI82 加载器要往池里写预排蓝本(dma_virt 需 yacc_dma 就绪)
    if (mnist_blob_load(argc > 1 ? argv[1] : "/opt/mnist_data.bin")) {
        printf("[ERR] 数据蓝本缺失/不配(默认 /opt/mnist_data.bin,可 argv 指定)。\n"
               "      蓝本随虚拟磁盘下发:mkdisk.sh 自动携带 models/mnist_data.bin\n");
        return 1;
    }
#ifdef MN_DBG
    printf("[dbg] dma_phys=0x%lx size=0x%lx\n", yacc_dma_phys, yacc_dma_size); fflush(stdout);
#endif
    acc_csr_wr(0, ACC_MODEL_SW, 0);   /* 算子数据通路模式 */
#ifdef MN_DBG
    printf("[dbg] model_sw=0 written\n"); fflush(stdout);
#endif
    int correct=0;
    int NLOOP = g_NTEST;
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
            // 零拷贝:图已按 conv1 输入布局预排(每图 28*28*8B),从 DMA 池预排段直拷进工作区
            const i8 *img=(const i8*)dma_virt(g_hw_testx + (unsigned)n*28*28*C8_PIN);
            for(unsigned i=0;i<28*28*C8_PIN;i++) *(volatile i8*)dma_virt(A_CONV_IN+i)=img[i];
            _ci_wt_hw=g_hw_wq1;
        } else {
            for(int h=0;h<28;h++) for(int w=0;w<28;w++)
                ci_in_put(A_CONV_IN,28,28,0,h,w, g_TESTX[n*28*28+h*28+w]);
        }
        DBG(" [c1.s]\n"); run_convint8(g_WQ1, 1, MI_C1, 28, 28, g_S1); DBG(" [c1.d]\n");
        _ci_wt_hw=0;
        dcache_flush();
        // 零重排(POOL_TOUT=C8_TOUT):conv 输出布局(Tout=8)== pool 输入布局,pool 直接读 A_CONV_OUT,CPU 不搬!
        DBG(" [p1.s]\n"); run_pool(A_CONV_OUT, MI_C1, 28, 28); DBG(" [p1.d]\n");   // → A_POOL_OUT 14×14×MI_C1
        dcache_invalidate();

        // ---------- conv2: 输入 14×14×16 ----------
        // 零重排:pool 输出布局(Tout=8)== conv 输入布局,conv2 直接读 A_POOL_OUT(CPU 不搬)!
        _ci_in_hw = A_POOL_OUT;
        if(g_hw_mode) _ci_wt_hw=g_hw_wq2;
        DBG(" [c2.s]\n"); run_convint8(g_WQ2, MI_C1, MI_C2, 14, 14, g_S2); DBG(" [c2.d]\n");
        _ci_wt_hw=0; _ci_in_hw=0;
        dcache_flush();
        // 零重排:pool2 直接读 conv2 输出 A_CONV_OUT。
        DBG(" [p2.s]\n"); run_pool(A_CONV_OUT, MI_C2, 14, 14); DBG(" [p2.d]\n");
        dcache_invalidate();

        // ---------- flatten 7*7*16 → 类 LeNet-5 三层 FC(都 convint8 1×1)→ argmax ----------
        // flatten = c*49 + h*7 + w(与训练 torch flatten [C,H,W] 一致)
        for(int c=0;c<MI_C2;c++) for(int h=0;h<7;h++) for(int w=0;w<7;w++)
            p2buf[(c*7+h)*7+w] = pl_get(A_POOL_OUT,7,7,c,h,w);
        int FLAT=7*7*MI_C2;
        if(g_hw_mode) _fc_wt_hw=g_hw_wf1;
        DBG(" [fc1.s]\n"); run_fc(p2buf, FLAT,   g_WF1, MI_FC1, fc1buf, 1, g_SF1); DBG(" [fc1.d]\n"); // 784→120 ReLU
        if(g_hw_mode) _fc_wt_hw=g_hw_wf2;
        DBG(" [fc2.s]\n"); run_fc(fc1buf, MI_FC1,g_WF2, MI_FC2, fc2buf, 1, g_SF2); DBG(" [fc2.d]\n"); // 120→84  ReLU
        if(g_hw_mode) _fc_wt_hw=g_hw_wf3;
        DBG(" [fc3.s]\n"); run_fc(fc2buf, MI_FC2,g_WF3, 10,     fc3buf, 0, g_SF3); DBG(" [fc3.d]\n"); // 84→10
        _fc_wt_hw=0;
        int best=0, bestv=-1000;
        for(int co=0;co<10;co++) if(fc3buf[co]>bestv){bestv=fc3buf[co];best=co;}
        uart_puts("img "); print_dec(n);
        uart_puts(": pred="); print_dec(best);
        uart_puts(" truth="); print_dec(g_TESTY[n]);
        uart_puts(best==g_TESTY[n]?" OK\n":" X\n");
        if(best==g_TESTY[n]) correct++;
    }
    uart_puts("==== MNIST INT8 accuracy: "); print_dec(correct);
    uart_puts("/"); print_dec(NLOOP); uart_puts(" ====\n");
    sim_exit(correct);        // 仿真自收工:tb 检测魔术地址结束,code=正确张数
    return 0;
}
#endif // HOUT_SPLIT_TEST
