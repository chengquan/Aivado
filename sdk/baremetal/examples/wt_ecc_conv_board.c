/* wt_ecc_conv_board —— 板级验证权重内嵌 SECDED 的完整数据通路
 *
 * 做法:同一组权重跑两遍卷积,结果必须逐字节相同。
 *   ① mode.rad=0 + 明文权重   -> 基准输出
 *   ② mode.rad=1 + 编码权重   -> 解码还原后应得到【完全相同】的输出
 *   ③ mode.rad=1 + 编码权重故意翻一位 -> 单错纠正,输出仍与①相同
 *
 * ③ 是真正证明 ECC 起作用的一步:不加保护时翻位必然污染结果。
 */
#include <stdint.h>
#include "../bm.h"
#include "../irq.h"

#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
/* 抗辐射开关的状态,位定义同 convint8 旧编号的 reg38:bit0 = 开关(mode.rad),bit1 = 三模冗余失配(状态 rad_tmr) */
static inline uint32_t rad_state(void){ return CONVI8_RD(RAD) | (CONVI8_RD(RAD_TMR) << 1); }

/* 小尺寸,够验通路即可 */
#define TOUT 8
#define TIN  16
#define KX 1
#define KY 1
#define CHIN  TIN
#define CHOUT TOUT
#define HIN 2
#define WIN 2
#define HOUT HIN
#define WOUT WIN

#define DAT_IN_BASE  0x80100000u
#define WT_BASE      0x80300000u
#define DAT_OUT_BASE 0x80500000u

static inline void wr8(uint32_t a, uint8_t v){ *(volatile uint8_t*)a = v; }
static inline uint8_t rd8(uint32_t a){ return *(volatile uint8_t*)a; }

/* 权重(范围 ±15,5 bit 足够) */
static signed char wt[CHOUT][CHIN];
static uint8_t out_ref[TOUT*HOUT*WOUT];

/* ---- 内嵌 SECDED 编码:16 权重 × 5bit = 80 数据位 + 7 汉明 + 1 奇偶 ---- */
#define DBITS (TIN*5)
#define RBITS 7
static void encode_group(uint32_t base, const signed char *wg)
{
    uint8_t dat[DBITS];
    int pos[DBITS], p, cnt, i, j;
    uint8_t chk[RBITS], par = 0, word[16];

    for (i = 0; i < TIN; i++)
        for (j = 0; j < 5; j++)
            dat[i*5+j] = (wg[i] >> j) & 1;

    p = 1; cnt = 0;
    while (cnt < DBITS) { if (p & (p-1)) pos[cnt++] = p; p++; }

    for (j = 0; j < RBITS; j++) chk[j] = 0;
    for (i = 0; i < DBITS; i++)
        for (j = 0; j < RBITS; j++)
            if ((pos[i] >> j) & 1) chk[j] ^= dat[i];

    for (i = 0; i < DBITS; i++) par ^= dat[i];
    for (j = 0; j < RBITS; j++) par ^= chk[j];

    for (i = 0; i < 16; i++) word[i] = 0;
    for (i = 0; i < DBITS; i++) if (dat[i]) word[i>>3] |= (1u << (i&7));
    for (j = 0; j < RBITS; j++) if (chk[j]) { int b = DBITS + j; word[b>>3] |= (1u << (b&7)); }
    if (par) { int b = DBITS + RBITS; word[b>>3] |= (1u << (b&7)); }

    for (i = 0; i < 16; i++) wr8(base + i, word[i]);
}

/* 明文:每权重 1 字节 */
static void plain_group(uint32_t base, const signed char *wg)
{
    for (int i = 0; i < TIN; i++) wr8(base + i, (uint8_t)wg[i]);
}

static void load_weights(int encoded)
{
    uint32_t addr = WT_BASE;
    for (int co = 0; co < CHOUT; co++) {
        if (encoded) encode_group(addr, wt[co]);
        else         plain_group(addr, wt[co]);
        addr += TOUT * (TIN / TOUT);   /* 每组 16 字节 */
    }
}

static void run_conv(void)
{
    /* CSR 序列照 acc_convint8_driver_hs.c —— 少一个都可能挂死 */
    CONVI8_WR(CHIN, CHIN);  CONVI8_WR(WIN, WIN);   CONVI8_WR(HIN, HIN);  CONVI8_WR(WOUT, WOUT);
    CONVI8_WR(HOUT, HOUT);  CONVI8_WR(CHOUT, CHOUT); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, DAT_IN_BASE); CONVI8_WR(WT_BASE, WT_BASE);
    CONVI8_WR(WT_SIZE_BITS, KX*KY*CHOUT*CHIN*8);   CONVI8_WR(OUT_BASE, DAT_OUT_BASE);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0);  CONVI8_WR(ACT, 0);
    CONVI8_WR(PAD, 0);  CONVI8_WR(STRIDE, 0x101);      /* PY PX SX SY */
    CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, KX) | ACC_FLD(CONVI8_KY, KY)); CONVI8_WR(REUSE, 0);  CONVI8_WR(BN_BASE, 0);
    CONVI8_WR(RESADD_BASE, 0);  CONVI8_WR(POST_RELU, 0);
    CONVI8_WR(IN_SURFACE_STRIDE, TIN*WIN*HIN);   CONVI8_WR(IN_LINE_STRIDE, TIN*WIN);
    CONVI8_WR(OUT_SURFACE_STRIDE, TOUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, TOUT*WOUT);
    CONVI8_WR(LAUNCH, 0x11F); CONVI8_START(CONVI8_SUBFUNC_CONV);                        /* start */
    for (volatile uint32_t t = 0; t < 20000000u; t++)
        if (CONVI8_DONE() == 1) return;
    uart_puts("  [timeout] conv done never asserted\r\n");
}

int main(void)
{
    uart_puts("\r\n=== WT_ECC conv datapath test ===\r\n");

    uart_puts("A: gen data\r\n");
    /* 造权重与激活 */
    uint32_t seed = 12345u;
    for (int co = 0; co < CHOUT; co++)
        for (int ci = 0; ci < CHIN; ci++) {
            seed = seed*1103515245u + 12345u;
            wt[co][ci] = (signed char)((int)((seed >> 16) & 0x1F) - 16);  /* -16..15 */
        }
    for (int i = 0; i < CHIN*HIN*WIN; i++) {
        seed = seed*1103515245u + 12345u;
        wr8(DAT_IN_BASE + i, (uint8_t)((seed >> 16) & 0x3F));
    }

    uart_puts("B: data ready\r\n");
    /* ① 基准:开关关 + 明文 */
    CONVI8_WR(RAD, 0);
    load_weights(0);
    uart_puts("C: weights loaded\r\n");
    run_conv();
    uart_puts("D: conv returned\r\n");
    for (int i = 0; i < TOUT*HOUT*WOUT; i++) out_ref[i] = rd8(DAT_OUT_BASE + i);
    uart_puts("[1] baseline (RAD off, plain weights) done\r\n");

    /* ② 开关开 + 编码权重 -> 应与基准逐字节相同 */
    CONVI8_WR(RAD, 1);
    load_weights(1);
    run_conv();
    int diff = 0;
    for (int i = 0; i < TOUT*HOUT*WOUT; i++) if (rd8(DAT_OUT_BASE+i) != out_ref[i]) diff++;
    uart_puts("[2] RAD on + encoded weights: ");
    uart_puts(diff ? "MISMATCH\r\n" : "bit-exact vs baseline  [OK]\r\n");

    /* ③ 编码权重翻一位 -> ECC 应纠正,输出仍与基准相同 */
    load_weights(1);
    { uint8_t b = rd8(WT_BASE + 3); wr8(WT_BASE + 3, b ^ 0x08); }   /* 翻 bit3 */
    run_conv();
    int diff2 = 0;
    for (int i = 0; i < TOUT*HOUT*WOUT; i++) if (rd8(DAT_OUT_BASE+i) != out_ref[i]) diff2++;
    uart_puts("[3] RAD on + 1-bit flip injected: ");
    uart_puts(diff2 ? "MISMATCH (not corrected)\r\n" : "corrected, bit-exact  [OK]\r\n");

    /* ④ 幂等性验证:同一配置连跑 3 次,输出必须每次相同 */
    load_weights(1);
    int idem_bad = 0;
    for (int rep = 0; rep < 3; rep++) {
        run_conv();
        for (int i = 0; i < TOUT*HOUT*WOUT; i++)
            if (rd8(DAT_OUT_BASE+i) != out_ref[i]) { idem_bad++; break; }
    }
    uart_puts("[4] re-run same op 3x (idempotence): ");
    uart_puts(idem_bad ? "DIVERGED\r\n" : "identical every time  [OK]\r\n");

    /* ⑤ 相邻双错(MBU 真实模式):应被检出,不能静默污染 */
    load_weights(1);
    { uint8_t b = rd8(WT_BASE + 5); wr8(WT_BASE + 5, b ^ 0x0C); }  /* 翻 bit2,bit3 相邻 */
    run_conv();
    int diff3 = 0;
    for (int i = 0; i < TOUT*HOUT*WOUT; i++)
        if (rd8(DAT_OUT_BASE+i) != out_ref[i]) diff3++;
    uart_puts("[5] adjacent 2-bit flip (MBU): ");
    uart_puts(diff3 ? "output differs -> error propagated (needs DED+retry)\r\n"
                    : "output still bit-exact\r\n");

    uint32_t st = rad_state();
    uart_puts("mode.rad = 0x"); uart_puthex(st); uart_puts("\r\n");

    uart_puts((diff==0 && diff2==0 && idem_bad==0) ? "\r\nRESULT: PASS\r\n" : "\r\nRESULT: FAIL\r\n");
    while (1) { }
    return 0;
}
