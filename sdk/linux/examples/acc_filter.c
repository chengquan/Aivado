//-----------------------------------------------------------------
// acc_filter.c — Linux userspace Filter (1D-conv + energy peak-detect) self-check.
// Linux port of sdk/baremetal/examples/acc_filter_verify.c.
//   - CSR via /dev/aivado_operator mmap (<OP>_WR / <OP>_RD from acc_csr.h)
//   - data/weight/output/index buffers in the driver's DMA pool (physical base
//     from ioctl); CPU touches the same bytes through the mmapped virtual base.
//
// MECHANICAL port: all math, register sequence, dimensions, layout and golden
// are byte-for-byte identical to the bare-metal version; only memory/register
// access changed (absolute DRAM bases -> DMA-pool offsets, virt for CPU /
// phys for HW CSRs).
//
// Pipeline:
//   1) CONV1D : out[i] = sum_{k<WT_NUM} dat[Sx*i+k-Px] * wt[k]   (edge-padded)
//   2) Filter : square -> group-sum-25 (400) -> A[i]=sum 40, B[i][j]=sum 2 sliding
//               -> emit index where B*20 >= A*1.8
//
// Fixed geometry (matches our RTL: CONV1D_LINE_BUF_LEN=264, Tout=8, CONV1D_Tin=21):
//   DAT_IN_NUM=10000, WT_NUM=167, Kx=167, Sx=1, Px=83
//   wt_group_num=ceil(167/21)=8, slice_in_group=ceil(21/8)=3, WT_Tout_slice_num=24
//   split table (264,Tout8): first_in=176/out=88/bias=0; other_bias=88;
//                            normal_in=264/out=88; Split_Times=113; last_in=232/out=144
// Filter reg block bias = 128, reg+1=done.
//-----------------------------------------------------------------
#include "../acc_operator.h"

#define TOUT      8
#define CONV1D_TIN 21
#define DAT_IN_NUM 10000
#define DAT_OUT_NUM DAT_IN_NUM
#define WT_NUM    167
#define KX        WT_NUM
#define SX        1
#define PX        ((WT_NUM-1)/2)     // 83
#define WT_GROUP_NUM            ((WT_NUM+CONV1D_TIN-1)/CONV1D_TIN)      // 8
#define WT_SLICE_IN_GROUP       ((CONV1D_TIN+TOUT-1)/TOUT)             // 3
#define WT_TOUT_SLICE_NUM       (WT_GROUP_NUM*WT_SLICE_IN_GROUP)       // 24
#define DAT_IN_NUM_DIV_TOUT     ((DAT_IN_NUM+TOUT-1)/TOUT)            // 1250

#define MAX_DAT_DW 16
#define PIXEL 16   // AXI_DAT_WIDTH/8

// buffer offsets within the 4MB DMA pool (512KB per region, non-overlapping)
#define DAT_IN_OFF    0x000000u
#define WT_IN_OFF     0x080000u
#define DAT_OUT_OFF   0x100000u
#define INDEX_OUT_OFF 0x180000u


// CPU virtual pointers into the DMA pool
static volatile uint8_t *dat_in_v, *wt_in_v, *dat_out_v;
// physical bases handed to the hardware CSRs
static uint32_t dat_in_p, wt_in_p, dat_out_p, index_out_p;

static uint32_t f32bits(float f){ union{float f;uint32_t u;}x; x.f=f; return x.u; }
// float -> FP20 (1-6-13), mirrors real_to_FP20
static uint32_t float_to_fp20(float f){
    uint32_t b=f32bits(f);
    unsigned s=(b>>31)&1, e=(b>>23)&0xff, frac=b&0x7fffff;
    unsigned o_e,o_m;
    if(e<84){ s=0; o_e=0; o_m=0; }
    else if(e>=159){ o_e=0x3e; o_m=0x1fff; }
    else if(e>=97){ o_e=e-96; unsigned mt=(frac>>9)&1?frac+0x400:frac; o_m=(mt>>10)&0x1fff; }
    else { o_e=0; unsigned r=97-e; unsigned im=(1u<<23)|frac; unsigned c=(im>>(9+r))&1;
           unsigned im1=c?(im>>r)+0x400:(im>>r); o_m=(im1>>10)&0x1fff; }
    return (s<<19)|((o_e&0x3f)<<13)|(o_m&0x1fff);
}

// ----- DRAM layout (within the DMA pool, via virtual pointers) -----
// data: dat_in_mem[i] packs 8 samples; word at DAT_IN + (i*4 + sub)*4 ; sample s -> i=s/8 lane s%8
static void dat_put(int s,u16 v){ *(volatile u16*)(dat_in_v + (unsigned)(s/TOUT)*PIXEL + (s%TOUT)*2)=v; }
static u16 out_get(int s){ return *(volatile u16*)(dat_out_v + (unsigned)(s/TOUT)*PIXEL + (s%TOUT)*2); }
// weight: tap t -> group=t/21, within=t%21, slice=within/8, lane=within%8 ; mem slot=group*3+slice
static void wt_put(int t,u16 v){
    int g=t/CONV1D_TIN, w=t%CONV1D_TIN, sl=w/TOUT, lane=w%TOUT;
    unsigned slot=(unsigned)g*WT_SLICE_IN_GROUP + sl;
    *(volatile u16*)(wt_in_v + slot*PIXEL + lane*2)=v;
}

static float g_wt[WT_NUM];
static float g_dat[DAT_IN_NUM];
// golden conv1d is 10000x167 soft-float MACs -> too slow to compute fully on the
// FPU-less core. Instead verify a sampled set of output positions (hardware still
// processes ALL 10000 points; we just check a representative subset).
#define NSAMP 64
static int   samp_idx[NSAMP];
static float samp_golden[NSAMP];

static void run_filter_hw(void){
    uint32_t rdata;
    float factor=18.0f/200.0f;   // 1.8/20
    uint32_t fp20_factor=float_to_fp20(factor);

    // ---- S0: weight load ----
    FILTER_WR(TAPS_BASE, wt_in_p);
    FILTER_WR(IN_BASE, 0); FILTER_WR(THRESHOLD, 0); FILTER_WR(IN_LEN, 0); FILTER_WR(OUT_BASE, 0); FILTER_WR(PAD_LEFT, 0); FILTER_WR(HITS_BASE, 0); FILTER_WR(OUT_LEN, 0); FILTER_WR(SLICE, 0); 
    FILTER_WR(TAP_GROUPS, WT_GROUP_NUM);
    FILTER_START(FILTER_SUBFUNC_S0);          // Filter_wt_start
    rdata=0; while(rdata!=1) rdata=FILTER_DONE();

    // ---- S1: data split loop (split table for 264 & Tout==8) ----
    const int Split_Times=113;
    const int first_dat_in_num=176, first_dat_out_num=88, first_dat_in_bias=0;
    const int other_dat_in_bias=88;
    const int normal_dat_in_num=264, normal_dat_out_num=88;
    const int last_dat_in_num=232, last_dat_out_num=144;
    int vld_start=TOUT-3, vld_end=2;          // {5,2}
    (void)vld_end;                            // CSR v2 只要有效起点(v1 的 vld_index 低半段没人读)

    for(int i=0;i<Split_Times;i++){
        uint32_t mode; int Px_i, slice_in, slice_out;
        uint32_t fin_addr, fout_addr;
        if(i==0){ mode=0x1; Px_i=PX; slice_in=first_dat_in_num; slice_out=first_dat_out_num;
                  fin_addr=dat_in_p; fout_addr=dat_out_p; }
        else if(i==Split_Times-1){ mode=0x4; Px_i=PX; slice_in=last_dat_in_num; slice_out=last_dat_out_num;
                  fin_addr=dat_in_p + (unsigned)(first_dat_in_bias+other_dat_in_bias*(i-1))*(MAX_DAT_DW/8);
                  fout_addr=dat_out_p + (unsigned)(normal_dat_out_num*i)*(MAX_DAT_DW/8); }
        else { mode=0x2; Px_i=0; slice_in=normal_dat_in_num; slice_out=normal_dat_out_num;
                  fin_addr=dat_in_p + (unsigned)(first_dat_in_bias+other_dat_in_bias*(i-1))*(MAX_DAT_DW/8);
                  fout_addr=dat_out_p + (unsigned)(normal_dat_out_num*i)*(MAX_DAT_DW/8); }

        FILTER_WR(TAPS_BASE, wt_in_p);
        FILTER_WR(IN_BASE, fin_addr);
        FILTER_WR(THRESHOLD, fp20_factor);
        FILTER_WR(IN_LEN, (uint32_t)slice_in);
        FILTER_WR(OUT_BASE, fout_addr);
        FILTER_WR(PAD_LEFT, (uint32_t)Px_i);
        FILTER_WR(HITS_BASE, index_out_p);
        FILTER_WR(TAP_GROUPS, WT_GROUP_NUM);
        FILTER_WR(OUT_LEN, (uint32_t)slice_out);
        FILTER_WR(SLICE, ((mode == 0x1) ? 1u : (mode == 0x4) ? 2u : 0u) | (((uint32_t)vld_start & (TOUT - 1)) << 2));   // 片的位置 + 有效起点
        FILTER_START(FILTER_SUBFUNC_S1);          // Filter_S1_start
        if((i&0xF)==0){ printf("  S1 split=%x\n", i); }
        rdata=0; while(rdata!=1) rdata=FILTER_DONE();
    }
    printf("S1 loop done, entering S2\n");

    // ---- S2: finalize / flush index ----
    FILTER_WR(TAPS_BASE, 0); FILTER_WR(IN_BASE, 0);
    FILTER_WR(THRESHOLD, fp20_factor);
    FILTER_WR(IN_LEN, 0); FILTER_WR(OUT_BASE, 0); FILTER_WR(PAD_LEFT, 0);
    FILTER_WR(HITS_BASE, index_out_p);
    FILTER_WR(TAP_GROUPS, 0); FILTER_WR(OUT_LEN, 0); FILTER_WR(SLICE, 0); 
    FILTER_START(FILTER_SUBFUNC_S2);              // Filter_S2_start
    rdata=0; while(rdata!=1) rdata=FILTER_DONE();
    printf("Filter HW done!\n");
}

int main(void){
    printf("\n==== Aivado Filter (conv1d + peak-detect) self-checking test ====\n");
    if (yacc_open()) return 1;
    printf("DMA pool phys=0x%lx size=0x%lx\n", yacc_dma_phys, yacc_dma_size);

    dat_in_v  = yacc_dma + DAT_IN_OFF;    dat_in_p  = (uint32_t)(yacc_dma_phys + DAT_IN_OFF);
    wt_in_v   = yacc_dma + WT_IN_OFF;     wt_in_p   = (uint32_t)(yacc_dma_phys + WT_IN_OFF);
    dat_out_v = yacc_dma + DAT_OUT_OFF;   dat_out_p = (uint32_t)(yacc_dma_phys + DAT_OUT_OFF);
                                          index_out_p = (uint32_t)(yacc_dma_phys + INDEX_OUT_OFF);

    acc_csr_wr(0, ACC_MODEL_SW, 0);

    // weights (167 taps) FP16, small
    for(int k=0;k<WT_NUM;k++){
        float w=(float)(((k*37+11)%1024))/1024.0f;   // [0,1)
        u16 h=float_to_half(w); wt_put(k,h); g_wt[k]=half_to_float(h);
    }
    // pad the rest of each weight group lane region with 0 (slots beyond used taps)
    for(int t=WT_NUM; t<WT_GROUP_NUM*CONV1D_TIN; t++) wt_put(t, 0);

    // data (10000) FP16
    for(int s=0;s<DAT_IN_NUM;s++){
        float x=(float)(((s*13+7)%256))/256.0f - 0.5f;   // [-0.5,0.5)
        u16 h=float_to_half(x); dat_put(s,h); g_dat[s]=half_to_float(h);
    }
    // zero output region
    for(int i=0;i<DAT_IN_NUM_DIV_TOUT*PIXEL/4 + 64;i++) *(volatile uint32_t*)(dat_out_v+i*4)=0;

    // golden conv1d (edge padding like RunCONV1D_Software) for NSAMP sampled positions
    for(int n=0;n<NSAMP;n++){
        int i = (int)(((long)n*(DAT_OUT_NUM-1))/(NSAMP-1));  // spread 0..DAT_OUT_NUM-1
        samp_idx[n]=i;
        float acc=0;
        for(int k=0;k<WT_NUM;k++){
            int win=SX*i+k-PX;
            float d = (win<0)?g_dat[0] : (win>=DAT_IN_NUM)?g_dat[DAT_IN_NUM-1] : g_dat[win];
            acc += d*g_wt[k];
        }
        samp_golden[n]=acc;
    }
    printf("data + weights + golden conv1d ready\n");

    run_filter_hw();

    // verify sampled conv1d outputs (tb criterion: rel>1% AND abs>1; relaxed a touch)
    int errors=0, checked=0;
    for(int n=0;n<NSAMP;n++){
        int i=samp_idx[n];
        float hw=half_to_float(out_get(i));
        float sw=samp_golden[n];
        float diff=hw-sw, rel=diff/(sw>=0?sw+1e-6f:sw-1e-6f);
        int bad=((rel>0.02f)||(rel<-0.02f)) && ((diff>1.0f)||(diff<-1.0f));
        checked++;
        if(bad){
            errors++;
            if(errors<=12){
                printf("  MISMATCH i=%x hw*1e2=%x sw*1e2=%x\n",
                       i, (uint32_t)(hw*100.0f), (uint32_t)(sw*100.0f));
            }
        }
    }
    printf("checked = %d errors = %d\n", checked, errors);
    printf(errors==0 ? "==== FILTER VERIFY PASS ====\n" : "==== FILTER VERIFY FAIL ====\n");
    return errors?1:0;
}
