//-----------------------------------------------------------------
// acc_resnet20_bias.c -- ResNet-20 CIFAR-100 with per-channel BIAS via res_add (recovers BN bias).
//   Biased convs (stem/conv1/downsample) add a broadcast per-channel bias tensor through res_add;
//   conv2 uses res_add for its skip. ALL convs run with ACT.conv_relu OFF; res_relu does the ReLU.
//   Uses only the validated res_add hardware. Reads "R20C" blob @0x81000000.
//   The variant without bias is acc_resnet20.c (29.3%).
//-----------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;
#define BLOB_BASE 0x81000000u
#define HBUF0 0x80100000u
#define HBUF1 0x80200000u
#define A_A   0x80300000u
#define A_SKIP 0x80400000u
#define C8_TOUT 8
#define C8_TIN  16
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift) ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }

// generalized convint8, res_base always used (bias tensor or skip). conv-relu OFF; res_relu = ReLU.
static void run_ci8(uint32_t in_base,uint32_t wt_base,uint32_t out_base,int CHIN,int CHOUT,
                    int Hin,int Win,int Kx,int Ky,int Sx,int Sy,int Px,int Py,int shift,
                    uint32_t res_base,int res_relu){
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN, CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN), WT_BITS=Kx*Ky*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int HOUT=(Hin+2*Py-Ky)/Sy+1, WOUT=(Win+2*Px-Kx)/Sx+1;
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, Win); CONVI8_WR(HIN, Hin); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0); CONVI8_WR(ACT, CI_REG16(0,shift)); // conv-relu OFF
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, Py) | ACC_FLD(CONVI8_PX, Px)); CONVI8_WR(STRIDE, ACC_FLD(CONVI8_SX, Sx) | ACC_FLD(CONVI8_SY, Sy)); CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, Kx) | ACC_FLD(CONVI8_KY, Ky));
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, res_base); CONVI8_WR(POST_RELU, res_relu);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*Win*Hin); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*Win); CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);
    CONVI8_WR(LAUNCH, 0x51Fu); CONVI8_START(CONVI8_SUBFUNC_CONV);                                                         // res_add always on
    int to=80000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();
}

typedef struct {
    unsigned magic;                 // 0x52323043 "R20C"
    unsigned N, NCLS, GSH, NW, NB;
    unsigned sh[28];
    struct { unsigned off, len; } seg[38];
} r20c_hdr;
static const int BLK[9][5] = {
    {16,16,1,0,32},{16,16,1,0,32},{16,16,1,0,32},
    {16,32,2,1,32},{32,32,1,0,16},{32,32,1,0,16},
    {32,64,2,1,16},{64,64,1,0,8},{64,64,1,0,8}
};

int main(void){
    uart_puts("\n==== Aivado ResNet-20 INT8 +BIAS (CIFAR-100, per-channel bias via res_add) ====\n");
    const volatile r20c_hdr *hd=(const volatile r20c_hdr*)BLOB_BASE;
    if(hd->magic!=0x52323043u){ uart_puts("[ERR] no R20C blob\n"); for(;;){} }
    int N=hd->N, NCLS=hd->NCLS, GSH=hd->GSH, NW=hd->NW, NB=hd->NB;
    uint32_t seg[38]; for(int i=0;i<38;i++) seg[i]=BLOB_BASE+hd->seg[i].off;
    int tb=NW+NB;                                   // tail base
    uint32_t wfc=seg[tb], testx=seg[tb+1], testy=seg[tb+2], gpred=seg[tb+3], gresF=seg[tb+4];
    int img_bytes=2*32*32*C8_POUT;
    uart_puts("N="); print_dec(N); uart_puts(" NW="); print_dec(NW); uart_puts(" NB="); print_dec(NB); uart_puts("\n");

    int correct=0, hw_match=0, resF_ok=-1;
    static int gap[128];
    for(int n=0;n<N;n++){
        uint32_t img=testx+(unsigned)n*img_bytes;
        // stem: +bias, relu
        run_ci8(img, seg[0], HBUF0, 16, 16, 32,32, 3,3, 1,1, 1,1, hd->sh[0], seg[NW], 1);
        uint32_t h=HBUF0; int cur=0, wi=1, bi=NW+1;
        for(int k=0;k<9;k++){
            int cin=BLK[k][0],cout=BLK[k][1],st=BLK[k][2],hasd=BLK[k][3],Hin=BLK[k][4];
            int Hout=Hin/st, sc1=hd->sh[1+3*k], sc2=hd->sh[2+3*k], sdn=hd->sh[3+3*k];
            uint32_t hout=(cur==0)?HBUF1:HBUF0;
            uint32_t wc1=seg[wi++], wc2=seg[wi++], bc1=seg[bi++];
            uint32_t res;
            if(hasd){ uint32_t wdn=seg[wi++], bdn=seg[bi++];
                run_ci8(h, wdn, A_SKIP, cin, cout, Hin,Hin, 1,1, st,st, 0,0, sdn, bdn, 0);  // downsample +bias, no relu
                res=A_SKIP; }
            else res=h;
            run_ci8(h,   wc1, A_A,  cin,  cout, Hin, Hin, 3,3, st,st, 1,1, sc1, bc1, 1);    // conv1 +bias, relu
            run_ci8(A_A, wc2, hout, cout, cout, Hout,Hout,3,3, 1,1, 1,1, sc2, res, 1);      // conv2 +skip, relu
            h=hout; cur^=1;
        }
        if(n==0){
            int total=(64/C8_POUT)*8*8*C8_POUT, ok=1, shown=0;
            for(int b=0;b<total;b++){ i8 hv=*(volatile i8*)(h+b), gv=*(volatile i8*)(gresF+b);
                if(hv!=gv){ ok=0; if(shown<4){ uart_puts("  resF MISS @"); print_dec(b);
                    uart_puts(" hw="); print_dec(hv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); shown++; } } }
            resF_ok=ok;
        }
        for(int c=0;c<64;c++){ int sum=0;
            for(int y=0;y<8;y++) for(int x=0;x<8;x++)
                sum += *(volatile i8*)(h + (((unsigned)(c/C8_POUT)*8*8 + y*8 + x)*C8_POUT + (c%C8_POUT)));
            gap[c]=sum>>GSH; }
        int best=0, bestv=-2000000000;
        for(int cls=0;cls<NCLS;cls++){ int lg=0;
            for(int c=0;c<64;c++) lg += (int)(*(volatile i8*)(wfc+(unsigned)cls*64+c))*gap[c];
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
