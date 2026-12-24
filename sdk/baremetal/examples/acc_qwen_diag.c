//-----------------------------------------------------------------
// acc_qwen_diag.c -- baremetal Qwen2.5-0.5B-Instruct (FP16) forward + greedy generation on the
//   Aivado accelerator.  ADAPTS acc_gpt2.c: the CSR macros, drivers (mvm_tile / mvm_tile_multi /
//   mvm_f2w / hw_elem_add / hw_softmax) and CPU glue (feat_put/feat_get, set_bias_ch, residual_add,
//   copy_q_scaled, arrange_kT, merge_head, prefill_pad, f2h/h2f, cache_wb, settle, DONE, pdec) are
//   reused VERBATIM.  Weights: offline F2W blob (models/pack_qwen.py -> qwen_hw.bin) @WT_BLOB
//   (PS-DDR 0xC0000000); offsets/dims from qwen_layout.h.
//
//   Qwen2 vs GPT-2 differences handled here:
//     * token embed ONLY (no learned wpe) -- position enters via RoPE.
//     * RMSNorm (no mean-subtract, no beta) instead of LayerNorm -> cpu_rmsnorm (fast rsqrt).
//     * RoPE (rotate_half, theta 1e6) on Q(14 heads) & K(2 heads) -> apply_rope with baked cos/sin.
//     * GQA: 14 query heads, 2 kv heads (each kv head shared by NREP=7 q heads); separate q/k/v bufs.
//     * QKV have bias (folded reduction row); o_proj / gate / up / down have NO bias.
//     * SwiGLU MLP: down( silu(gate) (*) up ) -- SiLU via LUT, elementwise-mul via HW elem mode 2.
//     * tied lm_head over the LAST token (reshape_f2w(embed^T), cin=D, no bias).
//   Blob is packed Tout16 (TS_TOUT=16) -> TOUT=16/PIX=32 fixed. Compile:
//     riscv64-unknown-elf-gcc -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2
//       -ffreestanding -nostdlib -Wl,--build-id=none -DINVAL_FENCE -DBOARD -DMULTITILE
//       -T link.ld crt0.S acc_qwen.c -lgcc
//-----------------------------------------------------------------
#include "../bm.h"
#ifdef INT4W
#include "qwen_layout_int4.h"     // W4A16: INT4 weights + inline FP16 scales + raw embed + FP16 bias
#else
#include "qwen_layout.h"
#endif

typedef unsigned short u16;
// blob is Tout16 -> output-tiling width 16, PIX = TOUT*2 bytes/pixel slot (16 FP16/channel-group).
#define TOUT 16
#define PIX  32
#define TMAX 64                 // hard cap on sequence length (prompt + generated) -- must be <= MAXTOK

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

#ifndef RED_MAX
#define RED_MAX 512             // reduction chunk size. 512 = full wt-BRAM depth (Tout16, s_WT_BUF=17):
                                //   halves the reduction passes vs 256 -> fewer CPU partial-sum hw_elem_add
                                //   (down cin=4864: 19->10 passes) -> saves ~44ms (elem 71->34, settle 47->35),
                                //   bit-exact on silicon. Use 256 for Tout8 (smaller buffer).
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
#define MAX_TOKEN   64u                         // hard cap on cached seq len (== TMAX)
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
static inline int hw_elem_mul(uint32_t a,uint32_t b,uint32_t o,int Tt,int cb){ return hw_elem(a,b,o,Tt,cb,2); }

// full F2W MVM: out[T,cout] = in[T,cin] @ W[cin,cout], cout tiled by TOUT, reduction chunked >RED_MAX.
static int mvm_f2w(uint32_t wt,uint32_t in,uint32_t out,int Tt,int cin,int cout,int gelu){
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
                    rc|=hw_elem_add(out,A_PART,out,Tt,cout);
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
    GEMM_WR(K, cin);                                // k = cin(归约长度)。INT4 时硬件按 k 算读拍数 = (cin/128)*33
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
        if(!first) rc|=hw_elem_add(out,A_PART,out,Tt,cout);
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
// gather head hh's Q into a compact [T,HD] buffer, scaled by 1/sqrt(HD)=SCALE_F (folds attn scale)
//   (踩坑总账 §9.44):1/sqrt(HD)=2^-3 在 FP16 上是**无舍入的指数移位** ——
//     纯整数操作,与 f2h(h2f(h)*SCALE_F) 逐位一致;次正规/0/inf/nan 回落到同一段软浮点。
//     与 acc_gpt2.c / acc_gpt2_ops.h 里的同名函数逐字一致。
static inline u16 scale_eighth(u16 h){
    unsigned E=(h>>10)&0x1Fu;
    if(E>=4u && E<=30u) return (u16)((h & 0x83FFu) | ((E-3u)<<10));
    return f2h(h2f(h)*SCALE_F);
}
static void copy_q_scaled(uint32_t dst,uint32_t src,int Tt,int c0){
    PB(_q); for(int t=0;t<Tt;t++)for(int d=0;d<HD;d++)
        feat_put(dst,Tt,t,d, scale_eighth(feat_get(src,Tt,t,c0+d))); PE(p_attn,_q);   // §9.44
}
// arrange kv-head's K into an F2W weight W[chin=d][chout=tk] = K[tk][c0+d] (K^T) for QK^T via mvm_f2w.
//   Reads the separate A_K buffer at channel c0 (= kv_head*HD). cin_pad = ceil(HD/TOUT)*TOUT = HD.
static void arrange_kT(uint32_t dst,uint32_t ksrc,int Tt,int c0){
    int cin_pad=((HD+TOUT-1)/TOUT)*TOUT;
    for(int tk=0;tk<Tt;tk++)for(int d=0;d<HD;d++)
        *(volatile u16*)(dst+((unsigned)(tk/TOUT)*cin_pad+d)*PIX+(tk%TOUT)*2)
            = feat_get(ksrc,Tt,tk,c0+d);
}
static void merge_head(uint32_t dst,uint32_t src,int Tt,int c0){
    PB(_mg); for(int t=0;t<Tt;t++)for(int d=0;d<HD;d++)
        feat_put(dst,Tt,t,c0+d, feat_get(src,Tt,t,d)); PE(p_attn,_mg);
}
static void prefill_pad(uint32_t base,int Tt,int C){
    int pad=((C+TOUT-1)/TOUT)*TOUT;
    for(int t=0;t<Tt;t++)for(int c=C;c<pad;c++) feat_put(base,Tt,t,c, 0xfbff);   // -65504
}

#ifdef TRACE
#define TR(s) uart_puts(s)
#define TRR(s,r) do{ uart_puts(s); pdec(r); uart_putc(' '); }while(0)
#else
#define TR(s)
#define TRR(s,r) do{ (void)(r); }while(0)
#endif

// ================= attention (GQA, per query head, CAUSAL) =================
//   Q/K already RoPE'd. For query head hh, kv head = hh/NREP. scores = (Q*scale) @ K^T,
//   causal softmax, O = softmax @ V. Reads separate A_Q/A_K/A_V buffers.
static void attention(int Tt){
    for(int hh=0;hh<NH;hh++){
        int c0=hh*HD;              // Q head channel in A_Q
        int kv=hh/NREP;            // GQA kv head
        int c0kv=kv*HD;            // kv head channel in A_K / A_V
        int r;
        uint32_t v_head=A_V+(unsigned)(c0kv/TOUT)*Tt*PIX;   // V slice as F2W weight
        TR("\n<h"); TRR("",hh);
        cache_wb();
        copy_q_scaled(A_QH,A_Q,Tt,c0);      // Q head compact, * 1/sqrt(HD)
        arrange_kT(A_KT,A_K,Tt,c0kv);       // K^T for this kv head
        cache_wb();
        r=mvm_f2w(A_KT,A_QH,A_SCORE,Tt,HD,Tt,0);  TRR("qk=",r);
        cache_wb();
        prefill_pad(A_SCORE,Tt,Tt);
        cache_wb();
        r=hw_softmax(A_SCORE,A_SMAX,Tt,Tt,1);     TRR("sm=",r);   // causal
        cache_wb();
        r=0;
#ifdef MULTITILE
        r|=mvm_tile_multi(v_head, A_SMAX, A_OHEAD, Tt, Tt, Tt, HD/TOUT, 0);
#else
        for(int g=0; g*TOUT<HD; g++)
            r|=mvm_tile(v_head+(unsigned)g*Tt*PIX, A_SMAX, A_OHEAD+(unsigned)g*Tt*PIX, Tt, Tt, TOUT, 0);
#endif
        TRR("av=",r);
        cache_wb();
        merge_head(A_ATTN,A_OHEAD,Tt,c0);   TR("mg");
    }
    cache_wb();
}

// ================= one transformer block (pre-norm, Qwen offsets) =================
static void block(int i,uint32_t x,int Tt){
    RMSN(x,A_LN,OFF_LN1[i],GB_LN1[i],Tt);
#ifdef DBG
    if(i==0&&g_dbg) dbg4("[C] blk0 rmsnorm1",A_LN,Tt,Tt-1);
#endif
#ifdef INT4W
    cache_wb(); TR("<ln1>");                                  // int4: no bias-fold; bias added on CPU below
    mvm_f2w_int4(WT_BLOB+OFF_Q[i],A_LN,A_Q,Tt,D,D,0);   cpu_add_bias(A_Q,OFF_QB[i],Tt,D);
    mvm_f2w_int4(WT_BLOB+OFF_K[i],A_LN,A_K,Tt,D,KVD,0); cpu_add_bias(A_K,OFF_KB[i],Tt,KVD);
    mvm_f2w_int4(WT_BLOB+OFF_V[i],A_LN,A_V,Tt,D,KVD,0); cpu_add_bias(A_V,OFF_VB[i],Tt,KVD);
#else
    set_bias_ch(A_LN,Tt,D); cache_wb(); TR("<ln1>");          // q/k/v have bias
    mvm_f2w(WT_BLOB+OFF_Q[i],A_LN,A_Q,Tt,D+1,D,0);           // q_proj [896,896]+b
    mvm_f2w(WT_BLOB+OFF_K[i],A_LN,A_K,Tt,D+1,KVD,0);         // k_proj [128,896]+b (GQA)
    mvm_f2w(WT_BLOB+OFF_V[i],A_LN,A_V,Tt,D+1,KVD,0);         // v_proj [128,896]+b
#endif
    cache_wb(); TR("<qkv>");
    apply_rope(A_Q,Tt,NH ,0);                                // RoPE Q (14 heads), pos 0..Tt-1
    apply_rope(A_K,Tt,NKV,0);                                // RoPE K (2 heads)
    cache_wb(); TR("<rope>");
#ifdef DBG
    if(i==0&&g_dbg) dbg4("[C] blk0 q-postrope",A_Q,Tt,Tt-1);
#endif
#ifdef KV_CACHE
    if(g_kv_prefill){                                        // prefill: stash post-RoPE K + V (KVD chans)
        for(int t=0;t<Tt;t++)for(int ch=0;ch<KVD;ch++){
            KV_PUT_K(KCACHE(i),t,ch, feat_get(A_K,Tt,t,ch));   // K^T layout under -DKT_CACHE
            kv_put  (VCACHE(i),t,ch, feat_get(A_V,Tt,t,ch));   // V token-major (unchanged)
        }
        cache_wb();
    }
#endif
    attention(Tt); TR("<attn>");
#ifdef DBG
    if(i==0&&g_dbg) dbg4("[C] blk0 attn-out",A_ATTN,Tt,Tt-1);
#endif
    MVMW(WT_BLOB+OFF_O[i],A_ATTN,A_TMP,Tt,D,D,0);            // o_proj [896,896] NO bias
    cache_wb(); TR("<proj>");
    residual_add(x,A_TMP,Tt,D); cache_wb();
#ifdef DBG
    if(i==0&&g_dbg) dbg4("[C] blk0 aftresid",x,Tt,Tt-1);
#endif
    RMSN(x,A_LN,OFF_LN2[i],GB_LN2[i],Tt); TR("<ln2>");
    MVMW(WT_BLOB+OFF_GATE[i],A_LN,A_GATE,Tt,D,FFN,0);        // gate_proj [4864,896] NO bias
    MVMW(WT_BLOB+OFF_UP[i]  ,A_LN,A_UP  ,Tt,D,FFN,0);        // up_proj   [4864,896]
    cache_wb(); TR("<gu>");
    cpu_silu(A_GATE,Tt,FFN); cache_wb();                     // silu(gate) in place
#ifdef DBG
    if(i==0&&g_dbg) dbg4("[C] blk0 silu",A_GATE,Tt,Tt-1);
#endif
    hw_elem_mul(A_GATE,A_UP,A_GATE,Tt,FFN); cache_wb(); TR("<swiglu>");   // (*) up
#ifdef DBG
    if(i==0&&g_dbg) dbg4("[C] blk0 swiglu",A_GATE,Tt,Tt-1);
#endif
    MVMW(WT_BLOB+OFF_DOWN[i],A_GATE,A_TMP,Tt,FFN,D,0);       // down_proj [896,4864] NO bias
    cache_wb(); TR("<down>");
    residual_add(x,A_TMP,Tt,D); cache_wb();
#ifdef DBG
    if(i==0&&g_dbg) dbg4("[C] blk0 OUT",x,Tt,Tt-1);
#endif
}

// ================= token embedding (no positional -- RoPE carries position) =================
//   The blob has NO raw embed (it would push the 1.26GB blob's lm_head past the 1GB RISC-V window
//   -> garbage high-vocab logits). embed is reconstructed from the tied lm_head F2W:
//     embed[tok][c] = lm[((tok/TOUT)*CHIN_PAD + c)*TOUT + (tok%TOUT)],  CHIN_PAD=ceil(D/TOUT)*TOUT.
static void token_embed(const int *ids,int Tt){
#ifdef INT4W
    const volatile u16 *emb=(const volatile u16*)(WT_BLOB+OFF_EMBED);          // raw FP16 [VOCAB,D]
    for(int t=0;t<Tt;t++){ unsigned tok=(unsigned)ids[t];
        for(int c=0;c<D;c++) feat_put(A_X,Tt,t,c, emb[tok*(unsigned)D+(unsigned)c]); }
#else
    const volatile u16 *lm=(const volatile u16*)(WT_BLOB+OFF_LM_HEAD);
    const unsigned chin_pad=(((unsigned)D+TOUT-1)/TOUT)*TOUT;    // 896
    for(int t=0;t<Tt;t++){
        unsigned tok=(unsigned)ids[t];
        unsigned g=(tok/TOUT)*chin_pad, lane=tok%TOUT;
        for(int c=0;c<D;c++) feat_put(A_X,Tt,t,c, lm[(g+(unsigned)c)*TOUT+lane]);
    }
#endif
    cache_wb();
}

// ================= one full forward -> greedy next-token id =================
static int forward_next(const int *ids,int Tt){
    token_embed(ids,Tt);
    TR("<emb>");
#ifdef DBG
    if(g_dbg) dbg4("[C] embed",A_X,Tt,Tt-1);
#endif
    for(int i=0;i<NBLK;i++){ block(i,A_X,Tt); TR("[blk "); TRR("",i); TR("done]"); }
    RMSN(A_X,A_LN,OFF_LNF,GB_LNF,Tt);                        // final RMSNorm
#ifdef DBG
    if(g_dbg) dbg4("[C] final-norm",A_LN,Tt,Tt-1);
#endif
    for(int c=0;c<D;c++) feat_put(A_HEADIN,1,0,c, feat_get(A_LN,Tt,Tt-1,c));  // last token
    cache_wb();
    MVMW(WT_BLOB+OFF_LM_HEAD,A_HEADIN,A_LOGIT,1,D,HEAD_COUT,0);      // tied lm_head (INT4), cin=D no bias
    cache_wb();
#ifdef DBG
    if(g_dbg){ static const int cs[14]={0,16384,32768,40960,45056,46080,47248,49152,50272,65536,81920,98304,131072,151920};
        uart_puts("[C] logit scan:\n");
        for(int j=0;j<14;j++){ uart_puts("  c="); pdec(cs[j]); uart_puts(" grp="); pdec(cs[j]/TOUT);
            uart_puts(" = "); pflt(h2f(feat_get(A_LOGIT,1,0,cs[j]))); uart_putc('\n'); }
        g_dbg=0; }
#endif
    return argmax_logits();
}

#ifdef KV_CACHE
// ================= incremental decode (Tt=1, attends cached K/V) =================
static void token_embed_one(int id){            // embed ONE token
#ifdef INT4W
    const volatile u16 *emb=(const volatile u16*)(WT_BLOB+OFF_EMBED);
    for(int c=0;c<D;c++) feat_put(A_X,1,0,c, emb[(unsigned)id*(unsigned)D+(unsigned)c]);
#else
    const volatile u16 *lm=(const volatile u16*)(WT_BLOB+OFF_LM_HEAD);   // reconstruct from tied lm_head F2W
    const unsigned chin_pad=(((unsigned)D+TOUT-1)/TOUT)*TOUT;
    unsigned tok=(unsigned)id, g=(tok/TOUT)*chin_pad, lane=tok%TOUT;
    for(int c=0;c<D;c++) feat_put(A_X,1,0,c, lm[(g+(unsigned)c)*TOUT+lane]);
#endif
    cache_wb();
}
// cached K for kv-head -> F2W weight W[chin=d][chout=tk]=Kcache[tk][c0kv+d] over Lp tokens. cin_pad=HD.
static void arrange_kT_cache(uint32_t dst,uint32_t kc,int Lp,int c0kv){
    PB(_kt); int cin_pad=((HD+TOUT-1)/TOUT)*TOUT;
    for(int tk=0;tk<Lp;tk++)for(int d=0;d<HD;d++)
        *(volatile u16*)(dst+((unsigned)(tk/TOUT)*cin_pad+d)*PIX+(tk%TOUT)*2) = kv_get(kc,tk,c0kv+d); PE(p_attn,_kt);
}
// decode attention for ONE query token (pos L) over cached K/V (tokens 0..L). GQA: q head -> kv head.
static void attention_decode(uint32_t O,int l,int L){
    int Lp=L+1;
    for(int hh=0;hh<NH;hh++){
        int c0=hh*HD, kv=hh/NREP, c0kv=kv*HD;
        cache_wb();
        copy_q_scaled(A_QH,A_Q,1,c0);                        // Q head [1,HD], *1/sqrt(HD)
#ifdef KT_CACHE
        cache_wb();                                          // flush A_QH; K already sits in cache as K^T -> no arrange_kT
        mvm_f2w(KCACHE(l)+(unsigned)kv*K_KT_SZ,A_QH,A_SCORE,1,HD,Lp,0);   // QK^T reads K^T cache directly
#else
        arrange_kT_cache(A_KT,KCACHE(l),Lp,c0kv);            // cached K^T [HD,Lp]
        cache_wb();
        mvm_f2w(A_KT,A_QH,A_SCORE,1,HD,Lp,0);                // scores[1,Lp]
#endif
        cache_wb();
        prefill_pad(A_SCORE,1,Lp); cache_wb();
        hw_softmax(A_SCORE,A_SMAX,1,Lp,0);                   // NO mask (1 row sees all history)
        cache_wb();
        for(int g=0; g*TOUT<HD; g++){                        // AV: read V straight from cache
            uint32_t v_grp=VCACHE(l)+(unsigned)(c0kv/TOUT+g)*MAX_TOKEN*PIX;
            mvm_tile(v_grp, A_SMAX, A_OHEAD+(unsigned)g*PIX, 1, Lp, TOUT, 0);
        }
        cache_wb();
        merge_head(O,A_OHEAD,1,c0);
    }
    cache_wb();
}
static void block_decode(int i,uint32_t x,int L){
    RMSN(x,A_LN,OFF_LN1[i],GB_LN1[i],1);
#ifdef INT4W
    cache_wb();
    mvm_f2w_int4(WT_BLOB+OFF_Q[i],A_LN,A_Q,1,D,D,0);   cpu_add_bias(A_Q,OFF_QB[i],1,D);
    mvm_f2w_int4(WT_BLOB+OFF_K[i],A_LN,A_K,1,D,KVD,0); cpu_add_bias(A_K,OFF_KB[i],1,KVD);
    mvm_f2w_int4(WT_BLOB+OFF_V[i],A_LN,A_V,1,D,KVD,0); cpu_add_bias(A_V,OFF_VB[i],1,KVD);
#else
    set_bias_ch(A_LN,1,D); cache_wb();
    PB(_ba);
    mvm_f2w(WT_BLOB+OFF_Q[i],A_LN,A_Q,1,D+1,D,0);
    mvm_f2w(WT_BLOB+OFF_K[i],A_LN,A_K,1,D+1,KVD,0);
    mvm_f2w(WT_BLOB+OFF_V[i],A_LN,A_V,1,D+1,KVD,0);
    PE(p_ma,_ba);
#endif
    cache_wb();
    apply_rope(A_Q,1,NH ,L);                                 // RoPE at absolute position L
    apply_rope(A_K,1,NKV,L);
    cache_wb();
    for(int ch=0;ch<KVD;ch++){                               // write this token's K(post-RoPE)+V to cache
        KV_PUT_K(KCACHE(i),L,ch, feat_get(A_K,1,0,ch));   // K^T layout under -DKT_CACHE
        kv_put  (VCACHE(i),L,ch, feat_get(A_V,1,0,ch));   // V token-major (unchanged)
    }
    cache_wb();
    attention_decode(A_ATTN,i,L);
    PB(_bo); MVMW(WT_BLOB+OFF_O[i],A_ATTN,A_TMP,1,D,D,0); PE(p_ma,_bo);
    cache_wb();
    residual_add(x,A_TMP,1,D); cache_wb();
    RMSN(x,A_LN,OFF_LN2[i],GB_LN2[i],1);
    PB(_bg);
    MVMW(WT_BLOB+OFF_GATE[i],A_LN,A_GATE,1,D,FFN,0);
    MVMW(WT_BLOB+OFF_UP[i]  ,A_LN,A_UP  ,1,D,FFN,0);
    PE(p_mf,_bg);
    cache_wb();
    cpu_silu(A_GATE,1,FFN); cache_wb();
    hw_elem_mul(A_GATE,A_UP,A_GATE,1,FFN); cache_wb();
    PB(_bd); MVMW(WT_BLOB+OFF_DOWN[i],A_GATE,A_TMP,1,FFN,D,0); PE(p_mf,_bd);
    cache_wb();
    residual_add(x,A_TMP,1,D); cache_wb();
}
// decode ONE new token at absolute position `pos` -> greedy next-token id.
static int forward_decode(int id,int pos){
#ifdef PROF
    p_mvm=p_elem=p_settle=p_argmax=p_rms=p_rope=p_silu=p_resid=p_attn=0; p_ma=p_mf=p_mh=0; uint32_t _t0=tnow();
#endif
    token_embed_one(id);
    for(int i=0;i<NBLK;i++) block_decode(i,A_X,pos);
    RMSN(A_X,A_LN,OFF_LNF,GB_LNF,1);
    for(int c=0;c<D;c++) feat_put(A_HEADIN,1,0,c, feat_get(A_LN,1,0,c));
    cache_wb();
    PB(_bh); MVMW(WT_BLOB+OFF_LM_HEAD,A_HEADIN,A_LOGIT,1,D,HEAD_COUT,0); PE(p_mh,_bh);   // lm_head
    cache_wb();
    PB(_a); int best=argmax_logits(); PE(p_argmax,_a);
#ifdef PROF
    { uint32_t tot=tnow()-_t0;
      uint32_t sum=p_mvm+p_elem+p_settle+p_argmax+p_rms+p_rope+p_silu+p_resid+p_attn;
      uint32_t other=(tot>sum)?(tot-sum):0;
      uart_puts("\n [PROF tot="); pms(tot); uart_puts(" || ACC: mvm="); pms(p_mvm);
      uart_puts(" [attnP="); pms(p_ma); uart_puts(" ffn="); pms(p_mf); uart_puts(" head="); pms(p_mh);
      uart_puts(" qkav="); pms((p_mvm>p_ma+p_mf+p_mh)?(p_mvm-p_ma-p_mf-p_mh):0); uart_puts("]");
      uart_puts(" elem="); pms(p_elem); uart_puts(" || CPU: rms="); pms(p_rms);
      uart_puts(" rope="); pms(p_rope); uart_puts(" silu="); pms(p_silu);
      uart_puts(" resid="); pms(p_resid); uart_puts(" attn="); pms(p_attn);
      uart_puts(" argmax="); pms(p_argmax); uart_puts(" other="); pms(other);
      uart_puts(" settle="); pms(p_settle); uart_puts("]");
      // RAW CYCLES (ratios are clock-independent -> trustworthy, no CYC_PER_MS):
      uart_puts("\n [RAWcyc tot="); pdec(tot); uart_puts(" mvm="); pdec(p_mvm);
      uart_puts(" ma="); pdec(p_ma); uart_puts(" mf="); pdec(p_mf); uart_puts(" mh="); pdec(p_mh);
      uart_puts(" qkav="); pdec((p_mvm>p_ma+p_mf+p_mh)?(p_mvm-p_ma-p_mf-p_mh):0);
      uart_puts(" rms="); pdec(p_rms); uart_puts(" rope="); pdec(p_rope); uart_puts(" silu="); pdec(p_silu);
      uart_puts(" resid="); pdec(p_resid); uart_puts(" attn="); pdec(p_attn); uart_puts(" argmax="); pdec(p_argmax);
      uart_puts(" elem="); pdec(p_elem); uart_puts(" settle="); pdec(p_settle); uart_puts(" other="); pdec(other); uart_puts("]"); }
#endif
    return best;
}
#endif // KV_CACHE

// ================= autoregressive generation =================
#ifndef NGEN
#define NGEN 8
#endif
// DEFAULT = RAW English "The capital of France is" -> BIT-EXACT verified on silicon
//   greedy [12095,13,1084,374,279,7772,3283,304] = " Paris. It is the largest city in" (== FP32 golden).
// Other prompts (swap in + rebuild): RAW Chinese "北京是中国的" = 68990,105196,9370 ->
//   "首都，位于中国东部，是中华..." ; CHAT "中国的首都是哪里？" (T=34) = 151644,8948,198,2610,525,
//   1207,16948,11,3465,553,54364,14817,13,1446,525,264,10950,17847,13,151645,198,151644,872,198,105538,
//   59975,100132,101314,11319,151645,198,151644,77091,198 -> golden "中国的首都是北京。".
//   NOTE: this diagnostic copy merges lm_head partial sums with ONE hw_elem_add (cb=151936, 9496 groups).
//   On bits whose ELEM channel-slice count is 12 bits wide it wraps to 1304 groups, so logits for token
//   ids >= 20864 (e.g. 105538, Chinese/chat answers) are wrong whatever T is; bits with the 16-bit count
//   (台账 §2, 61a51bd) are fine. acc_qwen.c chunks this merge (hw_elem_add_big) and is correct on both.
static int ids[TMAX] = { /*PROMPT_IDS*/ 785,6722,315,9625,374, 785,6722,315,9625,374, 785,6722,315,9625,374, 785,6722,315,9625,374, 785,6722,315,9625 };  // 24 ids (timing value-independent)
#ifndef PROMPT_LEN
#define PROMPT_LEN 5
#endif

#ifdef MVM_BENCH
// Controlled mvm microbench: vary cin at fixed cout (tiles) -> separate per-beat fetch cost (A)
//   from per-tile fixed cost (B) and per-chunk cost (C). Raw cycles, value-independent timing.
static void mvm_bench(void){
    // cin-sweep (Tt=1) for A/B/C fit, THEN Tt=1 vs Tt=4 on same matrix = fetch-bound vs compute-bound
    static const int CI[]={256,512,1024,256,512,896,4864,  512,512, 256,256,  512,512,512,  256,256};
    static const int CO[]={256,256, 256,1024,1024,896, 896,  256,256, 256,256,  256,256,256,  256,256};
    static const int TT[]={1,  1,   1,   1,   1,   1,  1,    1,  4,   1,  4,    1,  8, 16,     8, 16};
    uart_puts("\n[MVM_BENCH] Tt cin cout tiles beats chunks rawcyc\n");
    for(int k=0;k<16;k++){
        int cin=CI[k],cout=CO[k],Tt=TT[k];
        cache_wb();
        uint32_t t=tnow();
        MVMW(WT_BLOB, A_TMP, A_LOGIT, Tt, cin, cout, 0);
        t=tnow()-t;
        uart_puts(" b Tt="); pdec(Tt); uart_puts(" cin="); pdec(cin); uart_puts(" cout="); pdec(cout);
        uart_puts(" tiles="); pdec(cout/TOUT); uart_puts(" beats="); pdec((cout/TOUT)*cin);
        uart_puts(" chunks="); pdec((cin+RED_MAX-1)/RED_MAX); uart_puts(" cyc="); pdec(t); uart_puts("\n");
    }
    uart_puts("[MVM_BENCH done]\n");
}
#endif

int main(void){
    uart_puts("\n==== Qwen2.5-0.5B baremetal forward+gen ====\n");
    uart_puts("D="); pdec(D); uart_puts(" NH="); pdec(NH); uart_puts(" NKV="); pdec(NKV);
    uart_puts(" HD="); pdec(HD); uart_puts(" FFN="); pdec(FFN); uart_puts(" NBLK="); pdec(NBLK);
    uart_puts(" VOCAB="); pdec(VOCAB); uart_puts(" NGEN="); pdec(NGEN); uart_puts("\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    cache_wb();
    silu_lut_load();                    // copy the baked SiLU LUT (blob) -> 0x87000000
    uart_puts("[silu LUT ready]\n");
#ifdef HW_RMS
    rms_init();                         // pre-build per-norm [gamma|0-bias] scratch for the HW LN op
    uart_puts("[HW_RMS: gb scratch ready]\n");
#endif
#ifdef MVM_BENCH
    mvm_bench();
    uart_puts("==== Qwen done ====\n");
    DONE();
    return 0;
#endif

    int Tn = PROMPT_LEN;
    uart_puts("prompt T="); pdec(Tn); uart_puts("\n");
#ifdef KV_CACHE
    // prefill: ONE full-attention forward over the prompt (stashes each layer's K/V, yields token 0);
    //   then decode ONE token/step (Tt=1, attends cached K/V) -> O(T) instead of O(T^2).
    uart_puts("[KV_CACHE]\n");
    g_kv_prefill=1;
    uint32_t _t0=tnow();
    int nid = forward_next(ids,Tn);
    uint32_t _tp=tnow()-_t0;
    g_kv_prefill=0;
    uart_puts("gen id="); pdec(nid); uart_puts("  prefill="); pms(_tp); uart_puts("\n");
    if(nid!=EOS_ID && Tn<TMAX){
        ids[Tn]=nid; Tn++;
        for(int g=1; g<NGEN && Tn<TMAX; g++){
            uint32_t _td=tnow();
            nid = forward_decode(ids[Tn-1], Tn-1);       // decode last token at absolute pos Tn-1
            _td=tnow()-_td;
            uart_puts("gen id="); pdec(nid); uart_puts("  decode="); pms(_td); uart_puts("\n");
            if(nid==EOS_ID){ uart_puts("[eos]\n"); break; }
            ids[Tn]=nid; Tn++;
        }
    } else uart_puts("[eos]\n");
#else
    for(int g=0; g<NGEN; g++){
        int nid = forward_next(ids,Tn);
        uart_puts("gen id="); pdec(nid); uart_puts("\n");
        if(nid==EOS_ID){ uart_puts("[eos]\n"); break; }
        if(Tn<TMAX){ ids[Tn]=nid; Tn++; } else break;
    }
#endif
    uart_puts("==== Qwen done ====\n");
    DONE();
    return 0;
}
