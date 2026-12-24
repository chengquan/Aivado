// CPU 酷刑判别测试:在零时序违例 bit 上分辨【CPU 核逻辑 vs dcache】。
//   A 组:纯 ALU 链(xorshift+mul+andi/slli 地址算术式混合),全寄存器,热循环零访存
//        ——错了 = CPU 核(发射/写回/前递)定罪,dcache 无罪。
//   B 组:同链+强制栈溢出/重装(大量活跃变量)+周期性 dcache flush/invalidate
//        ——A 过 B 错 = dcache/访存路径定罪。
//   每组 8 个 nop 错位变体(0..14 个 nop 前导)扫不同指令对齐:双发射配对随对齐变,
//   变体×迭代拉大命中致命配对的覆盖面。金标准 = 同算法 Python 预算的常量。
//   任何变体 mismatch → 打变体号+got/exp。全过打 ALL-PASS。跑完回 loader(10 秒一轮)。
#include <stdint.h>
#include "../../soc.h"
#define REG32(b,o) (*(volatile uint32_t*)((uintptr_t)(b)+(o)))
static void uart_putc(char c){ while(REG32(UART_BASE,UART_STATUS)&UART_ST_TXFULL){} REG32(UART_BASE,UART_TX)=(unsigned char)c; }
static void uart_puts(const char*s){ while(*s){ if(*s=='\n')uart_putc('\r'); uart_putc(*s++);} }
static void print_hex32(unsigned v){ uart_puts("0x"); for(int i=28;i>=0;i-=4){int d=(v>>i)&0xf; uart_putc(d<10?('0'+d):('a'+d-10));} }
#define DRAIN() while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
void diag_trap(void){
    unsigned mc,me,mt;
    __asm__ volatile("csrr %0, mcause":"=r"(mc)); __asm__ volatile("csrr %0, mepc":"=r"(me)); __asm__ volatile("csrr %0, mtval":"=r"(mt));
    uart_puts("\n<<< TRAP! mcause="); print_hex32(mc); uart_puts(" mepc="); print_hex32(me); uart_puts(" mtval="); print_hex32(mt); uart_puts(" >>>\n"); DRAIN();
    ((void (*)(void))0x8F000000u)();   // 回 loader
    for(;;){ __asm__ volatile("wfi"); }
}
static void dcache_flush(void){ __asm__ volatile("csrw 0x3a0, zero":::"memory"); }
static void dcache_invalidate(void){ __asm__ volatile("csrw 0x3a2, zero":::"memory"); }

#define ITER 20000
// volatile 种子:阻止 GCC 常量折叠整条链
static volatile uint32_t S0=0x12345678u, S1=0x9abcdef0u, S2=0x5a5a5a5au;
// ---- A 组核心:纯 ALU 混合链(模拟 feat 地址算术的 srai/andi/slli + xorshift + mul)----
#define ALU_BODY(x,y,z) do{ \
    (x) ^= (x)<<13; (x) ^= (x)>>17; (x) ^= (x)<<5;            \
    (y)  = ((x)>>4)*50u + (((x)&15u)<<1) + (y)*2654435761u;   \
    (z) += ((y)>>7) ^ ((x)<<3); (x) += (z) ^ 0x9e3779b9u;     \
}while(0)
#define NOPS0
#define NOPS1  __asm__ volatile("nop");
#define NOPS2  NOPS1 NOPS1
#define NOPS4  NOPS2 NOPS2
#define NOPS6  NOPS4 NOPS2
#define NOPS8  NOPS4 NOPS4
#define NOPS10 NOPS8 NOPS2
#define NOPS12 NOPS8 NOPS4
#define NOPS14 NOPS8 NOPS6
#define MKA(K,NP) static uint32_t __attribute__((noinline,aligned(64))) chainA##K(void){ \
    NP uint32_t x=S0,y=S1,z=S2;                                \
    for(int i=0;i<ITER;i++){ ALU_BODY(x,y,z); }               \
    return x^y^z; }
MKA(0,NOPS0) MKA(1,NOPS1) MKA(2,NOPS2) MKA(3,NOPS4)
MKA(4,NOPS6) MKA(5,NOPS8) MKA(6,NOPS10) MKA(7,NOPS12)

// ---- B 组核心:同链 + 12 个活跃变量逼栈溢出 + 周期 cache 维护 ----
#define MKB(K,NP) static uint32_t __attribute__((noinline,aligned(64))) chainB##K(void){ \
    NP uint32_t x=S0,y=S1,z=S2;                                \
    uint32_t a0=1,a1=2,a2=3,a3=4,a4=5,a5=6,a6=7,a7=8,a8=9;    \
    for(int i=0;i<ITER;i++){                                   \
        ALU_BODY(x,y,z);                                       \
        a0+=x; a1^=y; a2+=z; a3^=a0; a4+=a1; a5^=a2;          \
        a6+=a3^a4; a7^=a5+a6; a8+=a7;                          \
        if((i&1023)==0){ dcache_flush(); dcache_invalidate(); }\
    }                                                          \
    return x^y^z^a0^a1^a2^a3^a4^a5^a6^a7^a8; }
MKB(0,NOPS0) MKB(1,NOPS1) MKB(2,NOPS2) MKB(3,NOPS4)
MKB(4,NOPS6) MKB(5,NOPS8) MKB(6,NOPS10) MKB(7,NOPS14)

// 金标准(gen_torture_golden.py 同算法预算;先烧一次拿板上值亦可自举——见脚本)
#ifndef GOLD_A
#define GOLD_A 0u   // 占位:构建时 -DGOLD_A=0x...(Python 预算)
#define GOLD_B 0u
#endif

// ==== D 组:裸 invalidate 悬顶(不 flush!)+ 活跃栈溢出 ====
//   若 0x3a2 invalidate=纯丢弃脏行,则溢出在栈上的活变量/保存的 ra 会被抹掉
//   → 数据错/PC 飞。B 组成对 flush+invalidate 故安全;本组只 invalidate。
#define MKD(K,NP) static uint32_t __attribute__((noinline,aligned(64))) chainD##K(void){ \
    NP uint32_t x=S0,y=S1,z=S2;                                \
    uint32_t a0=1,a1=2,a2=3,a3=4,a4=5,a5=6,a6=7,a7=8,a8=9;    \
    for(int i=0;i<ITER;i++){                                   \
        ALU_BODY(x,y,z);                                       \
        a0+=x; a1^=y; a2+=z; a3^=a0; a4+=a1; a5^=a2;          \
        a6+=a3^a4; a7^=a5+a6; a8+=a7;                          \
        if((i&255)==0){ dcache_invalidate(); }                 \
    }                                                          \
    return x^y^z^a0^a1^a2^a3^a4^a5^a6^a7^a8; }
MKD(0,NOPS0) MKD(1,NOPS1) MKD(2,NOPS2) MKD(3,NOPS4)
MKD(4,NOPS6) MKD(5,NOPS8) MKD(6,NOPS10) MKD(7,NOPS14)
void torture_d(void){
    uart_puts("[D 裸invalidate悬顶] exp="); print_hex32(GOLD_B); uart_puts("\n"); DRAIN();
    typedef uint32_t (*f)(void);
    f fd[8]={chainD0,chainD1,chainD2,chainD3,chainD4,chainD5,chainD6,chainD7};
    int bad=0;
    for(int k=0;k<8;k++){ uint32_t r=fd[k]();
        uart_puts("  D"); uart_putc('0'+k); uart_puts("=");
        print_hex32(r); uart_puts(r==GOLD_B?" OK\n":" ★MISMATCH!\n"); DRAIN();
        if(r!=GOLD_B) bad=1; }
    uart_puts(bad? "==== D错:invalidate丢弃脏行定罪(栈数据被抹) ====\n"
                 : "==== D过 ====\n"); DRAIN();
}

typedef uint32_t (*fn_t)(void);
int main(void){
    uart_puts("\n==== CPU_TORTURE(判别 核 vs dcache)====\n"); DRAIN();
    fn_t fa[8]={chainA0,chainA1,chainA2,chainA3,chainA4,chainA5,chainA6,chainA7};
    fn_t fb[8]={chainB0,chainB1,chainB2,chainB3,chainB4,chainB5,chainB6,chainB7};
    int bad=0;
    uart_puts("[A 纯ALU] exp="); print_hex32(GOLD_A); uart_puts("\n");
    for(int k=0;k<8;k++){ uint32_t r=fa[k]();
        uart_puts("  A"); uart_putc('0'+k); uart_puts("=");
        print_hex32(r); uart_puts(r==GOLD_A?" OK\n":" ★MISMATCH!\n"); DRAIN();
        if(r!=GOLD_A) bad|=1; }
    uart_puts("[B 溢出+cache] exp="); print_hex32(GOLD_B); uart_puts("\n");
    for(int k=0;k<8;k++){ uint32_t r=fb[k]();
        uart_puts("  B"); uart_putc('0'+k); uart_puts("=");
        print_hex32(r); uart_puts(r==GOLD_B?" OK\n":" ★MISMATCH!\n"); DRAIN();
        if(r!=GOLD_B) bad|=2; }
    torture_c();
    torture_d();
    uart_puts(bad==0?"==== ALL-PASS(A/B) ====\n":
              bad==1?"==== A错(核定罪,dcache无罪) ====\n":
              bad==2?"==== 仅B错(dcache/访存定罪) ====\n":
                     "==== A+B都错(核定罪) ====\n"); DRAIN();
    ((void (*)(void))0x8F000000u)();   // 回 loader
    for(;;){ __asm__ volatile("wfi"); }
}

// ==== C 组:CPU 算链 + 引擎后台 DMA 狂刷(总线争抢判别)====
//   一次 multitile 派发让 matrix 引擎连续流 ~2MB 权重(垃圾数据,只要 DMA 流量);
//   CPU 不等 done,并发跑纯 ALU 链(金标准同 A)。链错 = 争抢下 CPU/dcache 被污染
//   (读响应错路/仲裁错误);A/B 全过时纯 CPU 原因已排除,C 组才有判别意义。
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
static void engine_bg_kick(void){
    // multitile F2W:ntile=255,cin=256,T=1 → 权重流 255*256*32B≈2MB(垃圾 DRAM @0x82000000)
    GEMM_WR(WT_BASE, 0x82000000u); GEMM_WR(ACT_BASE, 0x80100000u);
    GEMM_WR(ACT_HSTRIDE, 0); GEMM_WR(ACT_GSTRIDE, 32);
    GEMM_WR(OUT_BASE, 0x80F00000u); GEMM_WR(OUT_HSTRIDE, 32); GEMM_WR(OUT_GSTRIDE, 32);
    GEMM_WR(WT_HSTRIDE, 32*256); GEMM_WR(WT_GSTRIDE, 32*256);
    GEMM_WR(N, 16); GEMM_WR(K, 256); GEMM_WR(M, 1);
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, 0xFF); GEMM_WR(POST, 0); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);
}
static uint32_t __attribute__((noinline,aligned(64))) chainC(void){
    uint32_t x=S0,y=S1,z=S2;
    for(int i=0;i<ITER;i++){ ALU_BODY(x,y,z); }
    return x^y^z;
}
void torture_c(void){
    uart_puts("[C 引擎并发] exp="); print_hex32(GOLD_A); uart_puts("\n"); DRAIN();
    int bad=0;
    for(int r=0;r<8;r++){
        engine_bg_kick();                    // 引擎开始狂读 DRAM
        uint32_t v=chainC();                 // 同时 CPU 算链(不等 done)
        int to=20000000; while(GEMM_DONE()!=1 && --to>0){}   // 收尾等 done(防叠加派发)
        uart_puts("  C"); uart_putc('0'+r); uart_puts("=");
        print_hex32(v); uart_puts(v==GOLD_A? " OK":" ★MISMATCH!");
        uart_puts(to>0?"\n":" (eng-TO)\n"); DRAIN();
        if(v!=GOLD_A) bad=1;
    }
    uart_puts(bad? "==== C错:总线争抢定罪(读响应错路/仲裁) ====\n"
                 : "==== C过:争抢也无罪,嫌疑再收窄 ====\n"); DRAIN();
}
