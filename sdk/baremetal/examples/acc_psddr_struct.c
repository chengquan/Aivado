// acc_psddr_struct.c -- test the HP0 path's alias structure with the same 8 addresses the A53 saw.
//   A53 (clean DDR path) showed ONLY bit14 (col-b9): idx0<->idx2, idx1<->idx3, idx4<->idx6, idx5<->idx7.
//   If HP0 matches -> PS-DDR usable via skip-bit14. If HP0 adds collisions -> HP0 write path issue.
#include "../bm.h"
static void ph(const char*t,uint32_t v){ uart_puts(t); uart_puthex(v); uart_puts("\n"); }
int main(void){
    uart_puts("\n== PSDDR HP0 STRUCT ==\n");
    // RISC-V window 0xC0000000 -> PS 0x0; use PS 0x00200000 = 0xC0200000
    uint32_t off[8]={0x0,0x60,0x4000,0x4060,0x8000,0x8060,0xC000,0xC060};
    for(int i=0;i<8;i++) *(volatile uint32_t*)(0xC0200000u+off[i]) = 0xC0DE0000u+i;
    dcache_flush();
    for(int i=0;i<8;i++){
        uint32_t v=*(volatile uint32_t*)(0xC0200000u+off[i]) & 0xFFFF;
        uart_puts("off="); uart_puthex(off[i]); uart_puts(" wrote_idx"); uart_puthex(i);
        uart_puts(" read_idx"); uart_puthex(v); uart_puts("\n");
    }
    uart_puts("== HP0 STRUCT DONE ==\n");
    for(;;){}
    return 0;
}
