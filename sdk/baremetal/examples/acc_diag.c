//-----------------------------------------------------------------
// acc_diag.c —— 板级加速器数据通路多段诊断(定位 Genesys2 上 MNIST 输出恒 0)
//
//   A) CPU→DDR 往返(验 flush/总线)
//   C) 1×1 FC 16ch 对角权重      → 期望 out[co]=co+1(参照用例)
//   D) 28×28 k3 p1(=conv1 真形态) → 角=1 其余=2(已知失败形态:行0全零,错 10976)
//      +失败地图:逐通道错数/逐行错数(ch0)/原始字节/输入完好回读
//   E) 28×28 k1 无填充           → 全=2(二分:尺寸 vs 填充)
//   F) 8×8  k3 p1                → 角=1 其余=2(二分:小尺寸+填充)
//-----------------------------------------------------------------
#include "../bm.h"

typedef signed char i8;
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

#define D_IN   0x80100000u
#define D_WT   0x80300000u
#define D_OUT  0x80500000u

static void print_dec(int v){
    char b[12]; int i=0; if(v==0){uart_putc('0');return;}
    if(v<0){uart_putc('-');v=-v;}
    while(v){b[i++]='0'+v%10;v/=10;}
    while(i)uart_putc(b[--i]);
}
static void print_hex8(unsigned char v){
    const char h[]="0123456789ABCDEF";
    uart_putc(h[v>>4]); uart_putc(h[v&15]); uart_putc(' ');
}
static void dumpn(uint32_t a,int n){ for(int i=0;i<n;i++) print_hex8(*(volatile unsigned char*)(a+i)); uart_puts("\n"); }

// 跑一次 convint8:H×W,K(1或3,p=K/2),CHIN=1(pad16),CHOUT=16,输入全8,权重 chin0=wv
static void run_conv(int H,int W,int K,int wv){
    for(int h=0;h<H;h++) for(int w=0;w<W;w++)
        *(volatile i8*)(D_IN + (unsigned)(h*W+w)*8u) = (i8)8;
    {   volatile i8 *wt=(volatile i8*)D_WT; unsigned addr=0;
        for(int cog=0;cog<2;cog++)
         for(int y=0;y<K;y++) for(int x=0;x<K;x++)
          for(int tout=0;tout<8;tout++)
           for(int tio=0;tio<2;tio++){
               for(int lane=0;lane<8;lane++){
                   int chin=tio*8+lane;
                   wt[addr+lane] = (chin==0)? (i8)wv : (i8)0;
               }
               addr+=8;
           }
    }
    for(int i=0;i<H*W*16;i++) *(volatile unsigned char*)(D_OUT+i) = 0xA5;
    dcache_flush();
    int P=K/2;
    CONVI8_WR(CHIN, 16); CONVI8_WR(WIN, W); CONVI8_WR(HIN, H); CONVI8_WR(WOUT, W); CONVI8_WR(HOUT, H);
    CONVI8_WR(CHOUT, 16); CONVI8_WR(EFFECT_PIXEL, W*H);
    CONVI8_WR(IN_BASE, D_IN); CONVI8_WR(WT_BASE, D_WT); CONVI8_WR(WT_SIZE_BITS, K*K*16*16*8); CONVI8_WR(OUT_BASE, D_OUT);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0);
    CONVI8_WR(ACT, (1u)|(8u<<2));
    
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, P) | ACC_FLD(CONVI8_PX, P)); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, K) | ACC_FLD(CONVI8_KY, K));
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);
    CONVI8_WR(IN_SURFACE_STRIDE, 8*W*H); CONVI8_WR(IN_LINE_STRIDE, 8*W);
    CONVI8_WR(OUT_SURFACE_STRIDE, 8*W*H); CONVI8_WR(OUT_LINE_STRIDE, 8*W);
    CONVI8_WR(LAUNCH, 0x11F); CONVI8_START(CONVI8_SUBFUNC_CONV);
    int to=3000000; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=CONVI8_DONE();
    uart_puts(to>0? " done":" TIMEOUT");
    dcache_invalidate();
}
// 期望:K=1 → 全 wv*8+128>>8;K=3 → 角/边/内 按 tap 数
static unsigned char expv(int H,int W,int K,int wv,int h,int w){
    int taps;
    if(K==1) taps=1;
    else{
        int ty=3-((h==0)+(h==H-1)), tx=3-((w==0)+(w==W-1));
        taps=ty*tx;
    }
    int v=(taps*8*wv+128)>>8;
    if(v<0)v=0; if(v>127)v=127;
    return (unsigned char)v;
}
static int check_conv(int H,int W,int K,int wv,int show_map){
    int bad=0;
    int co_bad[16]; for(int i=0;i<16;i++)co_bad[i]=0;
    for(int co=0;co<16;co++) for(int h=0;h<H;h++) for(int w=0;w<W;w++){
        unsigned a = D_OUT + ((unsigned)(co/8)*(unsigned)(H*W) + (unsigned)(h*W+w))*8u + (unsigned)(co%8);
        if(*(volatile unsigned char*)a != expv(H,W,K,wv,h,w)){ bad++; co_bad[co]++; }
    }
    uart_puts(" 错点="); print_dec(bad); uart_puts("\n");
    if(bad && show_map){
        uart_puts("   逐通道错数: ");
        for(int co=0;co<16;co++){ print_dec(co_bad[co]); uart_putc(' '); }
        uart_puts("\n   ch0逐行错数: ");
        for(int h=0;h<H;h++){
            int rb=0;
            for(int w=0;w<W;w++){
                unsigned a=D_OUT+((unsigned)(h*W+w))*8u;
                if(*(volatile unsigned char*)a != expv(H,W,K,wv,h,w)) rb++;
            }
            print_dec(rb); uart_putc(' ');
        }
        uart_puts("\n   OUT原始[0..31]: "); dumpn(D_OUT,32);
        uart_puts("   OUT行14(ch0×16px): ");
        for(int w=0;w<16;w++) print_hex8(*(volatile unsigned char*)(D_OUT+(unsigned)(14*W+w)*8u));
        uart_puts("\n   IN回读行0(ch0×8px): ");
        for(int w=0;w<8;w++) print_hex8(*(volatile unsigned char*)(D_IN+(unsigned)(w)*8u));
        uart_puts("\n");
    }
    return bad;
}

int main(void){
    uart_puts("\n==== ACC DIAG v3 (convint8 win1) ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    // ---- A ----
    for(int i=0;i<64;i++) *(volatile unsigned char*)(D_IN+0x8000+i) = (unsigned char)(i^0x5A);
    dcache_flush(); dcache_invalidate();
    int a_bad=0;
    for(int i=0;i<64;i++) if(*(volatile unsigned char*)(D_IN+0x8000+i)!=(unsigned char)(i^0x5A)) a_bad++;
    uart_puts("A) CPU-DDR: "); uart_puts(a_bad? "FAIL\n":"PASS\n");

    // ---- C) 1×1 FC 对角(参照用例)----
    for(int ci=0;ci<16;ci++) *(volatile i8*)(D_IN+ci) = (i8)((ci+1)*4);
    {   volatile i8 *wt=(volatile i8*)D_WT; unsigned addr=0;
        for(int cog=0;cog<2;cog++)
         for(int tout=0;tout<8;tout++)
          for(int tio=0;tio<2;tio++){
              for(int lane=0;lane<8;lane++){
                  int chin=tio*8+lane, gco=cog*8+tout;
                  wt[addr+lane] = (gco==chin)? (i8)64 : (i8)0;
              }
              addr+=8;
          }
    }
    for(int i=0;i<64;i++) *(volatile unsigned char*)(D_OUT+i) = 0xA5;
    dcache_flush();
    CONVI8_WR(CHIN, 16); CONVI8_WR(WIN, 1); CONVI8_WR(HIN, 1); CONVI8_WR(WOUT, 1); CONVI8_WR(HOUT, 1);
    CONVI8_WR(CHOUT, 16); CONVI8_WR(EFFECT_PIXEL, 1);
    CONVI8_WR(IN_BASE, D_IN); CONVI8_WR(WT_BASE, D_WT); CONVI8_WR(WT_SIZE_BITS, 1*1*16*16*8); CONVI8_WR(OUT_BASE, D_OUT);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0); CONVI8_WR(ACT, (1u)|(8u<<2));
    CONVI8_WR(PAD, 0); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, 0x101);
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);
    CONVI8_WR(IN_SURFACE_STRIDE, 8); CONVI8_WR(IN_LINE_STRIDE, 8); CONVI8_WR(OUT_SURFACE_STRIDE, 8); CONVI8_WR(OUT_LINE_STRIDE, 8);
    CONVI8_WR(LAUNCH, 0x11F); CONVI8_START(CONVI8_SUBFUNC_CONV);
    { int to=3000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=CONVI8_DONE();
      uart_puts("C) 1x1 FC:"); uart_puts(to>0?" done":" TIMEOUT"); }
    dcache_invalidate();
    { int cb=0; for(int co=0;co<16;co++) if(*(volatile unsigned char*)(D_OUT+co)!=(unsigned char)(co+1)) cb++;
      uart_puts(" 错点="); print_dec(cb); uart_puts(cb? " FAIL\n":" PASS\n"); }

    // ---- D) 28×28 k3(conv1 真形态,带失败地图)----
    uart_puts("D) 28x28 k3:");
    run_conv(28,28,3,8);
    int d_bad = check_conv(28,28,3,8,1);

    // ---- E) 28×28 k1(同尺寸无填充)----
    uart_puts("E) 28x28 k1:");
    run_conv(28,28,1,64);
    int e_bad = check_conv(28,28,1,64,1);

    // ---- F) 8×8 k3(小尺寸带填充)----
    uart_puts("F) 8x8  k3:");
    run_conv(8,8,3,8);
    int f_bad = check_conv(8,8,3,8,1);

    uart_puts((d_bad||e_bad||f_bad)? "==== DIAG v3: FAIL ====\n" : "==== DIAG v3: ALL PASS ====\n");
    sim_exit((d_bad||e_bad||f_bad)? 1u:0u);
    for(;;){}
    return 0;
}
