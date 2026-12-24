// acc_psddr_rd2.c -- clean HP READ-aliasing test. The A53 (reliable PS-side) pre-writes 4 distinct
//   markers at 0x08000000/4000/8000/10000; the PL reads the same words via HP and prints. If a read
//   returns the wrong marker, the HP read address aliases (e.g., bit14). Decides sidestep viability.
#include "../bm.h"
static void ph(const char*t,uint32_t v){ uart_puts(t); uart_puthex(v); uart_puts("\n"); }
int main(void){
    uart_puts("\n== PSDDR READ ALIAS TEST ==\n");
    dcache_flush();
    ph("[0xC8000000] (want AAAA0000)=", *(volatile uint32_t*)0xC8000000u);
    ph("[0xC8004000] (want BBBB0000)=", *(volatile uint32_t*)0xC8004000u);   // +16KB (bit14)
    ph("[0xC8008000] (want CCCC0000)=", *(volatile uint32_t*)0xC8008000u);   // +32KB (bit15)
    ph("[0xC8010000] (want DDDD0000)=", *(volatile uint32_t*)0xC8010000u);   // +64KB (bit16)
    uart_puts("== READ ALIAS DONE ==\n");
    for(;;){}
    return 0;
}
