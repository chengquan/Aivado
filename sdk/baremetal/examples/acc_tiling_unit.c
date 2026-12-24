//-----------------------------------------------------------------
// acc_tiling_unit.c -- CHout weight-tiling unit test (for VGG-16's 512-ch convs).
//   One 512->512 3x3 conv whose weights (2.25MB) exceed the 128KB on-chip cache -> computed in
//   output-channel batches. run_ci8_tiled slices the (cog-ordered) packed weights and writes each
//   batch to its output channel-group offset. Reads "TIL1" blob; self-checks bit-exact vs golden.
//-----------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;
#define BLOB_BASE 0x81000000u
#define A_OUT 0x80400000u
#define C8_TOUT 8
#define C8_TIN  16
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#define WT_CACHE_BYTES 131072
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift) ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }

static void run_ci8(uint32_t in_base,uint32_t wt_base,uint32_t out_base,int CHIN,int CHOUT,
                    int Hin,int Win,int Kx,int Ky,int Sx,int Sy,int Px,int Py,int shift,int relu,
                    uint32_t res_base,int res_relu){
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN, CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN), WT_BITS=Kx*Ky*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int HOUT=(Hin+2*Py-Ky)/Sy+1, WOUT=(Win+2*Px-Kx)/Sx+1;
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, Win); CONVI8_WR(HIN, Hin); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0); CONVI8_WR(ACT, CI_REG16(relu,shift));
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, Py) | ACC_FLD(CONVI8_PX, Px)); CONVI8_WR(STRIDE, ACC_FLD(CONVI8_SX, Sx) | ACC_FLD(CONVI8_SY, Sy)); CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, Kx) | ACC_FLD(CONVI8_KY, Ky));
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, res_base); CONVI8_WR(POST_RELU, res_relu);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*Win*Hin); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*Win); CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);
    CONVI8_WR(LAUNCH, res_base ? 0x51Fu : 0x11Fu); CONVI8_START(CONVI8_SUBFUNC_CONV);
    int to=80000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();
}

// CHout-tiled conv: split output channels into batches that fit the weight cache. res-free.
static void run_ci8_tiled(uint32_t in,uint32_t wt_full,uint32_t out,int CHIN,int CHOUT,
                          int Hin,int Win,int Kx,int Ky,int Sx,int Sy,int Px,int Py,int shift,int relu){
    int CHIN_DT=(CHIN+C8_TIN-1)/C8_TIN, TIN_DT=C8_TIN/C8_TOUT;
    int per_cog=CHIN_DT*TIN_DT*Ky*Kx*C8_TOUT*C8_TOUT;      // packed bytes per 8-out-channel group
    int HOUT=(Hin+2*Py-Ky)/Sy+1, WOUT=(Win+2*Px-Kx)/Sx+1;
    int group_out=C8_POUT*WOUT*HOUT;                       // output bytes per channel group
    int batch=(WT_CACHE_BYTES/per_cog)*C8_TOUT;            // largest mult-of-8 that fits
    if(batch<C8_TOUT) batch=C8_TOUT;
    for(int co0=0; co0<CHOUT; co0+=batch){
        int cnt=(co0+batch<=CHOUT)?batch:(CHOUT-co0);
        uint32_t wt=wt_full+(unsigned)(co0/C8_TOUT)*per_cog;
        uint32_t ob =out    +(unsigned)(co0/C8_TOUT)*group_out;
        run_ci8(in, wt, ob, CHIN, cnt, Hin,Win, Kx,Ky, Sx,Sy, Px,Py, shift, relu, 0, 0);
    }
}

typedef struct { unsigned magic, CIN,COUT,H,W,SHIFT,relu; struct{unsigned off,len;} seg[3]; } til_hdr;

int main(void){
    uart_puts("\n==== Aivado CHout-tiling UNIT TEST (512->512 conv, weight>128KB) ====\n");
    const volatile til_hdr *h=(const volatile til_hdr*)BLOB_BASE;
    if(h->magic!=0x54494C31u){ uart_puts("[ERR] no TIL1 blob\n"); for(;;){} }
    int CIN=h->CIN,COUT=h->COUT,H=h->H,W=h->W,SHIFT=h->SHIFT,relu=h->relu;
    uint32_t x=BLOB_BASE+h->seg[0].off, wt=BLOB_BASE+h->seg[1].off, og=BLOB_BASE+h->seg[2].off;
    uart_puts("CIN="); print_dec(CIN); uart_puts(" COUT="); print_dec(COUT);
    uart_puts(" "); print_dec(H); uart_puts("x"); print_dec(W); uart_puts("\n");
    run_ci8_tiled(x, wt, A_OUT, CIN, COUT, H, W, 3,3, 1,1, 1,1, SHIFT, relu);
    int total=(COUT/C8_POUT)*H*W*C8_POUT, ok=1, shown=0;
    for(int b=0;b<total;b++){ i8 hv=*(volatile i8*)(A_OUT+b), gv=*(volatile i8*)(og+b);
        if(hv!=gv){ ok=0; if(shown<5){ uart_puts("  MISS @"); print_dec(b);
            uart_puts(" hw="); print_dec(hv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); shown++; } } }
    uart_puts("==== TILING UNIT: "); uart_puts(ok?"PASS":"FAIL"); uart_puts(" ("); print_dec(total); uart_puts(" bytes) ====\n");
    sim_exit(ok?0:1);
    for(;;){}
}
