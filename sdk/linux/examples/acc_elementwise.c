//-----------------------------------------------------------------
// acc_elementwise.c — Linux userspace Element-wise self-check.
// Linux port of sdk/baremetal/examples/acc_elementwise_verify.c.
//   out = A op B (op 0=add). A/B/OUT live in the driver DMA pool.
//-----------------------------------------------------------------
#include "../acc_operator.h"

#define TOUT     8
#define EW_MODE  0
#define WIN   8
#define CHIN  8
#define CHIN_DIV_TOUT ((CHIN+TOUT-1)/TOUT)

#define A_OFF   0x000000u
#define B_OFF   0x100000u
#define OUT_OFF 0x200000u

#define LINE_STRIDE     (WIN * TOUT * 2)
#define SURFACE_STRIDE  (LINE_STRIDE * 1)

static volatile uint8_t *A_v,*B_v,*O_v;
static uint32_t A_p,B_p,O_p;

static void map_put(volatile uint8_t *base,int w,int ch,u16 v){
    unsigned off=(ch/TOUT)*SURFACE_STRIDE + w*TOUT*2 + (ch%TOUT)*2;
    *(volatile u16*)(base+off)=v;
}
static u16 map_get(volatile uint8_t *base,int w,int ch){
    unsigned off=(ch/TOUT)*SURFACE_STRIDE + w*TOUT*2 + (ch%TOUT)*2;
    return *(volatile u16*)(base+off);
}

static void run_ew(void){
    uint32_t rdata=0;
    ELEM_WR(A_BASE, A_p);
    ELEM_WR(IN_GSTRIDE, SURFACE_STRIDE);
    ELEM_WR(IN_RSTRIDE, LINE_STRIDE);
    ELEM_WR(OUT_BASE, O_p);
    ELEM_WR(OUT_GSTRIDE, SURFACE_STRIDE);
    ELEM_WR(OUT_RSTRIDE, LINE_STRIDE);
    ELEM_WR(N, CHIN);
    ELEM_WR(ROWS, 1);
    ELEM_WR(T, WIN);
    ELEM_WR(B_BASE, B_p);
    ELEM_START(EW_MODE);
    int timeout=50000000;
    while(rdata!=1 && --timeout>0) rdata=ELEM_DONE();
    printf(timeout>0?"Elementwise done!\n":"Elementwise TIMEOUT\n");
}

int main(void){
    printf("\n==== Aivado Element-wise (Linux) self-checking test ====\n");
    if (yacc_open()) return 1;
    A_v=yacc_dma+A_OFF; A_p=(uint32_t)(yacc_dma_phys+A_OFF);
    B_v=yacc_dma+B_OFF; B_p=(uint32_t)(yacc_dma_phys+B_OFF);
    O_v=yacc_dma+OUT_OFF; O_p=(uint32_t)(yacc_dma_phys+OUT_OFF);
    acc_csr_wr(0, ACC_MODEL_SW, 0);

    static float golden[WIN][CHIN];
    for(int w=0;w<WIN;w++)
        for(int ch=0;ch<CHIN;ch++){
            float a=(float)(((w*3+ch)%16))/4.0f - 2.0f;
            float b=(float)(((w+ch*5)%16))/4.0f - 2.0f;
            u16 ha=float_to_half(a), hb=float_to_half(b);
            map_put(A_v,w,ch,ha); map_put(B_v,w,ch,hb);
            float fa=half_to_float(ha), fb=half_to_float(hb);
            golden[w][ch]=(EW_MODE==0)?(fa+fb):(EW_MODE==1)?(fa-fb):(fa*fb);
        }
    for(int i=0;i<128;i++) *(volatile uint32_t*)(O_v+i*4)=0;
    printf("inputs + golden ready\n");

    run_ew();

    int errors=0;
    for(int w=0;w<WIN;w++)
        for(int ch=0;ch<CHIN;ch++){
            float hw=half_to_float(map_get(O_v,w,ch));
            float sw=golden[w][ch];
            float diff=hw-sw, rel=diff/(sw>=0?sw+1e-6f:sw-1e-6f);
            int bad=((rel>0.01f)||(rel<-0.01f)) && ((diff>0.01f)||(diff<-0.01f));
            if(bad){ errors++;
                printf("  MISMATCH w=%d ch=%d hw=%.4f sw=%.4f\n",w,ch,hw,sw); }
        }
    printf("checked = %d\n", WIN*CHIN);
    printf(errors==0 ? "==== Elementwise VERIFY PASS ====\n" : "==== Elementwise VERIFY FAIL ====\n");
    return errors?1:0;
}
