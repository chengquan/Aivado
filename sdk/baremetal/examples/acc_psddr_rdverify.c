// acc_psddr_rdverify.c -- validate the HP READ path in bulk. JTAG (A53) pre-writes a known pattern
//   word[i]=0xCAFE0000+i to PS-DDR 0x08000000 (= RISC-V window 0xC8000000). The PL RISC-V reads all
//   256K words via the HP port and verifies. errs=0 => bulk HP reads are reliable (the path GPT-2
//   inference needs: weights loaded from PS side, read by the accelerator).
#include "../bm.h"
static void ph(const char*t,uint32_t v){ uart_puts(t); uart_puthex(v); uart_puts("\n"); }
int main(void){
    uart_puts("\n== PSDDR READ-VERIFY (1MB @0xC8000000) ==\n");
    volatile uint32_t *p=(volatile uint32_t*)0xC8000000u;   // -> PS 0x08000000
    dcache_flush();                                          // drop any stale lines
    uint32_t n=262144, errs=0, firsti=0xFFFFFFFFu, firstexp=0, firstgot=0, sum=0;
    for(uint32_t i=0;i<n;i++){
        uint32_t got=p[i], exp=0xCAFE0000u+i;
        sum += got;
        if(got!=exp){ errs++; if(firsti==0xFFFFFFFFu){ firsti=i; firstexp=exp; firstgot=got; } }
    }
    ph("errs=", errs);
    ph("first_i=", firsti);
    ph("first_exp=", firstexp);
    ph("first_got=", firstgot);
    ph("sum=", sum);                 // expect 0xFFFE0000 for this pattern/n
    uart_puts("== READ-VERIFY DONE ==\n");
    for(;;){}
    return 0;
}
