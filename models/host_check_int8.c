// host_check_int8.c —— 主机端纯软件复现 INT8 全硬件 CNN(用同一个 mnist_int8_data.h)。
//   严格按 convint8 硬件定点 + POOL maxpool + CPU FC/argmax 逐步复现,验证数据+算法+量化对不对。
//   若复现 ~95%,说明导出正确,裸机版只需保证 convint8/POOL 算子调用对。
//   编译: gcc models/host_check_int8.c -o /tmp/hci -lm && /tmp/hci
//
// convint8 定点(已核实硬件):
//   acc = Σ_{ky,kx,ci} feat_int8 · W_int8        (整数累加)
//   out = clamp_{-128,127}( ReLU( (acc + 128) >> 8 ) )   // 算术右移,REQ_SHIFT=8
// POOL: INT8 signed 2×2 maxpool。FC: Σ flat_int8 · Wf_int8(argmax 不需缩放)。
#include <stdio.h>
#include "../sdk/baremetal/mnist_int8_data.h"

typedef signed char i8;
static int clamp_i8(int v){ return v<-128?-128 : (v>127?127:v); }
// 算术右移 shift(向负无穷取整,与 Verilog >>> 一致;GCC 的 >> 对 int 是算术右移)。relu 可选。
static int requant(int acc, int shift, int relu){
    int bias = shift>0 ? (1<<(shift-1)) : 0;
    int sh = (acc + bias) >> shift;
    if(relu && sh < 0) sh = 0;
    return clamp_i8(sh);
}

// conv(int8): in[CIN][H][W], W[COUT][CIN][3][3], pad=1 → out[COUT][H][W] (requant 后 int8, +ReLU)
static void conv_i8(const i8 *in, int CIN, int H, int W, const i8 *Wq, int COUT, i8 *out, int shift){
    for(int co=0; co<COUT; co++)
      for(int h=0; h<H; h++)
        for(int w=0; w<W; w++){
            int acc=0;
            for(int ci=0; ci<CIN; ci++)
              for(int ky=0; ky<3; ky++)
                for(int kx=0; kx<3; kx++){
                    int hi=h+ky-1, wi=w+kx-1;
                    if(hi<0||hi>=H||wi<0||wi>=W) continue;
                    int fv = in[(ci*H+hi)*W+wi];
                    int wv = Wq[((co*CIN+ci)*3+ky)*3+kx];
                    acc += fv*wv;
                }
            out[(co*H+h)*W+w] = (i8)requant(acc, shift, 1);   // conv 层 +ReLU
        }
}

// 2×2 maxpool (signed int8): in[C][H][W] → out[C][H/2][W/2]
static void maxpool_i8(const i8 *in, int C, int H, int W, i8 *out){
    int Ho=H/2, Wo=W/2;
    for(int c=0;c<C;c++)
      for(int ho=0;ho<Ho;ho++)
        for(int wo=0;wo<Wo;wo++){
            int best=-128;
            for(int dy=0;dy<2;dy++) for(int dx=0;dx<2;dx++){
                int v = in[(c*H+(2*ho+dy))*W+(2*wo+dx)];
                if(v>best) best=v;
            }
            out[(c*Ho+ho)*Wo+wo]=(i8)best;
        }
}

// FC = convint8 1×1 卷积:out[co] = requant(Σ_ci in[ci]·W[co][ci], shift, relu)。
//   W 行优先 [COUT][CIN]。in/out 都是 INT8。
static void fc_i8(const i8 *in, int CIN, const i8 *W, int COUT, i8 *out, int shift, int relu){
    for(int co=0;co<COUT;co++){
        int acc=0;
        for(int ci=0;ci<CIN;ci++) acc += (int)in[ci]*W[co*CIN+ci];
        out[co] = (i8)requant(acc, shift, relu);
    }
}

int main(void){
    static i8 img[1*28*28];
    static i8 c1[MI_C1*28*28], p1[MI_C1*14*14];
    static i8 c2[MI_C2*14*14], p2[MI_C2*7*7];
    static i8 h1[MI_FC1], h2[MI_FC2], h3[10];
    int correct=0;
    for(int n=0;n<MI_NTEST;n++){
        for(int i=0;i<28*28;i++) img[i]=MI_TESTX[n*28*28+i];
        conv_i8(img, 1, 28, 28, MI_WQ1, MI_C1, c1, MI_SHIFT1);   // convint8 conv1 (HW)
        maxpool_i8(c1, MI_C1, 28, 28, p1);            // POOL (HW)
        conv_i8(p1, MI_C1, 14, 14, MI_WQ2, MI_C2, c2, MI_SHIFT2);// convint8 conv2
        maxpool_i8(c2, MI_C2, 14, 14, p2);            // POOL
        // 类 LeNet-5 三层 FC(都 convint8 1×1):784→120(ReLU)→84(ReLU)→10(无ReLU)
        int FLAT=7*7*MI_C2;
        fc_i8(p2, FLAT,    MI_WF1, MI_FC1, h1, MI_SHIFTF1, 1);   // FC1 +ReLU
        fc_i8(h1, MI_FC1,  MI_WF2, MI_FC2, h2, MI_SHIFTF2, 1);   // FC2 +ReLU
        fc_i8(h2, MI_FC2,  MI_WF3, 10,     h3, MI_SHIFTF3, 0);   // FC3 无ReLU
        int best=0, bestv=-1000;
        for(int co=0;co<10;co++) if(h3[co]>bestv){bestv=h3[co];best=co;}
        printf("img %2d: pred=%d truth=%d %s\n", n, best, MI_TESTY[n], best==MI_TESTY[n]?"OK":"X");
        if(best==MI_TESTY[n]) correct++;
    }
    printf("==== host INT8 accuracy: %d/%d ====\n", correct, MI_NTEST);
    return 0;
}
