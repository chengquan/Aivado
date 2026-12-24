// gen_gelu_new_lut.c —— 生成 gelu_new_lut.hex:GPT-2 bit 的 elem 查表(mode 3,ELEM_GELU + ELEM_GELU_NEW)的内容。
//   65536 行,第 i 行 = f2h(gelu_scalar(h2f(i))),4 位小写十六进制。与 sdk/baremetal/examples/acc_gpt2.c 启动时
//   gelu_lut_init() 在板上 CPU 建的那张表逐项相同 —— 下面五个函数是从 acc_gpt2.c 原样拷来的(f2h / h2f 在第 106 行起,
//   cpu_expf / cpu_tanh / gelu_scalar 在第 353 行起);改了那边要同步这里。
//   板上核对:acc_gpt2 带 -DGELU_HW_SELFTEST 编译,把 65536 个输入全部送进硬件查表,与 CPU 那张表逐项比。
//   编法(单精度、不合并乘加,与 rv32 软浮点同一套 IEEE 单精度运算):
//     gcc -O0 -ffp-contract=off -fno-fast-math -o /tmp/gen_gelu gen_gelu_new_lut.c && /tmp/gen_gelu > gelu_new_lut.hex
#include <stdint.h>
#include <stdio.h>
typedef uint16_t u16;

// ---- FP16 <-> float (CPU side) ----(acc_gpt2.c 原样)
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
// ---- tanh WITHOUT libm(acc_gpt2.c 原样)----
static float cpu_expf(float x){
    if(x> 30.0f) x= 30.0f;
    if(x<-30.0f) x=-30.0f;
    const float LOG2E=1.4426950408889634f, LN2=0.6931471805599453f;
    float kf=x*LOG2E;
    int n=(int)(kf>=0.0f ? kf+0.5f : kf-0.5f);
    float r=x-(float)n*LN2;
    float er=1.0f + r*(1.0f + r*(0.5f + r*(0.16666667f + r*(0.041666668f + r*0.0083333338f))));
    union{ float f; uint32_t u; } p;
    int e2=n+127;
    if(e2<=0)  return 0.0f;
    if(e2>=255)return 3.0e38f;
    p.u=(uint32_t)e2<<23;
    return er*p.f;
}
static float cpu_tanh(float x){
    if(x> 9.0f) return  1.0f;
    if(x<-9.0f) return -1.0f;
    float e=cpu_expf(2.0f*x);
    return (e-1.0f)/(e+1.0f);
}
static float gelu_scalar(float x){
    float z=0.79788456f*(x + 0.044715f*x*x*x);
    return 0.5f*x*(1.0f + cpu_tanh(z));
}

int main(void){
    for(unsigned i=0;i<65536;i++){
        float g=gelu_scalar(h2f((u16)i));
        // 板上(rv32ima,libgcc 软浮点)运算产生的 NaN 一律是正的规范 NaN(0x7FC00000);x86 产生的默认 NaN 符号位是 1。
        //   f2h 会把 NaN 的符号带进结果:负的 inf / NaN 输入(0xFC00 起的 1024 项)板上得 0x7C00、x86 得 0xFC00。
        //   板上全量自检第一次就是这 1024 项不同(有限输入 0 项不同),所以这里照板上的规矩把 NaN 规范成正的。
        if(g!=g){ union{ float f; uint32_t u; } c; c.u=0x7FC00000u; g=c.f; }
        printf("%04x\n", (unsigned)f2h(g));
    }
    return 0;
}
