// acc_gpt2_ops.h -- AUTO-EXTRACTED drivers for the GPT-2 decoder-LM family (from acc_gpt2.c).
//   Include AFTER bm.h + gpt2_layout16.h. Causal attention + KV-cache + LN + GELU-tanh drivers.
#ifndef ACC_GPT2_OPS_H
#define ACC_GPT2_OPS_H
typedef unsigned short u16;
// TOUT = accelerator output-tiling width; PIX = bytes/pixel slot = TOUT*2 (one FP16 per channel).
//   -DTOUT16 selects TOUT=16 + the gpt2_hw16 layout; without it TOUT=8. Every
//   TOUT-dependent site below derives from these two macros, so the two paths share all the code.
#ifdef TOUT16
#define TOUT 16
#define PIX  32                 // TOUT*2 bytes per pixel slot (16 FP16)
#else
#define TOUT 8
#define PIX  16                 // TOUT*2 bytes per pixel slot (8 FP16)
#endif
// NOTE: T is NOT a compile constant here -- it grows during generation and is threaded
//   as the runtime argument `Tt`/`Tn` through every driver, attention() and block().
#define TMAX 64                 // hard cap on sequence length (prompt + generated)

// ---- matrix-block CSR (window 3) ----
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
// elem block (window 2): hardware element-wise add, for reduction-chunk partial-sum accumulation
//   (keeps the CPU out of the accelerator's partial-sum buffers -> avoids the ZCU102 post-op
//   wild-value read; both operands + result are DMA/DRAM, no cache ops needed mid-chain).
#define TO_POLL 20000000

// ---- DRAM map: weights @WT_BLOB_BASE, activations @A_BASE (above the blob), 1MB/buffer.
//   WT_BLOB_BASE / A_BASE / A_STRIDE come from gpt2_layout.h (model-adaptive).
//   Buffer SIZES are dominated by the largest T (~48 tokens):
//     A_QKV  [T,3D]  = [48,2304] -> ~216KB < 1MB
//     A_FC1  [T,FFN] = [48,3072] -> ~288KB < 1MB
//     A_LOGIT[1,VOCAB] = [1,50257] -> ~98KB  < 1MB  ----
#define WT_BLOB  WT_BLOB_BASE
#define A_X      (A_BASE + 0u*A_STRIDE)    // token stream [T,D] (re-embedded each fwd, updated in place)
#define A_LN     (A_BASE + 1u*A_STRIDE)    // LN output [T,D(+bias ch)]
#define A_QKV    (A_BASE + 2u*A_STRIDE)    // qkv [T,3D]
#define A_SCORE  (A_BASE + 4u*A_STRIDE)    // attention scores [T,T]
#define A_SMAX   (A_BASE + 5u*A_STRIDE)    // softmax [T,T]
#define A_ATTN   (A_BASE + 7u*A_STRIDE)    // attention concat [T,D]
#define A_FC1    (A_BASE + 8u*A_STRIDE)    // fc1 hidden [T,FFN]
#define A_TMP    (A_BASE + 9u*A_STRIDE)    // proj / fc2 output [T,D]
#define A_PART   (A_BASE +10u*A_STRIDE)    // reduction partial-sum scratch
#define A_HEADIN (A_BASE +11u*A_STRIDE)    // last-token gathered [1,D]
#define A_LOGIT  (A_BASE +12u*A_STRIDE)    // head logits [1,VOCAB]
#define A_KT     (A_BASE +13u*A_STRIDE)    // per-head K^T arranged as F2W weight [HD,T]
//   Channel-group view: the groups of feat [Tt,C] are contiguous -> channels c0.. start at base+(c0/TOUT)*Tt*PIX.
//     Q is read and the per-head AV output written through this view (no copy_q_scaled / merge_head), as in acc_gpt2.c.
#define A_CHVIEW(base,c0,Tt) ((base)+(unsigned)((c0)/TOUT)*(unsigned)(Tt)*PIX)

#ifndef RED_MAX
#define RED_MAX 256             // reduction chunk size: 256 safe on Tout8; 384 corrupts early
#endif                          // tokens (partial weight-cache load before the token stream finishes)

// ---- lm_head output width. Default = VOCAB (ragged last group handled by the per-group path).
//   Under -DMULTITILE, pad up to a TOUT multiple so the head can also use the aggregate multi-tile
//   dispatch (every tile is exactly TOUT-wide). SAFE: pack_gpt2.py pads wte_hw output rows to a TOUT
//   multiple -- Tout8 -> 50264 (=8*6283, wte_hw.len 768*50264*2=77205504 per gpt2_hw_layout.json);
//   Tout16 -> 50272 (=16*3142, wte_hw.len 768*50272*2=77217792 per gpt2_hw16_layout.json). Reading the
//   padded tile stays inside the blob; argmax scans only VOCAB, so the extra padded logits are ignored.
//   *** VERIFY ON-BOARD: relies on the wte_hw blob actually being HEAD_COUT rows (documented length). ***
#ifdef MULTITILE
#define HEAD_COUT ((((VOCAB)+TOUT-1)/TOUT)*TOUT)
#else
#define HEAD_COUT (VOCAB)
#endif

// ---- FP16 <-> float (CPU side) ----
static inline u16 f2h(float f){
    unsigned x=*(unsigned*)&f; unsigned s=(x>>16)&0x8000;
    int e=((x>>23)&0xff)-127+15; unsigned m=x&0x7fffff;
    if(e<=0) return (u16)s;
    if(e>=31) return (u16)(s|0x7c00);
    return (u16)(s|(e<<10)|(m>>13));
}
static inline float h2f(u16 h){
    unsigned s=(h&0x8000)<<16; int e=(h>>10)&0x1f; unsigned m=h&0x3ff; unsigned x;
    if(e==0){ if(m==0){x=s;} else { e=1; while(!(m&0x400)){m<<=1;e--;} m&=0x3ff; x=s|((e+112)<<23)|(m<<13);} }
    else if(e==31){ x=s|0x7f800000|(m<<13); }
    else { x=s|((e+112)<<23)|(m<<13); }
    return *(float*)&x;
}
// signed decimal print (no stack buffer)
static void pdec(int v){
    unsigned u; if(v<0){uart_putc('-'); u=(unsigned)(-v);} else u=(unsigned)v;
    if(u==0){uart_putc('0');return;}
    unsigned p=1000000000u; int st=0;
    while(p){ unsigned d=u/p; u%=p; if(d||st){uart_putc('0'+(int)d); st=1;} p/=10; }
}

// ---- universal cache barrier: writeback + invalidate + fence (ZCU102 wild-value mitigation) ----
static inline void cache_wb(void){ __asm__ volatile("csrw 0x3a0, zero; fence" ::: "memory"); }

// ---- profiling (-DPROF): free-running 25MHz timer (40ns/tick). Accumulate ticks spent in the
//   accelerator-busy poll-waits (mvm/elem) vs settle() vs the rest (CPU glue), + per-phase. ----
#ifdef PROF
// biRISC-V CSR_MCYCLE (0xc00) = free-running cycle counter @clk_soc(25MHz), 40ns/tick.
static inline uint32_t tnow(void){ uint32_t c; __asm__ volatile("csrr %0, 0xc00":"=r"(c)); return c; }
static uint32_t g_mvm=0, g_mvm_n=0, g_settle=0, g_elem=0, g_elem_n=0;
static uint32_t gg_gelu=0, gg_resid=0, gg_attn=0, gg_bias=0, gg_embed=0, gg_argmax=0;
static void pdec(int v);
static void pu32(const char*t,uint32_t v){ uart_puts(t); pdec((int)(v/25u)); uart_puts("us"); } // ticks->us
static void pcnt(const char*t,uint32_t v){ uart_puts(t); pdec((int)v); }                          // raw count
#endif

// ---- tile gap: after an accelerator op signals done, emit a NUL byte and wait for the UART to
//   drain (~10us). Gives the op's write-back DMA/AXI transaction time to fully commit to DDR
//   before the next op starts, avoiding marginal DMA-settling hangs. NUL invisible. -DNO_SETTLE off. ----
#ifdef NO_SETTLE
static inline void settle(void){}
#else
static inline void settle(void){
#ifdef PROF
    uint32_t _s=tnow();
#endif
    uart_putc('\0'); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
#ifdef PROF
    g_settle += tnow()-_s;
#endif
}
#endif

// ---- finish: on board, jump back to the boot-ROM loader (0x8F000000) so DRAM weights
//   persist across program swaps (no reburn/reload); in sim, spin. Enable with -DBOARD. ----
#ifdef BOARD
static void DONE(void){
    while(!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)){}
    __asm__ volatile("csrw 0x3a0, zero; fence" ::: "memory");
    ((void(*)(void))0x8F000000u)();
    for(;;){}
}
#else
static void DONE(void){ for(;;){} }
#endif

// ---- feature layout: base + ((ch/TOUT)*T + t)*PIX + (ch%TOUT)*2 ----
static inline void feat_put(uint32_t base,int Tt,int t,int ch,u16 v){
    *(volatile u16*)(base+((unsigned)(ch/TOUT)*Tt+t)*PIX+(ch%TOUT)*2)=v;
}
static inline u16 feat_get(uint32_t base,int Tt,int t,int ch){
    return *(volatile u16*)(base+((unsigned)(ch/TOUT)*Tt+t)*PIX+(ch%TOUT)*2);
}

// ================= OPTIMIZATION 2 (-DKV_CACHE): KV cache storage (token-major) =================
//   Per-layer K and V caches for up to MAX_TOKEN tokens. Laid out token-major like acc_tinystories
//   (channel-group stride = MAX_TOKEN*PIX -- a CONSTANT, not Tt; token index = absolute position),
//   so appending token L only touches its slot and old rows are never re-shuffled. Both K and V
//   store the head channels 0..D-1 (K = qkv slice D..2D, V = qkv slice 2D..3D, remapped to 0..D-1).
//   Size: NBLK*2*(D/TOUT)*MAX_TOKEN*PIX = D*2 bytes/token (TOUT-invariant: (D/TOUT)*PIX = D*2, so
//   Tout8 12*2*96*64*16 == Tout16 12*2*48*64*32 == 2.25MB) @KV_BASE (PL-DDR, above the GELU LUT).
#ifdef KV_CACHE
#ifndef MAX_TOKEN
#define MAX_TOKEN   64u                         // hard cap on cached sequence length (== TMAX)
#endif
#ifndef KV_BASE
#define KV_BASE     0x88000000u                 // PL-DDR, above the GELU LUT at 0x87000000
#endif
#define KV_GRP      (D/TOUT)                    // channel groups: 96 @Tout8, 48 @Tout16
#define KV_LAYER_SZ (2u*(unsigned)KV_GRP*MAX_TOKEN*PIX)   // one layer = K + V
#define KCACHE(l)   (KV_BASE + (unsigned)(l)*KV_LAYER_SZ)
#define VCACHE(l)   (KCACHE(l) + (unsigned)KV_GRP*MAX_TOKEN*PIX)
// cache address: channel-group stride uses MAX_TOKEN (NOT Tt); tok = absolute token index (0..L).
static inline void kv_put(uint32_t base,int tok,int ch,u16 v){
    *(volatile u16*)(base+(unsigned)(ch/TOUT)*MAX_TOKEN*PIX+(unsigned)tok*PIX+(unsigned)(ch%TOUT)*2)=v;
}
static inline u16 kv_get(uint32_t base,int tok,int ch){
    return *(volatile u16*)(base+(unsigned)(ch/TOUT)*MAX_TOKEN*PIX+(unsigned)tok*PIX+(unsigned)(ch%TOUT)*2);
}
#ifdef KV_KT
// -DKV_KT: store K pre-arranged as per-head K^T (F2W weight layout [chin=d][chout=tok]) so
//   attention_decode feeds the cache straight to the QK^T mvm -- eliminates arrange_kT_cache's
//   O(Lp) whole-cache transpose every decode step (the measured 23% CPU-attn hotspot). Per-head
//   block = ceil(MAX_TOKEN/TOUT)*HD*PIX; NH blocks == KV_GRP*MAX_TOKEN*PIX exactly, so it reuses
//   the KCACHE(l) region byte-for-byte (V stays token-major, VCACHE unchanged). Bit-exact: the
//   stored bytes are identical to what arrange_kT_cache would have produced, just written once.
#define KKHEAD_SZ    ((unsigned)((MAX_TOKEN+TOUT-1u)/TOUT)*(unsigned)HD*PIX)
#define KKBASE(l,hh) (KCACHE(l)+(unsigned)(hh)*KKHEAD_SZ)
static inline void kK_put(int l,int hh,int tok,int d,u16 v){
    *(volatile u16*)(KKBASE(l,hh)+((unsigned)(tok/TOUT)*(unsigned)HD+(unsigned)d)*PIX+(unsigned)(tok%TOUT)*2)=v;
}
#endif
#endif

// ================= drivers (VERBATIM from acc_deit.c) =================
// single F2W tile: out[T,cb] = in[T,cin] @ W[cin,cb], optional HW GELU (bit24). cb up to TOUT
//   per output group; caller tiles cout. bias folded in weights (input ch cin-1 = 1).
static int mvm_tile(uint32_t wt,uint32_t in,uint32_t out,int Tt,int cin,int cb,int gelu){
#ifdef MVM_STUB
    return 0;   // diagnostic: skip accelerator op (breaks golden; isolates non-mvm time)
#endif
    int cin_dt=(cin+TOUT-1)/TOUT, cout_dt=(cb+TOUT-1)/TOUT;
    uint32_t hc=(0u<<16)|1u; if(gelu) hc|=(1u<<24);   // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    GEMM_WR(WT_BASE, wt); GEMM_WR(ACT_BASE, in);
    GEMM_WR(ACT_HSTRIDE, PIX*Tt*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*Tt);
    GEMM_WR(OUT_BASE, out); GEMM_WR(OUT_HSTRIDE, PIX*Tt*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*Tt);
    GEMM_WR(WT_HSTRIDE, PIX*cin*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin);
    GEMM_WR(N, cb); GEMM_WR(K, cin); GEMM_WR(M, Tt);
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, hc) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, hc >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, hc >> 24) | ACC_FLD(GEMM_BIAS_EN, hc >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0;
#ifdef PROF
    uint32_t _t0=tnow();
#endif
    while(rd!=1&&--to>0) rd=GEMM_DONE();
#ifdef PROF
    g_mvm += tnow()-_t0; g_mvm_n++;
#endif
    settle();
    return to>0?0:1;
}
#ifdef MULTITILE
// ---- OPTIMIZATION 1 (-DMULTITILE): aggregate multi-tile MVM dispatch. ------------------------
//   One accelerator op computes `ntile` TOUT-wide output groups: the engine self-loops over the
//   groups (Weight_Head/Feature_Head), advancing the weight+output pointers per group, instead of
//   one CPU dispatch (fixed weight-load + pipeline fill/drain overhead) per 8-channel group. All
//   `ntile` groups share the SAME input (in surface stride = 0). Ported VERBATIM (register layout)
//   from acc_tinystories.c mvm_f2w_multitile; it is the same gemm operator, so the registers
//   match acc_gpt2's mvm_tile exactly. Cross-reference (gemm registers, docs/csr/gemm_csr.md):
//     * ntile                = HEADS.weight_head (the engine loops over ntile TOUT-wide groups).
//     * out-group-stride     = OUT_SURFACE_STRIDE = PIX*Tt (one TOUT-group = Tt rows), the
//                              per-tile output advance.
//     * weight-group advance = WT_HEAD_STRIDE = PIX*wt_grp (one weight block per tile).
//   wt_grp = per-tile weight advance in PIX slots: F2W blob -> cin_pad; feature-as-weight (AV) -> Tt.
//   ntile <= HW_HEAD_MAX (weight_head is an 8-bit field); caller segments.
static int mvm_tile_multi(uint32_t wt,uint32_t in,uint32_t out,int Tt,int cin,int wt_grp,int ntile,int gelu){
#ifdef MVM_STUB
    return 0;   // diagnostic: skip accelerator op (breaks golden; isolates non-mvm time)
#endif
    uint32_t hc=(0u<<16)|((unsigned)ntile<<8)|(unsigned)ntile;   // Feature_Head=Weight_Head=ntile
    if(gelu) hc|=(1u<<24);
    GEMM_WR(WT_BASE, wt); GEMM_WR(ACT_BASE, in);
    GEMM_WR(ACT_HSTRIDE, 0);                       // in surface stride = 0 -> ALL tiles share the one input surface
    GEMM_WR(ACT_GSTRIDE, PIX*Tt);                  // in line stride
    GEMM_WR(OUT_BASE, out); GEMM_WR(OUT_HSTRIDE, PIX*Tt); GEMM_WR(OUT_GSTRIDE, PIX*Tt);   // OUT_SURFACE_STRIDE = out-group surface stride (per-tile advance)
    GEMM_WR(WT_HSTRIDE, PIX*wt_grp); GEMM_WR(WT_GSTRIDE, PIX*wt_grp);       // WT_HEAD_STRIDE = per-tile weight advance (one weight block)
    GEMM_WR(N, TOUT);                   // n = 每块 TOUT 个输出
    GEMM_WR(K, cin);                    // k = 归约长度(输入通道数)
    GEMM_WR(M, Tt);                     // m = token 数
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, hc) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, hc >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, hc >> 24) | ACC_FLD(GEMM_BIAS_EN, hc >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0;
#ifdef PROF
    uint32_t _t0=tnow();
#endif
    while(rd!=1&&--to>0) rd=GEMM_DONE();
#ifdef PROF
    g_mvm += tnow()-_t0; g_mvm_n += (uint32_t)ntile;   // count TOUT-groups (comparable to per-group path)
#endif
    settle();
    return to>0?0:1;
}
#define HW_HEAD_MAX 255            // max TOUT-groups per multitile op (head_cfg 8-bit field)
#endif
// hardware element-wise add: out[t,c] = a[t,c] + b[t,c] (FP16, feat layout, cb<=TOUT channels).
//   in-place safe (out==a). All DMA/DRAM -> no CPU read of partial sums.
static int hw_elem_add(uint32_t a,uint32_t b,uint32_t out,int Tt,int cb){
    int cin_dt=(cb+TOUT-1)/TOUT;
    // mode 0 = add
    ELEM_WR(A_BASE, a); ELEM_WR(IN_GSTRIDE, PIX*Tt); ELEM_WR(IN_RSTRIDE, PIX*Tt);
    ELEM_WR(OUT_BASE, out); ELEM_WR(OUT_GSTRIDE, PIX*Tt); ELEM_WR(OUT_RSTRIDE, PIX*Tt);
    ELEM_WR(N, cb); ELEM_WR(ROWS, 1); ELEM_WR(T, Tt);
    ELEM_WR(B_BASE, b);
    ELEM_START(ELEM_SUBFUNC_ADD);
    int to=TO_POLL; uint32_t rd=0;
#ifdef PROF
    uint32_t _e0=tnow();
#endif
    while(rd!=1&&--to>0) rd=ELEM_DONE();
#ifdef PROF
    g_elem += tnow()-_e0; g_elem_n++;
#endif
    settle();
    return to>0?0:1;
}

// ---- tanh WITHOUT libm (accurate ~1e-6 in the interior, branch-safe) ----
//   e^x via 2^n * e^r range reduction; tanh(x) = (e^{2x}-1)/(e^{2x}+1), saturated for |x|>9.
static float cpu_expf(float x){
    if(x> 30.0f) x= 30.0f;      // clamp (e^30 ~ 1e13, safe in fp32; caller only needs |2x|<=18)
    if(x<-30.0f) x=-30.0f;
    const float LOG2E=1.4426950408889634f, LN2=0.6931471805599453f;
    float kf=x*LOG2E;
    int n=(int)(kf>=0.0f ? kf+0.5f : kf-0.5f);
    float r=x-(float)n*LN2;      // r in [-ln2/2, ln2/2]
    float er=1.0f + r*(1.0f + r*(0.5f + r*(0.16666667f + r*(0.041666668f + r*0.0083333338f))));
    union{ float f; uint32_t u; } p;
    int e2=n+127;
    if(e2<=0)  return 0.0f;
    if(e2>=255)return 3.0e38f;
    p.u=(uint32_t)e2<<23;         // 2^n
    return er*p.f;
}
static float cpu_tanh(float x){
    if(x> 9.0f) return  1.0f;
    if(x<-9.0f) return -1.0f;
    float e=cpu_expf(2.0f*x);
    return (e-1.0f)/(e+1.0f);
}
// CPU GELU (GPT-2 gelu_new = 0.5*x*(1+tanh(0.79788456*(x+0.044715*x^3)))). Used for fc1 when the
//   reduction is split (>RED_MAX): the HW gelu-en bit can't span reduction chunks, so we drop it
//   per chunk and apply GELU once on the accumulated sum here. cb<=TOUT channels, feat layout.
//   GPT-2 counterpart of acc_deit.c's cpu_gelu (2nd-order poly); wired into mvm_f2w's gelu path below.
// gelu_new as a scalar float (used only to build the LUT once).
static float gelu_scalar(float x){
    float z=0.79788456f*(x + 0.044715f*x*x*x);
    return 0.5f*x*(1.0f + cpu_tanh(z));
}
#ifdef GELU_POLY
// HW gemm_gelu.v poly (TCAS-I 2023): GELU(x)=x*0.5*[1+L(x/sqrt2)],
//   L(z)=sgn(z)*[a*(min(|z|,-b)+b)^2 + 1], a=-0.2888, b=-1.769. Accuracy test: if GPT-2 golden
//   survives this poly (vs tanh gelu_new), the HW gelu unit is accuracy-safe to enable (8-cout FC1).
static float gelu_scalar_poly(float x){
    float z=0.70710678f*x; float az=z<0?-z:z; float cl=az>1.769f?1.769f:az;
    float u=cl-1.769f; float L=(-0.2888f)*u*u+1.0f; if(z<0) L=-L;
    return x*0.5f*(1.0f+L);
}
#endif
// FP16->FP16 GELU lookup table @0x87000000 (128KB, PL-DDR). Built once at startup with the EXACT
//   gelu_new formula, so cpu_gelu_new becomes a single table load (no soft-float) yet stays
//   bit-identical to the float version. Without the table, soft-float tanh/exp on the
//   FPU-less rv32ima core is 77% of a forward.
#define GELU_LUT ((volatile u16*)0x87000000u)
static void gelu_lut_init(void){
#ifdef GELU_POLY
    for(unsigned i=0;i<65536;i++) GELU_LUT[i]=f2h(gelu_scalar_poly(h2f((u16)i)));
#else
    for(unsigned i=0;i<65536;i++) GELU_LUT[i]=f2h(gelu_scalar(h2f((u16)i)));
#endif
    cache_wb();
}
static void cpu_gelu_new(uint32_t base,int Tt,int cb){
#ifdef PROF
    uint32_t _t=tnow();
#endif
#ifndef GELU_STUB
    if(Tt==1){
        // decode fast path: Tt=1 feature layout is CONTIGUOUS (addr=base+c*2), so skip the
        //   per-element (ch/TOUT)/(ch%TOUT) div/mod/mul of feat_get/feat_put -- tight u16 loop,
        //   bit-identical values (same GELU_LUT). Cuts the decode-gelu addressing overhead.
        volatile u16 *p=(volatile u16*)base;
        for(int c=0;c<cb;c++) p[c]=GELU_LUT[p[c]];
    }else{
        for(int t=0;t<Tt;t++)for(int c=0;c<cb;c++)
            feat_put(base,Tt,t,c, GELU_LUT[feat_get(base,Tt,t,c)]);   // pure table lookup, no float
    }
#endif   // GELU_STUB: diagnostic no-op (breaks golden; measures CPU-gelu wall cost only)
#ifdef PROF
    gg_gelu += tnow()-_t;
#endif
}
// full F2W MVM: out[T,cout] = in[T,cin] @ W[cin,cout], cout tiled by TOUT, reduction chunked >RED_MAX.
//   cin = reduction INCLUDING folded-bias row; cin_pad = blob's padded reduction stride.
static int mvm_f2w(uint32_t wt,uint32_t in,uint32_t out,int Tt,int cin,int cout,int gelu){
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT, rc=0;
#ifdef MULTITILE
    // ---- OPT1: aggregate multi-tile dispatch. Requires cout%TOUT==0 so every dispatched tile is
    //   exactly TOUT-wide; ragged cout (QK^T with Tt%8!=0, or the un-padded head) falls through to
    //   the per-group path below. Output-group stride = PIX*Tt (feature layout) is baked into
    //   mvm_tile_multi (OUT_SURFACE_STRIDE). Cross-ref: acc_tinystories.c mvm_f2w (cin<=RED_MAX
    //   and the reduction split). ----
    if((cout%TOUT)==0){
        int total=cout/TOUT;
        if(cin<=RED_MAX){
            // reduction fits: dispatch all cout groups in one op (segmented by HW_HEAD_MAX).
            for(int t0=0;t0<total;t0+=HW_HEAD_MAX){
                int nt=total-t0; if(nt>HW_HEAD_MAX) nt=HW_HEAD_MAX;
                rc|=mvm_tile_multi(wt+(unsigned)t0*cin_pad*PIX, in, out+(unsigned)t0*Tt*PIX,
                                   Tt, cin, cin_pad, nt, gelu);
            }
            return rc;
        }else{
            // reduction split: per chunk dispatch ALL cout groups (first chunk -> out, later
            //   chunks -> A_PART), then ONE full-width hw_elem_add. GELU (LUT) once after all
            //   chunks, exactly like the per-group path (HW gelu-en cannot span chunks). A_PART
            //   holds the full [Tt,cout] partial: worst case FC1 [64,3072]=384KB < A_STRIDE(1MB).
            int first=1;
            for(int ci0=0;ci0<cin;ci0+=RED_MAX){
                int cbk=cin-ci0; if(cbk>RED_MAX) cbk=RED_MAX;
                uint32_t in_b=in+(unsigned)(ci0/TOUT)*Tt*PIX;
                uint32_t dst=first?out:A_PART;
                for(int t0=0;t0<total;t0+=HW_HEAD_MAX){
                    int nt=total-t0; if(nt>HW_HEAD_MAX) nt=HW_HEAD_MAX;
                    rc|=mvm_tile_multi(wt+((unsigned)t0*cin_pad+ci0)*PIX, in_b, dst+(unsigned)t0*Tt*PIX,
                                       Tt, cbk, cin_pad, nt, 0);
                }
                if(!first) rc|=hw_elem_add(out,A_PART,out,Tt,cout);   // full-width partial accumulate
                first=0;
            }
            if(gelu){ cache_wb(); cpu_gelu_new(out,Tt,cout); cache_wb(); }
            return rc;
        }
    }
#endif
    for(int co0=0;co0<cout;co0+=TOUT){
        int cb=cout-co0; if(cb>TOUT) cb=TOUT;
        uint32_t out_b=out+(unsigned)(co0/TOUT)*Tt*PIX;
        if(cin<=RED_MAX){
            rc|=mvm_tile(wt+(unsigned)(co0/TOUT)*cin_pad*PIX, in, out_b, Tt, cin, cb, gelu);
        }else{
            // reduction split: first chunk -> out_b, later chunks -> A_PART then hw_elem_add into
            // out_b. Pure accelerator/DMA chain (MVM write -> elem read/write), CPU never reads
            // the partial sums, so no cache ops mid-chain and no wild-value corruption.
            int first=1;
            for(int ci0=0;ci0<cin;ci0+=RED_MAX){
                int cbk=cin-ci0; if(cbk>RED_MAX) cbk=RED_MAX;
                uint32_t wt_b=wt+((unsigned)(co0/TOUT)*cin_pad+ci0)*PIX;
                uint32_t in_b=in+(unsigned)(ci0/TOUT)*Tt*PIX;
                if(first){ rc|=mvm_tile(wt_b,in_b,out_b,Tt,cbk,cb,0); first=0; }
                else{
                    rc|=mvm_tile(wt_b,in_b,A_PART,Tt,cbk,cb,0);
                    rc|=hw_elem_add(out_b,A_PART,out_b,Tt,cb);
                }
            }
            if(gelu){ cache_wb(); cpu_gelu_new(out_b,Tt,cb); cache_wb(); }  // HW gelu-en can't span chunks
        }
    }
    return rc;
}
// (QK^T uses mvm_f2w with K arranged as an F2W weight -- see attention(). TRP is avoided because
//  HD=64 makes the whole K weight T*HD exceed the 8KB weight cache.)
static uint32_t f2u(float f){ union{float f;uint32_t u;}t; t.f=f; return t.u; }
static uint32_t real_to_FP20(uint32_t i){
    uint32_t s=(i>>31)&1,e=(i>>23)&0xff,fr=i&0x7fffff,oe,om,C,r,m0,m1;
    if(e<84){s=0;oe=0;om=0;}
    else if(e>=159){oe=0x3e;om=0x1fff;}
    else{ if(e>=97){oe=e-96; C=(fr>>9)&1; om=((C?fr+0x400:fr)>>10)&0x1fff;}
          else{oe=0; r=97-e; m0=(1u<<23)|fr; C=(m0>>(9+r))&1; m1=C?(m0>>r)+0x400:(m0>>r); om=(m1>>10)&0x1fff;} }
    return ((s&1)<<19)|((oe&0x3f)<<13)|(om&0x1fff);
}
// LayerNorm: out[T,C] normalized, gamma/bias from wt (seg0=gamma, seg1=bias, contiguous).
static int run_ln(uint32_t in,uint32_t out,uint32_t wt,int Tt,int C){
    int cdt=(C+TOUT-1)/TOUT;
    uint32_t fp20=real_to_FP20(f2u(1.0f/(float)C));
    LN_WR(GB_BASE, wt); LN_WR(IN_BASE, in);
    LN_WR(IN_GSTRIDE, PIX*Tt); 
    LN_WR(OUT_BASE, out); LN_WR(OUT_GSTRIDE, PIX*Tt); 
    LN_WR(N, C); LN_WR(M, Tt); LN_WR(M_VALID, Tt);
    LN_WR(INV_N, fp20); LN_WR(NORM, 0);                       // LayerNorm(rms = 0;CSR v1 写 1)
    LN_START(LN_SUBFUNC_NORM);
    int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=LN_DONE();
    settle();
    return to>0?0:1;
}
// Softmax: per-row over C columns. need_mask=1 -> CAUSAL (GPT-2), need_mask=0 -> full (ViT).
static int hw_softmax(uint32_t in,uint32_t out,int Tt,int C,int need_mask){
#ifdef SM_STUB
    return 0;   // diagnostic: skip softmax op (breaks golden; measures its per-op-overhead cost)
#endif
    int cdt=(C+TOUT-1)/TOUT;
    SOFTMAX_WR(MASK, need_mask); SOFTMAX_WR(IN_BASE, in);
    SOFTMAX_WR(HSTRIDE, PIX*Tt*cdt); SOFTMAX_WR(IN_GSTRIDE, PIX*Tt);
    SOFTMAX_WR(OUT_BASE, out); SOFTMAX_WR(OUT_GSTRIDE, PIX*Tt);
    SOFTMAX_WR(HEADS, 1); SOFTMAX_WR(N, C); SOFTMAX_WR(M, Tt); SOFTMAX_WR(MASK_OFFSET, 0);
    
    SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX);
    int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=SOFTMAX_DONE();
    settle();
    return to>0?0:1;
}

// ================= CPU glue (VERBATIM from acc_deit.c) =================
static void set_bias_ch(uint32_t base,int Tt,int cin_orig){
#ifdef PROF
    uint32_t _t=tnow();
#endif
    int pad=((cin_orig+1+TOUT-1)/TOUT)*TOUT;          // pad reduction to TOUT multiple
    for(int t=0;t<Tt;t++){
        feat_put(base,Tt,t,cin_orig, f2h(1.0f));       // bias multiplier = 1.0
        for(int c=cin_orig+1;c<pad;c++) feat_put(base,Tt,t,c, 0);
    }
#ifdef PROF
    gg_bias += tnow()-_t;
#endif
}
static void residual_add(uint32_t x,uint32_t y,int Tt,int C){  // x += y
#ifdef PROF
    uint32_t _t=tnow();
#endif
#ifdef HW_RESID
    // HW elem-add (mode0): x = x + y, bit-exact, DMA-streamed. x,y both live in PS-DDR
    //   (A_TMP from the preceding mvm+cache_wb, x coherent since the last residual/embed) and the
    //   consumer (run_ln / head) reads x from DDR -- pure accelerator chain, no cache ops needed
    //   (same invariant as the reduction-split partial hw_elem_add above). C=768/3072 << ELEM big-cb.
    hw_elem_add(x,y,x,Tt,C);
#else
    for(int t=0;t<Tt;t++)for(int c=0;c<C;c++)
        feat_put(x,Tt,t,c, f2h(h2f(feat_get(x,Tt,t,c))+h2f(feat_get(y,Tt,t,c))));
#endif
#ifdef PROF
    gg_resid += tnow()-_t;
#endif
}
// h * 2^-3 (== 1/sqrt(HD)=0.125). For normal FP16 with exp>=4 this is exactly exp-=3 (mantissa/sign
//   unchanged, no rounding since the scale is a power of two) -> a pure integer op, bit-identical to
//   f2h(h2f(h)*0.125). Subnormal/zero/inf/nan (exp<4 or ==31) fall back to the exact soft-float path.
static inline u16 scale_eighth(u16 h){
    unsigned E=(h>>10)&0x1Fu;
    if(E>=4u && E<=30u) return (u16)((h & 0x83FFu) | ((E-3u)<<10));
    return f2h(h2f(h)*SCALE_F);
}
// arrange head hh's K into an F2W weight W[chin=d][chout=tk] = K[tk][d]  (K^T), for QK^T via mvm_f2w.
//   F2W weight layout mem[(chout/8)*cin_pad + chin], cin_pad = ceil(HD/8)*8 = HD.
//   NOTE: the `D` here is the qkv channel offset for K (Q=0..D, K=D..2D, V=2D..3D) -- keep it.
//   The attention scale 1/sqrt(HD) = 2^-3 is folded in here (scale_eighth, an exact exponent shift),
//   so Q needs no copy: QK^T reads Q in place through A_CHVIEW (same as acc_gpt2.c with fold_q_scale=1).
static void arrange_kT(uint32_t dst,uint32_t qkv,int Tt,int c0){
#ifdef PROF
    uint32_t _t=tnow();
#endif
    int cin_pad=((HD+TOUT-1)/TOUT)*TOUT;
    for(int tk=0;tk<Tt;tk++)for(int d=0;d<HD;d++)
        *(volatile u16*)(dst+((unsigned)(tk/TOUT)*cin_pad+d)*PIX+(tk%TOUT)*2)
            = scale_eighth(feat_get(qkv,Tt,tk,D+c0+d));
#ifdef PROF
    gg_attn += tnow()-_t;
#endif
}

// ================= trace =================
#ifdef TRACE
#define TR(s) uart_puts(s)
#define TRR(s,r) do{ uart_puts(s); pdec(r); uart_putc(' '); }while(0)
#else
#define TR(s)
#define TRR(s,r) do{ (void)(r); }while(0)
#endif

// ================= attention (per head, CAUSAL) =================
#endif // ACC_GPT2_OPS_H
