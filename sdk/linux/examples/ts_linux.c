//-----------------------------------------------------------------
// ts_linux.c —— TinyStories-8M LLM 推理【Linux 用户态版】(KV cache O(n) decode)
//
// 移植裸机 acc_tinystories.c 的优化路径:全硬件路径(MVM/LN/softmax/GELU/elem 残差+累加)
//   + KV cache O(n) decode(Q_ROW1 真 1 行 QK / hw_softmax_1xn / avrow 行直读 / K/V 加速器直写 cache)
//   + 逐行 prefill(不走全序列方阵,支持任意长 prompt)+ EOS(50256)自动停
//   + RED_MAX=512(须配 bit 的 s_WT_BUF_LOG2BITS=17)+ 无 tile 间隔
//   + WO/FF2 bias 已折进权重(必须配 _bf 权重 blob:pack_ts_blob.py 产 ts_weights_t16_bf.bin)。
// (对齐裸机 -DKV_CACHE -DKV_CACHE_DIRECT -DQ_ROW1 -DPREFILL_ROWWISE -DRED_MAX=512 -DTILE_GAP_OFF)
//
// 与裸机版的三点结构差异:
//   1) CSR 走 /dev/aivado_operator 驱动(acc_operator.h;窗口 elem=2/matrix=3,CSB 字索引)。
//   2) 内存两段,CPU 访问统一 p2v() 翻译,驱动函数仍传【物理地址】(CSR 编程与裸机一字不差):
//        激活/scratch → 驱动 DMA pool(0x84000000,4MB,非缓存 mmap)
//        权重 blob    → WT_PHYS=0x84400000(pool 之后,Linux 64MB 之外),/dev/mem mmap
//      权重用 UART loader 在【启动 Linux 前】预载(与裸机同流程,Linux 不碰该区,常驻)。
//   3) 不调 dcache_flush/invalidate(非缓存映射,CPU/加速器天然一致)。
//
// 用法(Linux shell,UART 控制台):
//   ts_linux "Once upon a time, there was a"  40     # prompt + 生成词数
//   ts_linux                                          # 交互循环,每行一个 prompt
// prompt 分词:贪心最长匹配权重包 vocab_txt(GPT-2 词表文本),简单英文足够准。
// KV cache O(n)版:prompt+生成 ≤ 496(MAX_TOKEN=512,decode 末 Lp≤RED_MAX-TOUT);逐行prefill支持任意长prompt。
//-----------------------------------------------------------------
#include "../acc_operator.h"
#include <string.h>
#include <stdint.h>
#include <sys/time.h>

typedef uint16_t u16;

// ===================== 模型/硬件常量(Tout16 档) =====================
#define D      256
#define NL     8
#define NH     16
#define HD     16
#define FFN    1024
#define VOCAB  50257
#define TOUT   16
#define PIX    (TOUT*2)
// KV cache 版:RED_MAX 提到 512(须配 bit 的 s_WT_BUF_LOG2BITS=17 → 512 行缓存);
//   Lp≤496 全放得进权重缓存,decode/prefill 单行通路不分块。
#define RED_MAX 512
#define MAX_TOKEN 512u          // KV cache 固定步长容量(prompt+gen ≤ 512)
#define TO_POLL 20000000

// 权重布局(与 pack_ts_blob.py 生成的双档 ts_layout.h 同源;-DTOUT=16 选 t16/_bf 档)
// -DVOCAB_PRUNE:裁词表版(lm_head 只留 K 个实际用到的词,权重 25.7MB→2.3MB,lmv 大头砍掉)。
//   配 ts_weights_prune.bin(prune_vocab_pack.py splice 自 _bf blob)。argmax 得紧凑下标→kept_ids 映真 id。
//   embed 仍用全 wte(任意输入 token 可查),只输出被限制在保留集内(故事不变,删的是永不输出的词)。
#ifdef VOCAB_PRUNE
#include "ts_layout_prune_t16.h"
#else
#include "ts_layout_t16.h"
#endif

// ===================== 物理内存规划 =====================
// 权重:pool(0x84000000+4MB)之后,Linux(64MB)之外。loader 预载,Linux 重启不丢。
#define WT_PHYS   0x84400000u
#define WT_SIZE   0x04200000u   // 66MB 窗口(blob 65.3MB)
// KV cache:权重 blob 之后(0x88600000),4MB。CPU 不碰它(加速器直写+直读),故不需 p2v 映射,
//   只需物理地址不撞权重区。仅板级可用(tb 仿真 DRAM 72MB 装不下,超出到 0x88A00000)。
#define KV_BASE     0x88600000u
#define KV_GRP      (D/TOUT)                            // =16 通道组
#define KV_LAYER_SZ (2u*(unsigned)KV_GRP*MAX_TOKEN*PIX) // 一层 K+V=512KB
#define KCACHE(l)   (KV_BASE + (unsigned)(l)*KV_LAYER_SZ)
#define VCACHE(l)   (KCACHE(l) + (unsigned)KV_GRP*MAX_TOKEN*PIX)
// 激活/scratch:全部在驱动 4MB DMA pool 内(物理 = yacc_dma_phys + 偏移)
#define A_ACT0   (P_(0x000000))
#define A_OUT    (P_(0x010000))
#define A_ACT1   (P_(0x020000))
#define B_LN     (P_(0x030000))
#define B_Q      (P_(0x040000))
#define B_K      (P_(0x050000))
#define B_V      (P_(0x060000))
#define B_OA     (P_(0x070000))
#define B_OP     (P_(0x080000))
#define B_X1     (P_(0x090000))
#define B_H      (P_(0x0A0000))  // [T,FFN+1]:65组×64×32=133KB,占到 0x0D0000
#define B_H2     (P_(0x0D0000))
#define A_TMP2   (P_(0x0E0000))
#define A_TMP3   (P_(0x0F0000))
#define A_TMP4   (P_(0x100000))
#define A_SMAX   (P_(0x110000))
#define A_PART   (P_(0x120000))
#define A_IDENT  (P_(0x130000))
#define A_GELU_OUT (P_(0x140000))
#define LM_IN    (P_(0x150000))
#define LM_OUT   (P_(0x160000))  // V logits:3142组×32=100KB,占到 0x180000
static uint32_t pool_phys;
#define P_(off)  (pool_phys + (off))
#define WB(off)  (WT_PHYS + (off))

// ===================== 物理→虚拟翻译(CPU 访问唯一入口) =====================
static volatile uint8_t *wt_virt;
static inline volatile void* p2v(uint32_t phys){
    if(phys >= WT_PHYS && phys < WT_PHYS + WT_SIZE)  return (volatile void*)(wt_virt + (phys - WT_PHYS));
    return (volatile void*)(yacc_dma + (phys - pool_phys));   // 其余默认 pool
}

// ===================== CSR(窗口化,CSB 字索引;与裸机字节地址等价) =====================

// ===================== FP16 helpers(与裸机 bit 一致) =====================
static inline u16 f2h(float f){
    union{float f;unsigned u;}c; c.f=f; unsigned x=c.u; unsigned s=(x>>16)&0x8000;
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
    union{unsigned u;float f;}c; c.u=x; return c.f;
}

// ===================== feature 布局访问(经 p2v) =====================
static inline void feat_put(uint32_t base,int T,int t,int ch,u16 v){
    *(volatile u16*)((volatile uint8_t*)p2v(base)+((unsigned)(ch/TOUT)*T+t)*PIX+(ch%TOUT)*2)=v;
}
static inline u16 feat_get(uint32_t base,int T,int t,int ch){
    return *(volatile u16*)((volatile uint8_t*)p2v(base)+((unsigned)(ch/TOUT)*T+t)*PIX+(ch%TOUT)*2);
}
static inline void wt_put_f2w(uint32_t base,int cin,int ci,int co,u16 v){
    *(volatile u16*)((volatile uint8_t*)p2v(base)+((unsigned)(co/TOUT)*cin+ci)*PIX+(co%TOUT)*2)=v;
}

// ===================== elem 硬件逐元素加(in-place 安全,残差/累加共用) =====================
static void hw_elem_add(uint32_t a,uint32_t b,uint32_t out,int T,int cb){
    // 0=add
    ELEM_WR(A_BASE, a);  ELEM_WR(IN_GSTRIDE, PIX*T); ELEM_WR(IN_RSTRIDE, PIX*T);
    ELEM_WR(OUT_BASE, out);ELEM_WR(OUT_GSTRIDE, PIX*T); ELEM_WR(OUT_RSTRIDE, PIX*T);
    ELEM_WR(N, cb);
    ELEM_WR(ROWS, 1); ELEM_WR(T, T);
    ELEM_WR(B_BASE, b);
    ELEM_START(ELEM_SUBFUNC_ADD);
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1 && --to>0) rd=ELEM_DONE();
}
static void residual(uint32_t out,uint32_t a,uint32_t b,int T){ hw_elem_add(a,b,out,T,D); }

// ===================== 单 tile MVM(F2W;无 tile 间隔:部分和由 elem 硬件累加,CPU 不在 tile 间读回,无 done 早报竞态) =====================
static int mvm_f2w_tile(uint32_t wt_addr,uint32_t in_addr,uint32_t out_addr,
                        int T,int cin,int cout,int gelu){
    int cin_dt=(cin+TOUT-1)/TOUT, cout_dt=(cout+TOUT-1)/TOUT;
    uint32_t head_cfg=(0u<<16)|1u;          // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    if(gelu) head_cfg |= (1u<<24);
    GEMM_WR(WT_BASE, wt_addr); GEMM_WR(ACT_BASE, in_addr);
    GEMM_WR(ACT_HSTRIDE, PIX*T*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*T);
    GEMM_WR(OUT_BASE, out_addr); GEMM_WR(OUT_HSTRIDE, PIX*T*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*T);
    GEMM_WR(WT_HSTRIDE, PIX*cin*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin);
    GEMM_WR(N, cout); GEMM_WR(K, cin); GEMM_WR(M, T);
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1 && --to>0) rd=GEMM_DONE();
    return to>0?0:1;
}

// ===================== 恒等阵 + 硬件 GELU(post-fusion) =====================
static int g_ident_built=0;
static void build_identity_weight(void){
    for(int ci=0;ci<TOUT;ci++)for(int co=0;co<TOUT;co++)
        wt_put_f2w(A_IDENT,TOUT,ci,co,(ci==co)?f2h(1.0f):0);
    g_ident_built=1;
}
static void hw_gelu_inplace(uint32_t base,int T,int cout){
    if(!g_ident_built) build_identity_weight();
    for(int co0=0; co0<cout; co0+=TOUT){
        int cb=cout-co0; if(cb>TOUT) cb=TOUT;
        uint32_t blk = base + (unsigned)(co0/TOUT)*T*PIX;
        mvm_f2w_tile(A_IDENT, blk, A_GELU_OUT, T, cb, cb, 1);
        volatile uint32_t*d=(volatile uint32_t*)p2v(blk), *s=(volatile uint32_t*)p2v(A_GELU_OUT);
        for(int w=0; w<T*PIX/4; w++) d[w]=s[w];
    }
}

// ===================== MVM(reduction 分块 + elem 硬件原地累加) =====================
static int mvm_f2w(uint32_t wt_addr,uint32_t in_addr,uint32_t out_addr,
                   int T,int cin,int cout,int gelu){
    int rc=0;
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
    if(cin <= RED_MAX){
        for(int co0=0; co0<cout; co0+=TOUT){
            int cb=cout-co0; if(cb>TOUT) cb=TOUT;
            rc |= mvm_f2w_tile(wt_addr+(unsigned)(co0/TOUT)*cin_pad*PIX, in_addr,
                               out_addr+(unsigned)(co0/TOUT)*T*PIX, T, cin, cb, gelu);
        }
        return rc;
    }
    // 超缓存:沿 cin 分块,首块直出 out_b,后续 elem 硬件原地累加(out_b += A_PART)
    for(int co0=0; co0<cout; co0+=TOUT){
        int cb=cout-co0; if(cb>TOUT) cb=TOUT;
        uint32_t out_b=out_addr+(unsigned)(co0/TOUT)*T*PIX;
        int first=1;
        for(int ci0=0; ci0<cin; ci0+=RED_MAX){
            int cbk=cin-ci0; if(cbk>RED_MAX) cbk=RED_MAX;
            uint32_t wt_b=wt_addr+((unsigned)(co0/TOUT)*cin_pad+ci0)*PIX;
            uint32_t in_b=in_addr+(unsigned)(ci0/TOUT)*T*PIX;
            if(first){ mvm_f2w_tile(wt_b,in_b,out_b,T,cbk,cb,0); first=0; }
            else { mvm_f2w_tile(wt_b,in_b,A_PART,T,cbk,cb,0);
                   hw_elem_add(out_b,A_PART,out_b,T,cb); }
        }
    }
    if(gelu) hw_gelu_inplace(out_addr,T,cout);
    return rc;
}

// ===================== FP32→FP20 / LayerNorm / Softmax / TRP(照裸机) =====================
static uint32_t real_to_FP20(unsigned X){
    unsigned s=(X>>31)&1, e=(X>>23)&0xff, f=X&0x7fffff, o_e,o_m;
    if(e<84) return (s<<19);
    if(e>=159) return (s<<19)|(0x3e<<13)|0x1fff;
    if(e>=97){ o_e=e-96; unsigned m=f>>10; if((f>>9)&1){m+=1; if(m>=0x2000){m=0;o_e++;}} o_m=m&0x1fff; }
    else { o_e=0; unsigned mant=(1u<<23)|f; unsigned r=97-e; unsigned m=mant>>(r+10); if((mant>>(r+9))&1)m+=1; o_m=m&0x1fff; }
    return (s<<19)|((o_e&0x3f)<<13)|(o_m&0x1fff);
}
static uint32_t f32_to_fp20(float x){ union{float f;unsigned u;}c; c.f=x; return real_to_FP20(c.u); }

static int hw_layernorm(uint32_t gb_addr,uint32_t in_addr,uint32_t out_addr,int T){
    int chin_dt=(D+TOUT-1)/TOUT;
    uint32_t fp20=f32_to_fp20(1.0f/(float)D);
    LN_WR(GB_BASE, gb_addr); LN_WR(IN_BASE, in_addr);
    LN_WR(IN_GSTRIDE, PIX*T*1); 
    LN_WR(OUT_BASE, out_addr); LN_WR(OUT_GSTRIDE, PIX*T*1); 
    LN_WR(N, D); LN_WR(M, T); LN_WR(M_VALID, T);
    LN_WR(INV_N, fp20); LN_WR(NORM, 0);                       // LayerNorm(rms = 0;CSR v1 写 1)
    LN_START(LN_SUBFUNC_NORM);
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=LN_DONE();
    return to>0?0:1;
}
// (注意力只有 KV cache 单行版:hw_softmax_1xn/mvm_trp_bcast/attention_decode/ts_block_decode,
//  没有全序列 O(n²) 路径。)

// ===================== 每层权重偏移表 / lm_head =====================
static const uint32_t LAYER_OFF[NL][8] = {
#define LO(l) { OFF_L##l##_LN1, OFF_L##l##_LN2, OFF_L##l##_WQ, OFF_L##l##_WK, \
                OFF_L##l##_WV, OFF_L##l##_WO, OFF_L##l##_FF1, OFF_L##l##_FF2 }
    LO(0), LO(1), LO(2), LO(3), LO(4), LO(5), LO(6), LO(7)
#undef LO
};
enum { O_LN1,O_LN2,O_WQ,O_WK,O_WV,O_WO,O_FF1,O_FF2 };

//================================================================================
// KV cache O(n) decode 路(从裸机 acc_tinystories.c 移植)
//   对应裸机 -DKV_CACHE/-DQ_ROW1/-DKV_CACHE_DIRECT/-DPREFILL_ROWWISE 那条路径,此处直接内联。
//   接口差异(相对裸机):①CPU 访问经 p2v(feat_put/get 已自带);②无 dcache(非缓存映射);
//   ③无 tile 间隔 uart 垫片(CPU 不在 tile 间读回部分和,无 done 早报竞态)。CSR 编程序列与裸机一字不差。
//   KV cache 在 KV_BASE(权重之后):加速器直写+直读,CPU 全程不碰,故 cache 地址不过 p2v。
//================================================================================

// 注:裸机版有 CPU 侧 kv_put/kv_get(把引擎算的 K/V 搬进 cache)。Linux 版走 KV_CACHE_DIRECT——
//   K/V 全由加速器直写 cache、attention_decode 直读,CPU 全程不碰 KV cache,故这两个函数不需要
//   (KV_BASE 不在 p2v 映射区,CPU 访问会翻译错,所以本文件不提供它们)。

// --- 单 token 嵌入(id=tok_id,位置=pos → 1 行 feature T=1) ---
static void embed_one(uint32_t out_base,const volatile u16*wte,const volatile u16*wpe,int tok_id,int pos){
    const volatile u16*we=wte+(unsigned)tok_id*D;
    const volatile u16*wp=wpe+(unsigned)pos*D;
    for(int c=0;c<D;c++) feat_put(out_base,1,0,c, f2h(h2f(we[c])+h2f(wp[c])));
}

// --- KV_CACHE_DIRECT:QKV 的 K/V 由加速器【直写进 cache token L 槽】(聚合派发,一次写 16 组) ---
//   out surface stride=cache 组步长 MAX_TOKEN*PIX,起始=cache_base+L*PIX。CPU 不搬、不 flush。
static int mvm_f2w_to_cache(uint32_t wt_base,uint32_t in_addr,uint32_t cache_base,int L,int cin,int cout){
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
    int ntile=(cout+TOUT-1)/TOUT;
    uint32_t head_cfg=(0u<<16)|((unsigned)ntile<<8)|(unsigned)ntile;
    GEMM_WR(WT_BASE, wt_base); GEMM_WR(ACT_BASE, in_addr);
    GEMM_WR(ACT_HSTRIDE, 0);                          // in surface=0(所有 tile 共享同一输入行 T=1)
    GEMM_WR(ACT_GSTRIDE, PIX*1);
    GEMM_WR(OUT_BASE, cache_base+(unsigned)L*PIX); // 输出基址=cache 第0组的 token L 行
    GEMM_WR(OUT_HSTRIDE, MAX_TOKEN*PIX);              // out surface stride=cache 组步长(每 tile 跳一个组槽)
    GEMM_WR(OUT_GSTRIDE, PIX*1);
    GEMM_WR(WT_HSTRIDE, PIX*cin_pad); GEMM_WR(WT_GSTRIDE, PIX*cin_pad);
    GEMM_WR(N, TOUT);                      // n = 输出个数=每 tile TOUT 通道
    GEMM_WR(K, cin);                       // k = 归约长度=reduction
    GEMM_WR(M, 1);                         // Feature_Win=T=1
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=GEMM_DONE();
    return to>0?0:1;
}

// --- 1 行×n softmax(无掩码=KV_cache_mode) ---
static int hw_softmax_1xn(uint32_t in_addr,uint32_t out_addr,int n){
    int cdt=(n+TOUT-1)/TOUT;
    SOFTMAX_WR(MASK, 0);                        // mask_en = 0(=KV_cache_mode)
    SOFTMAX_WR(IN_BASE, in_addr);
    SOFTMAX_WR(HSTRIDE, PIX*cdt); SOFTMAX_WR(IN_GSTRIDE, PIX);     // Win=1
    SOFTMAX_WR(OUT_BASE, out_addr); SOFTMAX_WR(OUT_GSTRIDE, PIX);
    SOFTMAX_WR(HEADS, 1);          // heads = 1
    SOFTMAX_WR(N, n);                       // n = softmax 的长度
    SOFTMAX_WR(M, 1);                       // m = 行数 = 1
    // effect_pixel=n-last_token
    SOFTMAX_WR(MASK_OFFSET, 0);
    SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX);
    int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=SOFTMAX_DONE();
    return to>0?0:1;
}

// --- decode QK 真 1 行(Q_ROW1:RTL 原生支持 1 行输入,FEATURE_WIN=1/WEIGHT_WIN=Lp) ---
//   K=cache 头切片[Lp×HD](TRP 转置直接吃,自带 1/√d);输出 [1,Lp] 单行分数。零 CPU 拷贝。
static int mvm_trp_bcast(uint32_t k_head,uint32_t q1,uint32_t out_addr,int Lp,int cin){
    int cin_dt=(cin+TOUT-1)/TOUT, cout_dt=(Lp+TOUT-1)/TOUT;
    uint32_t head_cfg=(0u<<16)|1u;          // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    GEMM_WR(WT_BASE, k_head); GEMM_WR(ACT_BASE, q1);
    GEMM_WR(ACT_HSTRIDE, PIX*1*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*1);       // feature(Q)侧:HEIGHT=Feature_Win=1
    GEMM_WR(OUT_BASE, out_addr); GEMM_WR(OUT_HSTRIDE, PIX*1*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*1);  // 输出:1 行,CHout=Lp 列
    GEMM_WR(WT_HSTRIDE, PIX*cin*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin); // 权重(K)侧:与方阵版同(cache 切片)
    GEMM_WR(K, cin);          // k = 归约长度(通道数)=reduction=HD
    GEMM_WR(N, Lp);           // Weight_Win=score 列数=Lp(K 行数)
    GEMM_WR(M, 1);            // Feature_Win=Q 行数=1
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_ABT);
    int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=GEMM_DONE();
    return to>0?0:1;
}

// --- decode AV 行直读(输出 1 行;in 直指概率面第 in_row 行;V=cache 头切片) ---
//   cin(=reduction=Lp)≤RED_MAX(512):单块直派,V 装得进权重缓存。Lp≤496 全放得进。
static int mvm_f2w_avrow(uint32_t v_head,uint32_t smax_base,int in_T,int in_row,
                         uint32_t out_addr,int cin,int cout){
    int cin_dt=(cin+TOUT-1)/TOUT, cout_dt=(cout+TOUT-1)/TOUT;
    uint32_t head_cfg=(0u<<16)|1u;          // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    GEMM_WR(WT_BASE, v_head); GEMM_WR(ACT_BASE, smax_base+(unsigned)in_row*PIX);
    GEMM_WR(ACT_HSTRIDE, PIX*in_T*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*in_T);
    GEMM_WR(OUT_BASE, out_addr); GEMM_WR(OUT_HSTRIDE, PIX*1*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*1);
    GEMM_WR(WT_HSTRIDE, PIX*cin*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin);
    GEMM_WR(N, cout); GEMM_WR(K, cin); GEMM_WR(M, 1);   // F2W:CH=CHout,WEIGHT_WIN=reduction,FEATURE_WIN=1
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=GEMM_DONE();
    return to>0?0:1;
}

// --- KV decode 注意力(每头 3 次派发,真 O(Lp);Q_ROW1 单行通路) ---
static void attention_decode(uint32_t Q1,uint32_t Kc,uint32_t Vc,uint32_t O,int Lp){
    for(int hh=0;hh<NH;hh++){
        uint32_t k_head = Kc + (unsigned)hh*MAX_TOKEN*PIX;   // cache 头切片(组步长 MAX_TOKEN)
        uint32_t v_head = Vc + (unsigned)hh*MAX_TOKEN*PIX;
        uint32_t q_in   = Q1 + (unsigned)hh*PIX;             // Q 头切片(1 行)
        mvm_trp_bcast(k_head, q_in, A_TMP2, Lp, HD);         // [1,Lp] 分数
        hw_softmax_1xn(A_TMP2, A_SMAX, Lp);                  // 1 行×Lp softmax(无掩码)
        mvm_f2w_avrow(v_head, A_SMAX, 1, 0, O+(unsigned)hh*PIX, Lp, HD);  // [1,HD]→O 头槽
    }
}

// --- decode 版一层 block(T=1;K/V 直写 cache 第 L 槽;attention 读 cache 前 Lp=L+1 行) ---
static void ts_block_decode(uint32_t in_base,uint32_t out_base,
                            uint32_t ln1_gb,uint32_t ln2_gb,
                            uint32_t wq,uint32_t wk,uint32_t wv,uint32_t wo,
                            uint32_t ff1,uint32_t ff2,int l,int L){
    int Lp=L+1;
    hw_layernorm(ln1_gb, in_base, B_LN, 1);
    mvm_f2w(wq, B_LN, B_Q, 1, D, D, 0);
    // K/V 加速器直写 cache token L 槽(不经临时缓冲、不用 CPU 搬)。CPU 不读它们→无需同步。
    mvm_f2w_to_cache(wk, B_LN, KCACHE(l), L, D, D);
    mvm_f2w_to_cache(wv, B_LN, VCACHE(l), L, D, D);
    attention_decode(B_Q, KCACHE(l), VCACHE(l), B_OA, Lp);
    feat_put(B_OA,1,0,D, f2h(1.0f));                 // +1 通道(wo_b 已折进权重)
    mvm_f2w(wo, B_OA, B_OP, 1, D+1, D, 0);
    residual(B_X1, in_base, B_OP, 1);
    hw_layernorm(ln2_gb, B_X1, B_LN, 1);
    feat_put(B_LN,1,0,D, f2h(1.0f));                 // +1 通道(ff1_b 已折)
    mvm_f2w(ff1, B_LN, B_H, 1, D+1, FFN, 1);         // FFN1+硬件 GELU
    feat_put(B_H,1,0,FFN, f2h(1.0f));                // +1 通道(ff2_b 已折)
    mvm_f2w(ff2, B_H, B_H2, 1, FFN+1, D, 0);
    residual(out_base, B_X1, B_H2, 1);
}

// (嵌入只有 embed_one:逐 token 嵌入,配 KV cache 路径。)
// lm_head:全量 VOCAB;或 -DVOCAB_PRUNE 时 cout=VOCAB_K(裁词表,权重搬运量 26MB→2.3MB=lmv 大头砍掉)
//   → argmax 得紧凑下标 k → 真 token id = kept_ids[k]。
#ifdef VOCAB_PRUNE
#define LM_COUT VOCAB_K
#else
#define LM_COUT VOCAB
#endif
static int lm_head_argmax(uint32_t xf_base,int T,int last_t){
    for(int c=0;c<D;c++) feat_put(LM_IN,1,0,c, feat_get(xf_base,T,last_t,c));
    mvm_f2w(WB(OFF_WTE_HW), LM_IN, LM_OUT, 1, D, LM_COUT, 0);
    int best=0; float bestv=-1e30f;
    for(int v=0;v<LM_COUT;v++){
        float s=h2f(feat_get(LM_OUT,1,0,v));
        if(s>bestv){ bestv=s; best=v; }
    }
#ifdef VOCAB_PRUNE
    // 紧凑下标 best → 真 token id(kept_ids 段:int32 紧凑下标→真 id)
    const volatile int *kept=(const volatile int*)p2v(WB(OFF_KEPT_IDS));
    return kept[best];
#else
    return best;
#endif
}

// ===================== vocab 文本表:打印 + 贪心分词 =====================
static volatile unsigned char *vt_base;
static void print_token(int id){
    unsigned off=((volatile unsigned*)vt_base)[id];
    volatile unsigned char *s=vt_base+off;
    for(int i=0;i<64 && s[i];i++) putchar((char)s[i]);
    fflush(stdout);
}
// 贪心最长匹配分词(非严格 BPE,简单英文足够;找不到时跳过该字符)
static int tokenize(const char*text,int*ids,int maxn){
    int n=0; size_t pos=0, len=strlen(text);
    while(pos<len && n<maxn){
        int best=-1; size_t bestl=0;
        for(int v=0;v<VOCAB;v++){
            volatile unsigned char *s=vt_base+((volatile unsigned*)vt_base)[v];
            size_t l=0; while(l<64 && s[l] && pos+l<len && (char)s[l]==text[pos+l]) l++;
            if((l>0) && !s[l] && l>bestl){ bestl=l; best=v; }
        }
        if(best<0){ pos++; continue; }
        ids[n++]=best; pos+=bestl;
    }
    return n;
}

static double now_ms(void){ struct timeval tv; gettimeofday(&tv,0); return tv.tv_sec*1000.0+tv.tv_usec/1000.0; }

// ===================== 生成(KV cache O(n):逐行 prefill + decode 单行 + EOS 停) =====================
static int ids[MAX_TOKEN+8];
#define EOS_ID 50256                        // <|endoftext|>
static void generate(int np,int ng){
    const volatile u16*wte=(const volatile u16*)p2v(WB(OFF_WTE));
    const volatile u16*wpe=(const volatile u16*)p2v(WB(OFF_WPE));
    // 保护栏:总长(prompt+gen) ≤ MAX_TOKEN;且 decode 末 Lp ≤ RED_MAX-TOUT(cin_pad<512 不挂)。
    unsigned cap=MAX_TOKEN; if(RED_MAX-TOUT < (int)cap) cap=RED_MAX-TOUT;
    if((unsigned)np > cap){ printf("[prompt 太长(%d>%u),截断]\n",np,cap); np=(int)cap; }
    if((unsigned)(np+ng) > cap){ ng=(int)cap-np; if(ng<=0){ printf("[无生成余量]\n"); return; } }
    double sum_ms=0; int nmeas=0;

    // ---- 逐行 prefill:每个 prompt token 走 decode 式单行(Lp=t+1 天然因果),填 cache 0..np-1 ----
    for(int t=0;t<np;t++){
        embed_one(A_ACT0, wte, wpe, ids[t], t);
        uint32_t cur=A_ACT0, nxt=A_OUT;
        for(int l=0;l<NL;l++){ const uint32_t*o=LAYER_OFF[l];
            ts_block_decode(cur,nxt, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),
                            WB(o[O_WV]),WB(o[O_WO]),WB(o[O_FF1]),WB(o[O_FF2]),l,t);
            uint32_t tmp=cur;cur=nxt;nxt=(tmp==A_ACT0)?A_OUT:A_ACT0;
        }
        if(t==np-1){ hw_layernorm(WB(OFF_LNF),cur,A_ACT1,1);
            int nid=lm_head_argmax(A_ACT1,1,0); ids[np]=nid; print_token(nid);
            if(nid==EOS_ID){ printf("\n"); return; }
        }
    }

    // ---- decode:每步只算第 L 行(上一步产出的 token) ----
    for(int step=1; step<ng && np+step<(int)MAX_TOKEN; step++){
        int L=np+step;
        double t0=now_ms();
        embed_one(A_ACT0, wte, wpe, ids[L-1], L-1);   // 只嵌入上一步的 token(位置 L-1)
        uint32_t cur=A_ACT0, nxt=A_OUT;
        for(int l=0;l<NL;l++){ const uint32_t*o=LAYER_OFF[l];
            ts_block_decode(cur,nxt, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),
                            WB(o[O_WV]),WB(o[O_WO]),WB(o[O_FF1]),WB(o[O_FF2]),l,L-1);
            uint32_t tmp=cur;cur=nxt;nxt=(tmp==A_ACT0)?A_OUT:A_ACT0;
        }
        hw_layernorm(WB(OFF_LNF),cur,A_ACT1,1);
        int nid=lm_head_argmax(A_ACT1,1,0);
        ids[L]=nid;
        print_token(nid);
        double dt=now_ms()-t0;
#ifdef TS_PROF
        fprintf(stderr,"  [t%d %.0fms]",step+1,dt);   // -DTS_PROF 才打每-token 计时(默认关,免刷屏)
#endif
        if(step>1){ sum_ms+=dt; nmeas++; }            // 跳过首个 decode(冷启),统计稳态
        if(nid==EOS_ID){ printf("\n"); break; }       // 遇 EOS 自动停(一个故事讲完)
    }
    printf("\n");
    if(nmeas>0) fprintf(stderr,"[稳态均值 %.0fms/token (%d 样本,不含冷启)]\n",sum_ms/nmeas,nmeas);
}

int main(int argc,char**argv){
    if(yacc_open()!=0) return 1;
    pool_phys=(uint32_t)yacc_dma_phys;
    // 权重区 /dev/mem 映射(loader 预载于 0x84400000,非缓存)
    int mfd=open("/dev/mem",O_RDWR|O_SYNC);
    if(mfd<0){ perror("open /dev/mem"); return 1; }
    wt_virt=(volatile uint8_t*)mmap(NULL,WT_SIZE,PROT_READ|PROT_WRITE,MAP_SHARED,mfd,WT_PHYS);
    if(wt_virt==MAP_FAILED){ perror("mmap weights"); return 1; }
    vt_base=(volatile unsigned char*)p2v(WB(OFF_VOCAB_TXT));
    acc_csr_wr(0, ACC_MODEL_SW, 0);                 // model_sw=0(算子数据通路)
    // 权重完好探测:wte 首词向量不应全 0/全 FF
    { volatile u16*w=(volatile u16*)p2v(WB(OFF_WTE)); int z=1;
      for(int i=0;i<8;i++) if(w[i]!=0 && w[i]!=0xFFFF) z=0;
      if(z){ printf("★权重区(0x%08X)疑似为空——先用 UART loader 预载 tinystories_weights_t16_bf.bin@0x84400000 再启动 Linux\n",WT_PHYS); return 1; } }

    printf("==== TinyStories-8M(Linux 用户态,全硬件推理)====\n");
    if(argc>=2){
        // 参数解析:支持 -gen N(flag 风格)+ 位置参数(prompt 在前/数字在后)。
        //   例:ts_linux "Once upon a time" -gen 100   或   ts_linux "..." 100   或   ts_linux "..."
        int ng=40; const char*pr=0;
        for(int i=1;i<argc;i++){
            if((!strcmp(argv[i],"-gen")||!strcmp(argv[i],"--gen")||!strcmp(argv[i],"-g")) && i+1<argc){
                ng=atoi(argv[++i]);                       // -gen N
            } else if(argv[i][0]>='0'&&argv[i][0]<='9'){
                ng=atoi(argv[i]);                         // 裸数字=生成词数(位置参数兼容)
            } else if(!pr){
                pr=argv[i];                               // 第一个非 flag 非数字=prompt
            }
        }
        if(ng<1) ng=40;
        if(!pr){ printf("[用法] ts_linux \"英文开头\" [-gen 词数]\n"); return 1; }
        int np=tokenize(pr,ids,(int)MAX_TOKEN-1);
        if(np==0){ printf("[分词失败]\n"); return 1; }
        printf("%s",pr); fflush(stdout);
        generate(np,ng);
        return 0;
    }
    // 交互循环:每行 prompt 后可跟 -gen N 改本次词数(如 "Tom went to -gen 100");不跟则用 40。
    char line[256];
    for(;;){
        printf("\nprompt> "); fflush(stdout);
        if(!fgets(line,sizeof line,stdin)) break;
        size_t l=strlen(line); while(l&&(line[l-1]=='\n'||line[l-1]=='\r')) line[--l]=0;
        if(!l) continue;
        if(!strcmp(line,"/q")) break;
        int ng=40;
        char*g=strstr(line," -gen ");                     // 行内 -gen N:截断 prompt、取词数
        if(g){ ng=atoi(g+6); if(ng<1)ng=40; *g=0; }
        int np=tokenize(line,ids,(int)MAX_TOKEN-1);
        if(np==0){ printf("[分词失败]\n"); continue; }
        printf("%s",line); fflush(stdout);
        generate(np,ng);
    }
    return 0;
}
