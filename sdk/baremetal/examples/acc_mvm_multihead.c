//-----------------------------------------------------------------
// acc_mvm_multihead.c
//-----------------------------------------------------------------
// 目的:验证 matrix 引擎里【休眠的多头 strided 循环】(sCONV_cnt over Weight_Head)
//   在 count>1 时是否位精确 —— 这决定优化 A(硬件 tile 序列器)是"接线激活"还是"从头造"。
//
// 场景 = lm_head 的 tile 循环本质:N 个独立输出-tile 共享同一输入,各有自己的权重块,
//   输出落在连续偏移。用【一次引擎调用】展开 N 个 tile(Weight_Head=N),对比 CPU 自算 golden。
//
//   head_cfg = (Feature_Head/Weight_Head-1)<<16 | Feature_Head<<8 | Weight_Head
//   逐 tile:wt_base   += WT_head_stride (WT_HEAD_STRIDE)
//           out_base  += feature_out_head_bias = feature_out_surface_stride*(Feat/Wt)
//           in_base   += feature_in_head_bias  = feature_in_surface_stride *(Feat/Wt)
//   lm_head 需要:所有 tile 共享输入(in 步进=0)→ Feature_Head=Weight_Head 使 ratio=1,
//                 ratio=1 时 in 每 tile 前进 1*surface,所以把 feature_in_surface_stride 设 0。
//   本测试在 sim 里按这组映射跑,对比 golden 给出 PASS/FAIL。
//
// 维度(sim 缩小):Token=8, D(reduction)=16, 每 tile 输出 Tout 个通道, N=4 个 tile。
//   总输出 = N*Tout 通道。golden = feature[Token,D] @ Wt_tile[D,Tout] 每 tile 独立。
//-----------------------------------------------------------------
#include "../bm.h"

#ifndef TOUT
#define TOUT   8
#endif
#define PIX    (TOUT*2)

#define TOKEN   8              // 输入行数(=Height=Win=Wout)
#define DRED    16             // reduction 维(D),8 的倍数
#define NHEAD   32             // tile 数(<255,用现有 8bit 字段,无需改 RTL)
#define TOUTCH  TOUT           // 每 tile 输出通道数 = Tout(单头输出块)

#define CHIN_DIV_TOUT   ((DRED + TOUT-1)/TOUT)   // =2
#define CHOUT_DIV_TOUT  1                          // 每 tile 输出 1 组

// 内存布局:输入一份;权重 N 块连续;输出 N 块连续。
#define DAT_IN_BASE   0x80100000u
#define WT_BASE       0x80300000u
#define DAT_OUT_BASE  0x80500000u

// 每 tile 的权重块 = F2W 布局 [D(reduction) × Tout(out)] = (Tout/Tout)*D 行 = D 行 × PIX
//   wt_put_tile: mem[(co/Tout)*D + ci], lane=co%Tout;单 tile co<Tout 故 co/Tout=0 → mem[ci]
#define WT_TILE_BYTES  (DRED * PIX)              // 一个 tile 的权重字节数
// 每 tile 的输出块 = [Token × Tout] feature 布局 = (Tout/Tout)*Token 行 = Token 行 × PIX
#define OUT_TILE_BYTES (TOKEN * PIX)

#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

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

// 输入 feature[win][chin]:mem[(chin/Tout)*TOKEN + win], lane=chin%Tout
static void feat_put(int win,int chin,u16 v){
    unsigned mem=(unsigned)(chin/TOUT)*TOKEN + win;
    *(volatile u16*)(DAT_IN_BASE + mem*PIX + (chin%TOUT)*2)=v;
}
// 输出:tile h 的输出块起于 DAT_OUT_BASE + h*OUT_TILE_BYTES,块内 out[wout][co] (co<Tout)
static u16 out_get(int h,int wout,int co){
    unsigned base=DAT_OUT_BASE + (unsigned)h*OUT_TILE_BYTES;
    unsigned mem=(unsigned)(co/TOUT)*TOKEN + wout;   // co<Tout → 0*TOKEN+wout
    return *(volatile u16*)(base + mem*PIX + (co%TOUT)*2);
}
// 权重:tile h 的权重块起于 WT_BASE + h*WT_TILE_BYTES,F2W mem[ci], lane=co%Tout
static void wt_put(int h,int ci,int co,u16 v){
    unsigned base=WT_BASE + (unsigned)h*WT_TILE_BYTES;
    unsigned mem=(unsigned)(co/TOUT)*DRED + ci;      // co<Tout → 0*DRED+ci
    *(volatile u16*)(base + mem*PIX + (co%TOUT)*2)=v;
}

static float feat_f[TOKEN][DRED];
static float wt_f[NHEAD][DRED][TOUTCH];
static float golden[NHEAD][TOKEN][TOUTCH];

int main(void){
    uart_puts("\n==== MVM multi-head (Weight_Head>1) self-check ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    // 1) 输入(共享)
    for(int w=0;w<TOKEN;w++)for(int c=0;c<DRED;c++){
        float x=(float)(((w*7+c*3)%16))/16.0f;   // [0,1)
        u16 h=float_to_half(x); feat_put(w,c,h); feat_f[w][c]=half_to_float(h);
    }
    // 2) 权重(每 tile 不同)+ golden
    for(int hh=0;hh<NHEAD;hh++){
        for(int ci=0;ci<DRED;ci++)for(int co=0;co<TOUTCH;co++){
            float wv=(float)(((hh*11+ci*3+co*5)%16))/16.0f - 0.5f;
            u16 h=float_to_half(wv); wt_put(hh,ci,co,h); wt_f[hh][ci][co]=half_to_float(h);
        }
        for(int w=0;w<TOKEN;w++)for(int co=0;co<TOUTCH;co++){
            float acc=0; for(int ci=0;ci<DRED;ci++) acc+=feat_f[w][ci]*wt_f[hh][ci][co];
            golden[hh][w][co]=acc;
        }
    }
    // 3) 清输出区
    for(int i=0;i<NHEAD*OUT_TILE_BYTES/4 + 16;i++) *(volatile uint32_t*)(DAT_OUT_BASE+i*4)=0;
    dcache_flush();

    // 4) 一次引擎调用,Weight_Head=NHEAD 展开所有 tile
    //   head_cfg: Feature_Head=Weight_Head=NHEAD → ratio=1(FeatureHead_div_WtHead-1=0)。
    //   lm_head 要共享输入 → in 步进=0。ratio=1 时 in 每 tile 前进
    //   feature_in_surface_stride*1,所以把 feature_in_surface_stride(IN_SURFACE_STRIDE)设 0。
    //   输出步进 = feature_out_surface_stride(OUT_SURFACE_STRIDE)*1 = OUT_TILE_BYTES。
    uint32_t head_cfg = (0u<<16) | ((unsigned)NHEAD<<8) | (unsigned)NHEAD;
    GEMM_WR(WT_BASE, WT_BASE);
    GEMM_WR(ACT_BASE, DAT_IN_BASE);
    GEMM_WR(ACT_HSTRIDE, 0);                        // in surface stride=0 → 共享输入(in 步进=0)
    GEMM_WR(ACT_GSTRIDE, PIX*TOKEN);               // in line stride
    GEMM_WR(OUT_BASE, DAT_OUT_BASE);
    GEMM_WR(OUT_HSTRIDE, OUT_TILE_BYTES);          // out surface stride → 每 tile 输出前进一个块
    GEMM_WR(OUT_GSTRIDE, PIX*TOKEN);               // out line stride
    GEMM_WR(WT_HSTRIDE, WT_TILE_BYTES);           // WT_head_stride → 每 tile 权重前进一块
    GEMM_WR(WT_GSTRIDE, PIX*DRED);                // WT_line_stride (per output-group; =reduction*PIX)
    GEMM_WR(N, TOUTCH);                  // n = 每块的输出个数
    GEMM_WR(K, DRED);                    // k = 归约长度(输入通道数)
    GEMM_WR(M, TOKEN);                   // m = token 数
    GEMM_WR(SCALE, 0x3e000);                 // rsqrt=1.0
    GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25));
    GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);                    // start
    int to=20000000; uint32_t rd=0;
    while(rd!=1 && --to>0) rd=GEMM_DONE();
    uart_puts(to>0?"engine done\n":"engine TIMEOUT\n");
    dcache_invalidate();

    // 5) 比对所有 tile
    int errors=0, checked=0;
    for(int hh=0;hh<NHEAD;hh++)
        for(int w=0;w<TOKEN;w++)
            for(int co=0;co<TOUTCH;co++){
                float hw=half_to_float(out_get(hh,w,co));
                float sw=golden[hh][w][co];
                float diff=hw-sw; if(diff<0)diff=-diff;
                float ref=sw<0?-sw:sw;
                int bad=(diff>0.02f) && (diff>0.02f*ref);
                checked++;
                if(bad){
                    errors++;
                    if(errors<=16){
                        uart_puts("  MISMATCH h="); uart_puthex(hh);
                        uart_puts(" w="); uart_puthex(w); uart_puts(" co="); uart_puthex(co);
                        uart_puts(" hw*1e3="); uart_puthex((uint32_t)(int)(hw*1000.0f));
                        uart_puts(" sw*1e3="); uart_puthex((uint32_t)(int)(sw*1000.0f)); uart_puts("\n");
                    }
                }
            }
    uart_puts("checked="); uart_puthex(checked);
    uart_puts(" errors="); uart_puthex(errors); uart_puts("\n");
    uart_puts(errors==0 ? "==== MULTIHEAD PASS ====\n" : "==== MULTIHEAD FAIL ====\n");
    for(;;){}
    return 0;
}
