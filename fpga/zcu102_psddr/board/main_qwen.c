/* main_qwen.c -- A53 xilffs copier: one weight blob from the SD card (FAT32 root) into PS-DDR 0x0.
 *   Shared by every per-model copier; sd_copier_<model>.c only #defines WFILE and #includes this.
 *   Build and load: see SD_CARD_README.md; load_sd_any.tcl <model> runs it and checks the result.
 *
 *   - Length comes from f_size() (a hardcoded length once dropped the last 1.28MB silently).
 *   - The copier must be LINKED ABOVE THE BLOB: the Vitis default puts it at 0x40000000, inside the
 *     943MB Qwen blob, and it overwrites itself mid-copy. lscript: psu_ddr_0_MEM_0 ORIGIN = 0x60000000.
 *   - FatFs reads in 1MB chunks: ZynqMP ADMA2 hard-limits one transfer to 2MB.
 *   - After the copy it re-reads the whole blob from DDR and sums every byte (== blob_sum.py), then
 *     publishes {magic, bytes, sum32, err} at RES_ADDR for load_sd_any.tcl to poll over JTAG, and
 *     prints the same on the PS UART (COM9 @115200).
 *
 * until this date the copier never printed its completion line. DST is 0, so `w[0]` was a
 * null dereference; GCC -O2 treats that as unreachable and compiled everything after the copy loop
 * into `brk` -- the A53 trapped silently right after the data was flushed. The data itself was
 * complete (checked by writing markers past 256MB through the AXI port and reading them back after a
 * copy); only the verification step was missing, although the docs said to check a printed sum32.
 * ddr() below hides the zero address from the optimizer.
 */
#include "xil_printf.h"
#include "xil_cache.h"
#include "xil_types.h"
#include "ff.h"                       /* xilffs FatFs */

#define DST      0x0ULL               /* PS-DDR physical 0 (weights land here) */
#ifndef WFILE
#define WFILE    "qwen_hw.bin"
#endif
#define CH       (1u * 1024u * 1024u)

/* Result block, polled by load_sd_any.tcl. Above the largest blob (943MB), below the copier
 * (0x60000000), and outside the RISC-V's 1GB PS-DDR window. */
#define RES_ADDR   0x5FF00000ULL
#define RES_OK     0x53444F4Bu        /* "SDOK" */
#define RES_ERR    0x53444552u        /* "SDER" */
#define RES_BUSY   0x53444255u        /* "SDBU" */

/* Launder the address through an empty asm so the compiler cannot prove it is null. */
static inline void *ddr(u64 a){ void *p = (void *)(UINTPTR)a; __asm__ volatile("" : "+r"(p)); return p; }

static void publish(u32 magic, u32 bytes, u32 sum, u32 err){
    volatile u32 *r = (volatile u32 *)ddr(RES_ADDR);
    r[1] = bytes; r[2] = sum; r[3] = err;
    r[0] = magic;                                    /* magic last: the poller keys on it */
    Xil_DCacheFlushRange((INTPTR)RES_ADDR, 64);
}

static void fail(u32 code, const char *what, int r, u32 off){
    xil_printf("SD COPY FAIL %s r=%d off=%08x\r\n", what, r, off);
    publish(RES_ERR, off, 0, code);
    for(;;){ __asm__ volatile("wfi"); }
}

int main(void){
    FATFS fs; FIL f; FRESULT r; UINT br;
    publish(RES_BUSY, 0, 0, 0);
    xil_printf("\r\nSD copier start: %s\r\n", WFILE);
    r = f_mount(&fs, "0:/", 1);       if(r) fail(1, "mount", r, 0);
    r = f_open(&f, WFILE, FA_READ);   if(r) fail(2, "open", r, 0);
    u64 WSIZE = (u64)f_size(&f);
    xil_printf("open %s ok, size=%u MB\r\n", WFILE, (u32)(WSIZE >> 20));

    u8 *d = (u8 *)ddr(DST); u64 off = 0;
    while(off < WSIZE){
        u32 want = (WSIZE - off > CH) ? CH : (u32)(WSIZE - off);
        r = f_read(&f, d + off, want, &br);
        if(r || br != want) fail(3, "read", r, (u32)off);
        off += br;
        if((off % (64u * 1024u * 1024u)) == 0) xil_printf("  %u MB\r\n", (u32)(off >> 20));
    }
    f_close(&f);
    Xil_DCacheFlushRange((INTPTR)DST, (u32)WSIZE);   /* HP0 is non-coherent: clean+invalidate (DC CIVAC) */

    /* Sum every byte as it now sits in DDR (the lines were just invalidated, so these reads miss to DDR). */
    const u32 *w = (const u32 *)ddr(DST);
    u64 nw = WSIZE / 4; u32 sum = 0;
    for(u64 i = 0; i < nw; i++){ u32 v = w[i]; sum += (v & 0xFF) + ((v >> 8) & 0xFF) + ((v >> 16) & 0xFF) + (v >> 24); }
    for(u64 i = nw * 4; i < WSIZE; i++) sum += d[i];

    xil_printf("SD COPY DONE file=%s bytes=%u sum32=%08x w0=%08x wEND=%08x\r\n",
               WFILE, (u32)WSIZE, sum, w[0], w[nw - 1]);
    publish(RES_OK, (u32)WSIZE, sum, 0);
    for(;;){ __asm__ volatile("wfi"); }
}
