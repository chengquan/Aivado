/* dw_csr.h -- dw 的寄存器偏移与字段(由 scripts/gen_csr.py 从 scripts/csr/specs/dw.json 生成,不要手改)。
 *   偏移是相对本算子控制窗口的字节偏移;窗口基址 = ACC_CSR_BASE + ACC_WIN_<算子> * ACC_WIN_SPAN(acc_addr_map.h)。
 *   字段含义见 docs/csr/dw_csr.md。 */
#ifndef DW_CSR_H
#define DW_CSR_H

#define DW_OP_CODE 9      /* ID[7:0]:dw */
#define DW_CSR_VERSION 1  /* ID[15:8] */

/* 访问本算子(先 #include "acc_csr.h";窗口号 ACC_WIN_DW 在 acc_addr_map.h 里)
 *   DW_WR(寄存器名, 值)   写,寄存器名去掉 DW_CSR_ 前缀,例如 DW_WR(FMT, v)
 *   DW_RD(寄存器名)       读
 *   DW_START(子功能)      起跑(写 CTRL)
 *   DW_DONE()             STATUS.done,0 / 1 */
#define DW_WR(reg, v)  acc_csr_wr(ACC_WIN_DW, DW_CSR_##reg, (v))
#define DW_RD(reg)     acc_csr_rd(ACC_WIN_DW, DW_CSR_##reg)
#define DW_START(sf)   acc_csr_start(ACC_WIN_DW, (sf))
#define DW_DONE()      acc_csr_done(ACC_WIN_DW)

/* 固定寄存器 */
#define DW_CSR_CTRL 0x00  /* rw */
#define   DW_START_SHIFT 0
#define   DW_START_MASK  0x00000001u  /* 写 1 起跑(出一拍 start 脉冲),读回 0 */
#define   DW_SUBFUNC_SHIFT 4
#define   DW_SUBFUNC_MASK  0x000000F0u  /* 子功能 */
#define DW_CSR_STATUS 0x04  /* ro */
#define   DW_DONE_SHIFT 0
#define   DW_DONE_MASK  0x00000001u  /* 引擎做完;只有 start 清 */
#define   DW_ERR_SHIFT 1
#define   DW_ERR_MASK  0x00000002u  /* 出错(锁存);只有 start 清 */
#define   DW_BUSY_SHIFT 2
#define   DW_BUSY_MASK  0x00000004u  /* start 置,done 清 */
#define   DW_BERR_SHIFT 3
#define   DW_BERR_MASK  0x00000008u  /* 总线出错:这次 start 以来读 / 写响应出过 SLVERR / DECERR(锁存);只有 start 清 */
#define DW_CSR_ID 0x08  /* ro */
#define   DW_OP_CODE_SHIFT 0
#define   DW_OP_CODE_MASK  0x000000FFu  /* 算子编号 */
#define   DW_VERSION_SHIFT 8
#define   DW_VERSION_MASK  0x0000FF00u  /* 布局版本 */
#define   DW_FMT_SET_SHIFT 16
#define   DW_FMT_SET_MASK  0xFFFF0000u  /* 支持的格式掩码 = ACT|WT|OUT */
#define DW_CSR_CYCLES 0x0C  /* ro */
#define   DW_CYCLES_SHIFT 0
#define   DW_CYCLES_MASK  0xFFFFFFFFu  /* start 之后 busy 期间的时钟数 */
#define DW_CSR_FMT 0x10  /* rw */
#define   DW_ACT_FMT_SHIFT 0
#define   DW_ACT_FMT_MASK  0x0000000Fu  /* 激活格式编号 */
#define   DW_WT_FMT_SHIFT 4
#define   DW_WT_FMT_MASK  0x000000F0u  /* 权重格式编号 */
#define   DW_OUT_FMT_SHIFT 8
#define   DW_OUT_FMT_MASK  0x00000F00u  /* 输出格式编号 */
#define DW_FMT_INT4 0
#define DW_FMT_INT8 1
#define DW_FMT_FP16 2
#define DW_FMT_BF16 3
#define DW_FMT_FP8_E4M3 4
#define DW_FMT_FP8_E5M2 5
#define DW_FMT_FP20 6
#define DW_FMT_MXINT8 7
#define DW_FMT_MXFP8_E4M3 8
#define DW_FMT_MXFP8_E5M2 9
#define DW_FMT_MXFP6_E3M2 10
#define DW_FMT_MXFP6_E2M3 11
#define DW_FMT_MXFP4 12
#define DW_FMT_NVFP4 13

/* 子功能(写 CTRL 时放在 [7:4]) */
#define DW_SUBFUNC_DW 0  /* 唯一功能 */

/* 分组寄存器 */
#define DW_CSR_IN_BASE 0x40  /* addr 组;本通道组输入首地址 */
#define DW_CSR_OUT_BASE 0x44  /* addr 组;本通道组输出首地址 */
#define DW_CSR_WT_BASE 0x48  /* addr 组;本通道组权重首地址(K*K 拍) */
#define DW_CSR_PARAM_BASE 0x4C  /* addr 组;本通道组 per-channel requant 参数首地址 */
#define DW_CSR_IN_LINE_STRIDE 0x50  /* addr 组;一行输入字节数 = Win*DW_LANES */
#define DW_CSR_OUT_LINE_STRIDE 0x54  /* addr 组;一行输出字节数 */
#define DW_CSR_IG_STRIDE 0x58  /* addr 组;组间输入字节步长 */
#define DW_CSR_OG_STRIDE 0x5C  /* addr 组;组间输出字节步长 */
#define DW_CSR_WG_STRIDE 0x60  /* addr 组;组间权重字节步长(tap 布局 = K*K*DW_LANES) */
#define DW_CSR_PG_STRIDE 0x64  /* addr 组;组间 requant 参数字节步长 */
#define DW_CSR_WIN 0x80  /* shape 组;输入宽(像素;引擎只用低 16 位) */
#define DW_CSR_WOUT 0x84  /* shape 组;输出宽 */
#define DW_CSR_HOUT 0x88  /* shape 组;输出高 */
#define DW_CSR_HIN 0x8C  /* shape 组;真实输入高(纵向 padding:行号 <0 或 >=Hin 补零) */
#define DW_CSR_STRIDE_PAD 0x90  /* shape 组;步长与 padding */
#define   DW_SY_SHIFT 0
#define   DW_SY_MASK  0x0000000Fu
#define   DW_SX_SHIFT 8
#define   DW_SX_MASK  0x00000F00u
#define   DW_PX_SHIFT 16
#define   DW_PX_MASK  0x000F0000u
#define   DW_PY_SHIFT 20
#define   DW_PY_MASK  0x00F00000u
#define DW_CSR_NG 0x94  /* shape 组;一次调用要算几个连续通道组 */
#define   DW_NG_SHIFT 0
#define   DW_NG_MASK  0x0000FFFFu
#define DW_CSR_ACT 0xC0  /* mode 组;激活 */
#define   DW_RELU_SHIFT 0
#define   DW_RELU_MASK  0x00000001u
#define DW_CSR_ROUTE 0xC4  /* mode 组;融合壳 convdw 里的写通道归属(独立的 dw 壳不用) */
#define   DW_FUSE_EN_SHIFT 0
#define   DW_FUSE_EN_MASK  0x00000001u
#define   DW_DW_SOLO_SHIFT 1
#define   DW_DW_SOLO_MASK  0x00000002u

#endif /* DW_CSR_H */
