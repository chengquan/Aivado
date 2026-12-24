/* ln_csr.h -- ln 的寄存器偏移与字段(由 scripts/gen_csr.py 从 scripts/csr/specs/ln.json 生成,不要手改)。
 *   偏移是相对本算子控制窗口的字节偏移;窗口基址 = ACC_CSR_BASE + ACC_WIN_<算子> * ACC_WIN_SPAN(acc_addr_map.h)。
 *   字段含义见 docs/csr/ln_csr.md。 */
#ifndef LN_CSR_H
#define LN_CSR_H

#define LN_OP_CODE 6      /* ID[7:0]:ln */
#define LN_CSR_VERSION 2  /* ID[15:8] */

/* 访问本算子(先 #include "acc_csr.h";窗口号 ACC_WIN_LN 在 acc_addr_map.h 里)
 *   LN_WR(寄存器名, 值)   写,寄存器名去掉 LN_CSR_ 前缀,例如 LN_WR(FMT, v)
 *   LN_RD(寄存器名)       读
 *   LN_START(子功能)      起跑(写 CTRL)
 *   LN_DONE()             STATUS.done,0 / 1 */
#define LN_WR(reg, v)  acc_csr_wr(ACC_WIN_LN, LN_CSR_##reg, (v))
#define LN_RD(reg)     acc_csr_rd(ACC_WIN_LN, LN_CSR_##reg)
#define LN_START(sf)   acc_csr_start(ACC_WIN_LN, (sf))
#define LN_DONE()      acc_csr_done(ACC_WIN_LN)

/* 固定寄存器 */
#define LN_CSR_CTRL 0x00  /* rw */
#define   LN_START_SHIFT 0
#define   LN_START_MASK  0x00000001u  /* 写 1 起跑(出一拍 start 脉冲),读回 0 */
#define   LN_SUBFUNC_SHIFT 4
#define   LN_SUBFUNC_MASK  0x000000F0u  /* 子功能 */
#define LN_CSR_STATUS 0x04  /* ro */
#define   LN_DONE_SHIFT 0
#define   LN_DONE_MASK  0x00000001u  /* 引擎做完;只有 start 清 */
#define   LN_ERR_SHIFT 1
#define   LN_ERR_MASK  0x00000002u  /* 出错(锁存);只有 start 清 */
#define   LN_BUSY_SHIFT 2
#define   LN_BUSY_MASK  0x00000004u  /* start 置,done 清 */
#define   LN_BERR_SHIFT 3
#define   LN_BERR_MASK  0x00000008u  /* 总线出错:这次 start 以来读 / 写响应出过 SLVERR / DECERR(锁存);只有 start 清 */
#define LN_CSR_ID 0x08  /* ro */
#define   LN_OP_CODE_SHIFT 0
#define   LN_OP_CODE_MASK  0x000000FFu  /* 算子编号 */
#define   LN_VERSION_SHIFT 8
#define   LN_VERSION_MASK  0x0000FF00u  /* 布局版本 */
#define   LN_FMT_SET_SHIFT 16
#define   LN_FMT_SET_MASK  0xFFFF0000u  /* 支持的格式掩码 = ACT|WT|OUT */
#define LN_CSR_CYCLES 0x0C  /* ro */
#define   LN_CYCLES_SHIFT 0
#define   LN_CYCLES_MASK  0xFFFFFFFFu  /* start 之后 busy 期间的时钟数 */
#define LN_CSR_FMT 0x10  /* rw */
#define   LN_ACT_FMT_SHIFT 0
#define   LN_ACT_FMT_MASK  0x0000000Fu  /* 激活格式编号 */
#define   LN_WT_FMT_SHIFT 4
#define   LN_WT_FMT_MASK  0x000000F0u  /* 权重格式编号 */
#define   LN_OUT_FMT_SHIFT 8
#define   LN_OUT_FMT_MASK  0x00000F00u  /* 输出格式编号 */
#define LN_FMT_INT4 0
#define LN_FMT_INT8 1
#define LN_FMT_FP16 2
#define LN_FMT_BF16 3
#define LN_FMT_FP8_E4M3 4
#define LN_FMT_FP8_E5M2 5
#define LN_FMT_FP20 6
#define LN_FMT_MXINT8 7
#define LN_FMT_MXFP8_E4M3 8
#define LN_FMT_MXFP8_E5M2 9
#define LN_FMT_MXFP6_E3M2 10
#define LN_FMT_MXFP6_E2M3 11
#define LN_FMT_MXFP4 12
#define LN_FMT_NVFP4 13

/* 子功能(写 CTRL 时放在 [7:4]) */
#define LN_SUBFUNC_NORM 0  /* 唯一功能;LayerNorm 还是 RMSNorm 由 mode.rms 定 */

/* 分组寄存器 */
#define LN_CSR_GB_BASE 0x40  /* addr 组;γ 的地址(⌈n/16⌉ 拍),β 紧跟在后 */
#define LN_CSR_IN_BASE 0x44  /* addr 组;输入首地址;输入排成 [⌈n/16⌉ 组][m 个 token][16 路] FP16 */
#define LN_CSR_IN_GSTRIDE 0x48  /* addr 组;输入相邻通道组的字节距离(紧排时 = m × 32);m = 1 且它 = 32 时按「通道组连续」成串读 */
#define LN_CSR_OUT_BASE 0x4C  /* addr 组;输出首地址,排法同输入 */
#define LN_CSR_OUT_GSTRIDE 0x50  /* addr 组;输出相邻通道组的字节距离 */
#define LN_CSR_M 0x80  /* shape 组;token 数 */
#define   LN_M_SHIFT 0
#define   LN_M_MASK  0x0000FFFFu
#define LN_CSR_M_VALID 0x84  /* shape 组;前多少个 token 有效;后面的 token 输出写 0 */
#define   LN_M_VALID_SHIFT 0
#define   LN_M_VALID_MASK  0x0000FFFFu
#define LN_CSR_N 0x88  /* shape 组;通道数(元素个数;组数 ⌈n/16⌉ 由硬件算,不足一组的那几路 x / γ / β 要是 0) */
#define   LN_N_SHIFT 0
#define   LN_N_MASK  0x0000FFFFu
#define LN_CSR_INV_N 0x8C  /* shape 组;1 / 有效通道数,FP20(1 位符号 + 6 位指数(偏置 31)+ 13 位尾数),软件算 */
#define   LN_INV_N_SHIFT 0
#define   LN_INV_N_MASK  0x000FFFFFu
#define LN_CSR_NORM 0xC0  /* mode 组;归一化方式 */
#define   LN_RMS_SHIFT 0
#define   LN_RMS_MASK  0x00000001u

#endif /* LN_CSR_H */
