//-----------------------------------------------------------------
// acc_pc_unit.c -- ON-SILICON per-channel requant unit test (pc_mode=1).
//   One 32->32 3x3 pad1 conv with DISTINCT per-output-channel {mult,shift,bias} (the exact params
//   that pass 288/288 in tb_convint8_pc). Enables pc_mode (ACT.pc_mode) + param table @BN_BASE, runs
//   on the accel, and checks the output plane byte-for-byte vs the per-channel golden. Reads "PCU1"
//   blob @0x81000000 (models/pc_unit_gen.py). Proves per-channel requant works on real hardware.
//-----------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;
#define BLOB_BASE 0x81000000u
#define A_OUT 0x80400000u
#define C8_TOUT 8
#define C8_TIN  16
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift) ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )
#define CI_PCBIT (1u<<7)     /* CONV_REG_16[7] = pc_mode (opt-in per-channel requant) */
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }

// conv with per-channel requant: pc_mode on, param table at param_base (BN_BASE).
static void run_ci8_pc(uint32_t in_base,uint32_t wt_base,uint32_t out_base,int CHIN,int CHOUT,
                       int Hin,int Win,int Kx,int Ky,int Sx,int Sy,int Px,int Py,int relu,
                       uint32_t param_base){
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN, CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN), WT_BITS=Kx*Ky*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int HOUT=(Hin+2*Py-Ky)/Sy+1, WOUT=(Win+2*Px-Kx)/Sx+1;
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, Win); CONVI8_WR(HIN, Hin); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, in_base); CONVI8_WR(WT_BASE, wt_base); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    // pc_mode on (ACT.pc_mode); per-layer shift field is don't-care in pc_mode. BN_BASE = param table.
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0); CONVI8_WR(ACT, CI_REG16(relu,0) | CI_PCBIT);
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, Py) | ACC_FLD(CONVI8_PX, Px)); CONVI8_WR(STRIDE, ACC_FLD(CONVI8_SX, Sx) | ACC_FLD(CONVI8_SY, Sy)); CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, Kx) | ACC_FLD(CONVI8_KY, Ky));
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, param_base); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*Win*Hin); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*Win); CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);
    CONVI8_WR(LAUNCH, 0x11Fu); CONVI8_START(CONVI8_SUBFUNC_CONV);       // plain-conv start bits (no res_add); param DMA rides the BN slot
    int to=80000000; uint32_t rd=0; while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();
}

typedef struct { unsigned magic, CIN,COUT,H,W,Kx,Ky,relu; struct{unsigned off,len;} seg[4]; } pcu_hdr;

int main(void){
    uart_puts("\n==== Aivado PER-CHANNEL requant UNIT TEST (pc_mode=1, 32->32 3x3) ====\n");
    const volatile pcu_hdr *h=(const volatile pcu_hdr*)BLOB_BASE;
    if(h->magic!=0x50435531u){ uart_puts("[ERR] no PCU1 blob\n"); for(;;){} }
    int CIN=h->CIN,COUT=h->COUT,H=h->H,W=h->W,Kx=h->Kx,Ky=h->Ky,relu=h->relu;
    uint32_t x     =BLOB_BASE+h->seg[0].off;
    uint32_t wt    =BLOB_BASE+h->seg[1].off;
    uint32_t param =BLOB_BASE+h->seg[2].off;
    uint32_t gold  =BLOB_BASE+h->seg[3].off;
    uart_puts("CIN="); print_dec(CIN); uart_puts(" COUT="); print_dec(COUT);
    uart_puts(" "); print_dec(H); uart_puts("x"); print_dec(W);
    uart_puts(" k"); print_dec(Kx); uart_puts(" param@0x"); { unsigned v=param; for(int s=28;s>=0;s-=4) uart_putc("0123456789abcdef"[(v>>s)&0xF]); }
    uart_puts("\n");

    run_ci8_pc(x, wt, A_OUT, CIN, COUT, H, W, Kx, Ky, 1,1, 1,1, relu, param);

    int HOUT=(H+2-Ky)/1+1, WOUT=(W+2-Kx)/1+1;
    int total=(COUT/C8_POUT)*HOUT*WOUT*C8_POUT, ok=1, shown=0, nz=0;
    for(int b=0;b<total;b++){
        i8 hv=*(volatile i8*)(A_OUT+b), gv=*(volatile i8*)(gold+b);
        if(gv!=0) nz++;
        if(hv!=gv){ ok=0; if(shown<8){ uart_puts("  MISS @"); print_dec(b);
            uart_puts(" hw="); print_dec(hv); uart_puts(" gold="); print_dec(gv); uart_puts("\n"); shown++; } }
    }
    uart_puts("==== PC UNIT: "); uart_puts(ok?"PASS":"FAIL");
    uart_puts(" ("); print_dec(total); uart_puts(" bytes, nz="); print_dec(nz); uart_puts(") ====\n");
    uart_puts("res: byte-exact: "); uart_puts(ok?"PASS":"FAIL"); uart_puts("\n");
    sim_exit(ok?0:1);
    for(;;){}
}
