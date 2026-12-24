//-----------------------------------------------------------------
// acc_convint8_driver_hs.c —— INT8×INT8 纯整数卷积 裸机驱动(握手版)。
//
//   与其他 9 个功能对齐:CPU 跑本驱动,经全 SoC 配 ConvInt8 的 CSR(convi8 控制窗口)启动算子,
//   全程靠 mailbox 握手:等 tb 填好输入 → 配 CSR + 启动 → 写 DONE 通知 tb 比对。
//   tb(tb_soc_convint8.v)负责:backdoor 装激活/权重、算 INT8 卷积 golden(INT8×INT8→INT32
//   →requantize 算术右移+饱和+ReLU)、读回紧密 16-INT8 输出比对。本驱动不装数据/不算 golden。
//
//   ConvInt8 的寄存器经 CONVI8_WR / CONVI8_START 访问(窗口号 ACC_WIN_CONVI8,acc_addr_map.h)。
//   CSR 序列、数据布局、start 位都与自包含 tb_convint8.v 一致。
//-----------------------------------------------------------------
#include "../bm.h"
// 算子 done 中断(可选):编译时 -DUSE_IRQ 走中断,否则默认轮询。
//   wait_acc_done()/irq_setup() 由 irq.h 提供,默认版就是 while(!CONVI8_DONE()) 轮询。
#include "../irq.h"

// CI8_RES_MODE=1 编译 → conv + INT8 残差加(convint8_res);=0 → plain conv。
#ifndef CI8_RES_MODE
#define CI8_RES_MODE 0
#endif

// 阵列并行度 TOUT 可经编译期 -DTOUT=16 切到 global-16 档(与 tb +define+TOUT_T16 协同)。
//   不传 -DTOUT 时默认 8。CHOUT 必须 = 2*TOUT,保持 i8_out_pack
//   的「2 通道组配对」(CHout_div_Tout==2):Tout=8→CHOUT16, Tout=16→CHOUT32。
#ifndef TOUT
#define TOUT  8
#endif
// TIN 默认 16,可经 -DTIN=32 覆盖(与 tb +define+TIN_T32 / RTL base_Tin 同配)。
//   阵列约束 Tout<=Tin:-DTOUT=32 必须配 -DTIN=32。
#ifndef TIN
#define TIN   16
#endif
#define TIN_DIV_TOUT  ((TIN+TOUT-1)/TOUT)   // Tin/Tout 比值(攒笔);Tin==Tout 时退化为 1

// 与 tb_convint8.v / tb_soc_convint8.v 的完整配置一致
#define CHIN   16
#define CHOUT  (2*TOUT)   // 两通道组紧密打包 -> Tout=8→16, Tout=16→32
#define WIN    4
#define HIN    4
#define KX     2
#define KY     2
#define SX     1
#define SY     1
#define PX     0
#define PY     0
#define WOUT  ((WIN-KX)/SX+1)   // 3
#define HOUT  ((HIN-KY)/SY+1)   // 3

#define CHIN_DIV_TOUT   ((CHIN+TOUT-1)/TOUT)    // 2
#define CHOUT_DIV_TOUT  ((CHOUT+TOUT-1)/TOUT)   // 2
#define WT_CHIN_DIV_TIN ((CHIN+TIN-1)/TIN)      // 1
#define CHOUT_PAD     (CHOUT_DIV_TOUT*TOUT)     // 16
#define CHIN_PAD_TIN  (WT_CHIN_DIV_TIN*TIN)     // 16

// 像素槽 = TOUT 字节(紧密:每槽 TOUT 个 INT8 全有效,对外 AXI 宽 8*TOUT)。
//   输出经 i8_out_pack 直通,也是每槽 TOUT 个。
//   与 tb_convint8.v / tb_soc_convint8.v 的 CI_PIX=TOUT 一致。
#define PIXEL_IN   (TOUT)
#define PIXEL_OUT  (TOUT)

#define DAT_IN_BASE   0x80100000u
#define WT_BASE       0x80300000u
#define RES_BASE      0x80400000u
#define DAT_OUT_BASE  0x80500000u

#define DAT_IN_SURFACE_STRIDE  (PIXEL_IN*WIN*HIN)
#define DAT_IN_LINE_STRIDE     (PIXEL_IN*WIN)
#define DAT_OUT_SURFACE_STRIDE (PIXEL_OUT*WOUT*HOUT)
#define DAT_OUT_LINE_STRIDE    (PIXEL_OUT*WOUT)

// 权重位宽 = 8(真 INT8);size(bits) = Kx*Ky*CHout_pad*CHin_pad_tin*8
#define WT_DW 8
#define WT_SIZE_IN_BITS (KX*KY*CHOUT_PAD*CHIN_PAD_TIN*WT_DW)

// 控制窗口:每个算子一个,窗口号 ACC_WIN_CONVI8 在 acc_addr_map.h;寄存器名见 docs/csr/convi8_csr.md。
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
ACC_DONE_FN(CONVI8_DONE()==1)   /* 中断/轮询共用的 done 判断 */

static void run_convint8(void){
    uint32_t rdata=0;
    // CSR 序列 = tb_convint8.v 第 169~200 行(plain conv,无 ResAdd/BN)
    CONVI8_WR(CHIN, CHIN_PAD_TIN);          // CHin
    CONVI8_WR(WIN, WIN);
    CONVI8_WR(HIN, HIN);
    CONVI8_WR(WOUT, WOUT);
    CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD);            // CHout
    CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);            // effect_pixel
    CONVI8_WR(IN_BASE, DAT_IN_BASE);
    CONVI8_WR(WT_BASE, WT_BASE);
    CONVI8_WR(WT_SIZE_BITS, WT_SIZE_IN_BITS);
    CONVI8_WR(OUT_BASE, DAT_OUT_BASE);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0);
    CONVI8_WR(ACT, 0);                    // {ew_mode=0, relu_en=0} —— CONV_REG_16[0]=Conv_relu
#ifdef WT_RAD_ON
    // 抗辐射模式:权重走内嵌 SECDED 解码。该控制位在硬件里是 TMR 寄存器,
    // 单粒子翻转不会静默关掉保护。复位默认 0(地面模式,直通零代价)。
    CONVI8_WR(RAD, 1);
#endif
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, PY) | ACC_FLD(CONVI8_PX, PX));
    CONVI8_WR(STRIDE, ACC_FLD(CONVI8_SX, SX) | ACC_FLD(CONVI8_SY, SY));
    CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, KX) | ACC_FLD(CONVI8_KY, KY));
    CONVI8_WR(REUSE, 0);                    // {dat_reuse=0, wt_reuse=0}
    CONVI8_WR(BN_BASE, 0);                    // BN_base
    CONVI8_WR(RESADD_BASE, CI8_RES_MODE ? RES_BASE : 0);   // ResAdd_base(plain=0)
    CONVI8_WR(POST_RELU, 0);                    // CONV_REG_28[0]=ResAdd_relu(0)
    CONVI8_WR(IN_SURFACE_STRIDE, DAT_IN_SURFACE_STRIDE);
    CONVI8_WR(IN_LINE_STRIDE, DAT_IN_LINE_STRIDE);
    CONVI8_WR(OUT_SURFACE_STRIDE, DAT_OUT_SURFACE_STRIDE);
    CONVI8_WR(OUT_LINE_STRIDE, DAT_OUT_LINE_STRIDE);
    // start bits:conv_res=0x51F(带 ResAdd[10]) / plain=0x11F
    CONVI8_WR(LAUNCH, CI8_RES_MODE ? 0x51F : 0x11F); CONVI8_START(CONVI8_SUBFUNC_CONV);
    // 等算子完成:wait_acc_done() = 默认轮询(读 CONVI8_DONE() 直到 1)/ -DUSE_IRQ 时 wfi 等中断。
    //   两条路都看同一个 done(convi8 窗口的 STATUS.done,与硬件中断同源),结果一致。
    int ok = wait_acc_done(acc_is_done);
    (void)rdata;
    uart_puts(ok?"CONVINT8 done!\n":"CONVINT8 TIMEOUT\n");
}

// ---- handshake mailboxes(与 tb_soc_convint8.v 一致)----
#define HS_INPUT_READY  0x80FFFF00u
#define HS_DONE         0x80FFFF04u
#define HS_MAGIC        0xCAFEF00Du
static inline void     mb_write(uint32_t a, uint32_t v){ *(volatile uint32_t*)a = v; }
static inline uint32_t mb_read (uint32_t a){ return *(volatile uint32_t*)a; }

int main(void){
    uart_puts("\n==== Aivado ConvInt8 driver (tb golden) ====\n");
    irq_setup();   // USE_IRQ 时初始化中断(使能加速器中断源+开CPU MEIE);默认轮询时为空操作
    // model_sw=0(算子数据通路);model_sw 寄存器在 CSR 窗口内偏移 ACC_MODEL_SW,与窗口无关(全局)
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    uart_puts("waiting for tb to load INT8 feature + weights...\n");
    mb_write(HS_DONE, 0); dcache_flush();
    while(mb_read(HS_INPUT_READY) != HS_MAGIC) dcache_invalidate();
    uart_puts("input ready (loaded by tb).\n");
    run_convint8();
    dcache_flush();
    mb_write(HS_DONE, HS_MAGIC); dcache_flush();
    uart_puts("==== driver done, tb will compare ====\n");
    for(;;){}
    return 0;
}
