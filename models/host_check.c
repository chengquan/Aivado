// host_check.c —— 主机端纯软件复现 MLP 推理(用同一个 mnist_data.h),
//   验证"权重布局 + FP16 + ReLU + argmax"逻辑对不对,不依赖硬件/仿真。
//   若这里能复现 ~95%,说明导出数据 + 推理算法正确,硬件版只需保证 MVM 调用对。
//   编译:gcc models/host_check.c -o /tmp/hc -lm && /tmp/hc
#include <stdio.h>
#include "../sdk/baremetal/mnist_data.h"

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

int main(void){
    int correct=0;
    for(int n=0;n<MN_NTEST;n++){
        // layer1: h[co] = Σ_ci x[ci]*Wt1[ci][co]   (Wt1 行优先 [ci*HID+co])
        float h[MN_HID];
        for(int co=0;co<MN_HID;co++){
            float acc=0;
            for(int ci=0;ci<MN_IN;ci++)
                acc += h2f(MN_TESTX[n*MN_IN+ci]) * h2f(MN_WT1[ci*MN_HID+co]);
            acc = h2f(f2h(acc));           // FP16 存储
            if(acc<0) acc=0;               // ReLU
            h[co]=h2f(f2h(acc));
        }
        // layer2: o[co] = Σ_ci h[ci]*Wt2[ci][co]
        int best=0; float bestv=-1e30f;
        for(int co=0;co<MN_OUT;co++){
            float acc=0;
            for(int ci=0;ci<MN_HID;ci++)
                acc += h[ci] * h2f(MN_WT2[ci*MN_OUT+co]);
            acc=h2f(f2h(acc));
            if(acc>bestv){bestv=acc;best=co;}
        }
        printf("img %2d: pred=%d truth=%d %s\n", n, best, MN_TESTY[n],
               best==MN_TESTY[n]?"OK":"X");
        if(best==MN_TESTY[n]) correct++;
    }
    printf("==== host accuracy: %d/%d ====\n", correct, MN_NTEST);
    return 0;
}
