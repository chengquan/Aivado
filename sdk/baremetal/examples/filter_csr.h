/* filter_csr.h -- filter 的寄存器偏移与字段(由 scripts/gen_csr.py 从 scripts/csr/specs/filter.json 生成,不要手改)。
 *   偏移是相对本算子控制窗口的字节偏移;窗口基址 = ACC_CSR_BASE + ACC_WIN_<算子> * ACC_WIN_SPAN(acc_addr_map.h)。
 *   字段含义见 docs/csr/filter_csr.md。 */
#ifndef FILTER_CSR_H
#define FILTER_CSR_H

#define FILTER_OP_CODE 4      /* ID[7:0]:filter */
#define FILTER_CSR_VERSION 2  /* ID[15:8] */

/* 访问本算子(先 #include "acc_csr.h";窗口号 ACC_WIN_FILTER 在 acc_addr_map.h 里)
 *   FILTER_WR(寄存器名, 值)   写,寄存器名去掉 FILTER_CSR_ 前缀,例如 FILTER_WR(FMT, v)
 *   FILTER_RD(寄存器名)       读
 *   FILTER_START(子功能)      起跑(写 CTRL)
 *   FILTER_DONE()             STATUS.done,0 / 1 */
#define FILTER_WR(reg, v)  acc_csr_wr(ACC_WIN_FILTER, FILTER_CSR_##reg, (v))
#define FILTER_RD(reg)     acc_csr_rd(ACC_WIN_FILTER, FILTER_CSR_##reg)
#define FILTER_START(sf)   acc_csr_start(ACC_WIN_FILTER, (sf))
#define FILTER_DONE()      acc_csr_done(ACC_WIN_FILTER)

/* 固定寄存器 */
#define FILTER_CSR_CTRL 0x00  /* rw */
#define   FILTER_START_SHIFT 0
#define   FILTER_START_MASK  0x00000001u  /* 写 1 起跑(出一拍 start 脉冲),读回 0 */
#define   FILTER_SUBFUNC_SHIFT 4
#define   FILTER_SUBFUNC_MASK  0x000000F0u  /* 子功能 */
#define FILTER_CSR_STATUS 0x04  /* ro */
#define   FILTER_DONE_SHIFT 0
#define   FILTER_DONE_MASK  0x00000001u  /* 引擎做完;只有 start 清 */
#define   FILTER_ERR_SHIFT 1
#define   FILTER_ERR_MASK  0x00000002u  /* 出错(锁存);只有 start 清 */
#define   FILTER_BUSY_SHIFT 2
#define   FILTER_BUSY_MASK  0x00000004u  /* start 置,done 清 */
#define   FILTER_BERR_SHIFT 3
#define   FILTER_BERR_MASK  0x00000008u  /* 总线出错:这次 start 以来读 / 写响应出过 SLVERR / DECERR(锁存);只有 start 清 */
#define FILTER_CSR_ID 0x08  /* ro */
#define   FILTER_OP_CODE_SHIFT 0
#define   FILTER_OP_CODE_MASK  0x000000FFu  /* 算子编号 */
#define   FILTER_VERSION_SHIFT 8
#define   FILTER_VERSION_MASK  0x0000FF00u  /* 布局版本 */
#define   FILTER_FMT_SET_SHIFT 16
#define   FILTER_FMT_SET_MASK  0xFFFF0000u  /* 支持的格式掩码 = ACT|WT|OUT */
#define FILTER_CSR_CYCLES 0x0C  /* ro */
#define   FILTER_CYCLES_SHIFT 0
#define   FILTER_CYCLES_MASK  0xFFFFFFFFu  /* start 之后 busy 期间的时钟数 */
#define FILTER_CSR_FMT 0x10  /* rw */
#define   FILTER_ACT_FMT_SHIFT 0
#define   FILTER_ACT_FMT_MASK  0x0000000Fu  /* 激活格式编号 */
#define   FILTER_WT_FMT_SHIFT 4
#define   FILTER_WT_FMT_MASK  0x000000F0u  /* 权重格式编号 */
#define   FILTER_OUT_FMT_SHIFT 8
#define   FILTER_OUT_FMT_MASK  0x00000F00u  /* 输出格式编号 */
#define FILTER_FMT_INT4 0
#define FILTER_FMT_INT8 1
#define FILTER_FMT_FP16 2
#define FILTER_FMT_BF16 3
#define FILTER_FMT_FP8_E4M3 4
#define FILTER_FMT_FP8_E5M2 5
#define FILTER_FMT_FP20 6
#define FILTER_FMT_MXINT8 7
#define FILTER_FMT_MXFP8_E4M3 8
#define FILTER_FMT_MXFP8_E5M2 9
#define FILTER_FMT_MXFP6_E3M2 10
#define FILTER_FMT_MXFP6_E2M3 11
#define FILTER_FMT_MXFP4 12
#define FILTER_FMT_NVFP4 13

/* 子功能(写 CTRL 时放在 [7:4]) */
#define FILTER_SUBFUNC_S0 0  /* 装抽头 */
#define FILTER_SUBFUNC_S1 1  /* 滤一片 */
#define FILTER_SUBFUNC_S2 2  /* 峰值检测 */

/* 分组寄存器 */
#define FILTER_CSR_TAPS_BASE 0x40  /* addr 组;抽头首地址(每组 21 个,补齐到整拍) */
#define FILTER_CSR_IN_BASE 0x44  /* addr 组;这一片输入的首地址 */
#define FILTER_CSR_OUT_BASE 0x48  /* addr 组;这一片输出的首地址 */
#define FILTER_CSR_HITS_BASE 0x4C  /* addr 组;峰值检测命中位置的写出地址 */
#define FILTER_CSR_IN_LEN 0x80  /* shape 组;这一片的输入样本数 */
#define FILTER_CSR_OUT_LEN 0x84  /* shape 组;这一片的输出样本数 */
#define FILTER_CSR_PAD_LEFT 0x88  /* shape 组;首片左边的补零数(只在首片用) */
#define   FILTER_PAD_LEFT_SHIFT 0
#define   FILTER_PAD_LEFT_MASK  0x000000FFu
#define FILTER_CSR_TAP_GROUPS 0x8C  /* shape 组;抽头组数(每组 21 个);抽头一共读 tap_groups × ⌈21/16⌉ 拍,由硬件算 */
#define   FILTER_TAP_GROUPS_SHIFT 0
#define   FILTER_TAP_GROUPS_MASK  0x000000FFu
#define FILTER_CSR_THRESHOLD 0xC0  /* mode 组;峰值检测的门限系数 */
#define   FILTER_THRESHOLD_SHIFT 0
#define   FILTER_THRESHOLD_MASK  0x000FFFFFu
#define FILTER_CSR_SLICE 0xC4  /* mode 组;这一片在整段信号里的位置 */
#define   FILTER_SLICE_POS_SHIFT 0
#define   FILTER_SLICE_POS_MASK  0x00000003u
#define   FILTER_VALID_START_SHIFT 2
#define   FILTER_VALID_START_MASK  0x0000007Cu

#endif /* FILTER_CSR_H */
