// acc_win_scan.c -- 扫描 16 个 CSR 窗口,认出这颗 bit 里有哪些算子、各在哪个窗口。
//   判据:每个窗口 0x08 是 ID 寄存器 {格式掩码[31:16], 布局版本[15:8], 算子编号[7:0]}(docs/CSR-寄存器表.md);
//   空窗口(没有算子或被 DISABLE_* 裁掉)读回 0。
#include "../bm.h"
#include "acc_addr_map.h"
#include "acc_csr.h"

static const char *op_name(unsigned code)
{
    switch (code) {
    case CONVFP_OP_CODE:  return "conv(fp16 / int8)";   /* convfp 和 convi8 共用 1 号 */
    case GEMM_OP_CODE:    return "gemm";
    case ELEM_OP_CODE:    return "elem";
    case FILTER_OP_CODE:  return "filter";
    case SOFTMAX_OP_CODE: return "softmax";
    case LN_OP_CODE:      return "ln";
    case CHPOOL_OP_CODE:  return "chpool";
    case POOL_OP_CODE:    return "pool";
    case DW_OP_CODE:      return "dw";
    case MX_OP_CODE:      return "mx";
    default:              return "?";
    }
}

int main(void)
{
    uart_puts("\n=== CSR window scan ===\n");
    for (unsigned win = 0; win < 16; win++) {
        uint32_t id = acc_csr_rd(win, ACC_CSR_ID);
        uart_puts("win "); uart_puthex(win); uart_puts(": ID=");
        uart_puthex(id);
        if (id) { uart_puts("  "); uart_puts(op_name(id & 0xFFu)); }
        uart_puts("\n");
    }
    uart_puts("SCAN DONE\n");
    while (1);
}
