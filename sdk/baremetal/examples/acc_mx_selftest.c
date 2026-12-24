//-----------------------------------------------------------------
// acc_mx_selftest.c -- MX 矩阵 × 向量算子的自测:几组随机用例(数据由 models/mx/mx_fw_gen.py 生成,
//   预期输出来自逐位参考模型),跑硬件、逐个 FP16 比对,打印结果和拍数。
//   同一个固件用在整机仿真(tb/tb_soc_mvm,-DSIM:结束时 sim_exit)和板上(-DBOARD:结束时回装载器)。
//   需要带 ACC_MX_OP 的 bit(窗口 4 = MX_acc);版本寄存器不对就直接报错退出。
//   用例的格式是 FMT 寄存器的编号(MXINT8 / MXFP4,nv 版另有 NVFP4 的用例,要编进 NVFP4 的 bit:zcu102_llm_mx_nv_pso.bit;
//   f6 版另有 MXFP6 E2M3 的用例和「K 不是 128 的倍数要报错」一组,要编进 MXFP6 的 bit:zcu102_llm_mx_f6_pso.bit)。
//   构建:bash sdk/baremetal/build_mx_selftest.sh [BOARD|SIM|BOARD_NV|SIM_NV|BOARD_F6|SIM_F6] [产物目录]
//-----------------------------------------------------------------
#include "../bm.h"
#ifdef SIM
//   配置错误那一组:算子置 err 而不起跑,busy 一直是 1,驱动要轮询到上限才返回 2。板上默认的 2000 万次轮询只要几秒,
//   整机仿真里却远超 MAX_CYCLES(run_mx_soc.sh 会跑不到 RESULT 那一行);仿真里只轮询 2 万次。
#define MX_TO_POLL 20000
#endif
#include "mx_ops.h"
#include "mx_selftest_data.h"

static void pdec(uint32_t v)
{
    char b[12]; int i = 0;
    if (v == 0) { uart_putc('0'); return; }
    while (v) { b[i++] = (char)('0' + v % 10); v /= 10; }
    while (i) uart_putc(b[--i]);
}
static inline void cache_wb(void) { __asm__ volatile("csrw 0x3a0, zero; fence" ::: "memory"); }

#ifdef BOARD
static void finish(int code)
{
    (void)code;
    while (!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
    __asm__ volatile("csrw 0x3a0, zero; fence" ::: "memory");
    ((void (*)(void))0x8F000000u)();             // 回装载器
    for (;;) {}
}
#else
static void finish(int code) { sim_exit((unsigned)code); }
#endif

static uint16_t outbuf[2 * 4864] __attribute__((aligned(4096)));

static const char *fmt_name(int f)
{
    return f == MX_FMT_NVFP4 ? " NVFP4" : f == MX_FMT_MXFP6_E2M3 ? " MXFP6" : f == MX_FMT_MXINT8 ? " MXINT8" : " MXFP4";
}

int main(void)
{
    uart_puts("\n[MXTEST] MX_acc self-test\n");
    uint32_t id = mx_id();
    uart_puts("[MXTEST] id "); uart_puthex(id); uart_puts("\n");
    if ((id & MX_OP_CODE_MASK) != MX_OP_CODE) { uart_puts("[MXTEST] FAIL: no MX_acc in this bit (window 4)\n"); finish(2); }
    int bad_total = 0;
    for (int c = 0; c < MX_NCASES; c++) {
        const mx_case_t *t = &MX_CASES[c];
        unsigned n = t->N * t->NT;
        for (unsigned i = 0; i < n; i++) outbuf[i] = 0xFFFFu;    // NaN 图样:没写到的会被比出来
        cache_wb();
        int rc = mxv_run_fmt((uint32_t)(uintptr_t)t->act, (uint32_t)(uintptr_t)t->wt, (uint32_t)(uintptr_t)outbuf,
                             t->K, t->N, t->fmt, t->out_scale, t->NT, t->ag, t->at, t->og, t->ot);
        cache_wb();
        uint32_t cyc = mx_last_cycles();
        const uint16_t *e = (const uint16_t *)t->exp;
        int bad = 0, first = -1;
        for (unsigned i = 0; i < n; i++)
            if (outbuf[i] != e[i]) { if (first < 0) first = (int)i; bad++; }
        uart_puts("[MXTEST] "); uart_puts(t->name);
        uart_puts(" K="); pdec(t->K); uart_puts(" N="); pdec(t->N); uart_puts(fmt_name(t->fmt));
        uart_puts(" NT="); pdec(t->NT);
        uart_puts(" rc="); pdec((uint32_t)rc); uart_puts(" cycles="); pdec(cyc);
        uart_puts(" wbeats="); pdec(t->N * mx_row_beats_fmt(t->K, t->fmt) * t->NT);
        if (rc == 0 && bad == 0) uart_puts(" PASS\n");
        else {
            uart_puts(" FAIL mism="); pdec((uint32_t)bad);
            if (first >= 0) { uart_puts(" first@"); pdec((uint32_t)first); uart_puts(" got "); uart_puthex(outbuf[first]);
                              uart_puts(" exp "); uart_puthex(e[first]); }
            uart_puts("\n");
            bad_total++;
        }
    }
    // 配置错误:K = 0 应当报 err
    int rc = mxv_run_fmt(0x80000000u, 0x80000000u, (uint32_t)(uintptr_t)outbuf, 0, 16, MX_FMT_MXFP4, 0, 1, 32, 0, 32, 0);
    uart_puts("[MXTEST] bad-config rc="); pdec((uint32_t)rc); uart_puts(rc == 2 ? " PASS\n" : " FAIL\n");
    if (rc != 2) bad_total++;
#ifdef MX_SELFTEST_RD512
    // 读口 512 位(交付的 MX bit):4 位格式的 K 要是 128 的倍数,MXFP4 K = 1088 应当报 err
    rc = mxv_run_fmt(0x80000000u, 0x80000000u, (uint32_t)(uintptr_t)outbuf, 1088, 16, MX_FMT_MXFP4, 0, 1, 32, 2176, 32, 32);
    uart_puts("[MXTEST] rd512-fp4-k1088 rc="); pdec((uint32_t)rc); uart_puts(rc == 2 ? " PASS\n" : " FAIL\n");
    if (rc != 2) bad_total++;
#endif
#ifdef MX_SELFTEST_F6
    // MXFP6:K 要是 128 的倍数(4 块放 3 拍),K = 192 应当报 err
    rc = mxv_run_fmt(0x80000000u, 0x80000000u, (uint32_t)(uintptr_t)outbuf, 192, 16, MX_FMT_MXFP6_E2M3, 0, 1, 32, 384, 32, 32);
    uart_puts("[MXTEST] mxfp6-k192 rc="); pdec((uint32_t)rc); uart_puts(rc == 2 ? " PASS\n" : " FAIL\n");
    if (rc != 2) bad_total++;
#endif
    acc_berr_report();   // 有总线错误时在结束行之前打一行 [BERR];没有时不打
    uart_puts(bad_total ? "[MXTEST] RESULT FAIL\n" : "[MXTEST] RESULT PASS\n");
    uart_puts("MX selftest done\n");
    finish(bad_total ? 1 : 0);
    return 0;
}
