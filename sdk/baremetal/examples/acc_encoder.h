// acc_encoder.h -- encoder-family support header: composed helpers (mvm_f2w/attention/arrange_kT/...)
//   Include AFTER bm.h + <model>_layout.h. Contains: CSR macros, f2h/h2f, feat_get/put, cache_wb,
//   + macros/glue; the ATOMIC matrix/elem operator drivers come from the GENERATED acc_ops_matrix.h.

#ifndef ACC_ENCODER_H
#define ACC_ENCODER_H
#include "acc_addr_map.h"   // GUI-sourced CSR base + per-op windows (ACC_WIN_*/ACC_WIN_SPAN)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
typedef unsigned short u16;
#ifdef TOUT16
#define TOUT 16
#else
#define TOUT 8
#endif
#define PIX  (TOUT*2)           // TOUT*2 bytes per pixel slot (Tout8=16, Tout16=32)
#define T    NTOK               // 197 tokens, full forward (no autoregression)

// ---- accelerator CSR: GEMM_WR / SOFTMAX_WR / LN_WR / ELEM_WR ... (acc_csr.h + generated <op>_csr.h) ----
// B4 CSR: done is cleared only by the next start, so the drivers start and poll done directly
//   (no "wait for done to clear" step, no register read-back loop).
#define TO_POLL 20000000

// ---- DRAM map: weights @WT_BLOB_BASE, activations @A_BASE (above the blob), 1MB/buffer.
//   WT_BLOB_BASE / A_BASE / A_STRIDE come from deit_layout.h (model-adaptive). ----
#define WT_BLOB  WT_BLOB_BASE
#define A_X      (A_BASE + 0u*A_STRIDE)    // token stream [T,D] (loaded with x0, updated in place)
#define A_LN     (A_BASE + 1u*A_STRIDE)    // LN output [T,D(+bias ch)]
#define A_QKV    (A_BASE + 2u*A_STRIDE)    // qkv [T,3D]
#define A_SCORE  (A_BASE + 4u*A_STRIDE)    // attention scores [T,T]
#define A_SMAX   (A_BASE + 5u*A_STRIDE)    // softmax [T,T]
#define A_ATTN   (A_BASE + 7u*A_STRIDE)    // attention concat [T,D]
// AV_V_PSDDR: without it the AV reads BOTH its weight(V) and data(A_SMAX) from
//   slave A (PL-DDR) → axi_router3 (formerly: mixed PS/PL platform, removed 2026-12-09) same-slave serialization deadlocks (weight hogs read-outstanding,
//   data starves; ILA-proven §I). Stage the per-head V slice into PS-DDR (slave C=0xC0000000+) so the
//   AV's V(C)+A_SMAX(A) hit DIFFERENT slaves → the router alternates (drain-switch) like every other
//   F2W op. Scratch above the 45.4MB weight blob. Firmware-only; no RTL change.
#define AV_VSCRATCH  0xC3000000u
#define A_FC1    (A_BASE + 8u*A_STRIDE)    // fc1 hidden [T,FFN]  (FFN=1536 -> ~591KB < 1MB)
#define A_TMP    (A_BASE + 9u*A_STRIDE)    // proj / fc2 output [T,D]
#define A_PART   (A_BASE +10u*A_STRIDE)    // reduction partial-sum scratch
#define A_HEADIN (A_BASE +11u*A_STRIDE)    // CLS gathered [1,D]
#define A_LOGIT  (A_BASE +12u*A_STRIDE)    // head logits [1,NCLS]
#define A_KT     (A_BASE +13u*A_STRIDE)    // per-head K^T arranged as F2W weight [HD,T]
#define A_PATCH  (A_BASE +14u*A_STRIDE)    // patchified image [196, 3*16*16] (HW patch-embed input)
#define A_QSCALE (A_BASE +15u*A_STRIDE)    // const [T,HD] = 1/sqrt(HD)

#ifndef RED_MAX
#define RED_MAX 256             // reduction chunk size: 256 safe on Tout8; 384 corrupts early
#endif                          // tokens (partial weight-cache load before the token stream finishes)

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
#ifdef CACHE_STUB
static inline void cache_wb(void){ __asm__ volatile("fence" ::: "memory"); }   // diagnostic: skip cache flush
#else
static inline void cache_wb(void){ __asm__ volatile("csrw 0x3a0, zero; fence" ::: "memory"); }
#endif

// ---- tile gap: after an accelerator op signals done, emit a NUL byte and wait for the UART to
//   drain (~10us). This gives the op's write-back DMA/AXI transaction time to fully commit to DDR
//   before the next op starts, avoiding marginal DMA-settling hangs (same tile gap as acc_tinystories.c).
//   NUL is invisible on the console. Disable with -DNO_SETTLE. ----
#ifdef NO_SETTLE
static inline void settle(void){}
#else
static inline void settle(void){ uart_putc('\0'); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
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

// ---- PROF (-DPROF): DeiT/ViT forward time split — accelerator ops vs CPU glue ----
#ifndef CYC_PER_MS
#define CYC_PER_MS 25000u          // CNN bit @ 25MHz -> 25000 cyc/ms (override with -DCYC_PER_MS)
#endif
static inline uint32_t prof_now(void){ uint32_t c; __asm__ volatile("csrr %0, 0xc00":"=r"(c)); return c; }
static void pms(uint32_t cyc){ pdec((int)(cyc/CYC_PER_MS)); uart_puts("ms"); }
#ifdef PROF
static uint32_t p_mvm,p_elem,p_sm,p_ln,p_gelu,p_attn,p_argmax;
static uint32_t p_resid,p_bias,p_pos,p_ktrans;   // CPU-glue breakdown
#define PB(v) uint32_t v=prof_now()
#define PE(a,v) a+=prof_now()-v
#else
#define PB(v)
#define PE(a,v)
#endif

// ================= drivers =================
// single F2W tile: out[T,cb] = in[T,cin] @ W[cin,cb], optional HW GELU (bit24). cb<=TOUT? no,
//   cb up to TOUT per output group; caller tiles cout. bias folded in weights (input ch cin-1 = 1).
static uint32_t f2u(float f); static uint32_t real_to_FP20(uint32_t i);
#include "acc_ops_matrix.h"  // generated operator library
#ifdef MULTITILE
// aggregate multi-tile MVM: ONE accelerator op computes `ntile` TOUT-wide output groups (shared
//   input surface via IN_SURFACE_STRIDE=0, per-tile weight+output advance). Same driver as acc_gpt2.c. Cuts
//   mvm_f2w's per-tile dispatch from ~13000 ops/forward to ~50 so the accelerator isn't starved by CPU
//   op-setup between tiles. Caller ensures cout%TOUT==0 (every dispatched tile is exactly TOUT wide).
#define HW_HEAD_MAX 255            // max TOUT-groups per op (head_cfg is an 8-bit field)
#endif
// hardware element-wise add: out[t,c] = a[t,c] + b[t,c] (FP16, feat layout, cb<=TOUT channels).
//   in-place safe (out==a). All DMA/DRAM -> no CPU read of partial sums.
// CPU GELU (hardware 2nd-order poly, == gemm_gelu.v / vit_golden hw_gelu). Used for fc1 when the
//   reduction is split (>RED_MAX): the HW gelu-en bit can't span reduction chunks, so we drop it
//   per chunk and apply GELU once on the accumulated sum here. cb<=TOUT channels, feat layout.
#ifdef GELU_LUT
// FP16->FP16 GELU lookup table (128KB @0x87000000, above the 16 activation buffers). Built once at
//   startup with the SAME 2nd-order poly as the soft-float path below, so cpu_gelu becomes a single
//   table load -- no soft-float on the FPU-less rv32ima (soft-float costs ~100s over 197*1536*12 elems for
//   DeiT). Bit-identical to the float version (same poly). Same scheme as acc_gpt2.c's GELU_LUT.
#define GELU_LUT_ADDR   ((volatile u16*)0x87000000u)
#define QSCALE_LUT_ADDR ((volatile u16*)0x87020000u)   // +128KB: Q scale (1/sqrt(HD)) LUT for copy_q
static void gelu_lut_init(void){
    for(unsigned i=0;i<65536;i++){
        float x=h2f((u16)i);
        float z=x*0.70710678f, az=z<0?-z:z, sgn=z<0?-1.0f:1.0f;
        if(az>1.769f) az=1.769f;
        float u=az-1.769f, L=sgn*(-0.2888f*u*u+1.0f), g=0.5f*(1.0f+L);
        GELU_LUT_ADDR[i]=f2h(x*g);
        QSCALE_LUT_ADDR[i]=f2h(x*SCALE_F);   // bit-exact to copy_q's f2h(h2f(v)*SCALE_F)
    }
    cache_wb();
}
#endif
static void cpu_gelu(uint32_t base,int Tt,int cb){
#ifdef GELU_LUT
    for(int t=0;t<Tt;t++)for(int c=0;c<cb;c++)
        feat_put(base,Tt,t,c, GELU_LUT_ADDR[feat_get(base,Tt,t,c)]);   // pure table load, no soft-float
#else
    for(int t=0;t<Tt;t++)for(int c=0;c<cb;c++){
        float x=h2f(feat_get(base,Tt,t,c));
        float z=x*0.70710678f, az=z<0?-z:z, sgn=z<0?-1.0f:1.0f;
        if(az>1.769f) az=1.769f;
        float u=az-1.769f, L=sgn*(-0.2888f*u*u+1.0f), g=0.5f*(1.0f+L);
        feat_put(base,Tt,t,c, f2h(x*g));
    }
#endif
}
// standalone HW GELU: out[t,c] = gelu(a[t,c]), elem mode 3 on the DeiT-gelu bit (ELEM_GELU RTL).
//   Applies to the FULL FC1 sum after reduction-split -> bit-exact HW gelu, no >320 single-chunk,
//   no CPU per-element pass. B path unused (fed a to keep the DMA address valid).
static int hw_elem_gelu(uint32_t a,int Tt,int cb){
    int cin_dt=(cb+TOUT-1)/TOUT;
    // mode 3 = gelu(A)
    ELEM_WR(A_BASE, a);                // a_base[31:0]:A 的首地址;A、B、输出都排成 [⌈n/16⌉ 组][rows 行][t 个 token][16 路] FP16
    ELEM_WR(IN_GSTRIDE, PIX*Tt);       // in_gstride[31:0]:A、B 相邻通道组的字节距离(紧排时 = rows × t × 32)
    ELEM_WR(IN_RSTRIDE, PIX*Tt);       // in_rstride[31:0]:A、B 相邻两行的字节距离(紧排时 = t × 32;rows = 1 时不用)
    ELEM_WR(OUT_BASE, a);              // out_base[31:0]:输出首地址
    ELEM_WR(OUT_GSTRIDE, PIX*Tt);      // out_gstride[31:0]:输出相邻通道组的字节距离
    ELEM_WR(OUT_RSTRIDE, PIX*Tt);      // out_rstride[31:0]:输出相邻两行的字节距离;out = a (in place)
    ELEM_WR(N, cb);                    // n[19:0]:通道数(元素个数,20 位:最多 1,048,560 个 = 65535 组;Qwen 的 lm_head 一次 151,936 个);组数 ⌈n/16⌉ 由硬件算
    ELEM_WR(ROWS, 1);                  // rows[15:0]:行数(transformer 里一律 1)
    ELEM_WR(T, Tt);                    // t[15:0]:每行的 token 数
    ELEM_WR(B_BASE, a);                // b_base[31:0]:B 的首地址(和 A 同一套步长);B = a (unused for gelu)
    ELEM_START(ELEM_SUBFUNC_ACT_MUL);
    PB(_e); int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=ELEM_DONE(); PE(p_elem,_e);
    settle();
    return to>0?0:1;
}
// full F2W MVM: out[T,cout] = in[T,cin] @ W[cin,cout], cout tiled by TOUT, reduction chunked >RED_MAX.
//   cin = reduction INCLUDING folded-bias row; cin_pad = blob's padded reduction stride.
static int mvm_f2w(uint32_t wt,uint32_t in,uint32_t out,int Tt,int cin,int cout,int gelu){
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT, rc=0;
#ifdef MULTITILE
    // aggregate dispatch: all cout groups per op (segmented by HW_HEAD_MAX) instead of one op/tile.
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
            // reduction split: per chunk dispatch ALL cout groups (first->out, later->A_PART),
            //   then ONE full-width hw_elem_add; GELU once after all chunks (can't span chunks).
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
                if(!first) rc|=hw_elem_add(out,A_PART,out,Tt,cout);
                first=0;
            }
            if(gelu){
#ifdef HW_ELEM_GELU
                cache_wb(); rc|=hw_elem_gelu(out,Tt,cout); cache_wb();  // HW gelu on full FC1 sum
#else
                cache_wb(); cpu_gelu(out,Tt,cout); cache_wb();
#endif
            }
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
            if(gelu){ cache_wb(); cpu_gelu(out_b,Tt,cb); cache_wb(); }  // HW gelu-en can't span chunks
        }
    }
    return rc;
}
// (QK^T uses mvm_f2w with K arranged as an F2W weight -- see attention(). TRP is avoided for
//  ViT because HD=64 makes the whole K weight T*HD exceed the 8KB weight cache.)
// LayerNorm: out[T,C] normalized, gamma/bias from wt (seg0=gamma, seg1=bias, contiguous).
static uint32_t f2u(float f){ union{float f;uint32_t u;}t; t.f=f; return t.u; }
static uint32_t real_to_FP20(uint32_t i){
    uint32_t s=(i>>31)&1,e=(i>>23)&0xff,fr=i&0x7fffff,oe,om,C,r,m0,m1;
    if(e<84){s=0;oe=0;om=0;}
    else if(e>=159){oe=0x3e;om=0x1fff;}
    else{ if(e>=97){oe=e-96; C=(fr>>9)&1; om=((C?fr+0x400:fr)>>10)&0x1fff;}
          else{oe=0; r=97-e; m0=(1u<<23)|fr; C=(m0>>(9+r))&1; m1=C?(m0>>r)+0x400:(m0>>r); om=(m1>>10)&0x1fff;} }
    return ((s&1)<<19)|((oe&0x3f)<<13)|(om&0x1fff);
}
// Softmax: per-row over C columns. need_mask=0 -> full (ViT bidirectional).

// ---- TRP_BARRIER: hardware serialize a preceding F2W op against a following TRP op. ----
//   The R3 cross-op serialize gate (MATRIX_TOP.v:225 `othr_sC`) gates
//   an sCONV start only against LN/Softmax/CHpool working — it deliberately does NOT gate FWtrans
//   (F2W) against Trans (TRP), because it treats them as "two phases of one op". But in DeiT
//   attention, AV is an F2W op (0x01=FWtrans) and the next head's QK is a TRP op (0x02=Trans):
//   two SEPARATE ops. So QK's Trans_start can fire while the AV's FWtrans_working is still 1 (its
//   weight-DMA tail not yet drained) -> {FWtrans,Trans}=2'b11 -> gemm_ctrl_top.v:181 MUX default
//   -> tp_CHin=tp_CHout=0 -> engine deadlock (the wedge seen on ILA). acc_tinystories.c does not
//   hit it because its AV->QK has heavy CPU glue (merge+copy) that always drains FWtrans first;
//   DeiT's OFFLOAD path has no such gap, and a blind settle() only RACES the drain (the wedge point
//   wanders h0/h2/h3). So: issue a tiny Softmax (a DISTINCT op-type) as a HARD
//   barrier. The gate serializes it BOTH ways: othr_SM includes sCONV working (Softmax_start waits
//   FWtrans_working==0), and othr_sC includes Softmax_working (the QK Trans_start then waits
//   Softmax_working==0). By transitivity FWtrans_working is guaranteed 0 before Trans_start -> no
//   2'b11 ever, enforced by real hardware working-signals, not a timing guess. Firmware-only, RTL
//   untouched; the delivered F2W-only path never calls this. A_LN holds valid FP16 (LN1 out, not
//   touched during attention) so the throwaway 1xTOUT softmax can't hit NaN/Inf or hang.
#ifdef TRP_BARRIER
static void trp_barrier(void){ (void)hw_softmax(A_LN, A_PART, 1, TOUT, 0); }
#else
static inline void trp_barrier(void){}
#endif

// ================= CPU glue =================
static void set_bias_ch(uint32_t base,int Tt,int cin_orig){
#ifdef BIAS_HOIST
    // opt-A: the const-1.0 "bias-as-weight" column is identical every call and is never
    //   clobbered by run_ln/attention/mvm (they write only [0..cin-1]); write it ONCE per (base) buffer
    //   and skip repeats. Cuts ~50 uncached-DDR-store passes (bias ~36ms real) down to ~5. The cache_wb
    //   at each call site still flushes run_ln's fresh output, so accelerator coherency is unchanged.
    static uint32_t _bh_seen[8]; static int _bh_n=0;
    for(int _k=0;_k<_bh_n;_k++) if(_bh_seen[_k]==base) return;
    if(_bh_n<8) _bh_seen[_bh_n++]=base;
#endif
    PB(_b);
    int pad=((cin_orig+1+TOUT-1)/TOUT)*TOUT;          // pad reduction to TOUT multiple
    for(int t=0;t<Tt;t++){
        feat_put(base,Tt,t,cin_orig, f2h(1.0f));       // bias multiplier = 1.0
        for(int c=cin_orig+1;c<pad;c++) feat_put(base,Tt,t,c, 0);
    }
    PE(p_bias,_b);
}
static void residual_add(uint32_t x,uint32_t y,int Tt,int C){  // x += y
    PB(_r);
    for(int t=0;t<Tt;t++)for(int c=0;c<C;c++)
        feat_put(x,Tt,t,c, f2h(h2f(feat_get(x,Tt,t,c))+h2f(feat_get(y,Tt,t,c))));
    PE(p_resid,_r);
}
//   1/sqrt(HD)=2^-3 在 FP16 上是**无舍入的指数移位** ——
//     纯整数操作,与 f2h(h2f(h)*SCALE_F) 逐位一致;次正规/0/inf/nan 回落到同一段软浮点。
//     与 acc_gpt2.c / acc_gpt2_ops.h 里的同名函数逐字一致。
static inline u16 scale_eighth(u16 h){
    unsigned E=(h>>10)&0x1Fu;
    if(E>=4u && E<=30u) return (u16)((h & 0x83FFu) | ((E-3u)<<10));
    return f2h(h2f(h)*SCALE_F);
}
#ifdef TRP_QKT
#ifndef TRP_TILE
#ifndef TRP_TILE
#define TRP_TILE 64            // key-tile size; TRP_TILE*ceil(HD/TOUT) must fit the weight BRAM
#endif                          //   (LOG2BITS=17 -> 128 keys max; LOG2BITS=18 -> 256 -> one-op T=197)
#endif                         //   (verified bit-exact: 64 keys @ HD=64 on r3.bit, acc_mvmtrp_verify16.c)
// QK^T fully in HW via TILED TRP -- config verified bit-exact by acc_mvmtrp_verify16.c on r3.bit.
//   S[T,T] = Q[T,HD] @ K^T * (1/sqrt(HD)).  K/Q are RAW head feat slices [ch-group][token][TOUT]
//   (= A_QKV layout, byte formula identical to the verify's feat/wt layout).  The whole K^T for
//   T=197 (197*ceil(HD/16)=788 rows) overflows the weight BRAM -> hang/zeros; so tile the KEY dim
//   (Weight_Win) into <=TRP_TILE chunks.  Per tile only WT_BASE(K+=t0*PIX), OUT_BASE(S+=key-group),
//   OUT_SURFACE_STRIDE(=ts groups), WEIGHT_WIN(=ts) change; WT_HEAD_STRIDE/WT_LINE_STRIDE keep the FULL-T feat stride.  SCALE applies
//   1/sqrt(HD) in HW -> Q/K need NO CPU scaling (no arrange_kT / copy_q_scaled).
static int mvm_trp(uint32_t k_base,uint32_t q_base,uint32_t out_base,int Tt,int hd){
    int cin_dt=(hd+TOUT-1)/TOUT;
    int rc=0;
    PB(_m);
    for(int t0=0;t0<Tt;t0+=TRP_TILE){
        int ts=(Tt-t0<TRP_TILE)?(Tt-t0):TRP_TILE;
#ifdef TRP_TILE_ALIGN
        // Round this tile's key count UP to a TOUT multiple (last tile 5->16). An odd-length weight
        //   DMA (ts=5) is the suspected shared-read-fabric straggler that hangs the first F2W after
        //   the TRP. The extra key reads (197..207) stay inside the QKV buffer (harmless); the extra
        //   score columns (>=T) are overwritten with -inf by prefill_pad and never read by softmax.
        ts=((ts+TOUT-1)/TOUT)*TOUT;
#endif
        int ts_dt=(ts+TOUT-1)/TOUT;
        uint32_t k_tile=k_base   + (unsigned)t0*PIX;                 // feat token offset (full-T stride kept)
        uint32_t s_tile=out_base + (unsigned)(t0/TOUT)*Tt*PIX;       // S key-group offset (t0 TOUT-aligned)
        GEMM_WR(WT_BASE, k_tile);             // wt_base[31:0]:W(或 B)的首地址
        GEMM_WR(ACT_BASE, q_base);            // act_base[31:0]:A 的首地址;A 排成 [批][⌈k/16⌉ 组][m 行][16 路] FP16
        GEMM_WR(ACT_HSTRIDE, PIX*Tt*cin_dt);  // act_hstride[31:0]:A 相邻 head 的字节距离;0 = 各批共用同一份 A(激活复用)
        GEMM_WR(ACT_GSTRIDE, PIX*Tt);         // act_gstride[31:0]:A 相邻通道组(16 路)的字节距离(紧排时 = m × 32)
        GEMM_WR(OUT_BASE, s_tile);            // out_base[31:0]:C 的首地址;C 排成 [⌈n/16⌉ 组][批][m 行][16 路];两个步长都给,排法由软件定
        GEMM_WR(OUT_HSTRIDE, PIX*Tt*ts_dt);   // out_hstride[31:0]:C 相邻 head 的字节距离
        GEMM_WR(OUT_GSTRIDE, PIX*Tt);         // out_gstride[31:0]:C 相邻输出组的字节距离
        GEMM_WR(WT_HSTRIDE, PIX*Tt*cin_dt);   // wt_hstride[31:0]:W 相邻 head(批)的字节距离
        GEMM_WR(WT_GSTRIDE, PIX*Tt);          // wt_gstride[31:0]:W 相邻 16 路组的字节距离:aw 时组沿输出(n)方向,abt 时组沿归约(k)方向;WT_CHIN=Tt (full-T), WT_CHOUT=HD
        GEMM_WR(K, hd);                       // k[15:0]:归约长度(元素个数);k = 归约长度 = head 维 HD
        GEMM_WR(N, ts);                       // n[15:0]:输出个数(元素个数);n = 这一块的 key 数
        GEMM_WR(M, Tt);                       // m[15:0]:每个 A head 的行数(token 数);m = query 行数
        GEMM_WR(SCALE, 0x38000);              // out_scale[19:0]:输出乘的系数(FP20;注意力里是 1/sqrt(d),别处写 1.0 = 0x3E000);FP20 rsqrt = 1/sqrt(HD=64) = 0.125
        GEMM_WR(HEADS, 1);                    // heads[7:0] B 的 head 数(= 批数),不能为 0;act_per_wt_minus1[23:16] 每个 B head 对应的 A head 数 - 1(GQA)
        GEMM_WR(POST, 0);                     // gelu_en[0] 1 = 输出过 GELU;bias_en[1] 1 = 加偏置(addr.bias_base)
        GEMM_WR(BIAS_BASE, 0);                // bias_base[31:0]:偏置首地址(mode.post.bias_en = 1 时用):n 个 FP16 紧排,第 j 个输出组读第 j 拍(16 个)
        GEMM_START(GEMM_SUBFUNC_ABT);         // TRP start
        int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=GEMM_DONE();
        settle();
        if(to<=0) rc=1;
#ifdef TRP_ONETILE
        break;   // ISOLATION (numerically wrong): run only the FIRST TRP tile. If the AV
                 //   then works (av=0), the multi-TILE sequence breaks the fabric; if av=1, one TRP op does.
#endif
    }
    PE(p_mvm,_m);
    return rc;
}
#endif
// arrange head hh's K into an F2W weight W[chin=d][chout=tk] = K[tk][d]  (K^T), for QK^T via mvm_f2w.
//   F2W weight layout mem[(chout/8)*cin_pad + chin], cin_pad = ceil(HD/8)*8 = HD.
//   The attention scale 1/sqrt(HD) is always folded into K here, so Q is read in place from QKV and the
//   AV result is written straight into O's channel view (no copy_q_scaled / merge_head; as acc_deit.c
//   with -DOFFLOAD_QCOPY, which is how the delivered DeiT firmware is built).
static void arrange_kT(uint32_t dst,uint32_t qkv,int Tt,int c0){
#ifdef ATTN_STUB
    return;   // diagnostic
#endif
    PB(_k);
    int cin_pad=((HD+TOUT-1)/TOUT)*TOUT;
#ifdef KTOPT
    // cached transpose: non-volatile reads/writes → dcache line-amortizes the DDR
    //   round-trip latency (volatile 逐元素往返要 826ms,占 75%). SAFE: attention already brackets
    //   arrange_kT with cache_wb (full flush+inval, CSR 0x3a0) before(每 head 首) & after → cached
    //   K reads fresh + cached dst writes flush to DDR for the HW mvm_f2w. LUT 保持 volatile(散乱).
    for(int tk=0;tk<Tt;tk++)for(int d=0;d<HD;d++){
        int c=D+c0+d;
        u16 v=*(u16*)(qkv+((unsigned)(c/TOUT)*Tt+tk)*PIX+(c%TOUT)*2);   // cached read
#ifdef GELU_LUT
#if defined(KTINLINE) && (HD==64)
        // inline scale by 1/sqrt(HD=64)=0.125=2^-3: pure FP16 exponent shift (bit-exact for
        //   normals with exp>=4; underflow/subnormal/inf fall back to the LUT). Avoids the volatile
        //   QSCALE_LUT DDR round-trip (1 of the 3 per element) — reads/writes are cached above.
        { u16 e=(u16)((v>>10)&0x1f);
          v = (e>=4 && e!=0x1f) ? (u16)((v&0x8000)|((e-3)<<10)|(v&0x3ff)) : QSCALE_LUT_ADDR[v]; }
#else
        v=QSCALE_LUT_ADDR[v];                                           // scale (LUT, bit-exact)
#endif
#else
        v=scale_eighth(v);                                              // scale (exponent shift, bit-exact)
#endif
        *(u16*)(dst+((unsigned)(tk/TOUT)*cin_pad+d)*PIX+(tk%TOUT)*2)=v; // cached write
    }
#else
    for(int tk=0;tk<Tt;tk++)for(int d=0;d<HD;d++)
        *(volatile u16*)(dst+((unsigned)(tk/TOUT)*cin_pad+d)*PIX+(tk%TOUT)*2)
#ifdef GELU_LUT
            = QSCALE_LUT_ADDR[feat_get(qkv,Tt,tk,D+c0+d)];  // fold 1/sqrt(HD) scale into K (bit-exact LUT)
#else
            = scale_eighth(feat_get(qkv,Tt,tk,D+c0+d));     // fold 1/sqrt(HD) scale into K (exponent shift, bit-exact)
#endif
#endif
    PE(p_ktrans,_k);
}
static void prefill_pad(uint32_t base,int Tt,int C){  // columns [C, pad) = -65504 for softmax
#if !defined(TRP_ALIGN_ALL) && !defined(FORCE_PAD)
    // the delivered path runs hw_softmax over exactly C (=Tt) columns and AV over
    //   av_cin=Tt (no TOUT alignment) -> the pad columns [C, pad) are NEVER read. Padding them is
    //   ~156K uncached DDR stores/forward of pure dead work (the untimed "other" hotspot; with
    //   CACHE_STUB the cache flushes themselves measure only ~3ms). Only
    //   TRP_ALIGN_ALL (aligned softmax width 208) or FORCE_PAD reads the pad. golden258 is the check.
    (void)base; (void)Tt; (void)C; return;
#else
    int pad=((C+TOUT-1)/TOUT)*TOUT;
    for(int t=0;t<Tt;t++)for(int c=C;c<pad;c++) feat_put(base,Tt,t,c, 0xfbff);
#endif
}

#ifdef DEIT_DIAG
static void dump(const char*tag,uint32_t base,int Tt){
    cache_wb();
    int toks[3]={0,1,196};
    for(int i=0;i<3;i++){ int t=toks[i]; if(t>=Tt) continue;
        uart_puts(tag); uart_puts(" t"); pdec(t); uart_puts(":");
        for(int c=0;c<8;c++){ uart_putc(' '); pdec((int)(h2f(feat_get(base,Tt,t,c))*1000.0f)); }
        uart_puts("\n");
    }
}
static void dumpc(const char*tag,uint32_t base,int Tt,int t,int c0){
    cache_wb();
    uart_puts(tag); uart_puts(" t"); pdec(t); uart_puts(" c"); pdec(c0); uart_puts(":");
    for(int c=c0;c<c0+8;c++){ uart_putc(' '); pdec((int)(h2f(feat_get(base,Tt,t,c))*1000.0f)); }
    uart_puts("\n");
}
#else
#define dump(a,b,c)
#define dumpc(a,b,c,d,e)
#endif

// ================= attention (per head) =================
#ifdef TRACE
#define TR(s) uart_puts(s)
#define TRR(s,r) do{ uart_puts(s); pdec(r); uart_putc(' '); }while(0)
#else
#define TR(s)
#define TRR(s,r) do{ (void)(r); }while(0)
#endif
#endif // ACC_ENCODER_H
