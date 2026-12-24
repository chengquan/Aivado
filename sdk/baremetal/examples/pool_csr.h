/* pool_csr.h -- pool 的寄存器偏移与字段(由 scripts/gen_csr.py 从 scripts/csr/specs/pool.json 生成,不要手改)。
 *   偏移是相对本算子控制窗口的字节偏移;窗口基址 = ACC_CSR_BASE + ACC_WIN_<算子> * ACC_WIN_SPAN(acc_addr_map.h)。
 *   字段含义见 docs/csr/pool_csr.md。 */
#ifndef POOL_CSR_H
#define POOL_CSR_H

#define POOL_OP_CODE 8      /* ID[7:0]:pool */
#define POOL_CSR_VERSION 1  /* ID[15:8] */

/* 访问本算子(先 #include "acc_csr.h";窗口号 ACC_WIN_POOL 在 acc_addr_map.h 里)
 *   POOL_WR(寄存器名, 值)   写,寄存器名去掉 POOL_CSR_ 前缀,例如 POOL_WR(FMT, v)
 *   POOL_RD(寄存器名)       读
 *   POOL_START(子功能)      起跑(写 CTRL)
 *   POOL_DONE()             STATUS.done,0 / 1 */
#define POOL_WR(reg, v)  acc_csr_wr(ACC_WIN_POOL, POOL_CSR_##reg, (v))
#define POOL_RD(reg)     acc_csr_rd(ACC_WIN_POOL, POOL_CSR_##reg)
#define POOL_START(sf)   acc_csr_start(ACC_WIN_POOL, (sf))
#define POOL_DONE()      acc_csr_done(ACC_WIN_POOL)

/* 固定寄存器 */
#define POOL_CSR_CTRL 0x00  /* rw */
#define   POOL_START_SHIFT 0
#define   POOL_START_MASK  0x00000001u  /* 写 1 起跑(出一拍 start 脉冲),读回 0 */
#define   POOL_SUBFUNC_SHIFT 4
#define   POOL_SUBFUNC_MASK  0x000000F0u  /* 子功能 */
#define POOL_CSR_STATUS 0x04  /* ro */
#define   POOL_DONE_SHIFT 0
#define   POOL_DONE_MASK  0x00000001u  /* 引擎做完;只有 start 清 */
#define   POOL_ERR_SHIFT 1
#define   POOL_ERR_MASK  0x00000002u  /* 出错(锁存);只有 start 清 */
#define   POOL_BUSY_SHIFT 2
#define   POOL_BUSY_MASK  0x00000004u  /* start 置,done 清 */
#define   POOL_BERR_SHIFT 3
#define   POOL_BERR_MASK  0x00000008u  /* 总线出错:这次 start 以来读 / 写响应出过 SLVERR / DECERR(锁存);只有 start 清 */
#define POOL_CSR_ID 0x08  /* ro */
#define   POOL_OP_CODE_SHIFT 0
#define   POOL_OP_CODE_MASK  0x000000FFu  /* 算子编号 */
#define   POOL_VERSION_SHIFT 8
#define   POOL_VERSION_MASK  0x0000FF00u  /* 布局版本 */
#define   POOL_FMT_SET_SHIFT 16
#define   POOL_FMT_SET_MASK  0xFFFF0000u  /* 支持的格式掩码 = ACT|WT|OUT */
#define POOL_CSR_CYCLES 0x0C  /* ro */
#define   POOL_CYCLES_SHIFT 0
#define   POOL_CYCLES_MASK  0xFFFFFFFFu  /* start 之后 busy 期间的时钟数 */
#define POOL_CSR_FMT 0x10  /* rw */
#define   POOL_ACT_FMT_SHIFT 0
#define   POOL_ACT_FMT_MASK  0x0000000Fu  /* 激活格式编号 */
#define   POOL_WT_FMT_SHIFT 4
#define   POOL_WT_FMT_MASK  0x000000F0u  /* 权重格式编号 */
#define   POOL_OUT_FMT_SHIFT 8
#define   POOL_OUT_FMT_MASK  0x00000F00u  /* 输出格式编号 */
#define POOL_FMT_INT4 0
#define POOL_FMT_INT8 1
#define POOL_FMT_FP16 2
#define POOL_FMT_BF16 3
#define POOL_FMT_FP8_E4M3 4
#define POOL_FMT_FP8_E5M2 5
#define POOL_FMT_FP20 6
#define POOL_FMT_MXINT8 7
#define POOL_FMT_MXFP8_E4M3 8
#define POOL_FMT_MXFP8_E5M2 9
#define POOL_FMT_MXFP6_E3M2 10
#define POOL_FMT_MXFP6_E2M3 11
#define POOL_FMT_MXFP4 12
#define POOL_FMT_NVFP4 13

/* 子功能(写 CTRL 时放在 [7:4]) */
#define POOL_SUBFUNC_MIN 0  /*  */
#define POOL_SUBFUNC_MAX 1  /*  */
#define POOL_SUBFUNC_AVG 2  /*  */

/* 分组寄存器 */
#define POOL_CSR_IN_BASE 0x40  /* addr 组;输入首地址 */
#define POOL_CSR_IN_SURFACE_STRIDE 0x44  /* addr 组;输入面跨度(字节) */
#define POOL_CSR_IN_LINE_STRIDE 0x48  /* addr 组;输入行跨度(字节) */
#define POOL_CSR_OUT_BASE 0x4C  /* addr 组;输出首地址 */
#define POOL_CSR_OUT_SURFACE_STRIDE 0x50  /* addr 组;输出面跨度(字节) */
#define POOL_CSR_OUT_LINE_STRIDE 0x54  /* addr 组;输出行跨度(字节) */
#define POOL_CSR_CH_DIV_TOUT 0x80  /* shape 组;ceil(通道数 / TOUT) */
#define   POOL_CH_DIV_TOUT_SHIFT 0
#define   POOL_CH_DIV_TOUT_MASK  0x0000FFFFu
#define POOL_CSR_H_OUT 0x84  /* shape 组;输出高 */
#define   POOL_H_OUT_SHIFT 0
#define   POOL_H_OUT_MASK  0x00000FFFu
#define POOL_CSR_SPLIT 0x88  /* shape 组;切块数 */
#define   POOL_SPLIT_W_NUM_SHIFT 0
#define   POOL_SPLIT_W_NUM_MASK  0x00000FFFu
#define   POOL_SPLIT_H_NUM_SHIFT 16
#define   POOL_SPLIT_H_NUM_MASK  0x0FFF0000u
#define POOL_CSR_WIDTH_IN 0x8C  /* shape 组;块的输入宽 */
#define   POOL_FIRST_WIDTH_IN_SHIFT 0
#define   POOL_FIRST_WIDTH_IN_MASK  0x00000FFFu
#define   POOL_MIDDLE_WIDTH_IN_SHIFT 16
#define   POOL_MIDDLE_WIDTH_IN_MASK  0x0FFF0000u
#define POOL_CSR_LAST_WIDTH_IN 0x90  /* shape 组;最后一块的输入宽 */
#define   POOL_LAST_WIDTH_IN_SHIFT 0
#define   POOL_LAST_WIDTH_IN_MASK  0x00000FFFu
#define POOL_CSR_WIDTH_OUT 0x94  /* shape 组;块的输出宽 */
#define   POOL_FIRST_WIDTH_OUT_SHIFT 0
#define   POOL_FIRST_WIDTH_OUT_MASK  0x00000FFFu
#define   POOL_MIDDLE_WIDTH_OUT_SHIFT 16
#define   POOL_MIDDLE_WIDTH_OUT_MASK  0x0FFF0000u
#define POOL_CSR_LAST_WIDTH_OUT 0x98  /* shape 组;最后一块的输出宽 */
#define   POOL_LAST_WIDTH_OUT_SHIFT 0
#define   POOL_LAST_WIDTH_OUT_MASK  0x00000FFFu
#define POOL_CSR_HEIGHT_IN 0x9C  /* shape 组;块的输入高 */
#define   POOL_FIRST_HEIGHT_IN_SHIFT 0
#define   POOL_FIRST_HEIGHT_IN_MASK  0x00000FFFu
#define   POOL_MIDDLE_HEIGHT_IN_SHIFT 16
#define   POOL_MIDDLE_HEIGHT_IN_MASK  0x0FFF0000u
#define POOL_CSR_LAST_HEIGHT_IN 0xA0  /* shape 组;最后一块的输入高 */
#define   POOL_LAST_HEIGHT_IN_SHIFT 0
#define   POOL_LAST_HEIGHT_IN_MASK  0x00000FFFu
#define POOL_CSR_RD1D 0xA4  /* shape 组;一行输入从 1D 缓冲读几次(名字里的 rd_addr_max 其实是次数) */
#define   POOL_FIRST_1D_RD_NUM_SHIFT 0
#define   POOL_FIRST_1D_RD_NUM_MASK  0x0000001Fu
#define   POOL_MIDDLE_1D_RD_NUM_SHIFT 8
#define   POOL_MIDDLE_1D_RD_NUM_MASK  0x00001F00u
#define   POOL_LAST_1D_RD_NUM_SHIFT 16
#define   POOL_LAST_1D_RD_NUM_MASK  0x001F0000u
#define POOL_CSR_KERNEL 0xA8  /* shape 组;核 */
#define   POOL_KX_SHIFT 0
#define   POOL_KX_MASK  0x0000000Fu
#define   POOL_SX_SHIFT 8
#define   POOL_SX_MASK  0x00000F00u
#define POOL_CSR_PAD 0xAC  /* shape 组;padding */
#define   POOL_P_LEFT_SHIFT 0
#define   POOL_P_LEFT_MASK  0x0000000Fu
#define   POOL_P_RIGHT_SHIFT 8
#define   POOL_P_RIGHT_MASK  0x00000F00u
#define   POOL_P_UP_SHIFT 16
#define   POOL_P_UP_MASK  0x000F0000u
#define   POOL_P_DOWN_SHIFT 24
#define   POOL_P_DOWN_MASK  0x0F000000u
#define POOL_CSR_OVERLAP 0xB0  /* shape 组;相邻块的重叠 */
#define   POOL_OVERLAP_X_SHIFT 0
#define   POOL_OVERLAP_X_MASK  0x0000000Fu
#define   POOL_OVERLAP_Y_SHIFT 8
#define   POOL_OVERLAP_Y_MASK  0x00000F00u
#define POOL_CSR_AVG 0xC0  /* mode 组;平均池化 */
#define   POOL_ONE_DIV_KXKY_SHIFT 0
#define   POOL_ONE_DIV_KXKY_MASK  0x000001FFu
#define POOL_CSR_OUT_BITS 0xC4  /* mode 组;输出截位 */
#define   POOL_TIN_FACTOR_SHIFT 0
#define   POOL_TIN_FACTOR_MASK  0x0000001Fu

#endif /* POOL_CSR_H */
