/* gemm_csr.h -- gemm 的寄存器偏移与字段(由 scripts/gen_csr.py 从 scripts/csr/specs/gemm.json 生成,不要手改)。
 *   偏移是相对本算子控制窗口的字节偏移;窗口基址 = ACC_CSR_BASE + ACC_WIN_<算子> * ACC_WIN_SPAN(acc_addr_map.h)。
 *   字段含义见 docs/csr/gemm_csr.md。 */
#ifndef GEMM_CSR_H
#define GEMM_CSR_H

#define GEMM_OP_CODE 2      /* ID[7:0]:gemm */
#define GEMM_CSR_VERSION 2  /* ID[15:8] */

/* 访问本算子(先 #include "acc_csr.h";窗口号 ACC_WIN_GEMM 在 acc_addr_map.h 里)
 *   GEMM_WR(寄存器名, 值)   写,寄存器名去掉 GEMM_CSR_ 前缀,例如 GEMM_WR(FMT, v)
 *   GEMM_RD(寄存器名)       读
 *   GEMM_START(子功能)      起跑(写 CTRL)
 *   GEMM_DONE()             STATUS.done,0 / 1 */
#define GEMM_WR(reg, v)  acc_csr_wr(ACC_WIN_GEMM, GEMM_CSR_##reg, (v))
#define GEMM_RD(reg)     acc_csr_rd(ACC_WIN_GEMM, GEMM_CSR_##reg)
#define GEMM_START(sf)   acc_csr_start(ACC_WIN_GEMM, (sf))
#define GEMM_DONE()      acc_csr_done(ACC_WIN_GEMM)

/* 固定寄存器 */
#define GEMM_CSR_CTRL 0x00  /* rw */
#define   GEMM_START_SHIFT 0
#define   GEMM_START_MASK  0x00000001u  /* 写 1 起跑(出一拍 start 脉冲),读回 0 */
#define   GEMM_SUBFUNC_SHIFT 4
#define   GEMM_SUBFUNC_MASK  0x000000F0u  /* 子功能 */
#define GEMM_CSR_STATUS 0x04  /* ro */
#define   GEMM_DONE_SHIFT 0
#define   GEMM_DONE_MASK  0x00000001u  /* 引擎做完;只有 start 清 */
#define   GEMM_ERR_SHIFT 1
#define   GEMM_ERR_MASK  0x00000002u  /* 出错(锁存);只有 start 清 */
#define   GEMM_BUSY_SHIFT 2
#define   GEMM_BUSY_MASK  0x00000004u  /* start 置,done 清 */
#define   GEMM_BERR_SHIFT 3
#define   GEMM_BERR_MASK  0x00000008u  /* 总线出错:这次 start 以来读 / 写响应出过 SLVERR / DECERR(锁存);只有 start 清 */
#define GEMM_CSR_ID 0x08  /* ro */
#define   GEMM_OP_CODE_SHIFT 0
#define   GEMM_OP_CODE_MASK  0x000000FFu  /* 算子编号 */
#define   GEMM_VERSION_SHIFT 8
#define   GEMM_VERSION_MASK  0x0000FF00u  /* 布局版本 */
#define   GEMM_FMT_SET_SHIFT 16
#define   GEMM_FMT_SET_MASK  0xFFFF0000u  /* 支持的格式掩码 = ACT|WT|OUT */
#define GEMM_CSR_CYCLES 0x0C  /* ro */
#define   GEMM_CYCLES_SHIFT 0
#define   GEMM_CYCLES_MASK  0xFFFFFFFFu  /* start 之后 busy 期间的时钟数 */
#define GEMM_CSR_FMT 0x10  /* rw */
#define   GEMM_ACT_FMT_SHIFT 0
#define   GEMM_ACT_FMT_MASK  0x0000000Fu  /* 激活格式编号 */
#define   GEMM_WT_FMT_SHIFT 4
#define   GEMM_WT_FMT_MASK  0x000000F0u  /* 权重格式编号 */
#define   GEMM_OUT_FMT_SHIFT 8
#define   GEMM_OUT_FMT_MASK  0x00000F00u  /* 输出格式编号 */
#define GEMM_FMT_INT4 0
#define GEMM_FMT_INT8 1
#define GEMM_FMT_FP16 2
#define GEMM_FMT_BF16 3
#define GEMM_FMT_FP8_E4M3 4
#define GEMM_FMT_FP8_E5M2 5
#define GEMM_FMT_FP20 6
#define GEMM_FMT_MXINT8 7
#define GEMM_FMT_MXFP8_E4M3 8
#define GEMM_FMT_MXFP8_E5M2 9
#define GEMM_FMT_MXFP6_E3M2 10
#define GEMM_FMT_MXFP6_E2M3 11
#define GEMM_FMT_MXFP4 12
#define GEMM_FMT_NVFP4 13

/* 子功能(写 CTRL 时放在 [7:4]) */
#define GEMM_SUBFUNC_AW 0  /* C = A·W:W 按输出组存 [⌈n/16⌉ 组][k][16],即权重;v1 叫 f2w */
#define GEMM_SUBFUNC_ABT 1  /* C = A·Bᵀ:B 像激活一样存 [⌈k/16⌉ 组][n][16],即注意力里的 K;v1 叫 trp */

/* 分组寄存器 */
#define GEMM_CSR_ACT_BASE 0x40  /* addr 组;A 的首地址;A 排成 [批][⌈k/16⌉ 组][m 行][16 路] FP16 */
#define GEMM_CSR_ACT_GSTRIDE 0x44  /* addr 组;A 相邻通道组(16 路)的字节距离(紧排时 = m × 32) */
#define GEMM_CSR_ACT_HSTRIDE 0x48  /* addr 组;A 相邻 head 的字节距离;0 = 各批共用同一份 A(激活复用) */
#define GEMM_CSR_WT_BASE 0x4C  /* addr 组;W(或 B)的首地址 */
#define GEMM_CSR_WT_GSTRIDE 0x50  /* addr 组;W 相邻 16 路组的字节距离:aw 时组沿输出(n)方向,abt 时组沿归约(k)方向 */
#define GEMM_CSR_WT_HSTRIDE 0x54  /* addr 组;W 相邻 head(批)的字节距离 */
#define GEMM_CSR_OUT_BASE 0x58  /* addr 组;C 的首地址;C 排成 [⌈n/16⌉ 组][批][m 行][16 路];两个步长都给,排法由软件定 */
#define GEMM_CSR_OUT_GSTRIDE 0x5C  /* addr 组;C 相邻输出组的字节距离 */
#define GEMM_CSR_OUT_HSTRIDE 0x60  /* addr 组;C 相邻 head 的字节距离 */
#define GEMM_CSR_BIAS_BASE 0x64  /* addr 组;偏置首地址(mode.post.bias_en = 1 时用):n 个 FP16 紧排,第 j 个输出组读第 j 拍(16 个) */
#define GEMM_CSR_M 0x80  /* shape 组;每个 A head 的行数(token 数) */
#define   GEMM_M_SHIFT 0
#define   GEMM_M_MASK  0x0000FFFFu
#define GEMM_CSR_K 0x84  /* shape 组;归约长度(元素个数) */
#define   GEMM_K_SHIFT 0
#define   GEMM_K_MASK  0x0000FFFFu
#define GEMM_CSR_N 0x88  /* shape 组;输出个数(元素个数) */
#define   GEMM_N_SHIFT 0
#define   GEMM_N_MASK  0x0000FFFFu
#define GEMM_CSR_HEADS 0x8C  /* shape 组;批 */
#define   GEMM_HEADS_SHIFT 0
#define   GEMM_HEADS_MASK  0x000000FFu
#define   GEMM_ACT_PER_WT_MINUS1_SHIFT 16
#define   GEMM_ACT_PER_WT_MINUS1_MASK  0x00FF0000u
#define GEMM_CSR_SCALE 0xC0  /* mode 组;输出缩放 */
#define   GEMM_OUT_SCALE_SHIFT 0
#define   GEMM_OUT_SCALE_MASK  0x000FFFFFu
#define GEMM_CSR_POST 0xC4  /* mode 组;后处理 */
#define   GEMM_GELU_EN_SHIFT 0
#define   GEMM_GELU_EN_MASK  0x00000001u
#define   GEMM_BIAS_EN_SHIFT 1
#define   GEMM_BIAS_EN_MASK  0x00000002u

#endif /* GEMM_CSR_H */
