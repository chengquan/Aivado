// 最小探针:上板确认 elem 加速器 CSR 是否可读写、done 是否会来。
//   不比对数据,只回答三个问题:CSR 写进去读得回吗?start 后 done 来吗?
#include "../bm.h"
#ifndef TOUT
#define TOUT 16
#endif
// 窗口号随【比特流的算子组合】变,不是固定值!
//   B4 交付布局:每个算子一个窗口(convfp=0 convi8=1 elem=2 gemm=3 pool/mx=4 dw=5 softmax=6 ln=7 chpool=8 filter=9)
//   pre-B4 的 ts_isa28 2 算子精简布局:matrix=0 elem=1(见该布局 aivado_acc_flat.v 的开头注释)
//   用错窗口的表现:model_sw(壳寄存器)读写正常,但算子 CSR 恒读回 0。
//   窗口号取自 acc_addr_map.h(默认 = 交付 SoC 的地址表;导出工程里是它自己的那份)。
//   在 ts 2 算子布局的 bit 上编时加 -DACC_WIN_ELEM=1u。
#include "acc_addr_map.h"
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
#define EW 128

int main(void){
    uart_puts("\n=== elem probe ===\n");
    // 0) 先探"加速器壳"本身:model_sw(0x400)是 wrapper 自己的寄存器,
    //    它能读写说明 AXI-Lite 到加速器这条路是通的;它也不通说明整个
    //    0x96000000 窗口没被译码(问题在互联,不在算子)。
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    uart_puts("  model_sw rd="); uart_puthex(REG32(ACC_CSR_BASE, ACC_MODEL_SW));
    uart_puts("  (期望 0)\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 1;
    uart_puts("  model_sw wr=1 rd="); uart_puthex(REG32(ACC_CSR_BASE, ACC_MODEL_SW));
    uart_puts("  (能变 1 说明壳活着)\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    // 1) CSR 回环:写几个不同值读回
    uint32_t pat[3]={0x12345678u,0xA5A5A5A5u,0x00000004u};
    for(int k=0;k<3;k++){
        uint32_t rb=ELEM_RD(A_BASE);
        uart_puts("  Reg3 wr="); uart_puthex(pat[k]);
        uart_puts(" rd="); uart_puthex(rb);
        uart_puts(rb==pat[k]?"  OK\n":"  MISMATCH\n");
    }
    // 2) done 位初始状态
    uart_puts("  Reg1(done) before="); uart_puthex(ELEM_DONE()); uart_puts("\n");

    // 3) 配一次最小 op(mode6 ReLU,只读 A 写 OUT)然后等 done
    // 数据区必须放在 ISA28 取指窗口(0x8000_0000..0x8400_0000)【之外】。
    //   窗口内的字会被当作 28-bit 重编码指令做 SECDED 校验/逆映射,
    //   普通 FP16 数据放进去会被改写。TinyStories 的权重同样放在 0x8440_0000。
    uint32_t A=0x84400000u, O=0x84600000u;
    for(int i=0;i<64;i++) *(volatile uint32_t*)(A+i*4)=0x3C003C00u;  // FP16 1.0
    for(int i=0;i<64;i++) *(volatile uint32_t*)(O+i*4)=0xDEADDEADu;
    dcache_flush();
    // mode6 ReLU
    ELEM_WR(A_BASE, A);
    ELEM_WR(IN_GSTRIDE, 8*TOUT*2);     // 通道组距离
    ELEM_WR(IN_RSTRIDE, 8*TOUT*2);     // 行距离
    ELEM_WR(OUT_BASE, O);
    ELEM_WR(OUT_GSTRIDE, 8*TOUT*2);
    ELEM_WR(OUT_RSTRIDE, 8*TOUT*2);
    ELEM_WR(N, TOUT);                // 一个通道组
    ELEM_WR(ROWS, 1);            // 行数
    ELEM_WR(T, 8);               // 每行 token 数
    ELEM_WR(B_BASE, A);
    ELEM_WR(BCAST, 0);
    uart_puts("  配置完成, n rd="); uart_puthex(ELEM_RD(N)); uart_puts("\n");
    ELEM_START(ELEM_SUBFUNC_RELU);         // start
    int to=8000000; while(ELEM_DONE()!=1 && --to>0) ;
    uart_puts(to>0?"  ★done 来了\n":"  ★done 超时(加速器没动)\n");
    dcache_invalidate();
    uart_puts("  OUT[0]="); uart_puthex(*(volatile uint32_t*)O); uart_puts("\n");
    uart_puts("PROBE DONE\n");
    while(1);
}
