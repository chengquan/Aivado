//-----------------------------------------------------------------
// acc_softmax_verify.c
//-----------------------------------------------------------------
// Self-checking Softmax test (mirrors upstream sim_softmax).
//   input  feature [Hin=1][Win=ROWS][CHin=TOKEN]   (FP16, mapped layout)
//   per row: y = softmax(x) = exp(x-max)/sum(exp(x-max))   (no mask)
//   output feature [Hout=1][Wout=ROWS][CHout=TOKEN]
// golden computed in float, compared to accelerator output with the
// original tb tolerance (rel>1% AND abs>0.01). FP16 rounding -> small
// errors are expected and tolerated.
//-----------------------------------------------------------------
#include "../bm.h"
#include "acc_addr_map.h"
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

#define TOUT              8
#define PIXEL_DATA_BYTES  16

// FULL production scale, IDENTICAL to sim_softmax tb (upstream yokatta_soc_tb.sv) and
// Run_Softmax_Test (softmax.c): Token=250, Feature_Head=4. No down-scaling.
#define TOKEN        250     // tb `Token`
#define FEATURE_HEAD 4       // tb `Feature_Head`
#define ROWS    TOKEN    // SQUARE attention: Win=Height=Wout=Token
                         // causal mask row j -> no_mask_len = last_token+j+1 tokens
#define NEED_MASK 1          // causal mask, like Run_Softmax_Test (1-KV_CACHE_MODE)
#define LAST_TOKEN 0
#define MAX_TOKEN  256       // tb `MAX_TOKEN` : mask region runs [no_mask_len, MAX_TOKEN)

// EXACTLY per tb: CHin = ceil(Width_in/Tout)*Tout = ceil(250/8)*8 = 256
// CHin_div_Tout = 256/8 = 32
#define CHIN            (((TOKEN + TOUT - 1) / TOUT) * TOUT)   // 256
#define CHIN_DIV_TOUT   ((TOKEN + TOUT - 1) / TOUT)            // 32
#define CHOUT_DIV_TOUT  ((TOKEN + TOUT - 1) / TOUT)            // 32

#define DAT_IN_BASE_ADDR   0x80100000u
#define DAT_OUT_BASE_ADDR  0x80400000u

// strides EXACTLY per sim_softmax tb:
//   HEAD == SURFACE stride = Pixel*Win*Hin*CHin_div_Tout (covers all Tout groups
//          of one head; in DRAM consecutive heads are back-to-back, so this is
//          also the per-head byte span -> reg+4/+7 carry this value)
//   LINE  = Pixel*Win*Hin                                (one group's row span)
// (Pixel_Data_Bytes = Tout*MAX_DAT_DW/8 = 8*16/8 = 16)
#define IN_LINE_STRIDE      (PIXEL_DATA_BYTES * ROWS * 1)
#define IN_SURFACE_STRIDE   (PIXEL_DATA_BYTES * ROWS * 1 * CHIN_DIV_TOUT)
#define OUT_LINE_STRIDE     (PIXEL_DATA_BYTES * ROWS * 1)
#define OUT_SURFACE_STRIDE  (PIXEL_DATA_BYTES * ROWS * 1 * CHOUT_DIV_TOUT)
// per-channel-group span used by map_put/get (one group = Pixel*Win bytes)
#define GROUP_SPAN          (PIXEL_DATA_BYTES * ROWS * 1)
// per-head byte span in DRAM (consecutive heads); == HEAD/SURFACE stride above
#define IN_HEAD_SPAN        (PIXEL_DATA_BYTES * ROWS * 1 * CHIN_DIV_TOUT)
#define OUT_HEAD_SPAN       (PIXEL_DATA_BYTES * ROWS * 1 * CHOUT_DIV_TOUT)


//---- baremetal decimal / float printing (no printf available) ----
static void uart_putint(int v){          // signed decimal
    char buf[12]; int n=0; unsigned u;
    if(v<0){ uart_putc('-'); u=(unsigned)(-v); } else u=(unsigned)v;
    if(u==0){ uart_putc('0'); return; }
    while(u){ buf[n++]='0'+(u%10); u/=10; }
    while(n) uart_putc(buf[--n]);
}
// print a float like Verilog %f: integer part + 6 decimal digits (e.g. 0.499023)
static void uart_putfloat(float f){
    if(f<0){ uart_putc('-'); f=-f; }
    int ip=(int)f;                       // integer part
    float frac=f-(float)ip;
    uart_putint(ip); uart_putc('.');
    for(int i=0;i<6;i++){                 // 6 fractional digits
        frac*=10.0f; int d=(int)frac;
        if(d>9) d=9; uart_putc('0'+d); frac-=(float)d;
    }
}

//---- ideal exp() for the golden (baremetal, no libm) — matches v2's $exp ----
// range-reduce x = k*ln2 + r, then exp(r) via Taylor; exp(x)=2^k * exp(r).
static double my_exp(double x){
    if(x < -700.0) return 0.0;            // underflow (masked tokens -> ~0)
    if(x >  700.0) x = 700.0;
    const double LN2 = 0.6931471805599453;
    int k = (int)(x/LN2 + (x>=0?0.5:-0.5));
    double r = x - (double)k*LN2;         // r in ~[-0.35,0.35]
    double t=1.0, s=1.0;                  // exp(r) Taylor
    for(int i=1;i<=14;i++){ t*=r/(double)i; s+=t; }
    // scale by 2^k
    double p=1.0; int n=k<0?-k:k;
    for(int i=0;i<n;i++) p*=2.0;
    return k<0 ? s/p : s*p;
}

//---- IEEE-754 half <-> float ----
typedef unsigned short u16;
static float half_to_float(u16 h){
    unsigned s=(h>>15)&1, e=(h>>10)&0x1f, m=h&0x3ff; float v;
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

//---- FP20 (1-6-13, bias 31) -> float ----
static float fp20_to_float(uint32_t v){
    unsigned s=(v>>19)&1, e=(v>>13)&0x3f, m=v&0x1fff; float r;
    if(e==0){ r=(float)m/8192.0f; for(int i=0;i<30;i++) r/=2.0f; }   // 2^-30 * m/8192
    else { r=1.0f+(float)m/8192.0f; int ee=(int)e-31;
           if(ee>=0) for(int i=0;i<ee;i++) r*=2.0f; else for(int i=0;i<-ee;i++) r/=2.0f; }
    return s?-r:r;
}

//---- BIT-EXACT port of exp_negative_fp16_outFP20_comb (fp/exp_negative_fp16_comb.v)
// in = FP16 bits of (x-Xmax) (<=0). out = FP20 bits of approx exp.
static uint32_t hw_exp_neg_fp16_to_fp20(u16 in){
    const uint32_t coef1=11819;     // 2^13/ln2
    const uint32_t coef2=253622;
    unsigned denormal = ((in>>10)&0x1f)==0;
    uint32_t a_m = (denormal?0:0x400) | (in & 0x3ff);   // {~denormal, in[9:0]}
    unsigned a_e = denormal ? 1 : ((in>>10)&0x1f);
    uint32_t product = coef1 * a_m;                      // 25-bit
    // product_f = {product,5'd0} >> (30-a_e)   (30-bit field)
    uint64_t pf = ((uint64_t)product << 5);
    uint32_t product_f = (uint32_t)(pf >> (30 - a_e)) & 0x3fffffff;
    uint32_t add_out = (coef2 - product_f) & 0xfffff;    // 20-bit
    // linear branch: in < 0xaa66
    unsigned whether_linear = (in < 0xaa66);
    // b_m_1 = 15'h4000 - ({a_m,4'd0} >> (15-a_e))
    uint32_t shifted = ((a_m<<4) >> (15 - a_e)) & 0x7fff;
    uint32_t b_m_1 = (0x4000 - shifted) & 0x7fff;
    uint32_t add_out_1;
    if((b_m_1>>14)&1) add_out_1 = (0u<<19)|(0x1fu<<13)|0;            // {0,6'h1f,13'd0}
    else if(b_m_1&1)  add_out_1 = ((0x1eu<<13)|((b_m_1>>1)&0x1fff)) + 1;
    else              add_out_1 = (0x1eu<<13)|((b_m_1>>1)&0x1fff);
    unsigned underflow = product_f > 253622;
    if(whether_linear) return add_out_1 & 0xfffff;
    return (underflow ? 0 : add_out) & 0xfffff;
}
// hardware-approx exp(x) for x<=0, returns FP20 bits (silicon's exp path)
static uint32_t hw_exp_neg_fp20(float x){
    if(x>0) x=0;
    return hw_exp_neg_fp16_to_fp20(float_to_half(x));
}

//==== BIT-EXACT FP20 ops (fp/*) ====
// appx_FP20addFP20_out_FP20 (combinational form)
static uint32_t fp20_add(uint32_t A,uint32_t B){
    unsigned signA=(A>>19)&1, signB=(B>>19)&1, signR;
    unsigned e_A=(A>>13)&0x3f, e_B=(B>>13)&0x3f;
    unsigned imA = (A&0x7e000)!=0, imB=(B&0x7e000)!=0;
    unsigned fract_a = imA ? (0x2000|(A&0x1fff)) : 0;   // 14-bit
    unsigned fract_b = imB ? (0x2000|(B&0x1fff)) : 0;
    if(e_A>e_B) signR=signA; else if(e_A<e_B) signR=signB;
    else signR=(fract_a>=fract_b)?signA:signB;
    unsigned fa_al,fb_al,e_max,sh;
    if(e_A<e_B){ sh=e_B-e_A; fa_al=((fract_a<<1)>>sh)&0x7fff; fb_al=(fract_b<<1)&0x7fff; e_max=e_B; }
    else if(e_B<e_A){ sh=e_A-e_B; fa_al=(fract_a<<1)&0x7fff; fb_al=((fract_b<<1)>>sh)&0x7fff; e_max=e_A; }
    else { fa_al=(fract_a<<1)&0x7fff; fb_al=(fract_b<<1)&0x7fff; e_max=e_A; }
    unsigned fract_r;
    if(signA==signB) fract_r=(fa_al+fb_al)&0xffff;
    else fract_r=(fa_al>=fb_al)?(fa_al-fb_al)&0xffff:(fb_al-fa_al)&0xffff;
    int zc; for(zc=0; zc<=15; zc++) if((fract_r>>(15-zc))&1) break; if(zc>15) zc=16;
    unsigned result_m; int e_R;
    if(fract_r!=0){ unsigned t=(fract_r<<zc)&0xffff; result_m=(t>>2)&0x1fff; e_R=(int)e_max+1-zc; }
    else { e_R=0; result_m=fract_r&0x1fff; }
    if(e_R<=0) return (signR<<19);                       // underflow -> 0
    if(e_R>=63) return (signR<<19)|(62<<13)|0x1fff;      // overflow
    return (signR<<19)|((e_R&0x3f)<<13)|(result_m&0x1fff);
}
// appx_extra3bit_FP20multFP20_out_FP20
static uint32_t fp20_mul(uint32_t A,uint32_t B){
    unsigned expA=(A>>13)&0x3f, expB=(B>>13)&0x3f;
    unsigned manA=A&0x1fff, manB=B&0x1fff;
    unsigned fracA_tmp = (expA==0)? ((manA>>10)<<10) : (0x2000|manA);  // 14-bit
    unsigned fracB_tmp = (expB==0)? ((manB>>10)<<10) : (0x2000|manB);
    unsigned fracA = (expA==0 && ((manA>>8)&3)==3) ? fracA_tmp+0x400 : fracA_tmp;
    unsigned fracB = (expB==0 && ((manB>>8)&3)==3) ? fracB_tmp+0x400 : fracB_tmp;
    int e_a = (expA==0)? (int)expA-30 : (int)expA-31;
    int e_b = (expB==0)? (int)expB-30 : (int)expB-31;
    unsigned man_r = fracA*fracB;                        // up to 28 bits
    int result_e_tmp=0; unsigned result_m_tmp0=0; int top;
    for(top=27; top>=20; top--){ if((man_r>>top)&1){ result_e_tmp=e_a+e_b+(top+5); result_m_tmp0=(man_r>>(top-13))&0x3fff; break; } }
    if(top<20){ result_e_tmp=0; result_m_tmp0=0; }
    int result_e; unsigned result_m;
    if(result_e_tmp<=0){ result_e=0; unsigned m1=(result_m_tmp0>>1)&0x1fff; int rc=-result_e_tmp;
                         result_m = (result_e_tmp<=-13)?0:(m1>>rc); }
    else { result_e=result_e_tmp; result_m=result_m_tmp0&0x1fff; }
    unsigned result_s=((A>>19)&1)^((B>>19)&1);
    int ov = result_e>=63; int un = ((result_e<<13)|result_m)==0;
    if(un) return (result_s<<19);
    if(ov) return (result_s<<19)|(62<<13)|0x1fff;
    return (result_s<<19)|((result_e&0x3f)<<13)|(result_m&0x1fff);
}
// FP20_recip_sqrt: Quake fast inverse-sqrt in FP20, magic 0x5CDB6, one Newton step
static uint32_t fp20_recip_sqrt(uint32_t in){
    const uint32_t MAGIC=0x5CDB6, FP20_1p5=0x3f000; // 0_011111_1000000000000 = 1.5
    uint32_t a = (in>>1)&0x3ffff;                    // {2'b0, in[18:1]}
    uint32_t b = (MAGIC - a)&0xfffff;                // i (initial guess)
    uint32_t half_in;
    if(((in>>13)&0x3f)==0){ half_in = (in&0x1fff)>>1; }
    else { half_in = ((((in>>13)&0x3f)-1)<<13) | (in&0x1fff); }
    uint32_t c = fp20_mul(b,b);                       // b^2
    uint32_t d = fp20_mul(half_in,c);                 // half_in*b^2
    uint32_t e = fp20_add(FP20_1p5, (d | 0x80000));   // 1.5 - half_in*b^2  (B sign forced neg)
    return fp20_mul(b,e);                             // b*(1.5 - ...)
}

//---- IEEE-1364 Verilog $random : exact bit-for-bit replica ----
// This is the reference dist1/rtl_dist algorithm from the LRM annex that all
// simulators (VCS/Questa/Verilator) implement for $random with the default seed.
// Reproduces the SAME input stream the sim_softmax tb consumes.
static int g_rand_seed = 0;   // default seed (simulators start at 0)
static int verilog_random(void){
    // RNG core (Park-Miller / "rtl_dist_uniform" feedback used by IEEE $random)
    int hi, lo, test;
    long seed = g_rand_seed;
    if(seed==0) seed=1;
    hi = (int)(seed / 127773);
    lo = (int)(seed % 127773);
    test = 16807*lo - 2836*hi;
    if(test>0) seed = test; else seed = test + 2147483647;
    g_rand_seed = (int)seed;
    return (int)seed;
}

//---- mapped layout (Hin=1): position (head h, row w, channel ch) ----
// Heads are laid out back-to-back in DRAM exactly like the tb's dat_in_mem
// (head block stride = HEAD_SPAN); within a head it is the same group/row/ch
// mapping the tb's Softmax_Map_Feature_Data produces.
static void map_put(uint32_t base,int h,int w,int ch,u16 v){
    unsigned off=h*IN_HEAD_SPAN + (ch/TOUT)*GROUP_SPAN + w*TOUT*2 + (ch%TOUT)*2;
    *(volatile u16*)(base+off)=v;
}
static u16 map_get_in(uint32_t base,int h,int w,int ch){
    unsigned off=h*IN_HEAD_SPAN + (ch/TOUT)*GROUP_SPAN + w*TOUT*2 + (ch%TOUT)*2;
    return *(volatile u16*)(base+off);
}
static u16 map_get_out(uint32_t base,int h,int w,int ch){
    unsigned off=h*OUT_HEAD_SPAN + (ch/TOUT)*GROUP_SPAN + w*TOUT*2 + (ch%TOUT)*2;
    return *(volatile u16*)(base+off);
}

static void run_softmax(void){
    uint32_t rdata=0;
    SOFTMAX_WR(MASK, NEED_MASK);
    SOFTMAX_WR(IN_BASE, DAT_IN_BASE_ADDR);
    SOFTMAX_WR(HSTRIDE, IN_SURFACE_STRIDE);
    SOFTMAX_WR(IN_GSTRIDE, IN_LINE_STRIDE);
    SOFTMAX_WR(OUT_BASE, DAT_OUT_BASE_ADDR);
    SOFTMAX_WR(OUT_GSTRIDE, OUT_LINE_STRIDE);
    SOFTMAX_WR(HEADS, FEATURE_HEAD);   // tb `Feature_Head` = 4
    SOFTMAX_WR(N, TOKEN);
    SOFTMAX_WR(M, ROWS);     // HEIGHT
    // TOKEN - LAST_TOKEN
    SOFTMAX_WR(MASK_OFFSET, 0);        // LAST_TOKEN
    SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX);     // Softmax_start
    int timeout=8000000;
    while(rdata!=1 && --timeout>0) rdata=SOFTMAX_DONE();
    uart_puts(timeout>0?"Softmax done.\n":"Softmax TIMEOUT\n");
}

int main(void){
    uart_puts("\n==== Aivado Softmax self-checking test ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    // ---- INPUT generation 1:1 with sim_softmax tb (upstream yokatta_soc_tb.sv:129) ----
    //   real_dat_in = ($random() % 128) / 256.0   ->  ~[0, 0.5)  small positives
    // All FEATURE_HEAD heads are generated in the tb's $random consume order
    // (head -> row -> ch), so every head's data == the tb's; per-head softmax is
    // independent, so burst behaviour within a head does not depend on Feature_Head.
    // ---- padding channels [TOKEN, CHIN) are filled with -65504 (16'hfbff),
    //      EXACTLY like Softmax_Map_Feature_Data (tasks_SOFTMAX.vh:21). ----
    // Precompute the FP16 of every possible value r/256 (r=0..127) ONCE, so the
    // 250*256 generation loop is a table lookup + integer store (no per-element
    // float_to_half while-loop normalisation -> setup runs ~10x faster on the
    // biriscv core, keeping the sim within a sane MAX_CYCLES budget).
    static u16 lut[128];
    for(int r=0;r<128;r++) lut[r]=float_to_half((float)r/256.0f);   // == float_to_half(r/256.0), bit-identical

    // FULL scale: 4 heads x 250 rows (same $random consume order as v2 tb: head->w->ch)
    for(int b=0;b<FEATURE_HEAD;b++)
        for(int w=0;w<ROWS;w++)
            for(int ch=0;ch<CHIN;ch++){
                u16 hv;
                if(ch<TOKEN){
                    int r = verilog_random() % 128;        // tb: $random()%128 (0..127 here)
                    hv = lut[r];                            // == float_to_half(r/256.0)
                } else {
                    hv = 0xfbff;                            // -65504, tb padding value
                }
                map_put(DAT_IN_BASE_ADDR,b,w,ch,hv);
            }
    // clear output region (all heads)
    for(int b=0;b<FEATURE_HEAD;b++)
        for(int w=0;w<ROWS;w++)
            for(int ch=0;ch<CHOUT_DIV_TOUT*TOUT;ch++)
                map_put(DAT_OUT_BASE_ADDR,b,w,ch,0x0000);
    dcache_flush();
    uart_puts("input ready (tb-matched: [0,0.5) + padding -65504)\n");

    run_softmax();
    dcache_invalidate();

    // ---- GOLDEN 1:1 with Softmax_task (tasks_SOFTMAX.vh:32-62) ----
    // For row w:  no_mask_len = last_token + w + 1   (Need_Mask=1)
    //   step1: x[cnt>=no_mask_len] = -65504           (mask tail, up to MAX_TOKEN)
    //   step2: in_max = max over cnt in [0, Token)     (FULL row, incl masked = -65504)
    //   step3: exp[cnt]=exp(x[cnt]-in_max), exp_sum += exp[cnt]   over [0, Token)
    //   step4: y[cnt] = exp[cnt]/exp_sum               over [0, Token)
    // The input is read BACK FROM DRAM (map_get) so the golden uses the exact
    // bytes the hardware read -> no risk of golden/input drift.
    static float gxs[TOKEN];
    int flag=1;                          // 1 = all small error (PASS), like v2 tb
    // FULL coverage 1:1 with v2 tb: every head, every row, EVERY CHout channel
    // (incl. the 6 padding channels 250..255). Print one line per element in the
    // EXACT v2 style: "small/large error! dat_out_hardware[head..][H..][W..][CH..]=..".
    for(int b=0;b<FEATURE_HEAD;b++){
        for(int w=0;w<ROWS;w++){
            int nml = NEED_MASK ? (LAST_TOKEN+w+1) : TOKEN; if(nml>TOKEN) nml=TOKEN;
            // read input row back from DRAM; apply causal mask: ch>=nml -> -65504
            for(int ch=0;ch<TOKEN;ch++){
                if(ch<nml) gxs[ch]=half_to_float(map_get_in(DAT_IN_BASE_ADDR,b,w,ch));
                else       gxs[ch]=-65504.0f;
            }
            // IDEAL golden, 1:1 with v2 Softmax_task: max / $exp / sum / divide (float)
            float mx=gxs[0]; for(int ch=1;ch<TOKEN;ch++) if(gxs[ch]>mx) mx=gxs[ch];
            static double exg[TOKEN]; double exp_sum=0.0;
            for(int ch=0;ch<TOKEN;ch++){ exg[ch]=my_exp((double)(gxs[ch]-mx)); exp_sum+=exg[ch]; }
            // CHout = ceil(Token/Tout)*Tout = 256: channels [Token,256) are padding -> golden 0
            for(int ch=0;ch<CHOUT_DIV_TOUT*TOUT;ch++){
                // golden value, then FP16-quantized like v2 (real_to_FP16->FP16_to_real)
                float sw = (ch<TOKEN) ? (float)(exg[ch]/exp_sum) : 0.0f;
                sw = half_to_float(float_to_half(sw));
                float hw = half_to_float(map_get_out(DAT_OUT_BASE_ADDR,b,w,ch));
                float diff=hw-sw, rel=diff/(sw+0.000001f);
                int bad=((rel>0.01f)||(rel<-0.01f)) && ((diff>0.01f)||(diff<-0.01f));
                if(bad) flag=0;
                // v2-style line for every element
                uart_puts(bad ? "large error! dat_out_hardware[head " : "small error! dat_out_hardware[head ");
                uart_putint(b);   uart_puts("][H 0][W "); uart_putint(w);
                uart_puts("][CH "); uart_putint(ch); uart_puts("]=");
                uart_putfloat(hw); uart_puts(", \t dat_out_software=");
                uart_putfloat(sw); uart_puts(", \t relative_error=");
                uart_putfloat(rel); uart_puts("\n");
            }
        }
    }
    if(flag==1)
        uart_puts("\n=============================\n\t  result small error\n=============================\n");
    else
        uart_puts("\n=============================\n\t  result mismatch   \n=============================\n");
    for(;;){}
    return 0;
}
