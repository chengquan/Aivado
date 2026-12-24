//-----------------------------------------------------------------
// acc_tinystories.c —— TinyStories-8M(GPT-Neo)裸机推理,重活全在 matrix 加速器。
//
//   d=256, 8 层, 16 头×head_dim=16, FFN=1024, GELU(硬件), 学习位置编码。
//   每层:LN1 → QKV 投影(MVM) → 注意力(QK^T MVM + softmax + AV MVM) → O 投影 + 残差
//        → LN2 → FFN1(MVM)+GELU(硬件 post-fusion) → FFN2(MVM) + 残差
//   顶层 LN_f → lm_head(= wte^T,MVM)→ argmax → 下一个 token。
//
//   权重离线按 F2W MAC 流序排好(models/export_tinystories.py --hwblob),裸机 DMA 直读,零重排。
//   注意力 head_dim=16,token≤256 时 local==global(窗口覆盖全序列),统一全注意力。
//
//   数据流:token id 序列 → 嵌入(wte 查表 + wpe 查表)→ 逐层 → logits → argmax → 追加 token。
//   编译:XIP 或 DRAM 版;权重蓝本 @WT_BLOB_BASE,程序解耦。
//-----------------------------------------------------------------
#include "../bm.h"

typedef unsigned short u16;   // FP16 bits
typedef signed char    i8;

// ===================== 模型维度(编译期固定) =====================
#define D      256
#define NL     8
#define NH     16
#define HD     16          // D/NH
#define FFN    1024
#define VOCAB  50257
// 轮询超时:正常算子几十 ms 就 done;追踪版砍到 2M(约1-2s)让僵死引擎的 :1 秒级现形,
//   不用等 20M(4-20s)×32 tile 的半小时级联。非追踪版保持 20M 不动。
#ifdef CHAT_TRACE
#define TO_POLL 2000000
#else
#define TO_POLL 20000000
#endif
#ifndef TOUT
#define TOUT   8            // 阵列档:-DTOUT=16 切 Tout16(须与 RTL MATRIX_TOUT_T16、权重 TS_TOUT 同值)
#endif
#define PIX    (TOUT*2)     // 每像素槽字节 = TOUT*2 (FP16);Tout8→16、Tout16→32

// ===================== matrix 算子 CSR =====================
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

// ===================== elem 算子 CSR(elem 窗口 ACC_WIN_ELEM,ElementWise 逐元素加)=====================
//   用于 reduction 分块部分和的【硬件累加】(省掉 CPU 软浮点加;CPU 不在 chunk 之间读回部分和,
//   因此不会出现 done 早报时"CPU 早读撞写回"的竞态)。elem 须与 matrix 同为 Tout16
//   (RTL 传 +EL_TOUT_T16,与 MVM 部分和的 16-lane 布局一致 → 直接喂,零 reshape)。
//   寄存器访问用 ELEM_WR / ELEM_START(elem 窗口,acc_addr_map.h)。
// 硬件逐元素加:out = A + B,形状 [T, cb](cb≤TOUT 单像素组;Cin/Tout=ceil(cb/TOUT)=1)。
//   布局与 feat_put 逐字节一致(surface/line stride = PIX*T,Hin=1,Win=T)。
//   in==out 安全(实测):elem 流式 pipeline 因果顺序保证"写 OUT[k] 在读 A[k]之后",
//   领先的读打的是 A[k+1..] 尚未被写覆盖的地址 → OUT 可与 A(或 B)同址,原地累加 OK。
// CPU 版 elem 逐元素加(ZCU102:elem 硬件 DMA 经 256→128 降位器死锁,-DELEM_CPU 时全走 CPU)。
//   前向声明;定义在 feat_get/put 之后(需 h2f/f2h/feat_*)。
static void cpu_elem_add(uint32_t a_addr,uint32_t b_addr,uint32_t out_addr,int T,int cb);
static void hw_elem_add(uint32_t a_addr,uint32_t b_addr,uint32_t out_addr,int T,int cb){
#ifdef ELEM_CPU
    cpu_elem_add(a_addr,b_addr,out_addr,T,cb); return;   // 全部 elem 走 CPU,绕开降位器死锁
#endif
    int cin_div_tout = (cb + TOUT - 1)/TOUT;      // 单头 cb≤TOUT → =1
#ifdef ELEM_DIAG
    uart_puts("<<eIN>>");      // 进 hw_elem_add(CPU 到此,准备写 CSR)
#endif
    // Element_Mode:0=add
    ELEM_WR(A_BASE, a_addr);            // A base
    ELEM_WR(IN_GSTRIDE, PIX*T); ELEM_WR(IN_RSTRIDE, PIX*T);   // A surface/line stride(Hin=1)
    ELEM_WR(OUT_BASE, out_addr);          // OUT base
    ELEM_WR(OUT_GSTRIDE, PIX*T); ELEM_WR(OUT_RSTRIDE, PIX*T);   // OUT surface/line stride
    ELEM_WR(N, cb);           // 通道数
    ELEM_WR(ROWS, 1);                // Hin
    ELEM_WR(T, T);                // Win(= token 数)
    ELEM_WR(B_BASE, b_addr);           // B base
    // in/out 走 DMA(非 BRAM)
#ifdef ELEM_DIAG
    // 诊断:CSR 全设完(说明 CSR 总线到此还活)→ 打 <<eGO>>;start 后轮询,打 done 码。
    //   冻在 <<eGO>> 前 = CSR 写就把总线写死了;冻在 <<eGO>> 后无 <<eDN>> = CRe 读挂(总线死);
    //   出 <<eDN:1>> = 引擎跑但 done 永不来(引擎内部卡,总线还活)。
    uart_puts("<<eGO>>");
#endif
    ELEM_START(ELEM_SUBFUNC_ADD);             // Elementwise_start
#ifdef ELEM_DIAG
    uart_puts("<<eST>>");      // start 写回来了(CSR 写 ack 到手)→ 冻在这之后 = 轮询 CRe 挂
#endif
    unsigned to=TO_POLL, rd=0;
#ifdef ELEM_DIAG
    { unsigned r0=ELEM_DONE(); uart_puts("<<eR0>>"); rd=r0; }   // 第一次 CRe 若回来 → 打 <<eR0>>
#endif
    while(rd!=1 && --to>0) rd=ELEM_DONE();   // 轮询 done
#ifdef ELEM_DIAG
    uart_puts(to? "<<eDN:0>>" : "<<eDN:1>>");
#endif
}

// ===================== DRAM 布局 =====================
//   蓝本(离线排好的权重,只读)从 WT_BLOB_BASE 起;工作区在别处。
#ifndef WT_BLOB_BASE
#define WT_BLOB_BASE  0x82000000u
#endif
#define A_ACT0   0x80100000u    // 激活 ping
#define A_ACT1   0x80300000u    // 激活 pong
#define A_TMP    0x80500000u    // 临时(注意力中间/QKV)
#define A_WSCR   0x80700000u    // 权重暂存(当前层权重块,若需)

// ================= KV cache(-DKV_CACHE,照 EdgeLLM;decode O(n²)→O(n))=================
//   布局:每层 K/V 各一份,按【固定 MAX_TOKEN 步长】存(feat 布局但组步长=MAX_TOKEN*PIX 恒定,
//   不随当前 T 变),新 token 只往 tok=L 位置追加,旧行永不重排。放权重蓝本之上(板载 1GB DRAM)。
//   sim 约束:KV_BASE 超 72MB tb 模型,端到端只板级;sim 用缩模型/小 MAX_TOKEN 验算子等价。
#ifdef KV_CACHE
#ifndef MAX_TOKEN
#define MAX_TOKEN   512u           // cache 固定步长容量(prompt+gen ≤ 512)
#endif
#ifndef KV_BASE
#define KV_BASE     0x86800000u    // KV cache 区起点(权重蓝本 64.5MB@0x82000000 之上)
#endif
#define KV_GRP      (D/TOUT)       // =16 通道组
#define KV_LAYER_SZ (2u*(unsigned)KV_GRP*MAX_TOKEN*PIX)          // 一层 K+V
#define KCACHE(l)   (KV_BASE + (unsigned)(l)*KV_LAYER_SZ)
#define VCACHE(l)   (KCACHE(l) + (unsigned)KV_GRP*MAX_TOKEN*PIX)
// cache 地址:通道组步长用 MAX_TOKEN(≠ feat 的 T),tok 为绝对 token 下标(0..L)
static inline void kv_put(uint32_t base,int tok,int ch,u16 v){
    *(volatile u16*)(base + (unsigned)(ch/TOUT)*MAX_TOKEN*PIX + (unsigned)tok*PIX + (unsigned)(ch%TOUT)*2) = v;
}
static inline u16 kv_get(uint32_t base,int tok,int ch){
    return *(volatile u16*)(base + (unsigned)(ch/TOUT)*MAX_TOKEN*PIX + (unsigned)tok*PIX + (unsigned)(ch%TOUT)*2);
}
#endif

// ===================== FP16 helpers(CPU 侧少量用) =====================
static inline u16 f2h(float f){
    unsigned x=*(unsigned*)&f; unsigned s=(x>>16)&0x8000;
    int e=((x>>23)&0xff)-127+15; unsigned m=x&0x7fffff;
    if(e<=0) return (u16)s;
    if(e>=31) return (u16)(s|0x7c00);
    return (u16)(s|(e<<10)|(m>>13));
}
static inline float h2f(u16 h){
    unsigned s=(h&0x8000)<<16; int e=(h>>10)&0x1f; unsigned m=h&0x3ff;
    unsigned x;
    if(e==0){ if(m==0){x=s;} else { e=1; while(!(m&0x400)){m<<=1;e--;} m&=0x3ff; x=s|((e+112)<<23)|(m<<13);} }
    else if(e==31){ x=s|0x7f800000|(m<<13); }
    else { x=s|((e+112)<<23)|(m<<13); }
    return *(float*)&x;
}

// 上板专用:跑完跳回 bootloader(0x8F000000 的 ROM,发 LDR1 等下一条命令),
//   而不是 sim_exit 死循环。这样 DRAM 里的权重【留着不丢】,换程序无需重传权重!
//   (仿真里别调这个——仿真要 sim_exit 触发 $finish;故只在 TS_DIAG/上板路径用。)
static inline void return_to_loader(void){
    while (!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
    dcache_flush();
    ((void (*)(void))0x8F000000u)();   // 跳回 bootloader ROM 入口 → 重新 LDR1
    for(;;){}
}

// 无栈数组版:不分配 char[12](深调用栈下也不占栈缓冲)。用固定权重逐位除法,
//   前导零抑制。仅用 div/rem(已板测正常)+ uart_putc,不碰栈缓冲。
static void print_dec(int v){
    unsigned u; if(v<0){uart_putc('-'); u=(unsigned)(-v);} else u=(unsigned)v;
    if(u==0){uart_putc('0');return;}
    unsigned p=1000000000u; int started=0;
    while(p){
        unsigned d=u/p; u%=p;
        if(d||started){ uart_putc('0'+(int)d); started=1; }
        p/=10;
    }
}

#ifdef TRAP_DIAG
// 诊断 trap:任何异常(bus error/misaligned/illegal)进这里,打 mcause/mepc/mtval 后死循环。
//   把"神秘无限重启"变成一条精确 fault 报告。mcause 常见值:
//   1=指令访问错, 2=非法指令, 4=load 地址不对齐, 5=load 访问错(bus),
//   6=store 地址不对齐, 7=store 访问错(bus)。mepc=出错 PC,mtval=出错地址。
static void print_hex32(unsigned v){
    uart_puts("0x");
    for(int i=28;i>=0;i-=4){ int d=(v>>i)&0xf; uart_putc(d<10?('0'+d):('a'+d-10)); }
}
static volatile int g_in_trap = 0;   // 防 trap-in-trap 死循环
void diag_trap(void){
    unsigned mcause,mepc,mtval;
    __asm__ volatile("csrr %0, mcause":"=r"(mcause));
    __asm__ volatile("csrr %0, mepc" :"=r"(mepc));
    __asm__ volatile("csrr %0, mtval":"=r"(mtval));
    // diag_trap 自身又触发 trap(二次异常)时不打印,直接回 loader。
    if(g_in_trap){ return_to_loader(); for(;;){ __asm__ volatile("wfi"); } }
    g_in_trap = 1;
    uart_puts("\n\n<<< TRAP! mcause=");   print_hex32(mcause);
    uart_puts(" mepc=");  print_hex32(mepc);
    uart_puts(" mtval="); print_hex32(mtval);
    uart_puts(" >>>\n<<回 LDR,权重保留>>\n");
    // 报告完自动回 loader(ROM 独立于程序),权重留在 DRAM:崩溃后不必重灌权重(约 7 分钟),
    //   重跑一次 ts_run 只要 10 秒。
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    return_to_loader();
    for(;;){ __asm__ volatile("wfi"); }
}
#endif

// 前置声明(mvm_f2w 的 reduction 分块累加用 feat_put/get,TS_DBG 探针用 pr16)
static inline void feat_put(uint32_t base,int T,int t,int ch,u16 v);
static inline u16  feat_get(uint32_t base,int T,int t,int ch);
static void pr16(uint32_t base,int T,int t,int c);

// ===================== 单块 MVM 投影(F2W),cout 已保证 ≤ 缓存安全 =====================
// bias_base:0=无硬件 bias(BIAS_BASE=0,POST.bias_en=0);非0=硬件 BN 加 per-channel bias
//   (照 EdgeLLM VMM-BN / conv BN,GELU 前流水线上加,见 RTL gemm_gelu/s_bias_rdma)。
#ifdef KV_CACHE
// token-major cache 直写:QKV 投影 K/V 的输出【直接写进 KV cache
//   大表 token L 的槽】,组步长配成 cache 的 MAX_TOKEN*PIX——加速器 DMA 一步到位,
//   不需要 kv_put 那个 "feat_get(B_K) 读引擎数据 + CPU 搬进 cache" 的循环
//   (=野值雷的触发点)。加速器输出 stride 是可配 CSR(OUT_SURFACE_STRIDE / OUT_LINE_STRIDE),把 line stride 配成
//   MAX_TOKEN*PIX、起始 = cache_base + L*PIX,即写进 token L 位置。
//   参数:cache_base=KCACHE(l)/VCACHE(l),L=当前 token 下标。T=1,cout=D=256(16组)。
static int mvm_f2w_to_cache_1grp(uint32_t wt_addr,uint32_t in_addr,uint32_t out_addr,int cin){
    // 单组(cout=TOUT)派发,输出到指定 out_addr(cache 里某组的 token L 行)。核心 MVM 已验位精确。
    int cin_dt=(cin+TOUT-1)/TOUT;
    uint32_t head_cfg=(0u<<16)|1u;          // 1 批(heads = 1)
    GEMM_WR(WT_BASE, wt_addr); GEMM_WR(ACT_BASE, in_addr);
    GEMM_WR(ACT_HSTRIDE, PIX*1*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*1);
    GEMM_WR(OUT_BASE, out_addr); GEMM_WR(OUT_HSTRIDE, PIX*1); GEMM_WR(OUT_GSTRIDE, PIX*1);     // 单组单行,标准步长
    GEMM_WR(WT_HSTRIDE, PIX*cin); GEMM_WR(WT_GSTRIDE, PIX*cin);
    GEMM_WR(N, TOUT); GEMM_WR(K, cin); GEMM_WR(M, 1);
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=GEMM_DONE();
#ifndef TILE_GAP_OFF
    uart_putc('\0');
    while(!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
#endif
    return to>0?0:1;
}
// token-major cache 直写:逐通道组派发,每组输出到 cache 里该组的 token L 行(跳大步长)。
//   引擎单次派发 16 组是连续码的(OUT_SURFACE_STRIDE 跳不动),故【每组单独派发】,输出地址各指向 cache 组位置。
//   核心 MVM 单tile已验位精确;这里 16 组 = 16 次派发,每次输出到 cache_base+(g)*MAX_TOKEN*PIX+L*PIX。
//   权重每组偏移 = (g)*cin_pad*PIX(F2W blob 组步长)。
// 聚合派发:一次派发写全部 16 组到 cache(out surface stride=MAX_TOKEN*PIX)。
//   逐组版(mvm_f2w_to_cache)16 组=16 次派发,每次重启 AXI burst→带宽利用率低。
//   聚合版=1 次派发(multitile,ntile=cout/TOUT),OUT_SURFACE_STRIDE 设成 cache 组步长 MAX_TOKEN*PIX
//   (≠现役 mvm_f2w_multitile 的 PIX*T),引擎自循环 16 组各写到 cache_base+g*MAX_TOKEN*PIX+L*PIX。
//   按 RTL,OUT_SURFACE_STRIDE=输出通道组间步长,可任意值。-DKV_DIRECT_PERGRP 走逐组版对拍。
static int mvm_f2w_to_cache_multi(uint32_t wt_base,uint32_t in_addr,uint32_t cache_base,
                                  int L,int cin,int ntile){
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
    uint32_t head_cfg=(0u<<16)|((unsigned)ntile<<8)|(unsigned)ntile;
    GEMM_WR(WT_BASE, wt_base); GEMM_WR(ACT_BASE, in_addr);
    GEMM_WR(ACT_HSTRIDE, 0);                          // in surface=0(所有 tile 共享同一输入行)
    GEMM_WR(ACT_GSTRIDE, PIX*1);                      // in line(T=1)
    GEMM_WR(OUT_BASE, cache_base+(unsigned)L*PIX); // 输出基址=cache 第0组的 token L 行
    GEMM_WR(OUT_HSTRIDE, MAX_TOKEN*PIX);              // out surface stride=cache 组步长(每 tile 跳一个组槽)
    GEMM_WR(OUT_GSTRIDE, PIX*1);                      // out line(T=1)
    GEMM_WR(WT_HSTRIDE, PIX*cin_pad);                // WT_head_stride=一个权重块(每 tile 权重前进)
    GEMM_WR(WT_GSTRIDE, PIX*cin_pad);               // WT_line_stride
    GEMM_WR(N, TOUT);                      // n = 输出个数=每 tile TOUT 通道
    GEMM_WR(K, cin);                       // k = 归约长度=reduction
    GEMM_WR(M, 1);                         // Feature_Win=T=1
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=GEMM_DONE();
#ifndef TILE_GAP_OFF
    uart_putc('\0'); while(!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
#endif
    return to>0?0:1;
}
static int mvm_f2w_to_cache(uint32_t wt_addr,uint32_t in_addr,uint32_t cache_base,int L,int cin,int cout){
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
    int rc=0;
    int total=(cout+TOUT-1)/TOUT;   // 组数(D=256→16,恒 ≤255 单段够)
#ifndef KV_DIRECT_PERGRP
    // 聚合版(默认):16 组一次派发(OUT_SURFACE_STRIDE=cache 组步长)。total≤255 单段。
    rc = mvm_f2w_to_cache_multi(wt_addr, in_addr, cache_base, L, cin, total);
    (void)cin_pad;
    return rc;
#else
    for(int g=0; g<total; g++){
        uint32_t wt_g  = wt_addr + (unsigned)g*cin_pad*PIX;                 // 第 g 组权重
        uint32_t out_g = cache_base + (unsigned)g*MAX_TOKEN*PIX + (unsigned)L*PIX;  // cache 第g组的token L行
        rc |= mvm_f2w_to_cache_1grp(wt_g, in_addr, out_g, cin);
    }
    return rc;
#endif
}
#endif
static int mvm_f2w_tile_b(uint32_t wt_addr,uint32_t in_addr,uint32_t out_addr,
                          int T,int cin,int cout,int gelu,uint32_t bias_base){
    int cin_dt=(cin+TOUT-1)/TOUT, cout_dt=(cout+TOUT-1)/TOUT;
    uint32_t head_cfg=(0u<<16)|1u;          // 1 批(heads = 1)
    if(gelu) head_cfg |= (1u<<24);
    if(bias_base) head_cfg |= (1u<<25);   // bias_en = head_cfg[25]
    GEMM_WR(WT_BASE, wt_addr); GEMM_WR(ACT_BASE, in_addr);
    GEMM_WR(ACT_HSTRIDE, PIX*T*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*T);
    GEMM_WR(OUT_BASE, out_addr); GEMM_WR(OUT_HSTRIDE, PIX*T*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*T);
    GEMM_WR(WT_HSTRIDE, PIX*cin*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin);
    GEMM_WR(N, cout);            // n = 输出个数(=width_out)
    GEMM_WR(K, cin);            // k = 归约长度(输入通道数)
    GEMM_WR(M, T);              // m = token 数/feature 行数
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, bias_base);   // reg16 = bias_base_addr
#ifdef WQ_PROBE
    // tile 级测试点:发 start 前 dump 关键 CSR(证明配置写进去了),再发 start,轮询每
    //   隔一阵打 done 位当前值。卡住时:最后打的 rd= 值说明 done 一直是几、CRm 能不能读
    //   (能读=CSR 总线活、引擎不 done;读也挂=总线死)。
    uart_puts("  [tile T="); print_dec(T); uart_puts(" cin="); print_dec(cin);
    uart_puts(" cout="); print_dec(cout); uart_puts(" wt="); print_dec((int)(wt_addr>>16));
    uart_puts("] start...");
    GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0; int hb=0;
    while(rd!=1 && --to>0){ rd=GEMM_DONE();
        if((++hb & 0x3FFFF)==0){ uart_putc('.'); }   // 每约 26 万次轮询打个点=CSR 还能读
    }
    uart_puts(to>0?" done\n":" TIMEOUT rd="); if(to<=0){ print_dec((int)rd); uart_puts("\n"); }
    return to>0?0:1;
#else
    GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1 && --to>0) rd=GEMM_DONE();
    // tile 间隔(防 Tout16 连续 MVM 卡死):板上每个 tile 后打一个 UART 字符就全通、
    //   无输出就卡死。起效的是【发一个字节 + 等它
    //   移位发完(≈10μs@1Mbaud)】那段时间——它给了上个 tile 的 DMA/AXI 事务在真实 DDR 上彻底
    //   收尾的时间(仿真理想 DRAM 无此延迟故不复现)。这里发一个字节再等 TX 排空,给出这个已验证
    //   有效的间隔。发 '\0'(NUL):终端/chat_tinystories 显示时无可见字形,不刷屏、不污染故事。
#ifndef TILE_GAP_OFF
    uart_putc('\0');
    while(!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}   // 等这一字节移位发完
#endif
    return to>0?0:1;
#endif
}
// 兼容包装:无硬件 bias(bias_base=0)
static int mvm_f2w_tile(uint32_t wt_addr,uint32_t in_addr,uint32_t out_addr,
                        int T,int cin,int cout,int gelu){
    return mvm_f2w_tile_b(wt_addr,in_addr,out_addr,T,cin,cout,gelu,0);
}

// KV cache strided F2W tile:把【物理组步长 cin_stride】与【reduction 计数 cin】解绑。
//   现役 mvm_f2w_tile 把二者绑成同一 cin(CWm 9/10=PIX*cin、CWm 12=cin)。KV cache 里 V 按固定
//   MAX_TOKEN 步长存,但 attention 只 reduction 前 Lp 行 → cin_stride=MAX_TOKEN、cin=Lp。
//   仅单 tile(cout≤TOUT,单头)——attention AV 每头 cout=HD=16=TOUT 恰好单 tile。
static int mvm_f2w_tile_strided(uint32_t wt_addr,uint32_t in_addr,uint32_t out_addr,
                                int T,int cin,int cin_stride,int cout,int gelu){
    int cout_dt=(cout+TOUT-1)/TOUT;
    uint32_t head_cfg=(0u<<16)|1u;          // 1 批(heads = 1)
    if(gelu) head_cfg |= (1u<<24);
    GEMM_WR(WT_BASE, wt_addr); GEMM_WR(ACT_BASE, in_addr);
    GEMM_WR(ACT_HSTRIDE, PIX*T*((cin+TOUT-1)/TOUT)); GEMM_WR(ACT_GSTRIDE, PIX*T);   // in(=A_SMAX 概率)按逻辑 cin 组步长(它是紧凑的)
    GEMM_WR(OUT_BASE, out_addr); GEMM_WR(OUT_HSTRIDE, PIX*T*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*T);
    GEMM_WR(WT_HSTRIDE, PIX*cin_stride*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin_stride);  // 权重(=V cache)物理组步长=cin_stride
    GEMM_WR(N, cout);
    GEMM_WR(K, cin);            // Weight_Win=reduction 逻辑计数(Lp,不是 stride)
    GEMM_WR(M, T);
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1 && --to>0) rd=GEMM_DONE();
#ifndef TILE_GAP_OFF
    uart_putc('\0');
    while(!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
#endif
    return to>0?0:1;
}

// ===================== 硬件多-tile MVM(Weight_Head>1,一次调用展开 N 个输出-tile)=====================
//   lm_head 若逐 tile 由 CPU 调用要 cout/TOUT=3142 次(每次 13 CSR 写+轮询)≈ 110ms。
//   这里用引擎的多头 strided 循环(sCONV_cnt over Weight_Head,per-head base 步进):
//   一次调用让引擎内部遍历发射 N 个 tile,共享输入,权重/输出各按 stride 前进。CPU 只发 1 次配置。
//   场景约束(=lm_head):所有 tile 共享同一输入;每 tile 输出恰 TOUT 通道(单头块);
//     reduction(cin)不分块(cin≤RED_MAX)。head_cfg Feature_Head=Weight_Head=N → ratio=1。
//   Weight_Head/Feature_Head 是 head_cfg 的 8bit 字段(max 255)→ N>255 时 CPU 分几段调用。
//   验证:acc_mvm_multihead.c 在 tb_soc_mvm 上 NHEAD=4 位精确 PASS(sCONV_cnt 多头路径)。
#define HW_HEAD_MAX 255
//   一次调用:base_out/base_wt 起点,ntile 个输出-tile(每 tile cout=TOUT,输出块 T*PIX、权重块 cin_pad*PIX)。
static int mvm_f2w_multitile(uint32_t wt_base,uint32_t in_addr,uint32_t out_base,
                             int T,int cin,int cin_pad,int ntile){
    // 单个 tile 的输出块=[T×TOUT]→(T)行×PIX;权重块=[cin_pad(reduction)×TOUT]→cin_pad 行×PIX。
    uint32_t head_cfg=(0u<<16)|((unsigned)ntile<<8)|(unsigned)ntile;   // Feature=Weight=ntile,ratio=1
    GEMM_WR(WT_BASE, wt_base); GEMM_WR(ACT_BASE, in_addr);
    GEMM_WR(ACT_HSTRIDE, 0);                       // in surface stride=0 → 所有 tile 共享同一输入
    GEMM_WR(ACT_GSTRIDE, PIX*T);                   // in line stride
    GEMM_WR(OUT_BASE, out_base);
    GEMM_WR(OUT_HSTRIDE, PIX*T);                   // out surface stride=一个输出块(T 行)→ 每 tile 输出前进
    GEMM_WR(OUT_GSTRIDE, PIX*T);                   // out line stride
    GEMM_WR(WT_HSTRIDE, PIX*cin_pad);             // WT_head_stride=一个权重块(cin_pad 行)→ 每 tile 权重前进
    GEMM_WR(WT_GSTRIDE, PIX*cin_pad);            // WT_line_stride(每输出组;单头块=reduction*PIX)
    GEMM_WR(N, TOUT);                   // n = 输出个数=每 tile 输出 TOUT 通道
    GEMM_WR(K, cin);                    // k = 归约长度=reduction(CHin)
    GEMM_WR(M, T);                      // Feature_Win=token
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1 && --to>0) rd=GEMM_DONE();
#ifndef TILE_GAP_OFF
    uart_putc('\0');
    while(!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
#endif
    return to>0?0:1;
}
//   分段发射 cout 个输出通道(=cout/TOUT 个 tile),每段 ≤HW_HEAD_MAX 个 tile。
static int mvm_f2w_headed(uint32_t wt_addr,uint32_t in_addr,uint32_t out_addr,
                          int T,int cin,int cout){
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
    int total_tiles=(cout+TOUT-1)/TOUT;
    int rc=0;
    for(int t0=0; t0<total_tiles; t0+=HW_HEAD_MAX){
        int nt=total_tiles-t0; if(nt>HW_HEAD_MAX) nt=HW_HEAD_MAX;
        uint32_t wt_b = wt_addr + (unsigned)t0*cin_pad*PIX;   // 第 t0 个 tile 的权重块起点
        uint32_t out_b= out_addr + (unsigned)t0*T*PIX;        // 第 t0 个 tile 的输出块起点
        rc |= mvm_f2w_multitile(wt_b, in_addr, out_b, T, cin, cin_pad, nt);
    }
    return rc;
}

// ===================== MVM 投影(F2W)+ 缓存分块:[T×cin]×[cin×cout] =====================
//   权重块 cin×cout_tile×2B ≤ matrix 权重缓存(8KB=4096 FP16);超了按 cout 分块串行。
//   避双大死锁:cout_tile 取使 ci_dt×co_dt ≤ 32(实测 32×32=16 组积安全)。
//   权重 F2W 布局 mem[(co/8)*cin+ci]:cout 块 [co0,co0+cb) 权重从 (co0/8)*cin*PIX 起(连续);
//   输出块偏移 (co0/8)*T*PIX。reduction(cin)不分块(硬件自扫,cin≤缓存即可:256×8=2KB≤8KB ✓)。
//   安全分块策略:cout_tile=TOUT(co_dt=1,单头)。这样:
//     - 权重块 = cin×8×2B ≤ 8KB 缓存(cin≤512 都 OK;D=256→2KB,FFN=1024→4KB)。
//     - co_dt 恒=1 → 永不"双大死锁"(实测 reduction 单维大、输出=8 是安全域)。
//   慢(cout/8 次调用)但绝对正确(= dse.py 验证的"投影拆 n 单头"策略)。先求对再求快。
//   reduction(cin)也可能超缓存:cin×8×2B ≤ 8KB → cin≤512。cin>512(如 FFN2 cin=1024)必须
//     沿 reduction 分块,每块 ≤512,CPU 累加部分和。gelu 只在最后一块 reduction 后作用(否则
//     每块各做一次 GELU 就错)——但本裸机 FFN2 无 gelu,FFN1 cin=257≤512 单块,故 reduction
//     分块与 gelu 不同时出现,简单处理:分块时 gelu 必为 0。
//   RED_MAX 必须随 TOUT 变!它是【权重缓存深度】上限(不是字节):cin 行权重要全进缓存。
//     缓存深度 = (1<<16)/(s_MAX_WT_DW×TOUT)/BRAM_NUM = 65536/(16×TOUT)/? → Tout8=512, Tout16=256 行。
//     cin > 深度 → 权重存不下 → 挂死!Tout16 时 QKV(cin=256)顶死边界(无双缓冲余量),FFN1(257)溢出。
//     → RED_MAX = 深度留余量。Tout8:384(<512)✓;Tout16:192(<256,留余量)。用 4096/TOUT/... 结构算:
//     depth=4096/TOUT(元素/组? 否,depth=行数=2048/TOUT×...)。直接:RED_MAX = (Tout8?384 : 192)。
#if TOUT >= 16
#ifndef RED_MAX               // 可编译行覆盖(-DRED_MAX=192 回退保守值)
#define RED_MAX  256          // 转正:满缓存深度 256 行上板实测安全(边界不挂死),
                              //   cin=256(QKV/WO/lm_head)不分块→tile 减半,lm_head 330→193ms。
#endif
#else
#define RED_MAX  384          // Tout8 缓存深度 512 行
#endif
// GELU + reduction 分块冲突的通用解:reduction 分块时硬件 gelu 必为 0(GELU 只作用最后一块会错),
//   改由 CPU 对累加后的结果统一做 GELU(见 cpu_gelu_inplace)。仅 FFN1 用(T 小,CPU 便宜)。
static void cpu_gelu_inplace(uint32_t base,int T,int cout);
static void hw_gelu_inplace(uint32_t base,int T,int cout);   // 硬件 GELU(单位阵 MVM 触发)
static int mvm_f2w(uint32_t wt_addr,uint32_t in_addr,uint32_t out_addr,
                   int T,int cin,int cout,int gelu){
    int rc=0;
    // 权重 blob 每输出组 stride = 【pad 到 8 倍的 reduction】(reshape_f2w 把 chin pad 到 chin_pad)。
    //   FFN1 折 bias 后 cin=257→chin_pad=264;按 cin=257 算 stride 会让输出组≥1 读到错位权重。
    int cin_pad = ((cin+TOUT-1)/TOUT)*TOUT;
    if(cin <= RED_MAX){
#ifndef MT_OFF
        // 聚合派发(默认;-DMT_OFF 回退逐tile):所有输出 tile 共享同一输入,引擎 sCONV_cnt
        //   自循环 ntile 个 tile(照 hw_gelu 多tile 生产模式),CPU 每 ≤255 tile 只发 1 次配置。
        //   派发数 cout/TOUT → ⌈cout/TOUT/255⌉(QKV 16→1,lm_head 283→2)。
        //   约束:cout 须为 TOUT 整数倍(multitile 每 tile 恒算 TOUT 通道;现役调用全满足);
        //   gelu=1 走逐 tile 路径(multitile head_cfg 无 gelu 位;Tout16 时 FF1 走分块路径不进这里)。
        if(!gelu && (cout%TOUT)==0){
            int total=cout/TOUT;
            for(int t0=0; t0<total; t0+=HW_HEAD_MAX){
                int nt=total-t0; if(nt>HW_HEAD_MAX) nt=HW_HEAD_MAX;
                rc |= mvm_f2w_multitile(wt_addr+(unsigned)t0*cin_pad*PIX, in_addr,
                                        out_addr+(unsigned)t0*T*PIX, T, cin, cin_pad, nt);
            }
            return rc;
        }
#endif
        // reduction 不超缓存深度:只分 cout(单头)。
        for(int co0=0; co0<cout; co0+=TOUT){
            int cb = cout-co0; if(cb>TOUT) cb=TOUT;
            uint32_t wt_b = wt_addr + (unsigned)(co0/TOUT)*cin_pad*PIX;   // cin_pad 非 cin
            uint32_t out_b= out_addr + (unsigned)(co0/TOUT)*T*PIX;
            rc |= mvm_f2w_tile(wt_b, in_addr, out_b, T, cin, cb, gelu);
        }
        return rc;
    }
    // reduction 超缓存深度:沿 cin 分块累加部分和。硬件 gelu 必为 0;若需 GELU 则累加后统一做。
    //   权重 F2W 布局 mem[(co/8)*cin+ci]:cin 分块 [ci0,ci0+cbk) 的权重是 co 组内偏移 ci0(连续)。
    //   输入(feature)通道 [ci0,ci0+cbk) 起始 = in_addr + (ci0/TOUT)*T*PIX。
    // 累加方式:elem 硬件原地加(默认)vs CPU 软浮点加(-DCPU_ACC 回退对照)。
    //   硬件加的意义有二:(1)省 CPU 软浮点(~4.3s/token 大头);(2)避开 done 早报竞态——
    //   CPU 不在 chunk 之间读回部分和,不会"CPU 早读撞写回致 chunk 整块丢失"。
    //   elem 布局与 MVM 部分和逐字节一致(须 EL_TOUT_T16 与 matrix 同 16-lane),直接喂零 reshape。
    //   in-place:out_b = out_b + A_PART(OUT==A 原地),已仿真实测安全(elem 流式 pipeline 因果
    //   顺序保证写在读之后,64×64 压 burst 边界零误差)→ 无需独立 scratch、无需 CPU 拷回。
    //   累加通路真正只剩硬件:CPU 只写 CSR + 轮询 done。
    uint32_t A_PART = 0x81600000u;   // 新 chunk 部分和暂存(block scratch 窗口内,避开权重蓝本)
                                     // MT 路径用全宽 [T,cout]:≤16行×1024ch×2B=32KB,到 A_IDENT(0x81640000)前 256KB 足
#ifndef MT_OFF
    // 聚合派发分块路径(默认;-DMT_OFF 回退逐tile):每个 reduction chunk 一次 multitile
    //   (全部 cout tile 共享本 chunk 输入),chunk 间 elem【全宽】累加一次(替代逐tile累加)。
    //   派发数:tiles×chunks → chunks×⌈tiles/255⌉ + (chunks-1)次elem(FF2: 80+64次 → 5+4次)。
    //   tile t0 的本 chunk 权重块 = wt + (t0*cin_pad + ci0)*PIX;multitile 内部按 cin_pad 步进 ✓。
    //   引擎互传(MVM写→elem读→MVM写)无需 dcache 操作;出口 invalidate 供 CPU 读新值。
    if((cout%TOUT)==0){
        int total=cout/TOUT, first=1;
        for(int ci0=0; ci0<cin; ci0+=RED_MAX){
            int cbk=cin-ci0; if(cbk>RED_MAX) cbk=RED_MAX;
            uint32_t in_b = in_addr + (unsigned)(ci0/TOUT)*T*PIX;
            uint32_t dst  = first? out_addr : A_PART;
            for(int t0=0; t0<total; t0+=HW_HEAD_MAX){
                int nt=total-t0; if(nt>HW_HEAD_MAX) nt=HW_HEAD_MAX;
                rc |= mvm_f2w_multitile(wt_addr+((unsigned)t0*cin_pad+ci0)*PIX, in_b,
                                        dst+(unsigned)t0*T*PIX, T, cbk, cin_pad, nt);
            }
            if(!first) hw_elem_add(out_addr, A_PART, out_addr, T, cout);
            first=0;
        }
        dcache_invalidate();
        if(gelu){ hw_gelu_inplace(out_addr, T, cout); dcache_invalidate(); }
        return rc;
    }
#endif
    for(int co0=0; co0<cout; co0+=TOUT){
        int cb = cout-co0; if(cb>TOUT) cb=TOUT;
        uint32_t out_b = out_addr + (unsigned)(co0/TOUT)*T*PIX;
        int first = 1;
        for(int ci0=0; ci0<cin; ci0+=RED_MAX){
            int cbk = cin-ci0; if(cbk>RED_MAX) cbk=RED_MAX;
            // 本 reduction 块权重:co 组 (co0/8) 用 cin_pad stride,行 ci0 起 → (co0/8)*cin_pad + ci0
            uint32_t wt_b = wt_addr + ((unsigned)(co0/TOUT)*cin_pad + ci0)*PIX;
            uint32_t in_b = in_addr + (unsigned)(ci0/TOUT)*T*PIX;
            if(first){
                // 第一块:MVM 直接输出到 out_b(它就是首个部分和,无需累加、无需清零)
                mvm_f2w_tile(wt_b, in_b, out_b, T, cbk, cb, 0);   // 硬件 gelu 恒 0
                dcache_flush();   // 部分和落 DRAM,供后续 elem 硬件加读回
                first = 0;
            } else {
                mvm_f2w_tile(wt_b, in_b, A_PART, T, cbk, cb, 0);
                dcache_flush();   // A_PART 落 DRAM(elem 走 DMA 读 DRAM,不是 dcache)
#ifdef CPU_ACC
                // 回退对照:CPU 软浮点累加 A_PART → out_b(此路径受 done 早报竞态影响)
                dcache_invalidate();
                for(int t=0;t<T;t++)for(int c=0;c<cb;c++){
                    float v=h2f(feat_get(out_b,T,t,c))+h2f(feat_get(A_PART,T,t,c));
                    feat_put(out_b,T,t,c,f2h(v));
                }
                dcache_flush();
#else
                // elem 硬件原地加:out_b = out_b + A_PART(OUT==A,实测安全,零拷回)。
                hw_elem_add(out_b, A_PART, out_b, T, cb);   // 内含 done 轮询
                dcache_invalidate();   // 硬件写回 out_b,失效 dcache 供后续读到新值
#endif
            }
#ifdef TS_DBG
            if(co0==0){ uart_puts("[chunk ci0="); print_dec(ci0); uart_puts("] out_b t0 c0-3: ");
                dcache_invalidate(); for(int c=0;c<4;c++) pr16(out_b,T,0,c); uart_puts("\n"); }
#endif
        }
        // 需 GELU(FFN1)分块:CPU 版可逐单头做(纯 CPU 不碰加速器);硬件版【不能】插在这里——
        //   hw_gelu 内部的恒等阵 MVM 会扰乱下一个单头的累加(板上逐单头硬件 GELU → 累加错乱出乱码;
        //   RED_MAX=256 时第二块几乎为空,看不出来)。硬件版【全部累加完再统一做】(见循环后)。
#ifdef CPU_GELU
        if(gelu){ cpu_gelu_inplace(out_b, T, cb); dcache_flush(); }
#endif
    }
#ifndef CPU_GELU
    // 硬件 GELU:所有单头累加完成后,对整个 [T,cout] 统一做一次(hw_gelu 内部按 TOUT 组自分块)。
    //   这样恒等阵 MVM 不插在累加循环中间,不扰乱累加。
    if(gelu){
        dcache_flush();                    // 全部累加结果落 DRAM
        hw_gelu_inplace(out_addr, T, cout);// 对完整 FFN1 输出统一硬件 GELU
        dcache_invalidate();
    }
#endif
    return rc;
}

// ===================== 硬件 feature 布局(F2W:mem[T*(ch/8)+t]*16 + (ch%8)*2) =====================
//   激活按 (ch组, token, 8lane) 排:地址 = base + (ch/8*T + t)*16 + (ch%8)*2。
static inline void feat_put(uint32_t base,int T,int t,int ch,u16 v){
    unsigned a=base+((unsigned)(ch/TOUT)*T+t)*PIX+(ch%TOUT)*2;
    *(volatile u16*)a=v;
}
static inline u16 feat_get(uint32_t base,int T,int t,int ch){
    unsigned a=base+((unsigned)(ch/TOUT)*T+t)*PIX+(ch%TOUT)*2;
    return *(volatile u16*)a;
}

// CPU 版 elem 逐元素加(-DELEM_CPU):out[t,c]=a[t,c]+b[t,c],FP16。与硬件 hw_elem_add 等价。
//   ZCU102 上 elem 硬件算子的 DMA 经外部 256→128 降位器会锁死总线(matrix 类算子不会),
//   故用 CPU 软浮点加全替代(慢但正确;加速器仍做 LN/MVM/attention 等全部 matrix 算子)。
//   cache:先 invalidate 读加速器刚写的 a/b 新值,算完 flush 让 out 落 DRAM 供后续加速器读。
static void cpu_elem_add(uint32_t a_addr,uint32_t b_addr,uint32_t out_addr,int T,int cb){
    dcache_flush();        // 先写回 CPU 脏行(dcache_invalidate 是纯失效会丢脏数据!)
    dcache_invalidate();   // 再失效旧行,下面读 a/b 从 DRAM 取加速器写的新值
    for(int t=0;t<T;t++)for(int c=0;c<cb;c++){
        float v=h2f(feat_get(a_addr,T,t,c))+h2f(feat_get(b_addr,T,t,c));
        feat_put(out_addr,T,t,c,f2h(v));
    }
    dcache_flush();        // out 写回 DRAM 供后续加速器读
}

// CPU 版 GELU(仅 Tout16 下 FFN1 走 reduction 分块时用:硬件 GELU 不能跨块,由 CPU 统一做)。
//   用二阶多项式(照 gemm_gelu.v/TCAS-I,与硬件同式)→ 与 Tout8 硬件 GELU 数值一致(误差 ~0.01)。
static void cpu_gelu_inplace(uint32_t base,int T,int cout){
    for(int t=0;t<T;t++)for(int c=0;c<cout;c++){
        float x=h2f(feat_get(base,T,t,c));
        // z=x/√2; |z| clip 到 1.769; u=t-1.769; L=sgn·(α·u²+1); g=0.5(1+L); y=x·g
        float z=x*0.70710678f, az=z<0?-z:z; float sgn=z<0?-1.0f:1.0f;
        if(az>1.769f) az=1.769f;
        float u=az-1.769f; float Lp=-0.2888f*u*u+1.0f; float L=sgn*Lp;
        float g=0.5f*(1.0f+L); float y=x*g;
        feat_put(base,T,t,c,f2h(y));
    }
}

#ifdef KV_CACHE
// decode 写 K/V 行进 cache:noinline 隔离 + 基址传参(不在循环内重算 KCACHE(l))。
//   循环内重算 KCACHE(l) 用的临时寄存器会被引擎数据污染而崩(板上抓到的现场);
//   基址提前算好 + noinline 强制寄存器重装,结果不随代码布局变化。
static void __attribute__((noinline)) kv_write_row(uint32_t kcb,uint32_t vcb,
                                                   uint32_t bk,uint32_t bv,int L){
    for(int ch=0;ch<D;ch++){
        kv_put(kcb, L, ch, feat_get(bk,1,0,ch));
        kv_put(vcb, L, ch, feat_get(bv,1,0,ch));
    }
}
#endif

// ===================== 硬件 GELU(经恒等阵 MVM 触发 post-fusion)=====================
//   Tout16 时 FFN1(cin=257)>RED_MAX=192 须 reduction 分块,分块与硬件 GELU 冲突
//   (GELU 须作用完整累加和,不能对分块半成品做);CPU 软浮点(cpu_gelu_inplace)占
//   前向 ~40% 时间。做法:分块累加完的完整结果,喂回加速器过【单位阵 MVM(cin=TOUT,权重=
//   TOUT×TOUT 单位阵)+ gelu=1】→ 输出 = 输入×1 再过硬件 gemm_gelu = GELU(输入),硬件跑不占 CPU。
//   gemm_gelu 与 cpu_gelu 同式(二阶多项式,误差~0.01)→ 数值一致。
//   单位阵按 cout 维分块:feature[T,cout] 每 TOUT 通道一组,组内乘 TOUT×TOUT 单位阵。
#define A_IDENT  0x81640000u   // TOUT×TOUT 单位阵权重(F2W 布局,开机建一次,避开 A_PART=0x81600000)
static int mvm_f2w_tile(uint32_t,uint32_t,uint32_t,int,int,int,int);   // 前置声明
// 建单位阵权重(F2W:mem[(co/TOUT)*cin+ci] 的 lane co%TOUT;单位阵 = ci==co 处为 1.0,其余 0)。
static void build_identity_weight(void){
    // 一个 TOUT×TOUT 块:cin=TOUT, cout=TOUT。F2W 地址 = (co/TOUT)*cin_pad + ci,lane=co%TOUT。
    // 单头(co/TOUT=0),cin_pad=TOUT。地址 = ci*PIX + (co%TOUT)*2,ci==co 处填 1.0。
    for(int ci=0;ci<TOUT;ci++)for(int co=0;co<TOUT;co++){
        u16 v = (ci==co)? f2h(1.0f) : 0;
        *(volatile u16*)(A_IDENT + (unsigned)ci*PIX + (co%TOUT)*2) = v;
    }
    dcache_flush();
}
// 对 base[T,cout] 原地做硬件 GELU:按 TOUT 通道分块,每块过单位阵 MVM(gelu=1)。
//   不 in-place(加速器 in==out 有读写冒险,无先例):输出到独立 scratch A_GELU_OUT,再 memcpy
//   回原地(纯 16 字节搬运,非软浮点,几十倍快于 GELU,可忽略)。
// A_GELU_OUT 必须避开所有推理缓冲(如 0x81680000 会撞 LM_IN=lm_head 输入 → 板上乱码,
//   仿真不跑完整推理所以查不出)。放 0x81800000:LM_OUT(0x816C0000+100KB 到 ~0x816D9000)与
//   ids(0x81700000,64B)之后、权重蓝本(0x82000000)之前的 8MB 干净区,谁都不碰。
#define A_GELU_OUT  0x81800000u   // 硬件 GELU 输出暂存(独立,避开 LM_IN/LM_OUT/A_PART/A_IDENT)
static int g_ident_built=0;   // 单位阵懒建一次(免改各 main)
static void hw_gelu_inplace(uint32_t base,int T,int cout){
    if(!g_ident_built){ build_identity_weight(); g_ident_built=1; }
#ifndef GELU_LEGACY
    // 多-tile GELU(默认):引擎一次连发 cout/TOUT 个 tile,CPU 只发几次配置(消 64 次逐块调度)。
    //   单位阵权重【所有 tile 共享】→ WT_head_stride=0;每 tile 读 base 的下一个通道组、写 A_GELU_OUT
    //   的对应块 → in/out surface stride=T*PIX。gelu=1(head_cfg bit24)。全算完再一次 memcpy 回原地。
    //   -DGELU_LEGACY 走逐块路径(对照)。
    int total_tiles=(cout+TOUT-1)/TOUT;
    dcache_flush();                         // base 落 DRAM 供引擎读
    for(int t0=0; t0<total_tiles; t0+=HW_HEAD_MAX){
        int nt=total_tiles-t0; if(nt>HW_HEAD_MAX) nt=HW_HEAD_MAX;
        uint32_t in_b  = base       + (unsigned)t0*T*PIX;
        uint32_t out_b = A_GELU_OUT + (unsigned)t0*T*PIX;
        uint32_t head_cfg=(0u<<16)|((unsigned)nt<<8)|(unsigned)nt|(1u<<24);  // gelu_en=bit24
        GEMM_WR(WT_BASE, A_IDENT); GEMM_WR(ACT_BASE, in_b);
        GEMM_WR(ACT_HSTRIDE, PIX*T);                  // in surface stride=T*PIX → 每 tile 读下一个通道组
        GEMM_WR(ACT_GSTRIDE, PIX*T);
        GEMM_WR(OUT_BASE, out_b);
        GEMM_WR(OUT_HSTRIDE, PIX*T);                  // out surface stride=一个输出块
        GEMM_WR(OUT_GSTRIDE, PIX*T);
        GEMM_WR(WT_HSTRIDE, 0);                      // WT_head_stride=0 → 单位阵权重所有 tile 共享
        GEMM_WR(WT_GSTRIDE, PIX*TOUT);              // WT_line_stride(单位阵 reduction=TOUT)
        GEMM_WR(N, TOUT); GEMM_WR(K, TOUT); GEMM_WR(M, T);   // CHout=TOUT, Weight_Win=reduction=TOUT
        GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
        GEMM_START(GEMM_SUBFUNC_AW);
        int to=TO_POLL; uint32_t rd=0; while(rd!=1 && --to>0) rd=GEMM_DONE();
#ifndef TILE_GAP_OFF
        uart_putc('\0'); while(!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
#endif
    }
    dcache_invalidate();
    // 全 cout 一次 memcpy 回原地(替 64 次逐块 memcpy)
    volatile uint32_t*d=(volatile uint32_t*)base, *s=(volatile uint32_t*)A_GELU_OUT;
    int words=total_tiles*T*PIX/4;
    for(int w=0; w<words; w++) d[w]=s[w];
    dcache_flush();
#else
    for(int co0=0; co0<cout; co0+=TOUT){
        int cb = cout-co0; if(cb>TOUT) cb=TOUT;
        uint32_t blk = base + (unsigned)(co0/TOUT)*T*PIX;   // 本通道组 feature 起址(原地)
        // 单位阵 MVM:in=blk, wt=单位阵, out=A_GELU_OUT, gelu=1 → out = GELU(in×I) = GELU(in)。
        mvm_f2w_tile(A_IDENT, blk, A_GELU_OUT, T, cb, cb, 1);
        dcache_invalidate();
        // 搬回原地(纯字节拷,一个 TOUT 通道组 = T 行 × PIX 字节)
        volatile uint32_t*d=(volatile uint32_t*)blk, *s=(volatile uint32_t*)A_GELU_OUT;
        for(int w=0; w<T*PIX/4; w++) d[w]=s[w];
        dcache_flush();
    }
#endif
}

// ===================== 嵌入:x[t] = wte[id[t]] + wpe[t](CPU 查表,写硬件布局) =====================
//   wte/wpe 蓝本是 FP16 行主序 (V,D)/(P,D)。查表相加转 FP16 存到 feature 布局。
static void embed(uint32_t out_base,const u16*wte,const u16*wpe,const int*ids,int T){
    for(int t=0;t<T;t++){
        const u16*we=wte+(unsigned)ids[t]*D;
        const u16*wp=wpe+(unsigned)t*D;
        for(int c=0;c<D;c++){
            float v=h2f(we[c])+h2f(wp[c]);
            feat_put(out_base,T,t,c,f2h(v));
        }
    }
}
#ifdef KV_CACHE
// KV cache decode:只嵌入 1 个 token(id=tok_id,位置=pos)→ 1 行 feature(T=1)。
static void embed_one(uint32_t out_base,const u16*wte,const u16*wpe,int tok_id,int pos){
    const u16*we=wte+(unsigned)tok_id*D;
    const u16*wp=wpe+(unsigned)pos*D;
    for(int c=0;c<D;c++){
        float v=h2f(we[c])+h2f(wp[c]);
        feat_put(out_base,1,0,c,f2h(v));
    }
}
#endif

// ===================== 分段计时插桩(-DTS_PROF,零开销门控)=====================
//   拆 fwd:每层各阶段累计 cycle,TS_TIME 主循环每 token 打印+清零。用数据定优化优先级。
#ifdef TS_PROF
static unsigned prof_cyc(void){ unsigned c; __asm__ volatile("csrr %0, 0xC00":"=r"(c)::"memory"); return c; }
// 0=LN 1=QKV 2=ATTN 3=WO 4=BIAS(wo_b+ff2_b) 5=RES(残差×2) 6=FFN1+GELU 7=FFN2 8=LMH_MVM 9=LMH_ARGMAX
static unsigned g_prof[10];
unsigned g_gelu;   // F1G_PROF:f1g 里硬件 GELU 单独计时(其余归 g_prof[6]=MVM 部分)
static const char*g_prof_nm[10]={"ln","qkv","attn","wo","bias","res","f1g","f2","lmv","larg"};
#define PROF_T0  unsigned _pc0=prof_cyc()
#define PROF_ADD(i) do{ unsigned _n=prof_cyc(); g_prof[i]+=_n-_pc0; _pc0=_n; }while(0)  /* 结算段i+开启下段 */
#else
#define PROF_T0
#define PROF_ADD(i)
#endif

// -DATTN_PROF:attention 内部三分账(拆 attn 56ms):0=shuffle搬字节 1=hw发射+轮询 2=cache维护。
#ifdef ATTN_PROF
static unsigned g_ap[3];
static unsigned _ap0;                       // 单一游标(整个 attention 循环内复用,勿在块内重定义)
static const char*g_ap_nm[3]={"shuf","hwd","cache"};
#define AP_T0   do{ _ap0=prof_cyc(); }while(0)
#define AP_ADD(i) do{ unsigned _n=prof_cyc(); g_ap[i]+=_n-_ap0; _ap0=_n; }while(0)
#else
#define AP_T0
#define AP_ADD(i)
#endif

// ===================== 残差:out = a + b(逐元素,硬件布局)=====================
//   走 elem 硬件:分段计时显示 CPU 软浮点残差占 fwd 41%(278ms/token,16次×4096元素)。
//   elem 一次调用整个 [T,D](Cin/Tout=D/16=16 组,Win=T),布局与 feature 逐字节一致零 reshape。
//   -DCPU_RES 走 CPU 软浮点(对照)。
static void residual(uint32_t out_base,uint32_t a_base,uint32_t b_base,int T){
#ifdef CPU_RES
    for(int t=0;t<T;t++)for(int c=0;c<D;c++){
        float v=h2f(feat_get(a_base,T,t,c))+h2f(feat_get(b_base,T,t,c));
        feat_put(out_base,T,t,c,f2h(v));
    }
#else
    dcache_flush();                       // a/b 若有 CPU 脏行(如 bias 循环刚写过)先落 DRAM
    hw_elem_add(a_base, b_base, out_base, T, D);   // 硬件逐元素加,内含 done 轮询
    dcache_invalidate();                  // 硬件写的 out,CPU 后续读须失效
#endif
}

// ===================== FP32→FP20(bit-exact 照 verify real_to_FP20)=====================
static uint32_t real_to_FP20(unsigned FP32_i){
    unsigned s=(FP32_i>>31)&1, e=(FP32_i>>23)&0xff, f=FP32_i&0x7fffff;
    unsigned o_e,o_m;
    if(e<84) return (s<<19);
    if(e>=159) return (s<<19)|(0x3e<<13)|0x1fff;
    if(e>=97){ o_e=e-96; unsigned m=f>>10; if((f>>9)&1){m+=1; if(m>=0x2000){m=0;o_e++;}} o_m=m&0x1fff; }
    else { o_e=0; unsigned mant=(1u<<23)|f; unsigned r=97-e; unsigned m=mant>>(r+10); if((mant>>(r+9))&1)m+=1; o_m=m&0x1fff; }
    return (s<<19)|((o_e&0x3f)<<13)|(o_m&0x1fff);
}
static uint32_t f32_to_fp20(float x){ unsigned X=*(unsigned*)&x; return real_to_FP20(X); }

// ===================== LayerNorm:硬件 LN(ln 窗口,LN_START)=====================
//   in/out 硬件 feature 布局;gamma/bias 蓝本 FP16 (D,)。CHIN=D。
static int hw_layernorm(uint32_t gb_addr,uint32_t in_addr,uint32_t out_addr,int T){
    int chin_dt=(D+TOUT-1)/TOUT;
    uint32_t fp20=f32_to_fp20(1.0f/(float)D);
    // LN 的 surface/line stride 不乘 chin_dt(照 verify:PIXEL*WIN*HIN / PIXEL*WIN)。
    //   套用 MVM 的 PIX*T*chin_dt 会让通道组读地址跨度 ×32 → 读散乱数据 → 方差小 18 倍。
    LN_WR(GB_BASE, gb_addr);
    LN_WR(IN_BASE, in_addr);
    LN_WR(IN_GSTRIDE, PIX*T*1); // IN surface/line(HIN=1)
    LN_WR(OUT_BASE, out_addr);
    LN_WR(OUT_GSTRIDE, PIX*T*1); // OUT surface/line
    LN_WR(N, D);
    // HIN
    LN_WR(M, T);            // WIN
    LN_WR(M_VALID, T);            // pixel_in
    LN_WR(INV_N, fp20);
    LN_WR(NORM, 0);           // 归一化方式:LayerNorm
#ifdef LN_PROBE
    uart_puts("    [ln] CSR 写完,发 start...\n");
#endif
    LN_START(LN_SUBFUNC_NORM);
#ifdef LN_PROBE
    uart_puts("    [ln] start 发完,等 done...\n");
#endif
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=LN_DONE();
#ifdef LN_PROBE
    { uart_puts("    [ln] 轮询结束 to="); print_dec(to); uart_puts(" rd="); print_dec((int)rd); uart_puts("\n"); }
#endif
    return to>0?0:1;
}

// ===================== Softmax:硬件(softmax 窗口,SOFTMAX_START),注意力矩阵每行 =====================
//   T×T 注意力矩阵(硬件布局),per-row softmax。因果掩码由 NEED_MASK 处理。
//   need_mask:1=因果掩码(行 t 只看列 ≤t,prefill 用);0=不掩码(KV cache decode:
//     只有 1 行=当前 token,它能看全部历史列,若按 row0 掩码会错误屏蔽 → 必须关)。
static int hw_softmax_m(uint32_t in_addr,uint32_t out_addr,int T,int need_mask){
    int cdt=(T+TOUT-1)/TOUT;
    SOFTMAX_WR(MASK, need_mask);   // NEED_MASK(因果)
    SOFTMAX_WR(IN_BASE, in_addr);
    SOFTMAX_WR(HSTRIDE, PIX*T*cdt); SOFTMAX_WR(IN_GSTRIDE, PIX*T);
    SOFTMAX_WR(OUT_BASE, out_addr);
    SOFTMAX_WR(OUT_GSTRIDE, PIX*T);
    SOFTMAX_WR(HEADS, 1);          // FEATURE_HEAD
    SOFTMAX_WR(N, T); SOFTMAX_WR(M, T); SOFTMAX_WR(MASK_OFFSET, 0);
    
    SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX);
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=SOFTMAX_DONE();
    return to>0?0:1;
}
static int hw_softmax(uint32_t in_addr,uint32_t out_addr,int T){
    return hw_softmax_m(in_addr,out_addr,T,1);   // 默认因果掩码(现役路径不变)
}
// KV decode 专用:softmax 1 行 × n 列,无掩码(当前 token 看全部历史)。
//   与 hw_softmax_m 的差别:行数(w_in,+12)=1 与列数(token_in,+11)=n 分开配,
//   stride 按 Win=1 算(照 docs/Softmax算子文档 §3:head=PIX*Win*cdt,line=PIX*Win)。
//   padding lane(≥n)硬件 mask 逻辑自动补 -65504,CPU 不用清。
static int hw_softmax_1xn(uint32_t in_addr,uint32_t out_addr,int n){
    int cdt=(n+TOUT-1)/TOUT;
    SOFTMAX_WR(MASK, 0);                        // mask_en = 0(=KV_cache_mode)
    SOFTMAX_WR(IN_BASE, in_addr);
    SOFTMAX_WR(HSTRIDE, PIX*cdt); SOFTMAX_WR(IN_GSTRIDE, PIX);     // Win=1
    SOFTMAX_WR(OUT_BASE, out_addr);
    SOFTMAX_WR(OUT_GSTRIDE, PIX);
    SOFTMAX_WR(HEADS, 1);                       // heads = 1
    SOFTMAX_WR(N, n);                       // n = softmax 的长度
    SOFTMAX_WR(M, 1);                       // m = 行数 = 1
    // effect_pixel=n-last_token
    SOFTMAX_WR(MASK_OFFSET, 0);                       // mask_offset = 0
    
    SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX);
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=SOFTMAX_DONE();
    return to>0?0:1;
}

// ===================== MVM TRP(AV 用):[T×T]×[T×hd],reduction=T =====================
static int mvm_trp(uint32_t wt_addr,uint32_t in_addr,uint32_t out_addr,int T,int cin,int cout){
    int cin_dt=(cin+TOUT-1)/TOUT, cout_dt=(cout+TOUT-1)/TOUT;
    uint32_t head_cfg=(0u<<16)|1u;          // 1 批(heads = 1)
    GEMM_WR(WT_BASE, wt_addr); GEMM_WR(ACT_BASE, in_addr);
    GEMM_WR(ACT_HSTRIDE, PIX*T*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*T);
    GEMM_WR(OUT_BASE, out_addr); GEMM_WR(OUT_HSTRIDE, PIX*T*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*T);
    GEMM_WR(WT_HSTRIDE, PIX*cin*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin);
    GEMM_WR(K, cin);        // TRP: CH=CHin
    GEMM_WR(N, T); GEMM_WR(M, T);
    GEMM_WR(SCALE, 0x3e000);    // rsqrt=1.0(FP20):AV 不缩放(softmax 已归一化);填 0x38000=0.125 会让 AV 小 8 倍
    GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_ABT);       // trp start
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=GEMM_DONE();
    return to>0?0:1;
}

// decode QK 广播版(板级微探针(g)逐值==CPU 金标准):
//   T=1 矩形形状引擎不支持(WEIGHT_WIN/FEATURE_WIN 方阵语义,T=1 时每组只算第1列——微探针(a))。
//   解法:Q 单行 + in stride=0(硬件行广播)+ 生产验证过的【方阵】寄存器 → 引擎算 Lp 行
//   全同 query 的 [Lp,Lp] 分数,用行 Lp-1。零 CPU 拷贝;多算的行随权重流近免费。
//   K=cache 头切片(单头恰 1 通道组,行连续 → compact 读法即对,无需 strided)。
// decode QK:Q 复制成 Lp 行紧凑 → 标准 mvm_trp(方阵)。
//   不能用 IN_SURFACE_STRIDE=0 做"行广播"省掉复制:TRP 模式不支持 surface stride=0 广播
//   query 行(同 TRP 不支持 T=1 矩形一族,引擎对 TRP 输入几何极挑),算出全错分数。
//   板级 QK_DUMP 三级隔离:紧凑K无罪/IN_LINE_STRIDE无关/IN_SURFACE_STRIDE=标准值即逐字节==聚合法。
//   代价:每头 CPU 复制 Lp×HD≈16×16 个数(~µs/头);换 decode 数值与稳妥法/Python 位精确。
//   Q_BCAST scratch 避开 KV cache(0x86800000+)与推理缓冲。
#define Q_BCAST 0x81900000u
// Q 复制成 Lp 行:noinline(防布局敏感的引擎数据回写野值,如 0x9d04)
static void __attribute__((noinline)) q_replicate(uint32_t dst,uint32_t q1,int Lp,int cin){
    for(int t=0;t<Lp;t++)for(int c=0;c<cin;c++)
        feat_put(dst, Lp, t, c, feat_get(q1, 1, 0, c));
}
static int mvm_trp_bcast(uint32_t k_head,uint32_t q1,uint32_t out_addr,int Lp,int cin){
#ifdef Q_ROW1
    // 真 1 行 Q 的 QK(按 RTL:引擎原生支持 1 行输入):
    //   "TRP 不支持 T=1 矩形"的表象来自 WEIGHT_WIN/FEATURE_WIN 配反,不是 RTL 限制。
    //   RTL 语义(有金标准 acc_mvmtrp_verify.c bit-accurate 佐证):
    //     FEATURE_WIN=Q 行数(输出行);WEIGHT_WIN=score 列数=Lp(K 行数);
    //     CH=CHin=reduction=HD。输出列数由 FEATURE_WIN→写回 DMA .w(Wout=Feature_Win)。
    //   配反(WEIGHT_WIN=1/FEATURE_WIN=17)时只写第0列:板级微探针(a)读到 143 0 0 0。
    //   正确:FEATURE_WIN=1(Q 一行),WEIGHT_WIN=Lp(K 有 Lp 行=Lp 列 score)。
    //   TRP 正好匹配 QK:K 本就 [Lp×HD] cache 布局,TRP 转置直接吃,免 CPU 转 K,自带 1/√d。
    //   不需要 q_replicate 由 CPU 读引擎数据(野值雷触发点),且少算 Lp-1 行(更快)。
    int cin_dt=(cin+TOUT-1)/TOUT, cout_dt=(Lp+TOUT-1)/TOUT;
    uint32_t head_cfg=(0u<<16)|1u;          // 1 批(heads = 1)
    GEMM_WR(WT_BASE, k_head); GEMM_WR(ACT_BASE, q1);
    // feature(Q)侧:HEIGHT=Feature_Win=1(1 行);head stride=PIX*1*cin_dt,line=PIX*1
    GEMM_WR(ACT_HSTRIDE, PIX*1*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*1);
    // 输出:HEIGHT=1 行,CHout=Lp 列;head=PIX*1*cout_dt,line=PIX*1
    GEMM_WR(OUT_BASE, out_addr); GEMM_WR(OUT_HSTRIDE, PIX*1*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*1);
    // 权重(K):与方阵版同(K cache 切片不变):WT_HEAD_STRIDE=PIX*cin*cout_dt,WT_LINE_STRIDE=PIX*cin
    GEMM_WR(WT_HSTRIDE, PIX*cin*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin);
    GEMM_WR(K, cin);          // k = 归约长度(通道数)=reduction=HD
    GEMM_WR(N, Lp);           // Weight_Win=score 列数=Lp(K 行数)
    GEMM_WR(M, 1);            // Feature_Win=Q 行数=1
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_ABT);
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=GEMM_DONE();
#ifndef TILE_GAP_OFF
    uart_putc('\0'); while(!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
#endif
    return to>0?0:1;
#else
    q_replicate(Q_BCAST, q1, Lp, cin);
    dcache_flush();
    return mvm_trp(k_head, Q_BCAST, out_addr, Lp, cin, Lp);   // 标准方阵 QK(CPU复制Q)
#endif
}
// decode AV 行直读版:输出 1 行(F2W T=1 数值已验:KV_T1_TEST),in 直指 [in_T,cin]
//   概率面的第 in_row 行(组步长=PIX*in_T),V=cache 头切片(行连续;cout=HD 单 tile)。
//   单块派发(cin=reduction 须 ≤RED_MAX,否则 V 装不进权重缓存挂死);cin>RED_MAX 用下面的分块版。
static int mvm_f2w_avrow_1blk(uint32_t v_head,uint32_t smax_base,int in_T,int in_row,
                              uint32_t out_addr,int cin,int cout){
    int cin_dt=(cin+TOUT-1)/TOUT, cout_dt=(cout+TOUT-1)/TOUT;
    GEMM_WR(WT_BASE, v_head); GEMM_WR(ACT_BASE, smax_base+(unsigned)in_row*PIX);
    GEMM_WR(ACT_HSTRIDE, PIX*in_T*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*in_T);
    GEMM_WR(OUT_BASE, out_addr); GEMM_WR(OUT_HSTRIDE, PIX*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX);
    GEMM_WR(WT_HSTRIDE, PIX*cin*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin);
    GEMM_WR(N, cout); GEMM_WR(K, cin); GEMM_WR(M, 1);
    GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, 1); GEMM_WR(POST, 0); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);
    { int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=GEMM_DONE();
#ifndef TILE_GAP_OFF
      uart_putc('\0');
      while(!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
#endif
      if(to<=0) return 1; }
    return 0;
}
// 长序列 AV:reduction=cin=Lp。当 Lp>RED_MAX(Tout16=256 行)时,
//   V 权重装不进 8KB 权重缓存(S_WT_BUF_LOG2BITS,深度=(1<<16)/(16*TOUT))→引擎等不到 done 挂死。
//   因此沿 reduction(cin) 分块,每块 ≤RED_MAX,部分和用 hw_elem_add 累加(照 mvm_f2w 分块模式)。
//   AV: out[1,cout=HD] = prob[1,cin=Lp] @ V[cin=Lp 行, cout=HD]。
//     V 第 ci0 块权重(F2W blob 布局 mem[(co/TOUT)*cin_pad+ci]):此处 cout=HD=TOUT 单组,
//       cin_pad=cin(V cache 无 pad,行连续)→ 块权重起址 = v_head + ci0*PIX。
//     prob 第 ci0 块(feature [in_T,cin] 布局):第 ci0 通道组 = smax_base + in_row*PIX + (ci0/TOUT)*in_T*PIX。
//   每块调 mvm_f2w_avrow_1blk(cin=cbk);块间 hw_elem_add(out, A_PART, out, 1, cout)。
static int mvm_f2w_avrow(uint32_t v_head,uint32_t smax_base,int in_T,int in_row,
                         uint32_t out_addr,int cin,int cout){
    // cin(=reduction=Lp)≤RED_MAX:单块直派(V 装得进权重缓存)。
    //   cin>RED_MAX:V 装不进缓存会挂死——靠【扩缓存(+define+s_WT_BUF_LOG2BITS=17)+ RED_MAX=512】
    //   把 RED_MAX 抬到 512,Lp≤496(gen 上限)全放得进,不走分块(AV_BLOCK 分块路径地址有误,默认不用)。
    //   -DAV_BLOCK 启用分块(实验,地址待修);默认单块。
#ifdef AV_BLOCK
    if(cin>RED_MAX){
        uint32_t AVR_PART = 0x81680000u;
        int rc=0, first=1;
        for(int ci0=0; ci0<cin; ci0+=RED_MAX){
            int cbk=cin-ci0; if(cbk>RED_MAX) cbk=RED_MAX;
            uint32_t v_b   = v_head + (unsigned)ci0*PIX;
            uint32_t prob_b= smax_base + (unsigned)(ci0/TOUT)*in_T*PIX;
            uint32_t dst   = first? out_addr : AVR_PART;
            rc |= mvm_f2w_avrow_1blk(v_b, prob_b, in_T, in_row, dst, cbk, cout);
            if(!first){ dcache_invalidate(); hw_elem_add(out_addr, AVR_PART, out_addr, 1, cout); }
            else       dcache_flush();
            first=0;
        }
        dcache_invalidate();
        return rc;
    }
#endif
    return mvm_f2w_avrow_1blk(v_head,smax_base,in_T,in_row,out_addr,cin,cout);
}
// KV cache strided TRP(QK^T 用):K 按【MAX_TOKEN 固定步长】存 cache,读前 Lp 个 K token。
//   QK^T:score[tq][tk] = sum_ch Q[tq][ch]*K[tk][ch]。reduction=cin(=HD 通道),cout=Lp(K token 数)。
//   K(=wt/weight 侧)feature 布局:通道组步长在 cache 里=MAX_TOKEN*PIX(≠现役 T*PIX)。
//   in(=Q)是紧凑的(T 行),按 T 步长;仅 K 的通道组步长解绑成 tk_stride(=MAX_TOKEN)。
//   T=输出行数(query 数);cout=Lp(K token 数=输出列数);cin=HD。
//   注意:WT_LINE_STRIDE(reg10)是 cout 组步长,不是通道组步长——本函数按后者使用,已弃用,仅留档。
static int mvm_trp_strided(uint32_t wt_addr,uint32_t in_addr,uint32_t out_addr,
                           int T,int cin,int cout,int tk_stride){
    int cin_dt=(cin+TOUT-1)/TOUT, cout_dt=(cout+TOUT-1)/TOUT;
    uint32_t head_cfg=(0u<<16)|1u;          // 1 批(heads = 1)
    GEMM_WR(WT_BASE, wt_addr); GEMM_WR(ACT_BASE, in_addr);
    GEMM_WR(ACT_HSTRIDE, PIX*T*cin_dt); GEMM_WR(ACT_GSTRIDE, PIX*T);   // in(=Q)紧凑 T 步长
    GEMM_WR(OUT_BASE, out_addr); GEMM_WR(OUT_HSTRIDE, PIX*T*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*T);
    GEMM_WR(WT_HSTRIDE, PIX*tk_stride*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*tk_stride);  // K 通道组物理步长=tk_stride(MAX_TOKEN)
    GEMM_WR(K, cin);        // TRP: CH=CHin=reduction
    GEMM_WR(N, T); GEMM_WR(M, T);
    GEMM_WR(SCALE, 0x3e000);
    GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25)); GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_ABT);
    int to=TO_POLL; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=GEMM_DONE();
#ifndef TILE_GAP_OFF
    uart_putc('\0');
    while(!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
#endif
    return to>0?0:1;
}

// ===================== 权重蓝本布局(离线排好,程序按偏移取)=====================
//   头部:magic + 各段偏移。段顺序:每层 [wq wk wv wo ff1 ff2] (F2W流序) + bias/LN/emb。
//   为简化裸机,这里约定固定偏移布局(打包脚本 pack_ts_blob.py 生成同款)。
typedef struct {
    unsigned magic;         // 0x54533842 "TS8B"
    unsigned d, nl, nh, ffn, vocab;
    unsigned off_wte, off_wpe, off_lnf;    // 顶层
    unsigned off_layer[8][10];             // 每层:wq wk wv wo ff1 ff2 wo_b ff1_b ff2_b ln(g/b×2打包)
} ts_hdr;

// ===================== 权重块布局(F2W:mem[cin*(co/8)+ci]*16+(co%8)*2)=====================
//   离线权重已排好;但注意力的 K/V 是在线生成的,需裸机排成 weight 布局。
static inline void wt_put_f2w(uint32_t base,int cin,int ci,int co,u16 v){
    unsigned a=base+((unsigned)(co/TOUT)*cin+ci)*PIX+(co%TOUT)*2;
    *(volatile u16*)a=v;
}

// ===================== 注意力核(逐头,head_dim=16)=====================
//   Q/K/V:[T,D] feature 布局(D=NH*HD)。逐头:
//     1) 提 Q_head(feature,reduction=HD)、K_head 排成 weight(F2W,[HD,T])
//     2) QK^T = Q_head @ K_head^T → att[T,T](mvm_f2w,cin=HD,cout=T)
//     3) softmax(att)(因果)
//     4) AV = att @ V_head → O_head[T,HD](mvm_trp,cin=T,cout=HD;V_head 排 weight)
//   O 拼回 [T,D] feature 布局。用 A_TMP2/A_TMP3 存中间 att / K-weight。
#define A_TMP2  0x80900000u   // 注意力矩阵 att[T,T]
#define A_TMP3  0x80B00000u   // K/V 在线 weight 暂存
#define A_TMP4  0x80D00000u   // Q_head/V_head feature 暂存
#define A_SMAX  0x81100000u   // softmax 输出(与输入分离,勿 in-place;硬件 softmax in-place 不提交写)
#ifdef CHAT_TRACE
#define TRC(s) uart_puts(s)
#define TRCD(s,v) do{ uart_puts(s); print_dec(v); uart_puts(">>"); }while(0)
// 带返回码的算子标记:<<n1:0>>=done,<<n1:1>>=轮询超时。若输出永远停在某标记前
//   = CPU 冻结(CSR 总线挂死);若标记带 :1 慢慢往前爬 = 引擎死但总线活。两种病因不同。
#define TRCRC(tag,call) do{ int _r=(call); uart_puts(tag); print_dec(_r); uart_puts(">>"); }while(0)
#else
#define TRC(s)
#define TRCD(s,v)
#define TRCRC(tag,call) do{ (void)(call); }while(0)
#endif
// noinline 抽函数:多个 no-KV 布局在 Q提取循环后 MMIO 派发用的 t1
//   恒变 0xf(=andi lane掩码结果),确定性、随编译布局出现/消失——疑 CPU 双发射把循环内
//   andi 结果写回错寄存器(t1 是 caller-saved,内联时与外层 MMIO 指针同居)。抽成独立
//   函数后编译器【必须】在调用后重装 caller-saved 指针 → 结构性免疫,不赌指令配对。
//   (空 asm 屏障无效:load/store 本就有序,codegen 不变。RTL 根因未定位。)
static void __attribute__((noinline)) copy_q_head(uint32_t dst,uint32_t Q,int T,int c0){
    for(int t=0;t<T;t++)for(int d=0;d<HD;d++)
        feat_put(dst,T,t,d, feat_get(Q,T,t,c0+d));
}
static void __attribute__((noinline)) merge_o_head(uint32_t O,uint32_t src,int T,int c0){
    for(int t=0;t<T;t++)for(int d=0;d<HD;d++)
        feat_put(O,T,t,c0+d, feat_get(src,T,t,d));
}
// KV_AV_SQ 用:src[srcT,HD] 第 row 行 → O(T=1) 的 c0 起 16 通道(noinline 纪律)
static void __attribute__((noinline)) merge_o_row(uint32_t O,uint32_t src,int srcT,int row,int c0){
    for(int e=0;e<HD;e++) feat_put(O,1,0,c0+e, feat_get(src,srcT,row,e));
}
static void attention(uint32_t Q,uint32_t K,uint32_t V,uint32_t O,int T){
    for(int hh=0;hh<NH;hh++){
        int c0=hh*HD;
#ifndef QK_LEGACY
        // QK^T feature 直读(默认;K 走 TRP 模式,板上位精确,attn 56→32ms)。
        //   QK^T reduction=HD(通道),TRP 模式 lane=reduction=通道,feature-K lane 也是通道 → 对上。
        //   关键:K 走 TRP(不是 F2W!)。用 mvm_f2w 读 K 模式不对,结果半对半错。
        //   K_head = base + (c0/TOUT)*T*PIX(feature 通道组偏移);K 走 TRP。
        //   Q:默认仍 CPU 提取(-DQ_DIRECT 试直读——上板测 Q 直读会让故事后段偏,故默认关)。
        //   -DQK_LEGACY 走 CPU 提取 Q + 排 K-weight + mvm_f2w 路径(对照)。
        uint32_t k_head = K + (unsigned)(c0/TOUT)*T*PIX;
#ifdef Q_DIRECT
        uint32_t q_in = Q + (unsigned)(c0/TOUT)*T*PIX;   // Q 直读(实验,有误差)
        AP_ADD(1);
#else
        AP_T0;
        copy_q_head(A_TMP4, Q, T, c0);   // Q CPU 提取(位精确;noinline 见上)
        uint32_t q_in = A_TMP4;
        AP_ADD(0); dcache_flush(); AP_ADD(2);
#endif
        TRCD("<<h",hh);
        TRCRC("<<qk:", mvm_trp(k_head, q_in, A_TMP2, T, HD, T));
        AP_ADD(1);
        TRCRC("<<sm:", hw_softmax(A_TMP2, A_SMAX, T));
        AP_ADD(1);
#else
        // --- 提 Q_head 到 feature 布局(reduction=HD)---
        AP_T0;
        for(int t=0;t<T;t++)for(int d=0;d<HD;d++)
            feat_put(A_TMP4,T,t,d, feat_get(Q,T,t,c0+d));
        // --- K_head 排成 F2W weight [HD(reduction) × T(out)]: Wt[chin=d][chout=t]=K[t][d] ---
        for(int t=0;t<T;t++)for(int d=0;d<HD;d++)
            wt_put_f2w(A_TMP3,HD,d,t, feat_get(K,T,t,c0+d));
        AP_ADD(0);   // shuffle: Q提取+K排weight
        // CPU 刚写完 Q_head/K-weight,必须写回 DRAM 加速器才读得到(0x8 区写回缓存)。
        dcache_flush(); AP_ADD(2);   // cache
        // --- QK^T = Q_head @ K^T → att[T,T](GPT-Neo 不缩放)---
        TRCD("<<h",hh);
        TRCRC("<<qk:", mvm_f2w(A_TMP3, A_TMP4, A_TMP2, T, HD, T, 0));
        // --- softmax(因果): 输入 A_TMP2 → 输出 A_SMAX(分离缓冲,硬件 softmax in-place 不提交写)---
        TRCRC("<<sm:", hw_softmax(A_TMP2, A_SMAX, T));
        AP_ADD(1);   // hwdispatch: QK^T + softmax
#endif
        // 加速器刚写完 softmax,丢弃 CPU 陈旧行再排 V-weight。
        dcache_invalidate(); AP_ADD(2);
        // --- V_head 排成 TRP weight ---
        //   V-weight 的 key 组步长必须 = T(reduction),不是 HD!
        //     mvm_trp 用 WT_LINE_STRIDE=PIX*cin=PIX*T 告诉硬件读步长=T;写时也必须用 T。
        //     组步长用 HD 时只在 T==HD==16 成立,T=17 → 第2组 key 的 V 读错位 → AV 错
        //     (板上逐算子诊断 + host 复现)。
        //     正确布局 mem[(t/8)*T + d],lane=t%8 ⇒ wt_put_f2w(base, T, d, t)。
#ifndef AV_TRP_LEGACY
        // AV feature 直读(默认;EdgeLLM 分段连续转置):不排 V-weight,直接把 V 的 feature 布局
        //   当 F2W weight 喂。原理:AV reduction=T(token),F2W blob 布局 mem[(co/TOUT)*cin+ci]
        //   当 cin=T 时 = feat 布局 mem[(ch/TOUT)*T+t] 逐字节相同;阵列 F2W 的 [j][i] 寄存器转置
        //   替 CPU 做 lane↔token 转置。头 hh 的 V 切片 = V + (c0/TOUT)*T*PIX(feature 通道组偏移)。
        //   板上位精确:故事逐字一致,attn 56→45ms,shuf 46→36。纯固件,不依赖 bit 版本。
        //   -DAV_TRP_LEGACY 走 CPU 排 V-weight + mvm_trp 路径(对拍/排障用)。
        {
            uint32_t v_head = V + (unsigned)(c0/TOUT)*T*PIX;   // 头 hh 的 feature-V 切片基址
            TRCRC("<<av:", mvm_f2w(v_head, A_SMAX, A_TMP4, T, /*cin=*/T, /*cout=*/HD, 0));
        }
        AP_ADD(1);   // hwdispatch: AV(直读,无 shuffle/flush)
        dcache_invalidate(); AP_ADD(2);
#else
        AP_T0;
        for(int t=0;t<T;t++)for(int d=0;d<HD;d++)
            wt_put_f2w(A_TMP3,T,d,t, feat_get(V,T,t,c0+d));
        AP_ADD(0);   // shuffle: V排weight
        dcache_flush(); AP_ADD(2);
        // --- AV = softmax @ V_head → O_head[T,HD](trp,reduction=T;A_SMAX 作 feature)---
        TRCRC("<<av:", mvm_trp(A_TMP3, A_SMAX, A_TMP4, T, T, HD));
        AP_ADD(1);   // hwdispatch: AV
        dcache_invalidate(); AP_ADD(2);
#endif
        // --- O_head 拼回 O 的 [c0, c0+HD) 切片 ---
        AP_T0;
        merge_o_head(O, A_TMP4, T, c0);   // noinline 见 attention 前注释
        AP_ADD(0);   // shuffle: O拼回
    }
}

#ifdef KV_CACHE
// ===================== KV cache decode attention(单 query 行,K/V 读 cache)=====================
//   decode 第 L 个 token:Q 只 1 行(第 L 个),K/V 是 cache 里前 Lp=L+1 行。
//   每头:QK^T=[1×HD]×[Lp×HD]→score[1,Lp];softmax(不掩码);AV=[1,Lp]×[Lp×HD]→O[1,HD]。
//   Q1 是本步 decode 算出的 QKV 的 Q(1 行,feature 布局 T=1);Kc/Vc 是 KCACHE/VCACHE(本层)。
//   O 输出 1 行(feature 布局 T=1)。用已实测位精确的 mvm_trp_strided / mvm_f2w_tile_strided。
//   稳妥法(-DKV_ATTN_SAFE,零几何猜测):把 cache 的 K/V 聚成紧凑 [Lp,D],Q 拼成 [Lp,D](末行=当前
//     query,其余行也填当前 query——只取末行输出),然后【直接调用现役 attention()】(已板级验证的
//     完整几何:QK direct-read + softmax 因果掩码 + AV direct-read),取 O 末行(Lp-1)。
//     因果掩码下末行看全部 0..Lp-1 = decode 要的"当前 token 看全历史"。100% 复用验证过的路径。
//     代价:attention O(Lp²)(QKV/FFN 已 T=1 省算是大头)。
//   聚合 buffer 必须放【32M 程序/栈区(0x80000000-0x82000000)之外】——0x819xxxxx 在栈区
//     (_stack_top=0x81FFFFF0 往下长),深调用会撞坏栈致板上跑飞(sim 不一定崩,板上必崩)。
//     放 KV cache 区之后(0x86c00000 之上,权重蓝本+KV 之外的高 DRAM)。每 512KB。
#define KV_QF  0x87000000u   // 聚合 Q [Lp,D]
#define KV_KF  0x87080000u   // 聚合 K [Lp,D]
#define KV_VF  0x87100000u   // 聚合 V [Lp,D]
#define KV_OF  0x87180000u   // attention 输出 [Lp,D]
static void attention_decode(uint32_t Q1,uint32_t Kc,uint32_t Vc,uint32_t O,int Lp){
#ifndef KV_ATTN_SAFE
    // 直读版(默认):每头 3 次硬件派发,CPU 零搬数,真 O(Lp)。
    //   QK:mvm_trp_strided 直读 K cache(通道组步长=MAX_TOKEN,板/sim 位精确原语);
    //   softmax:hw_softmax_1xn(1 行×Lp,无掩码=KV_cache_mode);
    //   AV:mvm_f2w_tile_strided 直读 V cache(reduction=Lp,物理步长=MAX_TOKEN);
    //   输出每头直接落 O+hh*PIX(HD==TOUT→每头恰 1 通道组,T=1 组连续,零拼回)。
    //   全程加速器互传,无 CPU 读写 → 循环内不需要任何 dcache 操作。
    //   对拍harness:KV_ATTN_TEST(-DKV_ATTN_SAFE 可切回稳妥法对照)。
    // 用 compact 原语直读 cache:单头 cache 切片(HD=16=恰 1 通道组)
    //   内部 token 行本就【连续】(kv_put: +t*PIX),= 紧凑 [MAX_TOKEN,16] 块 → compact 读法即正确。
    //   mvm_trp_strided 的 WT_LINE_STRIDE 填 MAX_TOKEN 是语义错误:TRP 的 WT_LINE_STRIDE 是【cout 组步长】
    //   (每 16 个 K token 一跳,应=16*PIX),非通道组步长——Lp≤16 单组时该参数不起作用,
    //   Lp≥17 第二组跳到空内存 → 高头分数为零(板级三级取证)。
    // 现行方案(板级微探针(g)验证):QK 广播方阵(生产同形→行 Lp-1 位精确)+
    //   softmax 生产同形因果方阵(行 Lp-1 全可见=decode 语义)+ AV 行直读(F2W T=1 已验)。
    //   零 CPU 拷贝。注:方阵为 O(Lp²) 硬件算(行随权重流,Lp≤百级近免费);
    //   真 O(n) 需 RTL 原生 KV 模式(FEATURE_WIN=Token-last_token 语义打通)。
    for(int hh=0;hh<NH;hh++){
        uint32_t k_head = Kc + (unsigned)hh*MAX_TOKEN*PIX;
        uint32_t v_head = Vc + (unsigned)hh*MAX_TOKEN*PIX;
        uint32_t q_in   = Q1 + (unsigned)hh*PIX;
#ifdef ATTN_STEP
        // attention 内部细标记(仅 hh==0,定位 QK/softmax/AV 哪个挂):挂死时最后标记=卡住的派发
#define AS(s) do{ if(hh==0){ uart_puts(s); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} } }while(0)
#else
#define AS(s)
#endif
#ifdef Q_ROW1
        // 真 1 行 QK:A_TMP2=[1,Lp] 单行分数 → 1×n softmax(无掩码)→ AV 用 in_row=0。
        //   RTL 原生 1 行(FEATURE_WIN=1/WEIGHT_WIN=Lp),免 q_replicate CPU 拷贝=免哑读+更快。
        AS("<qk>");
        mvm_trp_bcast(k_head, q_in, A_TMP2, Lp, HD);      // [1,Lp] 分数
        AS("<sm>");
        hw_softmax_1xn(A_TMP2, A_SMAX, Lp);               // 1 行×Lp softmax(KV_cache 无掩码)
        AS("<av>");
#else
        AS("<qk>");
        mvm_trp_bcast(k_head, q_in, A_TMP2, Lp, HD);      // [Lp,Lp] 分数(行全同)
        AS("<sm>");
        hw_softmax(A_TMP2, A_SMAX, Lp);                   // 因果方阵
        AS("<av>");
#endif
#ifdef AVROW_CMP
        // AV 双路对拍(仅 hh==0,第一步):avrow vs 方阵取末行,逐字节比→检查 avrow 地址
        if(hh==0){
            mvm_f2w(v_head, A_SMAX, 0x81900000u, Lp, Lp, HD, 0);   // 方阵→[Lp,HD]@scratch
            dcache_invalidate();
            mvm_f2w_avrow(v_head, A_SMAX, Lp, Lp-1, 0x81980000u, Lp, HD); // avrow→[1,HD]@scratch
            dcache_invalidate();
            static int _cmp_done=0;
            if(!_cmp_done){ _cmp_done=1;
              uart_puts("\n[AVROW_CMP h0 c0-7] 方阵/avrow:\n");
              for(int c=0;c<8;c++){
                u16 sq=feat_get(0x81900000u,Lp,Lp-1,c), av=feat_get(0x81980000u,1,0,c);
                uart_puts("  c"); print_dec(c); uart_puts(": ");
                for(int i=12;i>=0;i-=4){int d=(sq>>i)&0xf;uart_putc(d<10?'0'+d:'a'+d-10);} uart_puts(" / ");
                for(int i=12;i>=0;i-=4){int d=(av>>i)&0xf;uart_putc(d<10?'0'+d:'a'+d-10);}
                uart_puts(sq==av?" ok\n":" ★DIFF\n"); }
              while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
            }
        }
#endif
#ifdef Q_ROW1
        // A_SMAX 是 [1,Lp] 单行概率(1×n softmax 输出)→ AV 用 in_T=1,in_row=0。
        mvm_f2w_avrow(v_head, A_SMAX, 1, 0, O+(unsigned)hh*PIX, Lp, HD);
#elif !defined(KV_AV_SQ)
        mvm_f2w_avrow(v_head, A_SMAX, Lp, Lp-1, O+(unsigned)hh*PIX, Lp, HD);
#else
        // 方阵 AV(生产同形→与稳妥法/Python 位精确):每头独立槽,循环后统一收
        mvm_f2w(v_head, A_SMAX, A_TMP4+(unsigned)hh*(unsigned)Lp*PIX, Lp, Lp, HD, 0);
#endif
    }
#ifdef KV_AV_SQ
    dcache_invalidate();   // 一次:引擎写完全部 16 头的 AV 槽
    for(int hh2=0;hh2<NH;hh2++)
        merge_o_row(O, A_TMP4+(unsigned)hh2*(unsigned)Lp*PIX, Lp, Lp-1, hh2*HD);
    dcache_flush();        // CPU 写的 O 落 DRAM 供 WO 投影读
#endif
#else
    // 稳妥法(聚合+复用整长 attention,O(Lp²)):对照/排障用
    // 聚合:K/V 从 cache 读回紧凑 [Lp,D];Q 每行都=当前 query(只用末行输出)
    for(int t=0;t<Lp;t++)for(int c=0;c<D;c++){
        feat_put(KV_QF, Lp, t, c, feat_get(Q1, 1, 0, c));
        feat_put(KV_KF, Lp, t, c, kv_get(Kc, t, c));
        feat_put(KV_VF, Lp, t, c, kv_get(Vc, t, c));
    }
    dcache_flush();
    attention(KV_QF, KV_KF, KV_VF, KV_OF, Lp);   // 现役完整 attention(已板级验证)
    dcache_invalidate();
    // 取末行(当前 token L)拼回 O 第 0 行
    for(int c=0;c<D;c++) feat_put(O, 1, 0, c, feat_get(KV_OF, Lp, Lp-1, c));
#endif
#ifdef KV_ATTN_DBG2
    // 调试:head15 的聚合 K 是否正确 + attention 输出 head15 末行是否为 0
    uart_puts("[KV_KF h15 t0 c240-243] "); for(int c=240;c<244;c++){print_dec((int)(h2f(feat_get(KV_KF,Lp,0,c))*10000));uart_puts(" ");}
    uart_puts("\n[KV_OF h15 last c240-243] "); for(int c=240;c<244;c++){print_dec((int)(h2f(feat_get(KV_OF,Lp,Lp-1,c))*10000));uart_puts(" ");}
    uart_puts("\n[KV_OF h15 row0 c240-243] "); for(int c=240;c<244;c++){print_dec((int)(h2f(feat_get(KV_OF,Lp,0,c))*10000));uart_puts(" ");}
    uart_puts("\n");
#endif
}
#endif

static void pr16(uint32_t base,int T,int t,int c);   // 前置声明(TS_DBG 探针用)

#ifdef KV_CACHE
int g_kv_fill_layer=-1, g_kv_fill_np=0;   // ts_block 内 cache-fill 钩子(prefill 设,-1=关)
#endif

// ===================== 一层 transformer block(GPT-Neo)=====================
//   in_base:输入激活;out_base:输出;wl:本层权重段基址表。tmp*:中间缓冲。
//   流程(GPT-Neo,attention 不缩放):
//     ln1 = LN(x); q/k/v = ln1@Wqkv; att = softmax(QK^T)(每头); o = att@V @Wo + x
//     ln2 = LN(o); h = FFN2(GELU(FFN1(ln2))); out = h + o
static void ts_block(uint32_t in_base,uint32_t out_base,
                     uint32_t ln1_gb,uint32_t ln2_gb,
                     uint32_t wq,uint32_t wk,uint32_t wv,uint32_t wo,uint32_t wo_b,
                     uint32_t ff1,uint32_t ff1_b,uint32_t ff2,uint32_t ff2_b,
                     int T){
    // cache 一致性纪律:CPU 写 DRAM 后→加速器读前 flush;加速器写后→CPU 读前 invalidate。
    // 缓冲别名纪律:in_base 保留到残差,scratch 绝不覆盖 in_base;且避开权重蓝本(0x82000000)、
    //   golden(0x83000000)、SIM_EXIT_ADDR(0x84000000,写它=仿真退出!)。紧凑排布(每块 64KB 起:
    //   激活 8KB/FFN1 32KB 都够),放 0x81300000+(注意力 buf 之后、权重蓝本 0x82000000 之前的干净区);避开大 wte(权重蓝本
    //     含 26MB wte 会延到 ~0x84600000,故 scratch 不能放高区)。
    #define B_LN   0x81300000u   // LN 输出/QKV 输入
    #define B_Q    0x81340000u
    #define B_K    0x81380000u
    #define B_V    0x813C0000u
    #define B_OA   0x81400000u   // O_attn(拼头)
    #define B_OP   0x81440000u   // Wo 投影输出
    #define B_X1   0x81480000u   // attn 残差后(保留到 FFN 残差)
    #define B_H    0x814C0000u   // FFN1 输出(32KB)
    #define B_H2   0x81540000u   // FFN2 输出
    PROF_T0;
    // --- LN1(in_base 只读)---
    TRCRC("<<n1:", hw_layernorm(ln1_gb, in_base, B_LN, T));
    PROF_ADD(0);
    // --- Q/K/V 投影(B_LN=ln1)---
    uint32_t Q=B_Q, K=B_K, V=B_V;
    TRCRC("<<q:", mvm_f2w(wq, B_LN, Q, T, D, D, 0));
    TRCRC("<<k:", mvm_f2w(wk, B_LN, K, T, D, D, 0));
    TRCRC("<<v:", mvm_f2w(wv, B_LN, V, T, D, D, 0));
    PROF_ADD(1);
    // --- 注意力(逐头,内部已做 cache 维护)→ O_attn ---
    uint32_t Oa=B_OA;
    attention(Q, K, V, Oa, T);                         // 末尾 O_head 是 CPU feat_put 写(dirty in cache)
    TRC("<<at>>");
    // wo_b 已折进权重(分段计时显示 CPU bias 占 fwd~50%):补恒 1 通道,cin=D+1
    for(int t=0;t<T;t++) feat_put(Oa,T,t,D, f2h(1.0f));
    dcache_flush();                                    // Oa(含+1)落 DRAM,O 投影加速器读
    PROF_ADD(2);
#ifdef TS_DBG
    { uart_puts("[Oa h0] t0 c0-3: "); for(int c=0;c<4;c++) pr16(Oa,T,0,c); uart_puts("\n"); }
#endif
    // --- O 投影(bias 已折)+ 残差(x + Wo·attn)---
    uint32_t Op=B_OP;
    TRCRC("<<wo:", mvm_f2w(wo, Oa, Op, T, D+1, D, 0));
    PROF_ADD(3);
    // (无 bias 循环:bias 折进权重;Op 加速器写,残差 elem 直读 DRAM,无 CPU 触碰)
    uint32_t X1=B_X1;
    residual(X1, in_base, Op, T);                      // X1 = in + attn_out(elem 硬件)
    PROF_ADD(5);
#ifdef TS_DBG
    { uart_puts("[X1] t0 c0-3: "); for(int c=0;c<4;c++) pr16(X1,T,0,c); uart_puts("\n"); }
#endif
    // --- LN2(输出 B_LN 复用,ln1 已消费)---
    TRCRC("<<n2:", hw_layernorm(ln2_gb, X1, B_LN, T));
    PROF_ADD(0);
    // --- FFN1 + 硬件 GELU(post-fusion,bias 已折进权重)---
    dcache_invalidate();                               // 读加速器写的 ln2(B_LN)以补 +1 通道
    for(int t=0;t<T;t++) feat_put(B_LN,T,t,D, f2h(1.0f));  // 补恒 1 通道(CPU)
    dcache_flush();                                    // B_LN(含+1)落 DRAM,FFN1 加速器读
    uint32_t H=B_H;
#ifdef FFN1_HW_BIAS
    // 硬件 BN 融合(照 EdgeLLM VMM-BN):ff1 不折 bias(cin=D=256 单块,去+1陷阱),
    //   bias 由硬件在 GELU 前流水线上加(BIAS_BASE=ff1_b段,POST.bias_en=1)。一次调用 = MVM+bias+GELU 融合。
    //   ff1_bias 段:1024 FP16 连续,tile g 的 bias 像素 = ff1_bias + (co0/TOUT)*PIX。
    //   注意:此路 B_LN 不需补恒 1 通道(cin=256),但上面已补(无害:cin=256 时第 256 通道不参与)。
    {
        int cout=FFN, cin=D;
        int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;   // =256
        for(int co0=0; co0<cout; co0+=TOUT){
            int cb=cout-co0; if(cb>TOUT)cb=TOUT;
            uint32_t wt_b   = ff1      + (unsigned)(co0/TOUT)*cin_pad*PIX;
            uint32_t out_b  = H        + (unsigned)(co0/TOUT)*T*PIX;
            uint32_t bias_b = ff1_b + (unsigned)(co0/TOUT)*PIX;   // 本 tile 的 bias 像素
            mvm_f2w_tile_b(wt_b, B_LN, out_b, T, cin, cb, 1, bias_b);  // gelu=1 + 硬件 bias
        }
    }
#elif defined(F1G_PROF)
    // f1g 拆账:MVM(含reduction分块+elem累加,64 tile×2 chunk)vs 硬件 GELU,分别计时。
    TRCRC("<<f1:", mvm_f2w(ff1, B_LN, H, T, D+1, FFN, 0));  // gelu=0,只算 MVM
    { unsigned _n=prof_cyc(); g_prof[6]+=_n-_pc0; _pc0=_n; }   // f1g 段先结算 MVM 部分
    dcache_flush(); hw_gelu_inplace(H, T, FFN); dcache_invalidate();
    { unsigned _n=prof_cyc(); extern unsigned g_gelu; g_gelu+=_n-_pc0; _pc0=_n; }  // GELU 单独
#else
    TRCRC("<<f1:", mvm_f2w(ff1, B_LN, H, T, D+1, FFN, 1));  // reduction=D+1(含 bias 行),gelu=1
#endif
    PROF_ADD(6);
#ifdef TS_DBG
    { dcache_invalidate(); uart_puts("[FFN1] t0 c0-3: "); for(int c=0;c<4;c++) pr16(H,T,0,c); uart_puts("\n"); }
#endif
    // --- FFN2(bias 已折,cin=FFN+1)+ 残差 ---
    // ff2_b 已折进权重:H 补恒 1 通道(第 FFN 通道;hw_gelu 结束时 cache 空净,直接写+flush)
    for(int t=0;t<T;t++) feat_put(H,T,t,FFN, f2h(1.0f));
    dcache_flush();
    uint32_t H2=B_H2;
    TRCRC("<<f2:", mvm_f2w(ff2, H, H2, T, FFN+1, D, 0));
    PROF_ADD(7);
    // (无 bias 循环:bias 折进权重;H2 加速器写,残差 elem 直读 DRAM)
#ifdef TS_DBG
    { uart_puts("[FFN2] t0 c0-3: "); for(int c=0;c<4;c++) pr16(H2,T,0,c); uart_puts("\n"); }
#endif
    residual(out_base, X1, H2, T);                     // out = X1 + ffn_out(CPU)
    dcache_flush();                                    // out 落 DRAM(下层 LN 或 CPU 读)
    PROF_ADD(5);
    (void)ff1_b; (void)wo_b; (void)ff2_b;   // bias 全部已折进权重
}

#ifdef KV_CACHE
// ===================== KV cache decode 版 ts_block(只算第 L 个 token 1 行)=====================
//   in_base:本层输入(只 1 行=token L);out_base:输出(1 行);l:层号(cache 基址);L:token 绝对下标。
//   与 ts_block 同流程,但 T=1:LN/QKV/Wo/FFN 全 1 行;QKV 的 K/V 写进 cache 的 tok=L;
//   attention 用 attention_decode 读 cache 前 Lp=L+1 行。prefill 已把 0..L-1 填好。
#ifdef KV_PROF
// 456ms 分解:decode 每步各段耗时累加(cycle),循环外一次性打印(hex,不扰布局)。
//   桶:0=LN1+QKV投影 1=kv_put+flush 2=attention 3=WO+残差+LN2 4=FFN 5=embed 6=LNf+lm_head
static unsigned g_kp[8];
#define KP_T0 unsigned _kp=({unsigned c;__asm__ volatile("csrr %0,0xC00":"=r"(c));c;})
#define KP_T0_RE do{ __asm__ volatile("csrr %0,0xC00":"=r"(_kp)); }while(0)   // 重打点(层循环耗时已计入桶0-4)
#define KP_ADD(i) do{ unsigned _c;__asm__ volatile("csrr %0,0xC00":"=r"(_c)); g_kp[i]+=_c-_kp; _kp=_c; }while(0)
#endif
#ifdef LMH_SPLIT
// 拆 lm_head 那 13.3ms:g_lmh[0]=加速器 MVM(含拷LM_IN+发指令+等done),g_lmh[1]=CPU argmax 扫描。
unsigned g_lmh[2];
#endif
static void ts_block_decode(uint32_t in_base,uint32_t out_base,
                            uint32_t ln1_gb,uint32_t ln2_gb,
                            uint32_t wq,uint32_t wk,uint32_t wv,uint32_t wo,uint32_t wo_b,
                            uint32_t ff1,uint32_t ff1_b,uint32_t ff2,uint32_t ff2_b,
                            int l,int L){
    int Lp=L+1;                        // cache 里有效 token 数(0..L)
#ifdef KV_DBG
#define KVM(s) do{ uart_puts(s); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }while(0)
#else
#define KVM(s)
#endif
#ifdef KV_PROF
    KP_T0;
#endif
    KVM("<d.ln1>");
    // scratch 复用 ts_block 的(T=1 只占 1 行,远小于块)
    hw_layernorm(ln1_gb, in_base, B_LN, 1);
#ifdef KV_DECODE_PACE
    // decode 内 LN→MVM 垫片:decode 每层都有"LN→MVM 零间隙",会触发
    //   rd1 竞态的数据腐蚀(踩中与否取决于派发间隔的精确周期数,随布局/bit 变)。
    //   ~2µs×8层×步 ≈ 0.24ms/token,可忽略。RTL 根治(信用计数器 start 复位)见总账。
    for(volatile int _p=0;_p<100;_p++);
#endif
    KVM("<d.qkv>");
    // QKV 投影(1 行输入 → 1 行 Q/K/V)。cin=D=256 单块(≤RED_MAX),T=1 无分块。
    mvm_f2w(wq, B_LN, B_Q, 1, D, D, 0);
#ifdef KV_CACHE_DIRECT
    // token-major cache 直写:K/V 直接由加速器写进 cache token L 槽,
    //   不经 B_K/B_V 临时缓冲、不用 CPU kv_put 搬——避开野值雷触发点。
    //   引擎写 K/V 到 cache 后,CPU 不读它们(attention 跳着读 cache),故【无需 invalidate】,
    //   也就没有"invalidate 后密集读引擎数据"的触发场景。
    mvm_f2w_to_cache(wk, B_LN, KCACHE(l), L, D, D);
    mvm_f2w_to_cache(wv, B_LN, VCACHE(l), L, D, D);
    // Q(B_Q)仍是 CPU 要读的(attention copy_q_head),必须 invalidate 让 CPU 读到加速器新写的 Q。
    //   K/V 已直写 cache(CPU 不读),但 Q 不能省这次 invalidate——否则 copy_q_head 读旧 B_Q→数值乱码。
    dcache_invalidate();
#ifdef KVDIRECT_CMP
    // 对拍(仅 l==0 L==np 第一步):直写 cache vs kv_put 参考,验加速器大步长跳着写对不对。
    if(l==0){ static int _d=0; if(!_d){_d=1;
      mvm_f2w(wk, B_LN, B_K, 1, D, D, 0);   // 参考:算到 B_K(紧凑)
      dcache_invalidate();
      uart_puts("[KVDIRECT_CMP l0 ch0-7 直写cache/参考B_K]\n");
      for(int c=0;c<8;c++){
        u16 dw=kv_get(KCACHE(0),L,c);          // 直写进 cache 的
        u16 rf=feat_get(B_K,1,0,c);            // 参考紧凑的
        uart_puts("  c"); print_dec(c); uart_puts(": ");
        for(int i=12;i>=0;i-=4){int d=(dw>>i)&0xf;uart_putc(d<10?'0'+d:'a'+d-10);} uart_puts("/");
        for(int i=12;i>=0;i-=4){int d=(rf>>i)&0xf;uart_putc(d<10?'0'+d:'a'+d-10);}
        uart_puts(dw==rf?" ok\n":" ★DIFF\n"); }
      while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} } }
#endif
#else
    mvm_f2w(wk, B_LN, B_K, 1, D, D, 0);
    mvm_f2w(wv, B_LN, B_V, 1, D, D, 0);
    dcache_invalidate();
#endif
#ifdef KV_PROF
    KP_ADD(0);
#endif
    // 把新 K/V(第 L 行)写进 cache 的 tok=L 位置(kv_put:MAX_TOKEN 步长)
#ifdef KV_CACHE_DIRECT
    // token-major 直写:加速器已把 K/V 写进 cache,CPU 无需搬、无需 flush(引擎 DMA 直落 DRAM)。
    // 整段 kv_put 循环 + dcache_flush 消失 = 崩溃循环 + 野值雷触发点消失。
#elif defined(KV_KCB_FIX)
    // KCACHE(l)/VCACHE(l) 提前算进局部变量,循环内不重算基址地址算术:
    //   被引擎数据污染的是重算 KCACHE(l) 时用的临时寄存器(野值雷,板上现场)。
    //   noinline q_kv 隔离该循环,双保险。
    kv_write_row(KCACHE(l), VCACHE(l), B_K, B_V, L);
#elif defined(KV_CRASH_PROBE)
    // 野值雷抓现场:每次迭代校验 KCACHE 基址+读回值,崩前最后正确→第一野值即转折。
    //   把 feat_get 读的值和 kv_put 目标地址逐次打(hex,无栈),异常值(高位非0x38-0x44
    //   典型FP16激活范围外,或地址非0x868xxxxx cache区)立即标记。
    { uint32_t kcb=KCACHE(l), vcb=VCACHE(l);
      uart_puts("[KVW l="); print_hex32((unsigned)l); uart_puts(" L="); print_hex32((unsigned)L);
      uart_puts(" kcache=0x"); print_hex32(kcb); uart_puts(" vcache=0x"); print_hex32(vcb); uart_puts("]\n");
      while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
      for(int ch=0;ch<D;ch++){
        u16 kv=feat_get(B_K,1,0,ch), vv=feat_get(B_V,1,0,ch);
        uint32_t kaddr=kcb+((unsigned)(ch/TOUT)*MAX_TOKEN+(unsigned)L)*PIX+(unsigned)(ch%TOUT)*2;
        // 地址异常(不在 cache 区 0x86800000+)→崩前转折,立即打
        if(kaddr<0x86000000u || kaddr>0x88000000u){
            uart_puts("  ★ch="); print_hex32((unsigned)ch); uart_puts(" 野地址kaddr=0x");
            print_hex32(kaddr); uart_puts(" kcb=0x"); print_hex32(kcb);
            uart_puts(" (KCACHE基址变野!)\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
        }
        kv_put(kcb, L, ch, kv);   // 用探到的 kcb(而非每次重算 KCACHE(l))
        kv_put(vcb, L, ch, vv);
      }
    }
#else
    for(int ch=0;ch<D;ch++){
        kv_put(KCACHE(l), L, ch, feat_get(B_K, 1, 0, ch));
        kv_put(VCACHE(l), L, ch, feat_get(B_V, 1, 0, ch));
    }
#endif
#ifndef KV_CACHE_DIRECT
    dcache_flush();   // CPU 搬的 K/V 落 DRAM;直写版加速器已直落,不需要
#endif
#ifdef KV_PROF
    KP_ADD(1);
#endif
    KVM("<d.attn>");
    // attention(读 cache 前 Lp 行)→ O_attn 1 行
    // KV_CACHE_DIRECT:Q 的 invalidate 已在 QKV 后做过,attention 前不需再 invalidate
    //   (K/V 加速器直读 cache,CPU 不碰;Q 已可读)——触发点从"每层多次"降到"每层1次(Q)"。
    attention_decode(B_Q, KCACHE(l), VCACHE(l), B_OA, Lp);
#ifdef KV_PROF
    KP_ADD(2);
#endif
    KVM("<d.wo>");
    // wo_b 已折权重:补恒 1 通道(1 行)
    feat_put(B_OA, 1, 0, D, f2h(1.0f));
    dcache_flush();
    // Wo 投影(1 行)+ 残差
    mvm_f2w(wo, B_OA, B_OP, 1, D+1, D, 0);
    KVM("<d.wo2>");
    residual(B_X1, in_base, B_OP, 1);
    KVM("<d.res>");
    // LN2(1 行)
    hw_layernorm(ln2_gb, B_X1, B_LN, 1);
#ifdef KV_PROF
    KP_ADD(3);
#endif
    KVM("<d.ln2ff1>");
    // FFN1 + GELU(1 行)
    dcache_invalidate();
    for(int ch=D;ch<D+1;ch++) feat_put(B_LN, 1, 0, ch, f2h(1.0f));  // 补恒1(非 hwbias 路用)
    dcache_flush();
#ifdef FFN1_HW_BIAS
    {
        int cout=FFN, cin=D, cin_pad=D;
        for(int co0=0; co0<cout; co0+=TOUT){
            int cb=cout-co0; if(cb>TOUT)cb=TOUT;
            uint32_t wt_b=ff1+(unsigned)(co0/TOUT)*cin_pad*PIX;
            uint32_t out_b=B_H+(unsigned)(co0/TOUT)*1*PIX;   // T=1
            uint32_t bias_b=ff1_b+(unsigned)(co0/TOUT)*PIX;
            mvm_f2w_tile_b(wt_b, B_LN, out_b, 1, cin, cb, 1, bias_b);
        }
    }
#else
    mvm_f2w(ff1, B_LN, B_H, 1, D+1, FFN, 1);
#endif
    KVM("<d.ff2>");
    // FFN2(1 行)+ 残差
    feat_put(B_H, 1, 0, FFN, f2h(1.0f));
    dcache_flush();
    mvm_f2w(ff2, B_H, B_H2, 1, FFN+1, D, 0);
    residual(out_base, B_X1, B_H2, 1);
    dcache_flush();
#ifdef KV_PROF
    KP_ADD(4);
#endif
    KVM("<d.end>");
    (void)ff1_b; (void)wo_b; (void)ff2_b; (void)Lp;
}

// ===================== KV cache prefill:全序列 ts_block + K/V 写进 cache =====================
//   处理 np 个 prompt token(pad 到 Tp≥16 照现役)。等价现役 ts_block(全算),但 QKV 后把
//   真 token 0..np-1 的 K/V 拷进 cache(pad 行不进)。之后 decode 从 cache 续。
//   实现:ts_block 内部 K/V 用完即弃,所以这里【只重算 QKV 存 cache】,
//   block 主体仍调 ts_block(它自己再算一遍 QKV)——多算一次 QKV,但 prefill 只跑一次,可接受。
static void ts_prefill_layer(uint32_t in_base,uint32_t out_base,
                             uint32_t ln1_gb,uint32_t ln2_gb,
                             uint32_t wq,uint32_t wk,uint32_t wv,uint32_t wo,uint32_t wo_b,
                             uint32_t ff1,uint32_t ff1_b,uint32_t ff2,uint32_t ff2_b,
                             int l,int np,int Tp){
    // 一次干净的 ts_block(完整跑完,产出 out_base),引擎空闲、cache 干净。
    ts_block(in_base,out_base, ln1_gb,ln2_gb, wq,wk,wv,wo,wo_b, ff1,ff1_b,ff2,ff2_b, Tp);
    // ts_block 结束后 B_K(0x81380000)/B_V(0x813C0000)仍存本层 K/V(attention 只读、未覆盖)。
    //   此时读它们存 cache——不打断任何算子流水,不碰主数据流的 dcache 状态(hook 插中间会破坏输出)。
    dcache_invalidate();   // 读加速器 DMA 写的 K/V(CPU cache 同步)
    for(int t=0;t<np;t++)for(int ch=0;ch<D;ch++){
        kv_put(KCACHE(l), t, ch, feat_get(0x81380000u, Tp, t, ch));   // B_K
        kv_put(VCACHE(l), t, ch, feat_get(0x813C0000u, Tp, t, ch));   // B_V
    }
    dcache_flush();
}
#endif

// -DVOCAB_PRUNE:裁词表版(lm_head 只留 K 个实际用到的词,权重 26MB→2.3MB,lmv 103→~10ms)。
//   用 ts_layout_prune.h(splice 自现役 blob,含 VOCAB_K/OFF_KEPT_IDS);配套 ts_weights_prune.bin。
#ifdef VOCAB_PRUNE
#include "ts_layout_prune.h"
#else
#include "ts_layout.h"
#endif
#define WB(off)  (WT_BLOB_BASE+(off))
#ifdef LAYOUT_SALT
// 布局盐必须下在【代码段】:真 nop 函数,把其后所有函数的地址推移 LAYOUT_SALT×4 字节
#define _SALT_STR(x) #x
#define _SALT_XSTR(x) _SALT_STR(x)
static __attribute__((used,noinline)) void _layout_salt_fn(void){
    __asm__ volatile(".rept " _SALT_XSTR(LAYOUT_SALT) "\nnop\n.endr");
}
#endif
#define A_OUT   0x80F00000u    // 一层 block 输出(与 golden 比对)

// 直接打印 token 的英文文本(查权重包里的 vocab 文本表,免 host 转)。
//   vocab_txt 段布局:前 V 个 uint32 偏移(相对本段起点)+ 连续 \0 结尾字节串。
#ifdef OFF_VOCAB_TXT
static void print_token(int id){
    volatile unsigned char *base=(volatile unsigned char*)WB(OFF_VOCAB_TXT);
    unsigned off=((volatile unsigned*)base)[id];      // 该 token 字符串偏移
    volatile unsigned char *s=base+off;
    for(int i=0;i<64 && s[i];i++) uart_putc((char)s[i]);
}
#else
static void print_token(int id){ uart_puts("[tok id="); print_dec(id); uart_puts("]"); }
#endif

// 打印一个 FP16 值 ×10000(带符号整数),host 侧比对
static void pr16(uint32_t base,int T,int t,int c){
    int v=(int)(h2f(feat_get(base,T,t,c))*10000);
    print_dec(v); uart_puts(" ");
}

#ifdef DCACHE_MIN
// 极小 dcache 一致性内核(sim 秒跑,纯 CPU 无引擎无flush遍历):
//   野值雷核心数据通路 = "外部(引擎/tb)改了 DRAM → CPU invalidate → CPU 读能否读到新值"。
//   本内核用【单行写+读】而非 flush 全遍历,避开 256 行遍历的仿真慢:
//   1) CPU 写 magic0 到 addr(进 dcache)→ 读确认(缓存命中)
//   2) tb 背门把 addr 改成 magic1(模拟引擎写 DRAM 底层,dcache 不知)
//   3) CPU invalidate → 读 addr,【期望 magic1】(若读到旧 magic0=invalidate 失效=野值雷同源bug)
//   tb 侧配合:+DCACHE_MIN 时在 CPU 写完后背门改值(用 mv_put32)。全程 <1万拍,sim 秒完。
#define DM_ADDR 0x80200000u
static inline void mb_w(uint32_t a,uint32_t v){ *(volatile uint32_t*)a=v; }
static inline uint32_t mb_r(uint32_t a){ return *(volatile uint32_t*)a; }
int main(void){
    uart_puts("\n==== DCACHE_MIN: invalidate 一致性最小验证 ====\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    // 1) CPU 写 magic0,读确认进缓存
    mb_w(DM_ADDR, 0xAAAA0000u);
    dcache_flush();   // 落 DRAM
    uint32_t v0=mb_r(DM_ADDR);
    uart_puts("[1 写0xAAAA0000 读回=0x"); print_hex32(v0); uart_puts("]\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    // 2) 通知 tb 背门改值(写一个 doorbell 地址,tb 监视它)
    mb_w(0x80FFFF00u, 0xBBBB1111u);   // doorbell:tb 看到→背门把 DM_ADDR 改成 0xBBBB2222
    dcache_flush();
    for(volatile int i=0;i<2000;i++);  // 等 tb 背门
    // 3) invalidate 后读,期望 tb 改的新值 0xBBBB2222
    dcache_invalidate();
    uint32_t v1=mb_r(DM_ADDR);
    uart_puts("[3 invalidate后读=0x"); print_hex32(v1);
    uart_puts(v1==0xBBBB2222u? " ✅invalidate正确\n":
              v1==0xAAAA0000u? " ★invalidate失效(读到旧值=野值雷同源!)\n":
                               " ?其他值\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    // 4) 野值雷真形态:invalidate 后【密集连续读 16 个地址】,tb 全背门填了确定值,
    //    看有没有一个读到错位数据(响应 FIFO 错位 = 某地址读到别的地址的数据)。
    //    16 个地址 = DM_ARR + i*4,tb 背门填 0xC000+i;CPU invalidate 后连读比对。
    uart_puts("[4 密集读16地址(野值雷真形态测试)]\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    mb_w(0x80FFFF04u, 0xDDDD3333u);   // doorbell2:tb 填 DM_ARR[0..15]=0xC0000000+i
    dcache_flush();
    for(volatile int i=0;i<2000;i++);
    dcache_invalidate();
    int bad4=0;
    for(int i=0;i<16;i++){
        uint32_t got=mb_r(0x80300000u + (unsigned)i*4);
        uint32_t exp=0xC0000000u + (unsigned)i;
        if(got!=exp){ bad4++;
            uart_puts("  [i="); print_hex32(i); uart_puts(" got=0x"); print_hex32(got);
            uart_puts(" exp=0x"); print_hex32(exp); uart_puts(" ★错位]\n");
            while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
    }
    uart_puts(bad4? "  ==== ★野值雷复现!密集读错位 ====\n":"  ==== 密集读全对(此形态未复现)====\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    // 5) 真引擎写DRAM形态(野值雷真实通路):用 elem 加法(最小引擎DMA写,无权重流)
    //    写一小块 → invalidate → 密集读回,与 CPU 软件参考比。这是板级野值雷的确切数据流:
    //    "加速器DMA写DRAM → CPU invalidate → CPU密集读引擎结果"。多轮拉大命中时序窗口。
#define EA 0x80400000u
#define EB 0x80440000u
#define EO 0x80480000u
    uart_puts("[5 真引擎elem写→invalidate→密集读 ×N轮]\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    int bad5=0, ET=4, EC=16;
    for(int r=0;r<8;r++){
        // CPU 造 A/B(小)
        for(int t=0;t<ET;t++)for(int c=0;c<EC;c++){
            feat_put(EA,ET,t,c, f2h(0.1f*((c+t+r)%7)));
            feat_put(EB,ET,t,c, f2h(0.05f*((c*2+t)%5)));
        }
        dcache_flush();
        hw_elem_add(EA, EB, EO, ET, EC);   // 引擎写 EO
        dcache_invalidate();                // CPU 读引擎结果前 invalidate
        // 密集读回 EO,与 CPU 参考 A+B 比(FP16 加法,允许 ±2 ulp)
        for(int t=0;t<ET;t++)for(int c=0;c<EC;c++){
            u16 hw=feat_get(EO,ET,t,c);
            float ref=h2f(feat_get(EA,ET,t,c))+h2f(feat_get(EB,ET,t,c));
            u16 rh=f2h(ref);
            int d=(hw>rh)?hw-rh:rh-hw;
            if(d>4){ bad5++;
                if(bad5<=4){ uart_puts("  [r="); print_hex32(r); uart_puts(" t"); print_hex32(t);
                    uart_puts("c"); print_hex32(c); uart_puts(" hw=0x"); print_hex32(hw);
                    uart_puts(" ref=0x"); print_hex32(rh); uart_puts(" ★错]\n");
                    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} } }
        }
    }
    uart_puts(bad5? "  ==== ★★野值雷复现!引擎写后读错 ====\n":"  ==== 引擎写8轮全对(此形态未复现)====\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    // 6) 高频交织复现(逼近 decode:引擎写→invalidate→立刻读回搬到指针表→再算地址)。
    //    decode 每层:mvm 写 B_K → invalidate → feat_get(B_K)读 + kv_put(KCACHE指针)写。
    //    这里高频重复:elem 写 → invalidate → 读回累加到【指针数组】→ 用该指针再访存(模拟
    //    KCACHE基址/LAYER_OFF指针被野值污染的通路)。任何一次读到的值当指针访存崩=复现。
    uart_puts("[6 高频交织复现(逼近decode指针污染通路)×64轮]\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    static volatile uint32_t ptrtab[16];
    int bad6=0;
    for(int r=0;r<64;r++){
        for(int c=0;c<EC;c++){ feat_put(EA,4,0,c,f2h(0.1f*((c+r)%7))); feat_put(EB,4,0,c,f2h(0.05f)); }
        dcache_flush();
        hw_elem_add(EA, EB, EO, 1, EC);   // 引擎写 EO(1行)
        dcache_invalidate();               // invalidate
        // 立刻密集读引擎结果 + 存进指针表(读回的值当地址基址,像 KCACHE(l))
        for(int c=0;c<16;c++){
            uint32_t base=0x80500000u + (unsigned)(feat_get(EO,1,0,c)&0xF)*4;  // 读引擎值→算地址
            ptrtab[c]=base;                 // 存指针表
            // 校验:base 必在合法区(0x80500000..0x8050003c),否则=野值污染
            if(base<0x80500000u || base>0x80500040u){ bad6++;
                if(bad6<=4){ uart_puts("  ★r="); print_hex32(r); uart_puts(" c="); print_hex32(c);
                    uart_puts(" 野base=0x"); print_hex32(base); uart_puts("\n");
                    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} } }
        }
        // 用指针表访存(模拟 kv_put 用 KCACHE 基址)——若指针被污染这里崩
        for(int c=0;c<16;c++) *(volatile uint32_t*)ptrtab[c] = 0xA5A50000u+c;
    }
    uart_puts(bad6? "  ==== ★★★野值雷复现!高频交织指针污染 ====\n":"  ==== 高频64轮全对(未复现)====\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    uart_puts("==== DCACHE_MIN done ====\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
#ifdef DM_BRD
    return_to_loader();
#else
    sim_exit(0);
#endif
    for(;;){}
}
#elif defined(FFN_PLUS1_TIME)
// 量 FFN 的 "+1 陷阱":FFN1(cin=256 vs 257)+ FFN2(cin=1024 vs 1025) 的加速器周期。
//   用真实 mvm_f2w(与 decode 同一函数),garbage 权重(只量周期,+1 是纯结构开销与数据无关)。
//   板级跑(权重区当 garbage 读);csrr 0xC00 量 cycle。小 cout 量 per-tile 增量再外推。
//   编译:-DTOUT=16 -DTS_CHAT -DFFN_PLUS1_TIME -DVOCAB_PRUNE(需 TS_CHAT 提供 mvm_f2w 等)
#define FT_WT  0x82000000u
#define FT_IN  0x81000000u
#define FT_OUT 0x81100000u
static inline unsigned _rdc(void){ unsigned c; __asm__ volatile("csrr %0,0xC00":"=r"(c)); return c; }
int main(void){
    uart_puts("\n==== FFN_PLUS1_TIME: +1 陷阱周期(Tout16 RED_MAX=");
    print_dec(RED_MAX); uart_puts(") ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    // 造合法输入(garbage 权重就用 DRAM 现值;输入给个非零避免特殊路径)
    for(int c=0;c<1088;c++) feat_put(FT_IN,1,0,c, f2h(0.01f));
    dcache_flush();
    int CT=32;   // 小 cout(2 tile),量 per-CT 增量再外推
    // 暖机:跑两次废弃 tile
    mvm_f2w(FT_WT, FT_IN, FT_OUT, 1, D, TOUT, 0);
    mvm_f2w(FT_WT, FT_IN, FT_OUT, 1, D, TOUT, 0);
    dcache_invalidate();
    unsigned c0,c1,a256,a257,b1024,b1025;
    c0=_rdc(); mvm_f2w(FT_WT, FT_IN, FT_OUT, 1, 256, CT, 0); c1=_rdc(); a256=c1-c0; dcache_invalidate();
    c0=_rdc(); mvm_f2w(FT_WT, FT_IN, FT_OUT, 1, 257, CT, 0); c1=_rdc(); a257=c1-c0; dcache_invalidate();
    c0=_rdc(); mvm_f2w(FT_WT, FT_IN, FT_OUT, 1, 1024, CT, 0); c1=_rdc(); b1024=c1-c0; dcache_invalidate();
    c0=_rdc(); mvm_f2w(FT_WT, FT_IN, FT_OUT, 1, 1025, CT, 0); c1=_rdc(); b1025=c1-c0; dcache_invalidate();
    uart_puts("[FFN1 cin=256 cout=32] cyc="); print_dec((int)a256); uart_puts("\n");
    uart_puts("[FFN1 cin=257 cout=32] cyc="); print_dec((int)a257); uart_puts("\n");
    uart_puts("[FFN2 cin=1024 cout=32] cyc="); print_dec((int)b1024); uart_puts("\n");
    uart_puts("[FFN2 cin=1025 cout=32] cyc="); print_dec((int)b1025); uart_puts("\n");
    // 外推:FFN1 全 cout=1024=32×CT;FFN2 全 cout=256=8×CT。折 ms@50MHz。
    unsigned f1d=(a257>a256)?(a257-a256):0, f2d=(b1025>b1024)?(b1025-b1024):0;
    unsigned f1full=f1d*(FFN/CT), f2full=f2d*(D/CT);
    uart_puts("[外推] FFN1+1增量(全1024列)="); print_dec((int)f1full); uart_puts(" cyc = ");
    print_dec((int)(f1full/50000u)); uart_puts(" ms\n");
    uart_puts("[外推] FFN2+1增量(全256列)="); print_dec((int)f2full); uart_puts(" cyc = ");
    print_dec((int)(f2full/50000u)); uart_puts(" ms\n");
    uart_puts("[外推] 两者合计="); print_dec((int)((f1full+f2full)/50000u)); uart_puts(" ms/token\n");

    // 全尺寸单 MVM 绝对计时 + 有效带宽(判 decode 是带宽受限还是调度受限)。
    //   权重量(FP16)= cin_pad×cout×2 字节。有效带宽 = 权重量/耗时。对比 DRAM 峰值带宽
    //   (128bit@50MHz=800MB/s)——若接近峰值=带宽受限(砍不动);若远低于=调度受限(可优化)。
    uart_puts("\n[全尺寸单MVM 绝对计时 + 有效带宽]\n");
    #define TIME_ONE(NM,CIN,COUT) do{ \
        int cinp=(((CIN)+TOUT-1)/TOUT)*TOUT; \
        c0=_rdc(); mvm_f2w(FT_WT, FT_IN, FT_OUT, 1, (CIN), (COUT), 0); c1=_rdc(); dcache_invalidate(); \
        unsigned _cyc=c1-c0; unsigned _wtKB=(unsigned)cinp*(COUT)*2u/1024u; \
        /* 有效带宽 MB/s = 权重字节 / (cyc/50e6) = 权重字节×50 / cyc(/1e6) */ \
        unsigned _bw = _cyc? (unsigned)(((unsigned long long)cinp*(COUT)*2u*50u)/_cyc) : 0; \
        uart_puts("  "NM" cyc="); print_dec((int)_cyc); \
        uart_puts(" ("); print_dec((int)(_cyc/50u)); uart_puts("us) 权重="); print_dec((int)_wtKB); \
        uart_puts("KB 有效带宽="); print_dec((int)_bw); uart_puts("MB/s\n"); \
        while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }while(0)
    TIME_ONE("QKV(256x256)  ", 256, 256);
    TIME_ONE("FFN1(256x1024) ", 256, 1024);
    TIME_ONE("FFN2(1024x256) ", 1024, 256);
    TIME_ONE("lmhead(256x4512)", 256, 4512);
    uart_puts("  (对比 DRAM 峰值:128bit@50MHz=800MB/s,256bit=1600MB/s)\n");

    // 区分带宽瓶颈根因的实验:
    // 实验1:同权重 T=1 vs T=8(输入行数)。若 T=8 耗时≈T=1 → DMA与compute不重叠(DMA是瓶颈,
    //   compute免费藏不住);若 T=8 明显更久 → compute也占时间。判"是否DMA/compute串行"。
    uart_puts("\n[实验1: T=1 vs T=8 同权重256x256(判DMA/compute重叠)]\n");
    { for(int c=0;c<256*8;c++) feat_put(FT_IN,8,c/256,c%256, f2h(0.01f)); dcache_flush();
      c0=_rdc(); mvm_f2w(FT_WT, FT_IN, FT_OUT, 1, 256, 256, 0); c1=_rdc(); dcache_invalidate();
      unsigned t1=c1-c0;
      c0=_rdc(); mvm_f2w(FT_WT, FT_IN, FT_OUT, 8, 256, 256, 0); c1=_rdc(); dcache_invalidate();
      unsigned t8=c1-c0;
      uart_puts("  T=1 cyc="); print_dec((int)t1); uart_puts("  T=8 cyc="); print_dec((int)t8);
      uart_puts("  比值(t8/t1×10)="); print_dec((int)(t8*10/(t1?t1:1)));
      uart_puts(t8<t1*3?"  →T=8远小于8×=DMA藏compute有余量(batch能提速!)\n":"  →T=8≈比例增=compute也占时\n");
      while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
    // 实验2:连续 3 次同一 tile(cout=16)。若第2/3次明显快 → 权重缓存命中(refill是瓶颈);
    //   若三次一样 → 无缓存复用,每次都从DRAM读(refill不是主因或缓存太小根本装不下)。
    uart_puts("[实验2: 连续3次同tile cout=16(判缓存复用)]\n");
    { for(int r=0;r<3;r++){ c0=_rdc(); mvm_f2w(FT_WT, FT_IN, FT_OUT, 1, 256, TOUT, 0); c1=_rdc(); dcache_invalidate();
        uart_puts("  第"); print_dec(r+1); uart_puts("次 cyc="); print_dec((int)(c1-c0)); uart_puts("\n");
        while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} } }

    // 实验3: GELU 是算力受限还是带宽受限?(判 MCIF 提带宽对 GELU 有没有用)
    //   GELU 单位阵权重共享(WT_head_stride=0,搬运~8KB),激活才~4KB → 若慢=多项式算力不是带宽。
    //   测:hw_gelu_inplace(FFN1输出[1,1024]) 总时间;对比同规模纯MVM(搬512KB权重)。
    uart_puts("\n[实验3: GELU(1024) vs 纯MVM(256x1024) 谁慢(判GELU是算力还是带宽)]\n");
    { for(int c=0;c<1024;c++) feat_put(FT_OUT,1,0,c, f2h(0.1f)); dcache_flush();
      c0=_rdc(); hw_gelu_inplace(FT_OUT, 1, 1024); c1=_rdc(); unsigned g=c1-c0;
      c0=_rdc(); mvm_f2w(FT_WT, FT_IN, FT_OUT, 1, 256, 1024, 0); c1=_rdc(); dcache_invalidate(); unsigned m=c1-c0;
      uart_puts("  GELU(1024) cyc="); print_dec((int)g); uart_puts(" ("); print_dec((int)(g/50u)); uart_puts("us)\n");
      uart_puts("  纯MVM(256x1024) cyc="); print_dec((int)m); uart_puts(" ("); print_dec((int)(m/50u)); uart_puts("us) 搬512KB权重\n");
      uart_puts("  GELU数据量~12KB vs MVM 512KB(1/43)。若 GELU 耗时≈MVM → GELU是算力受限(MCIF提带宽没用);");
      uart_puts("若 GELU<<MVM → GELU快,ffn那40ms大头是MVM权重DMA(MCIF提带宽有用)\n");
      while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }

    uart_puts("==== FFN_PLUS1_TIME done ====\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
#ifdef KV_BRD
    return_to_loader();
#else
    sim_exit(0);
#endif
    for(;;){}
}
#elif defined(KVDIRECT_TEST)
// token-major cache 直写【自包含验证】(sim 秒跑,不用权重蓝本):
//   造 1 行输入 + 置换权重 → mvm_f2w_to_cache 直写进 cache token L 槽 → kv_get 读回,
//   与 mvm_f2w 写紧凑参考逐字节比。验加速器输出 stride 配对 cache 布局是否正确。
//   编译:-DKV_CACHE -DKVDIRECT_TEST -DKV_BASE=0x81000000u -DMAX_TOKEN=64u
#define KD_IN  0x80100000u
#define KD_WT  0x80300000u
#define KD_REF 0x80500000u
int main(void){
    uart_puts("\n==== KVDIRECT_TEST: cache 直写 stride 验证 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    int cin=D, cout=D, L=5;
    for(int c=0;c<cin;c++) feat_put(KD_IN,1,0,c, f2h(0.01f*((c%37)+1)));
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
    for(int co0=0;co0<cout;co0+=TOUT)
        for(int ci=0;ci<cin;ci++)for(int co=0;co<TOUT;co++)
            wt_put_f2w(KD_WT+(unsigned)(co0/TOUT)*cin_pad*PIX, cin_pad, ci, co, (ci==(co0+co))?f2h(1.0f):0);
    dcache_flush();
    // 参考:标准 mvm_f2w 写紧凑 KD_REF(全 256 通道)
    mvm_f2w(KD_WT, KD_IN, KD_REF, 1, cin, cout, 0);
    dcache_invalidate();
    // 被测:逐组直写进 cache token L 槽(mvm_f2w_to_cache 内部 16 组各派发)
    mvm_f2w_to_cache(KD_WT, KD_IN, KV_BASE, L, cin, cout);
    dcache_invalidate();
    int mism=0,first=-1;
    for(int ch=0;ch<cout;ch++){
        u16 dw=kv_get(KV_BASE,L,ch), rf=feat_get(KD_REF,1,0,ch);
        if(dw!=rf){ mism++; if(first<0)first=ch;
            if(mism<=6){ uart_puts("  ★ch="); print_dec(ch); uart_puts(" 直写=0x");
                for(int i=12;i>=0;i-=4){int d=(dw>>i)&0xf;uart_putc(d<10?'0'+d:'a'+d-10);}
                uart_puts(" 参考=0x"); for(int i=12;i>=0;i-=4){int d=(rf>>i)&0xf;uart_putc(d<10?'0'+d:'a'+d-10);}
                uart_puts("\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} } }
    }
    if(mism==0) uart_puts("  ==== ★直写stride正确(逐字节符)====\n");
    else { uart_puts("  ==== ★直写错位 mism="); print_dec(mism); uart_puts(" first="); print_dec(first); uart_puts(" ====\n"); }
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    // 关键补验:attention 读法(mvm_trp_bcast/strided)能不能正确读到直写的 K?
    //   直写 L=5 那个 token,用 attention 的 QK 读法读第0头(组0),Q=单位向量,看分数是否=K本身。
    //   头0 的 K_head = KV_BASE + 0*MAX_TOKEN*PIX(组0);读 Lp=6 个 token(0..5)。
    { for(int c=0;c<HD;c++) feat_put(KD_IN,1,0,c, (c==0)?f2h(1.0f):0);  // Q=e0(只第0通道=1)
      dcache_flush();
      // 直写 token 0..5 的 K(组0,每个 token 一个已知值)进 cache
      for(int tk=0;tk<6;tk++){
        for(int c=0;c<HD;c++) feat_put(KD_IN+0x800,1,0,c, f2h(0.1f*(tk+1)+0.01f*c));
        dcache_flush();
        mvm_f2w_to_cache_1grp(KD_WT, KD_IN+0x800, KV_BASE+(unsigned)tk*PIX, HD);  // 组0,token tk
      }
      dcache_invalidate();
      // 用 kv_get 读组0各 token 通道0,应=0.1*(tk+1)+0(c=0)
      uart_puts("[attn布局验:组0 token0-5 通道0]\n");
      int m3=0;
      for(int tk=0;tk<6;tk++){
        u16 got=kv_get(KV_BASE,tk,0); float gv=h2f(got);
        float exp=0.1f*(tk+1);
        int d=(int)(gv*1000)-(int)(exp*1000); if(d<0)d=-d;
        uart_puts("  tk"); print_dec(tk); uart_puts(" got="); print_dec((int)(gv*1000));
        uart_puts(" exp="); print_dec((int)(exp*1000)); uart_puts(d<20?" ok\n":" x\n");
        if(d>=20)m3++;
        while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
      }
      uart_puts(m3==0?"  →token行布局对(逐token直写位置正确)\n":"  →token行错位!\n");
      while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
    // 诊断:mvm 到底跳着写(cache组步长)还是紧凑写(B_K式)? 按【紧凑布局】读 cache 前8值,
    //   若==参考 → mvm 忽略了大 surface stride,按紧凑写了(OUT_SURFACE_STRIDE 语义不是组间步长)。
    uart_puts("[紧凑读cache vs 参考]\n");
    { int m2=0; for(int ch=0;ch<8;ch++){
        u16 cp=feat_get(KV_BASE,1,0,ch);   // 按紧凑(T=1)布局读 cache
        u16 rf=feat_get(KD_REF,1,0,ch);
        uart_puts("  c"); print_dec(ch); uart_puts(": ");
        for(int i=12;i>=0;i-=4){int d=(cp>>i)&0xf;uart_putc(d<10?'0'+d:'a'+d-10);} uart_puts("/");
        for(int i=12;i>=0;i-=4){int d=(rf>>i)&0xf;uart_putc(d<10?'0'+d:'a'+d-10);}
        uart_puts(cp==rf?" ok\n":" x\n"); if(cp!=rf)m2++; }
      uart_puts(m2==0?"  →mvm按紧凑写了(reg7非组间步长,大stride被忽略)\n":"  →紧凑也不符,另有问题\n");
      while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
    uart_puts("==== KVDIRECT_TEST DONE ====\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
#ifndef KV_BRD
    sim_exit(0);
#endif
    for(;;){ __asm__ volatile("wfi"); }   // 停机不回loader(引擎异常态下 return_to_loader 会挂)
}
#elif defined(RACE_REPRO)
// 野值雷最小复现内核(sim 72MB 内自包含,不用权重蓝本):
//   复现板级"invalidate 后密集读引擎数据→数据进错寄存器→野值/崩溃"的确定性序列。
//   机理无关数据内容,只关时序模式:配 MVM 让引擎写 [T,cout] 到 DRAM → invalidate
//   → 紧接一串 CPU feat_get 读回累加到 checksum(高寄存器压力,模拟 attention merge/
//   Q复制的读回循环)。每轮金标准 = 引擎输出的确定和;任何一轮 checksum 变野 = 复现。
//   放 sim 能跑的低地址;NROUND×NLOOP 拉大命中致命时序的覆盖。回 loader(板)/sim_exit。
#define RR_IN   0x80100000u   // MVM 输入(feature)
#define RR_WT   0x80300000u   // MVM 权重(F2W)
#define RR_OUT  0x80500000u   // 引擎输出 [T,cout]
#ifndef RR_T
#define RR_T 16
#endif
#ifndef RR_COUT
#define RR_COUT 64
#endif
#ifndef RR_ROUND
#define RR_ROUND 200
#endif
static volatile unsigned g_seed=0x1234567u;
int main(void){
    uart_puts("\n==== RACE_REPRO: 野值雷最小复现(invalidate后密集读引擎数据)====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    int T=RR_T, cin=T, cout=RR_COUT;
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
    // 造确定性输入+权重(内容无所谓,要的是引擎真写 DRAM)
    for(int t=0;t<T;t++)for(int c=0;c<cin;c++) feat_put(RR_IN,T,t,c, f2h(0.01f*((c+t)%17)+0.02f));
    for(int co0=0;co0<cout;co0+=TOUT)
        for(int ci=0;ci<cin;ci++)for(int co=0;co<TOUT;co++)
            wt_put_f2w(RR_WT+(unsigned)(co0/TOUT)*cin_pad*PIX, cin_pad, ci, co, f2h(0.005f*((ci+co)%13)));
    dcache_flush();
    // 先跑一次拿金标准 checksum(引擎输出的确定和)
    mvm_f2w(RR_WT, RR_IN, RR_OUT, T, cin, cout, 0);
    dcache_invalidate();
    unsigned gold=0;
    for(int t=0;t<T;t++)for(int c=0;c<cout;c++) gold += feat_get(RR_OUT,T,t,c);
    uart_puts("[gold checksum=0x"); print_hex32(gold); uart_puts("]\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    // 复现循环:每轮 重算→invalidate→密集读回累加,比金标准
    int bad=0, firstbad=-1;
    for(int r=0;r<RR_ROUND;r++){
        // 每轮微扰输入(阻止编译器/引擎缓存,且改变时序对齐)
        feat_put(RR_IN,T,0,0, f2h(0.02f + 0.0001f*(r%29))); dcache_flush();
        mvm_f2w(RR_WT, RR_IN, RR_OUT, T, cin, cout, 0);
        dcache_invalidate();   // 致命点:引擎刚写完,CPU 全 miss 读回
        // 密集读回(高寄存器压力:多个累加器交织,模拟 merge_o_row/q_replicate)
        unsigned s0=0,s1=0,s2=0,s3=0;
        for(int t=0;t<T;t++)for(int c=0;c<cout;c+=4){
            s0+=feat_get(RR_OUT,T,t,c);   s1^=feat_get(RR_OUT,T,t,c+1);
            s2+=feat_get(RR_OUT,T,t,c+2); s3^=feat_get(RR_OUT,T,t,c+3);
        }
        unsigned chk=s0+(s1<<1)+s2+(s3<<1);
        (void)g_seed;
        // 跨轮微扰使 gold 不可直接比;引擎输出稳定时同一轮内读回应可复算。
        // 判据:同一轮读【两遍】,两遍不一致 = 读回被污染(野值雷指纹)。
        unsigned chk2=0;
        for(int t=0;t<T;t++)for(int c=0;c<cout;c++) chk2+=feat_get(RR_OUT,T,t,c);
        unsigned chk3=0;
        for(int t=0;t<T;t++)for(int c=0;c<cout;c++) chk3+=feat_get(RR_OUT,T,t,c);
        if(chk2!=chk3){ bad++; if(firstbad<0)firstbad=r;
            uart_puts("[r="); print_dec(r); uart_puts(" ★读回不一致 chk2=0x"); print_hex32(chk2);
            uart_puts(" chk3=0x"); print_hex32(chk3); uart_puts("]\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
        (void)chk;
    }
    uart_puts(bad? "==== ★复现!读回不一致 " : "==== 未复现(读回一致) ");
    print_dec(bad); uart_puts("/"); print_dec(RR_ROUND);
    if(firstbad>=0){ uart_puts(" 首现 r="); print_dec(firstbad); }
    uart_puts(" ====\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
#ifdef RR_BRD
    return_to_loader();
#else
    sim_exit(0);
#endif
    for(;;){}
}
#elif defined(KV_STRIDED_TEST)
// KV cache strided 读【自包含验证】(不用权重蓝本,秒级,sim 内 72MB 地址):
//   验证核心不确定点——V 按【MAX_TOKEN 固定步长】存进 cache,用 mvm_f2w_tile_strided
//   (cin_stride=MAX_TOKEN、cin=Lp)读,结果是否 == 紧凑 T=Lp 步长的现役 mvm_f2w。
//   AV:out[t][hd] = sum_lp SMAX[t][lp]*V[lp][hd]。cout=HD=16=TOUT 单 tile。
//   把 KV_BASE 压进 72MB:此测试用 -DKV_BASE=0x81000000 -DMAX_TOKEN=64 编。
#ifndef KV_MTEST
#define KV_MTEST MAX_TOKEN
#endif
#define S_IN    0x80100000u   // SMAX 概率 [T, Lp](feature 布局,紧凑 T 步长)
#define S_VC    0x81000000u   // V cache(MAX_TOKEN 步长)—— 复用 KV_BASE 若已 <72MB
#define S_VT    0x80400000u   // V 紧凑(Lp 步长)对照
#define S_O1    0x80700000u   // strided 读输出
#define S_O2    0x80900000u   // 紧凑读输出
int main(void){
    uart_puts("\n==== KV_STRIDED_TEST: cache(MAX_TOKEN步长) vs 紧凑 AV 对拍 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    int T=16, hd_n=HD, Lp=17;   // Lp>16 触发 reduction 跨组;T=16 满 lane
    // SMAX 概率(确定性小值,行归一无所谓——只验数值一致,不验 softmax)
    for(int t=0;t<T;t++)for(int lp=0;lp<Lp;lp++)
        feat_put(S_IN, T, t, lp, f2h(0.02f + 0.001f*((lp+t*2)%13)));
    // V[lp][hd]:同一份数据,两种布局存。紧凑:feat_put(S_VT,Lp,lp,hd);cache:kv_put(S_VC,lp,hd)
    for(int lp=0;lp<Lp;lp++)for(int hd=0;hd<hd_n;hd++){
        u16 v=f2h(0.1f + 0.01f*((hd + lp*3)%19));
        feat_put(S_VT, Lp, lp, hd, v);   // 紧凑 Lp 步长(现役 AV 直读用)
        kv_put  (S_VC, lp, hd, v);       // MAX_TOKEN 步长(cache)
    }
    dcache_flush();
    // 路 A:现役紧凑 AV —— mvm_f2w(V_compact, SMAX, O2, T, cin=Lp, HD)
    int rcA=mvm_f2w(S_VT, S_IN, S_O2, T, Lp, hd_n, 0);
    dcache_invalidate();
    // 路 B:strided AV —— mvm_f2w_tile_strided(V_cache, SMAX, O1, T, cin=Lp, cin_stride=MAX_TOKEN, HD)
    int rcB=mvm_f2w_tile_strided(S_VC, S_IN, S_O1, T, Lp, (int)KV_MTEST, hd_n, 0);
    dcache_invalidate();
    uart_puts("[rc] compact="); print_dec(rcA); uart_puts(" strided="); print_dec(rcB); uart_puts("\n");
    // 逐值对比(FP16 bit-exact 期望)
    int mism=0, maxd=0;
    for(int t=0;t<T;t++)for(int hd=0;hd<hd_n;hd++){
        u16 a=feat_get(S_O2,T,t,hd), b=feat_get(S_O1,T,t,hd);
        int d=(a>b)?a-b:b-a; if(d){mism++; if(d>maxd)maxd=d;}
    }
    uart_puts("[t0 hd0-3] compact: "); for(int c=0;c<4;c++){print_dec((int)(h2f(feat_get(S_O2,T,0,c))*10000));uart_puts(" ");}
    uart_puts("\n[t0 hd0-3] strided: "); for(int c=0;c<4;c++){print_dec((int)(h2f(feat_get(S_O1,T,0,c))*10000));uart_puts(" ");}
    uart_puts("\n[结果] u16 mism="); print_dec(mism); uart_puts(" maxd="); print_dec(maxd);
    uart_puts(mism==0?"  => strided 读位精确 ✅\n":"  => strided 读错位 ❌\n");
    uart_puts("==== KV_STRIDED_TEST done ====\n");
    sim_exit(0); for(;;){}
}
#elif defined(KV_TRP_TEST)
// KV cache K-TRP strided 读【自包含验证】:K 按 MAX_TOKEN 步长存 cache,QK^T 读前 Lp 个 K token。
//   QK^T:score[tq][tk]=sum_ch Q[tq][ch]*K[tk][ch]。reduction=HD(通道),cout=Lp(K token)。
//   验:mvm_trp_strided(K_cache, Q, ...) == mvm_trp(K_compact, Q, ...) 逐 u16。
#ifndef KV_MTEST
#define KV_MTEST MAX_TOKEN
#endif
#define TQ_IN   0x80100000u   // Q [T, HD] 紧凑
#define TK_VC   0x81000000u   // K cache(MAX_TOKEN 步长)
#define TK_VT   0x80400000u   // K 紧凑(Lp 步长)对照
#define TO_O1   0x80700000u   // strided QK^T
#define TO_O2   0x80900000u   // 紧凑 QK^T
int main(void){
    uart_puts("\n==== KV_TRP_TEST: K cache(MAX_TOKEN步长) vs 紧凑 QK^T 对拍 ====\n");
#define STG(s) do{ uart_puts(s); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }while(0)
    STG("<s0 start>");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    int T=16, hd_n=HD, Lp=17;   // T 个 query,Lp 个 K token,reduction=HD
    STG("<s1 mksw>");
    for(int tq=0;tq<T;tq++)for(int ch=0;ch<hd_n;ch++)
        feat_put(TQ_IN, T, tq, ch, f2h(0.03f + 0.002f*((ch+tq)%11)));
    STG("<s2 Q>");
    for(int tk=0;tk<Lp;tk++)for(int ch=0;ch<hd_n;ch++){
        u16 v=f2h(0.05f + 0.003f*((ch + tk*2)%17));
        feat_put(TK_VT, Lp, tk, ch, v);   // 紧凑(现役 QK^T 直读)
        kv_put  (TK_VC, tk, ch, v);       // MAX_TOKEN 步长(cache)
    }
    STG("<s3 KV>");
    dcache_flush();
    STG("<s4 flush>");
    int rcA=mvm_trp(TK_VT, TQ_IN, TO_O2, T, hd_n, Lp);          // 紧凑:cout=Lp
    dcache_invalidate();
    int rcB=mvm_trp_strided(TK_VC, TQ_IN, TO_O1, T, hd_n, Lp, (int)KV_MTEST);  // strided
    dcache_invalidate();
    uart_puts("[rc] compact="); print_dec(rcA); uart_puts(" strided="); print_dec(rcB); uart_puts("\n");
    int mism=0, maxd=0;
    for(int tq=0;tq<T;tq++)for(int tk=0;tk<Lp;tk++){
        u16 a=feat_get(TO_O2,T,tq,tk), b=feat_get(TO_O1,T,tq,tk);
        int d=(a>b)?a-b:b-a; if(d){mism++; if(d>maxd)maxd=d;}
    }
    uart_puts("[tq0 tk0-3] compact: "); for(int c=0;c<4;c++){print_dec((int)(h2f(feat_get(TO_O2,T,0,c))*10000));uart_puts(" ");}
    uart_puts("\n[tq0 tk0-3] strided: "); for(int c=0;c<4;c++){print_dec((int)(h2f(feat_get(TO_O1,T,0,c))*10000));uart_puts(" ");}
    uart_puts("\n[结果] u16 mism="); print_dec(mism); uart_puts(" maxd="); print_dec(maxd);
    uart_puts(mism==0?"  => K-TRP strided 位精确 ✅\n":"  => K-TRP strided 错位 ❌(TRP token 步长走别的CSR)\n");
    uart_puts("==== KV_TRP_TEST done ====\n");
    sim_exit(0); for(;;){}
}
#elif defined(KV_ATTN_TEST)
// KV cache decode attention 整链对拍(自包含):同一 K/V,
//   路 A:full attention(整个 T 序列,现役)取【最后一行】O;
//   路 B:attention_decode(Q=最后 1 行,K/V 读 cache 前 Lp=T 行,softmax 关 mask)出 1 行 O。
//   验两者最后一行 O 逐 u16 一致 → 整个 decode 注意力链(strided QK+softmax+strided AV)正确。
//   单头简化:NH=1 头验(改 attention/attention_decode 只跑 hh=0);这里直接用 D=HD=16 单头等价。
#ifndef KV_MTEST
#define KV_MTEST MAX_TOKEN
#endif
#define KA_Q    0x80100000u   // 全序列 Q [T,D]
#define KA_K    0x80300000u   // 全序列 K [T,D]
#define KA_V    0x80500000u   // 全序列 V [T,D]
#define KA_OF   0x80700000u   // full attention 输出
#define KA_Q1   0x80F40000u   // decode 单行 Q 勿用 0x80900000:那是 A_TMP2(分数暂存),撞车会被路A踩烂
#define KA_OD   0x80F80000u   // decode 输出 勿用 0x80B00000:那是 A_TMP3
static float expf_approx(float x){   // e^x,x≤0(softmax 用),泰勒+平方缩放
    if(x<-30) return 0;
    float r=1,t=1; for(int i=1;i<=12;i++){ t*=x/i; r+=t; } return r>0?r:0;
}
int main(void){
    uart_puts("\n==== KV_ATTN_TEST: full-attn last-row vs decode-attn 对拍 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
#ifndef KA_T
#define KA_T 17
#endif
    int T=KA_T;               // Lp=17(跨 2 组)复现 on-board 多组卡点;-DKA_T=6 验小 Lp(不满 lane 组)
    // 造 Q/K/V(全 D 通道,NH=16 头各 HD=16)
    for(int t=0;t<T;t++)for(int c=0;c<D;c++){
        feat_put(KA_Q,T,t,c, f2h(0.02f+0.001f*((c+t)%13)));
        feat_put(KA_K,T,t,c, f2h(0.03f+0.001f*((c*2+t)%11)));
        feat_put(KA_V,T,t,c, f2h(0.04f+0.001f*((c+t*3)%17)));
    }
    // K/V 写进 cache(前 T 行)
    for(int t=0;t<T;t++)for(int c=0;c<D;c++){
        kv_put(KCACHE(0), t, c, feat_get(KA_K,T,t,c));
        kv_put(VCACHE(0), t, c, feat_get(KA_V,T,t,c));
    }
    // decode 单行 Q = Q 的最后一行(token T-1)
    for(int c=0;c<D;c++) feat_put(KA_Q1,1,0,c, feat_get(KA_Q,T,T-1,c));
    dcache_flush();
    // 路 A:full attention(整个 T)
    attention(KA_Q, KA_K, KA_V, KA_OF, T);
    // flush 而非 invalidate:路A输出末段(尤其最后的 h15)是 CPU merge_o_head 写的,
    //   还在 dcache 脏行里;invalidate 会把脏行【丢弃】→ 读回陈旧垃圾(板上实测 h15=INT_MAX)。
    dcache_flush();
#ifdef KA_STAGE
    // 三级中间量取证:attention()跑完后 A_TMP2/A_SMAX 残留【h15(最后一个头)】的分数/概率。
    //   存走 h15 的"末行"(T=17 布局 row16),路B 跑完再存 h15 的 1 行,逐级对比定位 1ulp 出生级。
#define KA_SAVE 0x80E00000u
    { dcache_invalidate();
      for(int c=0;c<T;c++){
        *(volatile u16*)(KA_SAVE+ 0+2*c)=feat_get(A_TMP2,T,T-1,c);   // A 路 h15 QK 分数末行
        *(volatile u16*)(KA_SAVE+64+2*c)=feat_get(A_SMAX,T,T-1,c);   // A 路 h15 softmax 概率末行
      } }
#endif
    // 路 B:decode attention(Q 单行,K/V 读 cache 前 Lp=T)
    attention_decode(KA_Q1, KCACHE(0), VCACHE(0), KA_OD, T);
    dcache_invalidate();
#ifdef KA_STAGE
    { for(int c=0;c<T;c++){
        *(volatile u16*)(KA_SAVE+128+2*c)=feat_get(A_TMP2,1,0,c);    // B 路 h15 QK 分数(1行)
        *(volatile u16*)(KA_SAVE+192+2*c)=feat_get(A_SMAX,1,0,c);    // B 路 h15 softmax 概率
      }
      int m_sc=0,d_sc=0,m_pr=0,d_pr=0;
      for(int c=0;c<T;c++){
        u16 a=*(volatile u16*)(KA_SAVE+0+2*c),  b=*(volatile u16*)(KA_SAVE+128+2*c);
        int d=(a>b)?a-b:b-a; if(d){m_sc++; if(d>d_sc)d_sc=d;}
        u16 p=*(volatile u16*)(KA_SAVE+64+2*c), q=*(volatile u16*)(KA_SAVE+192+2*c);
        int e=(p>q)?p-q:q-p; if(e){m_pr++; if(e>d_pr)d_pr=e;}
      }
      uart_puts("[级1 QK分数 h15] mism="); print_dec(m_sc); uart_puts(" maxd="); print_dec(d_sc);
      uart_puts("\n[级2 softmax h15] mism="); print_dec(m_pr); uart_puts(" maxd="); print_dec(d_pr);
      uart_puts("\n[级1 A vs B 前4] ");
      for(int c=0;c<4;c++){ print_dec((int)(h2f(*(volatile u16*)(KA_SAVE+0+2*c))*10000)); uart_puts("/");
        print_dec((int)(h2f(*(volatile u16*)(KA_SAVE+128+2*c))*10000)); uart_puts(" "); }
      // h15 CPU 金标准分数(score[tk]=Σ_e Q[T-1][240+e]*K[tk][240+e])+cache h15 回读
      uart_puts("\n[h15 CPU gold sc tk0-3] ");
      for(int tk=0;tk<4;tk++){ float s=0; for(int e=0;e<HD;e++)
          s+=h2f(feat_get(KA_Q,T,T-1,240+e))*h2f(feat_get(KA_K,T,tk,240+e));
        print_dec((int)(s*10000)); uart_puts(" "); }
      uart_puts("\n[cache h15 K tk1 c240-243] ");
      for(int c=240;c<244;c++){ print_dec((int)(h2f(kv_get(KCACHE(0),1,c))*10000)); uart_puts(" "); }
      uart_puts("\n[B h15 sc tk4-16] ");
      for(int c=4;c<T;c++){ print_dec((int)(h2f(*(volatile u16*)(KA_SAVE+128+2*c))*10000)); uart_puts(" "); }
      uart_puts("\n");
      // 探针顺序:坏配置会把引擎搞僵、污染后续探针,所以保底方阵(f)排最前;
      //   每探针打 rc(0=done,1=超时)。gold h0: 142 143 145 143 | 142
      { uart_puts("[h0 CPU gold sc tk0-3,16] ");
        for(int tk=0;tk<4;tk++){ float s=0; for(int e=0;e<HD;e++)
            s+=h2f(feat_get(KA_Q,T,T-1,e))*h2f(feat_get(KA_K,T,tk,e));
          print_dec((int)(s*10000)); uart_puts(" "); }
        { float s=0; for(int e=0;e<HD;e++) s+=h2f(feat_get(KA_Q,T,T-1,e))*h2f(feat_get(KA_K,T,16,e));
          print_dec((int)(s*10000)); }
        uint32_t k0=KCACHE(0), q0=KA_Q1;
        // (f) 方阵17读cache(Q重复17行,与生产同形)——保底,最前跑
        { for(int r=0;r<17;r++)for(int e=0;e<HD;e++)
              feat_put(0x80DC0000u,17,r,e, feat_get(KA_Q1,1,0,e));
          dcache_flush();
          int rc=mvm_trp(k0, 0x80DC0000u, A_TMP2, 17, HD, 17); dcache_invalidate();
          uart_puts("\n[微f 方阵17 row16 rc="); print_dec(rc); uart_puts("] ");
          for(int c=0;c<4;c++){ print_dec((int)(h2f(feat_get(A_TMP2,17,16,c))*10000)); uart_puts(" "); }
          print_dec((int)(h2f(feat_get(A_TMP2,17,16,16))*10000)); }
        // (g) 零拷贝广播版:Q单行,in stride=0
        { int Tok=17, cin=HD; int cout_dt=(Tok+TOUT-1)/TOUT;
          GEMM_WR(WT_BASE, k0); GEMM_WR(ACT_BASE, q0);
          GEMM_WR(ACT_HSTRIDE, 0); GEMM_WR(ACT_GSTRIDE, 0);
          GEMM_WR(OUT_BASE, A_TMP2); GEMM_WR(OUT_HSTRIDE, PIX*Tok*cout_dt); GEMM_WR(OUT_GSTRIDE, PIX*Tok);
          GEMM_WR(WT_HSTRIDE, PIX*cin*cout_dt); GEMM_WR(WT_GSTRIDE, PIX*cin);
          GEMM_WR(K, cin); GEMM_WR(N, Tok); GEMM_WR(M, Tok);
          GEMM_WR(SCALE, 0x3e000); GEMM_WR(HEADS, 1); GEMM_WR(POST, 0); GEMM_WR(BIAS_BASE, 0);
          GEMM_START(GEMM_SUBFUNC_ABT);
          int to=TO_POLL; uint32_t rd=0; while(rd!=1&&--to>0) rd=GEMM_DONE();
          dcache_invalidate();
          uart_puts("\n[微g 广播stride0 rc="); print_dec(to>0?0:1); uart_puts("] ");
          for(int c=0;c<4;c++){ print_dec((int)(h2f(feat_get(A_TMP2,17,16,c))*10000)); uart_puts(" "); }
          print_dec((int)(h2f(feat_get(A_TMP2,17,16,16))*10000)); }
        // (h) 同数据拷到【低地址】0x80D80000,方阵读——地址二分下半
        { for(int t=0;t<17;t++)for(int e=0;e<HD;e++)
              feat_put(0x80D80000u,17,t,e, kv_get(KCACHE(0),t,e));
          dcache_flush();
          int rc=mvm_trp(0x80D80000u, 0x80DC0000u, A_TMP2, 17, HD, 17); dcache_invalidate();
          uart_puts("\n[微h 低址拷贝方阵 rc="); print_dec(rc); uart_puts("] ");
          for(int c=0;c<4;c++){ print_dec((int)(h2f(feat_get(A_TMP2,17,16,c))*10000)); uart_puts(" "); }
          print_dec((int)(h2f(feat_get(A_TMP2,17,16,16))*10000)); }
        // (i) 同数据拷到【0x87100000】(稳妥法验证过引擎可读的区域),方阵读——上半
        { for(int t=0;t<17;t++)for(int e=0;e<HD;e++)
              feat_put(0x87100000u,17,t,e, kv_get(KCACHE(0),t,e));
          dcache_flush();
          int rc=mvm_trp(0x87100000u, 0x80DC0000u, A_TMP2, 17, HD, 17); dcache_invalidate();
          uart_puts("\n[微i 0x871拷贝方阵 rc="); print_dec(rc); uart_puts("] ");
          for(int c=0;c<4;c++){ print_dec((int)(h2f(feat_get(A_TMP2,17,16,c))*10000)); uart_puts(" "); }
          print_dec((int)(h2f(feat_get(A_TMP2,17,16,16))*10000)); }
        // (a) T=1 cout17(直读用法,预期错——对照)
        { int rc=mvm_trp(k0, q0, A_TMP2, 1, HD, 17); dcache_invalidate();
          uart_puts("\n[微a T=1 cout17 rc="); print_dec(rc); uart_puts("] ");
          for(int c=0;c<4;c++){ print_dec((int)(h2f(feat_get(A_TMP2,1,0,c))*10000)); uart_puts(" "); }
          print_dec((int)(h2f(feat_get(A_TMP2,1,0,16))*10000)); }
        uart_puts("\n"); } }
#endif
#ifdef KV_ATTN_DBG
    // 调试:头0 手算 QK^T 分数(CPU)vs full-attn 最后行的分数,验哪一步歪
    //   full 的分数在其内部 A_SMAX(softmax后),不好取;这里 CPU 直算 score[T-1][tk]=sum Q[T-1]·K[tk]
    uart_puts("[CPU QK score last-row tk0-3] ");
    for(int tk=0;tk<4;tk++){ float s=0; for(int d=0;d<HD;d++) s+=h2f(feat_get(KA_Q,T,T-1,d))*h2f(feat_get(KA_K,T,tk,d));
        print_dec((int)(s*10000)); uart_puts(" "); } uart_puts("\n");
#endif
    // 比 full 的【最后一行 T-1】vs decode 的【第 0 行】,全 D 通道
    int mism=0, maxd=0;
    for(int c=0;c<D;c++){
        u16 a=feat_get(KA_OF,T,T-1,c), b=feat_get(KA_OD,1,0,c);
        int d=(a>b)?a-b:b-a; if(d){mism++; if(d>maxd)maxd=d;}
    }
    // CPU golden(head 0,最后 query 行):O[d] = sum_tk softmax(score)[tk] * V[tk][d]
    {
        float sc[64], mx=-1e30f, sm=0;
        for(int tk=0;tk<T;tk++){ float s=0; for(int e=0;e<HD;e++) s+=h2f(feat_get(KA_Q,T,T-1,e))*h2f(feat_get(KA_K,T,tk,e)); sc[tk]=s; if(s>mx)mx=s; }
        for(int tk=0;tk<T;tk++){ sc[tk]=expf_approx(sc[tk]-mx); sm+=sc[tk]; }
        uart_puts("[CPU gold c0-3] ");
        for(int d=0;d<4;d++){ float o=0; for(int tk=0;tk<T;tk++) o+=sc[tk]/sm*h2f(feat_get(KA_V,T,tk,d)); print_dec((int)(o*10000)); uart_puts(" "); }
        uart_puts("\n");
    }
    uart_puts("[full last c0-3] "); for(int c=0;c<4;c++){print_dec((int)(h2f(feat_get(KA_OF,T,T-1,c))*10000));uart_puts(" ");}
    uart_puts("\n[decode   c0-3] "); for(int c=0;c<4;c++){print_dec((int)(h2f(feat_get(KA_OD,1,0,c))*10000));uart_puts(" ");}
    uart_puts("\n[结果] u16 mism="); print_dec(mism); uart_puts(" maxd="); print_dec(maxd);
    uart_puts(mism==0?"  => decode attention 整链位精确 ✅\n":"  => decode attention 有差 ❌\n");
    // 哪些通道差(找 head/通道 pattern):打差>50 的前几个通道
    uart_puts("[差>50 通道] ");
    { int shown=0; for(int c=0;c<D && shown<12;c++){ u16 a=feat_get(KA_OF,T,T-1,c),b=feat_get(KA_OD,1,0,c); int dd=(a>b)?a-b:b-a;
        if(dd>50){ uart_puts("c"); print_dec(c); uart_puts("(h"); print_dec(c/HD); uart_puts(")="); print_dec((int)(h2f(b)*10000)); uart_puts("/"); print_dec((int)(h2f(a)*10000)); uart_puts(" "); shown++; } } }
    uart_puts("\n==== KV_ATTN_TEST done ====\n");
#ifdef KV_BRD
    return_to_loader();   // 板级:回 loader(10秒一轮,权重无关)
#else
    sim_exit(0);
#endif
    for(;;){}
}
#elif defined(KV_MEMTEST)
// 板级:验 KV cache 区(0x86800000)+ gather 区(0x87000000)裸机可读写(不涉逻辑)。
//   若板上此测都崩,则那些高地址裸机不可访问 → KV_BASE 得挪低。秒级。
int main(void){
    uart_puts("\n==== KV_MEMTEST: 高地址 DRAM 裸机可写? ====\n");
    volatile unsigned *p;
    unsigned addrs[4]={0x86800000u,0x86bffffcu,0x87000000u,0x871ffffcu};
    for(int i=0;i<4;i++){
        p=(volatile unsigned*)addrs[i];
        uart_puts("[wr 0x"); print_dec((int)(addrs[i]>>16)); uart_puts("]");
        while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
        *p = 0xA5A50000u | i;        // 写
        unsigned rb = *p;            // 读回
        uart_puts(rb==(0xA5A50000u|i)?"ok ":"FAIL ");
        while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    }
    uart_puts("\n==== KV_MEMTEST done(全 ok=高地址可用)====\n");
    return_to_loader();
}
#elif defined(KV_DECBLK_TEST)
// sim 验完整 ts_block_decode:prefill 填 cache(layer0,np行)→ 再 decode 1 步(token np)。
//   对比 decode 输出 vs 【full ts_block 对 np+1 序列的最后一行】——整块(含FFN/Wo/lm前)应一致。
//   layer0 权重@真蓝本前2MB,KV_BASE 压 72MB。这是 chat 崩溃的最后未验环节。
int g_kv_fill_layer, g_kv_fill_np;
#define DB_A  0x80100000u
#define DB_OF 0x81900000u   // full(np+1)输出
#define DB_OD 0x81A00000u   // decode 1步 输出
int main(void){
    uart_puts("\n==== KV_DECBLK_TEST: ts_block_decode 整块对拍 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    // 冷启动暖机(照 NO_WARMUP 注释:首次 LN→MVM 若不暖 rd1 信用泄漏挂死):跑一次废弃 LN
    { for(int c=0;c<D;c++) feat_put(DB_A,16,0,c,f2h(0.1f)); dcache_flush();
      hw_layernorm(WB(OFF_L0_LN1), DB_A, 0x81300000u, 16); dcache_invalidate();
      mvm_f2w(WB(OFF_L0_WQ), 0x81300000u, 0x81340000u, 16, D, D, 0); dcache_invalidate();
      uart_puts("<warmup ok>\n"); }
    int np=7;                       // prompt 7 行
    static int ids[24];
    for(int i=0;i<np+1;i++) ids[i]=100+i;   // np+1 个(prompt + 1个"新"token)
    const u16*wte=(const u16*)WB(OFF_WTE); const u16*wpe=(const u16*)WB(OFF_WPE);
    #define DB_W WB(OFF_L0_LN1),WB(OFF_L0_LN2),WB(OFF_L0_WQ),WB(OFF_L0_WK),WB(OFF_L0_WV),\
                 WB(OFF_L0_WO),WB(OFF_L0_WO_B),WB(OFF_L0_FF1),0,WB(OFF_L0_FF2),WB(OFF_L0_FF2_B)
    // ---- 路 A:full ts_block 对 Tp=np+1(取最后一行=token np 的输出)----
    int Tp=(np+1<16)?16:np+1;       // pad 到 ≥16(照现役约定)
    for(int i=np+1;i<Tp;i++) ids[i]=ids[np];
    embed(DB_A, wte, wpe, ids, Tp); dcache_flush();
    uart_puts("<A.full>\n");
    ts_block(DB_A, DB_OF, DB_W, Tp);
    dcache_invalidate();
    uart_puts("<A.done>\n");
    // ---- 路 B:先 prefill(np行填cache)+ decode 1 步(token np)----
    //   prefill 层0 用 embed(np pad16)
    int Tprf=(np<16)?16:np;
    for(int i=np;i<Tprf;i++) ids[i]=ids[np-1];   // 注意:这会改 ids[np]! 先存回
    embed(DB_A, wte, wpe, ids, Tprf); dcache_flush();
    uart_puts("<B.prefill>\n");
    ts_prefill_layer(DB_A, 0x81B00000u, DB_W, 0,np,Tprf);   // 填 cache[0][0..np-1](out 丢弃)
    uart_puts("<B.prefill done>\n");
    // decode token np:embed_one(ids[np])——但上面 pad 改了 ids[np],恢复
    ids[np]=100+np;
    embed_one(DB_A, wte, wpe, ids[np], np); dcache_flush();
    uart_puts("<B.decode>\n");
    ts_block_decode(DB_A, DB_OD, DB_W, 0, np);   // l=0, L=np
    dcache_invalidate();
    uart_puts("<B.decode done>\n");
    // ---- 比 full 最后行(Tp-1?不,token np 在第 np 行)vs decode 第0行 ----
    int mism=0,maxd=0;
    for(int c=0;c<D;c++){
        u16 a=feat_get(DB_OF,Tp,np,c), b=feat_get(DB_OD,1,0,c);
        int d=(a>b)?a-b:b-a; if(d){mism++; if(d>maxd)maxd=d;}
    }
    uart_puts("[full tokNp c0-3] "); for(int c=0;c<4;c++){print_dec((int)(h2f(feat_get(DB_OF,Tp,np,c))*10000));uart_puts(" ");}
    uart_puts("\n[decode   c0-3] "); for(int c=0;c<4;c++){print_dec((int)(h2f(feat_get(DB_OD,1,0,c))*10000));uart_puts(" ");}
    uart_puts("\n[结果] mism="); print_dec(mism); uart_puts(" maxd="); print_dec(maxd);
    uart_puts(mism==0?"  => decode block 位精确 ✅\n":(maxd<20?"  => decode block ≤良性(argmax安全)\n":"  => decode block 有错 ❌\n"));
    uart_puts("==== KV_DECBLK_TEST done ====\n");
    sim_exit(0); for(;;){}
}
#elif defined(KV_MLAYER_TEST)
// sim 复现【板级 KV vs 无cache 数值分叉】:8 层 prefill(ts_prefill_layer 链)vs
//   8 层无cache(ts_block 链),同 pad prompt,逐层对比输出 + 最终 LNf 激活。
//   板上首 token 就分叉(KV=1263/nc=890),LNf 激活符号都反 → prefill 前向已错。
//   本测在【确定性 sim】里复现,逐层定位 cache-fill 从哪层开始污染主输出。
//   KV_BASE 需压进 72MB(sim tb DRAM 有限):编译加 -DKV_BASE=0x81000000u -DMAX_TOKEN=64。
int g_kv_fill_layer, g_kv_fill_np;
#define ML_A0  0x80100000u   // 无cache ping
#define ML_O0  0x81900000u   // 无cache pong(避开 ts_block scratch 0x809-0x818)
#define ML_A1  0x81A00000u   // KV ping
#define ML_O1  0x81B00000u   // KV pong
#define ML_LNA 0x81C00000u   // 无cache LNf 输出
#define ML_LNB 0x81D00000u   // KV LNf 输出
// LAYER_OFF/O_* 在文件后段(1990)才定义,本测在前,故本地复制一份。
static const uint32_t ML_LAYER_OFF[8][10] = {
#define MLO(l) { OFF_L##l##_LN1, OFF_L##l##_LN2, OFF_L##l##_WQ, OFF_L##l##_WK, OFF_L##l##_WV, \
                 OFF_L##l##_WO, OFF_L##l##_WO_B, OFF_L##l##_FF1, OFF_L##l##_FF2, OFF_L##l##_FF2_B }
    MLO(0),MLO(1),MLO(2),MLO(3),MLO(4),MLO(5),MLO(6),MLO(7)
#undef MLO
};
enum { O_LN1,O_LN2,O_WQ,O_WK,O_WV,O_WO,O_WOB,O_FF1,O_FF2,O_FF2B };
#define LAYER_OFF ML_LAYER_OFF
int main(void){
    uart_puts("\n==== KV_MLAYER_TEST: 8层 prefill vs 无cache 对拍 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    const u16*wte=(const u16*)WB(OFF_WTE); const u16*wpe=(const u16*)WB(OFF_WPE);
    // 暖机(照 NO_WARMUP:首次 LN→MVM 不暖 rd1 信用泄漏)
    { for(int c=0;c<D;c++) feat_put(ML_A0,16,0,c,f2h(0.1f)); dcache_flush();
      hw_layernorm(WB(OFF_L0_LN1), ML_A0, 0x81300000u, 16); dcache_invalidate();
      mvm_f2w(WB(OFF_L0_WQ), 0x81300000u, 0x81340000u, 16, D, D, 0); dcache_invalidate();
      uart_puts("<warmup ok>\n"); }
    int np=5; static int ids[16];
    for(int i=0;i<np;i++) ids[i]=100+i;
    int Tp=(np<16)?16:np; for(int i=np;i<Tp;i++) ids[i]=ids[np-1];
    // ---- 路 A:8 层无cache(ts_block 链)----
    #define ML_L0A 0x81E00000u   // 无cache L0 输出快照
    embed(ML_A0, wte, wpe, ids, Tp); dcache_flush();
    { uint32_t cur=ML_A0,nxt=ML_O0;
      for(int l=0;l<NL;l++){ const uint32_t*o=LAYER_OFF[l];
        ts_block(cur,nxt, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),WB(o[O_WV]),
                 WB(o[O_WO]),WB(o[O_WOB]),WB(o[O_FF1]),0,WB(o[O_FF2]),WB(o[O_FF2B]),Tp);
        if(l==0){ dcache_invalidate();   // 快照无cache L0 输出
          for(int t=0;t<Tp;t++)for(int c=0;c<D;c++) feat_put(ML_L0A,Tp,t,c, feat_get(nxt,Tp,t,c));
          dcache_flush(); }
        uint32_t t=cur;cur=nxt;nxt=(t==ML_A0)?ML_O0:ML_A0;
      }
      hw_layernorm(WB(OFF_LNF),cur,ML_LNA,Tp); dcache_invalidate();
    }
    uart_puts("<A(无cache) done>\n");
    dcache_invalidate();
    uart_puts("[nc  L0out c0-7]"); for(int c=0;c<8;c++){uart_puts(" 0x");u16 v=feat_get(ML_L0A,Tp,np-1,c);for(int i=12;i>=0;i-=4){int dd=(v>>i)&0xf;uart_putc(dd<10?('0'+dd):('a'+dd-10));}}
    uart_puts("\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    // ---- 路 B:8 层 KV prefill(ts_prefill_layer 链)----
    embed(ML_A1, wte, wpe, ids, Tp); dcache_flush();
    { uint32_t cur=ML_A1,nxt=ML_O1;
      for(int l=0;l<NL;l++){ const uint32_t*o=LAYER_OFF[l];
        ts_prefill_layer(cur,nxt, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),WB(o[O_WV]),
                         WB(o[O_WO]),WB(o[O_WOB]),WB(o[O_FF1]),0,WB(o[O_FF2]),WB(o[O_FF2B]),l,np,Tp);
        if(l==0){ dcache_invalidate();   // 抓 KV 的 L0 输出(nxt),和无cache L0 对比
          uart_puts("[KV  L0out c0-7]"); for(int c=0;c<8;c++){uart_puts(" 0x");u16 v=feat_get(nxt,Tp,np-1,c);for(int i=12;i>=0;i-=4){int dd=(v>>i)&0xf;uart_putc(dd<10?('0'+dd):('a'+dd-10));}}
          uart_puts("\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
        uint32_t t=cur;cur=nxt;nxt=(t==ML_A1)?ML_O1:ML_A1;
      }
      hw_layernorm(WB(OFF_LNF),cur,ML_LNB,Tp); dcache_invalidate();
    }
    uart_puts("<B(KV prefill) done>\n");
    // ---- 比最终 LNf 激活(np-1 行,喂 lm_head 的那行)----
    int mism=0,maxd=0;
    for(int c=0;c<D;c++){
        u16 a=feat_get(ML_LNA,Tp,np-1,c), b=feat_get(ML_LNB,Tp,np-1,c);
        int d=(a>b)?a-b:b-a; if(d){mism++; if(d>maxd)maxd=d;}
    }
    uart_puts("[nc  LNf np-1 c0-7]"); for(int c=0;c<8;c++){uart_puts(" 0x");u16 v=feat_get(ML_LNA,Tp,np-1,c);for(int i=12;i>=0;i-=4){int dd=(v>>i)&0xf;uart_putc(dd<10?('0'+dd):('a'+dd-10));}}
    uart_puts("\n[KV  LNf np-1 c0-7]"); for(int c=0;c<8;c++){uart_puts(" 0x");u16 v=feat_get(ML_LNB,Tp,np-1,c);for(int i=12;i>=0;i-=4){int dd=(v>>i)&0xf;uart_putc(dd<10?('0'+dd):('a'+dd-10));}}
    uart_puts("\n[结果] LNf mism="); print_dec(mism); uart_puts(" maxd="); print_dec(maxd);
    uart_puts(mism==0?"  => KV prefill 与无cache 位精确 ✅\n":"  => ★分叉复现!prefill 前向已错 ❌\n");
    uart_puts("==== KV_MLAYER_TEST done ====\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
#ifdef ML_BOARD
    return_to_loader();   // 板级:回 bootloader(权重留)
#else
    sim_exit(0);
#endif
    for(;;){}
}
#elif defined(LMHEAD_HD_TEST)
// headed vs 单tile lm_head 同run对拍(同一执行内比,排除跨 run 的板级非确定性)。
//   同一输入激活,先单tile跑 lm_head(→LT_OUT),再 headed 跑(→HD_OUT),逐个 logit 对比
//   + 各自 argmax + 各自耗时。bit-exact 且 argmax 同 → headed 数值正确。
//   配 -DVOCAB_PRUNE 则 cout=VOCAB_K(裁词表,需灌 ts_weights_prune.bin);否则 cout=VOCAB。
//   编:-DTOUT=16 -DLMHEAD_HD_TEST [-DVOCAB_PRUNE]。板级自跑回loader。
#ifdef VOCAB_PRUNE
  #define HT_COUT VOCAB_K
#else
  #define HT_COUT VOCAB
#endif
#define HT_IN   0x81680000u   // = LM_IN
#define LT_OUT  0x81700000u   // 单tile logits(避开 LM_OUT=0x816C0000,~100KB)
#define HD_OUT  0x81880000u   // headed logits(单tile后 ~100KB,再留余量)
static void ht_ms(unsigned cyc){ print_dec((int)(cyc/50000u)); uart_puts("ms"); }  // 50MHz(print_ms在后)
static unsigned ht_cyc(void){ unsigned c; __asm__ volatile("csrr %0, 0xC00":"=r"(c)::"memory"); return c; }
int main(void){
    uart_puts("\n==== LMHEAD_HD_TEST: headed vs 单tile 同run对拍 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    // 暖机(首次 LN→MVM 不暖 rd1 信用泄漏)
    { for(int c=0;c<D;c++) feat_put(HT_IN,16,0,c,f2h(0.1f)); dcache_flush();
      hw_layernorm(WB(OFF_L0_LN1), HT_IN, 0x81300000u, 16); dcache_invalidate();
      mvm_f2w(WB(OFF_L0_WQ), 0x81300000u, 0x81340000u, 16, D, D, 0); dcache_invalidate();
      uart_puts("<warmup ok>\n"); }
    // 造一行确定性输入激活(非全0,避免退化)
    for(int c=0;c<D;c++) feat_put(HT_IN,1,0,c, f2h(0.05f*((c%7)-3)));
    dcache_flush();
    uart_puts("[cout="); print_dec(HT_COUT); uart_puts("]\n");
    // ---- 单tile ----
    unsigned t0=ht_cyc();
    mvm_f2w(WB(OFF_WTE_HW), HT_IN, LT_OUT, 1, D, HT_COUT, 0);
    dcache_invalidate();
    unsigned t1=ht_cyc();
    // ---- headed ----
    mvm_f2w_headed(WB(OFF_WTE_HW), HT_IN, HD_OUT, 1, D, HT_COUT);
    dcache_invalidate();
    unsigned t2=ht_cyc();
    // ---- 逐 logit 对比 + 各自 argmax ----
    int mism=0,maxd=0, bestL=0,bestH=0; float bvL=-1e30f,bvH=-1e30f;
    for(int v=0;v<HT_COUT;v++){
        u16 a=feat_get(LT_OUT,1,0,v), b=feat_get(HD_OUT,1,0,v);
        int d=(a>b)?a-b:b-a; if(d){mism++; if(d>maxd)maxd=d;}
        float sL=h2f(a); if(sL>bvL){bvL=sL;bestL=v;}
        float sH=h2f(b); if(sH>bvH){bvH=sH;bestH=v;}
    }
    uart_puts("[单tile] "); ht_ms(t1-t0); uart_puts(" argmax="); print_dec(bestL);
    uart_puts("\n[headed] "); ht_ms(t2-t1); uart_puts(" argmax="); print_dec(bestH);
    uart_puts("\n[logits mism="); print_dec(mism); uart_puts(" maxd="); print_dec(maxd);
    uart_puts("]\n");
    if(mism==0)              uart_puts("=> headed 与单tile 逐logit bit-exact ✅\n");
    else if(bestL==bestH)    uart_puts("=> logits有微差但 argmax 同(良性,故事不变)△\n");
    else                     uart_puts("=> ★argmax 不同!headed 有真数值问题 ❌\n");
    uart_puts("==== LMHEAD_HD_TEST done ====\n");
    while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    return_to_loader(); for(;;){}
}
#elif defined(KV_HOOK_TEST)
// sim 对比:同输入,ts_block(无hook) vs ts_prefill_layer(有hook) 的 out_base 是否逐字节一致。
//   若不一致 → hook 破坏了 ts_block 主输出(会出乱码)。layer0 权重@真蓝本前2MB,地址压 72MB。
int g_kv_fill_layer, g_kv_fill_np;
#define KH_A  0x80100000u
#define KH_O1 0x81900000u   // ts_block 路A 输出(避开 ts_block scratch 0x80900000-0x81800000;在其后、权重前)
#define KH_O2 0x81A00000u   // ts_prefill_layer 路B 输出
int main(void){
    uart_puts("\n==== KV_HOOK_TEST: hook 是否破坏 ts_block 主输出 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    int np=7, Tp=16;
    static int ids[16];
    for(int i=0;i<np;i++) ids[i]=100+i;
    for(int i=np;i<Tp;i++) ids[i]=ids[np-1];
    const u16*wte=(const u16*)WB(OFF_WTE); const u16*wpe=(const u16*)WB(OFF_WPE);
    // 路 A:无 hook 的 ts_block(g_kv_fill_layer=-1)
    embed(KH_A, wte, wpe, ids, Tp); dcache_flush();
    g_kv_fill_layer=-1;
    ts_block(KH_A, KH_O1, WB(OFF_L0_LN1),WB(OFF_L0_LN2),WB(OFF_L0_WQ),WB(OFF_L0_WK),WB(OFF_L0_WV),
             WB(OFF_L0_WO),WB(OFF_L0_WO_B),WB(OFF_L0_FF1),0,WB(OFF_L0_FF2),WB(OFF_L0_FF2_B),Tp);
    dcache_invalidate();
    // 路 B:ts_prefill_layer(= ts_block + 之后填 cache),验其主输出 == 纯 ts_block
    embed(KH_A, wte, wpe, ids, Tp); dcache_flush();
    ts_prefill_layer(KH_A, KH_O2, WB(OFF_L0_LN1),WB(OFF_L0_LN2),WB(OFF_L0_WQ),WB(OFF_L0_WK),WB(OFF_L0_WV),
                     WB(OFF_L0_WO),WB(OFF_L0_WO_B),WB(OFF_L0_FF1),0,WB(OFF_L0_FF2),WB(OFF_L0_FF2_B),0,np,Tp);
    dcache_invalidate();
    // 对比 out_base 逐字节(全 T×D)
    int mism=0,maxd=0;
    for(int t=0;t<Tp;t++)for(int c=0;c<D;c++){
        u16 a=feat_get(KH_O1,Tp,t,c), b=feat_get(KH_O2,Tp,t,c);
        int d=(a>b)?a-b:b-a; if(d){mism++; if(d>maxd)maxd=d;}
    }
    uart_puts("[无hook t0 c0-3] "); for(int c=0;c<4;c++){print_dec((int)(h2f(feat_get(KH_O1,Tp,0,c))*10000));uart_puts(" ");}
    uart_puts("\n[有hook t0 c0-3] "); for(int c=0;c<4;c++){print_dec((int)(h2f(feat_get(KH_O2,Tp,0,c))*10000));uart_puts(" ");}
    uart_puts("\n[结果] mism="); print_dec(mism); uart_puts(" maxd="); print_dec(maxd);
    uart_puts(mism==0?"  => hook 不破坏主输出 ✅\n":"  => hook 破坏了 ts_block 输出 ❌(乱码根因)\n");
    uart_puts("==== KV_HOOK_TEST done ====\n");
    sim_exit(0); for(;;){}
}
#elif defined(KV_PREFILL_TEST)
// sim 复现 prefill 崩溃(自包含,layer0 权重@真蓝本前2MB,KV_BASE 压进72MB):
//   embed 小 prompt → ts_prefill_layer(层0)。若崩/挂,与板上同点。地址全 <72MB。
//   编译:-DKV_CACHE -DKV_PREFILL_TEST -DKV_BASE=0x81000000u -DMAX_TOKEN=64
//   镜像:layer0 权重(截前2MB)@0x82000000 + 本程序@0x80000000(merge)。
static int lm_head_argmax(uint32_t xf_base,int T,int last_t);   // 前置(定义在后)
// 全 8 层 + 几步 decode 的完整复现(-DKV_FULL);默认只 layer0。
static const uint32_t KVT_OFF[8][10] = {
  {OFF_L0_LN1,OFF_L0_LN2,OFF_L0_WQ,OFF_L0_WK,OFF_L0_WV,OFF_L0_WO,OFF_L0_WO_B,OFF_L0_FF1,OFF_L0_FF2,OFF_L0_FF2_B},
  {OFF_L1_LN1,OFF_L1_LN2,OFF_L1_WQ,OFF_L1_WK,OFF_L1_WV,OFF_L1_WO,OFF_L1_WO_B,OFF_L1_FF1,OFF_L1_FF2,OFF_L1_FF2_B},
  {OFF_L2_LN1,OFF_L2_LN2,OFF_L2_WQ,OFF_L2_WK,OFF_L2_WV,OFF_L2_WO,OFF_L2_WO_B,OFF_L2_FF1,OFF_L2_FF2,OFF_L2_FF2_B},
  {OFF_L3_LN1,OFF_L3_LN2,OFF_L3_WQ,OFF_L3_WK,OFF_L3_WV,OFF_L3_WO,OFF_L3_WO_B,OFF_L3_FF1,OFF_L3_FF2,OFF_L3_FF2_B},
  {OFF_L4_LN1,OFF_L4_LN2,OFF_L4_WQ,OFF_L4_WK,OFF_L4_WV,OFF_L4_WO,OFF_L4_WO_B,OFF_L4_FF1,OFF_L4_FF2,OFF_L4_FF2_B},
  {OFF_L5_LN1,OFF_L5_LN2,OFF_L5_WQ,OFF_L5_WK,OFF_L5_WV,OFF_L5_WO,OFF_L5_WO_B,OFF_L5_FF1,OFF_L5_FF2,OFF_L5_FF2_B},
  {OFF_L6_LN1,OFF_L6_LN2,OFF_L6_WQ,OFF_L6_WK,OFF_L6_WV,OFF_L6_WO,OFF_L6_WO_B,OFF_L6_FF1,OFF_L6_FF2,OFF_L6_FF2_B},
  {OFF_L7_LN1,OFF_L7_LN2,OFF_L7_WQ,OFF_L7_WK,OFF_L7_WV,OFF_L7_WO,OFF_L7_WO_B,OFF_L7_FF1,OFF_L7_FF2,OFF_L7_FF2_B},
};
int main(void){
    uart_puts("\n==== KV_PREFILL_TEST: prefill/decode 板级复现 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    int np=7, Tp=16;
    static int ids[600];
    for(int i=0;i<np;i++) ids[i]=100+i;       // 任意合法 id
    for(int i=np;i<Tp;i++) ids[i]=ids[np-1];
    const u16*wte=(const u16*)WB(OFF_WTE);
    const u16*wpe=(const u16*)WB(OFF_WPE);
    uart_puts("<t.embed>\n");
    embed(A_ACT0, wte, wpe, ids, Tp); dcache_flush();
#ifdef KV_FULL
    // 全 8 层 prefill + lm_head + 3 步 decode(完整复现 chat 路径)
    uint32_t cur=A_ACT0, nxt=A_OUT;
    for(int l=0;l<8;l++){ const uint32_t*o=KVT_OFF[l];
        uart_puts("<p.L"); print_dec(l); uart_puts(">"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
        ts_prefill_layer(cur,nxt, WB(o[0]),WB(o[1]),WB(o[2]),WB(o[3]),WB(o[4]),WB(o[5]),WB(o[6]),WB(o[7]),0,WB(o[8]),WB(o[9]),l,np,Tp);
        uint32_t t=cur;cur=nxt;nxt=(t==A_ACT0)?A_OUT:A_ACT0;
    }
    uart_puts("<p.lnf>"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    hw_layernorm(WB(OFF_LNF),cur,A_ACT1,Tp); dcache_invalidate();
    // 跳过 lm_head(它在别的 #else 分支不可见);用固定 id 续 decode(只为复现 prefill/decode 崩溃)
    ids[np]=200;
    uart_puts("<p.done>\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    for(int step=1; step<3; step++){ int L=np+step;
        uart_puts("<D"); print_dec(step); uart_puts(">"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
        embed_one(A_ACT0, wte, wpe, ids[L-1], L-1); dcache_flush();
        uint32_t c2=A_ACT0, n2=A_OUT;
        for(int l=0;l<8;l++){ const uint32_t*o=KVT_OFF[l];
            ts_block_decode(c2,n2, WB(o[0]),WB(o[1]),WB(o[2]),WB(o[3]),WB(o[4]),WB(o[5]),WB(o[6]),WB(o[7]),0,WB(o[8]),WB(o[9]),l,L-1);
            uint32_t t=c2;c2=n2;n2=(t==A_ACT0)?A_OUT:A_ACT0; }
        hw_layernorm(WB(OFF_LNF),c2,A_ACT1,1); dcache_invalidate();
        ids[L]=201+step;
        uart_puts("<D"); print_dec(step); uart_puts("ok>"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
    }
    uart_puts("\n");
#else
    uart_puts("<t.prefill L0>\n");
    ts_prefill_layer(A_ACT0, A_OUT, WB(OFF_L0_LN1),WB(OFF_L0_LN2),WB(OFF_L0_WQ),WB(OFF_L0_WK),WB(OFF_L0_WV),
                     WB(OFF_L0_WO),WB(OFF_L0_WO_B),WB(OFF_L0_FF1),0,WB(OFF_L0_FF2),WB(OFF_L0_FF2_B),0,np,Tp);
    uart_puts("<t.L0 done>\n");
    uart_puts("[cache K t0 c0-3] ");
    for(int c=0;c<4;c++){ print_dec((int)(h2f(kv_get(KCACHE(0),0,c))*10000)); uart_puts(" "); }
    uart_puts("\n");
#endif
    uart_puts("==== KV_PREFILL_TEST done ====\n");
#ifdef KV_BRD
    return_to_loader();   // 板上:回 bootloader(权重留),不 sim_exit
#else
    sim_exit(0); for(;;){}
#endif
}
#elif defined(KV_T1_TEST)
// T=1 各算子边界【不挂死】验证(自包含):decode 路径的 LN/softmax/residual/hw_gelu 在 Win=1
//   是否挂死是设计标注的最大未知。逐个跑,每个前后打标记 → 卡在哪个立刻现形(不用板上盲测)。
#define T1_A  0x80100000u
#define T1_B  0x80300000u
#define T1_C  0x80500000u
int main(void){
    uart_puts("\n==== KV_T1_TEST: decode 各算子 T=1 不挂死验证 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    // 造 1 行输入(D 通道)+ LN gamma=1/bias=0(ln_pack 布局:addr=(seg*CHIN_DT+ch/8)*16+(ch%8)*2)
    for(int c=0;c<D;c++) feat_put(T1_A,1,0,c, f2h(0.1f+0.001f*c));
    int chin_dt=(D+TOUT-1)/TOUT;
    for(int c=0;c<D;c++){
        *(volatile u16*)(T1_B + (unsigned)(0*chin_dt + c/TOUT)*PIX + (c%TOUT)*2) = f2h(1.0f); // gamma
        *(volatile u16*)(T1_B + (unsigned)(1*chin_dt + c/TOUT)*PIX + (c%TOUT)*2) = f2h(0.0f); // bias
    }
    dcache_flush();
    uart_puts("<<1 LN T=1...>>\n");
    int r1=hw_layernorm(T1_B, T1_A, T1_C, 1);
    uart_puts(r1?"  LN T=1 TIMEOUT/HANG ❌\n":"  LN T=1 ok ✅\n"); dcache_invalidate();
    // softmax 1×Lp(Lp=17)不掩码
    for(int lp=0;lp<17;lp++) feat_put(T1_A,1,0,lp, f2h(0.05f+0.01f*(lp%7)));
    dcache_flush();
    uart_puts("<<2 softmax 1xLp...>>\n");
    int r2=hw_softmax_m(T1_A, T1_C, 17, 0);
    uart_puts(r2?"  softmax T=1 TIMEOUT ❌\n":"  softmax T=1 ok ✅\n"); dcache_invalidate();
    // residual(elem 硬件加)1 行
    for(int c=0;c<D;c++){ feat_put(T1_A,1,0,c,f2h(0.2f)); feat_put(T1_B,1,0,c,f2h(0.3f)); }
    dcache_flush();
    uart_puts("<<3 residual T=1...>>\n");
    residual(T1_C, T1_A, T1_B, 1);
    uart_puts("  residual T=1 ok ✅\n"); dcache_invalidate();
    // hw_gelu_inplace 1 行(FFN=1024,按 TOUT 组分块,每 tile T=1)
    for(int c=0;c<64;c++) feat_put(T1_A,1,0,c,f2h(0.1f*c-1.0f));
    dcache_flush();
    build_identity_weight();   // hw_gelu 需单位阵
    uart_puts("<<4 hw_gelu T=1(cout=64)...>>\n");
    hw_gelu_inplace(T1_A, 1, 64);
    uart_puts("  hw_gelu T=1 ok ✅\n"); dcache_invalidate();
    // 5:reduction 分块 MVM T=1(FFN decode 走这条:cin=257>RED_MAX=256 → 分块+elem累加)
    //   造 cin=257 全 1 权重 + 1 行输入,期望 out=输入和。验分块累加 T=1 不挂死+数值对。
    {
        int cin=D+1, cout=16, cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
        for(int ci=0;ci<cin;ci++) feat_put(T1_A,1,0,ci, f2h(0.005f+0.0001f*(ci%13)));
        for(int co0=0;co0<cout;co0+=TOUT)
            for(int ci=0;ci<cin;ci++)for(int co=0;co<TOUT;co++)
                wt_put_f2w(T1_B+(unsigned)(co0/TOUT)*cin_pad*PIX, cin_pad, ci, co, f2h(1.0f));
        dcache_flush();
        uart_puts("<<5 reduction分块 MVM T=1(cin=257)...>>\n");
        int r5=mvm_f2w(T1_B, T1_A, T1_C, 1, cin, cout, 0);
        dcache_invalidate();
        float s=0; for(int ci=0;ci<cin;ci++) s+=h2f(feat_get(T1_A,1,0,ci));
        float hw=h2f(feat_get(T1_C,1,0,0));
        int d=(int)(s*10000)-(int)(hw*10000); if(d<0)d=-d;
        uart_puts(r5?"  分块MVM T=1 TIMEOUT ❌\n":(d<50?"  分块MVM T=1 ok ✅\n":"  分块MVM T=1 数值错 ❌\n"));
        uart_puts("   expect="); print_dec((int)(s*10000)); uart_puts(" hw="); print_dec((int)(hw*10000)); uart_puts("\n");
    }
    uart_puts("==== KV_T1_TEST done(全过=decode 各算子 T=1 安全)====\n");
    sim_exit(0); for(;;){}
}
#elif defined(TS_MVM_RACE)
// 自包含 reduction 分块竞态复现(不用权重蓝本,秒级跑完):
//   造一个 T×cin 输入 + cin×cout 权重(F2W 布局),cin=256>RED_MAX(192)→ 走 reduction 分块
//   (2 块:192+64)+ CPU 累加。用全 1 权重的一列 + 已知输入,使【期望输出】= 输入列和,
//   逐值和 CPU 直算对比。若硬件分块累加漏了第2块 → 立刻现形。
//   -DRACE_SINGLE:把 cin 压到 <=RED_MAX(不分块)当对照(应恒对)。
#define R_IN   0x80100000u
#define R_WT   0x80400000u
#define R_OUT  0x80700000u
#define R_T    16
#ifdef RACE_SINGLE
#define R_CIN  128
#else
#define R_CIN  256
#endif
#define R_COUT 16
int main(void){
    uart_puts("\n==== TS_MVM_RACE: reduction 分块累加竞态复现 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    int T=R_T, cin=R_CIN, cout=R_COUT;
    uart_puts("[cfg] cin="); print_dec(cin); uart_puts(" RED_MAX="); print_dec(RED_MAX);
    uart_puts(cin>RED_MAX?" -> 分块\n":" -> 单块\n");
    // 输入 x[t][ci] = 小值,权重 w[ci][co] = 1.0(F2W 布局)。期望 out[t][co] = sum_ci x[t][ci]。
    for(int t=0;t<T;t++)for(int ci=0;ci<cin;ci++){
        float x = 0.01f + 0.001f*((ci+ t*3) % 17);   // 确定性小值,遍历各 ci
        feat_put(R_IN, T, t, ci, f2h(x));
    }
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
    for(int co0=0;co0<cout;co0+=TOUT){
        for(int ci=0;ci<cin;ci++)for(int co=0;co<TOUT;co++)
            wt_put_f2w(R_WT + (unsigned)(co0/TOUT)*cin_pad*PIX, cin_pad, ci, co, f2h(1.0f));
    }
    dcache_flush();
    // 硬件 MVM(gelu=0)
    int rc=mvm_f2w(R_WT, R_IN, R_OUT, T, cin, cout, 0);
    dcache_invalidate();
    uart_puts("[mvm rc="); print_dec(rc); uart_puts("]\n");
    // CPU 期望:out[t][co] = sum_ci x[t][ci]
    int mism=0, maxd=0, wt_=0, wc_=0;
    for(int t=0;t<T;t++){
        float s=0; for(int ci=0;ci<cin;ci++) s+=h2f(feat_get(R_IN,T,t,ci));
        for(int co=0;co<cout;co++){
            float hw=h2f(feat_get(R_OUT,T,t,co));
            int a=(int)(s*10000), b=(int)(hw*10000);
            int d=a>b?a-b:b-a; if(d>maxd){maxd=d;wt_=t;wc_=co;} if(d>50) mism++;
        }
    }
    // dump t0 co0 期望 vs 硬件
    { float s=0; for(int ci=0;ci<cin;ci++) s+=h2f(feat_get(R_IN,T,0,ci));
      uart_puts("[t0 co0] expect(sum)="); print_dec((int)(s*10000));
      uart_puts(" hw="); print_dec((int)(h2f(feat_get(R_OUT,T,0,0))*10000)); uart_puts("\n"); }
    uart_puts("[结果] mism(>0.005)="); print_dec(mism); uart_puts(" maxd x10000="); print_dec(maxd);
    uart_puts(" @t="); print_dec(wt_); uart_puts(" co="); print_dec(wc_);
    uart_puts(mism==0?"  => 累加正确 ✅\n":"  => 分块累加漏项 ❌\n");
    uart_puts("==== TS_MVM_RACE done ====\n");
    sim_exit(0); for(;;){}
}
#elif defined(GELU_VERIFY)
// 硬件 GELU 数值验证版(纯自包含,不用权重蓝本):内嵌固定输入 feature,分别用
//   hw_gelu_inplace(单位阵 MVM+gelu=1) 和 cpu_gelu_inplace(软浮点二阶多项式) 处理,
//   逐值 dump 对比。另单独做一次【单位阵 MVM 不带 gelu】验 out==in(证明恒等阵布局对)。
//   编译:-DTOUT=16 -DGELU_VERIFY(硬件版);再加 -DCPU_GELU 无关(本版两条路都跑)。
//   跑 tb_soc(MATRIX_TOUT_T16 二进制),不上板。
#define GV_IN     0x80100000u   // 输入 feature(已知值)
#define GV_HW     0x80200000u   // 硬件 GELU 工作副本(in-place)
#define GV_CPU    0x80300000u   // CPU GELU 工作副本(in-place)
#define GV_IDOUT  0x80400000u   // 单位阵 MVM(不 gelu)输出(验 out==in)
#define GV_T      16
#define GV_COUT   32            // 2 个 TOUT 组(Tout16→32 通道),够验分块+多组
static void gv_dump(const char*name, uint32_t base, int cnt){
    uart_puts(name);
    for(int c=0;c<cnt;c++){ int v=(int)(h2f(feat_get(base,GV_T,0,c))*10000); print_dec(v); uart_puts(" "); }
    uart_puts("\n");
}
int main(void){
    uart_puts("\n==== GELU_VERIFY: hw_gelu vs cpu_gelu (self-contained) ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    int T=GV_T, COUT=GV_COUT;
    // --- 1) 内嵌固定输入 feature(t=0..T-1, c=0..COUT-1):线性+小偏,覆盖 GELU 曲线各段 ---
    //   x = (c - COUT/2)*0.25 + t*0.03  → 跨 [-4, +4] 左右,含负/零/正,压 GELU 各分支。
    for(int t=0;t<T;t++)for(int c=0;c<COUT;c++){
        float x = (float)(c - COUT/2)*0.25f + (float)t*0.03f;
        u16 v=f2h(x);
        feat_put(GV_IN,  T, t, c, v);
        feat_put(GV_HW,  T, t, c, v);
        feat_put(GV_CPU, T, t, c, v);
    }
    dcache_flush();
    // --- 2) 先单独验单位阵:单位阵 MVM(不 gelu),out 应 == in ---
    build_identity_weight();          // 建 TOUT×TOUT 单位阵 @ A_IDENT
    uart_puts("\n[A] 恒等阵 MVM(不 gelu):out 应 == in\n");
    for(int co0=0; co0<COUT; co0+=TOUT){
        int cb=COUT-co0; if(cb>TOUT) cb=TOUT;
        uint32_t blk = GV_IN + (unsigned)(co0/TOUT)*T*PIX;
        uint32_t ob  = GV_IDOUT + (unsigned)(co0/TOUT)*T*PIX;
        int rc=mvm_f2w_tile(A_IDENT, blk, ob, T, cb, cb, 0);   // gelu=0
        uart_puts("  ident MVM co0="); print_dec(co0); uart_puts(" rc="); print_dec(rc); uart_puts("\n");
    }
    dcache_invalidate();
    gv_dump("  in    t0 c0-7 x10000: ", GV_IN,   8);
    gv_dump("  identt0 c0-7 x10000: ", GV_IDOUT, 8);
    // 逐值判 out==in(FP16 精确;单位阵乘不改值)
    { int mism=0, maxd=0;
      for(int t=0;t<T;t++)for(int c=0;c<COUT;c++){
          int a=(int)(h2f(feat_get(GV_IN,   T,t,c))*10000);
          int b=(int)(h2f(feat_get(GV_IDOUT,T,t,c))*10000);
          int d=a>b?a-b:b-a; if(d>maxd)maxd=d; if(d>2) mism++;
      }
      uart_puts("  [A结果] ident vs in: mismatch(>0.0002)="); print_dec(mism);
      uart_puts(" maxdiff x10000="); print_dec(maxd);
      uart_puts(mism==0?"  => 恒等阵布局正确 ✅\n":"  => 恒等阵布局/MVM 有误 ❌\n");
    }
    // --- 3) 硬件 GELU(单位阵 MVM+gelu=1,in-place via A_GELU_OUT+memcpy)---
    uart_puts("\n[B] 硬件 GELU(hw_gelu_inplace)\n");
    hw_gelu_inplace(GV_HW, T, COUT);
    dcache_invalidate();
    // --- 4) CPU GELU(软浮点二阶多项式,同式)---
    cpu_gelu_inplace(GV_CPU, T, COUT);
    dcache_flush();
    // --- 5) 对比 dump(t=0 前 8 通道 + t=0 全 32 通道)---
    uart_puts("\n[对比] t=0 前 8 通道 x10000:\n");
    gv_dump("  in : ", GV_IN,  8);
    gv_dump("  hw : ", GV_HW,  8);
    gv_dump("  cpu: ", GV_CPU, 8);
    uart_puts("\n[对比] t=0 全 "); print_dec(COUT); uart_puts(" 通道 hw/cpu x10000:\n");
    gv_dump("  hw : ", GV_HW,  COUT);
    gv_dump("  cpu: ", GV_CPU, COUT);
    // --- 6) 全 T×COUT 逐值差异统计(允许 ~0.01 = x10000 约 100)---
    { int mism=0, maxd=0, worst_t=0, worst_c=0;
      for(int t=0;t<T;t++)for(int c=0;c<COUT;c++){
          int a=(int)(h2f(feat_get(GV_HW, T,t,c))*10000);
          int b=(int)(h2f(feat_get(GV_CPU,T,t,c))*10000);
          int d=a>b?a-b:b-a; if(d>maxd){maxd=d;worst_t=t;worst_c=c;} if(d>100) mism++;
      }
      uart_puts("\n[B结果] hw vs cpu (全 "); print_dec(T); uart_puts("x"); print_dec(COUT);
      uart_puts("): mismatch(>0.01)="); print_dec(mism);
      uart_puts(" maxdiff x10000="); print_dec(maxd);
      uart_puts(" @t="); print_dec(worst_t); uart_puts(" c="); print_dec(worst_c);
      uart_puts(mism==0?"  => 硬件 GELU 数值正确 ✅\n":"  => 硬件 GELU 与 CPU 不一致 ❌\n");
    }
    uart_puts("\n==== GELU_VERIFY done ====\n");
    sim_exit(0); for(;;){}
}
#elif defined(TS_GELU_DIAG)
// 硬件 GELU 定位版:跑 embed→L0(内部拆解),重点在 FFN1 手动拆【累加(未GELU)→GELU】,
//   分别 dump H_pre / H_post。-DCPU_GELU 走 CPU GELU(基准),不带走硬件 GELU(疑似)。
//   A/B 两 ELF 唯一差别 = -DCPU_GELU,逐层逐步对比找第一处不一致。跑 tb_soc(需真权重 merge)。
//   ids 从 0x81700000(ts_ids32.bin --load);T=16 单步,只跑 L0 就退(sim 快)。
static void gd_dump(const char*name, uint32_t base, int T, int t, int c0, int n){
    uart_puts("  "); uart_puts(name); uart_puts(" t"); print_dec(t); uart_puts(" c"); print_dec(c0);
    uart_puts("-: ");
    for(int c=c0;c<c0+n;c++){ int v=(int)(h2f(feat_get(base,T,t,c))*1000); print_dec(v); uart_puts(" "); }
    uart_puts("\n");
}
// 手动 FFN1 累加(照 mvm_f2w reduction 分块,gelu 恒 0)→ H_pre;不做 GELU。返回后 H 里是纯累加和。
static void ffn1_accum_only(uint32_t wt_addr,uint32_t in_addr,uint32_t out_addr,int T,int cin,int cout){
    int cin_pad=((cin+TOUT-1)/TOUT)*TOUT;
    uint32_t A_PART=0x81600000u;
    for(int co0=0;co0<cout;co0+=TOUT){
        int cb=cout-co0; if(cb>TOUT)cb=TOUT;
        uint32_t out_b=out_addr+(unsigned)(co0/TOUT)*T*PIX;
        for(int t=0;t<T;t++)for(int c=0;c<cb;c++) feat_put(out_b,T,t,c,f2h(0.0f));
        dcache_flush();
        for(int ci0=0;ci0<cin;ci0+=RED_MAX){
            int cbk=cin-ci0; if(cbk>RED_MAX)cbk=RED_MAX;
            uint32_t wt_b=wt_addr+((unsigned)(co0/TOUT)*cin_pad+ci0)*PIX;
            uint32_t in_b=in_addr+(unsigned)(ci0/TOUT)*T*PIX;
            mvm_f2w_tile(wt_b,in_b,A_PART,T,cbk,cb,0);
            dcache_invalidate();
            for(int t=0;t<T;t++)for(int c=0;c<cb;c++){
                float v=h2f(feat_get(out_b,T,t,c))+h2f(feat_get(A_PART,T,t,c));
                feat_put(out_b,T,t,c,f2h(v));
            }
            dcache_flush();
        }
    }
}
// L0 段偏移表(本诊断只用第0层)
static const uint32_t GD_L0[10] = { OFF_L0_LN1, OFF_L0_LN2, OFF_L0_WQ, OFF_L0_WK, OFF_L0_WV,
                                    OFF_L0_WO, OFF_L0_WO_B, OFF_L0_FF1, OFF_L0_FF2, OFF_L0_FF2_B };
enum { O_LN1,O_LN2,O_WQ,O_WK,O_WV,O_WO,O_WOB,O_FF1,O_FF2,O_FF2B };
int main(void){
    uart_puts("\n==== TS_GELU_DIAG: L0, FFN1 拆 累加/GELU ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    int T=16;
    static int ids[16];
    const int *pids=(const int*)0x81700000u;
    for(int i=0;i<T;i++) ids[i]=pids[i];
    const u16*wte=(const u16*)WB(OFF_WTE);
    const u16*wpe=(const u16*)WB(OFF_WPE);
#ifdef CPU_GELU
    uart_puts("[MODE] CPU_GELU (baseline)\n");
#else
    uart_puts("[MODE] HW_GELU (suspect)\n");
#endif
    embed(A_ACT0, wte, wpe, ids, T); dcache_flush();
    gd_dump("embed", A_ACT0, T, 0, 0, 4);
    const uint32_t*o=GD_L0;
    uint32_t ln1_gb=WB(o[O_LN1]),ln2_gb=WB(o[O_LN2]);
    uint32_t wq=WB(o[O_WQ]),wk=WB(o[O_WK]),wv=WB(o[O_WV]),wo=WB(o[O_WO]),wo_b=WB(o[O_WOB]);
    uint32_t ff1=WB(o[O_FF1]),ff2=WB(o[O_FF2]),ff2_b=WB(o[O_FF2B]);
    uint32_t in_base=A_ACT0;
    hw_layernorm(ln1_gb,in_base,B_LN,T); dcache_invalidate(); gd_dump("LN1",B_LN,T,0,0,4); dcache_flush();
    mvm_f2w(wq,B_LN,B_Q,T,D,D,0); dcache_invalidate(); gd_dump("Q",B_Q,T,0,0,4);
    mvm_f2w(wk,B_LN,B_K,T,D,D,0); dcache_invalidate();
    mvm_f2w(wv,B_LN,B_V,T,D,D,0); dcache_invalidate();
    attention(B_Q,B_K,B_V,B_OA,T); dcache_flush(); dcache_invalidate(); gd_dump("O_attn",B_OA,T,0,0,4);
    mvm_f2w(wo,B_OA,B_OP,T,D,D,0); dcache_invalidate();
    for(int t=0;t<T;t++)for(int c=0;c<D;c++){ float v=h2f(feat_get(B_OP,T,t,c))+h2f(((volatile u16*)wo_b)[c]); feat_put(B_OP,T,t,c,f2h(v)); }
    residual(B_X1,in_base,B_OP,T); dcache_flush(); gd_dump("X1",B_X1,T,0,0,4);
    hw_layernorm(ln2_gb,B_X1,B_LN,T); dcache_invalidate();
    for(int t=0;t<T;t++) feat_put(B_LN,T,t,D,f2h(1.0f)); dcache_flush(); gd_dump("LN2",B_LN,T,0,0,4);
    // ---- FFN1:先手动纯累加(未 GELU),dump H_pre;再对同一份数据做 GELU,dump H_post ----
    uart_puts("[FFN1 拆解]:\n");
    ffn1_accum_only(ff1,B_LN,B_H,T,D+1,FFN); dcache_invalidate();
    gd_dump("H_pre  t0", B_H, T, 0, 0, 8);
    gd_dump("H_pre  t0 g1", B_H, T, 0, 16, 8);   // 输出组1(co>=16),验分组偏移
    gd_dump("H_pre  t15", B_H, T, 15, 0, 4);
    dcache_flush();
    // 对 B_H 每个 TOUT 通道组做 GELU(hw 或 cpu)——照 mvm_f2w 里 gelu 分支的逻辑
    for(int co0=0;co0<FFN;co0+=TOUT){
        int cb=FFN-co0; if(cb>TOUT)cb=TOUT;
        uint32_t out_b=B_H+(unsigned)(co0/TOUT)*T*PIX;
#ifdef CPU_GELU
        cpu_gelu_inplace(out_b,T,cb); dcache_flush();
#else
        dcache_flush(); hw_gelu_inplace(out_b,T,cb); dcache_invalidate();
#endif
    }
    dcache_invalidate();
    gd_dump("H_post t0", B_H, T, 0, 0, 8);
    gd_dump("H_post t0 g1", B_H, T, 0, 16, 8);
    gd_dump("H_post t15", B_H, T, 15, 0, 4);
    dcache_flush();
    // ---- FFN2 + bias + 残差 → L0 out ----
    mvm_f2w(ff2,B_H,B_H2,T,FFN,D,0); dcache_invalidate();
    for(int t=0;t<T;t++)for(int c=0;c<D;c++){ float v=h2f(feat_get(B_H2,T,t,c))+h2f(((volatile u16*)ff2_b)[c]); feat_put(B_H2,T,t,c,f2h(v)); }
    gd_dump("FFN2 t0", B_H2, T, 0, 0, 4);
    residual(A_OUT,B_X1,B_H2,T); dcache_flush();
    gd_dump("L0out t0", A_OUT, T, 0, 0, 8);
    gd_dump("L0out t15", A_OUT, T, 15, 0, 4);
    uart_puts("==== TS_GELU_DIAG done ====\n");
    sim_exit(0); for(;;){}
}
#elif defined(MIN_TEST_HWBIAS)
// 硬件 BN 验证:X1(--load A_ACT0)→ LN2 → FFN1(硬件 bias,cin=256 单块,MVM+bias+GELU 融合)。
//   dump H[t0][c0-7]、[t0][g1 c16-19]、[t15]。host 算 GELU(LN2(X1)@ff1 + ff1_b) 逐字节对比。
//   同时验时序风险:若 trailing wt 响应误锁成 bias,H 会错(host 对不上)。
int main(void){
    uart_puts("\n==== MIN_TEST_HWBIAS: LN2->FFN1(硬件bias)====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;
    int T=16;
    #define H_LN 0x83400000u
    #define H_H  0x83480000u
    dcache_flush();
    hw_layernorm(WB(OFF_L0_LN2), A_ACT0, H_LN, T); dcache_invalidate();
    uart_puts("[probe] LN2 done, LN2 t0 c0-3: "); for(int c=0;c<4;c++) pr16(H_LN,T,0,c); uart_puts("\n");
    dcache_flush();
    // FFN1 硬件 bias:cin=D=256 单块,每 tile 传 bias 像素,gelu=1 + bias(head_cfg[25])
#ifndef HWBIAS_NTILE
#define HWBIAS_NTILE (FFN/TOUT)          // 默认全 64 tile;-DHWBIAS_NTILE=N 只跑前 N(快验多-tile)
#endif
    { int cin=D, cin_pad=D; uint32_t ff1=WB(OFF_L0_FF1), ff1b=WB(OFF_L0_FF1_B);
      for(int co0=0;co0<HWBIAS_NTILE*TOUT;co0+=TOUT){ int cb=FFN-co0; if(cb>TOUT)cb=TOUT;
        uint32_t wt_b=ff1+(unsigned)(co0/TOUT)*cin_pad*PIX, out_b=H_H+(unsigned)(co0/TOUT)*T*PIX;
        uint32_t bias_b=ff1b+(unsigned)(co0/TOUT)*PIX;
#ifdef HWBIAS_NOBIAS
        mvm_f2w_tile_b(wt_b, H_LN, out_b, T, cin, cb, 1, 0);        // 对照:关硬件bias(bias_base=0),验跨tile挂死是否为 bias 尾巴
#elif defined(HWBIAS_NOGELU)
        mvm_f2w_tile_b(wt_b, H_LN, out_b, T, cin, cb, 0, bias_b);   // gelu=0:纯 W·x+bias 隔离验位
#else
        mvm_f2w_tile_b(wt_b, H_LN, out_b, T, cin, cb, 1, bias_b);
#endif
#ifdef HWBIAS_1TILE
        uart_puts("[probe] tile0 done\n");
        dcache_invalidate();
        uart_puts("[FFN1hb] t0 c0-3: "); for(int c=0;c<4;c++) pr16(H_H,T,0,c); uart_puts("\n");
        uart_puts("[FFN1hb] t0 c8-11: "); for(int c=8;c<12;c++) pr16(H_H,T,0,c); uart_puts("\n");
        uart_puts("==== 1TILE done ====\n"); sim_exit(0); for(;;){}
#endif
      } }
    dcache_invalidate();
    uart_puts("[FFN1hb] t0 c0-3: "); for(int c=0;c<4;c++) pr16(H_H,T,0,c); uart_puts("\n");
    uart_puts("[FFN1hb] t0 c16-19: "); for(int c=16;c<20;c++) pr16(H_H,T,0,c); uart_puts("\n");
    uart_puts("[FFN1hb] t15 c0-3: "); for(int c=0;c<4;c++) pr16(H_H,T,15,c); uart_puts("\n");
    uart_puts("==== MIN_TEST_HWBIAS done ====\n");
    sim_exit(0); for(;;){}
}
#elif defined(MIN_TEST3)
// FFN 快测:X1(已 --load 到 A_ACT0)→ LN2→FFN1(GELU)→FFN2,跳过注意力(sim 快)。验 cin_pad 步长。
int main(void){
    uart_puts("\n==== MIN_TEST3: LN2->FFN1(GELU)->FFN2 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    int T=16;
    #define M_LN 0x83400000u
    #define M_H  0x83480000u
    #define M_H2 0x834A0000u
    dcache_flush();
    hw_layernorm(WB(OFF_L0_LN2), A_ACT0, M_LN, T);     // A_ACT0=X1
    dcache_invalidate();
    for(int t=0;t<T;t++) feat_put(M_LN,T,t,D, f2h(1.0f));
    dcache_flush();
    mvm_f2w(WB(OFF_L0_FF1), M_LN, M_H, T, D+1, FFN, 1);
    dcache_invalidate();
    uart_puts("[FFN1] t0 c0-3: "); for(int c=0;c<4;c++) pr16(M_H,T,0,c); uart_puts("\n");
    uart_puts("[FFN1] t0 c8-11: "); for(int c=8;c<12;c++) pr16(M_H,T,0,c); uart_puts("\n");  // 验输出组≥1
    mvm_f2w(WB(OFF_L0_FF2), M_H, M_H2, T, FFN, D, 0);
    dcache_invalidate();
    uart_puts("[FFN2] t0 c0-3: "); for(int c=0;c<4;c++) pr16(M_H2,T,0,c); uart_puts("\n");
    uart_puts("==== MIN_TEST3 done ====\n");
    sim_exit(0); for(;;){}
}
#elif defined(MIN_TEST2)
// 注意力单头验证:LN1→Q/K/V→头0 QK^T→softmax→AV,逐步打印对齐 host。
int main(void){
    uart_puts("\n==== MIN_TEST2: attention head0 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    int T=16;
    hw_layernorm(WB(OFF_L0_LN1), A_ACT0, A_TMP, T);
    uint32_t Q=A_ACT1, K=A_WSCR, V=0x80F00000u;
    mvm_f2w(WB(OFF_L0_WQ), A_TMP, Q, T, D, D, 0);
    mvm_f2w(WB(OFF_L0_WK), A_TMP, K, T, D, D, 0);
    mvm_f2w(WB(OFF_L0_WV), A_TMP, V, T, D, D, 0);
    uart_puts("[q0] t0 d0-3: "); for(int d=0;d<4;d++) pr16(Q,T,0,d); uart_puts("\n");
    uart_puts("[k0] t0 d0-3: "); for(int d=0;d<4;d++) pr16(K,T,0,d); uart_puts("\n");
    // 头0 QK^T:提 Q_head、排 K weight
    int c0=0;
    for(int t=0;t<T;t++)for(int d=0;d<HD;d++) feat_put(A_TMP4,T,t,d, feat_get(Q,T,t,c0+d));
    for(int t=0;t<T;t++)for(int d=0;d<HD;d++) wt_put_f2w(A_TMP3,HD,d,t, feat_get(K,T,t,c0+d));
    dcache_flush();   // CPU 写的 Q_head/K-weight 落到 DRAM,加速器才读得到
    uart_puts("[qh] t0 d0-3: "); for(int d=0;d<4;d++) pr16(A_TMP4,T,0,d); uart_puts("\n");  // Q_head 提取检查
    mvm_f2w(A_TMP3, A_TMP4, A_TMP2, T, HD, T, 0);
    dcache_invalidate();  // 读加速器写的 att 前丢弃陈旧行
    uart_puts("[qkt] t0 c0-3: "); for(int c=0;c<4;c++) pr16(A_TMP2,T,0,c); uart_puts("\n");
    hw_softmax(A_TMP2, A_SMAX, T);          // 分离缓冲(不 in-place)
    dcache_invalidate();
    uart_puts("[sm] t0 c0-3: "); for(int c=0;c<4;c++) pr16(A_SMAX,T,0,c); uart_puts("\n");
    // TRP weight:lane=reduction(key t), pixel 行=output(hd d) ⇒ (cin=HD, ci=d, co=t)。勿写 (T,t,d)=转置。
    for(int t=0;t<T;t++)for(int d=0;d<HD;d++) wt_put_f2w(A_TMP3,HD,d,t, feat_get(V,T,t,c0+d));
    dcache_flush();   // CPU 写的 V-weight 落到 DRAM
    mvm_trp(A_TMP3, A_SMAX, A_TMP4, T, T, HD);
    dcache_invalidate();  // 读 AV 输出前丢弃陈旧行
    uart_puts("[av-B  TRP排] t0 d0-3: "); for(int d=0;d<4;d++) pr16(A_TMP4,T,0,d); uart_puts("\n");
    // AV_F2W 直读对拍:不排 V-weight,直接 mvm_f2w 传 feature-V 头0切片(c0=0 → V 基址)。
    //   预期 [av-D] 与 [av-B] 逐字节相同 → feature 直读成立(纯软件砍 46ms)。
    {
        uint32_t v_head = V + (unsigned)(c0/TOUT)*T*PIX;
        mvm_f2w(v_head, A_SMAX, A_TMP2, T, /*cin=*/T, /*cout=*/HD, 0);
        dcache_invalidate();
        uart_puts("[av-D 直读] t0 d0-3: "); for(int d=0;d<4;d++) pr16(A_TMP2,T,0,d); uart_puts("\n");
        // 全量比对(T×HD)
        int mism=0; for(int t=0;t<T;t++)for(int d=0;d<HD;d++){
            int b=(int)(h2f(feat_get(A_TMP4,T,t,d))*1000);
            int dd=(int)(h2f(feat_get(A_TMP2,T,t,d))*1000);
            int df=b-dd; if(df<0)df=-df; if(df>2) mism++;
        }
        uart_puts("[av 对拍] mism(>2/1000)="); print_dec(mism);
        uart_puts(mism==0?"  ★AV_F2W 直读位精确 PASS\n":"  FAIL\n");
    }
    uart_puts("==== MIN_TEST2 done ====\n");
    sim_exit(0); for(;;){}
}
#elif defined(MIN_TEST)
// 最小验证:LN1 → wq 一步,打印输出对齐 host(几秒,快速抓布局/CSR bug)。
int main(void){
    uart_puts("\n==== MIN_TEST: LN1 -> wq ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    int T=16;
    // 先回显输入 A_ACT0(确认输入喂对了,隔离 LN bug)
    uart_puts("[in]  t0 c0-3 x10000: ");
    for(int c=0;c<4;c++) pr16(A_ACT0,T,0,c);
    uart_puts("\n");
    // LN1(A_ACT0 输入 → A_TMP)
    hw_layernorm(WT_BLOB_BASE+OFF_L0_LN1, A_ACT0, A_TMP, T);
    uart_puts("[ln1] t0 c0-3 x10000: ");
    for(int c=0;c<4;c++) pr16(A_TMP,T,0,c);
    uart_puts("\n");
    // wq(A_TMP → A_ACT1)
    mvm_f2w(WT_BLOB_BASE+OFF_L0_WQ, A_TMP, A_ACT1, T, D, D, 0);
    uart_puts("[wq]  t0 c0-3 x10000: ");
    for(int c=0;c<4;c++) pr16(A_ACT1,T,0,c);
    uart_puts("\n==== MIN_TEST done ====\n");
    sim_exit(0); for(;;){}
}
#else
// ===================== 全网推理:embed → 8 层 → LN_f → lm_head → argmax → 逐 token =====================
// 每层的段偏移表(从 ts_layout.h 的 OFF_ 宏组装)。
static const uint32_t LAYER_OFF[NL][10] = {
#define LO(l) { OFF_L##l##_LN1, OFF_L##l##_LN2, OFF_L##l##_WQ, OFF_L##l##_WK, OFF_L##l##_WV, \
                OFF_L##l##_WO, OFF_L##l##_WO_B, OFF_L##l##_FF1, OFF_L##l##_FF2, OFF_L##l##_FF2_B }
    LO(0), LO(1), LO(2), LO(3), LO(4), LO(5), LO(6), LO(7)
#undef LO
};
enum { O_LN1,O_LN2,O_WQ,O_WK,O_WV,O_WO,O_WOB,O_FF1,O_FF2,O_FF2B };

// lm_head + argmax(硬件 MVM 版):logits = xf[last_t] · wte^T(50257×256 矩阵乘搬进加速器)。
//   wte.hw = wte^T 的 F2W 流序 @ WB(OFF_WTE_HW),reduction=D,输出=V=50257。
//   加速器算出全部 5 万 logits(feature 布局),CPU 只做 argmax(比大小,不慢)。
//   只算最后一个 token:把 xf[last_t] 拷成 T=1 的单行 feature 输入 → MVM cout=V。
//   注:CPU 版留在下方(#if LMHEAD_CPU),对拍用。
#define LM_IN   0x81680000u   // lm_head 单行输入(T=1,D 维,feature 布局)
#define LM_OUT  0x816C0000u   // lm_head 输出 logits(T=1,V=50257,feature 布局:(V/8)*1*16≈100KB)
static int lm_head_argmax(uint32_t xf_base,int T,int last_t){
#if LMHEAD_CPU
    const u16*wte=(const u16*)WB(OFF_WTE);
    static float xv[D];
    for(int c=0;c<D;c++) xv[c]=h2f(feat_get(xf_base,T,last_t,c));
    int best=0; float bestv=-1e30f;
    for(int v=0;v<VOCAB;v++){
        const u16*wr=wte+(unsigned)v*D;
        float s=0; for(int c=0;c<D;c++) s+=xv[c]*h2f(wr[c]);
        if(s>bestv){ bestv=s; best=v; }
    }
    return best;
#else
    // 1) 把 xf[last_t][:] 拷成单行(T'=1)feature 输入(CPU 写 → flush 给加速器读)
    PROF_T0;
#ifdef LMH_SPLIT
    unsigned _lm0=({unsigned c;__asm__ volatile("csrr %0,0xC00":"=r"(c));c;});
#endif
    for(int c=0;c<D;c++) feat_put(LM_IN, 1, 0, c, feat_get(xf_base,T,last_t,c));
    dcache_flush();
    // 2) 硬件 MVM:[1×D]×[D×V] = logits[1][V](cout=V,reduction=D=256≤缓存)
    // mvm_f2w_headed:引擎多头循环一次展开 ≤255 个 tile,CPU 只发 13 次配置;逐 tile 由 CPU 发
    //   要 3142 次(每次 13 CSR+轮询)≈ lmv 110ms。
    //   -DLMHEAD_SINGLETILE 走逐-tile 路径(对拍/排障用)。
    // -DVOCAB_PRUNE:cout=VOCAB_K(裁后词表,权重 2.3MB),否则 cout=VOCAB(全 50257,26MB)。
#ifdef VOCAB_PRUNE
    #define LM_COUT VOCAB_K
#else
    #define LM_COUT VOCAB
#endif
#ifdef LMHEAD_SINGLETILE
    mvm_f2w(WB(OFF_WTE_HW), LM_IN, LM_OUT, /*T=*/1, /*cin=*/D, /*cout=*/LM_COUT, /*gelu=*/0);
#else
    mvm_f2w_headed(WB(OFF_WTE_HW), LM_IN, LM_OUT, /*T=*/1, /*cin=*/D, /*cout=*/LM_COUT);
#endif
    dcache_invalidate();
    PROF_ADD(8);   // LMH_MVM
#ifdef LMH_SPLIT
    { unsigned _lm1=({unsigned c;__asm__ volatile("csrr %0,0xC00":"=r"(c));c;}); g_lmh[0]+=_lm1-_lm0; _lm0=_lm1; }
#endif
#ifdef LMH_DBG
    { uart_puts("<lmh.mvm>"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
#endif
    // 3) CPU argmax over LM_COUT 个 logits(feature 布局:logits[v] 在 (v/8)*1*16+(v%8)*2)
    int best=0; float bestv=-1e30f;
#ifdef LMH_SKIPARG
    // 诊断:跳过 argmax 扫描,直接返回固定 id → 若这样能到 <p.done>,证明 fault 在 argmax 扫描里。
    (void)bestv; best=100;
#else
#ifdef LMH_ARGSTRIDE
    // 诊断:每 4096 个 logit 打一个点,定位 argmax 具体在哪个 v 处 fault(读 LM_OUT 越界?)。
    for(int v=0;v<LM_COUT;v++){
        if((v & 0xFFF)==0){ uart_putc('.'); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
        float s=h2f(feat_get(LM_OUT,1,0,v));
        if(s>bestv){ bestv=s; best=v; }
    }
#else
    for(int v=0;v<LM_COUT;v++){
        float s=h2f(feat_get(LM_OUT,1,0,v));
        if(s>bestv){ bestv=s; best=v; }
    }
#endif
#endif
    PROF_ADD(9);   // LMH_ARGMAX(裁词表:扫 VOCAB_K;全词表:扫 50257)
#ifdef LMH_SPLIT
    { unsigned _lm2=({unsigned c;__asm__ volatile("csrr %0,0xC00":"=r"(c));c;}); g_lmh[1]+=_lm2-_lm0; }
#endif
#ifdef LMH_DBG
    // 用 hex 打(纯移位掩码,不触发 div/rem)——排除 print_dec 的 rem 是崩因。
    { uart_puts("<lmh.arg=0x");
      for(int i=28;i>=0;i-=4){int d=(best>>i)&0xf; uart_putc(d<10?('0'+d):('a'+d-10));}
      uart_puts(">"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
#endif
#ifdef VOCAB_PRUNE
    // 紧凑下标 best∈[0,VOCAB_K) → 真 token id(kept_ids 段,int32)。
    best = ((const int*)WB(OFF_KEPT_IDS))[best];
#endif
    return best;
#endif
}

#ifdef WQ_PROBE
// WQ 测试点版:精确定位 chat 卡在 WQ 的哪个 tile。内嵌 ids(不走 UART 收包,排除那条路径),
//   跑 embed→LN1→WQ,WQ 内 32 个 tile 每个都打测试点。卡住时最后一个 [tile...] 就是现场。
//   编译:-DTOUT=16 -DWQ_PROBE(探针分支只看 WQ_PROBE,与 TS_CHAT 无关)。
//   跑法同 chat:send_image --prog 直接 --go。
int main(void){
    uart_puts("\n==== WQ 测试点:定位 chat 卡在 WQ 哪个 tile ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    const u16*wte=(const u16*)WB(OFF_WTE);
    const u16*wpe=(const u16*)WB(OFF_WPE);
    static int ids[16];
    // 用和 chat "can you hear me?" pad 后一样的 ids(5 真 token + pad 到 16),复现同场景。
    int real[5]={5171,345,3285,502,30};
    for(int i=0;i<5;i++) ids[i]=real[i];
    for(int i=5;i<16;i++) ids[i]=real[4];   // pad
    int T=16;
    uart_puts("[1] embed...\n");
    embed(A_ACT0, wte, wpe, ids, T); dcache_flush();
    uart_puts("[2] LN1(第0层)...\n");
    const uint32_t*o=LAYER_OFF[0];
    int rc1=hw_layernorm(WB(o[O_LN1]), A_ACT0, 0x81300000u, T);
    uart_puts("    LN1 rc="); print_dec(rc1); uart_puts(rc1?" (超时!)\n":" (done)\n");
    uart_puts("[3] WQ(第一个 MVM,cin=256>RED_MAX=192 走 reduction 分块,共 32 tile):\n");
    int rc2=mvm_f2w(WB(o[O_WQ]), 0x81300000u, 0x81340000u, T, D, D, 0);
    uart_puts("    WQ 整体 rc="); print_dec(rc2); uart_puts(rc2?" (有 tile 超时!)\n":" (全 done)\n");
    uart_puts("==== WQ 测试点结束 ====\n");
    return_to_loader();
    for(;;){}
}
#elif defined(TS_DIAG)
// 诊断版:定位 T=17(自回归第2步)的跑偏。板上实时跑(比仿真快几百倍)。
//   跑第0步(T=16,已知对,tok0=711),再跑第1步(T=17),逐层 dump 最后一个 token(t=16)的
//   c0-3(×1000)。host 参考已算好,逐层对比→第一处对不上的层就是 bug 所在。
static void diag_dump(const char*name, uint32_t base, int T){
    uart_puts("  "); uart_puts(name); uart_puts(" t"); print_dec(T-1); uart_puts(" c0-3: ");
    for(int c=0;c<4;c++){ int v=(int)(h2f(feat_get(base,T,T-1,c))*1000); print_dec(v); uart_puts(" "); }
    uart_puts("\n");
}
int main(void){
    uart_puts("\n==== TS_DIAG: 定位 T=17 逐层 ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    static int ids[64];
    int T0=16;
    const int *pids=(const int*)0x81700000u;
    for(int i=0;i<T0;i++) ids[i]=pids[i];
    // tok0 已知=711(上板实测,与 host 一致),直接填入,跳过慢的 step0 lm_head。
    //   这样 step0 整个不跑,直接进 step1(T=17)逐层 dump,几十秒出全部结果。
    ids[T0]=711;
    const u16*wte=(const u16*)WB(OFF_WTE);
    const u16*wpe=(const u16*)WB(OFF_WPE);
    uart_puts("[info] tok0=711(已知),直接 step1 T=17 逐层 dump\n");
    // ---- 第1步:T=17,逐层 dump(最后一个 token t=16 的 c0-3 ×1000)----
    int T=17;
    embed(A_ACT0, wte, wpe, ids, T); dcache_flush();
    diag_dump("embed", A_ACT0, T);
#ifdef TS_DIAG2
    // 深挖 L0 内部:拆开第0层每个算子 dump(对 host L0-internal 参考),定位是哪个算子在 T=17 错。
    //   完全复刻 ts_block 的 L0 流程,只是每步后 dump t=16 c0-3。
    uart_puts("[L0 内部拆解 T=17]:\n");
    {
        const uint32_t*o=LAYER_OFF[0];
        uint32_t ln1_gb=WB(o[O_LN1]),ln2_gb=WB(o[O_LN2]);
        uint32_t wq=WB(o[O_WQ]),wk=WB(o[O_WK]),wv=WB(o[O_WV]),wo=WB(o[O_WO]),wo_b=WB(o[O_WOB]);
        uint32_t ff1=WB(o[O_FF1]),ff2=WB(o[O_FF2]),ff2_b=WB(o[O_FF2B]);
        uint32_t in_base=A_ACT0;
        uart_puts("  [probe] 调 LN1...\n");
        int lnrc=hw_layernorm(ln1_gb,in_base,B_LN,T);
        uart_puts("  [probe] LN1 返回 rc="); print_dec(lnrc); uart_puts(lnrc?" (超时!)\n":" (done)\n");
        dcache_invalidate(); diag_dump("LN1",B_LN,T); dcache_flush();
        mvm_f2w(wq,B_LN,B_Q,T,D,D,0); dcache_invalidate(); diag_dump("Q",B_Q,T);
        mvm_f2w(wk,B_LN,B_K,T,D,D,0); dcache_invalidate(); diag_dump("K",B_K,T);
        mvm_f2w(wv,B_LN,B_V,T,D,D,0); dcache_invalidate(); diag_dump("V",B_V,T);
        attention(B_Q,B_K,B_V,B_OA,T); dcache_flush(); dcache_invalidate(); diag_dump("O_attn",B_OA,T);
        mvm_f2w(wo,B_OA,B_OP,T,D,D,0); dcache_invalidate();
        for(int t=0;t<T;t++)for(int c=0;c<D;c++){ float v=h2f(feat_get(B_OP,T,t,c))+h2f(((volatile u16*)wo_b)[c]); feat_put(B_OP,T,t,c,f2h(v)); }
        diag_dump("O_proj",B_OP,T);
        residual(B_X1,in_base,B_OP,T); dcache_flush(); diag_dump("X1",B_X1,T);
        hw_layernorm(ln2_gb,B_X1,B_LN,T); dcache_invalidate();
        for(int t=0;t<T;t++) feat_put(B_LN,T,t,D,f2h(1.0f)); dcache_flush(); diag_dump("LN2",B_LN,T);
        mvm_f2w(ff1,B_LN,B_H,T,D+1,FFN,1); dcache_invalidate(); diag_dump("FFN1",B_H,T); dcache_flush();
        mvm_f2w(ff2,B_H,B_H2,T,FFN,D,0); dcache_invalidate();
        for(int t=0;t<T;t++)for(int c=0;c<D;c++){ float v=h2f(feat_get(B_H2,T,t,c))+h2f(((volatile u16*)ff2_b)[c]); feat_put(B_H2,T,t,c,f2h(v)); }
        diag_dump("FFN2",B_H2,T);
        residual(A_OUT,B_X1,B_H2,T); dcache_flush(); diag_dump("L0 out",A_OUT,T);
    }
    uart_puts("==== TS_DIAG2 done ====\n");
    return_to_loader();
#endif
#ifdef TS_DIAG3
    // 深挖 attention 头0:拆 QK^T / softmax / AV 三步(对 host 头0 参考),定位哪步在 T=17 错。
    //   复刻 attention() 头0(hh=0,c0=0)的流程,每步后 dump。
    uart_puts("[attention 头0 拆解 T=17]:\n");
    {
        const uint32_t*o=LAYER_OFF[0];
        hw_layernorm(WB(o[O_LN1]),A_ACT0,B_LN,T); dcache_flush();
        mvm_f2w(WB(o[O_WQ]),B_LN,B_Q,T,D,D,0);
        mvm_f2w(WB(o[O_WK]),B_LN,B_K,T,D,D,0);
        mvm_f2w(WB(o[O_WV]),B_LN,B_V,T,D,D,0);
        dcache_invalidate();
        // 头0:c0=0
        // Q_head → A_TMP4(reduction=HD)
        for(int t=0;t<T;t++)for(int d=0;d<HD;d++) feat_put(A_TMP4,T,t,d, feat_get(B_Q,T,t,d));
        // K_head → F2W weight [HD×T]
        for(int t=0;t<T;t++)for(int d=0;d<HD;d++) wt_put_f2w(A_TMP3,HD,d,t, feat_get(B_K,T,t,d));
        dcache_flush();
        mvm_f2w(A_TMP3,A_TMP4,A_TMP2,T,HD,T,0);   // QK^T → A_TMP2[T,T]
        dcache_invalidate();
        // dump QK^T 最后一行(t=16)所有 17 列(×100)
        uart_puts("  QKT t16 all17 x100: ");
        for(int j=0;j<T;j++){ int v=(int)(h2f(feat_get(A_TMP2,T,T-1,j))*100); print_dec(v); uart_puts(" "); }
        uart_puts("\n");
        hw_softmax(A_TMP2,A_SMAX,T); dcache_invalidate();
        uart_puts("  SM  t16 all17 x1000: ");
        for(int j=0;j<T;j++){ int v=(int)(h2f(feat_get(A_SMAX,T,T-1,j))*1000); print_dec(v); uart_puts(" "); }
        uart_puts("\n");
        // AV:V-weight
        for(int t=0;t<T;t++)for(int d=0;d<HD;d++) wt_put_f2w(A_TMP3,T,d,t, feat_get(B_V,T,t,d));  // 组步长=T
        dcache_flush();
        mvm_trp(A_TMP3,A_SMAX,A_TMP4,T,T,HD); dcache_invalidate();
        uart_puts("  AV  t16 c0-3 x1000: ");
        for(int c=0;c<4;c++){ int v=(int)(h2f(feat_get(A_TMP4,T,T-1,c))*1000); print_dec(v); uart_puts(" "); }
        uart_puts("\n");
    }
    uart_puts("==== TS_DIAG3 done ====\n");
    return_to_loader();
#endif
    uart_puts("[step1 T=17] 逐层 dump(对 host):\n");
    {
        uint32_t cur=A_ACT0, nxt=A_OUT;
        for(int l=0;l<NL;l++){ const uint32_t*o=LAYER_OFF[l];
            ts_block(cur,nxt, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),WB(o[O_WV]),
                     WB(o[O_WO]),WB(o[O_WOB]),WB(o[O_FF1]),0,WB(o[O_FF2]),WB(o[O_FF2B]),T);
            uint32_t t=cur;cur=nxt;nxt=(t==A_ACT0)?A_OUT:A_ACT0;
            dcache_invalidate();
            char nm[8]={'L','0'+l,' ','o','u','t',0,0}; diag_dump(nm, cur, T);
        }
        hw_layernorm(WB(OFF_LNF),cur,A_ACT1,T); dcache_invalidate();
        diag_dump("xf(LNf)", A_ACT1, T);
        // 不跑 lm_head(慢);逐层 dump 已够定位。argmax 不影响诊断。
    }
    uart_puts("==== TS_DIAG done ====\n");
    return_to_loader();   // 跳回 bootloader(权重留 DRAM,换程序不用重传)
}
#elif defined(TS_CHAT)
// 交互聊天版:板上常驻,从 UART 收 prompt token ids,生成并流式回吐英文,循环。
//   协议带同步字节 0xA5(防字节错位死锁):板打 "<<READY>>\n" → host 发
//     [0xA5][0x5A][u16 n_prompt][u16 n_gen][int32 ids×n_prompt] → 板扫到 0xA5 0x5A 才开读头,
//     任何残留/错位字节被跳过 → 收不齐也能下一轮自动重新对齐(不会永久死锁)。
//   → 板逐 token 生成、每词即时 uart 打印 → 板打 "<<DONE>>\n" → 回到 READY。
//   权重一次性驻留 DRAM(host 首次 --load 后不再传);程序常驻不 return_to_loader。
#ifdef TS_AUTO
// -DTS_AUTO=<n>:部署清单用的一轮(models/deploy/tinystories.json,不要上位机发包)。
//   开机后第一轮的 prompt 包不从串口收,而是从下面这张内置包里取 —— 字节和 formal/board/ts_run.py 发的一样
//   (同步头 0xA5 0x5A、u16 np、u16 ng、int32 ids,小端),所以下面的收包 / 保护栏 / 生成流程一行不改。
//   prompt = "Once upon a time, there was a little cat named Tom."(13 个 token),生成 n 个。
//   这一轮结束时多打 [TTFT_RAW cycles=N](<<GEN>> 到第一个生成 token 算完,片上 cycle CSR 原始值;
//   fpga/board/runcap.ps1 认这一行)和 [TS_DECODE cycles=N tokens=M](其余 M 个 token 的 decode),然后照常进聊天循环。
#ifndef KV_CACHE
#error "-DTS_AUTO 要和 -DKV_CACHE 一起用(cycle 打点在 KV cache 那条路上)"
#endif
#define TS_ID4(x) (unsigned char)((x) & 0xff), (unsigned char)(((x) >> 8) & 0xff), 0, 0
static const unsigned char ts_auto_pkt[] = {
    0xA5, 0x5A, 13, 0, (unsigned char)((TS_AUTO) & 0xff), (unsigned char)(((TS_AUTO) >> 8) & 0xff),
    TS_ID4(7454), TS_ID4(2402), TS_ID4(257), TS_ID4(640), TS_ID4(11), TS_ID4(612), TS_ID4(373),
    TS_ID4(257), TS_ID4(1310), TS_ID4(3797), TS_ID4(3706), TS_ID4(4186), TS_ID4(13)
};
static unsigned ts_auto_pos;     // 内置包已经吐出去几个字节;吐完以后才读真串口
static unsigned ts_auto_round;   // 第几轮(0 = 内置那一轮,只有它打 cycle 行)
static inline unsigned ts_rdcyc(void){ unsigned c; __asm__ volatile("csrr %0,0xC00":"=r"(c)::"memory"); return c; }
static int uart_getc_block(void){
    if(ts_auto_pos < sizeof(ts_auto_pkt)) return ts_auto_pkt[ts_auto_pos++];
    int c; while((c=uart_getc_nb())<0){} return c;
}
#else
static int uart_getc_block(void){ int c; while((c=uart_getc_nb())<0){} return c; }
#endif
static unsigned rd_u16(void){ unsigned a=uart_getc_block(),b=uart_getc_block(); return a|(b<<8); }
static int rd_i32(void){ unsigned v=0; for(int i=0;i<4;i++) v|=((unsigned)uart_getc_block())<<(i*8); return (int)v; }
// 扫到同步头 0xA5 0x5A(丢弃之前所有字节),对齐后返回。
static void wait_sync(void){
    for(;;){
        if(uart_getc_block()!=0xA5) continue;
        if(uart_getc_block()==0x5A) return;   // 0xA5 后必须紧跟 0x5A,否则继续找 0xA5
    }
}

int main(void){
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    const u16*wte=(const u16*)WB(OFF_WTE);
    const u16*wpe=(const u16*)WB(OFF_WPE);
    static int ids[600];
    uart_puts("\n==== TinyStories-8M 交互聊天(板上常驻)====\n");
#ifndef NO_WARMUP
    // 冷启动预热(防 rd1 信用泄漏):matrix 引擎冷复位后,第一次 LN→MVM 若 LN 末 burst
    //   未把 rd1 响应 beat 全排空,mcif_rd_2r 的 port1 信用计数器(只 rst_n 复位、start 不复位)
    //   永久 <32 → 后续 MVM 权重 DMA 拿不到授权 → 永不 done(generic 每 token 前跑满 8 层
    //   已暖机故不受影响,chat 冷启动第一次就会中)。这里跑一次废弃的完整第0层,让共享 DMA/信用通路
    //   走完一整轮。暖机自身也是"冷启动首次 LN→MVM",不打散就会卡在自己身上——故每个硬件
    //   算子后打一句(uart_puts 的发送延迟起"时序垫片"作用,同追踪版,让信用排空干净)。
    uart_puts("<<WARMUP...>>\n");
    {
        static int wids[16];
        for(int i=0;i<16;i++) wids[i]=i+1;   // 任意合法 id(避开 0,防边界)
        embed(A_ACT0, wte, wpe, wids, 16); dcache_flush();
        uart_puts(" ln1");
        int wr = hw_layernorm(WB(OFF_L0_LN1), A_ACT0, 0x81300000u, 16);
        uart_puts(wr?" TO!":" ok");
        // 暖机第二段:逐算子 + 算子间忙等垫时(不跑整层 ts_block)。
        //   " ok" 两三个 uart 字节的垫片处在竞态边缘,同一 bin 时通时卡
        //   (卡点=ts_block 内 LN1→WQ 零间隙转换,rd1 信用泄漏);追踪版(-DCHAT_TRACE
        //   每算子打标记)不卡——垫片即解药。这里无条件垫 ~20ms 忙等,让 LN 末 burst 的 rd1
        //   响应 beat 彻底排空后才启动首个 MVM,把泄漏窗口关死。QKV 三个 MVM 跑完,共享 DMA/
        //   信用通路已走满一整轮,后续真推理的紧凑
        //   LN→MVM 就安全。带 rc 打点:'.'=done,'!'=轮询超时(引擎僵死时可见)。
        const uint32_t*o=LAYER_OFF[0];
        for(volatile int i=0;i<200000;i++);
        uart_puts(" q"); wr=mvm_f2w(WB(o[O_WQ]),0x81300000u,0x81340000u,16,D,D,0); uart_putc(wr?'!':'.');
        for(volatile int i=0;i<200000;i++);
        uart_puts(" k"); wr=mvm_f2w(WB(o[O_WK]),0x81300000u,0x81340000u,16,D,D,0); uart_putc(wr?'!':'.');
        for(volatile int i=0;i<200000;i++);
        uart_puts(" v"); wr=mvm_f2w(WB(o[O_WV]),0x81300000u,0x81340000u,16,D,D,0); uart_putc(wr?'!':'.');
        dcache_invalidate();
        // 暖机第三段:完整第0层 ts_block(attention/softmax/TRP/WO/FF 路径也要暖!)。
        //   只暖 LN→QKV 就进真推理时,冷 attention 路径第一次跑就错乱(prune3 实测:
        //   <<GEN>> 后确定性 TRAP,trap handler 也被砸,截断点可复现=内存被污染)。
        //   此时 LN→MVM 已被上面垫片段暖过,ts_block 内的紧凑 LN1→WQ 没有泄漏窗口。
        for(volatile int i=0;i<200000;i++);
        uart_puts(" blk");
        ts_block(A_ACT0, A_OUT, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),WB(o[O_WV]),
                 WB(o[O_WO]),WB(o[O_WOB]),WB(o[O_FF1]),0,WB(o[O_FF2]),WB(o[O_FF2B]),16);
        dcache_invalidate();
        uart_puts(" ok\n<<WARMUP done>>\n");
    }
#endif
#ifdef SIM_IDS
    // 仿真复现路径:跳过 UART 收包,内嵌固定 ids,直接进【冷启动首次 LN→WQ】。
    //   目的是在本地 tb_soc(Verilator)复现/排除板上 Tout16 冷启动 chat 卡死,
    //   全程不上 FPGA。ids 用合法小值(避 0 边界),权重内容对不对不影响是否死锁。
    //   与板上 clean 版一致:配 -DNO_WARMUP 时,这就是引擎冷复位后的第一次 LN→MVM。
    //   -DSIM_STEPS=n 控制生成几步(默认 1);-DSIM_ONE_BLOCK 只跑第0层就退(sim 最快)。
    {
        static int sids[16];
        for(int i=0;i<16;i++) sids[i]=i+1;   // 合法 id(避开 0)
        int np=16;
#ifndef SIM_STEPS
#define SIM_STEPS 1
#endif
        uart_puts("<<SIM_IDS GEN>>\n");
        for(int step=0; step<SIM_STEPS; step++){
            int L=np+step;
            int T=(L<16)?16:L;
            for(int i=L;i<T;i++) sids[i]=sids[L-1];
            embed(A_ACT0, wte, wpe, sids, T); dcache_flush();
            uart_puts("<<E>>\n");
#ifdef SIM_JUST_LN_WQ
            // 板上 clean 版的卡死点:冷启动【第一次 LN1 → WQ(第一个 mvm_f2w)】。
            //   只跑这两步就退,把复现窗口压到最小,排除后续注意力/FFN 的 CPU soft-float 慢。
            {
                const uint32_t*o=LAYER_OFF[0];
                int rln = hw_layernorm(WB(o[O_LN1]), A_ACT0, 0x81300000u, T);
                uart_puts("<<LN1 rc="); print_dec(rln); uart_puts(">>\n"); dcache_invalidate();
                // WQ:cin=256 > RED_MAX(192,Tout16) → 走 reduction 分块路径(最小程序没走的那条!)
                int rwq = mvm_f2w(WB(o[O_WQ]), 0x81300000u, 0x81340000u, T, D, D, 0);
                uart_puts("<<WQ rc="); print_dec(rwq); uart_puts(">>\n");
                uart_puts(rwq? "<<WQ TIMEOUT/HANG>>\n" : "<<WQ done>>\n");
            }
            break;
#elif defined(SIM_ONE_BLOCK)
            // 只跑第0层 ts_block:LN1→WQ(冷启动首次 LN→MVM 就在这里)。
            const uint32_t*o=LAYER_OFF[0];
            ts_block(A_ACT0, A_OUT, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),WB(o[O_WV]),
                     WB(o[O_WO]),WB(o[O_WOB]),WB(o[O_FF1]),0,WB(o[O_FF2]),WB(o[O_FF2B]),T);
            uart_puts("<<L0 done>>\n");
            break;
#else
            uint32_t cur=A_ACT0, nxt=A_OUT;
            for(int l=0;l<NL;l++){ const uint32_t*o=LAYER_OFF[l];
                ts_block(cur,nxt, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),WB(o[O_WV]),
                         WB(o[O_WO]),WB(o[O_WOB]),WB(o[O_FF1]),0,WB(o[O_FF2]),WB(o[O_FF2B]),T);
                uint32_t t=cur;cur=nxt;nxt=(t==A_ACT0)?A_OUT:A_ACT0;
                uart_putc('.');
            }
            uart_puts("\n<<LNf>>\n");
            hw_layernorm(WB(OFF_LNF),cur,A_ACT1,T); dcache_invalidate();
            int nid=lm_head_argmax(A_ACT1,T,L-1);
            sids[L]=nid;
            uart_puts("<<M "); print_dec(nid); uart_puts(">>\n");
#endif
        }
        uart_puts("<<SIM_IDS DONE>>\n");
        sim_exit(0); for(;;){}
    }
#endif
    for(;;){
#ifdef TS_AUTO
        unsigned ta_gen=0, ta_first=0, ta_ntok=0;   // 内置那一轮的 cycle 打点(见文件里 TS_AUTO 那段说明)
#endif
        // 每轮开读前先排空 RX 残留(上一轮溢出/host 重发的旧字节),从干净状态等新包。
        while(uart_getc_nb()>=0){}
        uart_puts("<<READY>>\n");
#ifdef CHAT_PROBE
        // 字节级探针:先攒齐 8 字节再打印(边收边打会因 TX 阻塞让 RX FIFO 溢出,探针自己制造丢字节)
        { int raw[8];
          for(int k=0;k<8;k++) raw[k]=uart_getc_block();
          uart_puts("<<RAW:");
          for(int k=0;k<8;k++){ print_dec(raw[k]); uart_puts(" "); }
          uart_puts(">>\n<<RAWDONE>>\n");
          continue; }  // 探针模式只 dump 原始字节,不往下跑
#endif
        wait_sync();                   // 先对齐同步头(防错位死锁)
        unsigned np=rd_u16();          // prompt token 数
        unsigned ng=rd_u16();          // 要生成的 token 数
        // 退出码 np=0xFFFF:无损回 bootloader(权重留 DRAM,换程序不用重传 65MB)。
        if(np==0xFFFF){ uart_puts("<<BYE 回 LDR,权重保留>>\n"); return_to_loader(); }
        if(np==0){ uart_puts("<<ERR np>>\n"); continue; }
        // prompt 长度上限保护(B方案):prefill 用全序列方阵 attention(T=np),
        //   T 大时某派发超权重缓存/几何边界会挂(实测 np=100 假 token 挂)。真实 prompt 远小于
        //   NP_MAX;超长 prompt 自动【只保留最后 NP_MAX 个 token】(尾部对续写最相关),保证 prefill
        //   的 T ≤ NP_MAX 不越界不挂死。任何输入都安全。
#ifndef NP_MAX
#ifdef PREFILL_ROWWISE
        // 逐行 prefill:不走方阵,支持任意长 prompt,上限只受 cache 物理容量 MAX_TOKEN。
        //   留余量给生成:prompt ≤ MAX_TOKEN-16(至少能生成几个词)。
#define NP_MAX (MAX_TOKEN-16u)
#else
#define NP_MAX 48u   // 方阵 prefill:T 大时 TRP 几何挂(实测 np=48+ 挂);限 48。
#endif
#endif
        if(np>NP_MAX){
            uart_puts("<<prompt 截尾 保 np≤"); print_dec((int)NP_MAX); uart_puts(">>\n");
            // 只保留最后 NP_MAX 个:先跳过前面的 id(读掉丢弃),再读最后 NP_MAX 个
            unsigned skip=np-NP_MAX;
            for(unsigned i=0;i<skip;i++) (void)rd_i32();   // 丢弃前 skip 个
            np=NP_MAX;
        }
        if(ng==0) ng=40; if(ng>480) ng=480;
        // 保护栏:单轮总长 = prompt(pad≥16) + 生成 必须 ≤ MAX_TOKEN(cache 物理容量)
        //   且 Lp ≤ RED_MAX(权重缓存深度,否则 AV 超缓存挂死)。二者取小 = 生成上限。
        //   Tp=prompt pad 到 ≥16,decode 第 k 步 Lp=Tp+k。末步 Lp=Tp+ng-1 须 ≤ min(MAX_TOKEN,RED_MAX)。
        //   自动收敛 ng(不报错,尽量多生成),保证任何 np/ng 组合都不越界不挂死。
        { unsigned Tp = (np<16)?16:np;                    // prompt pad 后长度
          unsigned cap = MAX_TOKEN;                        // cache 物理容量
#ifdef RED_MAX
          // AV reduction=cin=Lp,进权重缓存的是 cin_pad=ceil(Lp/TOUT)*TOUT(pad 到 TOUT 倍数),
          //   不是 Lp!cin_pad 须 < 缓存深度 RED_MAX。cin_pad<RED_MAX ⟺ Lp ≤ RED_MAX-TOUT。
          //   故 Lp 上限 = RED_MAX-TOUT(留 pad 余量:Lp=511→cin_pad=512=缓存满,挂死)。
          unsigned red_cap = (unsigned)RED_MAX - TOUT;      // 512-16=496(cin_pad≤496<512 安全)
          if(red_cap < cap) cap = red_cap;
#endif
          //   末步 Lp = Tp + ng 必须 ≤ cap(=RED_MAX-TOUT,已保证 cin_pad<深度)。ng ≤ cap-Tp。
          if(Tp + ng > cap){
              unsigned ng_max = (cap > Tp) ? (cap - Tp) : 1;
              if(ng > ng_max){
                  uart_puts("<<ng截断 保 Lp≤"); print_dec((int)cap); uart_puts(">>\n");
                  ng = ng_max;
              }
          }
        }
        int bad=0;
        for(unsigned i=0;i<np;i++){ ids[i]=rd_i32();
            if(ids[i]<0 || ids[i]>=VOCAB) bad=1; }   // 野 id 会让 embed 读飞 DRAM→总线挂死,必须拦
        if(bad){ uart_puts("<<ERR id>>\n"); continue; }
#ifdef CHAT_TRACE
        uart_puts("<<HDR np="); print_dec(np); uart_puts(" ng="); print_dec(ng);
        uart_puts(" id0="); print_dec(ids[0]); uart_puts(">>\n");
#endif
        // 生成 ng 个 token(逐 token 追加),每词即时打印英文
        uart_puts("<<GEN>>\n");
#ifdef TS_AUTO
        ta_gen = ts_rdcyc();
#endif
#ifdef KV_CACHE
        // KV cache 路:prefill 一次(填 cache 0..np-1)→ decode 逐 token(每步只算 1 行)。
        //   每 token 的 attention 读 cache 前 Lp=L+1 行,O(n) 而非 O(n²)。
        {
#ifdef KV_DBG
#define KVP(s) do{ uart_puts(s); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }while(0)
#else
#define KVP(s)
#endif
            int Tp=(np<16)?16:np;                 // prompt pad 到 ≥16(cache 里 Lp 恒 ≥16)
            for(int i=(int)np;i<Tp;i++) ids[i]=ids[np-1];
#ifdef PREFILL_ROWWISE
            // prefill 不用方阵 ts_block:其 Feature_Win=T 的 TRP 几何(Hin=1/大Win 多burst)
            //   落在数据缓存握手未测试区,T>~16 挂死。
            //   逐 token 走【decode 式单行 ts_block_decode】(Q_ROW1 单行/hw_softmax_1xn/avrow,
            //   全走已板级验证的单行通路,Feature_Win=1)。token t 的 attention Lp=t+1 天然因果
            //   (看 0..t)= 方阵因果掩码等价。K/V 逐行直写 cache 第 t 槽(KV_CACHE_DIRECT)。
            //   支持任意长 prompt(受 MAX_TOKEN 限);只最后 token(np-1)出预测。O(np) 逐行。
            KVP("<pr.embed>");
            for(int t=0;t<(int)np;t++){
                embed_one(A_ACT0, wte, wpe, ids[t], t); dcache_flush();  // 逐 token 嵌入(位置 t)
                uint32_t cur=A_ACT0, nxt=A_OUT;
                for(int l=0;l<NL;l++){ const uint32_t*o=LAYER_OFF[l];
                    KVP("<pr.L>");
                    // ts_block_decode(...,l,L):内部 Lp=L+1,读 cache 前 L+1 行,直写 K/V 第 L 槽。
                    //   prompt token t → L=t → Lp=t+1(看 0..t,因果)。除最后 token 外输出丢弃。
                    ts_block_decode(cur,nxt, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),WB(o[O_WV]),
                                    WB(o[O_WO]),WB(o[O_WOB]),WB(o[O_FF1]),0,WB(o[O_FF2]),WB(o[O_FF2B]),l,t);
                    uint32_t tmp=cur;cur=nxt;nxt=(tmp==A_ACT0)?A_OUT:A_ACT0;
                }
                if(t==(int)np-1){ KVP("<pr.lnf>"); hw_layernorm(WB(OFF_LNF),cur,A_ACT1,1); dcache_invalidate(); }
            }
#else
            KVP("<p.embed>");
            embed(A_ACT0, wte, wpe, ids, Tp); dcache_flush();
            uint32_t cur=A_ACT0, nxt=A_OUT;
            for(int l=0;l<NL;l++){ const uint32_t*o=LAYER_OFF[l];
                KVP("<p.L>");
                ts_prefill_layer(cur,nxt, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),WB(o[O_WV]),
                                 WB(o[O_WO]),WB(o[O_WOB]),WB(o[O_FF1]),0,WB(o[O_FF2]),WB(o[O_FF2B]),l,(int)np,Tp);
                uint32_t t=cur;cur=nxt;nxt=(t==A_ACT0)?A_OUT:A_ACT0;
            }
            KVP("<p.lnf>");
            hw_layernorm(WB(OFF_LNF),cur,A_ACT1,Tp); dcache_invalidate();
#endif
#ifdef KV_WARMLMH
            // -DKV_WARMLMH:8 层 prefill 的 cache 写(kv_put@0x86800000 + dcache_flush ×8)后,跑一次【废弃
            //   warmup 权重-DMA MVM】让引擎/mcif 权重腿(leg1)信用归零,再进真 lm_head。用安全 scratch。
            KVP("<p.warm>");
            { for(int c=0;c<D;c++) feat_put(0x81900000u,1,0,c,f2h(0.1f)); dcache_flush();
              mvm_f2w(WB(OFF_L0_WQ), 0x81900000u, 0x81A00000u, 1, D, D, 0); dcache_invalidate(); }
#endif
            KVP("<p.lmh>");
#ifdef KV_ACTPROBE
            // 对拍探针:LNf 输出(喂 lm_head)在 np-1 行前 8 通道,hex 打(与无cache版同点对比)
            { dcache_invalidate(); uart_puts("\n[pf LNf act np-1 c0-7]");
              for(int c=0;c<8;c++){ u16 v=feat_get(A_ACT1,Tp,(int)np-1,c);
                uart_puts(" 0x"); for(int i=12;i>=0;i-=4){int d=(v>>i)&0xf; uart_putc(d<10?('0'+d):('a'+d-10));} }
              uart_puts("\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
#endif
#ifdef PREFILL_ROWWISE
            int nid=lm_head_argmax(A_ACT1,1,0);            // 逐行版:A_ACT1 只 1 行(最后 token 的 LNf)
#else
            int nid=lm_head_argmax(A_ACT1,Tp,(int)np-1);   // 最后一个 prompt token 预测第一个生成词
#endif
            KVP("<p.done>");
            ids[np]=nid;
#ifdef TS_AUTO
            ta_first = ts_rdcyc();
#endif
#ifdef KV_IDDBG
            { int vld=(nid>=0&&nid<VOCAB);
              uart_puts("[pf id=0x");   // hex,不用 print_dec/rem
              for(int i=28;i>=0;i-=4){int d=(nid>>i)&0xf; uart_putc(d<10?('0'+d):('a'+d-10));}
              uart_puts(vld?" ok]":" 野!]"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
            }
#else
            print_token(nid);
#endif
        }
        // decode:每步只算第 L 行(1 token)
#ifdef KV_TIME
        // 轻量计时:只在整个 decode 循环外打 1 个时间戳(不每步插桩,最小改动代码布局,
        //   避免触发板级偶发野寄存器崩)。总时/步数=平均每 token。
        unsigned _kt_begin=(({unsigned c;__asm__ volatile("csrr %0,0xC00":"=r"(c));c;}));
        unsigned _kt_nsteps=0;
#endif
        for(unsigned step=1; step<ng && np+step<MAX_TOKEN; step++){
            int L=np+step;
#ifdef KV_PROF
            KP_T0;
#endif
            embed_one(A_ACT0, wte, wpe, ids[L-1], L-1);   // 只嵌入上一步产出的 token(位置 L-1)
            dcache_flush();
#ifdef KV_PROF
            KP_ADD(5);
#endif
            // 注:decode 的"当前输入行"是 token L-1(它的输出预测 token L)。放在 feature 1 行。
            uint32_t cur=A_ACT0, nxt=A_OUT;
            for(int l=0;l<NL;l++){ const uint32_t*o=LAYER_OFF[l];
                KVP("<dL>");
                ts_block_decode(cur,nxt, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),WB(o[O_WV]),
                                WB(o[O_WO]),WB(o[O_WOB]),WB(o[O_FF1]),0,WB(o[O_FF2]),WB(o[O_FF2B]),l,L-1);
                uint32_t t=cur;cur=nxt;nxt=(t==A_ACT0)?A_OUT:A_ACT0;
            }
            KVP("<dlnf>");
#ifdef KV_PROF
            KP_T0_RE;
#endif
            hw_layernorm(WB(OFF_LNF),cur,A_ACT1,1); dcache_invalidate();
#ifdef LNF_DUMP
            // decode 各步 LNf 激活 c0-7(喂 lm_head 前):avrow build vs 稳妥法 build 逐字节对拍
            //   →哪一步/哪通道分家=真实推理里 avrow 偏差的出生点(不受 A/B 架子噪声干扰)
            { uart_puts("[LNF step="); print_dec((int)step); uart_puts("]");
              for(int c=0;c<8;c++){ u16 v=feat_get(A_ACT1,1,0,c);
                uart_puts(" "); for(int i=12;i>=0;i-=4){int d=(v>>i)&0xf;uart_putc(d<10?'0'+d:'a'+d-10);} }
              uart_puts("\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
#endif
            KVP("<dlmh>");
            int nid=lm_head_argmax(A_ACT1,1,0);   // 唯一那 1 行
#ifdef KV_PROF
            KP_ADD(6);
#endif
#ifdef KV_TIME
            _kt_nsteps++;
#endif
#ifdef TS_AUTO
            ta_ntok++;
#endif
            ids[L]=nid;
#ifdef KV_IDDBG
            uart_puts("[d id=0x");   // hex,不碰 print_dec
            for(int i=28;i>=0;i-=4){int d=(nid>>i)&0xf; uart_putc(d<10?('0'+d):('a'+d-10));}
            uart_puts("]"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
            if(nid<0||nid>=VOCAB){ uart_puts("<野id!>\n"); break; } else print_token(nid);
#else
            print_token(nid);
#endif
#ifndef NO_EOS_STOP
            // 遇到 EOS(<|endoftext|>=50256)自动停:一个故事讲完就结束本轮,不硬凑到 gen
            //   (避免讲完后贪心解码复读/续新故事)。-DNO_EOS_STOP 时生成满 gen。
            if(nid==50256){ uart_puts("\n"); break; }
#endif
        }
#ifdef KV_TIME
        // decode 循环外打 1 次:总时 + 步数 + 平均每 token(全 hex,无栈,无 print_dec)。
        { unsigned _kt_end=(({unsigned c;__asm__ volatile("csrr %0,0xC00":"=r"(c));c;}));
          unsigned _tot=(_kt_end-_kt_begin)/50000u;            // 总 decode ms
          unsigned _avg=_kt_nsteps? _tot/_kt_nsteps : 0;       // 平均每 token ms
          uart_puts("\n[KVTIME nsteps=0x"); for(int i=4;i>=0;i-=4){int d=(_kt_nsteps>>i)&0xf;uart_putc(d<10?('0'+d):('a'+d-10));}
          uart_puts(" total=0x"); for(int i=16;i>=0;i-=4){int d=(_tot>>i)&0xf;uart_putc(d<10?('0'+d):('a'+d-10));}
          uart_puts(" avg/tok=0x"); for(int i=16;i>=0;i-=4){int d=(_avg>>i)&0xf;uart_putc(d<10?('0'+d):('a'+d-10));}
          uart_puts("ms]\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
#endif
#ifdef KV_PROF
        // 456ms 分解打印:各桶累计 ms(hex)。0=qkv 1=kvput 2=attn 3=wo 4=ffn 5=embed 6=lmh
        { static const char*KPN[7]={" qkv=0x"," kvp=0x"," atn=0x"," wo=0x"," ffn=0x"," emb=0x"," lmh=0x"};
          uart_puts("[KVPROF");
          for(int b=0;b<7;b++){ unsigned ms=g_kp[b]/50000u; uart_puts(KPN[b]);
            for(int i=16;i>=0;i-=4){int d=(ms>>i)&0xf;uart_putc(d<10?('0'+d):('a'+d-10));} }
          uart_puts("ms]\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
          for(int b=0;b<8;b++) g_kp[b]=0; }
#endif
#ifdef LMH_SPLIT
        // 拆 lmh:加速器 MVM vs CPU argmax(累计 ms,hex)
        { uart_puts("[LMHSPLIT mvm=0x");
          for(int i=16;i>=0;i-=4){int d=((g_lmh[0]/50000u)>>i)&0xf;uart_putc(d<10?('0'+d):('a'+d-10));}
          uart_puts(" argmax=0x");
          for(int i=16;i>=0;i-=4){int d=((g_lmh[1]/50000u)>>i)&0xf;uart_putc(d<10?('0'+d):('a'+d-10));}
          uart_puts("ms]\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){}
          g_lmh[0]=0; g_lmh[1]=0; }
#endif
#else
#ifdef KV_TIME
        // 与 KV 版同款轻量计时(苹果对苹果):循环外单点,全 hex,无栈。
        unsigned _kt_begin=(({unsigned c;__asm__ volatile("csrr %0,0xC00":"=r"(c));c;}));
        unsigned _kt_nsteps=0;
#endif
        for(unsigned step=0; step<ng && np+step<560; step++){
            int L=np+step;             // 逻辑长度(真 token 数)
            // 短 prompt 必须 pad 到 16(generic 版/打包测试 prompt 同款约定):T<16 时
            //   注意力 AV 的 reduction=T 连一个 lane 组都不满,硬件边界未验证(实测 T=3
            //   挂死)。因果注意力下 pad 在真 token 之后,不影响位置 L-1 的输出 → 从
            //   L-1 取 argmax 数学上精确;pad 槽内容任意,填最后一个真 token。
            int T=(L<16)?16:L;
            for(int i=L;i<T;i++) ids[i]=ids[L-1];
#ifdef CHAT_TRACE
            uart_puts("\n<<S L="); print_dec(L); uart_puts(" T="); print_dec(T); uart_puts(">>");
#endif
            embed(A_ACT0, wte, wpe, ids, T); dcache_flush();
            TRC("<<E>>");
#ifdef CHAT_HB
            // 心跳:每词开始打进度(不刷屏),让用户看到"在动、第几个词",故事仍可读。
            uart_puts("["); print_dec(step+1); uart_puts("/"); print_dec(ng); uart_puts("] ");
#endif
            uint32_t cur=A_ACT0, nxt=A_OUT;
            for(int l=0;l<NL;l++){ const uint32_t*o=LAYER_OFF[l];
#ifdef TILE_TRACE
                uart_puts("\nL"); print_dec(l); uart_puts(":");   // 层号,后面跟每 tile 的 q/X
#endif
                ts_block(cur,nxt, WB(o[O_LN1]),WB(o[O_LN2]),WB(o[O_WQ]),WB(o[O_WK]),WB(o[O_WV]),
                         WB(o[O_WO]),WB(o[O_WOB]),WB(o[O_FF1]),0,WB(o[O_FF2]),WB(o[O_FF2B]),T);
                uint32_t t=cur;cur=nxt;nxt=(t==A_ACT0)?A_OUT:A_ACT0;
                TRCD("\n<<LYR",l);
#ifdef CHAT_HB
                uart_putc('.');   // 每层一个点:8 个点=一词的 8 层;点在动=没死
#endif
            }
            TRCRC("<<F:", hw_layernorm(WB(OFF_LNF),cur,A_ACT1,T)); dcache_invalidate();
#ifdef KV_ACTPROBE
            if(step==0){ uart_puts("\n[nc LNf act L-1 c0-7]");   // 同点对拍探针(只第0步)
              for(int c=0;c<8;c++){ u16 v=feat_get(A_ACT1,T,L-1,c);
                uart_puts(" 0x"); for(int i=12;i>=0;i-=4){int d=(v>>i)&0xf; uart_putc(d<10?('0'+d):('a'+d-10));} }
              uart_puts("\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
#endif
            int nid=lm_head_argmax(A_ACT1,T,L-1);   // 取最后一个【真】token 的预测
            TRCD("<<M",nid);
            ids[L]=nid;
#ifdef KV_TIME
            _kt_nsteps++;
#endif
#ifdef NO_PRINT_TOKEN
            // 裸跑计时模式:词表字符串在 DRAM 权重区,垃圾权重时 print_token 会读飞。
            //   打 hex id 代替——算子耗时与数据内容无关,计时无需真权重。
            { uart_puts(" 0x"); for(int i=12;i>=0;i-=4){int d=(nid>>i)&0xf; uart_putc(d<10?('0'+d):('a'+d-10));} }
#else
            print_token(nid);          // 即时吐这个词
#endif
        }
#ifdef KV_TIME
        { unsigned _kt_end=(({unsigned c;__asm__ volatile("csrr %0,0xC00":"=r"(c));c;}));
          unsigned _tot=(_kt_end-_kt_begin)/50000u;            // 总 ms
          unsigned _avg=_kt_nsteps? _tot/_kt_nsteps : 0;       // 平均每 token ms
          uart_puts("\n[NCTIME nsteps=0x"); for(int i=4;i>=0;i-=4){int d=(_kt_nsteps>>i)&0xf;uart_putc(d<10?('0'+d):('a'+d-10));}
          uart_puts(" total=0x"); for(int i=16;i>=0;i-=4){int d=(_tot>>i)&0xf;uart_putc(d<10?('0'+d):('a'+d-10));}
          uart_puts(" avg/tok=0x"); for(int i=16;i>=0;i-=4){int d=(_avg>>i)&0xf;uart_putc(d<10?('0'+d):('a'+d-10));}
          uart_puts("ms]\n"); while(!(REG32(UART_BASE,UART_STATUS)&UART_ST_TXEMPTY)){} }
#endif
#endif
#ifdef TS_AUTO
        if(ts_auto_round == 0){   // 只有内置那一轮打(聊天轮次的输出里不夹这两行)
            unsigned ta_end = ts_rdcyc();
            uart_puts("\n[TTFT_RAW cycles="); print_dec((int)(ta_first - ta_gen));
            uart_puts("]\n[TS_DECODE cycles="); print_dec((int)(ta_end - ta_first));
            uart_puts(" tokens="); print_dec((int)ta_ntok); uart_puts("]");
        }
        ts_auto_round++;
#endif
        uart_puts("\n<<DONE>>\n");
    }
}
#else
#ifdef TS_TIME
// 每 token 分段计时(前向 8 层 vs lm_head),定位 Tout16 交互"看似挂死"是不是性能悬崖。
//   cycleh(0xC80)在本核上读数不可用(上板实测跨 85.9s 边界出天文数字)→ 只用 32 位
//   cycle 差值:无符号模减法对 <85.9s@50MHz 的区间精确(计数器自身回绕不影响差值)。
static unsigned rd_cyc32(void){ unsigned c; __asm__ volatile("csrr %0, 0xC00":"=r"(c)::"memory"); return c; }
static void print_ms(unsigned cyc){ print_dec((int)(cyc/50000u)); uart_puts("ms"); }  // 50MHz
#endif
int main(void){
    uart_puts("\n==== TinyStories-8M baremetal inference ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    // prompt token ids 由 ts_ids(--load 或内嵌);这里用测试 ids(与 golden 同)。
    // 演示:固定 prompt 长度 T,生成 GEN 个 token(逐 token 追加)。
    static int ids[64];
#ifndef TS_GEN
#define TS_GEN 1        // sim 默认 1 token;上板 -DTS_GEN=30 生成整句(CPU lm_head 板上飞快)
#endif
    int T0=16, GEN=TS_GEN;
    // 初始 prompt ids 从 ts_ids.bin(--load 到 0x81700000)读
    const int *pids=(const int*)0x81700000u;
    for(int i=0;i<T0;i++) ids[i]=pids[i];

    const u16*wte=(const u16*)WB(OFF_WTE);
    const u16*wpe=(const u16*)WB(OFF_WPE);
    for(int step=0; step<GEN; step++){
        int T=T0+step;
#ifdef TS_TIME
        unsigned _t0=rd_cyc32();
#endif
        // --- 嵌入:x[t]=wte[id]+wpe[t] → A_ACT0(CPU 写,flush)---
        embed(A_ACT0, wte, wpe, ids, T);
        dcache_flush();
        // --- 8 层 ---
        uint32_t cur=A_ACT0, nxt=A_OUT;
        for(int l=0;l<NL;l++){
            const uint32_t*o=LAYER_OFF[l];
            ts_block(cur, nxt,
                     WB(o[O_LN1]), WB(o[O_LN2]),
                     WB(o[O_WQ]), WB(o[O_WK]), WB(o[O_WV]), WB(o[O_WO]), WB(o[O_WOB]),
                     WB(o[O_FF1]), 0, WB(o[O_FF2]), WB(o[O_FF2B]), T);
            uint32_t t=cur; cur=nxt; nxt=(t==A_ACT0)?A_OUT:A_ACT0;
        }
        // --- LN_f → lm_head → argmax(取最后一个 token 预测下一个)---
        hw_layernorm(WB(OFF_LNF), cur, A_ACT1, T);
        dcache_invalidate();
#ifdef SKIP_LMHEAD
        // 快速验证:dump 8 层+LN_f 后的 xf(跳过慢的 CPU lm_head 软浮点),host 比对。
        uart_puts("[xf] last-tok c0-7 x1000: ");
        for(int c=0;c<8;c++){ print_dec((int)(h2f(feat_get(A_ACT1,T,T-1,c))*1000)); uart_puts(" "); }
        uart_puts("\n"); break;
#else
#ifdef TS_TIME
        unsigned _t1=rd_cyc32();
#endif
        int nid=lm_head_argmax(A_ACT1, T, T-1);
        ids[T]=nid;
        // 直接打印英文单词(查 vocab 文本表),而不是 id。串起来就是故事。
        print_token(nid);
#ifdef TS_TIME
        unsigned _t2=rd_cyc32();
        uart_puts("\n[time T="); print_dec(T); uart_puts("] fwd="); print_ms(_t1-_t0);
        uart_puts(" lm_head="); print_ms(_t2-_t1); uart_puts("\n");
#ifdef TS_PROF
        // 分段账单(本 token 累计,打完清零):8层合计。ln/qkv/attn/wo/bias/res/f1g/f2 + lm 两段。
        uart_puts("[prof]");
        for(int i=0;i<10;i++){ uart_puts(" "); uart_puts(g_prof_nm[i]); uart_puts("=");
            print_dec((int)(g_prof[i]/50000u)); g_prof[i]=0; }
        uart_puts(" (ms)\n");
#ifdef F1G_PROF
        uart_puts("[f1g] gelu="); print_dec((int)(g_gelu/50000u)); g_gelu=0;
        uart_puts(" (ms;g_prof[6] 里的 f1g= 只是 MVM 部分)\n");
#endif
#ifdef ATTN_PROF
        uart_puts("[attn]");
        for(int i=0;i<3;i++){ uart_puts(" "); uart_puts(g_ap_nm[i]); uart_puts("=");
            print_dec((int)(g_ap[i]/50000u)); g_ap[i]=0; }
        uart_puts(" (ms)\n");
#endif
#endif
#endif
#endif
    }
    uart_puts("\n\n==== 完整故事 ====\n");
    // prompt(真实15个,末尾重复的pad不打)+ 生成,拼成完整英文
    for(int i=0;i<15;i++) print_token(ids[i]);
    for(int i=T0;i<T0+GEN;i++) print_token(ids[i]);
    uart_puts("\n==== inference done ====\n");
#ifdef TS_BOARD
    return_to_loader();   // 上板:跑完回 bootloader(权重留 DRAM,换程序不重传)
#else
    sim_exit(0); for(;;){}   // 仿真:触发 $finish
#endif
}
#endif  // TS_DIAG
#endif  // MIN_TEST chain
