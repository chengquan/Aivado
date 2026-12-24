// host_check_cnn.c —— 主机端纯软件复现 CNN 推理(用同一个 mnist_cnn_data.h),
//   按"硬件 conv(FP16 feat × INT4 raw weight, fused ReLU)+ CPU(scale 折叠 / maxpool / FC / argmax)"
//   逐步精确复现,验证 数据布局 + INT4 量化 + scale 折叠 + 池化 + FC + argmax 全对。
//   若这里复现 ~98%,说明算法+数据正确,裸机版只需保证 conv 算子调用对。
//   编译: gcc models/host_check_cnn.c -o /tmp/hcc -lm && /tmp/hcc
//
// 数值路径(与裸机/硬件一一对应):
//   conv_raw[co][h][w] = Σ_ky Σ_kx Σ_ci feat[ci][hi][wi] · (signed INT4)Wq[co][ci][ky][kx]
//       内部高精度累加,HW 在写出时存 FP16。fused ReLU 作用在 conv_raw(scale>0 等价于对真值 ReLU)。
//   层间 CPU pass:real = scale · FP16(ReLU(conv_raw));再 2×2 maxpool;maxpool 结果存 FP16 喂下一层。
//   FC(CPU,FP16):logits[co] = Σ_ci flat[ci] · Wf[co][ci];argmax。
#include <stdio.h>
#include "../sdk/baremetal/mnist_cnn_data.h"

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
static float fp16(float f){ return h2f(f2h(f)); }

// ---- 卷积(模拟 HW):输入/输出皆 FP16(以 float 持有,需 fp16() 截断处);权重 raw INT4。----
// feat: [CIN][H][W] (float, 已是 fp16 量级)。Wq: [COUT][CIN][3][3] int8 raw。
// 输出 out_raw[COUT][H][W] = fp16(ReLU(Σ feat·Wq)) —— 不含 scale。pad=1,stride=1,3×3。
static void conv3x3_relu(const float *feat, int CIN, int H, int W,
                         const signed char *Wq, int COUT,
                         float *out_raw){
    for(int co=0; co<COUT; co++)
      for(int h=0; h<H; h++)
        for(int w=0; w<W; w++){
            float acc=0.0f;
            for(int ci=0; ci<CIN; ci++)
              for(int ky=0; ky<3; ky++)
                for(int kx=0; kx<3; kx++){
                    int hi=h+ky-1, wi=w+kx-1;
                    if(hi<0||hi>=H||wi<0||wi>=W) continue;
                    float fv = feat[(ci*H+hi)*W+wi];
                    int wv = Wq[((co*CIN+ci)*3+ky)*3+kx];
                    acc += fv*(float)wv;
                }
            if(acc<0.0f) acc=0.0f;                  // fused ReLU(作用在 raw)
            out_raw[(co*H+h)*W+w] = fp16(acc);      // HW 写出存 FP16
        }
}

// ---- 层间 CPU pass:scale 折叠 + 2×2 maxpool。in: out_raw[C][H][W],out: pooled[C][H/2][W/2] FP16 ----
static void scale_pool(const float *raw, int C, int H, int W, float scale, float *pooled){
    int Ho=H/2, Wo=W/2;
    for(int c=0;c<C;c++)
      for(int ho=0;ho<Ho;ho++)
        for(int wo=0;wo<Wo;wo++){
            float best=-1e30f;
            for(int dy=0;dy<2;dy++)
              for(int dx=0;dx<2;dx++){
                  // scale 折叠:真实激活 = scale · raw。ReLU(scale·x)=scale·ReLU(x),scale>0。
                  float v = fp16(scale * raw[(c*H+(2*ho+dy))*W+(2*wo+dx)]);
                  if(v>best) best=v;
              }
            pooled[(c*Ho+ho)*Wo+wo]=fp16(best);
        }
}

int main(void){
    const int H=28, W=28;
    static float img[1*28*28];
    static float c1raw[CN_C1*28*28];
    static float p1[CN_C1*14*14];
    static float c2raw[CN_C2*14*14];
    static float p2[CN_C2*7*7];
    int correct=0;
    for(int n=0;n<CN_NTEST;n++){
        // 输入图(FP16 bits)→ float
        for(int i=0;i<H*W;i++) img[i]=h2f(CN_TESTX[n*H*W+i]);

        // conv1 + relu (HW) → scale1 + maxpool (CPU)
        conv3x3_relu(img, 1, 28, 28, CN_WQ1, CN_C1, c1raw);
        scale_pool(c1raw, CN_C1, 28, 28, h2f(CN_S1_H), p1);   // 用 FP16 化的 scale(贴合裸机)

        // conv2 + relu (HW) → scale2 + maxpool (CPU)
        conv3x3_relu(p1, CN_C1, 14, 14, CN_WQ2, CN_C2, c2raw);
        scale_pool(c2raw, CN_C2, 14, 14, h2f(CN_S2_H), p2);

        // flatten 7*7*16=784 + FC(CPU,FP16) + argmax
        int FLAT = 7*7*CN_C2;
        int best=0; float bestv=-1e30f;
        for(int co=0; co<10; co++){
            float acc=0.0f;
            for(int ci=0; ci<FLAT; ci++)
                acc += p2[ci]*h2f(CN_WF[co*FLAT+ci]);
            acc=fp16(acc);
            if(acc>bestv){bestv=acc;best=co;}
        }
        printf("img %2d: pred=%d truth=%d %s\n", n, best, CN_TESTY[n],
               best==CN_TESTY[n]?"OK":"X");
        if(best==CN_TESTY[n]) correct++;
    }
    printf("==== host CNN accuracy: %d/%d ====\n", correct, CN_NTEST);
    return 0;
}
