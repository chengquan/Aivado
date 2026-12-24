// acc_psddr_off.c -- 16 contiguous words in ONE 64-byte block (no bit14 crossing) via HP0.
//   If words at byte-offset 12 (w3,w7,w11,w15) are wrong -> the offset-12 partial-write fault is present.
//   If all clean -> HP0 writes are fully correct (only col-b9 aliases, avoidable by skip-14).
#include "../bm.h"
int main(void){
    uart_puts("\n== HP0 OFFSET TEST ==\n");
    volatile uint32_t *p=(volatile uint32_t*)0xC0200000u;
    for(int i=0;i<16;i++) p[i]=0xE0E00000u+i;
    dcache_flush();
    int errs=0;
    for(int i=0;i<16;i++){
        uint32_t v=p[i], e=0xE0E00000u+(uint32_t)i;
        uart_puts("w"); uart_puthex(i); uart_puts("="); uart_puthex(v);
        if(v!=e){ uart_puts(" <BAD"); errs++; }
        uart_puts("\n");
    }
    uart_puts("errs="); uart_puthex(errs); uart_puts("\n== OFFSET DONE ==\n");
    for(;;){}
    return 0;
}
