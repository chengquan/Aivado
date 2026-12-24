// acc_psddr_wrtest.c -- characterize the PS-DDR bulk-WRITE failure. Write word[i]=0xB0000000+i to
//   64KB @0xC8000000 via the PL HP path, read back, and report the error signature: count, first few
//   bad (i/exp/got), and a per-byte-lane histogram. Reads are reliable, so mismatches = write drops.
//   The pattern (which lanes, which addrs, stale vs zero vs shifted) reveals the mechanism.
#include "../bm.h"
static void ph(const char*t,uint32_t v){ uart_puts(t); uart_puthex(v); uart_puts("\n"); }
int main(void){
    uart_puts("\n== PSDDR WRITE TEST (64KB @0xC8000000) ==\n");
    volatile uint32_t *p=(volatile uint32_t*)0xC8000000u;
    uint32_t n=16384;                       // 64KB / 4
    // pattern: i in the HIGH bytes (2-3), const 0xBEEF in low. A +4096 ADDRESS alias then shows in
    //   byte3 (lane3); a stuck byte-lane-1 shows in lane1 -> distinguishes the two mechanisms.
    for(uint32_t i=0;i<n;i++) p[i]=(i<<16)|0x0000BEEFu;   // bulk write
    dcache_flush();
    uint32_t errs=0, shown=0, lane[4]={0,0,0,0};
    for(uint32_t i=0;i<n;i++){
        uint32_t exp=(i<<16)|0x0000BEEFu, got=p[i];
        if(got!=exp){
            errs++;
            uint32_t x=got^exp;
            for(int b=0;b<4;b++) if((x>>(b*8))&0xFF) lane[b]++;
            if(shown<5){ ph("  bad i=",i); ph("     exp=",exp); ph("     got=",got); shown++; }
        }
    }
    ph("n=",n); ph("errs=",errs);
    ph("lane0_bad=",lane[0]); ph("lane1_bad=",lane[1]);
    ph("lane2_bad=",lane[2]); ph("lane3_bad=",lane[3]);
    uart_puts("== WRITE TEST DONE ==\n");
    for(;;){}
    return 0;
}
