// acc_wtprobe.c -- minimal probe: can the RISC-V read the weight blob window (0xC0000000)
//   and the activation window (0x85000000)? Reads a few words from each and prints them.
//   If the print for a region never appears, that AXI window is unmapped/unreachable (hang).
#include "../bm.h"
static void ph(uint32_t v){ for(int i=28;i>=0;i-=4){ int d=(v>>i)&0xf; uart_putc(d<10?'0'+d:'a'+d-10);} }
static void rd4(const char*tag,uint32_t base){
    uart_puts(tag); uart_puts(" @"); ph(base); uart_puts(":");
    for(int i=0;i<4;i++){ uart_putc(' '); ph(*(volatile uint32_t*)(base+(unsigned)i*4)); }
    uart_puts("\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}   // drain so a later hang is visible
}
int main(void){
    uart_puts("\n==== wtprobe ====\n");
    rd4("act0 ", 0x85000000u);   // x0 input (loader wrote here) -- known reachable
    rd4("wtC  ", 0xC0000000u);   // weight blob base (firmware reads here for LN/QKV/...)
    rd4("wtC1M", 0xC0100000u);
    rd4("wt1G ", 0x80100000u);   // verify16-style low window -- known reachable
    uart_puts("==== wtprobe done ====\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    for(;;){}
    return 0;
}
