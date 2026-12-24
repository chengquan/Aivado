//-----------------------------------------------------------------
// acc_r20meas.c -- full CIFAR-100 ResNet-20 on Aivado (convint8 any stride/kernel + res_add).
//   stem 3->16 | 9 basic blocks (widths 16/32/64, downsample at l2b0/l3b0 via 1x1 s2 skip)
//   | GAP -> FC(64->100) -> argmax.  Reads "R20B" blob @0x81000000 (models/pack_resnet20.py).
//   Self-checks img0 final feature byte-for-byte vs golden + all predictions vs host golden.
//-----------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;
#define BLOB_BASE 0x81000000u
#define HBUF0 0x80100000u
#define HBUF1 0x80200000u
#define A_A   0x80300000u
#define A_SKIP 0x80400000u
#define C8_TOUT 32           /* Tout16 基线 */
#define C8_TIN  32
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift) ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }
// ---- PROF: measure accelerator (convint8) vs CPU (gap+fc+argmax) time ----
#ifndef CYC_PER_MS
#define CYC_PER_MS 25000u
#endif
static inline uint32_t prof_now(void){ uint32_t c; __asm__ volatile("csrr %0,0xc00":"=r"(c)); return c; }
static void pms(uint32_t cyc){ print_dec((int)(cyc/CYC_PER_MS)); uart_puts("ms"); }
#ifdef PROF
static uint32_t p_conv,p_setup,p_fence;
#define PB(v) uint32_t v=prof_now()
#define PE(a,v) a+=prof_now()-v
#else
#define PB(v)
#define PE(a,v)
#endif

static uint32_t g_lat[24]; static int g_li;                 // MEAS per-layer wall cycles (mcycle)
static int g_ideal[24], g_cin[24], g_cout[24];              // MEAS ideal(padded) cyc + real cin/cout for util
static void run_ci8(uint32_t in_base,uint32_t wt_base,uint32_t out_base,int CHIN,int CHOUT,
                    int Hin,int Win,int Kx,int Ky,int Sx,int Sy,int Px,int Py,int shift,int relu,
                    uint32_t res_base,int res_relu){
    uint32_t _lt0=prof_now();                               // MEAS per-conv start
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN, CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN), WT_BITS=Kx*Ky*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int HOUT=(Hin+2*Py-Ky)/Sy+1, WOUT=(Win+2*Px-Kx)/Sx+1;
    PB(_s);
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, Win); CONVI8_WR(HIN, Hin); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0); CONVI8_WR(ACT, CI_REG16(relu,shift));
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, Py) | ACC_FLD(CONVI8_PX, Px)); CONVI8_WR(STRIDE, ACC_FLD(CONVI8_SX, Sx) | ACC_FLD(CONVI8_SY, Sy)); CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, Kx) | ACC_FLD(CONVI8_KY, Ky));
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, res_base); CONVI8_WR(POST_RELU, res_relu);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*Win*Hin); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*Win); CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);
    CONVI8_WR(LAUNCH, res_base ? 0x51Fu : 0x11Fu); CONVI8_START(CONVI8_SUBFUNC_CONV);
    PE(p_setup,_s);
    PB(_c); int to=80000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=CONVI8_DONE(); PE(p_conv,_c);
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
    PB(_f); dcache_invalidate(); PE(p_fence,_f);
    // MEAS per-layer: wall cycles + ideal compute cycles (tiles_in*tiles_out*K2*Hout*Wout)
    g_lat[g_li] += prof_now()-_lt0;
    g_ideal[g_li] = (CHIN_PAD/C8_TIN)*(CHOUT_PAD/C8_POUT)*Kx*Ky*HOUT*WOUT;
    g_cin[g_li]=CHIN; g_cout[g_li]=CHOUT;
    g_li++;
}

typedef struct {
    unsigned magic;                 // 0x52323042 "R20B"
    unsigned N, NCLS, GSH;
    unsigned sh[28];                // stem + 9 blocks*(c1,c2,dn)
    struct { unsigned off, len; } seg[26];
} r20_hdr;

// block metadata: cin, cout, stride, has_down, Hin (input spatial)
static const int BLK[9][5] = {
    {16,16,1,0,32},{16,16,1,0,32},{16,16,1,0,32},
    {16,32,2,1,32},{32,32,1,0,16},{32,32,1,0,16},
    {32,64,2,1,16},{64,64,1,0,8},{64,64,1,0,8}
};

int main(void){
    uart_puts("\n==== Aivado ResNet-20 INT8 (CIFAR-100, full net on accel) ====\n");
    const volatile r20_hdr *hd=(const volatile r20_hdr*)BLOB_BASE;
    if(hd->magic!=0x52323042u){ uart_puts("[ERR] no R20B blob\n"); for(;;){} }
    int N=hd->N, NCLS=hd->NCLS, GSH=hd->GSH;
    uint32_t seg[26]; for(int i=0;i<26;i++) seg[i]=BLOB_BASE+hd->seg[i].off;
    uint32_t wfc=seg[21], testx=seg[22], testy=seg[23], gpred=seg[24], gresF=seg[25];
    int img_bytes=((16+C8_POUT-1)/C8_POUT)*C8_POUT*32*32;  // 打包图像=16 padded通道×32×32(与 pack_planes cpad 一致;组数按 C8_POUT 算,不写死 Tout8 的 2 组(写死时 Tout16 会翻倍读错图))
    uart_puts("N="); print_dec(N); uart_puts(" NCLS="); print_dec(NCLS); uart_puts(" GSH="); print_dec(GSH); uart_puts("\n");

    int correct=0, hw_match=0, resF_ok=-1;
    static int gap[128];
    uint32_t g_conv=0, g_post=0;                 // MEAS: clean phase split (mcycle boundaries)
#ifdef PROF
    uint32_t _tot0=prof_now();
#endif
    for(int n=0;n<N;n++){
        uint32_t _mc0=prof_now();                // MEAS conv-phase start
        g_li=0;                                  // MEAS reset per-layer index each image
        uint32_t img=testx+(unsigned)n*img_bytes;
        run_ci8(img, seg[0], HBUF0, 16, 16, 32,32, 3,3, 1,1, 1,1, hd->sh[0], 1, 0, 0);  // stem
        uint32_t h=HBUF0; int cur=0, si=1;
        for(int k=0;k<9;k++){
            int cin=BLK[k][0],cout=BLK[k][1],st=BLK[k][2],hasd=BLK[k][3],Hin=BLK[k][4];
            int Hout=Hin/st;
            int sc1=hd->sh[1+3*k], sc2=hd->sh[2+3*k], sdn=hd->sh[3+3*k];
            uint32_t hout=(cur==0)?HBUF1:HBUF0;
            uint32_t wc1=seg[si++], wc2=seg[si++];
            uint32_t res;
            if(hasd){ uint32_t wdn=seg[si++];
                run_ci8(h, wdn, A_SKIP, cin, cout, Hin,Hin, 1,1, st,st, 0,0, sdn, 0, 0, 0); res=A_SKIP; }
            else res=h;
            run_ci8(h,   wc1, A_A,  cin,  cout, Hin, Hin, 3,3, st,st, 1,1, sc1, 1, 0,   0);
            run_ci8(A_A, wc2, hout, cout, cout, Hout,Hout,3,3, 1,1, 1,1, sc2, 0, res, 1);
            h=hout; cur^=1;
        }
        g_conv += prof_now()-_mc0;               // MEAS conv-phase end (setup+wait+fence, all 21 convs)
        // h is 8x8x64. img0 byte-exact check vs golden
        if(n==0){
            int total=(64/C8_POUT)*8*8*C8_POUT, ok=1, shown=0;
            for(int b=0;b<total;b++){ i8 hv=*(volatile i8*)(h+b), gv=*(volatile i8*)(gresF+b);
                if(hv!=gv){ ok=0; if(shown<4){ uart_puts("  resF MISS @"); print_dec(b);
                    uart_puts(" hw="); print_dec(hv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); shown++; } } }
            resF_ok=ok;
        }
        // GAP: WORD reads (one uint32 = 4 int8) instead of 4096 single-byte volatile DDR
        //   round-trips. This CPU has no data cache (contiguous reads give no gain; conv-orchestration
        //   PROF~0), so the win is 4x fewer DDR transactions, not caching. h is coherent after the last
        //   conv's dcache_invalidate. Pixel-major: 32 channels/pixel = 8 aligned words. Same sum -> bit-exact.
        uint32_t _mp0=prof_now();                // MEAS post-phase start (GAP + FC + argmax)
        int gsum[64]; for(int c=0;c<64;c++) gsum[c]=0;
        for(int g=0; g<64/C8_POUT; g++)
            for(int pix=0; pix<64; pix++){
                const volatile uint32_t *pw=(const volatile uint32_t*)(h + ((unsigned)g*64 + pix)*C8_POUT);
                int base=g*C8_POUT;
                for(int wi=0; wi<C8_POUT/4; wi++){ uint32_t w=pw[wi]; int b=base+wi*4;
                    gsum[b]+=(int)(i8)(w&0xFF); gsum[b+1]+=(int)(i8)((w>>8)&0xFF);
                    gsum[b+2]+=(int)(i8)((w>>16)&0xFF); gsum[b+3]+=(int)(i8)((w>>24)&0xFF); }
            }
        for(int c=0;c<64;c++) gap[c]=gsum[c]>>GSH;
        int best=0, bestv=-2000000000;
        for(int cls=0;cls<NCLS;cls++){ int lg=0;
            const volatile uint32_t *ww=(const volatile uint32_t*)(wfc+(unsigned)cls*64);  // 64 int8 = 16 words
            for(int wi=0; wi<16; wi++){ uint32_t w=ww[wi]; int c=wi*4;
                lg += (int)(i8)(w&0xFF)*gap[c] + (int)(i8)((w>>8)&0xFF)*gap[c+1]
                    + (int)(i8)((w>>16)&0xFF)*gap[c+2] + (int)(i8)((w>>24)&0xFF)*gap[c+3]; }
            if(lg>bestv){ bestv=lg; best=cls; } }
        g_post += prof_now()-_mp0;               // MEAS post-phase end
        int truth=*(volatile int*)(testy+(unsigned)n*4), gp=*(volatile int*)(gpred+(unsigned)n*4);
        if(best==truth) correct++;
        if(best==gp) hw_match++;
#ifndef PROF
        uart_puts("img "); print_dec(n); uart_puts(": pred="); print_dec(best);
        uart_puts(" gold="); print_dec(gp); uart_puts(" truth="); print_dec(truth);
        uart_puts(best==gp?" [hw==gold]":" [DIFF]"); uart_puts("\n");
#endif
    }
#ifdef PROF
    { uint32_t acc=p_setup+p_conv+p_fence, tot=prof_now()-_tot0, cpu=(tot>acc)?(tot-acc):0;
      uart_puts("\n[PROF ResNet-20 N="); print_dec(N); uart_puts(" tot="); pms(tot);
      uart_puts(" per-img="); pms(N?tot/(uint32_t)N:tot);
      uart_puts(" || ACC-op "); print_dec((int)((unsigned long long)acc*100/(tot?tot:1))); uart_puts("%: setup="); pms(p_setup);
      uart_puts(" conv-wait="); pms(p_conv); uart_puts(" fence="); pms(p_fence);
      uart_puts(" || CPU(gap+fc+argmax) "); print_dec((int)((unsigned long long)cpu*100/(tot?tot:1))); uart_puts("%="); pms(cpu); uart_puts("]\n");
      uart_puts("[TCLKRAW acc_cyc="); print_dec((int)acc); uart_puts(" tot_cyc="); print_dec((int)tot);
      uart_puts(" N="); print_dec(N); uart_puts(" | latency=acc_cyc/N/100MHz(bit已验100.1MHz)]\n"); }
#endif
    // MEAS: clean phase split (mcycle boundaries, immune to sub-counter corruption)
    uart_puts("[MEAS conv-phase="); print_dec((int)(g_conv/(unsigned)N)); uart_puts("cyc/img (");
    pms(g_conv/(unsigned)N); uart_puts(")  post-phase="); print_dec((int)(g_post/(unsigned)N));
    uart_puts("cyc/img ("); pms(g_post/(unsigned)N); uart_puts(")  N="); print_dec(N); uart_puts("]\n");
    // MEAS per-layer roofline: L | cin->cout | wall_cyc | ideal(padded)_cyc | util% (real/padded MACs)
    uart_puts("[ROOFLINE per-layer (avg/img): L cin>cout wall ideal util%]\n");
    { uint32_t sw=0; int si=0;
      for(int k=0;k<g_li;k++){
        int wall=(int)(g_lat[k]/(unsigned)N); sw+=g_lat[k]/(unsigned)N; si+=g_ideal[k];
        int cinp=((g_cin[k]+31)/32)*32, coutp=((g_cout[k]+31)/32)*32;
        int util=(int)((long long)g_cin[k]*g_cout[k]*100/((long long)cinp*coutp));
        uart_puts(" L"); print_dec(k); uart_puts(" "); print_dec(g_cin[k]); uart_puts(">");
        print_dec(g_cout[k]); uart_puts(" wall="); print_dec(wall); uart_puts(" ideal=");
        print_dec(g_ideal[k]); uart_puts(" util="); print_dec(util); uart_puts("%\n");
      }
      uart_puts("[ROOFLINE sum wall="); print_dec((int)sw); uart_puts(" sum ideal(padded)=");
      print_dec(si); uart_puts(" | array-eff=ideal/wall="); print_dec((int)((long long)si*100/(sw?sw:1)));
      uart_puts("%]\n");
    }
    uart_puts("==== resF byte-exact: "); uart_puts(resF_ok==1?"PASS":"FAIL");
    uart_puts(" | hw==golden: "); print_dec(hw_match); uart_puts("/"); print_dec(N);
    uart_puts(" | accuracy: "); print_dec(correct); uart_puts("/"); print_dec(N); uart_puts(" ====\n");
    sim_exit((resF_ok==1 && hw_match==N)?0:1);
    for(;;){}
}
