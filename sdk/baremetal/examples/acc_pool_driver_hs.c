//-----------------------------------------------------------------
// acc_pool_driver_hs.c —— Pool(INT8 空间池化)算子裸机驱动(握手版)。
//
//   与其它算子对齐:CPU 跑本驱动,经全 SoC 配 Pool 的 CSR(pool 控制窗口)启动算子,
//   全程靠 mailbox 握手:等 tb 填好输入 → 配 CSR + 启动 → 写 DONE 通知 tb 比对。
//   tb(tb_soc_pool.v)负责:backdoor 装 INT8 激活、算 INT8 池化 golden、读回比对。
//   本驱动不装数据/不算 golden。
//
//   Pool 的寄存器经 POOL_WR / POOL_START 访问(窗口号 ACC_WIN_POOL,acc_addr_map.h)。
//   Pool 自带片上 buffer,无外部 SRAM 口;数据通路 INT8,Tout=16,像素 16 字节。
//
//   池化语义(pooling_method):0=min,1=max(默认),2=avg。INT8 signed。
//   配置序列照 Chaos996 RunPool(tasks_driver_maxpool.vh)翻成 C(算 split/tiling 寄存器)。
//-----------------------------------------------------------------
#include "../bm.h"
#include "../irq.h"   // 中断(可选):-DUSE_IRQ 走中断,默认轮询

#ifndef POOL_METHOD
#define POOL_METHOD 1        // 0 min / 1 max / 2 avg
#endif

// ---- 池化几何(小 tile,与 tb_soc_pool 一致;2×2 maxpool, s2 p0)----
// Tout 可编译期覆盖:-DTOUT=8/16/32 跟 RTL 的 +define+TOUT_T{8,16,32} 配套(默认 16)。
//   CHIN 跟 Tout 走(一整组 = Tout 通道),PIXEL/stride 全从 POOL_TOUT 派生,自动跟。
#ifndef TOUT
#define TOUT 16
#endif
#define POOL_TOUT TOUT
#define CHIN   POOL_TOUT
#define HIN    4
#define WIN    4
#define KX     2
#define KY     2
#define SX     2
#define SY     2
#define PX     0
#define PY     0
#define WOUT  ((WIN+2*PX-KX)/SX+1)   // 2
#define HOUT  ((HIN+2*PY-KY)/SY+1)   // 2
#define POOL_1D_DAT_IN_DEP 16        // = POOL_AXI_BURST_LEN

#define PIXEL  (POOL_TOUT*1)         // INT8: Tout*1 字节 = 16 字节/像素

#define DAT_IN_BASE   0x80100000u
#define DAT_OUT_BASE  0x80500000u

#define DAT_IN_SURFACE  (PIXEL*WIN*HIN)
#define DAT_IN_LINE     (PIXEL*WIN)
#define DAT_OUT_SURFACE (PIXEL*WOUT*HOUT)
#define DAT_OUT_LINE    (PIXEL*WOUT)

// 控制窗口:每个算子一个,窗口号 ACC_WIN_POOL 在 acc_addr_map.h;寄存器名见 docs/csr/pool_csr.md。
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
ACC_DONE_FN(POOL_DONE()==1)   /* 中断/轮询共用的 done 判断 */

// ---- RunPool 配置算法(C 版,简单档:K/S/P 小,单宽块、simple 高方向)----
static void run_pool(void){
    int P_left=PX, P_up=PY, P_right=0, P_down=0;
    int overlap_x = KX-SX;
    int overlap_y = KY-SY;
    int max_out_width = (POOL_1D_DAT_IN_DEP-KX)/SX + 1;
    int split_w_num = (WOUT + max_out_width - 1)/max_out_width;
    int first_width_out, first_width_in, middle_width_out, middle_width_in, last_width_out, last_width_in;
    if(split_w_num==1){ first_width_out=WOUT; first_width_in=WIN; }
    else { first_width_out=max_out_width; first_width_in=(first_width_out-1)*SX+KX-P_left; }
    middle_width_out = max_out_width;
    middle_width_in  = max_out_width*SX + overlap_x;
    last_width_out   = first_width_out;
    last_width_in    = first_width_in;
    int first_1D  = first_width_out*KX - P_left;
    int middle_1D = middle_width_out*KX;
    int last_1D   = last_width_out*KX;
    // simple 高方向:每输出行一个 tile
    int split_h_num = HOUT;
    int first_height_in  = KY - P_up;
    int middle_height_in = KY;
    int last_height_in   = HIN - first_height_in + KY - SY - (split_h_num-2)*SY;
    if(last_height_in > middle_height_in) last_height_in = middle_height_in;

    POOL_WR(IN_BASE, DAT_IN_BASE);  POOL_WR(IN_SURFACE_STRIDE, DAT_IN_SURFACE);  POOL_WR(IN_LINE_STRIDE, DAT_IN_LINE);
    POOL_WR(OUT_BASE, DAT_OUT_BASE); POOL_WR(OUT_SURFACE_STRIDE, DAT_OUT_SURFACE); POOL_WR(OUT_LINE_STRIDE, DAT_OUT_LINE);
    POOL_WR(CH_DIV_TOUT, (CHIN+POOL_TOUT-1)/POOL_TOUT);          // ch_in_div_Tout
    POOL_WR(H_OUT, HOUT);
    POOL_WR(KERNEL, ACC_FLD(POOL_KX, KX) | ACC_FLD(POOL_SX, SX));
    POOL_WR(PAD, ACC_FLD(POOL_P_LEFT, P_left) | ACC_FLD(POOL_P_UP, P_up) | ACC_FLD(POOL_P_DOWN, P_down) | ACC_FLD(POOL_P_RIGHT, P_right));
    POOL_WR(WIDTH_IN, ACC_FLD(POOL_FIRST_WIDTH_IN, first_width_in) | ACC_FLD(POOL_MIDDLE_WIDTH_IN, middle_width_in));  POOL_WR(LAST_WIDTH_IN, last_width_in);
    POOL_WR(WIDTH_OUT, ACC_FLD(POOL_FIRST_WIDTH_OUT, first_width_out) | ACC_FLD(POOL_MIDDLE_WIDTH_OUT, middle_width_out)); POOL_WR(LAST_WIDTH_OUT, last_width_out);
    POOL_WR(RD1D, ACC_FLD(POOL_FIRST_1D_RD_NUM, first_1D) | ACC_FLD(POOL_MIDDLE_1D_RD_NUM, middle_1D) | ACC_FLD(POOL_LAST_1D_RD_NUM, last_1D));
    POOL_WR(SPLIT, ACC_FLD(POOL_SPLIT_W_NUM, split_w_num) | ACC_FLD(POOL_SPLIT_H_NUM, split_h_num));
    POOL_WR(HEIGHT_IN, ACC_FLD(POOL_FIRST_HEIGHT_IN, first_height_in) | ACC_FLD(POOL_MIDDLE_HEIGHT_IN, middle_height_in)); POOL_WR(LAST_HEIGHT_IN, last_height_in);
    POOL_WR(OVERLAP, ACC_FLD(POOL_OVERLAP_X, overlap_x) | ACC_FLD(POOL_OVERLAP_Y, overlap_y));
    
    POOL_WR(OUT_BITS, 1);                                    // Tin_factor (INT8)
#if POOL_METHOD==2
    POOL_WR(AVG, (1u<<8)/(KX*KY));                       // One_div_KxKy (avg)
#endif
    POOL_START(POOL_METHOD);                                      // start
    // 等 pool 完成:wait_acc_done() = 默认轮询(读 POOL_DONE()) / -DUSE_IRQ 时 wfi 等中断(op_done_o[4])。
    int ok = wait_acc_done(acc_is_done);
    uart_puts(ok ? "POOL done!\n" : "POOL TIMEOUT\n");
}

// ---- handshake mailboxes(同其它 *_hs 驱动)----
#define HS_INPUT_READY  0x80FFFF00u
#define HS_DONE         0x80FFFF04u
#define HS_MAGIC        0xCAFEF00Du
static inline void     mb_write(uint32_t a, uint32_t v){ *(volatile uint32_t*)a = v; }
static inline uint32_t mb_read (uint32_t a){ return *(volatile uint32_t*)a; }

int main(void){
    uart_puts("\n==== Aivado Pool driver (INT8 spatial pooling, win4) ====\n");
    irq_setup();   // USE_IRQ 时初始化中断;默认轮询时为空操作
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    uart_puts("waiting for tb to load feature...\n");
    mb_write(HS_DONE, 0); dcache_flush();
    while(mb_read(HS_INPUT_READY) != HS_MAGIC) dcache_invalidate();
    uart_puts("input ready (loaded by tb).\n");
    run_pool();
    dcache_flush();
    mb_write(HS_DONE, HS_MAGIC); dcache_flush();
    uart_puts("==== driver done, tb will compare ====\n");
    for(;;){}
    return 0;
}
