//-----------------------------------------------------------------
// acc_r20opt.c -- ResNet-20 optimized: delay-hiding (post pipelined behind conv-wait).
//   Same convint8 orchestration as acc_resnet20_t32.c (byte-exact convs), but the CPU
//   post (GAP/FC/argmax) of image n-1 runs as a resumable state machine DURING image n's
//   conv-wait idle spin, so the 0.6ms/img CPU tail leaves the critical path.
//   FEAT double-buffer keeps image n-1's feature alive while image n's convs run.
//-----------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;
#define BLOB_BASE 0x81000000u
#define HBUF0 0x80100000u
#define HBUF1 0x80200000u
#define A_A   0x80300000u
#define A_SKIP 0x80400000u
#define FEAT0 0x80500000u          // double-buffered final feature (survives next image's convs)
#define FEAT1 0x80600000u
#define C8_TOUT 32
#define C8_TIN  32
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift) ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }
#ifndef CYC_PER_MS
#define CYC_PER_MS 25000u
#endif
static inline uint32_t prof_now(void){ uint32_t c; __asm__ volatile("csrr %0,0xc00":"=r"(c)); return c; }
static void pms(uint32_t cyc){ print_dec((int)(cyc/CYC_PER_MS)); uart_puts("ms"); }

// ---- resumable post state machine (GAP -> FC -> argmax of one pending image) ----
static uint32_t g_wfc, g_testy, g_gpred; static int g_NCLS, g_GSH;
static int pp_valid=0, pp_n, pp_stage, pp_gi, pp_ci, pp_best, pp_bestv;
static uint32_t pp_h;
static int pp_gsum[64], pp_gap[64];
static int g_correct=0, g_hwmatch=0;
static void post_step(void){
    if(!pp_valid || pp_stage>=2) return;
    if(pp_stage==0){                                    // GAP accumulate, pp_gi in 0..127
        if(pp_gi==0){ for(int c=0;c<64;c++) pp_gsum[c]=0; }
        int g=pp_gi>>6, pix=pp_gi&63;
        const volatile uint32_t *pw=(const volatile uint32_t*)(pp_h+((unsigned)g*64+pix)*C8_POUT);
        int base=g*C8_POUT;
        for(int wi=0; wi<C8_POUT/4; wi++){ uint32_t w=pw[wi]; int b=base+wi*4;
            pp_gsum[b]+=(int)(i8)(w&0xFF); pp_gsum[b+1]+=(int)(i8)((w>>8)&0xFF);
            pp_gsum[b+2]+=(int)(i8)((w>>16)&0xFF); pp_gsum[b+3]+=(int)(i8)((w>>24)&0xFF); }
        pp_gi++;
        if(pp_gi>=128){ for(int c=0;c<64;c++) pp_gap[c]=pp_gsum[c]>>g_GSH;
                        pp_ci=0; pp_best=0; pp_bestv=-2000000000; pp_stage=1; }
    } else if(pp_stage==1){                             // FC + argmax, pp_ci in 0..NCLS-1
        const volatile uint32_t *ww=(const volatile uint32_t*)(g_wfc+(unsigned)pp_ci*64);
        int lg=0;
        for(int wi=0; wi<16; wi++){ uint32_t w=ww[wi]; int c=wi*4;
            lg += (int)(i8)(w&0xFF)*pp_gap[c] + (int)(i8)((w>>8)&0xFF)*pp_gap[c+1]
                + (int)(i8)((w>>16)&0xFF)*pp_gap[c+2] + (int)(i8)((w>>24)&0xFF)*pp_gap[c+3]; }
        if(lg>pp_bestv){ pp_bestv=lg; pp_best=pp_ci; }
        pp_ci++;
        if(pp_ci>=g_NCLS) pp_stage=2;
    }
}
static void post_finish(void){
    while(pp_stage<2) post_step();
    int truth=*(volatile int*)(g_testy+(unsigned)pp_n*4), gp=*(volatile int*)(g_gpred+(unsigned)pp_n*4);
    if(pp_best==truth) g_correct++;
    if(pp_best==gp)    g_hwmatch++;
    pp_valid=0;
}

static void run_ci8(uint32_t in_base,uint32_t wt_base,uint32_t out_base,int CHIN,int CHOUT,
                    int Hin,int Win,int Kx,int Ky,int Sx,int Sy,int Px,int Py,int shift,int relu,
                    uint32_t res_base,int res_relu){
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN, CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN), WT_BITS=Kx*Ky*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int HOUT=(Hin+2*Py-Ky)/Sy+1, WOUT=(Win+2*Px-Kx)/Sx+1;
#ifndef NOFLUSH
    dcache_flush();
#endif
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, Win); CONVI8_WR(HIN, Hin); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0); CONVI8_WR(ACT, CI_REG16(relu,shift));
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, Py) | ACC_FLD(CONVI8_PX, Px)); CONVI8_WR(STRIDE, ACC_FLD(CONVI8_SX, Sx) | ACC_FLD(CONVI8_SY, Sy)); CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, Kx) | ACC_FLD(CONVI8_KY, Ky));
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, res_base); CONVI8_WR(POST_RELU, res_relu);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*Win*Hin); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*Win); CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);
    CONVI8_WR(LAUNCH, res_base ? 0x51Fu : 0x11Fu); CONVI8_START(CONVI8_SUBFUNC_CONV);
    int to=80000000; uint32_t rd=0;
    while(rd!=1 && --to>0){ post_step(); rd=CONVI8_DONE(); }   // delay-hiding: advance pending post while conv computes
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
#ifndef NOINVAL
    dcache_invalidate();
#endif
}

typedef struct {
    unsigned magic;                 // 0x52323042 "R20B"
    unsigned N, NCLS, GSH;
    unsigned sh[28];                // stem + 9 blocks*(c1,c2,dn)
    struct { unsigned off, len; } seg[26];
} r20_hdr;

static const int BLK[9][5] = {
    {16,16,1,0,32},{16,16,1,0,32},{16,16,1,0,32},
    {16,32,2,1,32},{32,32,1,0,16},{32,32,1,0,16},
    {32,64,2,1,16},{64,64,1,0,8},{64,64,1,0,8}
};

int main(void){
    uart_puts("\n==== Aivado ResNet-20 INT8 (delay-hiding opt) ====\n");
    const volatile r20_hdr *hd=(const volatile r20_hdr*)BLOB_BASE;
    if(hd->magic!=0x52323042u){ uart_puts("[ERR] no R20B blob\n"); for(;;){} }
    int N=hd->N, NCLS=hd->NCLS, GSH=hd->GSH;
    uint32_t seg[26]; for(int i=0;i<26;i++) seg[i]=BLOB_BASE+hd->seg[i].off;
    uint32_t wfc=seg[21], testx=seg[22], testy=seg[23], gpred=seg[24], gresF=seg[25];
    int img_bytes=((16+C8_POUT-1)/C8_POUT)*C8_POUT*32*32;
    g_wfc=wfc; g_testy=testy; g_gpred=gpred; g_NCLS=NCLS; g_GSH=GSH;
    uart_puts("N="); print_dec(N); uart_puts(" NCLS="); print_dec(NCLS); uart_puts(" GSH="); print_dec(GSH); uart_puts("\n");

    int resF_ok=-1;
    uint32_t _tot0=prof_now();
    for(int n=0;n<N;n++){
        uint32_t img=testx+(unsigned)n*img_bytes;
        run_ci8(img, seg[0], HBUF0, 16, 16, 32,32, 3,3, 1,1, 1,1, hd->sh[0], 1, 0, 0);  // stem
        uint32_t h=HBUF0; int cur=0, si=1;
        for(int k=0;k<9;k++){
            int cin=BLK[k][0],cout=BLK[k][1],st=BLK[k][2],hasd=BLK[k][3],Hin=BLK[k][4];
            int Hout=Hin/st;
            int sc1=hd->sh[1+3*k], sc2=hd->sh[2+3*k], sdn=hd->sh[3+3*k];
            uint32_t hout;
            if(k==8) hout=(n&1)?FEAT1:FEAT0;                 // last block -> FEAT[n&1], survives next image's convs
            else     hout=(cur==0)?HBUF1:HBUF0;
            uint32_t wc1=seg[si++], wc2=seg[si++];
            uint32_t res;
            if(hasd){ uint32_t wdn=seg[si++];
                run_ci8(h, wdn, A_SKIP, cin, cout, Hin,Hin, 1,1, st,st, 0,0, sdn, 0, 0, 0); res=A_SKIP; }
            else res=h;
            run_ci8(h,   wc1, A_A,  cin,  cout, Hin, Hin, 3,3, st,st, 1,1, sc1, 1, 0,   0);
            run_ci8(A_A, wc2, hout, cout, cout, Hout,Hout,3,3, 1,1, 1,1, sc2, 0, res, 1);
            h=hout; cur^=1;
        }
        // image n's feature is in FEAT[n&1]; finish the PREVIOUS image's post (mostly done during waits)
        if(pp_valid) post_finish();
        if(n==0){                                       // img0 byte-exact self-check
            int total=(64/C8_POUT)*8*8*C8_POUT, ok=1, shown=0;
            for(int b=0;b<total;b++){ i8 hv=*(volatile i8*)(h+b), gv=*(volatile i8*)(gresF+b);
                if(hv!=gv){ ok=0; if(shown<4){ uart_puts("  resF MISS @"); print_dec(b);
                    uart_puts(" hw="); print_dec(hv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); shown++; } } }
            resF_ok=ok;
        }
        // queue image n's post -> runs during image n+1's conv-waits
        pp_h=h; pp_n=n; pp_valid=1; pp_stage=0; pp_gi=0;
    }
    if(pp_valid) post_finish();                          // last image's post
    uint32_t tot=prof_now()-_tot0;

    uart_puts("[OPT tot="); pms(tot); uart_puts(" per-img="); pms(N?tot/(uint32_t)N:tot);
    uart_puts(" | tot_cyc="); print_dec((int)tot); uart_puts(" N="); print_dec(N); uart_puts("]\n");
    uart_puts("==== resF byte-exact: "); uart_puts(resF_ok==1?"PASS":"FAIL");
    uart_puts(" | hw==golden: "); print_dec(g_hwmatch); uart_puts("/"); print_dec(N);
    uart_puts(" | accuracy: "); print_dec(g_correct); uart_puts("/"); print_dec(N); uart_puts(" ====\n");
    sim_exit((resF_ok==1 && g_hwmatch==N)?0:1);
    for(;;){}
}
