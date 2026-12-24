//-----------------------------------------------------------------
// acc_miniresnet2.c -- "proper small" INT8 residual net on Aivado (CIFAR-100), all validated ops:
//   stem 3->C(+ReLU) -> POOL -> [c1a(+ReLU); c1b+res_add(+ReLU)] -> POOL -> [c2a; c2b+res_add(+ReLU)]
//   -> GAP -> FC(C->100) -> argmax.  convint8 (res_add on the 2nd conv of each block) + POOL maxpool.
//   Reads "MRN2" blob @0x81000000 (models/pack_miniresnet2.py). Self-checks img0 final block output
//   byte-for-byte vs golden + all predictions vs host golden.
//-----------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;

#define BLOB_BASE  0x81000000u
#define A_STEM     0x80100000u   // stem out 32x32xC
#define A_P1       0x80180000u   // pool1 out 16x16xC (block1 input + residual)
#define A_B1A      0x80200000u   // block1 conv1a out
#define A_B1       0x80280000u   // block1 out 16x16xC
#define A_P2       0x80300000u   // pool2 out 8x8xC (block2 input + residual)
#define A_B2A      0x80380000u   // block2 conv2a out
#define A_B2       0x80400000u   // block2 out 8x8xC (feeds GAP)

#define C8_TOUT 8
#define C8_TIN  16
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#define POOL_TOUT 8
#define POOL_PIX  (POOL_TOUT*1)
#define POOL_1D_DEP 16
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift)  ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }

static void run_ci8(uint32_t in_base,uint32_t wt_base,uint32_t out_base,
                    int CHIN,int CHOUT,int H,int W,int shift,int relu,uint32_t res_base,int res_relu){
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN, CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN), WT_BITS=3*3*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int WOUT=W, HOUT=H;
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, W); CONVI8_WR(HIN, H); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0); CONVI8_WR(ACT, CI_REG16(relu,shift));
    CONVI8_WR(PAD, 0x101); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, 0x303);
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, res_base); CONVI8_WR(POST_RELU, res_relu);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*W*H); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*W); CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);
    CONVI8_WR(LAUNCH, res_base ? 0x51Fu : 0x11Fu); CONVI8_START(CONVI8_SUBFUNC_CONV);
    int to=50000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();
}

// 2x2 s2 maxpool (exact tiling from acc_mnist_int8.c run_pool, out_base parameterized)
static void run_pool2(uint32_t in_base,uint32_t out_base,int CHIN,int H,int W){
    int KX=2,KY=2,SX=2,SY=2,PX=0,PY=0,P_left=PX,P_up=PY,P_right=0,P_down=0;
    int WOUT=(W+2*PX-KX)/SX+1, HOUT=(H+2*PY-KY)/SY+1;
    int overlap_x=KX-SX, overlap_y=KY-SY;
    int max_ow=(POOL_1D_DEP-KX)/SX+1;
    int split_w=(WOUT+max_ow-1)/max_ow;
    int fwo,fwi,mwo,mwi,lwo,lwi;
    if(split_w==1){ fwo=WOUT; fwi=W; } else { fwo=max_ow; fwi=(fwo-1)*SX+KX-P_left; }
    mwo=max_ow; mwi=max_ow*SX+overlap_x;
    if((WOUT-fwo)%mwo==0){ split_w=(WOUT-fwo)/mwo+1; lwo=mwo; }
    else                 { split_w=(WOUT-fwo)/mwo+2; lwo=(WOUT-fwo)%mwo; }
    if(split_w==1){ lwi=fwi; lwo=fwo; } else { lwi=W-fwi+overlap_x-(split_w-2)*(mwi-overlap_x); }
    int m1=mwo*KX, f1=fwo*KX-P_left, l1;
    if(lwi>=(KX+(lwo-1)*SX)){ l1=lwo*KX; P_right=0; }
    else { P_right=(KX+(lwo-1)*SX)-lwi-(split_w==1?P_left:0); l1=lwo*KX-P_right; }
    int split_h=HOUT, fhi=KY-P_up, mhi=KY, lhi=H-fhi+KY-SY-(split_h-2)*SY;
    if(lhi>mhi) lhi=mhi;
    dcache_flush();
    POOL_WR(IN_BASE, in_base); POOL_WR(IN_SURFACE_STRIDE, POOL_PIX*W*H); POOL_WR(IN_LINE_STRIDE, POOL_PIX*W);
    POOL_WR(OUT_BASE, out_base); POOL_WR(OUT_SURFACE_STRIDE, POOL_PIX*WOUT*HOUT); POOL_WR(OUT_LINE_STRIDE, POOL_PIX*WOUT);
    POOL_WR(CH_DIV_TOUT, (CHIN+POOL_TOUT-1)/POOL_TOUT);
    POOL_WR(H_OUT, HOUT);
    POOL_WR(KERNEL, ACC_FLD(POOL_KX, KX) | ACC_FLD(POOL_SX, SX));
    POOL_WR(PAD, ACC_FLD(POOL_P_LEFT, P_left) | ACC_FLD(POOL_P_UP, P_up) | ACC_FLD(POOL_P_DOWN, P_down) | ACC_FLD(POOL_P_RIGHT, P_right));
    POOL_WR(WIDTH_IN, ACC_FLD(POOL_FIRST_WIDTH_IN, fwi) | ACC_FLD(POOL_MIDDLE_WIDTH_IN, mwi)); POOL_WR(LAST_WIDTH_IN, lwi);
    POOL_WR(WIDTH_OUT, ACC_FLD(POOL_FIRST_WIDTH_OUT, fwo) | ACC_FLD(POOL_MIDDLE_WIDTH_OUT, mwo)); POOL_WR(LAST_WIDTH_OUT, lwo);
    POOL_WR(RD1D, ACC_FLD(POOL_FIRST_1D_RD_NUM, f1) | ACC_FLD(POOL_MIDDLE_1D_RD_NUM, m1) | ACC_FLD(POOL_LAST_1D_RD_NUM, l1));
    POOL_WR(SPLIT, ACC_FLD(POOL_SPLIT_W_NUM, split_w) | ACC_FLD(POOL_SPLIT_H_NUM, split_h)); POOL_WR(HEIGHT_IN, ACC_FLD(POOL_FIRST_HEIGHT_IN, fhi) | ACC_FLD(POOL_MIDDLE_HEIGHT_IN, mhi)); POOL_WR(LAST_HEIGHT_IN, lhi);
    POOL_WR(OVERLAP, ACC_FLD(POOL_OVERLAP_X, overlap_x) | ACC_FLD(POOL_OVERLAP_Y, overlap_y));
    
    POOL_WR(OUT_BITS, 1); POOL_START(POOL_SUBFUNC_MAX);
    int to=20000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=POOL_DONE();
    if(to<=0){ uart_puts("[pool TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();
}

typedef struct {
    unsigned magic;                       // 0x4D524E32 "MRN2"
    unsigned N, C, NCLS, CHIN_stem, H, W, sh0, sh1, sh2, sh3, sh4, GSH, resadd_relu;
    struct { unsigned off, len; } seg[10]; // w_stem w1a w1b w2a w2b w_fc testx testy gold_pred gold_resF
} mrn2_hdr;

int main(void){
    uart_puts("\n==== Aivado MiniResNet2 INT8 (CIFAR-100, pool+2 res blocks) ====\n");
    const volatile mrn2_hdr *hd=(const volatile mrn2_hdr*)BLOB_BASE;
    if(hd->magic!=0x4D524E32u){ uart_puts("[ERR] no MRN2 blob\n"); for(;;){} }
    int N=hd->N, C=hd->C, NCLS=hd->NCLS, H=hd->H, W=hd->W, GSH=hd->GSH, rr=hd->resadd_relu;
    int shS=hd->sh0, sh1a=hd->sh1, sh1b=hd->sh2, sh2a=hd->sh3, sh2b=hd->sh4;
    uint32_t ws=BLOB_BASE+hd->seg[0].off, w1a=BLOB_BASE+hd->seg[1].off, w1b=BLOB_BASE+hd->seg[2].off;
    uint32_t w2a=BLOB_BASE+hd->seg[3].off, w2b=BLOB_BASE+hd->seg[4].off, wfc=BLOB_BASE+hd->seg[5].off;
    uint32_t testx=BLOB_BASE+hd->seg[6].off, testy=BLOB_BASE+hd->seg[7].off;
    uint32_t gpred=BLOB_BASE+hd->seg[8].off, gresF=BLOB_BASE+hd->seg[9].off;
    int H2=H/2, H4=H/4;                     // 32 -> 16 -> 8
    int img_bytes=2*H*W*C8_POUT;            // stem input padded to 16 ch
    int cgrp=((C+C8_POUT-1)/C8_POUT);
    uart_puts("N="); print_dec(N); uart_puts(" C="); print_dec(C);
    uart_puts(" sh="); print_dec(shS); uart_puts(","); print_dec(sh1a); uart_puts(","); print_dec(sh1b);
    uart_puts(","); print_dec(sh2a); uart_puts(","); print_dec(sh2b);
    uart_puts(" GSH="); print_dec(GSH); uart_puts(" final="); print_dec(H4); uart_puts("x"); print_dec(H4); uart_puts("\n");

    int correct=0, hw_match=0, resF_ok=-1;
    static int gap[128];
    for(int n=0;n<N;n++){
        uint32_t img=testx+(unsigned)n*img_bytes;
        run_ci8(img,  ws,  A_STEM, 16, C, H,  W,  shS,  1, 0,     0);   // stem 32x32
        run_pool2(A_STEM, A_P1, C, H, W);                              // -> 16x16
        run_ci8(A_P1, w1a, A_B1A, C, C, H2, H2, sh1a, 1, 0,     0);
        run_ci8(A_B1A,w1b, A_B1,  C, C, H2, H2, sh1b, 0, A_P1,  rr);   // block1
        run_pool2(A_B1, A_P2, C, H2, H2);                             // -> 8x8
        run_ci8(A_P2, w2a, A_B2A, C, C, H4, H4, sh2a, 1, 0,     0);
        run_ci8(A_B2A,w2b, A_B2,  C, C, H4, H4, sh2b, 0, A_P2,  rr);   // block2

        if(n==0){
            int ok=1, total=cgrp*H4*H4*C8_POUT;
            for(int b=0;b<total;b++){
                i8 hwv=*(volatile i8*)(A_B2+b), gv=*(volatile i8*)(gresF+b);
                if(hwv!=gv){ if(ok){ uart_puts("  resF MISS @"); print_dec(b);
                    uart_puts(" hw="); print_dec(hwv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); } ok=0; }
            }
            resF_ok=ok;
        }
        for(int c=0;c<C;c++){
            int sum=0;
            for(int y=0;y<H4;y++) for(int x=0;x<H4;x++)
                sum += *(volatile i8*)(A_B2 + (((unsigned)(c/C8_POUT)*H4*H4 + y*H4 + x)*C8_POUT + (c%C8_POUT)));
            gap[c]=sum>>GSH;
        }
        int best=0, bestv=-2000000000;
        for(int cls=0;cls<NCLS;cls++){
            int lg=0; for(int c=0;c<C;c++) lg += (int)(*(volatile i8*)(wfc+(unsigned)cls*C+c))*gap[c];
            if(lg>bestv){ bestv=lg; best=cls; }
        }
        int truth=*(volatile int*)(testy+(unsigned)n*4), gp=*(volatile int*)(gpred+(unsigned)n*4);
        if(best==truth) correct++;
        if(best==gp) hw_match++;
        uart_puts("img "); print_dec(n); uart_puts(": pred="); print_dec(best);
        uart_puts(" gold="); print_dec(gp); uart_puts(" truth="); print_dec(truth);
        uart_puts(best==gp?" [hw==gold]":" [DIFF]"); uart_puts("\n");
    }
    uart_puts("==== resF byte-exact: "); uart_puts(resF_ok==1?"PASS":"FAIL");
    uart_puts(" | hw==golden: "); print_dec(hw_match); uart_puts("/"); print_dec(N);
    uart_puts(" | accuracy: "); print_dec(correct); uart_puts("/"); print_dec(N); uart_puts(" ====\n");
    sim_exit((resF_ok==1 && hw_match==N) ? 0 : 1);
    for(;;){}
}
