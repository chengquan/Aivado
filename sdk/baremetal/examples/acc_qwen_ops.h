// acc_qwen_ops.h -- AUTO-EXTRACTED drivers for the Qwen decoder family (from acc_qwen.c).
//   Include AFTER bm.h + qwen_layout.h. RMSNorm + RoPE + SwiGLU(SiLU) + GQA KV-cache + INT4 drivers.
#ifndef ACC_QWEN_OPS_H
#define ACC_QWEN_OPS_H
typedef unsigned short u16;
// blob is Tout16 -> output-tiling width 16, PIX = TOUT*2 bytes/pixel slot (16 FP16/channel-group).
// -DTOUT8:矩阵 / 逐元素阵列 8 路的 bit 用,TOUT 8 / PIX 16;不给时和以前完全一样。和 acc_qwen.c 的同名宏对应。
//   ⚠ 本头只有 FP16 / INT4 两条权重路径(没有 MX 那一条):交付的 qwen_hw.bin 是按 16 路排的 F2W 权重,
//     开 TOUT8 要配一份按 8 路打的 blob 和它的版图头(pack_qwen.py TS_TOUT=8;INT4 的权重流只有 16 路的定义)。
//     8 路阵列配 MX 权重的固件是 acc_qwen.c -DMXW -DTOUT8 -DSEQ_PREFILL。
#ifdef TOUT8
#define TOUT 8
#define PIX  16
#ifdef INT4W
#error "TOUT8: the INT4 weight stream is defined for 256-bit beats (Tout 16) only"
#endif
#else
#define TOUT 16
#define PIX  32
#endif
#ifndef TMAX
#define TMAX 64                 // hard cap on sequence length (prompt + generated) -- must be <= MAXTOK
#endif                          // 可覆写(-DTMAX=256 = agent serve 长上下文;>104 自动换大缓冲布局)

// ---- matrix-block CSR (window 3) ----
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
// elem block (window 2): HW element-wise add/mul (mode 0=add, 2=mul), for partial-sum accumulate
//   (reduction-chunk) and the SwiGLU gate(*)up hadamard. Both operands + result DMA/DRAM.
#ifndef TO_POLL
#define TO_POLL 20000000
#endif

// ---- DRAM map: weights @WT_BLOB_BASE, activations @A_BASE (PL-DDR), 1MB/buffer. 17 buffers
//   (0..16) end at A_BASE+17MB = 0x86100000 < SiLU LUT @0x87000000 < KV_BASE 0x88000000.
//   Largest buffers at T<=TMAX(64): A_GATE/A_UP [64,4864]=622KB, A_LOGIT [1,151936]=304KB (< 1MB). ----
#define WT_BLOB  WT_BLOB_BASE
#if TMAX <= 104
// ---- 默认布局(TMAX≤104,[T,FFN]=9728×T ≤ 1MB):17 × 1MB ----
#define A_X      (A_BASE + 0u*A_STRIDE)    // token stream [T,D]
#define A_LN     (A_BASE + 1u*A_STRIDE)    // rmsnorm output [T,D(+bias ch)]
#define A_Q      (A_BASE + 2u*A_STRIDE)    // q_proj [T,D]      (14 heads, post-RoPE)
#define A_K      (A_BASE + 3u*A_STRIDE)    // k_proj [T,KVD]    (2 heads, post-RoPE)
#define A_V      (A_BASE + 4u*A_STRIDE)    // v_proj [T,KVD]    (2 heads)
#define A_QH     (A_BASE + 5u*A_STRIDE)    // Q head compact [T,HD]
#define A_SCORE  (A_BASE + 6u*A_STRIDE)    // attention scores [T,T]
#define A_SMAX   (A_BASE + 7u*A_STRIDE)    // softmax [T,T]
#define A_OHEAD  (A_BASE + 8u*A_STRIDE)    // AV out per head [T,HD]
#define A_ATTN   (A_BASE + 9u*A_STRIDE)    // attention concat [T,D]
#define A_GATE   (A_BASE +10u*A_STRIDE)    // SwiGLU gate [T,FFN]
#define A_UP     (A_BASE +11u*A_STRIDE)    // SwiGLU up   [T,FFN]
#define A_TMP    (A_BASE +12u*A_STRIDE)    // o_proj / down output [T,D]
#define A_PART   (A_BASE +13u*A_STRIDE)    // reduction partial-sum scratch
#define A_HEADIN (A_BASE +14u*A_STRIDE)    // last-token gathered [1,D]
#define A_LOGIT  (A_BASE +15u*A_STRIDE)    // head logits [1,VOCAB]
#define A_KT     (A_BASE +16u*A_STRIDE)    // per-head K^T arranged as F2W weight [HD,T]
#else
// ---- 大上下文布局(TMAX≤256):除 [T,FFN] 三个大缓冲外,0..16 号缓冲与默认布局同址
//      (TMAX=64 已验证的地址);GATE/UP/PART(2.49MB@256)放在默认布局末端(0x86100000)
//      以上的空闲区,4MB/个 → 末端 +29MB=0x86D00000;
//      GB(HW_RMS gamma 暂存,172KB,#ifndef 可覆写)在 0x86D00000(默认布局的 0x86400000 被 GATE 槽覆盖),
//      0x86D2B000 < SiLU LUT 0x87000000 ✓。
//      prefill 单趟受硬件激活 BUF(128KB)限制:Tt×512×2B≤128KB → prompt ≤ ~120(serve 已夹);
//      decode Tt=1 不受限 → 总上下文(prompt+生成)可到 TMAX=256。KV 区(0x88000000)×4=3MB ✓。
#define A_X      (A_BASE + 0u*A_STRIDE)
#define A_LN     (A_BASE + 1u*A_STRIDE)
#define A_Q      (A_BASE + 2u*A_STRIDE)
#define A_K      (A_BASE + 3u*A_STRIDE)
#define A_V      (A_BASE + 4u*A_STRIDE)
#define A_QH     (A_BASE + 5u*A_STRIDE)
#define A_SCORE  (A_BASE + 6u*A_STRIDE)    // [T,T] 131KB@256 < 1MB ✓
#define A_SMAX   (A_BASE + 7u*A_STRIDE)
#define A_OHEAD  (A_BASE + 8u*A_STRIDE)
#define A_ATTN   (A_BASE + 9u*A_STRIDE)
#define A_GATE   (A_BASE +17u*A_STRIDE)    // [T,FFN] 4MB 槽 @0x86100000
#define A_UP     (A_BASE +21u*A_STRIDE)    // [T,FFN] 4MB 槽 @0x86500000
#define A_TMP    (A_BASE +12u*A_STRIDE)    //   同默认布局
#define A_PART   (A_BASE +25u*A_STRIDE)    // [T,FFN] 4MB 槽 @0x86900000
#define A_HEADIN (A_BASE +14u*A_STRIDE)    //   同默认布局
#define A_LOGIT  (A_BASE +15u*A_STRIDE)    //   同默认布局
#define A_KT     (A_BASE +16u*A_STRIDE)    //   同默认布局
#ifndef GB_BASE
#define GB_BASE  0x86D00000u               // GB 放在大缓冲之上(0x86400000 在本布局里是 GATE 槽)
#endif
#endif

#ifndef RED_MAX
#ifdef TOUT8
#define RED_MAX 256             // Tout8:和 acc_gpt2.c / acc_deit.c 源码里 8 路档的缺省值相同
#else
#define RED_MAX 512             // reduction chunk size. 512 = full wt-BRAM depth (Tout16, s_WT_BUF=17):
                                //   halves the reduction passes vs 256 -> fewer CPU partial-sum hw_elem_add
                                //   (down cin=4864: 19->10 passes) -> saves ~44ms (elem 71->34, settle 47->35),
                                //   bit-exact on silicon. Use 256 for Tout8 (smaller buffer).
#endif
#endif

#ifdef MULTITILE
#define HEAD_COUT ((((VOCAB)+TOUT-1)/TOUT)*TOUT)   // VOCAB=151936 is already 16*9496 (no pad)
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
static void pdec(int v){
    unsigned u; if(v<0){uart_putc('-'); u=(unsigned)(-v);} else u=(unsigned)v;
    if(u==0){uart_putc('0');return;}
    unsigned p=1000000000u; int st=0;
    while(p){ unsigned d=u/p; u%=p; if(d||st){uart_putc('0'+(int)d); st=1;} p/=10; }
}
static inline void cache_wb(void){ __asm__ volatile("csrw 0x3a0, zero; fence" ::: "memory"); }
// free-running cycle counter (CSR mcycle @ clk_soc=50MHz -> 20ns/cycle; cycles/50000 = ms)
static inline uint32_t tnow(void){ uint32_t c; __asm__ volatile("csrr %0, 0xc00":"=r"(c)); return c; }
#ifndef CYC_PER_MS
#define CYC_PER_MS 50000u                 // clk_soc=50MHz -> 50000 cyc/ms; @100MHz build with -DCYC_PER_MS=100000u
#endif
static void pms(uint32_t cyc){ pdec((int)(cyc/CYC_PER_MS)); uart_puts("ms"); }   // cycles -> ms
// ---- PROF (-DPROF): measure where a decode token's time goes (accelerator poll vs CPU) ----
#ifdef PROF
static uint32_t p_mvm,p_elem,p_settle,p_argmax,p_rms,p_rope,p_silu,p_resid,p_attn;
static uint32_t p_ma,p_mf,p_mh;   // mvm split: attn-proj(q/k/v/o) / ffn(gate/up/down) / lm-head (p_mvm-these = QK^T+AV)
#define PB(v) uint32_t v=tnow()
#define PE(acc,v) acc+=tnow()-v
#else
#define PB(v)
#define PE(acc,v)
#endif

#ifdef NO_SETTLE
static inline void settle(void){}
#else
static inline void settle(void){
    PB(_s); uart_putc('\0'); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} PE(p_settle,_s);
}
#endif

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

// ================= A1.5 long-context: query-tile the Matrix-engine ops =================
//   The prefill activation DAT buffer (128KB on-chip) caps ONE Matrix pass at Tt×512×2B ≤128KB
//   → Tt ≤ ~120. To run prompts >120 the (row-independent) RMSNorm + projection/FFN MVMs are
//   processed in query-row tiles of ≤120 (a size the delivered ≤120 firmware already runs golden);
//   each op still emits its FULL [Tt,*] output — only the on-chip pass is capped. Attention is
//   separately query-tiled (attention_a1). ELEM-engine ops (RoPE/SwiGLU/residual) stream rows and
//   are NOT Tt-limited, so they are not tiled. OPT-IN: compiled only under -DA1_LONGCTX;
//   the default build does not include it.
#ifdef A1_LONGCTX
#ifndef A15_QTILE
#define A15_QTILE 120                          // proven-safe tile (delivered ≤120 firmware == golden)
#endif
#define A_QTIN   0x87100000u                    // compact gather-in  [≤120,≤4864]=1.11MB (free PL-DDR)
#define A_QTOUT  0x87400000u                    // compact op-out     [≤120,≤4864]=1.11MB
// group-block copy between a full [Tt,C]-feat buffer's row-slice [q0,q0+qn) and a compact [qn,C] buffer.
//   feat layout is channel-group-major (group g = Tt contiguous rows), so a row-slice of one group is
//   qn*PIX contiguous bytes → bulk u32 copy (≈40× faster than per-element feat_get/put).
static void feat_gather(uint32_t dst,uint32_t src,int Tt,int q0,int qn,int C){
    int ng=(C+TOUT-1)/TOUT, nw=qn*PIX/4;
    for(int g=0;g<ng;g++){
        volatile uint32_t *sp=(volatile uint32_t*)(src+((unsigned)g*Tt+q0)*PIX);
        volatile uint32_t *dp=(volatile uint32_t*)(dst+((unsigned)g*qn)*PIX);
        for(int w=0;w<nw;w++) dp[w]=sp[w];
    }
}
static void feat_scatter(uint32_t dst,uint32_t src,int Tt,int q0,int qn,int C){
    int ng=(C+TOUT-1)/TOUT, nw=qn*PIX/4;
    for(int g=0;g<ng;g++){
        volatile uint32_t *sp=(volatile uint32_t*)(src+((unsigned)g*qn)*PIX);
        volatile uint32_t *dp=(volatile uint32_t*)(dst+((unsigned)g*Tt+q0)*PIX);
        for(int w=0;w<nw;w++) dp[w]=sp[w];
    }
}
#endif

#ifdef DBG
// ---- bisect instrumentation: dump 4 channels of the LAST token, compared vs qwen_dbg.py ----
static int g_dbg=1;                     // only dump the first forward
static void pflt(float x){              // print x to 4 decimals
    int v=(int)(x*10000.0f + (x>=0?0.5f:-0.5f));
    if(v<0){ uart_putc('-'); v=-v; }
    pdec(v/10000); uart_putc('.');
    int f=v%10000;
    uart_putc('0'+f/1000); uart_putc('0'+(f/100)%10); uart_putc('0'+(f/10)%10); uart_putc('0'+f%10);
}
static void dbg4(const char*tag,uint32_t base,int Tt,int t){
    uart_puts(tag);
    for(int c=0;c<4;c++){ uart_putc(' '); pflt(h2f(feat_get(base,Tt,t,c))); }
    uart_putc('\n');
}
#endif

// ================= KV cache (-DKV_CACHE): incremental decode O(T^2)->O(T), like acc_gpt2/tinystories.
//   Token-major, per-layer. Qwen vs GPT-2: only KVD=NKV*HD=128 channels cached (GQA, 2 kv heads);
//   K is cached POST-RoPE (position baked in). Size/layer = 2*(KVD/TOUT)*MAX_TOKEN*PIX (K+V). ====
#ifdef KV_CACHE
#ifndef MAX_TOKEN
#define MAX_TOKEN   ((unsigned)TMAX)            // hard cap on cached seq len (== TMAX)
#endif
#ifndef KV_BASE
#define KV_BASE     0x88000000u                 // PL-DDR, above the SiLU LUT at 0x87000000
#endif
#define KV_GRP      (KVD/TOUT)                  // kv channel groups: 128/16 = 8
#define KV_LAYER_SZ (2u*(unsigned)KV_GRP*MAX_TOKEN*PIX)
#define KCACHE(l)   (KV_BASE + (unsigned)(l)*KV_LAYER_SZ)
#define VCACHE(l)   (KCACHE(l) + (unsigned)KV_GRP*MAX_TOKEN*PIX)
static inline void kv_put(uint32_t base,int tok,int ch,u16 v){
    *(volatile u16*)(base+(unsigned)(ch/TOUT)*MAX_TOKEN*PIX+(unsigned)tok*PIX+(unsigned)(ch%TOUT)*2)=v;
}
static inline u16 kv_get(uint32_t base,int tok,int ch){
    return *(volatile u16*)(base+(unsigned)(ch/TOUT)*MAX_TOKEN*PIX+(unsigned)tok*PIX+(unsigned)(ch%TOUT)*2);
}
// -DKT_CACHE 统一布局(EdgeLLM universal data parallelism / tinystories K/V 直写):K 直接以
//   K^T(F2W 权重)布局写进 cache → QK^T 的 mvm_f2w 直接指过去,不需要 CPU arrange_kT(否则每 step 每 head 重排整块 K,且 GQA 7× 冗余)。
//   V 仍 token-major。NKV*K_KT_SZ == token-major K 区(KV_GRP*MAX_TOKEN*PIX)→ 两种布局下 VCACHE 偏移相同。
#define HD_PAD  (((HD+TOUT-1)/TOUT)*TOUT)
#define K_KT_SZ (((unsigned)((MAX_TOKEN+TOUT-1)/TOUT))*(unsigned)HD_PAD*PIX)   // per-kv-head K^T block bytes
static inline void kv_put_kT(uint32_t base,int tok,int ch,u16 v){             // ch in 0..KVD-1 (global kv channel)
    unsigned kv=(unsigned)ch/(unsigned)HD, d=(unsigned)ch%(unsigned)HD;
    *(volatile u16*)(base + kv*K_KT_SZ + ((unsigned)(tok/TOUT)*(unsigned)HD_PAD + d)*PIX + (unsigned)(tok%TOUT)*2)=v;
}
#ifdef KT_CACHE
#define KV_PUT_K(b,t,c,v) kv_put_kT((b),(t),(c),(v))     // K^T direct-write layout
#else
#define KV_PUT_K(b,t,c,v) kv_put((b),(t),(c),(v))        // token-major (needs arrange_kT)
#endif
static int g_kv_prefill=0;                       // when set, block() stashes each layer's K/V (prefill)
#endif

// ================= drivers (VERBATIM from acc_gpt2.c) =================
// ---- HANGDIAG: on a poll timeout, dump the accelerator's visible CSR state ----
//   STATUS.done (0 => never completed).  CYCLES = busy-cycle counter (++ while the op runs):
//     dperf>0 => accelerator STARTED & is 'working' but never finishes (waiting on data);
//     dperf==0 => never started / hard-deadlocked (no state change).
//   gemm registers 0x40..0xC4 = the config just written (confirm no CSR corruption).
static int g_mvm_call=0;
#ifdef HANGDIAG
static void mvm_diag(const char*kind,int cin,int a,int Tt){
    uart_puts("\n[MVMHANG] call#"); pdec(g_mvm_call);
    uart_puts(" kind="); uart_puts(kind);
    uart_puts(" cin="); pdec(cin); uart_puts(" a="); pdec(a); uart_puts(" Tt="); pdec(Tt);
    uart_puts("\n  reg1(done)="); pdec((int)GEMM_DONE());
    uint32_t p0=GEMM_RD(CYCLES);
    for(volatile int k=0;k<200000;k++){}          // gap to sample perf twice
    uint32_t p1=GEMM_RD(CYCLES);
    uart_puts("  perf0="); pdec((int)p0);
    uart_puts(" perf1="); pdec((int)p1);
    uart_puts(" dperf="); pdec((int)(p1-p0));
    uart_puts("\n  gemm regs 0x40..0xC4=");
    for(unsigned o=GEMM_CSR_WT_BASE;o<=GEMM_CSR_POST;o+=4){ uart_putc(' '); pdec((int)acc_csr_rd(ACC_WIN_GEMM,o)); }
    uart_puts("\nQWENHANGDIAG_END\n");
    DONE();
}
#define MVM_HANG(k,cin,a,Tt) do{ if(to<=0) mvm_diag((k),(cin),(a),(Tt)); }while(0)
// localize the stall: print on entry (before any CWm), and right after GO (CWm17).
// each trace FLUSHES the UART (wait TXEMPTY) so a following CSR stall can't hide it in the FIFO.
#define UFLUSH() do{ while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }while(0)
#define MVMTRACE(k,cin,a,Tt) do{ uart_puts("\n<"); uart_puts(k); pdec(g_mvm_call); \
    uart_puts(" cin="); pdec(cin); uart_puts(" a="); pdec(a); uart_puts(" cfg.."); UFLUSH(); }while(0)
#define GOTRACE() do{ uart_puts("GO."); UFLUSH(); }while(0)
#define PDTRACE(rd,to) do{ uart_puts("pd(rd="); pdec((int)(rd)); uart_puts(to>0?" ok)":" TIMEOUT)"); UFLUSH(); }while(0)
#else
#define MVM_HANG(k,cin,a,Tt) do{}while(0)
#define MVMTRACE(k,cin,a,Tt) do{}while(0)
#define GOTRACE() do{}while(0)
#define PDTRACE(rd,to) do{}while(0)
#endif

static int mvm_tile(uint32_t wt,uint32_t in,uint32_t out,int Tt,int cin,int cb,int gelu){
    g_mvm_call++;
    int cin_dt=(cin+TOUT-1)/TOUT, cout_dt=(cb+TOUT-1)/TOUT;
    uint32_t hc=(0u<<16)|1u; if(gelu) hc|=(1u<<24);   // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    GEMM_WR(WT_BASE, wt); GEMM_WR(ACT_BASE, in);
    GEMM_WR(ACT_HSTRIDE, PIX*Tt*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*Tt);
    GEMM_WR(OUT_BASE, out); GEMM_WR(OUT_HSTRIDE, PIX*Tt*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*Tt);
    GEMM_WR(WT_HSTRIDE, PIX*cin*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin);
    GEMM_WR(N, cb); GEMM_WR(K, cin); GEMM_WR(M, Tt);
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, hc) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, hc >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, hc >> 24) | ACC_FLD(GEMM_BIAS_EN, hc >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_WR(FMT, ACC_FMT_WORD(GEMM_FMT_FP16, GEMM_FMT_FP16, GEMM_FMT_FP16)); GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0; PB(_m);
#ifdef ROBUST_DONE
    { int tc=TO_POLL; while(GEMM_DONE()!=0 && --tc>0){} }   // wait done CLEARS before trusting a '1'
#endif
    while(rd!=1&&--to>0) rd=GEMM_DONE(); PE(p_mvm,_m);
    MVM_HANG("tile",cin,cb,Tt);
    settle();
    return to>0?0:1;
}
#ifdef MULTITILE
static int mvm_tile_multi(uint32_t wt,uint32_t in,uint32_t out,int Tt,int cin,int wt_grp,int ntile,int gelu){
    g_mvm_call++;
    MVMTRACE("m",cin,ntile,Tt);
    uint32_t hc=(0u<<16)|((unsigned)ntile<<8)|(unsigned)ntile;
    if(gelu) hc|=(1u<<24);
    GEMM_WR(WT_BASE, wt); GEMM_WR(ACT_BASE, in);
    GEMM_WR(ACT_HSTRIDE, 0);
    GEMM_WR(ACT_GSTRIDE, PIX*Tt);
    GEMM_WR(OUT_BASE, out); GEMM_WR(OUT_HSTRIDE, PIX*Tt); GEMM_WR(OUT_GSTRIDE, PIX*Tt);
    GEMM_WR(WT_HSTRIDE, PIX*wt_grp); GEMM_WR(WT_GSTRIDE, PIX*wt_grp);
    GEMM_WR(N, TOUT);
    GEMM_WR(K, cin);
    GEMM_WR(M, Tt);
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, hc) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, hc >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, hc >> 24) | ACC_FLD(GEMM_BIAS_EN, hc >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_WR(FMT, ACC_FMT_WORD(GEMM_FMT_FP16, GEMM_FMT_FP16, GEMM_FMT_FP16)); GEMM_START(GEMM_SUBFUNC_AW);
    GOTRACE();
    int to=TO_POLL; uint32_t rd=0; PB(_m);
#ifdef ROBUST_DONE
    { int tc=TO_POLL; while(GEMM_DONE()!=0 && --tc>0){} }   // wait done CLEARS (cmd accepted) before trusting a '1'
#endif
    while(rd!=1&&--to>0) rd=GEMM_DONE(); PE(p_mvm,_m);
    PDTRACE(rd,to);
    MVM_HANG("multi",cin,ntile,Tt);
    settle();
    return to>0?0:1;
}
#define HW_HEAD_MAX 255
#endif
// HW element-wise: mode 0=add, 2=mul. out[t,c] = a op b. in-place safe. DMA/DRAM only.
static int hw_elem(uint32_t a,uint32_t b,uint32_t out,int Tt,int cb,int mode){
    int cin_dt=(cb+TOUT-1)/TOUT;
#ifdef HANGDIAG
    uart_puts("\n<E mode="); pdec(mode); uart_puts(" cb="); pdec(cb); uart_puts(" cfg.."); UFLUSH();
#endif
    ELEM_WR(A_BASE, a); ELEM_WR(IN_GSTRIDE, PIX*Tt); ELEM_WR(IN_RSTRIDE, PIX*Tt);
    ELEM_WR(OUT_BASE, out); ELEM_WR(OUT_GSTRIDE, PIX*Tt); ELEM_WR(OUT_RSTRIDE, PIX*Tt);
    ELEM_WR(N, cb); ELEM_WR(ROWS, 1); ELEM_WR(T, Tt);
    ELEM_WR(B_BASE, b);
    ELEM_START((uint32_t)mode);
    GOTRACE();
    int to=TO_POLL; uint32_t rd=0; PB(_e);
    while(rd!=1&&--to>0) rd=ELEM_DONE(); PE(p_elem,_e);
    PDTRACE(rd,to);
    settle();
    return to>0?0:1;
}
static inline int hw_elem_add(uint32_t a,uint32_t b,uint32_t o,int Tt,int cb){ return hw_elem(a,b,o,Tt,cb,0); }
// 大 cb 的 elem 加法分块发,每块 ≤1024 组(cb≤16384),绕开 ELEM 的大 cb 错位(-DDBG ELEMTEST 板上复现):
//   单发 cb=151936(9496 组,Tt=1)时从第 1304 组起 A/B 流配对错乱,131072/151936 元素错,
//   会让 lm_head 归约合账的高位 logit 错 1-3.6(token id 全在 c<20864 的 golden 不受影响)。
//   [Tt=17,FFN](304 组)实测干净 → 只有巨型单发受影响。
//   组边界切片=连续块(ch-group 主序),每段数值与单发逐位相同。根因是 ELEM 通道片计数只有 12 位(9496→1304),RTL 已放宽到 16 位(台账 §2);分块让老 bit 也对。
#define ELEM_CB_MAX (1024*TOUT)
static int hw_elem_add_big(uint32_t a,uint32_t b,uint32_t o,int Tt,int cb){
    int rc=0;
    for(int c0=0;c0<cb;c0+=ELEM_CB_MAX){
        int cc=cb-c0; if(cc>ELEM_CB_MAX) cc=ELEM_CB_MAX;
        uint32_t off=(unsigned)(c0/TOUT)*(unsigned)Tt*PIX;
        rc|=hw_elem_add(a+off,b+off,o+off,Tt,cc);
    }
    return rc;
}
static inline int hw_elem_mul(uint32_t a,uint32_t b,uint32_t o,int Tt,int cb){ return hw_elem(a,b,o,Tt,cb,2); }
// mode 3 = silu(a)*b(ELEM A 路查 64K LUT——与 cpu_silu 用的 blob 表逐位同一张,bitstream 烤入
//   → 输出与 cpu_silu+hw_elem_mul 逐位一致)。一次 op 代替这两步。需 zcu102_gpt2_rms128_r2b.bit 及之后的 bit。
static inline int hw_elem_silu_mul(uint32_t a,uint32_t b,uint32_t o,int Tt,int cb){ return hw_elem(a,b,o,Tt,cb,3); }

// full F2W MVM: out[T,cout] = in[T,cin] @ W[cin,cout], cout tiled by TOUT, reduction chunked >RED_MAX.
static int mvm_f2w(uint32_t wt,uint32_t in,uint32_t out,int Tt,int cin,int cout,int gelu){
#ifdef A1_LONGCTX
    if(Tt>A15_QTILE){                                   // long prompt: query-tile the on-chip Matrix pass
        int rc=0, cinp=((cin+TOUT-1)/TOUT)*TOUT;        //   gather incl. bias/pad channels so cin_pad matches
        for(int q0=0;q0<Tt;q0+=A15_QTILE){
            int qn=(Tt-q0<A15_QTILE)?(Tt-q0):A15_QTILE;
            feat_gather(A_QTIN,in,Tt,q0,qn,cinp); cache_wb();          // rows[q0,q0+qn) -> compact [qn,cin]
            rc|=mvm_f2w(wt,A_QTIN,A_QTOUT,qn,cin,cout,gelu); cache_wb(); // qn≤120 -> normal path (no re-tile)
            feat_scatter(out,A_QTOUT,Tt,q0,qn,cout); cache_wb();       // compact [qn,cout] -> rows[q0,q0+qn)
        }
        return rc;
    }
#endif
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT, rc=0;
#ifdef MULTITILE
    if((cout%TOUT)==0){
        int total=cout/TOUT;
        if(cin<=RED_MAX){
            for(int t0=0;t0<total;t0+=HW_HEAD_MAX){
                int nt=total-t0; if(nt>HW_HEAD_MAX) nt=HW_HEAD_MAX;
                rc|=mvm_tile_multi(wt+(unsigned)t0*cin_pad*PIX, in, out+(unsigned)t0*Tt*PIX,
                                   Tt, cin, cin_pad, nt, gelu);
            }
            return rc;
        }else{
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
                if(!first){
#ifdef HANGDIAG
                    uart_puts("\n<accum cout="); pdec(cout); uart_puts(">"); UFLUSH();
#endif
                    rc|=hw_elem_add_big(out,A_PART,out,Tt,cout);   // 大 cb 分块(ELEM bug 绕过)
                }
                first=0;
            }
            return rc;   // gelu never requested on split path here (SwiGLU SiLU is a separate LUT pass)
        }
    }
#endif
    for(int co0=0;co0<cout;co0+=TOUT){
        int cb=cout-co0; if(cb>TOUT) cb=TOUT;
        uint32_t out_b=out+(unsigned)(co0/TOUT)*Tt*PIX;
        if(cin<=RED_MAX){
            rc|=mvm_tile(wt+(unsigned)(co0/TOUT)*cin_pad*PIX, in, out_b, Tt, cin, cb, gelu);
        }else{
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
        }
    }
    return rc;
}

#ifdef INT4W
// ============ W4A16 INT4 projection MVM (inline FP16 scales, int4_en=head_cfg[26]) ============
//   Weights are INT4 F2W with per-input-group-128 FP16 scale-beats interleaved (int4_format.py INLINE).
//   The dequant HW (gemm_int4_dequant) expands INT4->FP16 x scale before the UNCHANGED FP16 MAC. Bias is
//   NOT folded (kept FP16, added on CPU). Only the cin>RED_MAX multi-tile path is needed (int4 cin>=896).
//   Per (output-tile t0, reduction-chunk ci0): wt = base + t0*ngf*33*PIX + (ci0/128)*33*PIX;
//   Weight_Win(Reg12) = (cbk/128)*33 beats/output-group; Reg16 = cbk (scatter chin); per-group stride
//   (Reg9/10) = ngf*33*PIX. RED_MAX must be a multiple of 128 (256 ok) so ci0 aligns to input-groups.
#define I4_BPG 33                        // beats/input-group = 1 scale + 32 int4 (128 chin @ 4 pix/beat)
static int mvm_tile_multi_int4(uint32_t wt,uint32_t in,uint32_t out,int Tt,int cin,int wt_grp,int ntile){
    uint32_t hc=((unsigned)ntile<<8)|(unsigned)ntile; hc|=(1u<<26);            // int4_en
    GEMM_WR(WT_BASE, wt); GEMM_WR(ACT_BASE, in);
    GEMM_WR(ACT_HSTRIDE, 0); GEMM_WR(ACT_GSTRIDE, PIX*Tt);
    GEMM_WR(OUT_BASE, out); GEMM_WR(OUT_HSTRIDE, PIX*Tt); GEMM_WR(OUT_GSTRIDE, PIX*Tt);
    GEMM_WR(WT_HSTRIDE, PIX*wt_grp); GEMM_WR(WT_GSTRIDE, PIX*wt_grp);      // per-tile stride = ngf*33*PIX (INT4 blob)
    GEMM_WR(N, TOUT);
    GEMM_WR(K, cin);                                // k = 归约长度=cin (reduction). HW derives int4 read=(cin/128)*33
    GEMM_WR(M, Tt);
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, hc) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, hc >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, hc >> 24) | ACC_FLD(GEMM_BIAS_EN, hc >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_WR(FMT, ACC_FMT_WORD(GEMM_FMT_FP16, GEMM_FMT_INT4, GEMM_FMT_FP16)); GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0; PB(_m);
    while(rd!=1&&--to>0) rd=GEMM_DONE(); PE(p_mvm,_m);
    settle();
    return to>0?0:1;
}
static int mvm_f2w_int4(uint32_t wt,uint32_t in,uint32_t out,int Tt,int cin,int cout,int gelu){
    (void)gelu;                                                               // int4 projections never gelu
    int total=cout/TOUT, ngf=cin/INT4_G, rc=0, first=1;
    for(int ci0=0;ci0<cin;ci0+=RED_MAX){
        int cbk=cin-ci0; if(cbk>RED_MAX) cbk=RED_MAX;
        uint32_t in_b=in+(unsigned)(ci0/TOUT)*Tt*PIX;
        uint32_t dst=first?out:A_PART;
        uint32_t ci_off=(unsigned)(ci0/INT4_G)*I4_BPG*PIX;
        for(int t0=0;t0<total;t0+=HW_HEAD_MAX){
            int nt=total-t0; if(nt>HW_HEAD_MAX) nt=HW_HEAD_MAX;
            uint32_t wt_b=wt+(unsigned)t0*(unsigned)ngf*I4_BPG*PIX+ci_off;
            rc|=mvm_tile_multi_int4(wt_b,in_b,dst+(unsigned)t0*Tt*PIX,Tt,cbk,ngf*I4_BPG,nt);
        }
        if(!first) rc|=hw_elem_add_big(out,A_PART,out,Tt,cout);   // 大 cb 分块(ELEM bug 绕过)
        first=0;
    }
    return rc;
}
static void cpu_add_bias(uint32_t base,unsigned boff,int Tt,int C){           // A += FP16 bias[C] (q/k/v)
    const volatile u16 *b=(const volatile u16*)(WT_BLOB+boff);
    for(int t=0;t<Tt;t++)for(int c=0;c<C;c++)
        feat_put(base,Tt,t,c, f2h(h2f(feat_get(base,Tt,t,c))+h2f(b[c])));
    cache_wb();
}
// decode(Tt=1)专用:bias 加法走 ELEM 引擎。blob 的 bias 是平铺 FP16[C],
//   与 Tt=1 的 feat [1,C] 布局逐字节同构 → 直接当第二操作数;CPU 软浮点 5.5M cyc/token → HW ~0.2M。
//   prefill(Tt>1 需广播)仍走 cpu_add_bias。前后 cache_wb:前=清 CPU 脏行,后=失效给后续 CPU 读(rope)。
static void hw_bias_add1(uint32_t base,unsigned boff,int C){
    cache_wb(); hw_elem_add(base, WT_BLOB+boff, base, 1, C); cache_wb();
}
#define MVMW(wt,in,out,Tt,cin,cout,g) mvm_f2w_int4((wt),(in),(out),(Tt),(cin),(cout),(g))
#else
#define MVMW(wt,in,out,Tt,cin,cout,g) mvm_f2w((wt),(in),(out),(Tt),(cin),(cout),(g))
#endif

// Softmax: per-row over C columns. need_mask=1 -> CAUSAL (row i sees cols j<=i).
static int hw_softmax(uint32_t in,uint32_t out,int Tt,int C,int need_mask){
    int cdt=(C+TOUT-1)/TOUT;
    SOFTMAX_WR(MASK, need_mask); SOFTMAX_WR(IN_BASE, in);
    SOFTMAX_WR(HSTRIDE, PIX*Tt*cdt); SOFTMAX_WR(IN_GSTRIDE, PIX*Tt);
    SOFTMAX_WR(OUT_BASE, out); SOFTMAX_WR(OUT_GSTRIDE, PIX*Tt);
    SOFTMAX_WR(HEADS, 1); SOFTMAX_WR(N, C); SOFTMAX_WR(M, Tt); SOFTMAX_WR(MASK_OFFSET, 0);
    
    SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX);
    PB(_sm); int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=SOFTMAX_DONE(); PE(p_mvm,_sm);
    settle();
    return to>0?0:1;
}

// ================= Qwen-specific CPU kernels =================
// fast inverse sqrt (Quake magic constant + 3 Newton iters -> ~1e-6, no FPU/libm).
static float cpu_rsqrt(float x){
    union{ float f; uint32_t u; } u; u.f=x;
    float xh=0.5f*x;
    u.u=0x5f3759dfu-(u.u>>1);
    float y=u.f;
    y=y*(1.5f-xh*y*y);
    y=y*(1.5f-xh*y*y);
    y=y*(1.5f-xh*y*y);
    return y;
}
// RMSNorm: out[t,c] = x[t,c] * rsqrt(mean(x^2)+eps) * gamma[c]. No mean-subtract, no beta.
//   gamma raw FP16 @WT_BLOB+goff. Variance/normalize in fp32 (matches qwen_ref.py), store FP16.
static void cpu_rmsnorm(uint32_t in,uint32_t out,unsigned goff,int Tt,int C){
    PB(_r); const volatile u16 *g=(const volatile u16*)(WT_BLOB+goff);
    for(int t=0;t<Tt;t++){
        float ss=0.0f;
        for(int c=0;c<C;c++){ float v=h2f(feat_get(in,Tt,t,c)); ss+=v*v; }
        float inv=cpu_rsqrt(ss/(float)C + RMS_EPS);
        for(int c=0;c<C;c++){
            float v=h2f(feat_get(in,Tt,t,c));
            feat_put(out,Tt,t,c, f2h(v*inv*h2f(g[c])));
        }
    }
    PE(p_rms,_r);
}

// ================= RMSNorm on HARDWARE (-DHW_RMS): ln op (LN_START), rms_mode =================
//   The LN op computes  out = gamma*(x - mean)*rsqrt(var) + bias.  With LN NORM.rms_mode
//   the datapath forces mean=0 and var=E[x^2] -> exact RMSNorm.  gamma/bias are DMA'd
//   from ONE contiguous region: [gamma FP16[D]][bias FP16[D]] (natural channel order, 2*D FP16).
//   Qwen RMSNorm is gamma-only (bias=0), so at startup we pre-build a tiny scratch buffer per norm
//   (gamma copied from the blob + a zeroed bias) in PL-DDR and point the LN op there.  This needs NO
//   blob repack: the blob keeps its raw gamma-only LN segments (still read by cpu_rmsnorm fallback).
#ifdef HW_RMS
static uint32_t real_to_FP20(unsigned FP32_i){          // FP32 -> FP20 (bit-exact vs verify)
    unsigned s=(FP32_i>>31)&1, e=(FP32_i>>23)&0xff, f=FP32_i&0x7fffff; unsigned o_e,o_m;
    if(e<84) return (s<<19);
    if(e>=159) return (s<<19)|(0x3e<<13)|0x1fff;
    if(e>=97){ o_e=e-96; unsigned m=f>>10; if((f>>9)&1){m+=1; if(m>=0x2000){m=0;o_e++;}} o_m=m&0x1fff; }
    else { o_e=0; unsigned mant=(1u<<23)|f; unsigned r=97-e; unsigned m=mant>>(r+10); if((mant>>(r+9))&1)m+=1; o_m=m&0x1fff; }
    return (s<<19)|((o_e&0x3f)<<13)|(o_m&0x1fff);
}
static inline uint32_t f32_to_fp20(float x){ unsigned X=*(unsigned*)&x; return real_to_FP20(X); }

#ifndef GB_BASE
#define GB_BASE  0x86400000u                            // PL-DDR gap (acts end 0x86100000, SiLU @0x87000000)
#endif
#define GB_DPAD  ((((D)+TOUT-1)/TOUT)*TOUT)             // channel-group-padded D (896 already aligned)
#define GB_STRIDE (2u*(unsigned)GB_DPAD*2u)             // [gamma][bias], each GB_DPAD FP16 (bytes)
static uint32_t GB_LN1[NBLK], GB_LN2[NBLK], GB_LNF;
static uint32_t gb_fill(uint32_t dst,unsigned goff){    // dst <- [gamma(goff) FP16[D],0..][0 bias]
    const volatile u16 *g=(const volatile u16*)(WT_BLOB+goff);
    volatile u16 *d=(volatile u16*)dst;
    for(int c=0;c<GB_DPAD;c++) d[c]=(c<D)?g[c]:0;       // gamma (pad-to-group with 0)
    for(int c=0;c<GB_DPAD;c++) d[GB_DPAD+c]=0;          // bias = 0 (Qwen RMSNorm has no beta)
    return dst;
}
static void rms_init(void){
    uint32_t p=GB_BASE;
    for(int i=0;i<NBLK;i++){ GB_LN1[i]=gb_fill(p,OFF_LN1[i]); p+=GB_STRIDE; }
    for(int i=0;i<NBLK;i++){ GB_LN2[i]=gb_fill(p,OFF_LN2[i]); p+=GB_STRIDE; }
    GB_LNF=gb_fill(p,OFF_LNF); p+=GB_STRIDE;
    cache_wb();
}
static int hw_rmsnorm(uint32_t gb_addr,uint32_t in,uint32_t out,int Tt){
#ifdef A1_LONGCTX
    if(Tt>A15_QTILE){                                   // long prompt: query-tile (rmsn in/out are D chans)
        int rc=0;
        for(int q0=0;q0<Tt;q0+=A15_QTILE){
            int qn=(Tt-q0<A15_QTILE)?(Tt-q0):A15_QTILE;
            feat_gather(A_QTIN,in,Tt,q0,qn,D); cache_wb();
            rc|=hw_rmsnorm(gb_addr,A_QTIN,A_QTOUT,qn); cache_wb();
            feat_scatter(out,A_QTOUT,Tt,q0,qn,D); cache_wb();
        }
        return rc;
    }
#endif
    int chin_dt=(D+TOUT-1)/TOUT;
    uint32_t fp20=f32_to_fp20(1.0f/(float)D);
    LN_WR(GB_BASE, gb_addr); LN_WR(IN_BASE, in);
    LN_WR(IN_GSTRIDE, PIX*Tt); // IN surface/line stride (HIN=1)
    LN_WR(OUT_BASE, out); LN_WR(OUT_GSTRIDE, PIX*Tt); // OUT surface/line
    LN_WR(N, D); LN_WR(M, Tt); LN_WR(M_VALID, Tt);
    LN_WR(INV_N, fp20);
    LN_WR(NORM, LN_RMS_MASK);                                          // RMSNorm(CSR v1 写 3 = 两个模式位)
    LN_START(LN_SUBFUNC_NORM);
    PB(_r); int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=LN_DONE(); PE(p_rms,_r);
    settle();
    return to>0?0:1;
}
#define RMSN(in,out,goff,gb,Tt) do{ hw_rmsnorm((gb),(in),(out),(Tt)); cache_wb(); }while(0)
#else
#define RMSN(in,out,goff,gb,Tt) do{ cpu_rmsnorm((in),(out),(goff),(Tt),D); cache_wb(); }while(0)
#endif

// SiLU LUT: FP16->FP16 table @0x87000000 (128KB PL-DDR), copied from the baked blob segment
//   (pack_qwen builds it exactly). cpu_silu = single table load per element, no soft-float.
#define SILU_LUT ((volatile u16*)0x87000000u)
static void silu_lut_load(void){
    const volatile u16 *src=(const volatile u16*)(WT_BLOB+OFF_SILU_LUT);
    for(unsigned i=0;i<65536;i++) SILU_LUT[i]=src[i];
    cache_wb();
}
static void cpu_silu(uint32_t base,int Tt,int cb){
    PB(_su);
    if(Tt==1){ volatile u16 *p=(volatile u16*)(uintptr_t)base;   // Tt=1: flat u16[] -> skip feat address math
        for(int c=0;c<cb;c++) p[c]=SILU_LUT[p[c]]; }
    else for(int t=0;t<Tt;t++)for(int c=0;c<cb;c++)
        feat_put(base,Tt,t,c, SILU_LUT[feat_get(base,Tt,t,c)]);
    PE(p_silu,_su);
}
// RoPE (rotate_half): for dim pair (i, i+HD/2): out[i]=x[i]*cos - x[i+H]*sin,
//   out[i+H]=x[i+H]*cos + x[i]*sin.  cos/sin baked as [MAXTOK,HD] FP16 (cos[:H]==cos[H:]).
//   token t of this buffer is at absolute position pos0+t. Applies to all `nheads` heads.
//   RoPE on HARDWARE: out = x .* cos + rotate_half_neg(x) .* sin.  The CPU only builds (pure FP16
//   moves, NO soft-float): cos/sin broadcast to all heads @ position pos0+t, and rotate_half with the
//   first-half negation (FP16 sign-flip = ^0x8000).  Then 2 elem-mul + 1 elem-add on the accelerator.
//   Temps A_SCORE/A_SMAX/A_OHEAD/A_KT are all free here (attention runs after rope).
#ifdef ROPE_TAB
// ROPE_TAB(纯固件,任何 bit 可用):rope 的三路 elem 输入逐位不变,只省 CPU 胶水。
//   ①decode(Tt=1):[1,C] 布局退化为纯连续 → cos/sin 广播行开机预铺成 [TMAX,D] 表
//     (行=blob 行广播 NH 份,1792B/行,K 的 2 头恰为行前缀),行指针直接当 elem B 操作数;
//   ②prefill(Tt>1,pos0 恒 0):[Tt,D] 布局随 Tt 变 → 每请求首层重铺一次(从①表字宽搬),
//     后 23 层直接复用(不开 ROPE_TAB 时每层每 token 从 PS-DDR 逐元素重播,~2000 次慢读/层);
//   ③rotate_half 字宽化:头内半区=2 个 ch-group 的连续块,u32 搬运 + ^0x80008000 符号翻转(位精确)。
//   表区 0x88400000..0x885FFFFF(PL-DDR 空闲区,不与其他区重叠:KV@TMAX256 止于 0x88300000,loader@0x8F000000)。
#define RTAB_COS  0x88400000u              // decode 广播表 [TMAX,D] 行连续, <=448KB
#define RTAB_SIN  0x88480000u
#define RTAB_PCOS 0x88500000u              // prefill 广播表 [Tt,D] feat 布局, <=448KB
#define RTAB_PSIN 0x88580000u
#define RTAB_ROWB ((unsigned)D*2u)         // 1792B: 一行 = blob 行 [HD] 广播到 NH 头
static void rope_tab_init(void){           // 开机一次:blob [MAXTOK,HD] -> [TMAX,D] 广播表
    const volatile u16 *rc=(const volatile u16*)(WT_BLOB+OFF_ROPE_COS);
    const volatile u16 *rs=(const volatile u16*)(WT_BLOB+OFF_ROPE_SIN);
    uint32_t row[HD/2];                    // 一 blob 行(128B),按字暂存(PS-DDR 只读 TMAX*HD*2 次)
    for(unsigned p=0;p<(unsigned)TMAX;p++){
        volatile uint32_t *dc=(volatile uint32_t*)(RTAB_COS+p*RTAB_ROWB);
        volatile uint32_t *ds=(volatile uint32_t*)(RTAB_SIN+p*RTAB_ROWB);
        u16 *r16=(u16*)row;
        for(int j=0;j<HD;j++) r16[j]=rc[p*HD+j];
        for(int h=0;h<NH;h++) for(int k=0;k<HD/2;k++) dc[h*(HD/2)+k]=row[k];
        for(int j=0;j<HD;j++) r16[j]=rs[p*HD+j];
        for(int h=0;h<NH;h++) for(int k=0;k<HD/2;k++) ds[h*(HD/2)+k]=row[k];
    }
    cache_wb();
}
static int g_rope_pTt=0;                   // prefill 表当前铺的 Tt(变了才重铺;内容只依赖 Tt)
static void rope_ptab_build(int Tt){       // [TMAX,D] 行连续 -> [Tt,D] feat 布局(ch-group 主序)
    for(unsigned g=0;g<(unsigned)(D/TOUT);g++)
        for(int t=0;t<Tt;t++){
            volatile uint32_t *sc=(volatile uint32_t*)(RTAB_COS+(unsigned)t*RTAB_ROWB)+g*(PIX/4);
            volatile uint32_t *ss=(volatile uint32_t*)(RTAB_SIN+(unsigned)t*RTAB_ROWB)+g*(PIX/4);
            volatile uint32_t *dc=(volatile uint32_t*)(RTAB_PCOS+(g*(unsigned)Tt+(unsigned)t)*PIX);
            volatile uint32_t *ds=(volatile uint32_t*)(RTAB_PSIN+(g*(unsigned)Tt+(unsigned)t)*PIX);
            for(int w=0;w<PIX/4;w++){ dc[w]=sc[w]; ds[w]=ss[w]; }
        }
}
static void rope_rot_build(uint32_t base,uint32_t dst,int Tt,int nheads){
    // rotate_half 字宽化:头 = HD/TOUT(4) 个 ch-group 的连续块(块=Tt*PIX B);前半区(2 组)
    //   = -x2(^0x80008000),后半区 = x1。元素 j 与 j+H 恰差半区块偏移,组内 lane 序不变。
    const int HW2=(HD/TOUT/2)*Tt*(PIX/4);  // 半区字数
    for(int h=0;h<nheads;h++){
        volatile uint32_t *x=(volatile uint32_t*)(base+(unsigned)h*(HD/TOUT)*(unsigned)Tt*PIX);
        volatile uint32_t *r=(volatile uint32_t*)(dst +(unsigned)h*(HD/TOUT)*(unsigned)Tt*PIX);
        for(int w=0;w<HW2;w++) r[w]=x[HW2+w]^0x80008000u;
        for(int w=0;w<HW2;w++) r[HW2+w]=x[w];
    }
}
static void apply_rope(uint32_t base,int Tt,int nheads,int pos0){
    PB(_ro); const int C=nheads*HD;
    uint32_t tc,ts;
    if(Tt==1){ tc=RTAB_COS+(unsigned)pos0*RTAB_ROWB; ts=RTAB_SIN+(unsigned)pos0*RTAB_ROWB; }
    else{ if(g_rope_pTt!=Tt){ rope_ptab_build(Tt); g_rope_pTt=Tt; }   // prefill: pos0 恒 0
          tc=RTAB_PCOS; ts=RTAB_PSIN; }
    rope_rot_build(base,A_SCORE,Tt,nheads);
    cache_wb();
    hw_elem_mul(base,   tc, A_KT,   Tt, C);       // a   = x   .* cos
    hw_elem_mul(A_SCORE,ts, A_SMAX, Tt, C);       // b   = rot .* sin
    hw_elem_add(A_KT,   A_SMAX, base, Tt, C);     // out = a + b
    PE(p_rope,_ro);
}
#else
static void apply_rope(uint32_t base,int Tt,int nheads,int pos0){
    PB(_ro); const volatile u16 *rc=(const volatile u16*)(WT_BLOB+OFF_ROPE_COS);
    const volatile u16 *rs=(const volatile u16*)(WT_BLOB+OFF_ROPE_SIN);
    const int H=HD/2, C=nheads*HD;
    for(int t=0;t<Tt;t++){
        const volatile u16 *ct=rc+(unsigned)(pos0+t)*HD;
        const volatile u16 *st=rs+(unsigned)(pos0+t)*HD;
        for(int h=0;h<nheads;h++){ int c0=h*HD;
            for(int j=0;j<HD;j++){
                feat_put(A_SMAX ,Tt,t,c0+j, ct[j]);                 // cos broadcast per head
                feat_put(A_OHEAD,Tt,t,c0+j, st[j]);                 // sin broadcast per head
                u16 xr=(j<H)?(u16)(feat_get(base,Tt,t,c0+j+H)^0x8000u)   // rotate_half + negate (first half)
                            :       feat_get(base,Tt,t,c0+j-H);
                feat_put(A_SCORE,Tt,t,c0+j, xr);
            }
        }
    }
    cache_wb();
    hw_elem_mul(base,   A_SMAX, A_KT,   Tt, C);   // a   = x   .* cos
    hw_elem_mul(A_SCORE,A_OHEAD,A_SMAX, Tt, C);   // b   = rot .* sin
    hw_elem_add(A_KT,   A_SMAX, base,   Tt, C);   // out = a + b
    PE(p_rope,_ro);
}
#endif

// ================= CPU glue (VERBATIM from acc_gpt2.c) =================
static void set_bias_ch(uint32_t base,int Tt,int cin_orig){
    int pad=((cin_orig+1+TOUT-1)/TOUT)*TOUT;
    for(int t=0;t<Tt;t++){
        feat_put(base,Tt,t,cin_orig, f2h(1.0f));
        for(int c=cin_orig+1;c<pad;c++) feat_put(base,Tt,t,c, 0);
    }
}
static void residual_add(uint32_t x,uint32_t y,int Tt,int C){
    // x = x + y on the ACCELERATOR (elem-add op) instead of CPU soft-float. in-place safe.
    PB(_v); cache_wb(); hw_elem_add(x,y,x,Tt,C); PE(p_resid,_v);
}
// argmax over VOCAB FP16 logits WITHOUT soft-float: map each FP16 to a monotonic uint16 key
//   (positive -> 0x8000..0xFFFF, negative -> 0x0000..0x7FFF reversed), then plain integer compare.
//   Avoids 151936 h2f() soft-float conversions/token.
static int argmax_logits(void){
    const volatile u16 *L=(const volatile u16*)(uintptr_t)A_LOGIT;   // Tt=1: feat byte(c)=2*c -> flat u16[]
    u16 h0=L[0]; u16 bkey=(u16)(h0^((h0&0x8000u)?0xFFFFu:0x8000u)); int best=0;
    for(int c=1;c<VOCAB;c++){
        u16 h=L[c];
        u16 key=(u16)(h^((h&0x8000u)?0xFFFFu:0x8000u));
        if(key>bkey){ bkey=key; best=c; }
    }
    return best;
}
#ifdef HW_ARGMAX
// -DHW_ARGMAX:lm_head 的 argmax 走 softmax 引擎旁路 —— S0 比较树在算行最大,
//   读 SOFTMAX_RD(ARGMAX)={maxFP16,argmax16}。VOCAB=151936 超 softmax 通道字段(≤65520)→ 分 3 段
//   (50656=3166组x16 对齐),CPU 用与 argmax_logits 同款单调键归并(严格>,先段先得,语义一致)。
//   softmax 数值结果写 A_SMAX 当废料;每段读+写 ~9.5K 拍 → 总 ~60K cyc,对 CPU 扫描 5.9M。
//   超时自动回退 CPU 版(安全网)。golden 即验证器:生成的 token id 就是 argmax 输出。
static int hw_argmax_logits(void){
    const unsigned segC=50656u;
    unsigned best_key=0; int best=-1;
    for(unsigned off=0; off<VOCAB; off+=segC){
        unsigned C=(VOCAB-off<segC)?(VOCAB-off):segC;
        if(hw_softmax(A_LOGIT+off*2u, A_SMAX, 1, (int)C, 0)) return argmax_logits();
        uint32_t p=SOFTMAX_RD(ARGMAX);
        u16 mv=(u16)(p>>16); unsigned idx=(p&0xFFFFu);
        unsigned key=(unsigned)(u16)(mv^((mv&0x8000u)?0xFFFFu:0x8000u));
        if(best<0 || key>best_key){ best_key=key; best=(int)(off+idx); }
    }
    return best;
}
#define ARGMAX_LOGITS() hw_argmax_logits()
#else
#define ARGMAX_LOGITS() argmax_logits()
#endif
// attn 缩放 1/sqrt(HD)=2^-3 折进 K
//   (见 scale8_*;2 的幂在 FP16 上是无舍入指数移位,(q*s)·k ≡ q·(s*k) 逐位一致),
//   Q/O 用 feat 通道组指针视图直读直写(feat [Tt,C] 的组连续性:子范围 = base+(c0/16)*Tt*32),不另拷 Q、不另并头。
#define A_CHVIEW(base,c0,Tt) ((base)+(unsigned)((c0)/TOUT)*(unsigned)(Tt)*PIX)
static inline u16 h_scale8(u16 h){                      // FP16 ×2^-3:e>3 精确移位;罕见路走 float 公式
    unsigned e=(h>>10)&0x1Fu;
    if(e>3u&&e<31u) return (u16)(h-(3u<<10));
    if(e==0u&&!(h&0x3FFu)) return h;                    // ±0
    return f2h(h2f(h)*SCALE_F);                         // denormal/e<=3/inf/nan:h2f(h)*SCALE_F 再舍回 FP16
}
static void scale8_feat(uint32_t base,int Tt,int C){    // A_K *= 2^-3(prefill/no-KV 路,attention 前)
    PB(_s8); for(int t=0;t<Tt;t++)for(int c=0;c<C;c++)
        feat_put(base,Tt,t,c, h_scale8(feat_get(base,Tt,t,c))); PE(p_attn,_s8);
}
// arrange kv-head's K into an F2W weight W[chin=d][chout=tk] = K[tk][c0+d] (K^T) for QK^T via mvm_f2w.
//   Reads the separate A_K buffer at channel c0 (= kv_head*HD). cin_pad = ceil(HD/TOUT)*TOUT = HD.
static void arrange_kT(uint32_t dst,uint32_t ksrc,int Tt,int c0){
    int cin_pad=((HD+TOUT-1)/TOUT)*TOUT;
    for(int tk=0;tk<Tt;tk++)for(int d=0;d<HD;d++)
        *(volatile u16*)(dst+((unsigned)(tk/TOUT)*cin_pad+d)*PIX+(tk%TOUT)*2)
            = feat_get(ksrc,Tt,tk,c0+d);
}
// (没有单独的并头步骤:AV 直接写 A_CHVIEW(A_ATTN,c0,Tt) 视图)
static void prefill_pad(uint32_t base,int Tt,int C){
    int pad=((C+TOUT-1)/TOUT)*TOUT;
    for(int t=0;t<Tt;t++)for(int c=C;c<pad;c++) feat_put(base,Tt,t,c, 0xfbff);   // -65504
}
// (softmax 硬件的因果 mask 在 Tt > 16 跨组时正确:与「CPU 加性 mask + need_mask=0」输出逐字节相同。
//   长提示的 logit 误差来源是 ELEM 大 cb,见 hw_elem_add_big。)

#ifdef TRACE
#define TR(s) uart_puts(s)
#define TRR(s,r) do{ uart_puts(s); pdec(r); uart_putc(' '); }while(0)
#else
#define TR(s)
#define TRR(s,r) do{ (void)(r); }while(0)
#endif

// ================= A1: long-context ATTENTION via QUERY-TILING (opt-in) =================
//   The ~120 prefill cap is the per-op activation BUF (Tt query rows × 512 × 2B ≤ 128KB).
//   A1 tiles ATTENTION by processing query rows in tiles of A1_QTILE(≤120): each tile runs the
//   SAME proven QK^T / softmax / PV operators on qn≤A1_QTILE query rows against ALL Tt keys, then
//   scatters its HD outputs into A_ATTN. Keys need NO tiling here — mvm_f2w already tiles cout
//   (=keys) by TOUT, and PV's V-weight (cin=Tt keys ≤ wt-BRAM depth 512) fits. Causal masking
//   uses the proven "CPU additive mask + need_mask=0" path (byte-identical to the HW causal
//   mask, see the note above), generalized with the query-tile offset q0.
//   A1 ALONE does NOT lift the cap: the projection/FFN/RMSN Matrix ops are ALSO Tt-limited.
//     A1.5 (the guarded-recursion tiling atop hw_rmsnorm/mvm_f2w, see the A1.5 block above) tiles those too,
//     so with BOTH the prefill handles Tt up to TMAX-1. Board-validated byte-exact vs
//     FP32 qwen_ref at np=96/97/121/139 (139-tok "…capital of France is" -> golden the-capital-of…).
//   OPT-IN: compiled only under -DA1_LONGCTX. The default build (attention() body, the ≤120 clamp)
//     does not include it.
#endif // ACC_QWEN_OPS_H
