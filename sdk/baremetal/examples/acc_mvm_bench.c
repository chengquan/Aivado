// 量 MVM 在不同规模下的真实算力(MAC/cycle),用来判断真实 DiT 要跑多久。
// 为什么要这个:小规模下固定开销(配 CSR+启动+DMA 起步)占大头,
//   直接外推会严重高估耗时。必须实测"规模→利用率"曲线。
#include "../bm.h"
#ifndef TOUT
#define TOUT 16
#endif
#define PIX (TOUT*2)
/* 窗口号取自 acc_addr_map.h(默认 = 交付 SoC 的地址表;导出工程里是它自己的那份)。
   在 ts 2 算子布局的 bit 上编时加 -DACC_WIN_GEMM=0u(pre-B4 布局里叫 ACC_WIN_MATRIX)。 */
#include "acc_addr_map.h"
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
static inline uint32_t rdcyc(void){ uint32_t c; __asm__ volatile("csrr %0, 0xc00":"=r"(c)); return c; }
static void print_dec(int v){ if(v<0){uart_putc('-');v=-v;} int d=1; while(v/d>=10)d*=10; while(d){uart_putc('0'+(v/d)%10); d/=10;} }

#define A_W  0x84400000u
#define A_I  0x85000000u
#define A_O  0x85400000u
#define TO_POLL 20000000

static int tile(uint32_t wt,uint32_t in,uint32_t out,int T,int cin,int cout){
    int cin_dt=(cin+TOUT-1)/TOUT, cout_dt=(cout+TOUT-1)/TOUT;
    GEMM_WR(WT_BASE, wt); GEMM_WR(ACT_BASE, in);
    GEMM_WR(ACT_HSTRIDE, PIX*T*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*T);
    GEMM_WR(OUT_BASE, out); GEMM_WR(OUT_HSTRIDE, PIX*T*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*T);
    GEMM_WR(WT_HSTRIDE, PIX*cin*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin);
    GEMM_WR(N, cout); GEMM_WR(K, cin); GEMM_WR(M, T);
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, 1); GEMM_WR(POST, 0); GEMM_WR(BIAS_BASE, 0);
    GEMM_WR(FMT, ACC_FMT_WORD(GEMM_FMT_FP16, GEMM_FMT_FP16, GEMM_FMT_FP16)); GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t r=0; while(r!=1&&--to>0) r=GEMM_DONE();
    uart_putc('\0'); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    return to>0?0:1;
}
// 聚合派发:一次配置让引擎自循环 ntile 个 tile(head_cfg 高低字节=ntile)。
//   照 acc_tinystories.c 的 mvm_f2w_multitile。对比逐 tile 派发能看出
//   "每 tile 重配 CSR+重启 DMA" 到底吃掉多少带宽。
static int multitile(uint32_t wt,uint32_t in,uint32_t out,int T,int cin,int cin_pad,int ntile){
    uint32_t head_cfg=(0u<<16)|((unsigned)ntile<<8)|(unsigned)ntile;
    GEMM_WR(WT_BASE, wt); GEMM_WR(ACT_BASE, in);
    GEMM_WR(ACT_HSTRIDE, 0);              // in surface=0 -> 所有 tile 共享同一输入
    GEMM_WR(ACT_GSTRIDE, PIX*T);
    GEMM_WR(OUT_BASE, out); GEMM_WR(OUT_HSTRIDE, PIX*T); GEMM_WR(OUT_GSTRIDE, PIX*T);
    GEMM_WR(WT_HSTRIDE, PIX*cin_pad); GEMM_WR(WT_GSTRIDE, PIX*cin_pad);
    GEMM_WR(N, TOUT); GEMM_WR(K, cin); GEMM_WR(M, T);
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_WR(FMT, ACC_FMT_WORD(GEMM_FMT_FP16, GEMM_FMT_FP16, GEMM_FMT_FP16)); GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t r=0; while(r!=1&&--to>0) r=GEMM_DONE();
    uart_putc('\0'); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    return to>0?0:1;
}
static uint32_t bench_mt(int T,int cin,int cout){
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
    int total=cout/TOUT; if(total>255) total=255;
    uint32_t t0=rdcyc();
    if(multitile(A_W,A_I,A_O,T,cin,cin_pad,total)) return 0;
    return rdcyc()-t0;
}
static uint32_t bench(int T,int cin,int cout){
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
    uint32_t t0=rdcyc();
    for(int co0=0; co0<cout; co0+=TOUT){
        int cb=cout-co0; if(cb>TOUT) cb=TOUT;
        if(tile(A_W+(unsigned)(co0/TOUT)*cin_pad*PIX, A_I,
                A_O+(unsigned)(co0/TOUT)*T*PIX, T, cin, cb)) return 0;
    }
    return rdcyc()-t0;
}
int main(void){
    uart_puts("\n=== MVM 规模-算力曲线 ===\n");
    // 填点数据(值不重要,量的是时间)
    for(unsigned o=0;o<0x200000;o+=4) *(volatile uint32_t*)(A_W+o)=0x3C003C00u;
    for(unsigned o=0;o<0x40000;o+=4)  *(volatile uint32_t*)(A_I+o)=0x3C003C00u;
    dcache_flush();
    struct { int T,cin,cout; } cs[] = {
        {8,64,128}, {16,128,256}, {32,128,256}, {49,256,512},
        {49,512,512}, {49,256,1024},
    };
    uart_puts("   T  cin cout | 逐tile cyc | 聚合 cyc | 提速\n");
    for(unsigned i=0;i<sizeof(cs)/sizeof(cs[0]);i++){
        uint32_t c=bench(cs[i].T,cs[i].cin,cs[i].cout);
        uint32_t cm=bench_mt(cs[i].T,cs[i].cin,cs[i].cout);
        uart_puts("  "); print_dec(cs[i].T); uart_puts("  ");
        print_dec(cs[i].cin); uart_puts("  "); print_dec(cs[i].cout);
        uart_puts(" | ");
        if(!c){ uart_puts("TIMEOUT\n"); continue; }
        print_dec((int)c); uart_puts(" | ");
        if(!cm){ uart_puts("MT-TIMEOUT\n"); continue; }
        print_dec((int)cm); uart_puts(" | ");
        unsigned sp100=(unsigned)((unsigned long long)c*100ULL/cm);
        print_dec((int)(sp100/100)); uart_putc('.');
        print_dec((int)(sp100%100)); uart_puts("x");
        unsigned long long mac=(unsigned long long)cs[i].T*cs[i].cin*cs[i].cout;
        unsigned mpc=(unsigned)(mac/cm);
        uart_puts("  MT="); print_dec((int)mpc); uart_puts(" MAC/cyc\n");
    }
    // 连续 5 次同配置:排除冷启动/首次 DMA 起步的影响。
    //   若 5 次耗时一致 => 稳态带宽就是这么多(没有缓存复用),
    //   若第 1 次明显慢 => 单次测量含冷启动开销。
    uart_puts("\n  连续 5 次 (T=49 cin=512 cout=512) 聚合派发:\n");
    for(int k=0;k<5;k++){
        uint32_t c=bench_mt(49,512,512);
        uart_puts("    #"); print_dec(k); uart_puts(": "); print_dec((int)c);
        uart_puts(" cyc  "); print_dec((int)(524288ULL*50/c)); uart_puts(" MB/s\n");
    }
    // 判定"输入是否每 tile 重读":固定权重量,只改 cin/cout 比例。
    //   若输入重读成立,cin 大时(输入大)总搬运涨得更快。
    //   两组权重字节相同(512KB),但输入搬运量差 4 倍。
    uart_puts("\n  等权重量对比(均 512KB 权重):\n");
    { uint32_t a=bench_mt(49,1024,256);   // 输入 49*1024*2*16tile = 1.6MB
      uint32_t b=bench_mt(49,256,1024);   // 输入 49*256*2*64tile  = 1.6MB
      uart_puts("    cin=1024 cout= 256: "); print_dec((int)a); uart_puts(" cyc\n");
      uart_puts("    cin= 256 cout=1024: "); print_dec((int)b); uart_puts(" cyc\n");
      uart_puts("    -> 若输入重读成立,两者应接近\n"); }
    { uint32_t a=bench_mt(8,512,512);     // T 小 -> 输入小
      uint32_t b=bench_mt(49,512,512);    // T 大 -> 输入大 6 倍
      uart_puts("    T= 8 cin=512 cout=512: "); print_dec((int)a); uart_puts(" cyc\n");
      uart_puts("    T=49 cin=512 cout=512: "); print_dec((int)b); uart_puts(" cyc\n");
      uart_puts("    -> 权重相同,只有输入量差 6x;差多少就是输入的份额\n"); }
    // 试探 head_cfg 的 Feature_Head/Weight_Head 比例:
    //   RTL 里 shared_weight = Feature_Head > Weight_Head(但该信号未被使用)。
    //   若 FeatureHead_div_WtHead 能让"多个 feature head 共享一份权重",
    //   反过来说明不存在"多个 weight tile 共享一份输入"的路径。
    //   这里实测 ratio 字段(head_cfg[23:16])对耗时的影响。
    uart_puts("\n  head_cfg ratio 试探 (T=49 cin=512 cout=512):\n");
    for(int ratio=0; ratio<3; ratio++){
        int cin_pad=512, ntile=512/TOUT; if(ntile>255) ntile=255;
        uint32_t hc=((unsigned)ratio<<16)|((unsigned)ntile<<8)|(unsigned)ntile;
        uint32_t t0=rdcyc();
        GEMM_WR(WT_BASE, A_W); GEMM_WR(ACT_BASE, A_I); GEMM_WR(ACT_HSTRIDE, 0); GEMM_WR(ACT_GSTRIDE, PIX*49);
        GEMM_WR(OUT_BASE, A_O); GEMM_WR(OUT_HSTRIDE, PIX*49); GEMM_WR(OUT_GSTRIDE, PIX*49);
        GEMM_WR(WT_HSTRIDE, PIX*cin_pad); GEMM_WR(WT_GSTRIDE, PIX*cin_pad);
        GEMM_WR(N, TOUT); GEMM_WR(K, 512); GEMM_WR(M, 49);
        GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, hc) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, hc >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, hc >> 24) | ACC_FLD(GEMM_BIAS_EN, hc >> 25)); GEMM_WR(BIAS_BASE, 0);
        GEMM_WR(FMT, ACC_FMT_WORD(GEMM_FMT_FP16, GEMM_FMT_FP16, GEMM_FMT_FP16)); GEMM_START(GEMM_SUBFUNC_AW);
        int to=TO_POLL; uint32_t r=0; while(r!=1&&--to>0) r=GEMM_DONE();
        uart_putc('\0'); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
        uint32_t c=rdcyc()-t0;
        uart_puts("    ratio="); print_dec(ratio); uart_puts(": ");
        if(to<=0) uart_puts("TIMEOUT\n");
        else { print_dec((int)c); uart_puts(" cyc\n"); }
    }
    // 找 7x 气泡的来源:固定总 MAC,只改 cin(reduction 深度)。
    //   若气泡来自"每 tile 重载权重缓存",cin 小时 tile 多、重载多 -> 更慢。
    //   若来自"阵列流水线填充",cin 小时每 tile 的流水线更填不满 -> 也更慢。
    //   两者可由 "cyc 是否正比于 tile 数" 区分。
    uart_puts("\n  固定 MAC 量,改 cin/cout 形状 (T=49, MAC=49*512*512):\n");
    { struct { int ci,co; } sh[] = {{128,2048},{256,1024},{512,512},{1024,256},{2048,128}};
      for(unsigned i=0;i<sizeof(sh)/sizeof(sh[0]);i++){
        uint32_t c=bench_mt(49,sh[i].ci,sh[i].co);
        uart_puts("    cin="); print_dec(sh[i].ci);
        uart_puts(" cout="); print_dec(sh[i].co);
        uart_puts(" ntile="); print_dec(sh[i].co/TOUT);
        uart_puts(": ");
        if(!c) uart_puts("TIMEOUT\n");
        else { print_dec((int)c); uart_puts(" cyc  每tile "); print_dec((int)(c/(sh[i].co/TOUT))); uart_puts("\n"); }
      } }
    // 决定性实验:固定 T,只改权重字节数(cin*cout),看耗时是否严格正比。
    //   上一组"固定 MAC 改形状"的五个配置权重字节都是 512KB,分不出耗时由 MAC
    //   还是权重字节决定;这一组把两者分开。
    uart_puts("\n  固定 T=49,改权重字节数:\n");
    { struct { int ci,co; } wv[] = {{256,256},{256,512},{512,512},{512,1024}};
      for(unsigned i=0;i<sizeof(wv)/sizeof(wv[0]);i++){
        uint32_t c=bench_mt(49,wv[i].ci,wv[i].co);
        int wb=wv[i].ci*wv[i].co*2;
        uart_puts("    cin="); print_dec(wv[i].ci);
        uart_puts(" cout="); print_dec(wv[i].co);
        uart_puts(" 权重"); print_dec(wb/1024); uart_puts("KB: ");
        if(!c) uart_puts("TIMEOUT\n");
        else { print_dec((int)c); uart_puts(" cyc  ");
               print_dec((int)((unsigned long long)wb*50/c)); uart_puts(" MB/s\n"); }
      } }
    // 决定性:固定权重 512KB,只改 T。
    //   若权重带宽随 T 变 -> 权重被【计算速率】限流(每行权重要陪 T 行输入)
    //   若权重带宽不随 T 变 -> 是纯 DMA 通路瓶颈
    uart_puts("\n  固定权重 512KB(cin=512 cout=512),只改 T:\n");
    { int Ts[]={4,8,16,32,49};
      for(unsigned i=0;i<sizeof(Ts)/sizeof(Ts[0]);i++){
        uint32_t c=bench_mt(Ts[i],512,512);
        uart_puts("    T="); print_dec(Ts[i]); uart_puts(": ");
        if(!c) uart_puts("TIMEOUT\n");
        else { print_dec((int)c); uart_puts(" cyc  权重带宽 ");
               print_dec((int)(524288ULL*50/c)); uart_puts(" MB/s  每T行 ");
               print_dec((int)(c/Ts[i])); uart_puts(" cyc\n"); }
      } }
    // 量"每行 T 的增量拍数"随规模怎么变(B 系数)。
    //   理论每行 = cin*cout/(TOUT*TOUT)。看比值是否恒定 5.4x。
    uart_puts("\n  每行 T 的增量拍数 (取 T=32 与 T=48 差分):\n");
    { struct { int ci,co; } sh[]={{256,256},{512,512},{256,1024},{1024,256}};
      for(unsigned i=0;i<sizeof(sh)/sizeof(sh[0]);i++){
        uint32_t a=bench_mt(32,sh[i].ci,sh[i].co);
        uint32_t b=bench_mt(48,sh[i].ci,sh[i].co);
        if(!a||!b){ uart_puts("    TIMEOUT\n"); continue; }
        int per=(int)((b-a)/16);
        int ideal=sh[i].ci*sh[i].co/(TOUT*TOUT);
        uart_puts("    cin="); print_dec(sh[i].ci);
        uart_puts(" cout="); print_dec(sh[i].co);
        uart_puts(": 每行 "); print_dec(per);
        uart_puts(" cyc,理论 "); print_dec(ideal);
        uart_puts(" -> "); print_dec(per*100/ideal); uart_puts("%\n");
      } }
    // INT4 权重是否真能提速?
    //   模型预测只有 1.16x(因为计算 613ms 远大于搬运 141ms)。
    //   INT4 blob 布局:每 input-group(128 chin)= 1 个 scale beat + 32 个 int4 beat = 33 beats。
    //   Reg12 = cin(硬件自己推 (cin/128)*33 个 beat),head_cfg bit26 = int4_en。
    uart_puts("\n  INT4 vs FP16 (T=49 cin=512 cout=512):\n");
    { uint32_t cf=bench_mt(49,512,512);
      uart_puts("    FP16: "); print_dec((int)cf); uart_puts(" cyc\n");
      int ntile=512/TOUT, ngf=512/128, wt_grp=ngf*33;
      uint32_t hc=((unsigned)ntile<<8)|(unsigned)ntile; hc|=(1u<<26);
      uint32_t t0=rdcyc();
      GEMM_WR(WT_BASE, A_W); GEMM_WR(ACT_BASE, A_I); GEMM_WR(ACT_HSTRIDE, 0); GEMM_WR(ACT_GSTRIDE, PIX*49);
      GEMM_WR(OUT_BASE, A_O); GEMM_WR(OUT_HSTRIDE, PIX*49); GEMM_WR(OUT_GSTRIDE, PIX*49);
      GEMM_WR(WT_HSTRIDE, PIX*wt_grp); GEMM_WR(WT_GSTRIDE, PIX*wt_grp);
      GEMM_WR(N, TOUT); GEMM_WR(K, 512); GEMM_WR(M, 49);
      GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, hc) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, hc >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, hc >> 24) | ACC_FLD(GEMM_BIAS_EN, hc >> 25)); GEMM_WR(BIAS_BASE, 0);
      GEMM_WR(FMT, ACC_FMT_WORD(GEMM_FMT_FP16, GEMM_FMT_INT4, GEMM_FMT_FP16)); GEMM_START(GEMM_SUBFUNC_AW);
      int to=TO_POLL; uint32_t r=0; while(r!=1&&--to>0) r=GEMM_DONE();
      uart_putc('\0'); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
      uint32_t ci=rdcyc()-t0;
      uart_puts("    INT4: ");
      if(to<=0) uart_puts("TIMEOUT\n");
      else { print_dec((int)ci); uart_puts(" cyc  提速 ");
             print_dec((int)((unsigned long long)cf*100/ci)); uart_puts("%\n"); } }
    uart_puts("BENCH DONE\n");
    while(1);
}
