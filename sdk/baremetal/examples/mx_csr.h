/* mx_csr.h -- mx 的寄存器偏移与字段(由 scripts/gen_csr.py 从 scripts/csr/specs/mx.json 生成,不要手改)。
 *   偏移是相对本算子控制窗口的字节偏移;窗口基址 = ACC_CSR_BASE + ACC_WIN_<算子> * ACC_WIN_SPAN(acc_addr_map.h)。
 *   字段含义见 docs/csr/mx_csr.md。 */
#ifndef MX_CSR_H
#define MX_CSR_H

#define MX_OP_CODE 10      /* ID[7:0]:mx */
#define MX_CSR_VERSION 1  /* ID[15:8] */

/* 访问本算子(先 #include "acc_csr.h";窗口号 ACC_WIN_MX 在 acc_addr_map.h 里)
 *   MX_WR(寄存器名, 值)   写,寄存器名去掉 MX_CSR_ 前缀,例如 MX_WR(FMT, v)
 *   MX_RD(寄存器名)       读
 *   MX_START(子功能)      起跑(写 CTRL)
 *   MX_DONE()             STATUS.done,0 / 1 */
#define MX_WR(reg, v)  acc_csr_wr(ACC_WIN_MX, MX_CSR_##reg, (v))
#define MX_RD(reg)     acc_csr_rd(ACC_WIN_MX, MX_CSR_##reg)
#define MX_START(sf)   acc_csr_start(ACC_WIN_MX, (sf))
#define MX_DONE()      acc_csr_done(ACC_WIN_MX)

/* 固定寄存器 */
#define MX_CSR_CTRL 0x00  /* rw */
#define   MX_START_SHIFT 0
#define   MX_START_MASK  0x00000001u  /* 写 1 起跑(出一拍 start 脉冲),读回 0 */
#define   MX_SUBFUNC_SHIFT 4
#define   MX_SUBFUNC_MASK  0x000000F0u  /* 子功能 */
#define MX_CSR_STATUS 0x04  /* ro */
#define   MX_DONE_SHIFT 0
#define   MX_DONE_MASK  0x00000001u  /* 引擎做完;只有 start 清 */
#define   MX_ERR_SHIFT 1
#define   MX_ERR_MASK  0x00000002u  /* 出错(锁存);只有 start 清 */
#define   MX_BUSY_SHIFT 2
#define   MX_BUSY_MASK  0x00000004u  /* start 置,done 清 */
#define   MX_BERR_SHIFT 3
#define   MX_BERR_MASK  0x00000008u  /* 总线出错:这次 start 以来读 / 写响应出过 SLVERR / DECERR(锁存);只有 start 清 */
#define MX_CSR_ID 0x08  /* ro */
#define   MX_OP_CODE_SHIFT 0
#define   MX_OP_CODE_MASK  0x000000FFu  /* 算子编号 */
#define   MX_VERSION_SHIFT 8
#define   MX_VERSION_MASK  0x0000FF00u  /* 布局版本 */
#define   MX_FMT_SET_SHIFT 16
#define   MX_FMT_SET_MASK  0xFFFF0000u  /* 支持的格式掩码 = ACT|WT|OUT */
#define MX_CSR_CYCLES 0x0C  /* ro */
#define   MX_CYCLES_SHIFT 0
#define   MX_CYCLES_MASK  0xFFFFFFFFu  /* start 之后 busy 期间的时钟数 */
#define MX_CSR_FMT 0x10  /* rw */
#define   MX_ACT_FMT_SHIFT 0
#define   MX_ACT_FMT_MASK  0x0000000Fu  /* 激活格式编号 */
#define   MX_WT_FMT_SHIFT 4
#define   MX_WT_FMT_MASK  0x000000F0u  /* 权重格式编号 */
#define   MX_OUT_FMT_SHIFT 8
#define   MX_OUT_FMT_MASK  0x00000F00u  /* 输出格式编号 */
#define MX_FMT_INT4 0
#define MX_FMT_INT8 1
#define MX_FMT_FP16 2
#define MX_FMT_BF16 3
#define MX_FMT_FP8_E4M3 4
#define MX_FMT_FP8_E5M2 5
#define MX_FMT_FP20 6
#define MX_FMT_MXINT8 7
#define MX_FMT_MXFP8_E4M3 8
#define MX_FMT_MXFP8_E5M2 9
#define MX_FMT_MXFP6_E3M2 10
#define MX_FMT_MXFP6_E2M3 11
#define MX_FMT_MXFP4 12
#define MX_FMT_NVFP4 13

/* 子功能(写 CTRL 时放在 [7:4]) */
#define MX_SUBFUNC_GEMV 0  /* 唯一功能 */

/* 状态组(只读) */
#define MX_CSR_ENGINE_ERR 0x14  /* 引擎报的错(STATUS.err 是它们的或) */
#define   MX_FMT_ERR_SHIFT 0
#define   MX_FMT_ERR_MASK  0x00000001u
#define   MX_INT_ERR_SHIFT 1
#define   MX_INT_ERR_MASK  0x00000002u

/* 分组寄存器 */
#define MX_CSR_ACT_BASE 0x40  /* addr 组;激活(FP16)首地址 */
#define MX_CSR_WT_BASE 0x44  /* addr 组;权重流首地址 */
#define MX_CSR_OUT_BASE 0x48  /* addr 组;输出(FP16)首地址 */
#define MX_CSR_ACT_GSTRIDE 0x4C  /* addr 组;激活相邻两组的字节距离 */
#define MX_CSR_ACT_TSTRIDE 0x50  /* addr 组;激活相邻两个 token 的字节距离 */
#define MX_CSR_OUT_GSTRIDE 0x54  /* addr 组;输出相邻两组的字节距离 */
#define MX_CSR_OUT_TSTRIDE 0x58  /* addr 组;输出相邻两个 token 的字节距离 */
#define MX_CSR_K 0x80  /* shape 组;归约长度 */
#define MX_CSR_N 0x84  /* shape 组;输出个数 */
#define MX_CSR_NT 0x88  /* shape 组;token 数 */
#define   MX_NT_SHIFT 0
#define   MX_NT_MASK  0x0000FFFFu
#define MX_CSR_OUT_SCALE 0xC0  /* mode 组;NVFP4 的张量缩放(FP32 位型):每个输出乘它一次(累加值留最高 26 位、丢掉的位并进最低位,乘完一次舍入到 FP16) */

#endif /* MX_CSR_H */
