//-----------------------------------------------------------------
// acc_elementwise_verify.c
//-----------------------------------------------------------------
// Self-checking Element-wise test (mirrors upstream sim_elementwise).
//   out[h][w][ch] = A op B   (op: 0=add, 1=sub, 2=mul)
// Pure per-element FP16 arithmetic (no exp/reciprocal/weights), so this
// is the cleanest correctness check — only FP16 rounding error expected.
// ElementWise block CSR base = reg index 128.
//-----------------------------------------------------------------
#include "../bm.h"
#include "acc_addr_map.h"
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

#define TOUT              8
#define EW_MODE           0          // 0=add, 1=sub, 2=mul

#define WIN    8
#define CHIN   8
#define CHIN_DIV_TOUT  ((CHIN + TOUT - 1) / TOUT)   // 1

#define A_BASE   0x80100000u
#define B_BASE   0x80300000u
#define OUT_BASE 0x80500000u

#define LINE_STRIDE     (WIN * TOUT * 2)
#define SURFACE_STRIDE  (LINE_STRIDE * 1)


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

static void map_put(uint32_t base,int w,int ch,u16 v){
    unsigned off=(ch/TOUT)*SURFACE_STRIDE + w*TOUT*2 + (ch%TOUT)*2;
    *(volatile u16*)(base+off)=v;
}
static u16 map_get(uint32_t base,int w,int ch){
    unsigned off=(ch/TOUT)*SURFACE_STRIDE + w*TOUT*2 + (ch%TOUT)*2;
    return *(volatile u16*)(base+off);
}

static void run_ew(void){
    uint32_t rdata=0;
    ELEM_WR(A_BASE, A_BASE);
    ELEM_WR(IN_GSTRIDE, SURFACE_STRIDE);
    ELEM_WR(IN_RSTRIDE, LINE_STRIDE);
    ELEM_WR(OUT_BASE, OUT_BASE);
    ELEM_WR(OUT_GSTRIDE, SURFACE_STRIDE);
    ELEM_WR(OUT_RSTRIDE, LINE_STRIDE);
    ELEM_WR(N, CHIN);
    ELEM_WR(ROWS, 1);          // Hin
    ELEM_WR(T, WIN);
    ELEM_WR(B_BASE, B_BASE);
    // in/out via DMA (not BRAM)
    ELEM_START(EW_MODE);       // Elementwise_start
    int timeout=8000000;
    while(rdata!=1 && --timeout>0) rdata=ELEM_DONE();
    uart_puts(timeout>0?"Elementwise done!\n":"Elementwise TIMEOUT\n");
}

int main(void){
    uart_puts("\n==== Aivado Element-wise self-checking test ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    static float golden[WIN][CHIN];
    for(int w=0;w<WIN;w++)
        for(int ch=0;ch<CHIN;ch++){
            float a=(float)(((w*3+ch)%16))/4.0f - 2.0f;   // ~[-2,2)
            float b=(float)(((w+ch*5)%16))/4.0f - 2.0f;
            u16 ha=float_to_half(a), hb=float_to_half(b);
            map_put(A_BASE,w,ch,ha); map_put(B_BASE,w,ch,hb);
            float fa=half_to_float(ha), fb=half_to_float(hb);
            golden[w][ch] = (EW_MODE==0)?(fa+fb):(EW_MODE==1)?(fa-fb):(fa*fb);
        }
    for(int i=0;i<128;i++) *(volatile uint32_t*)(OUT_BASE+i*4)=0;
    dcache_flush();
    uart_puts("inputs + golden ready\n");

    run_ew();
    dcache_invalidate();

    int errors=0;
    for(int w=0;w<WIN;w++)
        for(int ch=0;ch<CHIN;ch++){
            float hw=half_to_float(map_get(OUT_BASE,w,ch));
            float sw=golden[w][ch];
            float diff=hw-sw, rel=diff/(sw>=0?sw+1e-6f:sw-1e-6f);
            int bad=((rel>0.01f)||(rel<-0.01f)) && ((diff>0.01f)||(diff<-0.01f));
            if(bad){
                errors++;
                uart_puts("  MISMATCH w="); uart_puthex(w); uart_puts(" ch="); uart_puthex(ch);
                uart_puts(" hw*1e3="); uart_puthex((uint32_t)(hw*1000.0f));
                uart_puts(" sw*1e3="); uart_puthex((uint32_t)(sw*1000.0f)); uart_puts("\n");
            }
        }
    uart_puts("checked = "); uart_puthex(WIN*CHIN); uart_puts("\n");
    uart_puts(errors==0 ? "==== Elementwise VERIFY PASS ====\n" : "==== Elementwise VERIFY FAIL ====\n");
    for(;;){}
    return 0;
}
