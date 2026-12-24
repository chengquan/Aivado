//-----------------------------------------------------------------
// acc_convres_unit.c -- convint8 + INT8 residual-add HARDWARE UNIT TEST.
//   Runs ONE convint8 conv with res_add (RESADD_BASE=RES_BASE, LAUNCH=0x51F bit10) on
//   deterministic data from a "CRU1" blob @0x81000000 (models/convres_unit_gen.py),
//   then self-checks the hardware output byte-for-byte against the golden in the blob.
//   Proves the convint8 residual datapath is bit-exact on silicon before wrapping it
//   in a trained residual net. CSR sequence == run_convint8_batch (validated by MNIST).
//
//   flow: send_image --load convres_unit.bin@0x81000000 --load acc_convres_unit.bin@0x80000000 --go
//   prints: "CONVRES UNIT: PASS 1024/1024" or lists first mismatches.
//-----------------------------------------------------------------
#include "../bm.h"
typedef signed char i8;

#define BLOB_BASE   0x81000000u
#define A_CONV_OUT  0x80500000u

// convint8 tier (matches bit CI8_TOUT_T8/TIN_T16)
#define C8_TOUT 8
#define C8_TIN  16
#define C8_PIN  (C8_TOUT)
#define C8_POUT (C8_TOUT)
#define C8_WTDW 8

// convint8 control window = 1 (conv@0 / convint8@1 / elem@2 / matrix@3 / pool@4)
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define CI_REG16(relu,shift)  ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )

static void puthex2(unsigned v){ const char*H="0123456789ABCDEF"; uart_putc(H[(v>>4)&0xF]); uart_putc(H[v&0xF]); }
static void print_dec(int v){ char b[12]; int i=0; if(v==0){uart_putc('0');return;} if(v<0){uart_putc('-');v=-v;} while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }

// CRU1 header
typedef struct {
    unsigned magic;                              // 0x43525531 "CRU1"
    unsigned chin, chout, H, W, shift, conv_relu, resadd_relu, _rsv;
    struct { unsigned off, len; } seg[4];         // feat, wt, res, golden
} cru_hdr;

int main(void){
    uart_puts("\n==== Aivado convint8 res_add UNIT TEST ====\n");
    const volatile cru_hdr *h = (const volatile cru_hdr*)BLOB_BASE;
    if(h->magic != 0x43525531u){ uart_puts("[ERR] no CRU1 blob @0x81000000\n"); for(;;){} }
    int CHIN=h->chin, CHOUT=h->chout, HH=h->H, WW=h->W, shift=h->shift;
    int conv_relu=h->conv_relu, resadd_relu=h->resadd_relu;
    uint32_t feat_addr = BLOB_BASE + h->seg[0].off;
    uint32_t wt_addr   = BLOB_BASE + h->seg[1].off;
    uint32_t res_addr  = BLOB_BASE + h->seg[2].off;
    uint32_t gold_addr = BLOB_BASE + h->seg[3].off;
    uart_puts("dims CHIN="); print_dec(CHIN); uart_puts(" CHOUT="); print_dec(CHOUT);
    uart_puts(" "); print_dec(HH); uart_puts("x"); print_dec(WW);
    uart_puts(" shift="); print_dec(shift);
    uart_puts(" conv_relu="); print_dec(conv_relu);
    uart_puts(" resadd_relu="); print_dec(resadd_relu); uart_puts("\n");

    int CHIN_PAD  = ((CHIN + C8_TIN  -1)/C8_TIN )*C8_TIN;
    int CHOUT_PAD = ((CHOUT+ C8_POUT -1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN = ((CHIN + C8_TIN -1)/C8_TIN);
    int WT_BITS = 3*3*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int WOUT=WW, HOUT=HH;

    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    dcache_flush();
    // ---- CSR sequence == run_convint8_batch (k3 p1 s1, no Hout split) + res_add ----
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, WW); CONVI8_WR(HIN, HH); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, feat_addr); CONVI8_WR(WT_BASE, wt_addr); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, A_CONV_OUT);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, 0);
    CONVI8_WR(ACT, CI_REG16(conv_relu,shift));              // [0]=Conv_relu [1]=ew_mode(0=add)
    
    CONVI8_WR(PAD, 0x101); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, 0x303);  // py,px,Sx,Sy,kx,ky
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0);                            // BN_BASE = 0
    CONVI8_WR(RESADD_BASE, res_addr); CONVI8_WR(POST_RELU, resadd_relu);           // ResAdd_base + ResAdd_relu
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*WW*HH); CONVI8_WR(IN_LINE_STRIDE, C8_PIN*WW);         // in surface/line
    CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT); // out surface/line
    CONVI8_WR(LAUNCH, 0x51F); CONVI8_START(CONVI8_SUBFUNC_CONV);                                   // start + ResAdd[10]
    uart_puts("started (0x51F, res_add on)...\n");
    int to=50000000; uint32_t rd=0;
    while(rd!=1 && --to>0) rd=CONVI8_DONE();
    if(to<=0){ uart_puts("[ci8 TIMEOUT]\n"); for(;;){} }
    dcache_invalidate();

    // ---- compare hardware output vs golden (output layout: (co/8)*H*W*8 + (h*W+w)*8 + co%8) ----
    int total=CHOUT*HH*WW, ok=0, shown=0;
    for(int co=0; co<CHOUT; co++)
      for(int hy=0; hy<HH; hy++)
        for(int wx=0; wx<WW; wx++){
            unsigned o = ((unsigned)(co/C8_POUT)*HH*WW + hy*WW + wx)*C8_POUT + (co%C8_POUT);
            i8 hw   = *(volatile i8*)(A_CONV_OUT + o);
            i8 gold = *(volatile i8*)(gold_addr + o);
            if(hw==gold) ok++;
            else if(shown<8){
                uart_puts("  MISS co="); print_dec(co); uart_puts(" h="); print_dec(hy);
                uart_puts(" w="); print_dec(wx); uart_puts(" hw=0x"); puthex2((unsigned char)hw);
                uart_puts(" gold=0x"); puthex2((unsigned char)gold); uart_puts("\n"); shown++;
            }
        }
    uart_puts("==== CONVRES UNIT: ");
    uart_puts(ok==total ? "PASS " : "FAIL ");
    print_dec(ok); uart_puts("/"); print_dec(total); uart_puts(" ====\n");
    sim_exit(ok==total ? 0 : 1);
    for(;;){}
}
