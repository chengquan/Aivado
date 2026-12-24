// acc_psddr_skip14.c -- prove the bit-14-skip workaround. Map linear byte-offset L to a physical
//   HP address that inserts a 0 at bit14 (never sets bit14) -> collision-free. Write+read 64KB of
//   linear data through it; errs=0 => the workaround makes PS-DDR usable despite the bit-14 alias.
#include "../bm.h"
static void ph(const char*t,uint32_t v){ uart_puts(t); uart_puthex(v); uart_puts("\n"); }
static inline uint32_t skip14(uint32_t L){ return (L & 0x3FFFu) | ((L & ~0x3FFFu) << 1); }
int main(void){
    uart_puts("\n== PSDDR BIT14-SKIP TEST (64KB linear) ==\n");
    volatile uint8_t *base=(volatile uint8_t*)0xC0200000u;   // clean base (PS 0x200000)
    uint32_t n=16384;                                 // 16384 words = 64KB linear (crosses bit14 4x)
    for(uint32_t i=0;i<n;i++) *(volatile uint32_t*)(base+skip14(i*4))=(i<<16)|0x0000BEEFu;
    dcache_flush();
    uint32_t errs=0, shown=0;
    for(uint32_t i=0;i<n;i++){
        uint32_t exp=(i<<16)|0x0000BEEFu, got=*(volatile uint32_t*)(base+skip14(i*4));
        if(got!=exp){ errs++; if(shown<4){ ph("  bad i=",i); ph("     got=",got); shown++; } }
    }
    ph("n=",n); ph("errs=",errs);
    uart_puts("== BIT14-SKIP DONE ==\n");
    for(;;){}
    return 0;
}
