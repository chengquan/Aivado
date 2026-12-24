/* softmax_csr.h -- softmax 的寄存器偏移与字段(由 scripts/gen_csr.py 从 scripts/csr/specs/softmax.json 生成,不要手改)。
 *   偏移是相对本算子控制窗口的字节偏移;窗口基址 = ACC_CSR_BASE + ACC_WIN_<算子> * ACC_WIN_SPAN(acc_addr_map.h)。
 *   字段含义见 docs/csr/softmax_csr.md。 */
#ifndef SOFTMAX_CSR_H
#define SOFTMAX_CSR_H

#define SOFTMAX_OP_CODE 5      /* ID[7:0]:softmax */
#define SOFTMAX_CSR_VERSION 2  /* ID[15:8] */

/* 访问本算子(先 #include "acc_csr.h";窗口号 ACC_WIN_SOFTMAX 在 acc_addr_map.h 里)
 *   SOFTMAX_WR(寄存器名, 值)   写,寄存器名去掉 SOFTMAX_CSR_ 前缀,例如 SOFTMAX_WR(FMT, v)
 *   SOFTMAX_RD(寄存器名)       读
 *   SOFTMAX_START(子功能)      起跑(写 CTRL)
 *   SOFTMAX_DONE()             STATUS.done,0 / 1 */
#define SOFTMAX_WR(reg, v)  acc_csr_wr(ACC_WIN_SOFTMAX, SOFTMAX_CSR_##reg, (v))
#define SOFTMAX_RD(reg)     acc_csr_rd(ACC_WIN_SOFTMAX, SOFTMAX_CSR_##reg)
#define SOFTMAX_START(sf)   acc_csr_start(ACC_WIN_SOFTMAX, (sf))
#define SOFTMAX_DONE()      acc_csr_done(ACC_WIN_SOFTMAX)

/* 固定寄存器 */
#define SOFTMAX_CSR_CTRL 0x00  /* rw */
#define   SOFTMAX_START_SHIFT 0
#define   SOFTMAX_START_MASK  0x00000001u  /* 写 1 起跑(出一拍 start 脉冲),读回 0 */
#define   SOFTMAX_SUBFUNC_SHIFT 4
#define   SOFTMAX_SUBFUNC_MASK  0x000000F0u  /* 子功能 */
#define SOFTMAX_CSR_STATUS 0x04  /* ro */
#define   SOFTMAX_DONE_SHIFT 0
#define   SOFTMAX_DONE_MASK  0x00000001u  /* 引擎做完;只有 start 清 */
#define   SOFTMAX_ERR_SHIFT 1
#define   SOFTMAX_ERR_MASK  0x00000002u  /* 出错(锁存);只有 start 清 */
#define   SOFTMAX_BUSY_SHIFT 2
#define   SOFTMAX_BUSY_MASK  0x00000004u  /* start 置,done 清 */
#define   SOFTMAX_BERR_SHIFT 3
#define   SOFTMAX_BERR_MASK  0x00000008u  /* 总线出错:这次 start 以来读 / 写响应出过 SLVERR / DECERR(锁存);只有 start 清 */
#define SOFTMAX_CSR_ID 0x08  /* ro */
#define   SOFTMAX_OP_CODE_SHIFT 0
#define   SOFTMAX_OP_CODE_MASK  0x000000FFu  /* 算子编号 */
#define   SOFTMAX_VERSION_SHIFT 8
#define   SOFTMAX_VERSION_MASK  0x0000FF00u  /* 布局版本 */
#define   SOFTMAX_FMT_SET_SHIFT 16
#define   SOFTMAX_FMT_SET_MASK  0xFFFF0000u  /* 支持的格式掩码 = ACT|WT|OUT */
#define SOFTMAX_CSR_CYCLES 0x0C  /* ro */
#define   SOFTMAX_CYCLES_SHIFT 0
#define   SOFTMAX_CYCLES_MASK  0xFFFFFFFFu  /* start 之后 busy 期间的时钟数 */
#define SOFTMAX_CSR_FMT 0x10  /* rw */
#define   SOFTMAX_ACT_FMT_SHIFT 0
#define   SOFTMAX_ACT_FMT_MASK  0x0000000Fu  /* 激活格式编号 */
#define   SOFTMAX_WT_FMT_SHIFT 4
#define   SOFTMAX_WT_FMT_MASK  0x000000F0u  /* 权重格式编号 */
#define   SOFTMAX_OUT_FMT_SHIFT 8
#define   SOFTMAX_OUT_FMT_MASK  0x00000F00u  /* 输出格式编号 */
#define SOFTMAX_FMT_INT4 0
#define SOFTMAX_FMT_INT8 1
#define SOFTMAX_FMT_FP16 2
#define SOFTMAX_FMT_BF16 3
#define SOFTMAX_FMT_FP8_E4M3 4
#define SOFTMAX_FMT_FP8_E5M2 5
#define SOFTMAX_FMT_FP20 6
#define SOFTMAX_FMT_MXINT8 7
#define SOFTMAX_FMT_MXFP8_E4M3 8
#define SOFTMAX_FMT_MXFP8_E5M2 9
#define SOFTMAX_FMT_MXFP6_E3M2 10
#define SOFTMAX_FMT_MXFP6_E2M3 11
#define SOFTMAX_FMT_MXFP4 12
#define SOFTMAX_FMT_NVFP4 13

/* 子功能(写 CTRL 时放在 [7:4]) */
#define SOFTMAX_SUBFUNC_SOFTMAX 0  /* 唯一功能 */

/* 状态组(只读) */
#define SOFTMAX_CSR_ARGMAX 0x14  /* 最后一行的 argmax(做完才稳定) */
#define   SOFTMAX_ARGMAX_IDX_SHIFT 0
#define   SOFTMAX_ARGMAX_IDX_MASK  0x0000FFFFu
#define   SOFTMAX_ARGMAX_VAL_SHIFT 16
#define   SOFTMAX_ARGMAX_VAL_MASK  0xFFFF0000u

/* 分组寄存器 */
#define SOFTMAX_CSR_IN_BASE 0x40  /* addr 组;输入首地址;一个 head 排成 [⌈n/16⌉ 组][m 行][16 路] FP16 */
#define SOFTMAX_CSR_IN_GSTRIDE 0x44  /* addr 组;输入相邻通道组的字节距离(紧排时 = m × 32) */
#define SOFTMAX_CSR_OUT_BASE 0x48  /* addr 组;输出首地址,排法同输入 */
#define SOFTMAX_CSR_OUT_GSTRIDE 0x4C  /* addr 组;输出相邻通道组的字节距离 */
#define SOFTMAX_CSR_HSTRIDE 0x50  /* addr 组;相邻 head 的字节距离,输入输出共用(输出不能换排法) */
#define SOFTMAX_CSR_M 0x80  /* shape 组;每个 head 的行数(注意力里是 query 数) */
#define   SOFTMAX_M_SHIFT 0
#define   SOFTMAX_M_MASK  0x0000FFFFu
#define SOFTMAX_CSR_N 0x84  /* shape 组;一行的长度(注意力里是 key 数);通道组数 ⌈n/16⌉ 由硬件算,超出 n 的那几路按最负值处理 */
#define   SOFTMAX_N_SHIFT 0
#define   SOFTMAX_N_MASK  0x0000FFFFu
#define SOFTMAX_CSR_HEADS 0x88  /* shape 组;head 数 */
#define   SOFTMAX_HEADS_SHIFT 0
#define   SOFTMAX_HEADS_MASK  0x0000FFFFu
#define SOFTMAX_CSR_MASK_OFFSET 0x8C  /* shape 组;掩码时第 r 行保留前 mask_offset + r + 1 个 */
#define   SOFTMAX_MASK_OFFSET_SHIFT 0
#define   SOFTMAX_MASK_OFFSET_MASK  0x0000FFFFu
#define SOFTMAX_CSR_MASK 0xC0  /* mode 组;掩码 */
#define   SOFTMAX_MASK_EN_SHIFT 0
#define   SOFTMAX_MASK_EN_MASK  0x00000001u

#endif /* SOFTMAX_CSR_H */
