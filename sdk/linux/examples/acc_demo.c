//-----------------------------------------------------------------
// acc_demo.c — unified Linux userspace demo for ALL Aivado accelerator
// operators. Pick one on the command line:
//
//   acc_demo <op> [--dim val ...]
//                     op = elementwise | chpool | mvm | mvmtrp | filter |
//                          conv | convres | softmax | layernorm
//   acc_demo all      run every operator in sequence (default sizes)
//   acc_demo          (no arg) -> list operators + tunable dims + defaults
//
// Each operator: build input (+weights) + software golden in the DMA pool,
// program the CSRs, run the HW, read output back, compare element-wise,
// print PASS/FAIL. Data lives in the driver's 4MB DMA pool (physical for HW,
// mmapped virtual for the CPU). Operator compute sizes are tunable on the
// command line; HW-fixed params (Tout=8, Tin=16, AXI burst=32, FP16, Tb=1)
// are not.
//-----------------------------------------------------------------
#include "../acc_operator.h"
#include <string.h>
#include <math.h>

// DMA-pool layout: give each operator its own 1MB region so they never
// overlap. Pool is 4MB; we use offsets within it. Each region is REGION_SZ.
#define R0  0x000000u   // input A / feature / data
#define R1  0x100000u   // input B / weights / res
#define R2  0x200000u   // output
#define R3  0x300000u   // index / aux
#define REGION_SZ 0x100000u   // 1MB per region — DMA pool capacity per region

static volatile uint8_t *P0,*P1,*P2,*P3;     // virtual pointers
static uint32_t Q0,Q1,Q2,Q3;                 // physical addresses (for HW)

static void regions_init(void){
    P0=yacc_dma+R0; Q0=(uint32_t)(yacc_dma_phys+R0);
    P1=yacc_dma+R1; Q1=(uint32_t)(yacc_dma_phys+R1);
    P2=yacc_dma+R2; Q2=(uint32_t)(yacc_dma_phys+R2);
    P3=yacc_dma+R3; Q3=(uint32_t)(yacc_dma_phys+R3);
}
static void zero_region(volatile uint8_t *base, unsigned bytes){
    for(unsigned i=0;i<bytes/4;i++) ((volatile uint32_t*)base)[i]=0;
}
static inline void model_sw0(void){ acc_csr_wr(0, ACC_MODEL_SW, 0); }   // 0x400 is caught by the shell in any window

//-----------------------------------------------------------------
// command-line option helper: scan argv for "--name <value>", return the int
// value, or `def` if not present. argc/argv are the slice AFTER the op name.
//-----------------------------------------------------------------
static int opt_int(int argc, char**argv, const char*name, int def){
    for(int i=0;i+1<argc;i++){
        if(argv[i][0]=='-'&&argv[i][1]=='-'&&!strcmp(argv[i]+2,name))
            return atoi(argv[i+1]);
    }
    return def;
}
// Size arithmetic for the DMA-pool checks. A region size is a product of command-line
// dimensions; in 32 bits that product can wrap (elementwise --chin 524288 --win 4096 gives
// 65536 * 65536 = 2^32 = 0 bytes, which passes any "<= 1MB" test). So:
//   - dim_bad: every dimension must lie in lo..DIM_MAX. No single dimension can exceed the
//     1MB region, and the bound keeps the int line/surface products from overflowing.
//   - sz_mul / sz_add: 64-bit, saturating at UINT64_MAX — an oversized request stays oversized.
//   - dma_fit takes the 64-bit size.
#define DIM_MAX 0x100000
static int dim_bad(const char*op, const char*name, int v, int lo){
    if(v<lo || v>DIM_MAX){
        printf("  %s: --%s %d out of range (%d..%d)\n", op, name, v, lo, DIM_MAX);
        return 1;
    }
    return 0;
}
static uint64_t sz_mul(uint64_t a, uint64_t b){
    if(a==0 || b==0) return 0;
    if(a > UINT64_MAX/b) return UINT64_MAX;
    return a*b;
}
static uint64_t sz_add(uint64_t a, uint64_t b){
    return (a > UINT64_MAX-b) ? UINT64_MAX : a+b;
}
// DMA-pool capacity check: a region needs `need` bytes; error+return nonzero
// if it overflows the 1MB region. `what` names the region for the message.
static int dma_fit(uint64_t need, const char*op, const char*what){
    if(need > REGION_SZ){
        printf("  %s: size too large for DMA pool (%s needs %llu B > %u B)\n",
               op, what, (unsigned long long)need, (unsigned)REGION_SZ);
        return 1;
    }
    return 0;
}

// wait for STATUS.done of the operator in window `win` (ACC_WIN_*); 0 = timed out
//   (a start the operator refused sets STATUS.err and never sets done, so it also ends here)
static int poll_done(unsigned win){
    uint32_t r=0; int to=80000000;
    while(r!=1 && --to>0) r=acc_csr_done(win);
    return to>0;
}

#define TOUT 8
#define PIX  16

//================================================================
// 1. ElementWise:  out = A op B
//================================================================
static int cmd_elementwise(int argc, char**argv){
    const int WIN=opt_int(argc,argv,"win",64);
    const int CHIN=opt_int(argc,argv,"chin",64);
    const int MODE=opt_int(argc,argv,"mode",0);      // 0=add 1=sub 2=mul
    if(dim_bad("elementwise","win",WIN,1)||dim_bad("elementwise","chin",CHIN,1)) return 1;
    const int CHIN_DT=(CHIN+TOUT-1)/TOUT;
    const int LINE=WIN*TOUT*2, SURF=LINE;
    // input A & B and output each occupy CHIN_DT*SURF bytes in their region.
    uint64_t need=sz_mul(CHIN_DT,SURF);
    if(dma_fit(need,"elementwise","input/output")) return 1;
    unsigned bytes=(unsigned)need;
    #define EWPUT(b,w,c,v) (*(volatile u16*)((b)+(c)/TOUT*SURF + (w)*TOUT*2 + (c)%TOUT*2)=(v))
    #define EWGET(b,w,c)   (*(volatile u16*)((b)+(c)/TOUT*SURF + (w)*TOUT*2 + (c)%TOUT*2))
    float *gold=malloc((size_t)WIN*CHIN*sizeof(float));
    if(!gold){ printf("  elementwise: OOM\n"); return 1; }
    for(int w=0;w<WIN;w++)for(int c=0;c<CHIN;c++){
        float a=(float)(((w*3+c)%16))/4.0f-2.0f, b=(float)(((w+c*5)%16))/4.0f-2.0f;
        u16 ha=float_to_half(a),hb=float_to_half(b);
        EWPUT(P0,w,c,ha); EWPUT(P1,w,c,hb);
        float fa=half_to_float(ha),fb=half_to_float(hb);
        gold[w*CHIN+c]=(MODE==0)?fa+fb:(MODE==1)?fa-fb:fa*fb;
    }
    zero_region(P2, bytes);
    ELEM_WR(A_BASE, Q0); ELEM_WR(IN_GSTRIDE, SURF); ELEM_WR(IN_RSTRIDE, LINE);
    ELEM_WR(OUT_BASE, Q2); ELEM_WR(OUT_GSTRIDE, SURF); ELEM_WR(OUT_RSTRIDE, LINE); ELEM_WR(N, CHIN);
    ELEM_WR(ROWS, 1); ELEM_WR(T, WIN); ELEM_WR(B_BASE, Q1);
    ELEM_START(MODE);
    if(!poll_done(ACC_WIN_ELEM)){ printf("  TIMEOUT\n"); free(gold); return 1; }
    int err=0;
    for(int w=0;w<WIN;w++)for(int c=0;c<CHIN;c++){
        float hw=half_to_float(EWGET(P2,w,c)), sw=gold[w*CHIN+c], d=hw-sw;
        float rel=d/(sw>=0?sw+1e-6f:sw-1e-6f);
        if(((rel>0.01f)||(rel<-0.01f))&&((d>1.0f)||(d<-1.0f))) err++;
    }
    free(gold);
    printf("  elementwise: checked %d, %s\n", WIN*CHIN, err?"FAIL":"PASS");
    return err?1:0;
    #undef EWPUT
    #undef EWGET
}

//================================================================
// 2. CHpool: per-position channel mean -> output channels
//================================================================
static int cmd_chpool(int argc, char**argv){
    const int WIN=opt_int(argc,argv,"win",250);
    const int CHIN=opt_int(argc,argv,"chin",32);
    const int CHOUT=WIN;
    if(dim_bad("chpool","win",WIN,1)||dim_bad("chpool","chin",CHIN,1)) return 1;
    const int CHIN_DT=(CHIN+TOUT-1)/TOUT, CHOUT_DT=(CHOUT+TOUT-1)/TOUT;
    const int IN_SURF=PIX*WIN, OUT_SURF=PIX*1;
    // input: CHIN_DT surfaces of IN_SURF bytes each. output: CHOUT_DT*16.
    uint64_t in_need=sz_mul(CHIN_DT,IN_SURF);
    uint64_t out_need=sz_add(sz_mul(CHOUT_DT,16),256);
    if(dma_fit(in_need,"chpool","input")||dma_fit(out_need,"chpool","output")) return 1;
    unsigned out_bytes=(unsigned)out_need;
    #define CPPUT(w,c,v) (*(volatile u16*)(P0+(c)/TOUT*IN_SURF + (w)*TOUT*2 + (c)%TOUT*2)=(v))
    #define CPGET(c)     (*(volatile u16*)(P2+(c)/TOUT*OUT_SURF + (c)%TOUT*2))
    float *gold=malloc((size_t)WIN*sizeof(float));
    if(!gold){ printf("  chpool: OOM\n"); return 1; }
    for(int w=0;w<WIN;w++){ float s=0;
        for(int c=0;c<CHIN;c++){ float x=(float)((w*7+c*3)%64)/32.0f; u16 h=float_to_half(x);
            CPPUT(w,c,h); s+=half_to_float(h); }
        gold[w]=s/CHIN; }
    zero_region(P2, out_bytes);
    CHPOOL_WR(IN_BASE, Q0); CHPOOL_WR(IN_GSTRIDE, IN_SURF);
    CHPOOL_WR(OUT_BASE, Q2);
    CHPOOL_WR(M, WIN); CHPOOL_WR(N, CHIN); CHPOOL_WR(INV_N, acc_fp20_recip(CHIN));
    CHPOOL_START(CHPOOL_SUBFUNC_MEAN);
    if(!poll_done(ACC_WIN_CHPOOL)){ printf("  TIMEOUT\n"); free(gold); return 1; }
    int err=0;
    for(int w=0;w<WIN;w++){ float hw=half_to_float(CPGET(w)),sw=gold[w],d=hw-sw,rel=d/(sw+1e-6f);
        if(((rel>0.01f)||(rel<-0.01f))&&((d>0.01f)||(d<-0.01f))) err++; }
    free(gold);
    printf("  chpool: checked %d, %s\n", WIN, err?"FAIL":"PASS");
    return err?1:0;
    #undef CPPUT
    #undef CPGET
}

//================================================================
// 3. MVM_afterF2W: out[wo][co] = Σ_ci feat[wo][ci]*W[ci][co]
//================================================================
static int cmd_mvm(int argc, char**argv){
    const int TOKEN=opt_int(argc,argv,"token",16);   // reduction dim
    const int WO=opt_int(argc,argv,"wout",8);         // Width_out
    const int HEIGHT=16;                              // feature-row count (fixed)
    if(dim_bad("mvm","token",TOKEN,1)||dim_bad("mvm","wout",WO,1)) return 1;
    const int WT_CHIN=TOKEN;                          // weight inner-dim storage
    const int CHIN_DT=(((TOKEN+7)/8)), CHOUT_DT=1;
    const int DI_HS=PIX*HEIGHT*1*CHIN_DT, DI_LS=PIX*HEIGHT;
    const int WT_HS=PIX*WT_CHIN*1, WT_LS=PIX*WT_CHIN;
    const int DO_HS=PIX*HEIGHT*1*CHOUT_DT, DO_LS=PIX*HEIGHT;
    const int WO_DT=(WO+TOUT-1)/TOUT;
    // feat: CHIN_DT surfaces of HEIGHT*16 bytes. weight: WO_DT surfaces of
    // WT_CHIN*16 bytes. output: CHOUT_DT surfaces of HEIGHT*16 bytes.
    uint64_t feat_need=sz_mul(CHIN_DT,HEIGHT*16);
    uint64_t wt_need=sz_mul(sz_mul(WO_DT,WT_CHIN),16);
    uint64_t out_need=sz_add(sz_mul(CHOUT_DT,HEIGHT*16),256);
    if(dma_fit(feat_need,"mvm","feature")||dma_fit(wt_need,"mvm","weight")||
       dma_fit(out_need,"mvm","output")) return 1;
    unsigned out_b=(unsigned)out_need;
    #define MVFEAT(w,c,v) (*(volatile u16*)(P0+((c)/TOUT*HEIGHT+(w))*16+(c)%TOUT*2)=(v))
    #define MVWT(ci,co,v) (*(volatile u16*)(P1+((co)/TOUT*WT_CHIN+(ci))*16+(co)%TOUT*2)=(v))
    #define MVOUT(w,c)    (*(volatile u16*)(P2+((c)/TOUT*HEIGHT+(w))*16+(c)%TOUT*2))
    float *W=malloc((size_t)TOKEN*WO*sizeof(float));
    float *gold=malloc((size_t)HEIGHT*WO*sizeof(float));
    float *xs=malloc((size_t)TOKEN*sizeof(float));
    if(!W||!gold||!xs){ printf("  mvm: OOM\n"); free(W);free(gold);free(xs); return 1; }
    for(int ci=0;ci<TOKEN;ci++)for(int co=0;co<WO;co++){
        float w=(float)(((ci*3+co*5)%16))/16.0f-0.5f; u16 h=float_to_half(w);
        MVWT(ci,co,h); W[ci*WO+co]=half_to_float(h); }
    for(int win=0;win<HEIGHT;win++){
        for(int ci=0;ci<TOKEN;ci++){ float x=(float)(((win*7+ci*3)%16))/16.0f; u16 h=float_to_half(x);
            MVFEAT(win,ci,h); xs[ci]=half_to_float(h); }
        for(int co=0;co<WO;co++){ float a=0; for(int ci=0;ci<TOKEN;ci++) a+=xs[ci]*W[ci*WO+co]; gold[win*WO+co]=a; } }
    zero_region(P2, out_b);
    uint32_t head_cfg=(0u<<16)|1u;          // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    GEMM_WR(WT_BASE, Q1); GEMM_WR(ACT_BASE, Q0); GEMM_WR(ACT_HSTRIDE, DI_HS); GEMM_WR(ACT_GSTRIDE, DI_LS);
    GEMM_WR(OUT_BASE, Q2); GEMM_WR(OUT_HSTRIDE, DO_HS); GEMM_WR(OUT_GSTRIDE, DO_LS);
    GEMM_WR(WT_HSTRIDE, WT_HS); GEMM_WR(WT_GSTRIDE, WT_LS); GEMM_WR(N, WO); GEMM_WR(K, TOKEN);
    GEMM_WR(M, TOKEN); GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25));
    GEMM_WR(BIAS_BASE, 0); GEMM_START(GEMM_SUBFUNC_AW);
    if(!poll_done(ACC_WIN_GEMM)){ printf("  TIMEOUT\n"); free(W);free(gold);free(xs); return 1; }
    int err=0;
    for(int w=0;w<HEIGHT;w++)for(int c=0;c<WO;c++){ float hw=half_to_float(MVOUT(w,c)),sw=gold[w*WO+c],d=hw-sw,rel=d/(sw>=0?sw+1e-6f:sw-1e-6f);
        if(((rel>0.02f)||(rel<-0.02f))&&((d>0.02f)||(d<-0.02f))) err++; }
    free(W);free(gold);free(xs);
    printf("  mvm: checked %d, %s\n", HEIGHT*WO, err?"FAIL":"PASS");
    return err?1:0;
    #undef MVFEAT
    #undef MVWT
    #undef MVOUT
}

//================================================================
// 4. MVM_afterTRP: out[wo][co]=(Σ_ci feat[wo][ci]*W[co][ci])/sqrt(CHin)
//================================================================
static uint32_t f2fp20(float f);  // fwd
static int cmd_mvmtrp(int argc, char**argv){
    const int TOKEN=opt_int(argc,argv,"token",16);   // Width_out
    const int WI=opt_int(argc,argv,"wi",8);           // Width_in (reduction)
    const int HEIGHT=16;                              // feature-row count (fixed)
    if(dim_bad("mvmtrp","token",TOKEN,1)||dim_bad("mvmtrp","wi",WI,1)) return 1;
    const int WO=TOKEN, WT_CHIN=TOKEN, CHIN=WI;
    const int CHIN_DT=(WI+TOUT-1)/TOUT, CHOUT_DT=(WO+7)/8;
    const int DI_HS=PIX*HEIGHT*1*CHIN_DT, DI_LS=PIX*HEIGHT;
    const int WT_HS=PIX*WT_CHIN*1, WT_LS=PIX*WT_CHIN;
    const int DO_HS=PIX*HEIGHT*1*CHOUT_DT, DO_LS=PIX*HEIGHT;
    const int WI_DT=(WI+TOUT-1)/TOUT;
    float scale=1.0f/sqrtf((float)CHIN);
    // feat: CHIN_DT surfaces of HEIGHT*16. weight: WI_DT surfaces of WT_CHIN*16.
    // output: CHOUT_DT surfaces of HEIGHT*16.
    uint64_t feat_need=sz_mul(CHIN_DT,HEIGHT*16);
    uint64_t wt_need=sz_mul(sz_mul(WI_DT,WT_CHIN),16);
    uint64_t out_need=sz_add(sz_mul(CHOUT_DT,HEIGHT*16),256);
    if(dma_fit(feat_need,"mvmtrp","feature")||dma_fit(wt_need,"mvmtrp","weight")||
       dma_fit(out_need,"mvmtrp","output")) return 1;
    unsigned out_b=(unsigned)out_need;
    #define TRFEAT(w,c,v) (*(volatile u16*)(P0+((c)/TOUT*HEIGHT+(w))*16+(c)%TOUT*2)=(v))
    #define TRWT(a,b,v)   (*(volatile u16*)(P1+((b)/TOUT*WT_CHIN+(a))*16+(b)%TOUT*2)=(v))
    #define TROUT(w,c)    (*(volatile u16*)(P2+((c)/TOUT*HEIGHT+(w))*16+(c)%TOUT*2))
    float *W=malloc((size_t)WO*WI*sizeof(float));
    float *gold=malloc((size_t)HEIGHT*WO*sizeof(float));
    float *xs=malloc((size_t)WI*sizeof(float));
    if(!W||!gold||!xs){ printf("  mvmtrp: OOM\n"); free(W);free(gold);free(xs); return 1; }
    for(int a=0;a<WO;a++)for(int b=0;b<WI;b++){ float w=(float)(((a*3+b*5)%16))/16.0f-0.5f; u16 h=float_to_half(w);
        TRWT(a,b,h); W[a*WI+b]=half_to_float(h); }
    for(int win=0;win<HEIGHT;win++){
        for(int ci=0;ci<WI;ci++){ float x=(float)(((win*7+ci*3)%16))/16.0f; u16 h=float_to_half(x);
            TRFEAT(win,ci,h); xs[ci]=half_to_float(h); }
        for(int co=0;co<WO;co++){ float a=0; for(int ci=0;ci<WI;ci++) a+=xs[ci]*W[co*WI+ci]; gold[win*WO+co]=a*scale; } }
    zero_region(P2, out_b);
    uint32_t head_cfg=(0u<<16)|(1u<<8)|1u, fp20=f2fp20(scale);
    GEMM_WR(WT_BASE, Q1); GEMM_WR(ACT_BASE, Q0); GEMM_WR(ACT_HSTRIDE, DI_HS); GEMM_WR(ACT_GSTRIDE, DI_LS);
    GEMM_WR(OUT_BASE, Q2); GEMM_WR(OUT_HSTRIDE, DO_HS); GEMM_WR(OUT_GSTRIDE, DO_LS);
    GEMM_WR(WT_HSTRIDE, WT_HS); GEMM_WR(WT_GSTRIDE, WT_LS); GEMM_WR(K, CHIN); GEMM_WR(N, TOKEN);
    GEMM_WR(M, TOKEN); GEMM_WR(SCALE, fp20); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25));
    GEMM_WR(BIAS_BASE, 0); GEMM_START(GEMM_SUBFUNC_ABT);
    if(!poll_done(ACC_WIN_GEMM)){ printf("  TIMEOUT\n"); free(W);free(gold);free(xs); return 1; }
    int err=0;
    for(int w=0;w<HEIGHT;w++)for(int c=0;c<WO;c++){ float hw=half_to_float(TROUT(w,c)),sw=gold[w*WO+c],d=hw-sw,rel=d/(sw>=0?sw+1e-6f:sw-1e-6f);
        if(((rel>0.03f)||(rel<-0.03f))&&((d>0.02f)||(d<-0.02f))) err++; }
    free(W);free(gold);free(xs);
    printf("  mvmtrp: checked %d, %s\n", HEIGHT*WO, err?"FAIL":"PASS");
    return err?1:0;
    #undef TRFEAT
    #undef TRWT
    #undef TROUT
}

// FP32 bits -> FP20 (1-6-13), used by mvmtrp / conv FP20 factors
static uint32_t real_to_fp20(uint32_t b){
    uint32_t s=(b>>31)&1,e=(b>>23)&0xff,frac=b&0x7fffff,oe,om;
    if(e<97){ if(e<84) return s<<19;
        uint32_t im=(1u<<23)|frac,r=97-e,c=(im>>(9+r))&1,m1=c?(im>>r)+0x400:(im>>r); oe=0; om=(m1>>10)&0x1fff; }
    else if(e>=159) return (s<<19)|(0x3e<<13)|0x1fff;
    else { oe=e-96; uint32_t mt=(frac>>9)&1?frac+0x400:frac; om=(mt>>10)&0x1fff; }
    return (s<<19)|((oe&0x3f)<<13)|(om&0x1fff);
}
static uint32_t f2fp20(float f){ union{float fv;uint32_t u;}t; t.fv=f; return real_to_fp20(t.u); }

//================================================================
// 5. Filter: 167-tap conv1d + energy peak-detect (3-stage HW)
//    data@P0/Q0, weight@P1/Q1, out@P2/Q2, index@P3/Q3
//    HW processes all 10000 points; we sample-check 64 conv1d positions.
//================================================================
#define FLT_TOUT       8
#define FLT_TIN        21
#define FLT_DAT_NUM    10000
#define FLT_WT_NUM     167
#define FLT_KX         FLT_WT_NUM
#define FLT_SX         1
#define FLT_PX         ((FLT_WT_NUM-1)/2)                       // 83
#define FLT_GROUP_NUM  ((FLT_WT_NUM+FLT_TIN-1)/FLT_TIN)         // 8
#define FLT_SLICE_IN_G ((FLT_TIN+FLT_TOUT-1)/FLT_TOUT)          // 3
#define FLT_TOUT_SLICE (FLT_GROUP_NUM*FLT_SLICE_IN_G)           // 24
#define FLT_DAT_DT     ((FLT_DAT_NUM+FLT_TOUT-1)/FLT_TOUT)      // 1250
#define MAX_DAT_DW     16
#define FLT_NSAMP      64

// data sample s -> (s/8)*16 + (s%8)*2 in P0; out same in P2
static void flt_dat_put(int s,u16 v){ *(volatile u16*)(P0+(unsigned)(s/FLT_TOUT)*PIX+(s%FLT_TOUT)*2)=v; }
static u16  flt_out_get(int s){ return *(volatile u16*)(P2+(unsigned)(s/FLT_TOUT)*PIX+(s%FLT_TOUT)*2); }
// weight tap t -> slot=(t/21)*3+(t%21)/8, lane=(t%21)%8 -> (slot*16+lane*2) in P1
static void flt_wt_put(int t,u16 v){
    int g=t/FLT_TIN, w=t%FLT_TIN, sl=w/FLT_TOUT, lane=w%FLT_TOUT;
    unsigned slot=(unsigned)g*FLT_SLICE_IN_G+sl;
    *(volatile u16*)(P1+slot*PIX+lane*2)=v;
}
static float flt_wt[FLT_WT_NUM];
static float flt_dat[FLT_DAT_NUM];

static void flt_load_inputs(void){
    for(int k=0;k<FLT_WT_NUM;k++){
        float w=(float)(((k*37+11)%1024))/1024.0f;
        u16 h=float_to_half(w); flt_wt_put(k,h); flt_wt[k]=half_to_float(h);
    }
    for(int t=FLT_WT_NUM; t<FLT_GROUP_NUM*FLT_TIN; t++) flt_wt_put(t,0);
    for(int s=0;s<FLT_DAT_NUM;s++){
        float x=(float)(((s*13+7)%256))/256.0f-0.5f;
        u16 h=float_to_half(x); flt_dat_put(s,h); flt_dat[s]=half_to_float(h);
    }
    zero_region(P2, FLT_DAT_DT*PIX+256);
}
static void flt_run_hw(void){
    uint32_t fp20_factor=f2fp20(18.0f/200.0f);
    // S0: weight load
    FILTER_WR(TAPS_BASE, Q1);
    FILTER_WR(IN_BASE, 0); FILTER_WR(THRESHOLD, 0); FILTER_WR(IN_LEN, 0); FILTER_WR(OUT_BASE, 0); FILTER_WR(PAD_LEFT, 0); FILTER_WR(HITS_BASE, 0); FILTER_WR(OUT_LEN, 0); FILTER_WR(SLICE, 0);
    FILTER_WR(TAP_GROUPS, FLT_GROUP_NUM);
    FILTER_START(FILTER_SUBFUNC_S0);
    poll_done(ACC_WIN_FILTER);
    // S1: 113-split data loop
    const int Split_Times=113;
    const int first_in=176, first_out=88, first_in_bias=0, other_in_bias=88;
    const int normal_in=264, normal_out=88, last_in=232, last_out=144;
    int vld_start=FLT_TOUT-3, vld_end=2;
    (void)vld_end;                            // CSR v2 只要有效起点(v1 的 vld_index 低半段没人读)
    for(int i=0;i<Split_Times;i++){
        uint32_t mode; int Px_i, slice_in, slice_out; uint32_t fin, fout;
        if(i==0){ mode=0x1; Px_i=FLT_PX; slice_in=first_in; slice_out=first_out;
                  fin=Q0; fout=Q2; }
        else if(i==Split_Times-1){ mode=0x4; Px_i=FLT_PX; slice_in=last_in; slice_out=last_out;
                  fin=Q0+(unsigned)(first_in_bias+other_in_bias*(i-1))*(MAX_DAT_DW/8);
                  fout=Q2+(unsigned)(normal_out*i)*(MAX_DAT_DW/8); }
        else { mode=0x2; Px_i=0; slice_in=normal_in; slice_out=normal_out;
                  fin=Q0+(unsigned)(first_in_bias+other_in_bias*(i-1))*(MAX_DAT_DW/8);
                  fout=Q2+(unsigned)(normal_out*i)*(MAX_DAT_DW/8); }
        FILTER_WR(TAPS_BASE, Q1);
        FILTER_WR(IN_BASE, fin);
        FILTER_WR(THRESHOLD, fp20_factor);
        FILTER_WR(IN_LEN, (uint32_t)slice_in);
        FILTER_WR(OUT_BASE, fout);
        FILTER_WR(PAD_LEFT, (uint32_t)Px_i);
        FILTER_WR(HITS_BASE, Q3);
        FILTER_WR(TAP_GROUPS, FLT_GROUP_NUM);
        FILTER_WR(OUT_LEN, (uint32_t)slice_out);
        FILTER_WR(SLICE, ((mode == 0x1) ? 1u : (mode == 0x4) ? 2u : 0u) | (((uint32_t)vld_start & 0x7) << 2));
        FILTER_START(FILTER_SUBFUNC_S1);
        poll_done(ACC_WIN_FILTER);
    }
    // S2: finalize / flush index
    FILTER_WR(TAPS_BASE, 0); FILTER_WR(IN_BASE, 0);
    FILTER_WR(THRESHOLD, fp20_factor);
    FILTER_WR(IN_LEN, 0); FILTER_WR(OUT_BASE, 0); FILTER_WR(PAD_LEFT, 0);
    FILTER_WR(HITS_BASE, Q3);
    FILTER_WR(TAP_GROUPS, 0); FILTER_WR(OUT_LEN, 0); FILTER_WR(SLICE, 0);
    FILTER_START(FILTER_SUBFUNC_S2);
    poll_done(ACC_WIN_FILTER);
}
static int cmd_filter(int argc, char**argv){
    int num=opt_int(argc,argv,"num",FLT_DAT_NUM);
    int tap=opt_int(argc,argv,"tap",FLT_WT_NUM);
    if(num!=FLT_DAT_NUM || tap!=FLT_WT_NUM){
        printf("  filter size currently fixed (num=%d tap=%d); split table is "
               "precomputed and not parameterized\n", FLT_DAT_NUM, FLT_WT_NUM);
        return 1;
    }
    flt_load_inputs();
    flt_run_hw();
    int err=0;
    for(int n=0;n<FLT_NSAMP;n++){
        int i=(int)(((long)n*(FLT_DAT_NUM-1))/(FLT_NSAMP-1));
        float acc=0;
        for(int k=0;k<FLT_WT_NUM;k++){
            int win=FLT_SX*i+k-FLT_PX;
            float d=(win<0)?flt_dat[0]:(win>=FLT_DAT_NUM)?flt_dat[FLT_DAT_NUM-1]:flt_dat[win];
            acc+=d*flt_wt[k];
        }
        float hw=half_to_float(flt_out_get(i)), sw=acc, diff=hw-sw;
        float rel=diff/(sw>=0?sw+1e-6f:sw-1e-6f);
        if(((rel>0.02f)||(rel<-0.02f))&&((diff>1.0f)||(diff<-1.0f))) err++;
    }
    printf("  filter: checked %d, %s\n", FLT_NSAMP, err?"FAIL":"PASS");
    return err?1:0;
}

//================================================================
// 6. Conv / ConvRes: FP16xINT4 2D-conv (+residual add)
//    feature@P0/Q0, weight@P1/Q1, res@P3/Q3, out@P2/Q2
//================================================================
#define CV_TIN     16                            // HW-fixed Tin
#define CV_TIN_DT  ((CV_TIN+TOUT-1)/TOUT)         // 2
#define CV_WT_DW   4                              // INT4 weights

// runtime conv geometry, set by cmd_conv_impl, read by the put/get helpers.
static struct {
    int CHIN, CHOUT, WIN, HIN, KX, KY, SX, SY, PX, PY;
    int WOUT, HOUT, CHIN_DT, CHOUT_DT, WTCHIN_DT, CHOUT_PAD, CHIN_PAD;
    int DAT_IN_SURF, DAT_IN_LINE, DAT_OUT_SURF, DAT_OUT_LINE, WT_BITS;
} cv;

static void cv_feat_put(int hin,int win,int chin,u16 v){
    unsigned mem=(unsigned)(chin/TOUT)*cv.HIN*cv.WIN + hin*cv.WIN + win;
    *(volatile u16*)(P0+mem*16+(chin%TOUT)*2)=v;
}
static void cv_res_put(int ho,int wo,int co,u16 v){
    unsigned mem=(unsigned)(co/TOUT)*cv.HOUT*cv.WOUT + ho*cv.WOUT + wo;
    *(volatile u16*)(P3+mem*16+(co%TOUT)*2)=v;
}
static u16 cv_out_get(int ho,int wo,int co){
    unsigned mem=(unsigned)(co/TOUT)*cv.HOUT*cv.WOUT + ho*cv.WOUT + wo;
    return *(volatile u16*)(P2+mem*16+(co%TOUT)*2);
}
// INT4 quantized weights, indexed [chout][chin][ky][kx]; malloc'd per run.
static int8_t *cv_Wq;
static inline int8_t cv_wq(int co,int ci,int ky,int kx){
    return cv_Wq[((co*cv.CHIN+ci)*cv.KY+ky)*cv.KX+kx];
}
static void cv_build_weight(void){
    volatile uint32_t *wt=(volatile uint32_t*)P1;
    unsigned addr=0;
    for(int cog=0; cog<cv.CHOUT_DT; cog++)
     for(int cig=0; cig<cv.WTCHIN_DT; cig++)
      for(int ky=0; ky<cv.KY; ky++)
       for(int kx=0; kx<cv.KX; kx++)
        for(int tout=0; tout<TOUT; tout++)
         for(int tio=0; tio<CV_TIN_DT; tio++){
            uint32_t word=0;
            for(int lane=0; lane<TOUT; lane++){
                int tin=tio*TOUT+lane;
                int chout=cog*TOUT+tout;
                int chin=cig*CV_TIN+tin;
                int8_t w=(chout<cv.CHOUT && chin<cv.CHIN)?cv_wq(chout,chin,ky,kx):0;
                word|=((uint32_t)(w&0xF))<<(lane*CV_WT_DW);
            }
            wt[addr++]=word;
         }
}
static void cv_run_hw(int res){
    CONVFP_WR(CHIN, cv.CHIN_PAD);
    CONVFP_WR(WIN, cv.WIN);
    CONVFP_WR(HIN, cv.HIN);
    CONVFP_WR(WOUT, cv.WOUT);
    CONVFP_WR(HOUT, cv.HOUT);
    CONVFP_WR(CHOUT, cv.CHOUT_PAD);
    CONVFP_WR(EFFECT_PIXEL, cv.WOUT*cv.HOUT);
    CONVFP_WR(IN_BASE, Q0);
    CONVFP_WR(WT_BASE, Q1);
    CONVFP_WR(WT_SIZE_BITS, cv.WT_BITS);
    CONVFP_WR(OUT_BASE, Q2);
    CONVFP_WR(ACT, (0u<<1)|0u);
    CONVFP_WR(PAD, ACC_FLD(CONVFP_PY, cv.PY) | ACC_FLD(CONVFP_PX, cv.PX));
    CONVFP_WR(STRIDE, ACC_FLD(CONVFP_SX, cv.SX) | ACC_FLD(CONVFP_SY, cv.SY));
    CONVFP_WR(KERNEL, ACC_FLD(CONVFP_KX, cv.KX) | ACC_FLD(CONVFP_KY, cv.KY));
    CONVFP_WR(REUSE, (0u<<1)|0u);
    CONVFP_WR(BN_BASE, 0);
    CONVFP_WR(RESADD_BASE, res ? Q3 : 0);
    CONVFP_WR(POST_RELU, 0);
    CONVFP_WR(IN_SURFACE_STRIDE, cv.DAT_IN_SURF);
    CONVFP_WR(IN_LINE_STRIDE, cv.DAT_IN_LINE);
    CONVFP_WR(OUT_SURFACE_STRIDE, cv.DAT_OUT_SURF);
    CONVFP_WR(OUT_LINE_STRIDE, cv.DAT_OUT_LINE);
    CONVFP_WR(LAUNCH, res ? 0x51F : 0x11F); CONVFP_START(CONVFP_SUBFUNC_CONV);
    poll_done(ACC_WIN_CONVFP);
}
static int cmd_conv_impl(int res,int argc,char**argv){
    cv.CHIN =opt_int(argc,argv,"chin",16);
    cv.CHOUT=opt_int(argc,argv,"chout",8);
    cv.WIN  =opt_int(argc,argv,"win",4);
    cv.HIN  =opt_int(argc,argv,"hin",4);
    cv.KX   =opt_int(argc,argv,"kx",2);
    cv.KY   =opt_int(argc,argv,"ky",2);
    cv.SX   =opt_int(argc,argv,"sx",1);
    cv.SY   =opt_int(argc,argv,"sy",1);
    cv.PX   =opt_int(argc,argv,"px",0);
    cv.PY   =opt_int(argc,argv,"py",0);
    const char*nm=res?"convres":"conv";
    if(dim_bad(nm,"chin",cv.CHIN,1)||dim_bad(nm,"chout",cv.CHOUT,1)||
       dim_bad(nm,"win",cv.WIN,1)||dim_bad(nm,"hin",cv.HIN,1)||
       dim_bad(nm,"kx",cv.KX,1)||dim_bad(nm,"ky",cv.KY,1)||
       dim_bad(nm,"sx",cv.SX,1)||dim_bad(nm,"sy",cv.SY,1)||
       dim_bad(nm,"px",cv.PX,0)||dim_bad(nm,"py",cv.PY,0)) return 1;
    cv.WOUT=(cv.WIN+2*cv.PX-cv.KX)/cv.SX+1;
    cv.HOUT=(cv.HIN+2*cv.PY-cv.KY)/cv.SY+1;
    if(cv.WOUT<=0||cv.HOUT<=0){ printf("  %s: degenerate output size\n",nm); return 1; }
    cv.CHIN_DT=(cv.CHIN+TOUT-1)/TOUT;
    cv.CHOUT_DT=(cv.CHOUT+TOUT-1)/TOUT;
    cv.WTCHIN_DT=(cv.CHIN+CV_TIN-1)/CV_TIN;        // pad CHin to Tin=16
    cv.CHOUT_PAD=cv.CHOUT_DT*TOUT;
    cv.CHIN_PAD=cv.WTCHIN_DT*CV_TIN;
    // DMA pool checks: feature, weight (bits->bytes), output, residual. They come first, in
    // 64 bits from the bare dimensions: the int surface / weight-bit products below are only
    // formed once every region is known to fit (so they are at most 1MB / 8Mbit).
    uint64_t feat_need=sz_mul(cv.CHIN_DT,sz_mul(PIX,sz_mul(cv.WIN,cv.HIN)));
    uint64_t wt_bits=sz_mul(sz_mul(sz_mul(cv.KX,cv.KY),sz_mul(cv.CHOUT_PAD,cv.CHIN_PAD)),CV_WT_DW);
    uint64_t wt_need=wt_bits/8+(wt_bits%8!=0);
    uint64_t out_need=sz_add(sz_mul(cv.CHOUT_DT,sz_mul(PIX,sz_mul(cv.WOUT,cv.HOUT))),256);
    if(dma_fit(feat_need,nm,"feature")||dma_fit(wt_need,nm,"weight")||dma_fit(out_need,nm,"output"))
        return 1;
    if(res && dma_fit(out_need,nm,"residual")) return 1;
    cv.DAT_IN_SURF=PIX*cv.WIN*cv.HIN;
    cv.DAT_IN_LINE=PIX*cv.WIN;
    cv.DAT_OUT_SURF=PIX*cv.WOUT*cv.HOUT;
    cv.DAT_OUT_LINE=PIX*cv.WOUT;
    cv.WT_BITS=cv.KX*cv.KY*cv.CHOUT_PAD*cv.CHIN_PAD*CV_WT_DW;
    unsigned out_b=(unsigned)out_need;

    cv_Wq=malloc((size_t)cv.CHOUT*cv.CHIN*cv.KY*cv.KX*sizeof(int8_t));
    float *feat=malloc((size_t)cv.HIN*cv.WIN*cv.CHIN*sizeof(float));
    float *resv=malloc((size_t)cv.HOUT*cv.WOUT*cv.CHOUT*sizeof(float));
    float *golden=malloc((size_t)cv.HOUT*cv.WOUT*cv.CHOUT*sizeof(float));
    if(!cv_Wq||!feat||!resv||!golden){ printf("  %s: OOM\n",nm);
        free(cv_Wq);free(feat);free(resv);free(golden); return 1; }
    #define FEAT(hi,wi,ci) feat[((hi)*cv.WIN+(wi))*cv.CHIN+(ci)]
    #define RESV(ho,wo,co) resv[((ho)*cv.WOUT+(wo))*cv.CHOUT+(co)]
    #define GOLD(ho,wo,co) golden[((ho)*cv.WOUT+(wo))*cv.CHOUT+(co)]
    for(int co=0;co<cv.CHOUT;co++)
     for(int ci=0;ci<cv.CHIN;ci++)
      for(int ky=0;ky<cv.KY;ky++)
       for(int kx=0;kx<cv.KX;kx++)
        cv_Wq[((co*cv.CHIN+ci)*cv.KY+ky)*cv.KX+kx]=(int8_t)(((co+ci*2+ky*3+kx*5)%9)-4);
    cv_build_weight();
    for(int hi=0;hi<cv.HIN;hi++)
     for(int wi=0;wi<cv.WIN;wi++)
      for(int ci=0;ci<cv.CHIN;ci++){
        float x=(float)(((hi*5+wi*3+ci*7)%16))/32.0f;
        u16 h=float_to_half(x); cv_feat_put(hi,wi,ci,h);
        FEAT(hi,wi,ci)=half_to_float(h);
      }
    for(int ho=0;ho<cv.HOUT;ho++)
     for(int wo=0;wo<cv.WOUT;wo++)
      for(int co=0;co<cv.CHOUT;co++){
        float x=(float)(((ho*3+wo*7+co*5)%16))/16.0f-0.4f;
        if(res){ u16 h=float_to_half(x); cv_res_put(ho,wo,co,h); RESV(ho,wo,co)=half_to_float(h); }
        else RESV(ho,wo,co)=0.0f;
      }
    for(int co=0;co<cv.CHOUT;co++)
     for(int ho=0;ho<cv.HOUT;ho++)
      for(int wo=0;wo<cv.WOUT;wo++){
        float acc=0;
        for(int ky=0;ky<cv.KY;ky++)
         for(int kx=0;kx<cv.KX;kx++)
          for(int ci=0;ci<cv.CHIN;ci++){
            int hi=cv.SY*ho+ky-cv.PY, wi=cv.SX*wo+kx-cv.PX;
            float d=(hi<0||hi>=cv.HIN||wi<0||wi>=cv.WIN)?0.0f:FEAT(hi,wi,ci);
            acc+=d*(float)cv_wq(co,ci,ky,kx);
          }
        GOLD(ho,wo,co)=acc+RESV(ho,wo,co);
      }
    zero_region(P2, out_b);
    cv_run_hw(res);
    int err=0;
    for(int ho=0;ho<cv.HOUT;ho++)
     for(int wo=0;wo<cv.WOUT;wo++)
      for(int co=0;co<cv.CHOUT;co++){
        float hw=half_to_float(cv_out_get(ho,wo,co));
        float sw=GOLD(ho,wo,co), diff=hw-sw;
        float rel=diff/(sw>=0?sw+1e-6f:sw-1e-6f);
        if(((rel>0.03f)||(rel<-0.03f))&&((diff>0.03f)||(diff<-0.03f))) err++;
      }
    int checked=cv.HOUT*cv.WOUT*cv.CHOUT;
    free(cv_Wq);free(feat);free(resv);free(golden);
    #undef FEAT
    #undef RESV
    #undef GOLD
    printf("  %s: checked %d, %s\n", nm, checked, err?"FAIL":"PASS");
    return err?1:0;
}
static int cmd_conv(int argc,char**argv){ return cmd_conv_impl(0,argc,argv); }
static int cmd_convres(int argc,char**argv){ return cmd_conv_impl(1,argc,argv); }

//================================================================
// 7. Softmax: causal-masked row-softmax  (Token=64, Head=1)
//    feature@P0/Q0, out@P2/Q2
//================================================================
#define SM_NEED_MASK 1
#define SM_LAST_TOK  0

// runtime softmax geometry: ROWS = TOKEN*HEAD (one causal attention matrix per
// head, each TOKEN rows x TOKEN cols). GROUP_SPAN spans all rows.
static int sm_token, sm_head, sm_rows, sm_chin_dt, sm_chout_dt, sm_group_span;

static void sm_put(volatile uint8_t *base,int w,int ch,u16 v){
    unsigned off=(ch/TOUT)*sm_group_span + w*TOUT*2 + (ch%TOUT)*2;
    *(volatile u16*)(base+off)=v;
}
static u16 sm_get_in(int w,int ch){
    unsigned off=(ch/TOUT)*sm_group_span + w*TOUT*2 + (ch%TOUT)*2;
    return *(volatile u16*)(P0+off);
}
static u16 sm_get_out(int w,int ch){
    unsigned off=(ch/TOUT)*sm_group_span + w*TOUT*2 + (ch%TOUT)*2;
    return *(volatile u16*)(P2+off);
}
static void sm_run_hw(void){
    int in_line=PIX*sm_rows, in_surf=in_line*sm_chin_dt;
    int out_line=PIX*sm_rows;
    SOFTMAX_WR(MASK, SM_NEED_MASK);
    SOFTMAX_WR(IN_BASE, Q0);
    SOFTMAX_WR(HSTRIDE, in_surf);
    SOFTMAX_WR(IN_GSTRIDE, in_line);
    SOFTMAX_WR(OUT_BASE, Q2);
    SOFTMAX_WR(OUT_GSTRIDE, out_line);
    SOFTMAX_WR(HEADS, sm_head);
    SOFTMAX_WR(N, sm_token);
    SOFTMAX_WR(M, sm_rows);
    SOFTMAX_WR(MASK_OFFSET, SM_LAST_TOK);
    SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX);
    poll_done(ACC_WIN_SOFTMAX);
}
static int cmd_softmax(int argc, char**argv){
    sm_token=opt_int(argc,argv,"token",64);
    sm_head =opt_int(argc,argv,"head",1);
    if(dim_bad("softmax","token",sm_token,1)||dim_bad("softmax","head",sm_head,1)) return 1;
    sm_chin_dt=(sm_token+TOUT-1)/TOUT;
    sm_chout_dt=(sm_token+TOUT-1)/TOUT;
    // input/output each: chin_dt surfaces of group_span = PIX*token*head bytes. Checked in
    // 64 bits before the int row count / span are formed.
    uint64_t span_need=sz_mul(PIX,sz_mul(sm_token,sm_head));
    uint64_t in_need=sz_mul(sm_chin_dt,span_need);
    uint64_t out_need=sz_mul(sm_chout_dt,span_need);
    if(dma_fit(in_need,"softmax","input")||dma_fit(out_need,"softmax","output")) return 1;
    sm_rows=sm_token*sm_head;
    sm_group_span=PIX*sm_rows;
    int sm_chin=sm_chin_dt*TOUT;                    // CHin padded to Tout
    for(int w=0;w<sm_rows;w++)
     for(int ch=0;ch<sm_chin;ch++){
        u16 hv;
        if(ch<sm_token){ int s=w*sm_token+ch; hv=float_to_half((float)(s%128)/256.0f); }
        else hv=0xfbff;                       // -65504 padding
        sm_put(P0,w,ch,hv);
     }
    for(int w=0;w<sm_rows;w++)
     for(int ch=0;ch<sm_chout_dt*TOUT;ch++) sm_put(P2,w,ch,0x0000);
    sm_run_hw();
    float *gxs=malloc((size_t)sm_token*sizeof(float));
    float *exg=malloc((size_t)sm_token*sizeof(float));
    if(!gxs||!exg){ printf("  softmax: OOM\n"); free(gxs);free(exg); return 1; }
    int err=0;
    for(int w=0;w<sm_rows;w++){
        int rh=w%sm_token;                          // row index within its head
        int nml=SM_NEED_MASK?(SM_LAST_TOK+rh+1):sm_token; if(nml>sm_token) nml=sm_token;
        for(int ch=0;ch<sm_token;ch++)
            gxs[ch]=(ch<nml)?half_to_float(sm_get_in(w,ch)):-65504.0f;
        float mx=gxs[0]; for(int ch=1;ch<sm_token;ch++) if(gxs[ch]>mx) mx=gxs[ch];
        float esum=0.0f;
        for(int ch=0;ch<sm_token;ch++){ exg[ch]=expf(gxs[ch]-mx); esum+=exg[ch]; }
        for(int ch=0;ch<sm_chout_dt*TOUT;ch++){
            float sw=(ch<sm_token)?(exg[ch]/esum):0.0f;
            sw=half_to_float(float_to_half(sw));
            float hw=half_to_float(sm_get_out(w,ch)), diff=hw-sw;
            float rel=diff/(sw+1e-6f);
            if(((rel>0.01f)||(rel<-0.01f))&&((diff>0.01f)||(diff<-0.01f))) err++;
        }
    }
    free(gxs);free(exg);
    printf("  softmax: checked %d, %s\n", sm_rows*sm_chout_dt*TOUT, err?"FAIL":"PASS");
    return err?1:0;
}

//================================================================
// 8. LayerNorm:  out=(x-mean)*rstd*gamma+bias  (Token=250, CHIN=32)
//    feature@P0/Q0, gamma/bias@P1/Q1, out@P2/Q2
//================================================================
#define LN_LAYER    1

// runtime layernorm geometry. IN_SURF/OUT_SURF = ROWS*TOUT*2.
static int ln_token, ln_chin, ln_rows, ln_chin_dt, ln_surf;

static void ln_put(volatile uint8_t *base,int w,int ch,u16 v){
    unsigned off=(ch/TOUT)*ln_surf + w*TOUT*2 + (ch%TOUT)*2;
    *(volatile u16*)(base+off)=v;
}
static u16 ln_get(int w,int ch){
    unsigned off=(ch/TOUT)*ln_surf + w*TOUT*2 + (ch%TOUT)*2;
    return *(volatile u16*)(P2+off);
}
// gamma/bias in P1: seg0=gamma, seg1=bias; byte=(seg*CHIN_DT+ch/8)*16+(ch%8)*2
static void ln_wt_put(int seg,int ch,u16 v){
    unsigned slot=(unsigned)seg*ln_chin_dt + (ch/TOUT);
    *(volatile u16*)(P1+slot*16+(ch%TOUT)*2)=v;
}
static void ln_run_hw(void){
    uint32_t recipCH=f2fp20(1.0f/(float)ln_chin);
    LN_WR(GB_BASE, Q1);
    LN_WR(IN_BASE, Q0);
    LN_WR(IN_GSTRIDE, ln_surf);
    LN_WR(OUT_BASE, Q2);
    LN_WR(OUT_GSTRIDE, ln_surf);
    LN_WR(N, ln_chin);
    LN_WR(M, ln_rows);
    LN_WR(M_VALID, ln_token);
    LN_WR(INV_N, recipCH);
    LN_WR(NORM, LN_LAYER ? 0 : LN_RMS_MASK);       // LN_LAYER:1 = LayerNorm,0 = RMSNorm
    LN_START(LN_SUBFUNC_NORM);
    poll_done(ACC_WIN_LN);
}
static int cmd_layernorm(int argc, char**argv){
    ln_token=opt_int(argc,argv,"token",250);
    ln_chin =opt_int(argc,argv,"chin",32);
    if(dim_bad("layernorm","token",ln_token,1)||dim_bad("layernorm","chin",ln_chin,1)) return 1;
    ln_rows=ln_token;
    ln_chin_dt=(ln_chin+TOUT-1)/TOUT;
    ln_surf=ln_rows*TOUT*2;
    // input/output each: chin_dt surfaces of ln_surf bytes.
    uint64_t io_need=sz_add(sz_mul(ln_chin_dt,ln_surf),256);
    if(dma_fit(io_need,"layernorm","input")||dma_fit(io_need,"layernorm","output")) return 1;
    unsigned io_b=(unsigned)io_need;
    float *gamma=malloc((size_t)ln_chin*sizeof(float));
    float *beta =malloc((size_t)ln_chin*sizeof(float));
    float *xs   =malloc((size_t)ln_chin*sizeof(float));
    int chk_rows=ln_rows<8?ln_rows:8;
    const int CHK_LO=ln_rows-chk_rows;
    float *golden=malloc((size_t)chk_rows*ln_chin*sizeof(float));
    if(!gamma||!beta||!xs||!golden){ printf("  layernorm: OOM\n");
        free(gamma);free(beta);free(xs);free(golden); return 1; }
    for(int ch=0;ch<ln_chin;ch++){
        float g=(float)(((ch*3)%16))/64.0f;
        float b=(float)(((ch*7)%16))/8.0f-1.0f;
        u16 hg=float_to_half(g), hb=float_to_half(b);
        ln_wt_put(0,ch,hg); ln_wt_put(1,ch,hb);
        gamma[ch]=half_to_float(hg); beta[ch]=half_to_float(hb);
    }
    for(int w=0;w<ln_rows;w++){
        float sum=0, sq=0;
        for(int ch=0;ch<ln_chin;ch++){
            float x=(float)(((w*5+ch*7)%16))/16.0f-0.4f;
            u16 h=float_to_half(x); ln_put(P0,w,ch,h);
            xs[ch]=half_to_float(h); sum+=xs[ch]; sq+=xs[ch]*xs[ch];
        }
        if(w>=CHK_LO){
            float mean=sum/ln_chin, var=sq/ln_chin-mean*mean;
            float rstd=1.0f/sqrtf(var+1e-6f);
            for(int ch=0;ch<ln_chin;ch++)
                golden[(w-CHK_LO)*ln_chin+ch]=(xs[ch]-mean)*rstd*gamma[ch]+beta[ch];
        }
    }
    zero_region(P2, io_b);
    ln_run_hw();
    int err=0;
    for(int w=CHK_LO;w<ln_rows;w++)
        for(int ch=0;ch<ln_chin;ch++){
            float hw=half_to_float(ln_get(w,ch));
            float sw=golden[(w-CHK_LO)*ln_chin+ch], diff=hw-sw;
            float rel=diff/(sw>=0?sw+1e-6f:sw-1e-6f);
            if(((rel>0.02f)||(rel<-0.02f))&&((diff>0.02f)||(diff<-0.02f))) err++;
        }
    free(gamma);free(beta);free(xs);free(golden);
    printf("  layernorm: checked %d, %s\n", chk_rows*ln_chin, err?"FAIL":"PASS");
    return err?1:0;
}

//================================================================
// operator dispatch table. `usage` lists tunable --dims and their defaults.
//================================================================
static struct { const char*name; int(*fn)(int,char**); const char*usage; } OPS[] = {
    {"elementwise", cmd_elementwise, "--win 64 --chin 64 --mode 0(add)/1(sub)/2(mul)"},
    {"chpool",      cmd_chpool,      "--win 250 --chin 32"},
    {"mvm",         cmd_mvm,         "--token 16 --wout 8"},
    {"mvmtrp",      cmd_mvmtrp,      "--token 16 --wi 8"},
    {"filter",      cmd_filter,      "--num 10000 --tap 167 (size currently fixed)"},
    {"conv",        cmd_conv,        "--chin 16 --chout 8 --win 4 --hin 4 --kx 2 --ky 2 --sx 1 --sy 1 --px 0 --py 0"},
    {"convres",     cmd_convres,     "--chin 16 --chout 8 --win 4 --hin 4 --kx 2 --ky 2 --sx 1 --sy 1 --px 0 --py 0"},
    {"softmax",     cmd_softmax,     "--token 64 --head 1"},
    {"layernorm",   cmd_layernorm,   "--token 250 --chin 32"},
    {0,0,0}
};

static void print_usage(void){
    printf("usage: acc_demo <op> [--dim val ...] | all\n");
    printf("  HW-fixed: Tout=8, Tin=16, AXI burst=32, FP16, Tb=1; DMA pool 1MB/region.\n");
    printf("  operators (tunable dims + defaults):\n");
    for(int i=0; OPS[i].name; i++)
        printf("    %-12s %s\n", OPS[i].name, OPS[i].usage);
}

int main(int argc, char**argv){
    if (yacc_open()) return 1;
    regions_init();
    model_sw0();
    if(argc<2){ print_usage(); return 0; }
    int rc=0;
    int matched=0;
    int all=!strcmp(argv[1],"all");
    for(int i=0; OPS[i].name; i++){
        if(all || !strcmp(argv[1],OPS[i].name)){
            matched=1;
            printf("[%s]\n", OPS[i].name);
            // pass argv slice AFTER the op name to the operator.
            rc |= OPS[i].fn(argc-2, argv+2);
            if(!all) return rc;
        }
    }
    if(!matched){ printf("unknown op: %s\n", argv[1]); return 2; }
    printf(rc?"\n==== SOME FAILED ====\n":"\n==== ALL PASS ====\n");
    return rc;
}
