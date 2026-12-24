//=================================================================
// common_core_requant —— INT 累加和 → INT8 的 requant。【纯组合】,没有寄存器、没有握手。
//
//   两种模式:pc_mode=0 是整层同一个 shift 的式子,pc_mode=1 是「逐通道」支路(多用 mult / bias 两个输入);
//   pc_mode=0 的结果先符号扩展到 PROD_DW 位,再和 pc_mode=1 走同一套 relu / 饱和。
//   谁例化:conv_core_acc_i8(每个 lane 一个,实例名 u_req);
//           ops/dw/dw_mac_array.v(pc_mode 恒接 1)。
//
//   pc_mode=0(整层同一个 shift):  v = (acc + round) >>> shift
//   pc_mode=1(每个输出通道一组参数):v = ((acc*mult + round) >>> shift) + bias
//       round = (shift==0) ? 0 : 1<<(shift-1)      // 就近舍入;>>> 是算术右移;bias 加在移位【之后】
//   两种模式之后相同:              v = (relu && v<0) ? 0 : v;   q_o = 饱和到 [QMIN, QMAX](OUT_DW=8 时 -128..127)
//
//   位宽:acc_i IN_DW 位有符号;mult MULT_DW 位有符号;bias BIAS_DW 位有符号;shift 5 位无符号(0..31)。
//         乘积和它之后的中间量都是 PROD_DW = IN_DW+MULT_DW 位。mode 0 的加舍入在 IN_DW 位内做。
//   relu 两种模式共用同一位,没有逐通道的 relu。
//=================================================================
module common_core_requant #(
    parameter IN_DW   = 32,  // 累加和位宽(32)
    parameter OUT_DW  = 8,   // 输出位宽(8)
    parameter MULT_DW = 18,  // per-channel multiplier width (signed)
    parameter BIAS_DW = 16   // per-channel bias width (signed, INT8-output scale)
)(
    input signed  [IN_DW-1:0]   acc_i,    // 有符号累加和,IN_DW 位
    input         [4:0]         shift,    // 算术右移位数;0 = 不移也不加舍入
    input                       relu,     // 1 = 负数截 0
    input                       pc_mode,  // 0 = original per-layer; 1 = per-channel
    input signed  [MULT_DW-1:0] mult,     // per-channel (pc_mode=1)
    input signed  [BIAS_DW-1:0] bias,     // per-channel (pc_mode=1)
    output signed [OUT_DW-1:0]  q_o       // 饱和到 [-128, 127] 的结果,纯组合
);
    localparam signed [OUT_DW-1:0] QMAX    = (1 <<< (OUT_DW - 1)) - 1;  //  127
    localparam signed [OUT_DW-1:0] QMIN    = -(1 <<< (OUT_DW - 1));     // -128
    localparam                     PROD_DW = IN_DW + MULT_DW;           // product width

    // ---- mode 0:整层 shift(与独立的整层 requant 式子处处相等:Lean requantPcRtl_mode0)----
    wire signed [IN_DW-1:0] round_m0 = (shift == 0) ? 0 : (1 <<< (shift - 1));
    wire signed [IN_DW-1:0] shifted_m0 = (acc_i + round_m0) >>> shift;

    // ---- mode 1:逐通道  ((acc*mult + round) >>> shift) + bias ----
    wire signed [PROD_DW-1:0] prod = acc_i * mult;
    wire signed [PROD_DW-1:0] round_m1 = (shift == 0) ? 0 : (1 <<< (shift - 1));
    wire signed [PROD_DW-1:0] affine_m1 = ((prod + round_m1) >>> shift) + $signed(bias);

    // ---- 选支路(mode 0 的结果符号扩展到 PROD_DW)→ relu → 饱和 ----
    wire signed [PROD_DW-1:0] pre_relu = pc_mode ? affine_m1 : {{(PROD_DW-IN_DW){shifted_m0[IN_DW-1]}}, shifted_m0};
    wire signed [PROD_DW-1:0] relued = (relu && pre_relu[PROD_DW-1]) ? 0 : pre_relu;
    assign q_o = (relued > QMAX) ? QMAX :
                 (relued < QMIN) ? QMIN : relued[OUT_DW-1:0];
endmodule
