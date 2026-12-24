//-----------------------------------------------------------------
// mx_trace.h —— 整层仿真用:旁路抄下每次 MX 调用的输入和原始输出(只在 -DMX_TRACE 时包含)
//-----------------------------------------------------------------
// 用法:固件在 #include "mx_ops.h" 之后 #include "mx_trace.h"。之后固件里的 mxv_run(...) 都走 mxt_run:
//   起跑前把输入特征图整块抄到 MX_TRACE_BASE 之后的槽里,跑完再把输出(加偏置 / GELU 之前的原始 FP16)抄一份。
//   只是 CPU 旁路读写一份副本,送给 MX 算子的地址、参数、数据都不变。
// 表(MX_TRACE_BASE 起,每项 8 个字):{输入副本, 输出副本, 权重地址, K, N, NT, fmt, 0};
//   条目数在 MX_TRACE_BASE + 0xFFC;副本从 MX_TRACE_BASE + 0x1000 起按 64 字节对齐往后放。
//   仿真台(tb/tb_soc_mvm,+DUMP=)退出时把这片内存导出,models/mx/mx_layer_check.py 拿副本和权重流按
//   mx_exact 重算,逐位比。
// 激活 / 输出按特征图布局 [C/16][NT][16](组距 ag / og 字节):副本大小 = (C/16) * 组距。
// 这里直接用 csrw 0x3a0(D-cache 写回并作废),不依赖固件里 cache_wb 的定义位置。
//-----------------------------------------------------------------
#ifndef MX_TRACE_H
#define MX_TRACE_H
#ifndef MX_TRACE_BASE
#define MX_TRACE_BASE 0x86800000u   // 三个固件都空着的一片(激活槽之上、GELU 表 0x87000000 之下,8 MB)
#endif
#define MXT_FLUSH() __asm__ volatile("csrw 0x3a0, zero; fence" ::: "memory")
static unsigned mxt_n = 0;
static uint32_t mxt_p = MX_TRACE_BASE + 0x1000u;
static uint32_t mxt_copy(uint32_t src, unsigned bytes)
{
    uint32_t dst = mxt_p;
    volatile uint32_t *s = (volatile uint32_t *)src, *d = (volatile uint32_t *)dst;
    for (unsigned w = 0; w < bytes / 4u; w++) d[w] = s[w];
    mxt_p = (dst + bytes + 63u) & ~63u;
    return dst;
}
static int mxt_run(uint32_t act, uint32_t wt, uint32_t out, unsigned K, unsigned N, int fmt, unsigned NT,
                   uint32_t ag, uint32_t at, uint32_t og, uint32_t ot)
{
    volatile uint32_t *e = (volatile uint32_t *)(MX_TRACE_BASE + mxt_n * 32u);
    MXT_FLUSH();                                       // 输入是 DMA 写的:先作废 CPU 里可能的旧行
    e[0] = mxt_copy(act, (K / 16u) * ag);
    e[2] = wt; e[3] = K; e[4] = N; e[5] = NT; e[6] = (uint32_t)fmt; e[7] = 0;
    MXT_FLUSH();
    int rc = mxv_run(act, wt, out, K, N, fmt, NT, ag, at, og, ot);
    MXT_FLUSH();
    e[1] = mxt_copy(out, (N / 16u) * og);
    mxt_n++;
    *(volatile uint32_t *)(MX_TRACE_BASE + 0xFFCu) = mxt_n;
    MXT_FLUSH();
    return rc;
}
#define mxv_run mxt_run
#endif // MX_TRACE_H
