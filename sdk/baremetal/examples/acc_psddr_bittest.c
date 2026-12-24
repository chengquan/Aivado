// acc_psddr_bittest.c -- map which HP0 address bits alias. Write a unique marker at 0xC8000000+(1<<b)
//   for b=12..27, then write base 0xC8000000 LAST. If bit b aliases base, base overwrites it and the
//   read returns base's value. Reveals single-bit vs windowed (limited HP0 range) aliasing.
#include "../bm.h"
static void ph(const char*t,uint32_t v){ uart_puts(t); uart_puthex(v); uart_puts("\n"); }
int main(void){
    uart_puts("\n== PSDDR BIT-ALIAS MAP ==\n");
    for(int b=12;b<=27;b++) *(volatile uint32_t*)(0xC8000000u+(1u<<b)) = 0x5A5A0000u+b;
    *(volatile uint32_t*)0xC8000000u = 0x5A5A00FFu;     // base written LAST
    dcache_flush();
    ph("base @0xC8000000 =", *(volatile uint32_t*)0xC8000000u);
    for(int b=12;b<=27;b++){
        uint32_t off=1u<<b, v=*(volatile uint32_t*)(0xC8000000u+off);
        uart_puts("bit"); uart_puthex(b); uart_puts(" off="); uart_puthex(off);
        uart_puts(" val="); uart_puthex(v);
        if(v==0x5A5A00FFu) uart_puts("  <== ALIAS(dropped)");
        uart_puts("\n");
    }
    uart_puts("== BIT MAP DONE ==\n");
    for(;;){}
    return 0;
}
