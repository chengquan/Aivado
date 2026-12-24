//-----------------------------------------------------------------
// acc_downsample_unit.c -- ResNet downsample-block HARDWARE unit test (B2).
//   Proves the NEW convint8 capabilities on silicon: stride-2 3x3 conv, 1x1 stride-2 skip conv,
//   and res_add combining them. Reads "DSU1" blob @0x81000000 (models/downsample_unit_gen.py).
//     a    = ReLU(conv3x3_s2(x))           # main downsample
//     skip = conv1x1_s2(x)                  # skip project+downsample
//     out  = ReLU(conv3x3_s1(a) + skip)     # conv2 + res_add(skip)
//   Self-checks skip + out byte-for-byte vs golden. Uses a GENERALIZED run_ci8 (stride/ksize/pad)
//   reused by the full CIFAR-ResNet dispatch.
//-----------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;
#define BLOB_BASE 0x81000000u
#define A_SKIP    0x80100000u
#define A_A       0x80200000u
#define A_OUT     0x80300000u
#define C8_TOUT 8
#define C8_TIN  16
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift) ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }

// generalized convint8: k(Kx,Ky) stride(Sx,Sy) pad(Px,Py), optional INT8 res_add. res_base=0 -> plain.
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
    int to=50000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();
}

typedef struct {
    unsigned magic;                    // 0x44535531 "DSU1"
    unsigned CIN,COUT,H,W,HO,WO,S1,S2,SSK,resadd_relu;
    struct { unsigned off,len; } seg[6]; // x W1 W2 Wsk skip_gold out_gold
} dsu_hdr;

static int cmp_planes(uint32_t base,uint32_t gold,int C,int H,int W,const char*tag){
    int cgrp=((C+C8_POUT-1)/C8_POUT), total=cgrp*H*W*C8_POUT, shown=0;
    int ok=1;
    for(int b=0;b<total;b++){
        i8 hw=*(volatile i8*)(base+b), gv=*(volatile i8*)(gold+b);
        if(hw!=gv){ ok=0; if(shown<4){ uart_puts("  "); uart_puts(tag); uart_puts(" MISS @"); print_dec(b);
            uart_puts(" hw="); print_dec(hw); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); shown++; } }
    }
    return ok;
}

int main(void){
    uart_puts("\n==== Aivado downsample-block UNIT TEST (stride2 + 1x1 skip + res_add) ====\n");
    const volatile dsu_hdr *h=(const volatile dsu_hdr*)BLOB_BASE;
    if(h->magic!=0x44535531u){ uart_puts("[ERR] no DSU1 blob\n"); for(;;){} }
    int CIN=h->CIN,COUT=h->COUT,H=h->H,W=h->W,HO=h->HO,WO=h->WO,S1=h->S1,S2=h->S2,SSK=h->SSK,rr=h->resadd_relu;
    uint32_t x=BLOB_BASE+h->seg[0].off, W1=BLOB_BASE+h->seg[1].off, W2=BLOB_BASE+h->seg[2].off;
    uint32_t Wsk=BLOB_BASE+h->seg[3].off, skg=BLOB_BASE+h->seg[4].off, outg=BLOB_BASE+h->seg[5].off;
    uart_puts("CIN="); print_dec(CIN); uart_puts(" COUT="); print_dec(COUT);
    uart_puts(" "); print_dec(H); uart_puts("x"); print_dec(W); uart_puts("->"); print_dec(HO); uart_puts("x"); print_dec(WO); uart_puts("\n");

    run_ci8(x,   Wsk, A_SKIP, CIN, COUT, H, W, 1,1, 2,2, 0,0, SSK, 0, 0,      0);   // skip 1x1 s2
    run_ci8(x,   W1,  A_A,    CIN, COUT, H, W, 3,3, 2,2, 1,1, S1,  1, 0,      0);   // conv1 3x3 s2 +ReLU
    run_ci8(A_A, W2,  A_OUT,  COUT,COUT, HO,WO,3,3, 1,1, 1,1, S2,  0, A_SKIP, rr);  // conv2 + res_add(skip) +ReLU

    int skip_ok=cmp_planes(A_SKIP, skg, COUT, HO, WO, "skip");
    int out_ok =cmp_planes(A_OUT,  outg,COUT, HO, WO, "out");
    uart_puts("==== DOWNSAMPLE UNIT: skip="); uart_puts(skip_ok?"PASS":"FAIL");
    uart_puts(" out="); uart_puts(out_ok?"PASS":"FAIL");
    uart_puts(skip_ok&&out_ok ? "  => ALL PASS\n" : "  => FAIL\n");
    sim_exit((skip_ok&&out_ok)?0:1);
    for(;;){}
}
