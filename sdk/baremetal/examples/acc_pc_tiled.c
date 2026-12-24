//-----------------------------------------------------------------
// acc_pc_tiled.c -- isolate the TILING + per-channel path. Runs ONE conv via run_conv_pc (which
//   auto-tiles when weights exceed the cache, slicing the param table per batch). Reads a "PCU1"
//   blob (CIN/COUT/H/W in header) and checks the output plane byte-exact vs golden. Fed a 128->128
//   L3 conv (tiled) -> if this FAILS, the tiling+per-channel logic is the bug (no preceding convs).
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
#define PARAM_ROW 40
#define POOL_TOUT 8
#define POOL_PIX  (POOL_TOUT*1)
#define POOL_1D_DEP 16
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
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
#define CI_REG16(relu,shift) ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
#define CI_PCBIT (1u<<7)
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }

static void run_ci8_pc(uint32_t in_base,uint32_t wt_base,uint32_t out_base,int CHIN,int CHOUT,
                       int Hin,int Win,uint32_t param_base){
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN, CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN), WT_BITS=3*3*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int HOUT=(Hin+2-3)+1, WOUT=(Win+2-3)+1;
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, Win); CONVI8_WR(HIN, Hin); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0); CONVI8_WR(ACT, CI_REG16(1,0)|CI_PCBIT);
    CONVI8_WR(PAD, 0x101); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, 0x303);
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, param_base); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*Win*Hin); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*Win); CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);
    CONVI8_WR(LAUNCH, 0x11Fu); CONVI8_START(CONVI8_SUBFUNC_CONV);
    int to=200000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();
}
static void run_conv_pc(uint32_t in,uint32_t wt,uint32_t out,int CHIN,int CHOUT,int H,int W,uint32_t param){
    int CHIN_DT=(CHIN+C8_TIN-1)/C8_TIN, per_cog=CHIN_DT*(C8_TIN/C8_TOUT)*3*3*C8_TOUT*C8_TOUT;
    int full=(CHOUT/C8_TOUT)*per_cog;
    if(full<=WT_CACHE_BYTES){ run_ci8_pc(in,wt,out,CHIN,CHOUT,H,W,param); uart_puts("(single)\n"); return; }
    int group_out=C8_POUT*H*W, batch=(WT_CACHE_BYTES/per_cog)*C8_TOUT;
    if(batch<C8_TOUT) batch=C8_TOUT;
    while(batch>2*C8_TOUT && (CHOUT%batch)==C8_TOUT) batch-=C8_TOUT;   // avoid trailing single-group batch
    for(int co0=0;co0<CHOUT;co0+=batch){
        int cnt=(co0+batch<=CHOUT)?batch:(CHOUT-co0);
        uart_puts("  batch co0="); print_dec(co0); uart_puts(" cnt="); print_dec(cnt); uart_puts("\n");
        run_ci8_pc(in, wt+(unsigned)(co0/C8_TOUT)*per_cog, out+(unsigned)(co0/C8_TOUT)*group_out,
                   CHIN, cnt, H,W, param+(unsigned)(co0/C8_TOUT)*PARAM_ROW);
    }
}
typedef struct { unsigned magic, CIN,COUT,H,W,Kx,Ky,relu; struct{unsigned off,len;} seg[5]; } pcu_hdr;

int main(void){
    uart_puts("\n==== Aivado TILED per-channel UNIT TEST (run_conv_pc) ====\n");
    const volatile pcu_hdr *h=(const volatile pcu_hdr*)BLOB_BASE;
    if(h->magic!=0x50435531u){ uart_puts("[ERR] no PCU1 blob\n"); for(;;){} }
    int CIN=h->CIN,COUT=h->COUT,H=h->H,W=h->W;
    uint32_t x=BLOB_BASE+h->seg[0].off, wt=BLOB_BASE+h->seg[1].off, param=BLOB_BASE+h->seg[2].off, gold=BLOB_BASE+h->seg[3].off;
    uint32_t param_wrong=BLOB_BASE+h->seg[4].off;
    uart_puts("CIN="); print_dec(CIN); uart_puts(" COUT="); print_dec(COUT); uart_puts(" "); print_dec(H); uart_puts("x"); print_dec(W); uart_puts("\n");
    (void)param_wrong;
    int HOUT=(H+2-h->Ky)+1, WOUT=(W+2-h->Kx)+1;
    int total=(COUT/C8_POUT)*HOUT*WOUT*C8_POUT, ok=1;
    // CUMULATIVE-DRIFT test: run the SAME tiled conv 8 times; check each. If iteration K first fails,
    //   some per-conv accelerator state (MCIF/BN-slot credit for the param DMA?) drifts over convs.
    for(int it=0; it<8; it++){
        run_conv_pc(x, wt, A_OUT, CIN, COUT, H, W, param);
        int itok=1, shown=0;
        for(int b=0;b<total;b++){ i8 hv=*(volatile i8*)(A_OUT+b), gv=*(volatile i8*)(gold+b);
            if(hv!=gv){ itok=0; ok=0; if(shown<2){ uart_puts("   it"); print_dec(it); uart_puts(" MISS @"); print_dec(b);
                uart_puts(" hw="); print_dec(hv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); shown++; } } }
        uart_puts("iter "); print_dec(it); uart_puts(": "); uart_puts(itok?"OK":"MISS"); uart_puts("\n");
    }
    uart_puts("==== PC TILED x8: "); uart_puts(ok?"ALL PASS":"some FAIL"); uart_puts(" ("); print_dec(total); uart_puts(" bytes) ====\n");
    uart_puts("res: byte-exact: "); uart_puts(ok?"PASS":"FAIL"); uart_puts("\n");
    sim_exit(ok?0:1);
    for(;;){}
}
