//-----------------------------------------------------------------
// acc_vgg16.c -- VGG-16 CIFAR-100 on Aivado. 13 conv (auto-tiled when weights>128KB) + 5 maxpool
//   + GAP + FC(512->100) -> argmax. Reads "VGG1" blob @0x81000000 (models/pack_vgg16.py).
//   Self-checks img0 final 1x1x512 feature byte-exact + all preds vs host golden.
//-----------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;
#define BLOB_BASE 0x81000000u
#define HBUF0 0x80100000u
#define HBUF1 0x80300000u
#define C8_TOUT 8
#define C8_TIN  16
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#define POOL_TOUT 8
#define POOL_PIX  (POOL_TOUT*1)
#define POOL_1D_DEP 16
#define WT_CACHE_BYTES 131072
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift) ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }

static void run_ci8(uint32_t in_base,uint32_t wt_base,uint32_t out_base,int CHIN,int CHOUT,
                    int Hin,int Win,int Kx,int Ky,int Sx,int Sy,int Px,int Py,int shift,int relu){
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN, CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN), WT_BITS=Kx*Ky*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int HOUT=(Hin+2*Py-Ky)/Sy+1, WOUT=(Win+2*Px-Kx)/Sx+1;
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, Win); CONVI8_WR(HIN, Hin); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0); CONVI8_WR(ACT, CI_REG16(relu,shift));
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, Py) | ACC_FLD(CONVI8_PX, Px)); CONVI8_WR(STRIDE, ACC_FLD(CONVI8_SX, Sx) | ACC_FLD(CONVI8_SY, Sy)); CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, Kx) | ACC_FLD(CONVI8_KY, Ky));
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*Win*Hin); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*Win); CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);
    CONVI8_WR(LAUNCH, 0x11Fu); CONVI8_START(CONVI8_SUBFUNC_CONV);
    int to=200000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();
}
// 3x3 s1 p1 conv, auto CHout-tiled when full weights exceed the cache
static void run_conv(uint32_t in,uint32_t wt,uint32_t out,int CHIN,int CHOUT,int H,int W,int shift){
    int CHIN_DT=(CHIN+C8_TIN-1)/C8_TIN, per_cog=CHIN_DT*(C8_TIN/C8_TOUT)*3*3*C8_TOUT*C8_TOUT;
    int full=(CHOUT/C8_TOUT)*per_cog;
    if(full<=WT_CACHE_BYTES){ run_ci8(in,wt,out,CHIN,CHOUT,H,W,3,3,1,1,1,1,shift,1); return; }
    int group_out=C8_POUT*H*W, batch=(WT_CACHE_BYTES/per_cog)*C8_TOUT;
    if(batch<C8_TOUT) batch=C8_TOUT;
    for(int co0=0;co0<CHOUT;co0+=batch){
        int cnt=(co0+batch<=CHOUT)?batch:(CHOUT-co0);
        run_ci8(in, wt+(unsigned)(co0/C8_TOUT)*per_cog, out+(unsigned)(co0/C8_TOUT)*group_out,
                CHIN, cnt, H,W, 3,3, 1,1, 1,1, shift, 1);
    }
}
// 2x2 s2 maxpool (from acc_mnist run_pool, out_base param)
static void run_pool(uint32_t in_base,uint32_t out_base,int CHIN,int H,int W){
    int KX=2,KY=2,SX=2,SY=2,P_left=0,P_up=0,P_right=0,P_down=0;
    int WOUT=(W-KX)/SX+1, HOUT=(H-KY)/SY+1, overlap_x=KX-SX, overlap_y=KY-SY;
    int max_ow=(POOL_1D_DEP-KX)/SX+1, split_w=(WOUT+max_ow-1)/max_ow;
    int fwo,fwi,mwo,mwi,lwo,lwi;
    if(split_w==1){ fwo=WOUT; fwi=W; } else { fwo=max_ow; fwi=(fwo-1)*SX+KX-P_left; }
    mwo=max_ow; mwi=max_ow*SX+overlap_x;
    if((WOUT-fwo)%mwo==0){ split_w=(WOUT-fwo)/mwo+1; lwo=mwo; } else { split_w=(WOUT-fwo)/mwo+2; lwo=(WOUT-fwo)%mwo; }
    if(split_w==1){ lwi=fwi; lwo=fwo; } else { lwi=W-fwi+overlap_x-(split_w-2)*(mwi-overlap_x); }
    int m1=mwo*KX, f1=fwo*KX-P_left, l1;
    if(lwi>=(KX+(lwo-1)*SX)){ l1=lwo*KX; P_right=0; } else { P_right=(KX+(lwo-1)*SX)-lwi-(split_w==1?P_left:0); l1=lwo*KX-P_right; }
    int split_h=HOUT, fhi=KY-P_up, mhi=KY, lhi=H-fhi+KY-SY-(split_h-2)*SY; if(lhi>mhi) lhi=mhi;
    dcache_flush();
    POOL_WR(IN_BASE, in_base); POOL_WR(IN_SURFACE_STRIDE, POOL_PIX*W*H); POOL_WR(IN_LINE_STRIDE, POOL_PIX*W);
    POOL_WR(OUT_BASE, out_base); POOL_WR(OUT_SURFACE_STRIDE, POOL_PIX*WOUT*HOUT); POOL_WR(OUT_LINE_STRIDE, POOL_PIX*WOUT);
    POOL_WR(CH_DIV_TOUT, (CHIN+POOL_TOUT-1)/POOL_TOUT); POOL_WR(H_OUT, HOUT);
    POOL_WR(KERNEL, ACC_FLD(POOL_KX, KX) | ACC_FLD(POOL_SX, SX)); POOL_WR(PAD, ACC_FLD(POOL_P_LEFT, P_left) | ACC_FLD(POOL_P_UP, P_up) | ACC_FLD(POOL_P_DOWN, P_down) | ACC_FLD(POOL_P_RIGHT, P_right));
    POOL_WR(WIDTH_IN, ACC_FLD(POOL_FIRST_WIDTH_IN, fwi) | ACC_FLD(POOL_MIDDLE_WIDTH_IN, mwi)); POOL_WR(LAST_WIDTH_IN, lwi); POOL_WR(WIDTH_OUT, ACC_FLD(POOL_FIRST_WIDTH_OUT, fwo) | ACC_FLD(POOL_MIDDLE_WIDTH_OUT, mwo)); POOL_WR(LAST_WIDTH_OUT, lwo);
    POOL_WR(RD1D, ACC_FLD(POOL_FIRST_1D_RD_NUM, f1) | ACC_FLD(POOL_MIDDLE_1D_RD_NUM, m1) | ACC_FLD(POOL_LAST_1D_RD_NUM, l1)); POOL_WR(SPLIT, ACC_FLD(POOL_SPLIT_W_NUM, split_w) | ACC_FLD(POOL_SPLIT_H_NUM, split_h)); POOL_WR(HEIGHT_IN, ACC_FLD(POOL_FIRST_HEIGHT_IN, fhi) | ACC_FLD(POOL_MIDDLE_HEIGHT_IN, mhi)); POOL_WR(LAST_HEIGHT_IN, lhi);
    POOL_WR(OVERLAP, ACC_FLD(POOL_OVERLAP_X, overlap_x) | ACC_FLD(POOL_OVERLAP_Y, overlap_y)); POOL_WR(OUT_BITS, 1); POOL_START(POOL_SUBFUNC_MAX);
    int to=40000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=POOL_DONE();
    if(to<=0){ uart_puts("[pool TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();
}

typedef struct { unsigned magic, N, NCLS, GSH; unsigned sh[13]; struct{unsigned off,len;} seg[18]; } vgg_hdr;
// per conv: CHIN, CHOUT, Hin (input spatial). c0 CHIN padded to 16.
static const int CV[13][3]={ {16,64,32},{64,64,32},{64,128,16},{128,128,16},{128,256,8},{256,256,8},{256,256,8},
                             {256,512,4},{512,512,4},{512,512,4},{512,512,2},{512,512,2},{512,512,2} };

int main(void){
    uart_puts("\n==== Aivado VGG-16 INT8 (CIFAR-100, 13 conv tiled + 5 pool + FC) ====\n");
    const volatile vgg_hdr *hd=(const volatile vgg_hdr*)BLOB_BASE;
    if(hd->magic!=0x56474731u){ uart_puts("[ERR] no VGG1 blob\n"); for(;;){} }
    int N=hd->N, NCLS=hd->NCLS, GSH=hd->GSH;
    uint32_t seg[18]; for(int i=0;i<18;i++) seg[i]=BLOB_BASE+hd->seg[i].off;
    uint32_t wfc=seg[13], testx=seg[14], testy=seg[15], gpred=seg[16], gresF=seg[17];
    int img_bytes=2*32*32*C8_POUT;
    uart_puts("N="); print_dec(N); uart_puts(" NCLS="); print_dec(NCLS); uart_puts("\n");
    int correct=0, hw_match=0, resF_ok=-1;
    static int gap[512];
    for(int n=0;n<N;n++){
        uint32_t buf[2]={HBUF0,HBUF1}; int cur=0;
        run_conv(testx+(unsigned)n*img_bytes, seg[0], buf[0], CV[0][0],CV[0][1],CV[0][2],CV[0][2], hd->sh[0]);
        for(int i=1;i<13;i++){
            run_conv(buf[cur], seg[i], buf[cur^1], CV[i][0],CV[i][1],CV[i][2],CV[i][2], hd->sh[i]); cur^=1;
            if(i==1||i==3||i==6||i==9||i==12){ int H=CV[i][2];
                run_pool(buf[cur], buf[cur^1], CV[i][1], H, H); cur^=1; }
        }
        uint32_t h=buf[cur];   // 1x1x512
        if(n==0){ int ok=1,shown=0;
            for(int b=0;b<512;b++){ i8 hv=*(volatile i8*)(h+b), gv=*(volatile i8*)(gresF+b);
                if(hv!=gv){ ok=0; if(shown<5){ uart_puts("  resF MISS @"); print_dec(b);
                    uart_puts(" hw="); print_dec(hv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); shown++; } } }
            resF_ok=ok; }
        for(int c=0;c<512;c++) gap[c]=((int)(*(volatile i8*)(h+c)))>>GSH;   // 1x1 GAP
        int best=0, bestv=-2000000000;
        for(int cls=0;cls<NCLS;cls++){ int lg=0;
            for(int c=0;c<512;c++) lg += (int)(*(volatile i8*)(wfc+(unsigned)cls*512+c))*gap[c];
            if(lg>bestv){ bestv=lg; best=cls; } }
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
    sim_exit((resF_ok==1 && hw_match==N)?0:1);
    for(;;){}
}
