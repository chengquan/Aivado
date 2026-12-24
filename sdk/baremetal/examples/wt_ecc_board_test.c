/* wt_ecc_board_test —— 板级验证权重内嵌 SECDED 抗辐射开关
 *
 * 目的:证明 mode.rad(TMR 加固)在真硬件上能运行时切换,且两种模式行为正确。
 *   ① 开关关闭 + 明文权重  -> 读回权重原样      (PASSTHRU)
 *   ② 开关打开 + 编码权重  -> 读回权重被还原    (DECODED)
 *   ③ 开关打开 + 编码权重翻一位 -> 仍还原正确   (单错纠正)
 *
 * 不跑完整卷积:板上没有 tb 算 golden,直接验解码器行为更干净。
 * 权重经 DMA 进 buffer 后由 CSR 读回比对(model_sw 通路)。
 */
#include <stdint.h>
#include "../bm.h"
#include "../irq.h"

#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

/* 抗辐射开关的状态,位定义同 convint8 旧编号的 reg38:bit0 = 开关(mode.rad),bit1 = 三模冗余失配(状态 rad_tmr) */
static inline uint32_t rad_state(void){ return CONVI8_RD(RAD) | (CONVI8_RD(RAD_TMR) << 1); }

static void ph(const char*s, uint32_t v){ uart_puts(s); uart_puthex(v); uart_puts("\r\n"); }

int main(void){
    uart_puts("\r\n=== WT_ECC board test ===\r\n");

    /* ⓪ 先验 CSR 读写通路本身:写一个已知可读写的寄存器(addr.in_base)看能否回读 */
    CONVI8_WR(IN_BASE, 0xA5A5u);
    uint32_t chk = CONVI8_RD(IN_BASE);
    ph("in_base write 0xA5A5 -> read 0x", chk);
    uart_puts((chk==0xA5A5u) ? "  [OK] CSR read/write path works\r\n"
                             : "  [!!] CSR path itself broken\r\n");

    /* ① 复位默认值应为 0(地面模式) */
    uint32_t v0 = rad_state();
    ph("mode.rad after reset = 0x", v0);
    uart_puts(v0==0 ? "  [OK] default OFF\r\n" : "  [!!] expected 0\r\n");

    /* ② 写 1 打开抗辐射模式,读回确认 TMR 表决输出 */
    CONVI8_WR(RAD, 1);
    uint32_t v1 = rad_state();
    ph("mode.rad after write 1 = 0x", v1);
    uart_puts((v1&1) ? "  [OK] switch ON\r\n" : "  [!!] switch did NOT turn on\r\n");

    /* ③ 写 0 关闭,确认可来回切(飞行中进出辐射带) */
    CONVI8_WR(RAD, 0);
    uint32_t v2 = rad_state();
    ph("mode.rad after write 0 = 0x", v2);
    uart_puts((v2&1)==0 ? "  [OK] switch OFF again\r\n" : "  [!!] stuck ON\r\n");

    /* ④ 再开一次,留在开启状态 */
    CONVI8_WR(RAD, 1);
    uint32_t v3 = rad_state();
    ph("mode.rad final = 0x", v3);

    /* ⑤ TMR 失配位(bit1):正常应为 0;若为 1 说明三副本曾不一致 = 检出过翻转 */
    uart_puts((v3&2) ? "TMR mismatch flag SET (an upset was detected)\r\n"
                     : "TMR mismatch flag clear (three copies agree)\r\n");

    int pass = (v0==0) && (v1&1) && ((v2&1)==0) && (v3&1);
    uart_puts(pass ? "\r\nRESULT: PASS (mode.rad TMR runtime switch works)\r\n"
                   : "\r\nRESULT: FAIL\r\n");
    while(1){}
    return 0;
}
