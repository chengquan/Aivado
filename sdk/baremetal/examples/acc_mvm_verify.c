//-----------------------------------------------------------------
// acc_mvm_verify.c
//-----------------------------------------------------------------
// Self-checking MVM (matrix-multiply, "afterF2W") test.
// FAITHFUL port of upstream sim_MVM_afterF2W (tasks_driver_DDR_MVM_afterF2W.vh
// + upstream yokatta_soc_tb.sv).  Same dimension model, same register sequence,
// same DDR layout tasks — only the sizes are shrunk for fast simulation.
//
// Dimension model (mirrors the tb's `defines):
//   Tout = 8,  Pixel_Data_Bytes = AXI_DAT_WIDTH/8 = 16
//   last_token = 0
//   Token      = TOKEN              (we use a small value)
//   Height = Win = Wout = Token-last_token = TOKEN
//   Hin = Hout = 1
//   Width_in  = Token              (reduction length over chin)
//   Width_out = MAX_CH_per_HEAD = CHOUT (output channels, one Tout group)
//   CHin  = ceil(Width_in /Tout)*Tout
//   CHout = ceil(Width_out/Tout)*Tout
//   WT_CHin  = Token (= reduction), WT_CHout = Width_out
//   Feature_Head = Weight_Head = 1
//
// Math (F2W_RunMVMFP16_soft):
//   out[wout][chout] = sum_{chin<Token} feature[win=wout][chin] * Wt[chin][chout]
//-----------------------------------------------------------------
#include "../bm.h"
#include "acc_addr_map.h"
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

// TOUT 必须与 RTL 综合档一致(RTL/driver/tb 三方同配),故允许 -DTOUT= 覆盖;
//   写死 8 的话,在 Tout16 的 build 上会报一堆假 mismatch。
#ifndef TOUT
#define TOUT      8
#endif
#define TOKEN     16          // sim-shrunk (tb uses 250)
#define LAST_TOKEN 0
#define HEIGHT    (TOKEN - LAST_TOKEN)   // Win = Wout
#define WIDTH_IN  TOKEN
#define WIDTH_OUT 8           // = MAX_CH_per_HEAD

#define CHIN   (((WIDTH_IN  + TOUT-1)/TOUT)*TOUT)   // padded reduction ch
#define CHOUT  (((WIDTH_OUT + TOUT-1)/TOUT)*TOUT)   // padded output ch (=8)
#define CHIN_DIV_TOUT  ((CHIN  + TOUT-1)/TOUT)
#define CHOUT_DIV_TOUT ((CHOUT + TOUT-1)/TOUT)
#define WT_CHIN  TOKEN                              // weight row count
#define WT_CHOUT WIDTH_OUT
#define WT_CHOUT_DIV_TOUT ((WT_CHOUT + TOUT-1)/TOUT)

#define PIXEL_DATA_BYTES 16

#define DAT_IN_BASE   0x80100000u
#define WT_BASE       0x80300000u
#define DAT_OUT_BASE  0x80500000u

// strides (exactly the tb's `defines, with Hin=Hout=1)
#define DAT_IN_HEAD_STRIDE   (PIXEL_DATA_BYTES * HEIGHT * 1 * CHIN_DIV_TOUT)
#define DAT_IN_LINE_STRIDE   (PIXEL_DATA_BYTES * HEIGHT * 1)
#define WT_IN_HEAD_STRIDE    (PIXEL_DATA_BYTES * WT_CHIN * WT_CHOUT_DIV_TOUT)
#define WT_IN_LINE_STRIDE    (PIXEL_DATA_BYTES * WT_CHIN)
#define DAT_OUT_HEAD_STRIDE  (PIXEL_DATA_BYTES * HEIGHT * 1 * CHOUT_DIV_TOUT)
#define DAT_OUT_LINE_STRIDE  (PIXEL_DATA_BYTES * HEIGHT * 1)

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

// ---- DDR layout tasks (mirror basic_tasks.vh / tasks_driver_DDR_MVM_afterF2W.vh) ----
// General_Map_Feature_Data: mem[Height*Width*(chin/Tout)+win] , lane=chin%Tout
// Hin=1, Height(map arg)=Hin=1, Width=Win=HEIGHT(token positions).
// => byte off = (Win*(chin/Tout) + win)*16 + (chin%Tout)*2
static void feat_put(int win,int chin,u16 v){
    unsigned mem = (unsigned)(chin/TOUT)*HEIGHT + win;
    *(volatile u16*)(DAT_IN_BASE + mem*16 + (chin%TOUT)*2)=v;
}
// General_DeMap_Feature_Data on output: mem[Wout*Hout*(chout/Tout)+wout], lane=chout%Tout
static u16 out_get(int wout,int chout){
    unsigned mem = (unsigned)(chout/TOUT)*HEIGHT + wout;
    return *(volatile u16*)(DAT_OUT_BASE + mem*16 + (chout%TOUT)*2);
}
// General_Map_Wt_F2W_Data: mem[WT_CHin*(chout/Tout)+chin], lane=chout%Tout
static void wt_put(int chin,int chout,u16 v){
    unsigned mem = (unsigned)(chout/TOUT)*WT_CHIN + chin;
    *(volatile u16*)(WT_BASE + mem*16 + (chout%TOUT)*2)=v;
}

static void run_mvm(void){
    uint32_t rdata=0;
    // head_cfg = (Feature_Head/Weight_Head-1)*65536 + dat_head*256 + wt_head
    //          = 0 + 1*256 + 1  (single head)
    uint32_t head_cfg = (0u<<16) | 1u;   // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    GEMM_WR(WT_BASE, WT_BASE);
    GEMM_WR(ACT_BASE, DAT_IN_BASE);
    GEMM_WR(ACT_HSTRIDE, DAT_IN_HEAD_STRIDE);
    GEMM_WR(ACT_GSTRIDE, DAT_IN_LINE_STRIDE);
    GEMM_WR(OUT_BASE, DAT_OUT_BASE);
    GEMM_WR(OUT_HSTRIDE, DAT_OUT_HEAD_STRIDE);
    GEMM_WR(OUT_GSTRIDE, DAT_OUT_LINE_STRIDE);
    GEMM_WR(WT_HSTRIDE, WT_IN_HEAD_STRIDE);
    GEMM_WR(WT_GSTRIDE, WT_IN_LINE_STRIDE);
    // EXACTLY as the tb's RunDDR_MVM_afterF2W:
    GEMM_WR(N, WIDTH_OUT);              // n = 输出个数
    GEMM_WR(K, TOKEN);                  // k = 归约长度
    GEMM_WR(M, TOKEN - LAST_TOKEN);     // m = 行数
    GEMM_WR(SCALE, 0x3e000);                // FP16_rsqrt sentinel
    GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25));
    GEMM_WR(BIAS_BASE, 0);                       // Out_to_BRAM, In_from_BRAM = 0
    GEMM_START(GEMM_SUBFUNC_AW);                    // start
    int timeout=20000000;
    while(rdata!=1 && --timeout>0) rdata=GEMM_DONE();
    uart_puts(timeout>0?"MVM done!\n":"MVM TIMEOUT\n");
}

int main(void){
    uart_puts("\n==== Aivado MVM (afterF2W) self-checking test ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    // weights Wt[chin][chout] (chin over Token, chout over WIDTH_OUT)
    static float W[TOKEN][WIDTH_OUT];
    for(int ci=0;ci<TOKEN;ci++)
        for(int co=0;co<WIDTH_OUT;co++){
            float w=(float)(((ci*3+co*5)%16))/16.0f - 0.5f;  // ~[-0.5,0.5)
            u16 h=float_to_half(w); wt_put(ci,co,h);
            W[ci][co]=half_to_float(h);
        }

    // feature[win][chin] + golden out[wout][chout] = sum_chin feat*W
    static float golden[HEIGHT][WIDTH_OUT];
    for(int win=0;win<HEIGHT;win++){
        float xs[TOKEN];
        for(int ci=0;ci<TOKEN;ci++){
            float x=(float)(((win*7+ci*3)%16))/16.0f;   // [0,1)
            u16 h=float_to_half(x); feat_put(win,ci,h);
            xs[ci]=half_to_float(h);
        }
        for(int co=0;co<WIDTH_OUT;co++){
            float acc=0;
            for(int ci=0;ci<TOKEN;ci++) acc+=xs[ci]*W[ci][co];
            golden[win][co]=acc;
        }
    }
    // zero output region
    for(int i=0;i<HEIGHT*16/4 + 64;i++) *(volatile uint32_t*)(DAT_OUT_BASE+i*4)=0;
    dcache_flush();
    uart_puts("feature + weights + golden ready\n");

    run_mvm();
    dcache_invalidate();

    int errors=0;
    for(int wout=0;wout<HEIGHT;wout++)
        for(int co=0;co<WIDTH_OUT;co++){
            float hw=half_to_float(out_get(wout,co));
            float sw=golden[wout][co];
            float diff=hw-sw, rel=diff/(sw>=0?sw+1e-6f:sw-1e-6f);
            int bad=((rel>0.02f)||(rel<-0.02f)) && ((diff>0.02f)||(diff<-0.02f));
            if(bad){
                errors++;
                if(errors<=12){
                    uart_puts("  MISMATCH w="); uart_puthex(wout); uart_puts(" co="); uart_puthex(co);
                    uart_puts(" hw*1e3="); uart_puthex((uint32_t)(hw*1000.0f));
                    uart_puts(" sw*1e3="); uart_puthex((uint32_t)(sw*1000.0f)); uart_puts("\n");
                }
            }
        }
    uart_puts("checked = "); uart_puthex(HEIGHT*WIDTH_OUT); uart_puts("\n");
    uart_puts(errors==0 ? "==== MVM VERIFY PASS ====\n" : "==== MVM VERIFY FAIL ====\n");
    for(;;){}
    return 0;
}
