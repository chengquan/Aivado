// common_misc_wt_ecc_ilv —— 权重 ECC 跨组交织(抗 MBU),纯走线置换
//
// 原理:SECDED 只能纠 1 位。空间辐射的多位翻转(MBU)物理上是【相邻】两位,
// 若两位落进同一个码字 -> 只能检出不能纠(实测完全恢复率仅 15.4%)。
// 把两个【已编码码字】在物理存储上按位交错摆放:
//     phys[2i] = a[i]      phys[2i+1] = b[i]
// 一次 MBU 打中 phys[j], phys[j+1] -> 一位落 a、一位落 b -> 各成单错 -> 都能纠。
// 实测完全恢复率 100%(真实 LLM 权重 20000 例,静默错误 0)。
//
// 码字内容完全不变 —— 交织只改【存储位置】,不改数据。
//   所以编码器/解码器一个字都不用动,这里只有走线:零逻辑、零面积、零延迟。
// 组内交织无效(已证伪 11.7% -> 13.4%):同一码字里两个错怎么摆都是两个错。
//
// 交织档由【编译期参数 ILV_ON】决定,不是运行时开关 —— 因为它是权重在 SRAM 里的
// 摆放方式,烧进去就固定了,运行时改会读不出已存的权重。
// 实测面积:硬连交织 = 0 cells(纯走线);做成运行时可切要 1020 个 2:1 MUX
//   (每 bit 一个)。既然运行时切没有意义,就别付这个钱。
// ILV_ON=0 退化为顺排(phys[0..255]=a, phys[256..511]=b),便于与旧数据对拍。
//
// 纯组合、无时钟。读方向 phys_i → cw_a_o / cw_b_o,写回方向 cw_a_i / cw_b_i → phys_o。
// 例化者:ops/gemm/buf/gemm_buf.v(u_wt_ilv,ILV_ON=1,后面接两个 common_misc_wt_ecc_fp16_dec);
//   那里只用了读方向 —— cw_a_i / cw_b_i 接 0,phys_o 悬空。
module common_misc_wt_ecc_ilv #(
    parameter W      = 256,  // 单个码字位宽
    parameter ILV_ON = 1     // 1=交织(抗 MBU) 0=顺排;编译期固定
)(
    // 物理侧(SRAM 那一面,2W 位一行)
    input  [2*W-1:0] phys_i,  // 读方向:SRAM 一行;ILV_ON=1 时两码字逐位交错,=0 时 {b, a} 顺排
    output [2*W-1:0] phys_o,  // 写回方向:cw_a_i / cw_b_i 按同样排布摆回;gemm_buf 里悬空
    // 码字侧(解码器那一面)
    output [W-1:0]   cw_a_o,  // 码字 a:交织时取 phys_i 偶数位,顺排时取低 W 位
    output [W-1:0]   cw_b_o,  // 码字 b:交织时取 phys_i 奇数位,顺排时取高 W 位
    input  [W-1:0]   cw_a_i,  // 写回用的码字 a;gemm_buf 里接 0
    input  [W-1:0]   cw_b_i   // 写回用的码字 b;gemm_buf 里接 0
);
    wire [W-1:0] a_ilv, b_ilv, a_seq, b_seq;
    genvar i;
    generate
        for (i = 0; i < W; i = i + 1) begin : g_split
            assign a_ilv[i] = phys_i[2*i];      // 交织:偶数物理位归 a
            assign b_ilv[i] = phys_i[2*i+1];    //       奇数物理位归 b
        end
    endgenerate
    assign a_seq = phys_i[W-1:0];               // 顺排:低半段归 a
    assign b_seq = phys_i[2*W-1:W];

    assign cw_a_o = ILV_ON ? a_ilv : a_seq;
    assign cw_b_o = ILV_ON ? b_ilv : b_seq;

    // 写回方向(scrub 用):把纠正后的码字摆回物理排布
    wire [2*W-1:0] phys_ilv, phys_seq;
    generate
        for (i = 0; i < W; i = i + 1) begin : g_merge
            assign phys_ilv[2*i] = cw_a_i[i];
            assign phys_ilv[2*i+1] = cw_b_i[i];
        end
    endgenerate
    assign phys_seq = {cw_b_i, cw_a_i};
    assign phys_o = ILV_ON ? phys_ilv : phys_seq;
endmodule
