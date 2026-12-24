//-----------------------------------------------------------------
// acc_miniresnet.c -- minimal INT8 residual net on the Aivado accelerator (CIFAR-100).
//   stem conv3x3(3->C,+ReLU) -> block[ conv3x3(C->C,+ReLU); conv3x3(C->C)+res_add(stem)+ReLU ]
//   -> GAP -> FC(C->100) -> argmax.  convint8 does all 3 convs (stem padded to CHIN=16);
//   the block's 2nd conv uses hardware res_add (RESADD_BASE=RES_BASE, LAUNCH=0x51F). GAP+FC on CPU.
//
//   Reads "MRN1" blob @0x81000000 (models/pack_miniresnet.py). Self-checks:
//     (1) img0 block-output feature byte-for-byte vs golden  (hardware conv/res path)
//     (2) all-image predictions vs host golden               (hw == golden)
//   flow: send_image --load miniresnet.bin@0x81000000 --load acc_miniresnet.bin@0x80000000 --go
//-----------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;

#define BLOB_BASE  0x81000000u
#define A_STEM     0x80100000u   // stem output h (also the residual)
#define A_C1       0x80280000u   // block conv1 output a
#define A_C2       0x80400000u   // block conv2 output r

#define C8_TOUT 8
#define C8_TIN  16
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift)  ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )

static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }

// one convint8 conv (k3 p1 s1), optional INT8 residual add. res_base=0 -> plain conv.
static void run_ci8(uint32_t in_base,uint32_t wt_base,uint32_t out_base,
                    int CHIN,int CHOUT,int H,int W,int shift,int relu,
                    uint32_t res_base,int res_relu){
    int CHIN_PAD  = ((CHIN + C8_TIN -1)/C8_TIN )*C8_TIN;
    int CHOUT_PAD = ((CHOUT+ C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN = ((CHIN + C8_TIN -1)/C8_TIN);
    int WT_BITS = 3*3*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int WOUT=W, HOUT=H;
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, W); CONVI8_WR(HIN, H); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0);
    CONVI8_WR(ACT, CI_REG16(relu,shift));
    
    CONVI8_WR(PAD, 0x101); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, 0x303);
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0);
    CONVI8_WR(RESADD_BASE, res_base); CONVI8_WR(POST_RELU, res_relu);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*W*H); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*W);
    CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);
    CONVI8_WR(LAUNCH, res_base ? 0x51Fu : 0x11Fu); CONVI8_START(CONVI8_SUBFUNC_CONV);
    int to=50000000; uint32_t rd=0;
    while(rd!=1 && --to>0) rd=CONVI8_DONE();
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();
}

typedef struct {
    unsigned magic;                       // 0x4D524E31 "MRN1"
    unsigned N, C, NCLS, CHIN_stem, H, W, s_stem, s1, s2, resadd_relu, gap_shift;
    struct { unsigned off, len; } seg[8];  // w_stem w1 w2 w_fc testx testy gold_pred gold_res0
} mrn_hdr;

int main(void){
    uart_puts("\n==== Aivado MiniResNet INT8 (CIFAR-100, HW conv+res_add) ====\n");
    const volatile mrn_hdr *hd = (const volatile mrn_hdr*)BLOB_BASE;
    if(hd->magic != 0x4D524E31u){ uart_puts("[ERR] no MRN1 blob @0x81000000\n"); for(;;){} }
    int N=hd->N, C=hd->C, NCLS=hd->NCLS, H=hd->H, W=hd->W;
    int s_stem=hd->s_stem, s1=hd->s1, s2=hd->s2, resadd_relu=hd->resadd_relu, gsh=hd->gap_shift;
    uint32_t ws=BLOB_BASE+hd->seg[0].off, w1=BLOB_BASE+hd->seg[1].off, w2=BLOB_BASE+hd->seg[2].off;
    uint32_t wfc=BLOB_BASE+hd->seg[3].off, testx=BLOB_BASE+hd->seg[4].off;
    uint32_t testy=BLOB_BASE+hd->seg[5].off, gpred=BLOB_BASE+hd->seg[6].off, gres0=BLOB_BASE+hd->seg[7].off;
    int img_bytes = 2*H*W*C8_POUT;        // images padded to 16 ch -> 2 groups
    int cgrp = ((C+C8_POUT-1)/C8_POUT);   // channel groups of the feature/output
    uart_puts("N="); print_dec(N); uart_puts(" C="); print_dec(C); uart_puts(" NCLS="); print_dec(NCLS);
    uart_puts(" "); print_dec(H); uart_puts("x"); print_dec(W);
    uart_puts(" shifts="); print_dec(s_stem); uart_puts(","); print_dec(s1); uart_puts(","); print_dec(s2);
    uart_puts("\n");

    int correct=0, hw_match=0, res0_ok=-1;
    static int gap[128];
    for(int n=0; n<N; n++){
        uint32_t img = testx + (unsigned)n*img_bytes;
        run_ci8(img,  ws, A_STEM, 16, C, H, W, s_stem, 1, 0,       0);           // stem
        run_ci8(A_STEM, w1, A_C1,  C, C, H, W, s1,     1, 0,       0);           // block conv1
        run_ci8(A_C1,   w2, A_C2,  C, C, H, W, s2,     0, A_STEM,  resadd_relu); // conv2 + res_add(h)

        // img0: byte-exact check of the block output vs golden
        if(n==0){
            int ok=1, total=cgrp*H*W*C8_POUT;
            for(int b=0;b<total;b++){
                i8 hwv=*(volatile i8*)(A_C2+b), gv=*(volatile i8*)(gres0+b);
                if(hwv!=gv){ if(ok){ uart_puts("  res0 MISS @"); print_dec(b);
                    uart_puts(" hw="); print_dec(hwv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); } ok=0; }
            }
            res0_ok = ok;
        }
        // GAP (sum>>gsh) + FC (CPU) + argmax
        for(int c=0;c<C;c++){
            int sum=0;
            for(int h=0;h<H;h++) for(int w=0;w<W;w++)
                sum += *(volatile i8*)(A_C2 + (((unsigned)(c/C8_POUT)*H*W + h*W + w)*C8_POUT + (c%C8_POUT)));
            gap[c] = sum >> gsh;
        }
        int best=0, bestv=-2000000000;
        for(int cls=0; cls<NCLS; cls++){
            int lg=0;
            for(int c=0;c<C;c++) lg += (int)(*(volatile i8*)(wfc + (unsigned)cls*C + c)) * gap[c];
            if(lg>bestv){ bestv=lg; best=cls; }
        }
        int truth=*(volatile int*)(testy + (unsigned)n*4);
        int gp   =*(volatile int*)(gpred + (unsigned)n*4);
        if(best==truth) correct++;
        if(best==gp)    hw_match++;
        uart_puts("img "); print_dec(n); uart_puts(": pred="); print_dec(best);
        uart_puts(" gold="); print_dec(gp); uart_puts(" truth="); print_dec(truth);
        uart_puts(best==gp?" [hw==gold]":" [DIFF]"); uart_puts("\n");
    }
    uart_puts("==== res0 byte-exact: "); uart_puts(res0_ok==1?"PASS":"FAIL");
    uart_puts(" | hw==golden: "); print_dec(hw_match); uart_puts("/"); print_dec(N);
    uart_puts(" | accuracy: "); print_dec(correct); uart_puts("/"); print_dec(N); uart_puts(" ====\n");
    sim_exit((res0_ok==1 && hw_match==N) ? 0 : 1);
    for(;;){}
}
