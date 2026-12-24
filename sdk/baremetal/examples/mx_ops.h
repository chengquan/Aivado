//-----------------------------------------------------------------
// mx_ops.h -- MX 矩阵 × 向量算子(MX_acc,加速器窗口 4,需要带 ACC_MX_OP 的 bit)的驱动。
//   y[n] = Σ_k W[n,k]·x[k]:x 是 DRAM 里的 FP16(算子载入时量化成 MXINT8),W 是 MXFP4 / MXINT8 权重流
//   (编进 NVFP4 的 bit 还可以是 NVFP4,用 mxv_run_fmt),y 写回 FP16。寄存器表见 docs/csr/mx_csr.md,
//   权重流布局见 models/mx/mx_gemv_ref.py。
//   调用方负责 cache:启动前 cache_wb(把 CPU 写的激活推到 DRAM),返回后再 cache_wb(丢掉输出区的旧行)。
//-----------------------------------------------------------------
#ifndef MX_OPS_H
#define MX_OPS_H
#include "../bm.h"

#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"        // MX_WR / MX_RD / MX_START,寄存器表见 docs/csr/mx_csr.md
#define MX_FMT_FP4    0                          // mxv_run 的 fmt 参数:权重 MXFP4
#define MX_FMT_INT8   1                          //                     权重 MXINT8
#ifndef MX_TO_POLL
#define MX_TO_POLL    20000000                   // 轮询次数上限
#endif

// 一拍权重流有几拍(一行)
static inline unsigned mx_row_beats(unsigned K, int fmt) { return (K + 1023) / 1024 + (fmt ? K / 32 : K / 64); }

// 返回 0 = 完成;1 = 超时;2 = 配置错误(格式错,或起跑检查没过);3 = 引擎内部一致性错(int_err)
//   ag / at:激活相邻两组(16 个通道)/ 两个 token 的字节距离;og / ot:输出的。单 token 连续时 ag = og = 32。
static int mxv_run(uint32_t act, uint32_t wt, uint32_t out, unsigned K, unsigned N, int fmt, unsigned NT,
                   uint32_t ag, uint32_t at, uint32_t og, uint32_t ot)
{
    MX_WR(ACT_BASE, act);  MX_WR(WT_BASE, wt);  MX_WR(OUT_BASE, out);
    MX_WR(K, K);           MX_WR(N, N);         MX_WR(NT, NT);
    MX_WR(FMT, ACC_FMT_WORD(MX_FMT_FP16, fmt ? MX_FMT_MXINT8 : MX_FMT_MXFP4, MX_FMT_FP16));
    MX_WR(ACT_GSTRIDE, ag); MX_WR(ACT_TSTRIDE, at); MX_WR(OUT_GSTRIDE, og); MX_WR(OUT_TSTRIDE, ot);
    MX_START(MX_SUBFUNC_GEMV);
    uint32_t st = 0;
    int to = MX_TO_POLL;
    while (--to > 0) {
        st = MX_RD(STATUS);
        if ((st & ACC_ST_DONE) || (st & (ACC_ST_ERR | ACC_ST_BUSY)) == ACC_ST_ERR) break;
    }
    if (MX_RD(ENGINE_ERR) & MX_INT_ERR_MASK) return 3;
    if (st & ACC_ST_ERR) return 2;
    if (!(st & ACC_ST_DONE)) return 1;
    return 0;
}
// 单 token、激活和输出都连续
static inline int mxv(uint32_t act, uint32_t wt, uint32_t out, unsigned K, unsigned N, int fmt)
{
    return mxv_run(act, wt, out, K, N, fmt, 1, 32, K * 2, 32, N * 2);
}
// 任一权重格式:wt_fmt 是 FMT 寄存器的编号(MX_FMT_MXINT8 / MX_FMT_MXFP4 / MX_FMT_NVFP4,mx_csr.h);
//   NVFP4 另写张量缩放 out_scale(FP32 位型,其余格式不写它)。bit 里没编进这种格式时起跑检查不过,返回 2。
//   返回值、ag / at / og / ot 同 mxv_run。
static int mxv_run_fmt(uint32_t act, uint32_t wt, uint32_t out, unsigned K, unsigned N, int wt_fmt, uint32_t out_scale,
                       unsigned NT, uint32_t ag, uint32_t at, uint32_t og, uint32_t ot)
{
    MX_WR(ACT_BASE, act);  MX_WR(WT_BASE, wt);  MX_WR(OUT_BASE, out);
    MX_WR(K, K);           MX_WR(N, N);         MX_WR(NT, NT);
    MX_WR(FMT, ACC_FMT_WORD(MX_FMT_FP16, wt_fmt, MX_FMT_FP16));
    if (wt_fmt == MX_FMT_NVFP4) MX_WR(OUT_SCALE, out_scale);
    MX_WR(ACT_GSTRIDE, ag); MX_WR(ACT_TSTRIDE, at); MX_WR(OUT_GSTRIDE, og); MX_WR(OUT_TSTRIDE, ot);
    MX_START(MX_SUBFUNC_GEMV);
    uint32_t st = 0;
    int to = MX_TO_POLL;
    while (--to > 0) {
        st = MX_RD(STATUS);
        if ((st & ACC_ST_DONE) || (st & (ACC_ST_ERR | ACC_ST_BUSY)) == ACC_ST_ERR) break;
    }
    if (MX_RD(ENGINE_ERR) & MX_INT_ERR_MASK) return 3;
    if (st & ACC_ST_ERR) return 2;
    if (!(st & ACC_ST_DONE)) return 1;
    return 0;
}
// 一行权重流的拍数(任一格式):缩放拍(OCP MX 每拍 1024 个元素,NVFP4 每拍 512 个)+ 数据拍(MXFP6 每 128 个元素 3 拍)
static inline unsigned mx_row_beats_fmt(unsigned K, int wt_fmt)
{
    if (wt_fmt == MX_FMT_NVFP4)      return (K + 511) / 512 + K / 64;
    if (wt_fmt == MX_FMT_MXFP6_E2M3) return (K + 1023) / 1024 + 3 * K / 128;
    return mx_row_beats(K, wt_fmt == MX_FMT_MXINT8);
}
static inline uint32_t mx_last_cycles(void) { return MX_RD(CYCLES); }
static inline uint32_t mx_id(void)          { return MX_RD(ID); }   // 窗口里是 MX 时 [7:0] = MX_OP_CODE
#endif
