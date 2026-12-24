//-----------------------------------------------------------------
// acc_mnist_cnn.c —— 在 QSoC007_AXI 加速器上跑 MNIST 小 LeNet CNN。
//
//   28×28×1
//     → Conv1 3×3 pad1 s1, 8ch, fused ReLU   [HW conv 算子]  → 28×28×8
//     → 2×2 maxpool (scale1 折叠)             [CPU]           → 14×14×8
//     → Conv2 3×3 pad1 s1, 16ch, fused ReLU  [HW conv 算子]  → 14×14×16
//     → 2×2 maxpool (scale2 折叠)             [CPU]           → 7×7×16
//     → flatten 784 → FC(→10) [CPU,FP16] → argmax [CPU]
//
//   重活(2D 卷积)交 conv 算子,胶水(池化/scale 折叠/FC/argmax)CPU 补。
//   conv 算子 = FP16 feature × signed-INT4 weight,数据通路无 weight scale →
//   每层 W_real ≈ scale·Wq,HW 只出 Σ feat·Wq;真实值 = scale·(HW 输出)。
//   scale 折进层间 CPU pass(读 conv 输出乘 scale)。fused ReLU(ACT.conv_relu)
//   作用在 raw 累加上,scale>0 故 ReLU(scale·x)=scale·ReLU(x) 等价。
//
//   CSR 序列照搬已验证的 acc_convres_driver_hs.c::run_convres(plain conv 档:
//   CONV_RES_MODE=0, LAUNCH=0x11F, RESADD_BASE=0),只把 ACT 的 conv_relu 置 1。
//
//   与 convres 黄金驱动不同:本驱动自带权重/测试图(编译进头文件),CPU 自己
//     摆数据、自己算 argmax,不需要 tb 装载/算 golden → 在 tb_soc(跑任意 ELF)里跑。
//
//   编译(默认 Tout=8,配 tb_soc 默认档):
//     riscv64-unknown-elf-gcc -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany \
//       -O2 -ffreestanding -nostdlib -Wall -T link.ld crt0.S \
//       examples/acc_mnist_cnn.c -o build/mnist_cnn.elf -lgcc
//   跑:
//     cd tb/tb_soc
//     ELF=$PWD/../../sdk/baremetal/build/mnist_cnn.elf MAX_CYCLES=2000000000 ./run.sh verilator
//-----------------------------------------------------------------
#include "../bm.h"
#include "../mnist_cnn_data.h"

#ifndef TOUT
#define TOUT  8
#endif
#define TIN   16
#define PIXEL (TOUT*2)                    // 像素字节槽 = Tout 通道 × FP16(2B)

// ---- DRAM 工作区(32MB DRAM @0x80000000,各段间隔足够大,缓冲都很小)----
#define DAT_IN_BASE   0x80100000u         // conv 输入 feature
#define WT_BASE       0x80300000u         // conv 权重(6-D 打包)
#define DAT_OUT_BASE  0x80500000u         // conv 输出

// conv 控制窗口:默认窗口 0(ACC_WIN_CONVFP);GUI 导出的工程带它自己的 acc_addr_map.h。
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

typedef unsigned short u16;
static float h2f(u16 h){
    unsigned s=(h>>15)&1,e=(h>>10)&0x1f,m=h&0x3ff; float v;
    if(e==0){ v=(float)m/1024.0f; for(int i=0;i<14;i++) v/=2.0f; }
    else if(e==0x1f){ v=1e30f; }
    else { v=1.0f+(float)m/1024.0f; int ee=(int)e-15;
           if(ee>=0) for(int i=0;i<ee;i++) v*=2.0f; else for(int i=0;i<-ee;i++) v/=2.0f; }
    return s?-v:v;
}
static u16 f2h(float f){
    unsigned s=0; if(f<0){s=1;f=-f;} if(f==0.0f) return (u16)(s<<15);
    int e=0; while(f>=2.0f){f/=2.0f;e++;} while(f<1.0f){f*=2.0f;e--;}
    int exp=e+15; if(exp<=0) return (u16)(s<<15); if(exp>=31) return (u16)((s<<15)|(0x1f<<10));
    unsigned m=(unsigned)((f-1.0f)*1024.0f+0.5f); if(m>=1024){m=0;exp++;}
    return (u16)((s<<15)|((exp&0x1f)<<10)|(m&0x3ff));
}
static inline float fp16(float f){ return h2f(f2h(f)); }

static void print_dec(int v){
    char buf[12]; int i=0; if(v==0){ uart_putc('0'); return; }
    if(v<0){ uart_putc('-'); v=-v; }
    while(v){ buf[i++]='0'+v%10; v/=10; }
    while(i) uart_putc(buf[--i]);
}

// ============== feature/out DRAM 布局(channel-group, lane=ch%Tout)==============
// word = (ch/Tout)*H*W + h*W + w ; byte = base + word*PIXEL + (ch%Tout)*2
static inline void feat_put(uint32_t base,int H,int W,int ch,int h,int w,u16 v){
    unsigned word=(unsigned)(ch/TOUT)*H*W + h*W + w;
    *(volatile u16*)(base + word*PIXEL + (ch%TOUT)*2)=v;
}
static inline u16 out_get(uint32_t base,int H,int W,int ch,int h,int w){
    unsigned word=(unsigned)(ch/TOUT)*H*W + h*W + w;
    return *(volatile u16*)(base + word*PIXEL + (ch%TOUT)*2);
}

// ============== 权重打包(6-D Map_Weight_Tout),照搬 convres 黄金驱动 ==============
//   逻辑权重字 = WT_DW*Tout 位(Tout=8→32,一个 uint32)。Wq 行优先 [co][ci][ky][kx]。
#define WT_DW 4
#define WT_WORDS ((WT_DW*TOUT + 31)/32)
static void build_weight_dram(const signed char *Wq, int CHIN, int CHOUT){
    const int TIN_DIV_TOUT   = (TIN+TOUT-1)/TOUT;          // 2
    const int CHOUT_DIV_TOUT = (CHOUT+TOUT-1)/TOUT;
    const int WT_CHIN_DIV_TIN= (CHIN+TIN-1)/TIN;           // 通常 1
    volatile uint32_t *wt=(volatile uint32_t*)WT_BASE;
    unsigned addr=0;
    for(int cog=0; cog<CHOUT_DIV_TOUT; cog++)
     for(int cig=0; cig<WT_CHIN_DIV_TIN; cig++)
      for(int ky=0; ky<3; ky++)
       for(int kx=0; kx<3; kx++)
        for(int tout=0; tout<TOUT; tout++)
         for(int tio=0; tio<TIN_DIV_TOUT; tio++){
            uint32_t word[WT_WORDS];
            for(int i=0;i<WT_WORDS;i++) word[i]=0;
            for(int lane=0; lane<TOUT; lane++){
                int tin=tio*TOUT+lane;
                int chout=cog*TOUT+tout;
                int chin =cig*TIN +tin;
                // Wq 行优先 [chout][chin][ky][kx]
                int w = (chout<CHOUT && chin<CHIN)
                          ? Wq[((chout*CHIN+chin)*3+ky)*3+kx] : 0;
                int bit=lane*WT_DW;
                word[bit>>5] |= ((uint32_t)(w & 0xF)) << (bit & 31);
            }
            for(int i=0;i<WT_WORDS;i++) wt[addr++]=word[i];
         }
}

// ============== 跑一次 conv 算子(plain conv + fused ReLU)==============
//   照搬 run_convres 的 CSR 序列,CONV_RES_MODE=0(LAUNCH=0x11F, res=0),relu_en=1。
//   维度:CHIN/CHOUT 是逻辑通道数(内部按 pad 到 Tin/Tout 处理),H/W 输入尺寸,
//   pad=1,kernel 3,stride 1 → WOUT=W, HOUT=H(same conv)。
static void run_conv(int CHIN,int CHOUT,int H,int W){
    const int CHIN_PAD_TIN = ((CHIN+TIN-1)/TIN)*TIN;           // 16
    const int CHOUT_PAD    = ((CHOUT+TOUT-1)/TOUT)*TOUT;
    const int KX=3,KY=3,SX=1,SY=1,PX=1,PY=1;
    const int WOUT=(W+2*PX-KX)/SX+1;                           // =W
    const int HOUT=(H+2*PY-KY)/SY+1;                           // =H
    const int WT_CHIN_DIV_TIN=((CHIN+TIN-1)/TIN);
    const int WT_SIZE_IN_BITS = KX*KY*CHOUT_PAD*(WT_CHIN_DIV_TIN*TIN)*WT_DW;
    const int DAT_IN_SURFACE  = PIXEL*W*H;
    const int DAT_IN_LINE     = PIXEL*W;
    const int DAT_OUT_SURFACE = PIXEL*WOUT*HOUT;
    const int DAT_OUT_LINE    = PIXEL*WOUT;
    uint32_t rdata=0;
    CONVFP_WR(CHIN, CHIN_PAD_TIN);
    CONVFP_WR(WIN, W);
    CONVFP_WR(HIN, H);
    CONVFP_WR(WOUT, WOUT);
    CONVFP_WR(HOUT, HOUT);
    CONVFP_WR(CHOUT, CHOUT_PAD);
    CONVFP_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVFP_WR(IN_BASE, DAT_IN_BASE);
    CONVFP_WR(WT_BASE, WT_BASE);
    CONVFP_WR(WT_SIZE_BITS, WT_SIZE_IN_BITS);
    CONVFP_WR(OUT_BASE, DAT_OUT_BASE);
    CONVFP_WR(ACT, (0u<<1)|1u);          // {ew_mode=0(add), relu_en=1} fused ReLU
    CONVFP_WR(PAD, ACC_FLD(CONVFP_PY, PY) | ACC_FLD(CONVFP_PX, PX));
    CONVFP_WR(STRIDE, ACC_FLD(CONVFP_SX, SX) | ACC_FLD(CONVFP_SY, SY));
    CONVFP_WR(KERNEL, ACC_FLD(CONVFP_KX, KX) | ACC_FLD(CONVFP_KY, KY));
    CONVFP_WR(REUSE, (0u<<1)|0u);          // {dat_reuse=0, wt_reuse=0}
    CONVFP_WR(BN_BASE, 0);                   // BN_base
    CONVFP_WR(RESADD_BASE, 0);                   // ResAdd_base (plain conv = 0)
    CONVFP_WR(POST_RELU, 0);                   // {BN_relu, ResAdd_relu}
    CONVFP_WR(IN_SURFACE_STRIDE, DAT_IN_SURFACE);
    CONVFP_WR(IN_LINE_STRIDE, DAT_IN_LINE);
    CONVFP_WR(OUT_SURFACE_STRIDE, DAT_OUT_SURFACE);
    CONVFP_WR(OUT_LINE_STRIDE, DAT_OUT_LINE);
    CONVFP_WR(LAUNCH, 0x11F); CONVFP_START(CONVFP_SUBFUNC_CONV);               // plain conv start
    int timeout=50000000;
    while(rdata!=1 && --timeout>0) rdata=CONVFP_DONE();
    if(timeout<=0) uart_puts("  [conv TIMEOUT]\n");
}

// ============== 全局缓冲(float,模拟硬件 FP16 量级)==============
static float p1[CN_C1*14*14];      // pool1 输出(FP16, 喂 conv2)
static float p2[CN_C2*7*7];        // pool2 输出(FP16, 喂 FC)
static float wf[10*7*7*CN_C2];     // FC 权重预解码成 float(一次性,省每图 7840 次 h2f)

// scale 折叠 + 2×2 maxpool:从 DAT_OUT 读 conv raw,乘 scale,池化,存 dst(FP16 量级 float)
static void scale_pool_from_dram(int C,int H,int W,float scale,float *dst){
    int Ho=H/2,Wo=W/2;
    for(int c=0;c<C;c++)
      for(int ho=0;ho<Ho;ho++)
        for(int wo=0;wo<Wo;wo++){
            float best=-1e30f;
            for(int dy=0;dy<2;dy++)
              for(int dx=0;dx<2;dx++){
                  float raw=h2f(out_get(DAT_OUT_BASE,H,W,c,2*ho+dy,2*wo+dx));
                  float v=fp16(scale*raw);
                  if(v>best) best=v;
              }
            dst[(c*Ho+ho)*Wo+wo]=fp16(best);
        }
}

int main(void){
    uart_puts("\n==== Aivado MNIST CNN (conv route) ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    float s1=h2f(CN_S1_H), s2=h2f(CN_S2_H);
    int correct=0;

    // FC 权重一次性预解码成 float(无 FPU,soft-float h2f 很贵 → 别每图重算)
    {
        int FLAT=7*7*CN_C2;
        for(int co=0;co<10;co++)
            for(int ci=0;ci<FLAT;ci++)
                wf[co*FLAT+ci]=h2f(CN_WF[co*FLAT+ci]);
    }

    // 跑多少张:默认全部(CN_NTEST,通常 20)。无 FPU 软浮点在 RTL 仿真里很慢,
    // 想快速多图硬件验证可编译期覆盖,如 -DCNN_NTEST=4。
#ifndef CNN_NTEST
#define CNN_NTEST CN_NTEST
#endif
#ifdef CNN_DEBUG
#define DBG(s) uart_puts(s)        // 带阶段标记([c1 start]/[c1 done]/...)
#else
#define DBG(s) ((void)0)
#endif
    int NLOOP = (CNN_NTEST < CN_NTEST) ? CNN_NTEST : CN_NTEST;

    for(int n=0; n<NLOOP; n++){
        // ---------- conv1: 输入 28×28×1 ----------
        // 摆 feature(CHIN=1):只 ch0 有值
        for(int h=0;h<28;h++) for(int w=0;w<28;w++)
            feat_put(DAT_IN_BASE,28,28,0,h,w, CN_TESTX[n*28*28 + h*28+w]);
        build_weight_dram(CN_WQ1, /*CHIN*/1, /*CHOUT*/CN_C1);
        dcache_flush();                       // push CPU 写到 DRAM 给 DMA
        DBG(" [c1 start]\n");
        run_conv(/*CHIN*/1, /*CHOUT*/CN_C1, 28, 28);
        DBG(" [c1 done]\n");
        dcache_invalidate();                  // 丢弃陈旧行,读 DMA 写的输出
        scale_pool_from_dram(CN_C1, 28, 28, s1, p1);   // → p1[8][14][14]
        DBG(" [pool1 done]\n");

        // ---------- conv2: 输入 14×14×8 ----------
        for(int c=0;c<CN_C1;c++) for(int h=0;h<14;h++) for(int w=0;w<14;w++)
            feat_put(DAT_IN_BASE,14,14,c,h,w, f2h(p1[(c*14+h)*14+w]));
        build_weight_dram(CN_WQ2, /*CHIN*/CN_C1, /*CHOUT*/CN_C2);
        dcache_flush();
        DBG(" [c2 start]\n");
        run_conv(/*CHIN*/CN_C1, /*CHOUT*/CN_C2, 14, 14);
        DBG(" [c2 done]\n");
        dcache_invalidate();
        scale_pool_from_dram(CN_C2, 14, 14, s2, p2);   // → p2[16][7][7]
        DBG(" [pool2 done]\n");

        // ---------- flatten 7*7*16 → FC(→10) [CPU,FP16] → argmax ----------
        int FLAT=7*7*CN_C2;
        int best=0; float bestv=-1e30f;
        for(int co=0;co<10;co++){
            float acc=0.0f;
            for(int ci=0;ci<FLAT;ci++)
                acc += p2[ci]*wf[co*FLAT+ci];   // wf 已预解码,省每 MAC 的 h2f
            acc=fp16(acc);
            if(acc>bestv){bestv=acc;best=co;}
        }
        uart_puts("img "); print_dec(n);
        uart_puts(": pred="); print_dec(best);
        uart_puts(" truth="); print_dec(CN_TESTY[n]);
        uart_puts(best==CN_TESTY[n] ? " OK\n" : " X\n");
        if(best==CN_TESTY[n]) correct++;
    }
    uart_puts("==== CNN accuracy: "); print_dec(correct);
    uart_puts("/"); print_dec(CN_NTEST); uart_puts(" ====\n");
    for(;;){}
    return 0;
}
