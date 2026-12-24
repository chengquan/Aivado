//-----------------------------------------------------------------------------------------------------
// acc_r20pack.c —— ResNet-20(CIFAR-100,INT8)两张图打包 + 延迟隐藏的交付固件
//
// 做法:     前 7 个 16→16 的层把两张图按通道并排、用块对角权重一起算(阵列利用率 25% → 50%);到 l2b0 通道数翻倍时,
//           靠移过通道位置的权重把 A、B 两张图分开(不拷数据);stage 2、3 逐图算。每张图的 GAP / FC / argmax
//           放进一个两格的队列,在下一对图的卷积等待里一点一点做掉(延迟隐藏)。
// 跑在哪:   ZCU102,zcu102_cnn_from_src_pc100_floor.bit(32×32;带 POOL_AVG_FLOOR,GAP 走池化算子时和软件的向下取整逐字节一致;
//           清单 models/deploy/resnet20.json)
// 怎么编:   bash sdk/baremetal/build_qwen.sh acc_r20pack '-DCYC_PER_MS=100000 -DGAP_HW_POOL'(WSL)
// 权重包:   "R2IB" @0x81000000,models/pack_resnet20_2img.py 生成(两图打包的布局,内含 20 张测试图和逐图参考)
// 判据:     「resF byte-exact: PASS | hw==golden: 20/20」;accuracy 那一项是模型自己在这 20 张图上的 top-1,不是正确性判据
// 主要的宏: GAP_HW_POOL   全局平均池化放到池化算子上做(要带 POOL_AVG_FLOOR 的 bit;不带这个宏时 CPU 做,1.18 ms / 张)
//           CYC_PER_MS    100 MHz 时用 100000
// 数字和推导:docs/ResNet20-roofline-2img-packing.md。
//-----------------------------------------------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;
#define BLOB_BASE DDR_DATA(0x81000000u)
#define P0 DDR_DATA(0x80100000u)
#define P1 DDR_DATA(0x80200000u)
#define FA DDR_DATA(0x80300000u)
#define FB DDR_DATA(0x80400000u)
#define S0 DDR_DATA(0x80500000u)
#define S1 DDR_DATA(0x80600000u)
#define TAA DDR_DATA(0x80700000u)
#define TSK DDR_DATA(0x80800000u)
// double-buffered final features: pair p uses [p&1], survive while pair p+1's convs drain their posts
static const uint32_t FAF[2]={DDR_DATA(0x80900000u),DDR_DATA(0x80B00000u)};
static const uint32_t FBF[2]={DDR_DATA(0x80A00000u),DDR_DATA(0x80C00000u)};
#define C8_TOUT 32
#ifndef C8_TIN
#define C8_TIN  32      /* -DC8_TIN=64:64x32 阵列的 bit + R20_TIN=64 打的权重包(2026-12-17 预算实验);缺省 32 = 交付固件,md5 不变 */
#endif
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift) ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
#ifdef GAP_HW_POOL
// GAP on the pool engine (8x8 avg -> 1x1x64). Needs the POOL_AVG_FLOOR bit so avg=sum>>6 (floor),
//   byte-exact to the software GAP. Buffers double-buffered by pair parity (survive next pair's convs).
#define POOL_TOUT 32
#define POOL_PIX  32
#define POOL_1D_DEP 16
static const uint32_t GAPA[2]={DDR_DATA(0x80D00000u),DDR_DATA(0x80D10000u)};
static const uint32_t GAPB[2]={DDR_DATA(0x80D20000u),DDR_DATA(0x80D30000u)};
static void run_gap_pool(uint32_t in_base,uint32_t out_base,int CHIN,int H,int W){
    int KX=8,KY=8,SX=8,SY=8,P_left=0,P_up=0,P_right=0,P_down=0;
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
    // pooling_method=2 (avg); POOL_AVG_FLOOR bit -> floor
    POOL_WR(AVG, (1<<8)/(KX*KY));                     // One_div_KxKy = 256/64 = 4 -> avg = sum>>6
    // pool registers (field names: docs/CSR-寄存器表.md, pool section)
    POOL_WR(IN_BASE, in_base); POOL_WR(IN_SURFACE_STRIDE, POOL_PIX*W*H); POOL_WR(IN_LINE_STRIDE, POOL_PIX*W);           // input: base, channel-group stride, line stride
    POOL_WR(OUT_BASE, out_base); POOL_WR(OUT_SURFACE_STRIDE, POOL_PIX*WOUT*HOUT); POOL_WR(OUT_LINE_STRIDE, POOL_PIX*WOUT); // output: base, channel-group stride, line stride
    POOL_WR(CH_DIV_TOUT, (CHIN+POOL_TOUT-1)/POOL_TOUT); POOL_WR(H_OUT, HOUT); // channel groups, h_in, h_out, w_in, w_out
    POOL_WR(KERNEL, ACC_FLD(POOL_KX, KX) | ACC_FLD(POOL_SX, SX)); // window and stride
    POOL_WR(PAD, ACC_FLD(POOL_P_LEFT, P_left) | ACC_FLD(POOL_P_UP, P_up) | ACC_FLD(POOL_P_DOWN, P_down) | ACC_FLD(POOL_P_RIGHT, P_right));   // padding
    POOL_WR(WIDTH_IN, ACC_FLD(POOL_FIRST_WIDTH_IN, fwi) | ACC_FLD(POOL_MIDDLE_WIDTH_IN, mwi)); POOL_WR(LAST_WIDTH_IN, lwi); POOL_WR(WIDTH_OUT, ACC_FLD(POOL_FIRST_WIDTH_OUT, fwo) | ACC_FLD(POOL_MIDDLE_WIDTH_OUT, mwo)); POOL_WR(LAST_WIDTH_OUT, lwo);   // horizontal tiling
    POOL_WR(RD1D, ACC_FLD(POOL_FIRST_1D_RD_NUM, f1) | ACC_FLD(POOL_MIDDLE_1D_RD_NUM, m1) | ACC_FLD(POOL_LAST_1D_RD_NUM, l1));                           // 1D buffer read-address limits
    POOL_WR(SPLIT, ACC_FLD(POOL_SPLIT_W_NUM, split_w) | ACC_FLD(POOL_SPLIT_H_NUM, split_h)); POOL_WR(HEIGHT_IN, ACC_FLD(POOL_FIRST_HEIGHT_IN, fhi) | ACC_FLD(POOL_MIDDLE_HEIGHT_IN, mhi)); POOL_WR(LAST_HEIGHT_IN, lhi);       // vertical tiling
    POOL_WR(OVERLAP, ACC_FLD(POOL_OVERLAP_X, overlap_x) | ACC_FLD(POOL_OVERLAP_Y, overlap_y));                         // window overlap
    // 2D buffer read-address limits
    POOL_WR(OUT_BITS, 1); POOL_START(POOL_SUBFUNC_AVG);                                          // Tin_factor = 1; start
    int to=40000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=POOL_DONE();
    if(to<=0){ uart_puts("[pool TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();
}
#endif
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }
#ifndef CYC_PER_MS
#define CYC_PER_MS 100000u
#endif
static inline uint32_t prof_now(void){ uint32_t c; __asm__ volatile("csrr %0,0xc00":"=r"(c)); return c; }
static void pms(uint32_t cyc){ print_dec((int)(cyc/CYC_PER_MS)); uart_puts("ms"); }

// ---- resumable post (GAP -> FC -> argmax), a 2-deep queue drained during the NEXT pair's conv-waits ----
static uint32_t g_wfc, g_testy, g_gpred; static int g_NCLS, g_GSH;
static uint32_t pq_h[2]; static int pq_n[2], pq_len=0, pq_i=0;   // pending images (a pair's A,B)
static int pp_stage, pp_gi, pp_ci, pp_best, pp_bestv;
static int pp_gsum[64], pp_gap[64];
static int g_correct=0, g_hwmatch=0;
static void pp_record(void){                                     // current pending done -> tally, advance
    int n=pq_n[pq_i];
    int t=*(volatile int*)(g_testy+(unsigned)n*4), gp=*(volatile int*)(g_gpred+(unsigned)n*4);
    if(pp_best==t) g_correct++;
    if(pp_best==gp) g_hwmatch++;
    pq_i++; pp_stage=0; pp_gi=0;
}
static void post_step(void){
    if(pq_i>=pq_len) return;                                     // queue empty
    uint32_t h=pq_h[pq_i];
    if(pp_stage==0){
#ifdef GAP_HW_POOL
        const volatile i8 *g=(const volatile i8*)h;              // h = pool gap buffer (64 INT8, floor avg)
        for(int c=0;c<64;c++) pp_gap[c]=g[c];
        pp_ci=0; pp_best=0; pp_bestv=-2000000000; pp_stage=1;
        return;
#else
        if(pp_gi==0){ for(int c=0;c<64;c++) pp_gsum[c]=0; }
        int g=pp_gi>>6, pix=pp_gi&63;
        const volatile uint32_t *pw=(const volatile uint32_t*)(h+((unsigned)g*64+pix)*C8_POUT);
        int base=g*C8_POUT;
        for(int wi=0; wi<C8_POUT/4; wi++){ uint32_t w=pw[wi]; int b=base+wi*4;
            pp_gsum[b]+=(int)(i8)(w&0xFF); pp_gsum[b+1]+=(int)(i8)((w>>8)&0xFF);
            pp_gsum[b+2]+=(int)(i8)((w>>16)&0xFF); pp_gsum[b+3]+=(int)(i8)((w>>24)&0xFF); }
        pp_gi++;
        if(pp_gi>=128){
#ifdef GAP_ROUND
            for(int c=0;c<64;c++) pp_gap[c]=(pp_gsum[c]+(1<<(g_GSH-1)))>>g_GSH;  // round-half-up (= pool avg HW)
#else
            for(int c=0;c<64;c++) pp_gap[c]=pp_gsum[c]>>g_GSH;                   // floor (= delivered ResNet)
#endif
                        pp_ci=0; pp_best=0; pp_bestv=-2000000000; pp_stage=1; }
#endif
    } else {
        const volatile uint32_t *ww=(const volatile uint32_t*)(g_wfc+(unsigned)pp_ci*64);
        int lg=0;
        for(int wi=0; wi<16; wi++){ uint32_t w=ww[wi]; int c=wi*4;
            lg += (int)(i8)(w&0xFF)*pp_gap[c] + (int)(i8)((w>>8)&0xFF)*pp_gap[c+1]
                + (int)(i8)((w>>16)&0xFF)*pp_gap[c+2] + (int)(i8)((w>>24)&0xFF)*pp_gap[c+3]; }
        if(lg>pp_bestv){ pp_bestv=lg; pp_best=pp_ci; }
        pp_ci++;
        if(pp_ci>=g_NCLS) pp_record();
    }
}
static void post_drain(void){ while(pq_i<pq_len) post_step(); pq_len=0; pq_i=0; }
static void post_set(uint32_t hA,int nA,uint32_t hB,int nB){    // queue a pair's A,B for next-pair hiding
    pq_h[0]=hA; pq_n[0]=nA; pq_h[1]=hB; pq_n[1]=nB; pq_len=2; pq_i=0; pp_stage=0; pp_gi=0;
}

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
    int to=80000000; uint32_t rd=0; while(rd!=1&&--to>0){ post_step(); rd=CONVI8_DONE(); }   // delay hiding: do a slice of the queued post while the conv runs
    if(to<=0){ uart_puts("[ci8 TIMEOUT] cfg_err(reg39)="); uart_puthex(CONVI8_RD(CFG_ERR)); uart_puts("\n"); for(;;){} }   // CFG_ERR = configuration-error status register (which part of this start the hardware cannot handle; reads 0 on bits without it)
    dcache_invalidate();
}

typedef struct {
    unsigned magic;                 // 0x52324942 "R2IB"
    unsigned N, NCLS, GSH;
    unsigned sh[28];
    struct { unsigned off, len; } seg[28];
} r2i_hdr;
static uint32_t SEG[28]; static int SH[28];

// stages 2-3 on a 16x16x32 feature -> 8x8x64; last conv writes final_buf.
static uint32_t run_tail(uint32_t in_feat,uint32_t final_buf){
    static const int TL[5][7]={
        {32,32,1,0,16, 12,-1},{32,32,1,0,16, 14,-1},
        {32,64,2,1,16, 16,18},{64,64,1,0,8, 19,-1},{64,64,1,0,8, 21,-1}};
    uint32_t h=in_feat; int cur=0;
    for(int j=0;j<5;j++){
        int cin=TL[j][0],cout=TL[j][1],st=TL[j][2],hasd=TL[j][3],Hin=TL[j][4],sc=TL[j][5],sdn=TL[j][6];
        int k=4+j, Hout=Hin/st;
        int sh_c1=SH[1+3*k], sh_c2=SH[2+3*k], sh_dn=SH[3+3*k];
        uint32_t hout=(j==4)?final_buf:((cur==0)?S1:S0);
        uint32_t res;
        if(hasd){ run_ci8(h, SEG[sdn], TSK, cin,cout, Hin,Hin, 1,1, st,st,0,0, sh_dn,0,0,0); res=TSK; }
        else res=h;
        run_ci8(h, SEG[sc], TAA, cin,cout, Hin,Hin, 3,3, st,st,1,1, sh_c1,1, 0,0);
        run_ci8(TAA, SEG[sc+1], hout, cout,cout, Hout,Hout, 3,3,1,1,1,1, sh_c2,0, res,1);
        h=hout; cur^=1;
    }
    return h;
}

int main(void){
    uart_puts("\n==== Aivado ResNet-20 2-IMG PACKED + delay-hiding ====\n");
    const volatile r2i_hdr *hd=(const volatile r2i_hdr*)BLOB_BASE;
    if(hd->magic!=0x52324942u){ uart_puts("[ERR] no R2IB blob\n"); for(;;){} }
    int N=hd->N, NCLS=hd->NCLS, GSH=hd->GSH;
    for(int i=0;i<28;i++){ SEG[i]=BLOB_BASE+hd->seg[i].off; SH[i]=hd->sh[i]; }
    g_wfc=SEG[23]; g_NCLS=NCLS; g_GSH=GSH;
    g_testy=SEG[25]; g_gpred=SEG[26];
    uint32_t testx=SEG[24], gresF=SEG[27];
    int pair_bytes=32*32*32;
    uart_puts("N="); print_dec(N); uart_puts(" NCLS="); print_dec(NCLS); uart_puts(" GSH="); print_dec(GSH); uart_puts("\n");

    int resF_ok=-1;
    uint32_t _t0=prof_now();
    for(int p=0; p<N/2; p++){
        int par=p&1;
        uint32_t img=testx+(unsigned)p*pair_bytes;
        // pair p's convs; conv-waits drain pair p-1's two pending posts (in FAF/FBF[1-par])
        run_ci8(img, SEG[0], P0, 32,32, 32,32, 3,3, 1,1,1,1, SH[0], 1, 0,0);   // stem (bd)
        uint32_t h=P0; int cur=0;
        for(int k=0;k<3;k++){                                                  // l1b0,l1b1,l1b2 (bd)
            uint32_t blk_in=h, hout=(cur==0)?P1:P0;
            run_ci8(h,   SEG[1+2*k], S0, 32,32, 32,32, 3,3, 1,1,1,1, SH[1+3*k], 1, 0,0);
            run_ci8(S0,  SEG[2+2*k], hout, 32,32, 32,32, 3,3, 1,1,1,1, SH[2+3*k], 0, blk_in,1);
            h=hout; cur^=1;
        }
        // --- l2b0 width transition: A (ch0-15) / B (ch16-31, shifted) ---
        int sc1=SH[1+9], sc2=SH[2+9], sdn=SH[3+9];
        run_ci8(h, SEG[9], S1, 16,32, 32,32, 1,1, 2,2,0,0, sdn,0,0,0);
        run_ci8(h, SEG[7], S0, 16,32, 32,32, 3,3, 2,2,1,1, sc1,1,0,0);
        run_ci8(S0, SEG[11], FA, 32,32, 16,16, 3,3,1,1,1,1, sc2,0, S1,1);
        run_ci8(h, SEG[10], S1, 32,32, 32,32, 1,1, 2,2,0,0, sdn,0,0,0);
        run_ci8(h, SEG[8], S0, 32,32, 32,32, 3,3, 2,2,1,1, sc1,1,0,0);
        run_ci8(S0, SEG[11], FB, 32,32, 16,16, 3,3,1,1,1,1, sc2,0, S1,1);
        run_tail(FA, FAF[par]);
        run_tail(FB, FBF[par]);
#ifdef GAP_HW_POOL
        run_gap_pool(FAF[par], GAPA[par], 64, 8, 8);   // GAP on pool engine (floor bit -> byte-exact)
        run_gap_pool(FBF[par], GAPB[par], 64, 8, 8);
#endif
        // pair p-1's posts should be drained by now; finish any residual, then queue pair p's
        post_drain();
        if(p==0){ int total=(64/C8_POUT)*8*8*C8_POUT, ok=1;
            for(int b=0;b<total;b++){ if(*(volatile i8*)(FAF[0]+b)!=*(volatile i8*)(gresF+b)){ ok=0; break; } }
            resF_ok=ok; }
#ifdef GAP_HW_POOL
        post_set(GAPA[par], 2*p, GAPB[par], 2*p+1);   // FC-only post over pool gap, hidden next pair
#else
        post_set(FAF[par], 2*p, FBF[par], 2*p+1);     // hidden during pair p+1's convs
#endif
    }
    post_drain();                        // last pair's posts
    uint32_t tot=prof_now()-_t0;
    uart_puts("[2IMG tot="); pms(tot); uart_puts(" per-img="); pms(tot/(uint32_t)N);
    uart_puts(" | tot_cyc="); print_dec((int)tot); uart_puts(" N="); print_dec(N); uart_puts("]\n");
    acc_berr_report();   // 有总线错误时在结束行之前打一行 [BERR];没有时不打
    uart_puts("==== resF byte-exact: "); uart_puts(resF_ok==1?"PASS":"FAIL");
    uart_puts(" | hw==golden: "); print_dec(g_hwmatch); uart_puts("/"); print_dec(N);
    uart_puts(" | accuracy: "); print_dec(g_correct); uart_puts("/"); print_dec(N); uart_puts(" ====\n");
    finish_to_loader((resF_ok==1 && g_hwmatch==N)?0:1);   // back to the resident loader: the next firmware runs without re-programming the bit
}
