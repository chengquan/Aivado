// acc_psddr_test.c -- probe the PS-DDR HP path. JTAG pre-wrote 0xDEADBEEF/0x12345678 at PS 0x08000000
//   (= RISC-V window 0xC8000000). Read them (tests HP read), then write+read (tests HP write).
#include "../bm.h"
static void ph(const char*t,uint32_t v){ uart_puts(t); uart_puthex(v); uart_puts("\n"); }
int main(void){
    uart_puts("\n== PSDDR HP PROBE ==\n");
    volatile uint32_t *p=(volatile uint32_t*)0xC8000000u;   // -> PS-DDR 0x08000000
    dcache_flush();
    ph("R0 (expect deadbeef)=", p[0]);
    ph("R1 (expect 12345678)=", p[1]);
    p[0]=0xCAFEBABEu; p[1]=0x0BADF00Du;
    dcache_flush();
    uart_puts("wrote CAFEBABE/0BADF00D via HP; read back:\n");
    ph("R0=", p[0]);
    ph("R1=", p[1]);
    // second window address
    volatile uint32_t *q=(volatile uint32_t*)0xD0000000u;   // -> PS 0x10000000
    q[0]=0x11112222u; dcache_flush(); ph("D0000000 wrote 11112222 read=", q[0]);
    uart_puts("== PSDDR PROBE DONE ==\n");
    for(;;){}
    return 0;
}
