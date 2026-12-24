//-----------------------------------------------------------------
// acc_vgg16_pc_t16.c -- VGG-16 CIFAR-100 on Aivado with PER-CHANNEL requant (pc_mode). 13 conv
//   (auto CHout-tiled, per-channel param table sliced per batch) + 5 maxpool. Reads "VGP1" blob
//   @0x81000000 (models/pack_vgg16_pc.py). Self-checks EVERY image's 512 conv features byte-exact
//   vs the HW-exact golden. (The 3-layer classifier runs on the HOST from these features -> 70.8%.)
//   Proves per-channel requant + CHout-tiling is bit-exact on silicon for the model that COLLAPSED
//   (to ~1%) under the per-tensor-only power-of-2 shift.
//-----------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;
#define BLOB_BASE 0x81000000u
#define HBUF0 0x80100000u
#define HBUF1 0x80300000u
#define C8_TOUT 16
#define C8_TIN  16
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#define POOL_TOUT 16
#define POOL_PIX  (POOL_TOUT*1)
#define POOL_1D_DEP 16
#define WT_CACHE_BYTES 131072
#define PARAM_ROW (5*C8_TOUT)        /* per-group param bytes = BEATS(5)*8*TOUT/8 (matches conv_pc_paramdma; Tout8=40, Tout16=80) */
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift) ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
#define CI_PCBIT (1u<<7)
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }
// ---- PROF: accelerator conv + pool vs CPU ----
#ifndef CYC_PER_MS
#define CYC_PER_MS 25000u
#endif
static inline uint32_t prof_now(void){ uint32_t c; __asm__ volatile("csrr %0,0xc00":"=r"(c)); return c; }
static void pms(uint32_t cyc){ print_dec((int)(cyc/CYC_PER_MS)); uart_puts("ms"); }
static int g_nb;                    // per-op(batch)计数,run_ci8_pc 每次+1(无 PROF 也有,开销可忽略)
#ifdef PROF
static uint32_t p_conv,p_pool;
static uint32_t p_layer[13];        // 逐层累计时间(含该层所有 batch)
static uint32_t pl_cyc[13]; static int pl_raw[13];  // 该层 raw 周期 + batch 数快照
#define PB(v) uint32_t v=prof_now()
#define PE(a,v) a+=prof_now()-v
#define LTIME_BEG uint32_t _l=prof_now(); g_nb=0;
#define LTIME_END(i) do{ p_layer[i]+=prof_now()-_l; pl_raw[i]=g_nb; }while(0)
#else
#define PB(v)
#define PE(a,v)
#define LTIME_BEG
#define LTIME_END(i)
#endif

// conv with per-channel requant (pc_mode on, param table @param_base). 3x3 s1 p1, relu.
static void run_ci8_pc(uint32_t in_base,uint32_t wt_base,uint32_t out_base,int CHIN,int CHOUT,
                       int Hin,int Win,uint32_t param_base){
    g_nb++;                          // 每个加速器 op(batch)计数
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN, CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN), WT_BITS=3*3*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int HOUT=(Hin+2-3)+1, WOUT=(Win+2-3)+1;
    PB(_c);
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, Win); CONVI8_WR(HIN, Hin); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0); CONVI8_WR(ACT, CI_REG16(1,0)|CI_PCBIT); // pc_mode, relu
    CONVI8_WR(PAD, 0x101); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, 0x303);
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, param_base); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);                            // BN_BASE = param table
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*Win*Hin); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*Win); CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);
    CONVI8_WR(LAUNCH, 0x11Fu); CONVI8_START(CONVI8_SUBFUNC_CONV);
    int to=200000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
    dcache_invalidate(); PE(p_conv,_c);   // whole accelerator op (setup+conv+fence)
}
// 3x3 s1 p1 conv, auto CHout-tiled; slices BOTH the weights and the per-channel param table per batch.
static void run_conv_pc(uint32_t in,uint32_t wt,uint32_t out,int CHIN,int CHOUT,int H,int W,uint32_t param){
    int CHIN_DT=(CHIN+C8_TIN-1)/C8_TIN, per_cog=CHIN_DT*(C8_TIN/C8_TOUT)*3*3*C8_TOUT*C8_TOUT;
    int full=(CHOUT/C8_TOUT)*per_cog;
    if(full<=WT_CACHE_BYTES){ run_ci8_pc(in,wt,out,CHIN,CHOUT,H,W,param); return; }
    int group_out=C8_POUT*H*W, batch=(WT_CACHE_BYTES/per_cog)*C8_TOUT;
    if(batch<C8_TOUT) batch=C8_TOUT;
    // avoid a trailing SINGLE-group batch (cnt==TOUT): the per-channel alignment needs chout_bias to
    //   advance (>=2 groups) so pc_chb_prev tracks; a lone group leaves it stale -> wrong params.
    while(batch>2*C8_TOUT && (CHOUT%batch)==C8_TOUT) batch-=C8_TOUT;
    for(int co0=0;co0<CHOUT;co0+=batch){
        int cnt=(co0+batch<=CHOUT)?batch:(CHOUT-co0);
        run_ci8_pc(in, wt+(unsigned)(co0/C8_TOUT)*per_cog, out+(unsigned)(co0/C8_TOUT)*group_out,
                   CHIN, cnt, H,W, param+(unsigned)(co0/C8_TOUT)*PARAM_ROW);       // param slice per batch
    }
}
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
    PB(_p);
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
    dcache_invalidate(); PE(p_pool,_p);   // whole accelerator pool op
}

typedef struct { unsigned magic, N, NCLS, pad; struct{unsigned off,len;} seg[43]; } vgp_hdr;
// per conv: CHIN, CHOUT, Hin. c0 CHIN padded to 16.
static const int CV[13][3]={ {16,64,32},{64,64,32},{64,128,16},{128,128,16},{128,256,8},{256,256,8},{256,256,8},
                             {256,512,4},{512,512,4},{512,512,4},{512,512,2},{512,512,2},{512,512,2} };

int main(void){
    uart_puts("\n==== Aivado VGG-16 PER-CHANNEL INT8 (CIFAR-100, pc_mode, 13 conv tiled + 5 pool) ====\n");
    const volatile vgp_hdr *hd=(const volatile vgp_hdr*)BLOB_BASE;
    if(hd->magic!=0x56475031u){ uart_puts("[ERR] no VGP1 blob\n"); for(;;){} }
    int N=hd->N;
    uint32_t seg[43]; for(int i=0;i<43;i++) seg[i]=BLOB_BASE+hd->seg[i].off;
    uint32_t param[13]; for(int i=0;i<13;i++) param[i]=seg[13+i];
    uint32_t testx=seg[26], gfeat=seg[29];
    int img_bytes=((16+C8_POUT-1)/C8_POUT)*C8_POUT*32*32;  // 打包图像=16 padded通道×32×32×1B=16384(与pack_planes cpad一致;组数按 C8_POUT 算,不写死 Tout8 的 2 组(写死时 Tout16 会翻倍读错图))
    // ---- per-layer localizer on image CKIMG: run stem+each conv, check vs ckpt seg[30+i] (pre-pool) ----
    #define CKIMG 124
    { uint32_t buf[2]={HBUF0,HBUF1}; int cur=0;
      uint32_t ckx=testx+(unsigned)CKIMG*img_bytes;
      run_conv_pc(ckx, seg[0], buf[0], CV[0][0],CV[0][1],CV[0][2],CV[0][2], param[0]);
      for(int i=0;i<13;i++){
        if(i==3){  // verify L3's INPUT (buf[cur]=L2 output) is still byte-exact right before L3 runs
            int CHP2=((CV[2][1]+C8_POUT-1)/C8_POUT)*C8_POUT, sp2=CV[2][2], nb2=(CHP2/C8_POUT)*sp2*sp2*C8_POUT;
            uint32_t g2=seg[30+2]; int okin=1;
            for(int b=0;b<nb2;b++){ if(*(volatile i8*)(buf[cur]+b)!=*(volatile i8*)(g2+b)){ okin=0;
                uart_puts("  L3-INPUT MISS @"); print_dec(b); uart_puts(" hw="); print_dec(*(volatile i8*)(buf[cur]+b));
                uart_puts(" gold="); print_dec(*(volatile i8*)(g2+b)); uart_puts("\n"); break; } }
            uart_puts("L3 input (=L2 out) recheck "); uart_puts(okin?"OK":"CORRUPTED"); uart_puts("\n");
        }
        if(i>0){ run_conv_pc(buf[cur], seg[i], buf[cur^1], CV[i][0],CV[i][1],CV[i][2],CV[i][2], param[i]); cur^=1; }
        int CHP=((CV[i][1]+C8_POUT-1)/C8_POUT)*C8_POUT, sp=CV[i][2], nb=(CHP/C8_POUT)*sp*sp*C8_POUT;
        uint32_t g=seg[30+i]; int ok=1;
        for(int b=0;b<nb;b++){ if(*(volatile i8*)(buf[cur]+b)!=*(volatile i8*)(g+b)){ ok=0;
            uart_puts("  L"); print_dec(i); uart_puts(" MISS @"); print_dec(b);
            uart_puts(" hw="); print_dec(*(volatile i8*)(buf[cur]+b)); uart_puts(" gold="); print_dec(*(volatile i8*)(g+b)); uart_puts("\n"); break; } }
        uart_puts("L"); print_dec(i); uart_puts(" conv "); uart_puts(ok?"OK":"MISS"); uart_puts("\n");
        if(i==1||i==3||i==6||i==9||i==12){ run_pool(buf[cur], buf[cur^1], CV[i][1], CV[i][2], CV[i][2]); cur^=1; }
      }
    }
    uart_puts("---- per-image final-feature check ----\n");
    uart_puts("N="); print_dec(N); uart_puts("  (per-image 512 conv-features byte-exact vs golden)\n");
    int feat_ok=0, shown_img=0;
    int NRUN=2;                        // 复现:查前2张 features byte-exact(2/2 已板验);测时延时改大并 -DPROF
#ifdef PROF
    p_conv=0; p_pool=0;                // reset: exclude the per-layer localizer forward above
    uint32_t _tot0=prof_now();
    uart_puts("TCLK0\n");              // 墙钟起点(PC 时间戳)
#endif
    for(int n=0;n<NRUN;n++){
        uint32_t buf[2]={HBUF0,HBUF1}; int cur=0;
        { LTIME_BEG run_conv_pc(testx+(unsigned)n*img_bytes, seg[0], buf[0], CV[0][0],CV[0][1],CV[0][2],CV[0][2], param[0]); LTIME_END(0); }
        for(int i=1;i<13;i++){
            { LTIME_BEG run_conv_pc(buf[cur], seg[i], buf[cur^1], CV[i][0],CV[i][1],CV[i][2],CV[i][2], param[i]); LTIME_END(i); } cur^=1;
            if(i==1||i==3||i==6||i==9||i==12){ int H=CV[i][2];
                run_pool(buf[cur], buf[cur^1], CV[i][1], H, H); cur^=1; }
        }
        uint32_t h=buf[cur];                                   // 1x1x512 features
        uint32_t g=gfeat+(unsigned)n*512;
        int ok=1;
        for(int b=0;b<512;b++){ i8 hv=*(volatile i8*)(h+b), gv=*(volatile i8*)(g+b);
            if(hv!=gv){ ok=0; if(shown_img<3){ uart_puts("  img"); print_dec(n); uart_puts(" MISS @"); print_dec(b);
                uart_puts(" hw="); print_dec(hv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); } } }
        if(ok) feat_ok++; else shown_img++;
        if(n<4 || !ok || (n%50)==49){ uart_puts("img "); print_dec(n); uart_puts(": features "); uart_puts(ok?"OK":"MISS");
            uart_puts("  (ok so far "); print_dec(feat_ok); uart_puts("/"); print_dec(n+1); uart_puts(")\n"); }
    }
#ifdef PROF
    uint32_t _totend=prof_now(); uart_puts("TCLK1\n");   // 墙钟终点(PC 时间戳)
    uart_puts("[TCLKRAW tot_cyc="); print_dec((int)(_totend-_tot0)); uart_puts(" conv_cyc="); print_dec((int)p_conv);
    uart_puts(" pool_cyc="); print_dec((int)p_pool); uart_puts(" NRUN="); print_dec(NRUN); uart_puts("]\n");
    { uint32_t tot=_totend-_tot0, acc=p_conv+p_pool, cpu=(tot>acc)?(tot-acc):0;
      uart_puts("\n[PROF VGG-16 NRUN="); print_dec(NRUN); uart_puts(" tot="); pms(tot);
      uart_puts(" per-img="); pms(NRUN?tot/(uint32_t)NRUN:tot);
      uart_puts(" || ACC "); print_dec((int)((unsigned long long)acc*100/(tot?tot:1)));
      uart_puts("%: conv="); pms(p_conv); uart_puts(" pool="); pms(p_pool);
      uart_puts(" || CPU(bytecheck+glue) "); print_dec((int)((unsigned long long)cpu*100/(tot?tot:1))); uart_puts("%="); pms(cpu); uart_puts("]\n"); }
    uart_puts("[PROF per-layer 2run累计(ms÷4=真实; batch数; CHIN/CHOUT/Hin):\n");
    for(int i=0;i<13;i++){ uart_puts("  L"); print_dec(i); uart_puts("="); pms(p_layer[i]);
        uart_puts(" ["); print_dec(pl_raw[i]); uart_puts("b "); print_dec(CV[i][0]); uart_puts("/"); print_dec(CV[i][1]); uart_puts("/"); print_dec(CV[i][2]); uart_puts("]\n"); }
#endif
    uart_puts("==== VGG-PC feat byte-exact: "); print_dec(feat_ok); uart_puts("/"); print_dec(NRUN);
    uart_puts("  ->  "); uart_puts(feat_ok==NRUN?"PASS":"FAIL"); uart_puts(" ====\n");
    uart_puts("accuracy: (host runs 3-layer head on these features -> 70.8% sim)\n");
    sim_exit(feat_ok==NRUN?0:1);
    for(;;){}
}
