// MUL 深查:多组乘法,对比期望值。用于定位板上核乘法器的出错规律。
#include <stdint.h>
#include "../../soc.h"
#define REG32(b,o) (*(volatile uint32_t*)((uintptr_t)(b)+(o)))
static void uart_putc(char c){ while(REG32(UART_BASE,UART_STATUS)&UART_ST_TXFULL){} REG32(UART_BASE,UART_TX)=(unsigned char)c; }
static void uart_puts(const char*s){ while(*s){ if(*s=='\n')uart_putc('\r'); uart_putc(*s++);} }
static void print_hex32(unsigned v){ uart_puts("0x"); for(int i=28;i>=0;i-=4){int d=(v>>i)&0xf; uart_putc(d<10?('0'+d):('a'+d-10));} }
#define DRAIN() while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
void diag_trap(void){
    unsigned mc,me,mt;
    __asm__ volatile("csrr %0, mcause":"=r"(mc)); __asm__ volatile("csrr %0, mepc":"=r"(me)); __asm__ volatile("csrr %0, mtval":"=r"(mt));
    uart_puts("\n<<< TRAP! mcause="); print_hex32(mc); uart_puts(" mepc="); print_hex32(me); uart_puts(" mtval="); print_hex32(mt); uart_puts(" >>>\n"); DRAIN();
    for(;;){ __asm__ volatile("wfi"); }
}
// volatile 数组阻止常量折叠,强制运行时 mul。
static volatile unsigned X[8] = {12345, 7, 256, 3, 50257, 640, 1000000, 65535};
static volatile unsigned Y[8] = {7,      7, 4,   3, 2,     32,  1000,    65535};

static void chk(const char*tag, unsigned a, unsigned b){
    unsigned hw = a*b;                          // 硬件 mul
    // 软件参考:移位加法(不用 mul 指令)
    unsigned sw=0, aa=a, bb=b;
    while(bb){ if(bb&1) sw+=aa; aa<<=1; bb>>=1; }
    uart_puts(tag); uart_puts(": "); print_hex32(a); uart_puts(" * "); print_hex32(b);
    uart_puts(" hw="); print_hex32(hw); uart_puts(" sw="); print_hex32(sw);
    uart_puts(hw==sw ? "  OK\n" : "  ★MISMATCH!\n"); DRAIN();
}
int main(void){
    uart_puts("\n==== MULTEST ====\n"); DRAIN();
    for(int i=0;i<8;i++){ char t[3]={'#',(char)('0'+i),0}; chk(t, X[i], Y[i]); }
    // 重复 case0 三次,看是否间歇(时序/bypass 相关会时对时错)
    for(int i=0;i<3;i++) chk("R", X[0], Y[0]);
    uart_puts("==== MULTEST DONE ====\n"); DRAIN();
    for(;;){ __asm__ volatile("wfi"); }
}
