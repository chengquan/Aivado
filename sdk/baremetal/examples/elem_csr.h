/* elem_csr.h -- elem 的寄存器偏移与字段(由 scripts/gen_csr.py 从 scripts/csr/specs/elem.json 生成,不要手改)。
 *   偏移是相对本算子控制窗口的字节偏移;窗口基址 = ACC_CSR_BASE + ACC_WIN_<算子> * ACC_WIN_SPAN(acc_addr_map.h)。
 *   字段含义见 docs/csr/elem_csr.md。 */
#ifndef ELEM_CSR_H
#define ELEM_CSR_H

#define ELEM_OP_CODE 3      /* ID[7:0]:elem */
#define ELEM_CSR_VERSION 2  /* ID[15:8] */

/* 访问本算子(先 #include "acc_csr.h";窗口号 ACC_WIN_ELEM 在 acc_addr_map.h 里)
 *   ELEM_WR(寄存器名, 值)   写,寄存器名去掉 ELEM_CSR_ 前缀,例如 ELEM_WR(FMT, v)
 *   ELEM_RD(寄存器名)       读
 *   ELEM_START(子功能)      起跑(写 CTRL)
 *   ELEM_DONE()             STATUS.done,0 / 1 */
#define ELEM_WR(reg, v)  acc_csr_wr(ACC_WIN_ELEM, ELEM_CSR_##reg, (v))
#define ELEM_RD(reg)     acc_csr_rd(ACC_WIN_ELEM, ELEM_CSR_##reg)
#define ELEM_START(sf)   acc_csr_start(ACC_WIN_ELEM, (sf))
#define ELEM_DONE()      acc_csr_done(ACC_WIN_ELEM)

/* 固定寄存器 */
#define ELEM_CSR_CTRL 0x00  /* rw */
#define   ELEM_START_SHIFT 0
#define   ELEM_START_MASK  0x00000001u  /* 写 1 起跑(出一拍 start 脉冲),读回 0 */
#define   ELEM_SUBFUNC_SHIFT 4
#define   ELEM_SUBFUNC_MASK  0x000000F0u  /* 子功能 */
#define ELEM_CSR_STATUS 0x04  /* ro */
#define   ELEM_DONE_SHIFT 0
#define   ELEM_DONE_MASK  0x00000001u  /* 引擎做完;只有 start 清 */
#define   ELEM_ERR_SHIFT 1
#define   ELEM_ERR_MASK  0x00000002u  /* 出错(锁存);只有 start 清 */
#define   ELEM_BUSY_SHIFT 2
#define   ELEM_BUSY_MASK  0x00000004u  /* start 置,done 清 */
#define   ELEM_BERR_SHIFT 3
#define   ELEM_BERR_MASK  0x00000008u  /* 总线出错:这次 start 以来读 / 写响应出过 SLVERR / DECERR(锁存);只有 start 清 */
#define ELEM_CSR_ID 0x08  /* ro */
#define   ELEM_OP_CODE_SHIFT 0
#define   ELEM_OP_CODE_MASK  0x000000FFu  /* 算子编号 */
#define   ELEM_VERSION_SHIFT 8
#define   ELEM_VERSION_MASK  0x0000FF00u  /* 布局版本 */
#define   ELEM_FMT_SET_SHIFT 16
#define   ELEM_FMT_SET_MASK  0xFFFF0000u  /* 支持的格式掩码 = ACT|WT|OUT */
#define ELEM_CSR_CYCLES 0x0C  /* ro */
#define   ELEM_CYCLES_SHIFT 0
#define   ELEM_CYCLES_MASK  0xFFFFFFFFu  /* start 之后 busy 期间的时钟数 */
#define ELEM_CSR_FMT 0x10  /* rw */
#define   ELEM_ACT_FMT_SHIFT 0
#define   ELEM_ACT_FMT_MASK  0x0000000Fu  /* 激活格式编号 */
#define   ELEM_WT_FMT_SHIFT 4
#define   ELEM_WT_FMT_MASK  0x000000F0u  /* 权重格式编号 */
#define   ELEM_OUT_FMT_SHIFT 8
#define   ELEM_OUT_FMT_MASK  0x00000F00u  /* 输出格式编号 */
#define ELEM_FMT_INT4 0
#define ELEM_FMT_INT8 1
#define ELEM_FMT_FP16 2
#define ELEM_FMT_BF16 3
#define ELEM_FMT_FP8_E4M3 4
#define ELEM_FMT_FP8_E5M2 5
#define ELEM_FMT_FP20 6
#define ELEM_FMT_MXINT8 7
#define ELEM_FMT_MXFP8_E4M3 8
#define ELEM_FMT_MXFP8_E5M2 9
#define ELEM_FMT_MXFP6_E3M2 10
#define ELEM_FMT_MXFP6_E2M3 11
#define ELEM_FMT_MXFP4 12
#define ELEM_FMT_NVFP4 13

/* 子功能(写 CTRL 时放在 [7:4]) */
#define ELEM_SUBFUNC_ADD 0  /* A + B */
#define ELEM_SUBFUNC_SUB 1  /* A - B */
#define ELEM_SUBFUNC_MUL 2  /* A x B */
#define ELEM_SUBFUNC_ACT_MUL 3  /* lut(A) x B(查表 = SiLU);定义 ELEM_GELU 时表换成 GELU 且输出只是 lut(A) */
#define ELEM_SUBFUNC_ADALN 4  /* A x (1 + s) + t(ELEM_VLA) */
#define ELEM_SUBFUNC_GATE_RES 5  /* A + B x s(ELEM_VLA) */
#define ELEM_SUBFUNC_RELU 6  /* ReLU(A)(ELEM_VLA) */
#define ELEM_SUBFUNC_SCALE1P 7  /* A x (1 + B)(ELEM_VLA) */

/* 分组寄存器 */
#define ELEM_CSR_A_BASE 0x40  /* addr 组;A 的首地址;A、B、输出都排成 [⌈n/16⌉ 组][rows 行][t 个 token][16 路] FP16 */
#define ELEM_CSR_B_BASE 0x44  /* addr 组;B 的首地址(和 A 同一套步长) */
#define ELEM_CSR_OUT_BASE 0x48  /* addr 组;输出首地址 */
#define ELEM_CSR_IN_GSTRIDE 0x4C  /* addr 组;A、B 相邻通道组的字节距离(紧排时 = rows × t × 32) */
#define ELEM_CSR_IN_RSTRIDE 0x50  /* addr 组;A、B 相邻两行的字节距离(紧排时 = t × 32;rows = 1 时不用) */
#define ELEM_CSR_OUT_GSTRIDE 0x54  /* addr 组;输出相邻通道组的字节距离 */
#define ELEM_CSR_OUT_RSTRIDE 0x58  /* addr 组;输出相邻两行的字节距离 */
#define ELEM_CSR_N 0x80  /* shape 组;通道数(元素个数,20 位:最多 1,048,560 个 = 65535 组;Qwen 的 lm_head 一次 151,936 个);组数 ⌈n/16⌉ 由硬件算 */
#define   ELEM_N_SHIFT 0
#define   ELEM_N_MASK  0x000FFFFFu
#define ELEM_CSR_ROWS 0x84  /* shape 组;行数(transformer 里一律 1) */
#define   ELEM_ROWS_SHIFT 0
#define   ELEM_ROWS_MASK  0x0000FFFFu
#define ELEM_CSR_T 0x88  /* shape 组;每行的 token 数 */
#define   ELEM_T_SHIFT 0
#define   ELEM_T_MASK  0x0000FFFFu
#define ELEM_CSR_BCAST 0xC0  /* mode 组;广播标量(子功能 4 / 5 / 7) */
#define   ELEM_BC_S_SHIFT 0
#define   ELEM_BC_S_MASK  0x0000FFFFu
#define   ELEM_BC_T_SHIFT 16
#define   ELEM_BC_T_MASK  0xFFFF0000u

#endif /* ELEM_CSR_H */
