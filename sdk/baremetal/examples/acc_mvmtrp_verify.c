//-----------------------------------------------------------------
// acc_mvmtrp_verify.c
//-----------------------------------------------------------------
// Self-checking MVM "afterTRP" test.
// FAITHFUL port of upstream sim_MVM_afterTRP
// (tasks_driver_DDR_MVM_afterTRP.vh + upstream yokatta_soc_tb.sv).
//
// TRP transposes the dim model vs F2W:
//   Width_in  = MAX_CH_per_HEAD = 8   (reduction length)
//   Width_out = Token                 (output length)
//   CHin  = ceil(Width_in /Tout)*Tout = 8
//   CHout = ceil(Width_out/Tout)*Tout
//   Win = Wout = Height = Token-last_token
//   Hin = Hout = 1
//   WT_CHin = Token (weight rows), WT_CHout = Width_in (=8)
//
// Math (TRP_RunMVMFP16_soft):
//   out[wout][chout] = ( sum_{chin<Width_in} feat[win=wout][chin] * Wt[chout][chin] )
//                      * (1/sqrt(CHin))
//   where Wt storage is wt[a][b], golden reads Wt[chout][chin] -> wt[chout][chin].
//
// Register sequence EXACTLY mirrors RunDDR_MVM_afterTRP:
//   +11 = CHin, +12 = Token, +13 = Token-last_token,
//   +14 = FP20(1/sqrt(Width_in)), +17 = 0x02 (TRP start).
//-----------------------------------------------------------------
#include "../bm.h"
#include "acc_addr_map.h"
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

#define TOUT      8
#define TOKEN     16          // sim-shrunk (tb uses 250)
#define LAST_TOKEN 0
#define HEIGHT    (TOKEN - LAST_TOKEN)   // Win = Wout
#define WIDTH_IN  8           // = MAX_CH_per_HEAD (reduction)
#define WIDTH_OUT TOKEN       // output length

#define CHIN   (((WIDTH_IN  + TOUT-1)/TOUT)*TOUT)   // 8
#define CHOUT  (((WIDTH_OUT + TOUT-1)/TOUT)*TOUT)
#define CHIN_DIV_TOUT  ((CHIN  + TOUT-1)/TOUT)
#define CHOUT_DIV_TOUT ((CHOUT + TOUT-1)/TOUT)
#define WT_CHIN  TOKEN                              // weight rows
#define WT_CHOUT WIDTH_IN                           // 8
#define WT_CHOUT_DIV_TOUT ((WT_CHOUT + TOUT-1)/TOUT)

#define PIXEL_DATA_BYTES 16

#define DAT_IN_BASE   0x80100000u
#define WT_BASE       0x80300000u
#define DAT_OUT_BASE  0x80500000u

#define DAT_IN_HEAD_STRIDE   (PIXEL_DATA_BYTES * HEIGHT * 1 * CHIN_DIV_TOUT)
#define DAT_IN_LINE_STRIDE   (PIXEL_DATA_BYTES * HEIGHT * 1)
#define WT_IN_HEAD_STRIDE    (PIXEL_DATA_BYTES * WT_CHIN * WT_CHOUT_DIV_TOUT)
#define WT_IN_LINE_STRIDE    (PIXEL_DATA_BYTES * WT_CHIN)
#define DAT_OUT_HEAD_STRIDE  (PIXEL_DATA_BYTES * HEIGHT * 1 * CHOUT_DIV_TOUT)
#define DAT_OUT_LINE_STRIDE  (PIXEL_DATA_BYTES * HEIGHT * 1)

typedef unsigned short u16;
static float half_to_float(u16 h){
    unsigned s=(h>>15)&1,e=(h>>10)&0x1f,m=h&0x3ff; float v;
    if(e==0){ v=(float)m/1024.0f; for(int i=0;i<14;i++) v/=2.0f; }
    else if(e==0x1f){ v=1e30f; }
    else { v=1.0f+(float)m/1024.0f; int ee=(int)e-15;
           if(ee>=0) for(int i=0;i<ee;i++) v*=2.0f; else for(int i=0;i<-ee;i++) v/=2.0f; }
    return s?-v:v;
}
static u16 float_to_half(float f){
    unsigned s=0; if(f<0){s=1;f=-f;} if(f==0.0f) return (u16)(s<<15);
    int e=0; while(f>=2.0f){f/=2.0f;e++;} while(f<1.0f){f*=2.0f;e--;}
    int exp=e+15; if(exp<=0) return (u16)(s<<15); if(exp>=31) return (u16)((s<<15)|(0x1f<<10));
    unsigned m=(unsigned)((f-1.0f)*1024.0f+0.5f); if(m>=1024){m=0;exp++;}
    return (u16)((s<<15)|((exp&0x1f)<<10)|(m&0x3ff));
}

// float -> FP20 (1-6-13), mirrors basic_tasks.vh real_to_FP20.
// Build FP32 bit pattern from float, then apply the same field surgery.
static uint32_t f32bits(float f){
    union { float f; uint32_t u; } x; x.f=f; return x.u;
}
static uint32_t float_to_fp20(float f){
    uint32_t b=f32bits(f);
    unsigned s=(b>>31)&1, e=(b>>23)&0xff, frac=b&0x7fffff;
    unsigned o_e, o_m;
    if(e<84){ s=0; o_e=0; o_m=0; }
    else if(e>=159){ o_e=0x3e; o_m=0x1fff; }
    else if(e>=97){
        o_e=e-96;
        unsigned mt = (frac>>9)&1 ? frac + 0x400 : frac;   // round bit 9
        o_m = (mt>>10)&0x1fff;                              // bits [22:10]
    } else {
        o_e=0;
        unsigned r=97-e;
        unsigned im = (1u<<23)|frac;
        unsigned c=(im>>(9+r))&1;
        unsigned im1 = c ? (im>>r)+0x400 : (im>>r);
        o_m=(im1>>10)&0x1fff;
    }
    return (s<<19)|((o_e&0x3f)<<13)|(o_m&0x1fff);
}

// ---- DDR layouts (basic_tasks.vh) ----
static void feat_put(int win,int chin,u16 v){
    unsigned mem = (unsigned)(chin/TOUT)*HEIGHT + win;
    *(volatile u16*)(DAT_IN_BASE + mem*16 + (chin%TOUT)*2)=v;
}
static u16 out_get(int wout,int chout){
    unsigned mem = (unsigned)(chout/TOUT)*HEIGHT + wout;
    return *(volatile u16*)(DAT_OUT_BASE + mem*16 + (chout%TOUT)*2);
}
// General_Map_Wt_TRP_Data: mem[WT_CHin*(k/Tout)+j], j=row(WT_CHin), k=col(WT_CHout)
// golden reads Wt[chout][chin] -> wt[a=chout][b=chin], so a is the row, b the col.
static void wt_put(int a,int b,u16 v){    // a in [0,WT_CHIN), b in [0,WT_CHOUT)
    unsigned mem = (unsigned)(b/TOUT)*WT_CHIN + a;
    *(volatile u16*)(WT_BASE + mem*16 + (b%TOUT)*2)=v;
}

static void run_mvm_trp(void){
    uint32_t rdata=0;
    uint32_t head_cfg = (0u<<16) | 1u;   // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    // 1/sqrt(Width_in) -> FP20
    float recip = 1.0f; { float x=(float)WIDTH_IN, g=1.0f;
        for(int i=0;i<40;i++) g=0.5f*(g + x/g); recip=1.0f/g; }   // g≈sqrt(x)
    uint32_t fp20 = float_to_fp20(recip);
    GEMM_WR(WT_BASE, WT_BASE);
    GEMM_WR(ACT_BASE, DAT_IN_BASE);
    GEMM_WR(ACT_HSTRIDE, DAT_IN_HEAD_STRIDE);
    GEMM_WR(ACT_GSTRIDE, DAT_IN_LINE_STRIDE);
    GEMM_WR(OUT_BASE, DAT_OUT_BASE);
    GEMM_WR(OUT_HSTRIDE, DAT_OUT_HEAD_STRIDE);
    GEMM_WR(OUT_GSTRIDE, DAT_OUT_LINE_STRIDE);
    GEMM_WR(WT_HSTRIDE, WT_IN_HEAD_STRIDE);
    GEMM_WR(WT_GSTRIDE, WT_IN_LINE_STRIDE);
    GEMM_WR(K, CHIN);                   // k = 归约长度(通道数)
    GEMM_WR(N, TOKEN);                  // n = 输出个数(key 数)
    GEMM_WR(M, TOKEN - LAST_TOKEN);     // m = 行数
    GEMM_WR(SCALE, fp20);                   // FP20(1/sqrt(Width_in))
    GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25));
    GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_ABT);                   // TRP start
    uart_puts("fp20 rsqrt="); uart_puthex(fp20); uart_puts("\n");
    int timeout=20000000;
    while(rdata!=1 && --timeout>0) rdata=GEMM_DONE();
    uart_puts(timeout>0?"TRP done!\n":"TRP TIMEOUT\n");
}

int main(void){
    uart_puts("\n==== Aivado MVM (afterTRP) self-checking test ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    // sqrt(WIDTH_IN) scale, computed in float. 用真实归约长度 WIDTH_IN(=8),
    // 非 Tout 补齐后的 CHIN:Tout=16 时 CHIN=16 会让 scale 偏小 √2(hw 侧 reg+14=1/sqrt(WIDTH_IN))。
    float sq=1.0f; { float x=(float)WIDTH_IN, g=1.0f;
        for(int i=0;i<40;i++) g=0.5f*(g + x/g); sq=g; }
    float scale=1.0f/sq;

    // weights wt[a=chout(<TOKEN)][b=chin(<WIDTH_IN)]
    static float W[TOKEN][WIDTH_IN];
    for(int a=0;a<TOKEN;a++)
        for(int b=0;b<WIDTH_IN;b++){
            float w=(float)(((a*3+b*5)%16))/16.0f - 0.5f;
            u16 h=float_to_half(w); wt_put(a,b,h);
            W[a][b]=half_to_float(h);
        }

    // feature[win][chin<WIDTH_IN] + golden
    static float golden[HEIGHT][WIDTH_OUT];
    for(int win=0;win<HEIGHT;win++){
        float xs[WIDTH_IN];
        for(int ci=0;ci<WIDTH_IN;ci++){
            float x=(float)(((win*7+ci*3)%16))/16.0f;
            u16 h=float_to_half(x); feat_put(win,ci,h);
            xs[ci]=half_to_float(h);
        }
        for(int co=0;co<WIDTH_OUT;co++){
            float acc=0;
            for(int ci=0;ci<WIDTH_IN;ci++) acc+=xs[ci]*W[co][ci];
            golden[win][co]=acc*scale;
        }
    }
    for(int i=0;i<HEIGHT*CHOUT_DIV_TOUT*16/4 + 64;i++) *(volatile uint32_t*)(DAT_OUT_BASE+i*4)=0;
    dcache_flush();
    uart_puts("feature + weights + golden ready\n");

    run_mvm_trp();
    dcache_invalidate();

    int errors=0;
    for(int wout=0;wout<HEIGHT;wout++)
        for(int co=0;co<WIDTH_OUT;co++){
            float hw=half_to_float(out_get(wout,co));
            float sw=golden[wout][co];
            float diff=hw-sw, rel=diff/(sw>=0?sw+1e-6f:sw-1e-6f);
            int bad=((rel>0.03f)||(rel<-0.03f)) && ((diff>0.02f)||(diff<-0.02f));
            if(bad){
                errors++;
                if(errors<=12){
                    uart_puts("  MISMATCH w="); uart_puthex(wout); uart_puts(" co="); uart_puthex(co);
                    uart_puts(" hw*1e3="); uart_puthex((uint32_t)(hw*1000.0f));
                    uart_puts(" sw*1e3="); uart_puthex((uint32_t)(sw*1000.0f)); uart_puts("\n");
                }
            }
        }
    uart_puts("checked = "); uart_puthex(HEIGHT*WIDTH_OUT); uart_puts("\n");
    uart_puts(errors==0 ? "==== TRP VERIFY PASS ====\n" : "==== TRP VERIFY FAIL ====\n");
    for(;;){}
    return 0;
}
