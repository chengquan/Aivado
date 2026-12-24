/* convfp_csr.h -- convfp 的寄存器偏移与字段(由 scripts/gen_csr.py 从 scripts/csr/specs/convfp.json 生成,不要手改)。
 *   偏移是相对本算子控制窗口的字节偏移;窗口基址 = ACC_CSR_BASE + ACC_WIN_<算子> * ACC_WIN_SPAN(acc_addr_map.h)。
 *   字段含义见 docs/csr/convfp_csr.md。 */
#ifndef CONVFP_CSR_H
#define CONVFP_CSR_H

#define CONVFP_OP_CODE 1      /* ID[7:0]:conv */
#define CONVFP_CSR_VERSION 1  /* ID[15:8] */

/* 访问本算子(先 #include "acc_csr.h";窗口号 ACC_WIN_CONVFP 在 acc_addr_map.h 里)
 *   CONVFP_WR(寄存器名, 值)   写,寄存器名去掉 CONVFP_CSR_ 前缀,例如 CONVFP_WR(FMT, v)
 *   CONVFP_RD(寄存器名)       读
 *   CONVFP_START(子功能)      起跑(写 CTRL)
 *   CONVFP_DONE()             STATUS.done,0 / 1 */
#define CONVFP_WR(reg, v)  acc_csr_wr(ACC_WIN_CONVFP, CONVFP_CSR_##reg, (v))
#define CONVFP_RD(reg)     acc_csr_rd(ACC_WIN_CONVFP, CONVFP_CSR_##reg)
#define CONVFP_START(sf)   acc_csr_start(ACC_WIN_CONVFP, (sf))
#define CONVFP_DONE()      acc_csr_done(ACC_WIN_CONVFP)

/* 固定寄存器 */
#define CONVFP_CSR_CTRL 0x00  /* rw */
#define   CONVFP_START_SHIFT 0
#define   CONVFP_START_MASK  0x00000001u  /* 写 1 起跑(出一拍 start 脉冲),读回 0 */
#define   CONVFP_SUBFUNC_SHIFT 4
#define   CONVFP_SUBFUNC_MASK  0x000000F0u  /* 子功能 */
#define CONVFP_CSR_STATUS 0x04  /* ro */
#define   CONVFP_DONE_SHIFT 0
#define   CONVFP_DONE_MASK  0x00000001u  /* 引擎做完;只有 start 清 */
#define   CONVFP_ERR_SHIFT 1
#define   CONVFP_ERR_MASK  0x00000002u  /* 出错(锁存);只有 start 清 */
#define   CONVFP_BUSY_SHIFT 2
#define   CONVFP_BUSY_MASK  0x00000004u  /* start 置,done 清 */
#define   CONVFP_BERR_SHIFT 3
#define   CONVFP_BERR_MASK  0x00000008u  /* 总线出错:这次 start 以来读 / 写响应出过 SLVERR / DECERR(锁存);只有 start 清 */
#define CONVFP_CSR_ID 0x08  /* ro */
#define   CONVFP_OP_CODE_SHIFT 0
#define   CONVFP_OP_CODE_MASK  0x000000FFu  /* 算子编号 */
#define   CONVFP_VERSION_SHIFT 8
#define   CONVFP_VERSION_MASK  0x0000FF00u  /* 布局版本 */
#define   CONVFP_FMT_SET_SHIFT 16
#define   CONVFP_FMT_SET_MASK  0xFFFF0000u  /* 支持的格式掩码 = ACT|WT|OUT */
#define CONVFP_CSR_CYCLES 0x0C  /* ro */
#define   CONVFP_CYCLES_SHIFT 0
#define   CONVFP_CYCLES_MASK  0xFFFFFFFFu  /* start 之后 busy 期间的时钟数 */
#define CONVFP_CSR_FMT 0x10  /* rw */
#define   CONVFP_ACT_FMT_SHIFT 0
#define   CONVFP_ACT_FMT_MASK  0x0000000Fu  /* 激活格式编号 */
#define   CONVFP_WT_FMT_SHIFT 4
#define   CONVFP_WT_FMT_MASK  0x000000F0u  /* 权重格式编号 */
#define   CONVFP_OUT_FMT_SHIFT 8
#define   CONVFP_OUT_FMT_MASK  0x00000F00u  /* 输出格式编号 */
#define CONVFP_FMT_INT4 0
#define CONVFP_FMT_INT8 1
#define CONVFP_FMT_FP16 2
#define CONVFP_FMT_BF16 3
#define CONVFP_FMT_FP8_E4M3 4
#define CONVFP_FMT_FP8_E5M2 5
#define CONVFP_FMT_FP20 6
#define CONVFP_FMT_MXINT8 7
#define CONVFP_FMT_MXFP8_E4M3 8
#define CONVFP_FMT_MXFP8_E5M2 9
#define CONVFP_FMT_MXFP6_E3M2 10
#define CONVFP_FMT_MXFP6_E2M3 11
#define CONVFP_FMT_MXFP4 12
#define CONVFP_FMT_NVFP4 13

/* 子功能(写 CTRL 时放在 [7:4]) */
#define CONVFP_SUBFUNC_CONV 0  /* 要跑哪些部件由 mode.launch 定 */

/* 状态组(只读) */
#define CONVFP_CSR_DMA_DAT_CYCLES 0x14  /* 本次起跑后数据 DMA 忙的拍数 */
#define CONVFP_CSR_DMA_WT_CYCLES 0x18  /* 本次起跑后权重 DMA 忙的拍数 */
#define CONVFP_CSR_FSM_DAT_CYCLES 0x1C  /* 本次起跑后数据 FSM 忙的拍数 */
#define CONVFP_CSR_FSM_WT_CYCLES 0x20  /* 本次起跑后权重 FSM 忙的拍数 */
#define CONVFP_CSR_CFG_ERR 0x24  /* 起跑那一拍锁存的配置错误码(非 0 时 STATUS.err 也置位) */
#define   CONVFP_CFG_ERR_SHIFT 0
#define   CONVFP_CFG_ERR_MASK  0x000000FFu

/* 分组寄存器 */
#define CONVFP_CSR_IN_BASE 0x40  /* addr 组;输入首地址 */
#define CONVFP_CSR_WT_BASE 0x44  /* addr 组;权重首地址 */
#define CONVFP_CSR_OUT_BASE 0x48  /* addr 组;输出首地址 */
#define CONVFP_CSR_BN_BASE 0x4C  /* addr 组;BN 参数首地址 */
#define CONVFP_CSR_RESADD_BASE 0x50  /* addr 组;残差输入首地址 */
#define CONVFP_CSR_IN_SURFACE_STRIDE 0x54  /* addr 组;输入面跨度(字节) */
#define CONVFP_CSR_IN_LINE_STRIDE 0x58  /* addr 组;输入行跨度(字节) */
#define CONVFP_CSR_OUT_SURFACE_STRIDE 0x5C  /* addr 组;输出面跨度(字节) */
#define CONVFP_CSR_OUT_LINE_STRIDE 0x60  /* addr 组;输出行跨度(字节) */
#define CONVFP_CSR_CHIN 0x80  /* shape 组;输入通道数 */
#define   CONVFP_CHIN_SHIFT 0
#define   CONVFP_CHIN_MASK  0x0000FFFFu
#define CONVFP_CSR_WIN 0x84  /* shape 组;输入宽 */
#define   CONVFP_WIN_SHIFT 0
#define   CONVFP_WIN_MASK  0x0000FFFFu
#define CONVFP_CSR_HIN 0x88  /* shape 组;输入高 */
#define   CONVFP_HIN_SHIFT 0
#define   CONVFP_HIN_MASK  0x0000FFFFu
#define CONVFP_CSR_WOUT 0x8C  /* shape 组;输出宽 */
#define   CONVFP_WOUT_SHIFT 0
#define   CONVFP_WOUT_MASK  0x0000FFFFu
#define CONVFP_CSR_HOUT 0x90  /* shape 组;输出高 */
#define   CONVFP_HOUT_SHIFT 0
#define   CONVFP_HOUT_MASK  0x0000FFFFu
#define CONVFP_CSR_CHOUT 0x94  /* shape 组;输出通道数 */
#define   CONVFP_CHOUT_SHIFT 0
#define   CONVFP_CHOUT_MASK  0x0000FFFFu
#define CONVFP_CSR_EFFECT_PIXEL 0x98  /* shape 组;输出像素总数 */
#define CONVFP_CSR_WT_SIZE_BITS 0x9C  /* shape 组;权重总位数 */
#define CONVFP_CSR_KERNEL 0xA4  /* shape 组;核 */
#define   CONVFP_KX_SHIFT 0
#define   CONVFP_KX_MASK  0x000000FFu
#define   CONVFP_KY_SHIFT 8
#define   CONVFP_KY_MASK  0x0000FF00u
#define CONVFP_CSR_STRIDE 0xA8  /* shape 组;步长 */
#define   CONVFP_SX_SHIFT 0
#define   CONVFP_SX_MASK  0x000000FFu
#define   CONVFP_SY_SHIFT 8
#define   CONVFP_SY_MASK  0x0000FF00u
#define CONVFP_CSR_PAD 0xAC  /* shape 组;padding */
#define   CONVFP_PX_SHIFT 0
#define   CONVFP_PX_MASK  0x000000FFu
#define   CONVFP_PY_SHIFT 8
#define   CONVFP_PY_MASK  0x0000FF00u
#define CONVFP_CSR_LAUNCH 0xC0  /* mode 组;CTRL.start 时启动哪些部件 */
#define   CONVFP_LAUNCH_DMA_DAT_SHIFT 0
#define   CONVFP_LAUNCH_DMA_DAT_MASK  0x00000001u
#define   CONVFP_LAUNCH_DMA_WT_SHIFT 1
#define   CONVFP_LAUNCH_DMA_WT_MASK  0x00000002u
#define   CONVFP_LAUNCH_BUF_INIT_SHIFT 2
#define   CONVFP_LAUNCH_BUF_INIT_MASK  0x00000004u
#define   CONVFP_LAUNCH_FSM_DAT_SHIFT 3
#define   CONVFP_LAUNCH_FSM_DAT_MASK  0x00000008u
#define   CONVFP_LAUNCH_FSM_WT_SHIFT 4
#define   CONVFP_LAUNCH_FSM_WT_MASK  0x00000010u
#define   CONVFP_LAUNCH_WDMA_SHIFT 8
#define   CONVFP_LAUNCH_WDMA_MASK  0x00000100u
#define   CONVFP_LAUNCH_BN_SHIFT 9
#define   CONVFP_LAUNCH_BN_MASK  0x00000200u
#define   CONVFP_LAUNCH_RESADD_SHIFT 10
#define   CONVFP_LAUNCH_RESADD_MASK  0x00000400u
#define CONVFP_CSR_ACT 0xC4  /* mode 组;激活与重量化 */
#define   CONVFP_CONV_RELU_SHIFT 0
#define   CONVFP_CONV_RELU_MASK  0x00000001u
#define   CONVFP_EW_MODE_SHIFT 1
#define   CONVFP_EW_MODE_MASK  0x00000002u
#define CONVFP_CSR_REUSE 0xC8  /* mode 组;复用上一次已在片上的数据 */
#define   CONVFP_DMA_WT_REUSE_SHIFT 0
#define   CONVFP_DMA_WT_REUSE_MASK  0x00000001u
#define   CONVFP_DMA_DAT_REUSE_SHIFT 1
#define   CONVFP_DMA_DAT_REUSE_MASK  0x00000002u
#define CONVFP_CSR_POST_RELU 0xCC  /* mode 组;后级的 ReLU */
#define   CONVFP_RESADD_RELU_SHIFT 0
#define   CONVFP_RESADD_RELU_MASK  0x00000001u
#define   CONVFP_BN_RELU_SHIFT 1
#define   CONVFP_BN_RELU_MASK  0x00000002u

#endif /* CONVFP_CSR_H */
