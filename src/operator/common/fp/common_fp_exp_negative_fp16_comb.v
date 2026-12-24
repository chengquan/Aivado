// common_fp_exp_negative_fp16_comb —— e^x 的近似(x ≤ 0):输入 FP16,输出 FP20,纯组合。
//   文件名是 common_fp_exp_negative_fp16_comb.v,与模块名不同。
//   被 ops/softmax/softmax_get_exp.v 逐路例化(underflow 口没有连);
//   sdk/baremetal/examples/acc_softmax_verify.c 里有它的逐位 C 移植,改这里要同步改那边。
//   只用输入的指数和尾数,不看符号位:由调用方保证 x ≤ 0。输入指数域为 0 时按指数 1、隐含位 0 处理。
//   主分支:把 FP20 的 {指数, 尾数} 当成一个 19 位整数,它约等于 2^13 × (log2(值) + 31)(把 log2(1+f) 近似成 f)。
//           product_f = |x| / ln2 的 Q13 定点值(coef1 = 11819 ≈ 2^13 / ln2),out = 253622 − product_f,其中 253622 = 31×2^13 − 330。
//           product_f > 253622 → underflow = 1,out = 0。
//   线性分支:in < `EXP_NEG_LINEAR_THRESH(16'haa66 ≈ −0.05)时走这一支。比较是对原始位型做的无符号比较,
//           所以符号位为 0 的输入也走这一支。算出来的值见代码里的 ⚠。
//   ⚠ `EXP_NEG_LINEAR_THRESH 是全局宏,定义之后会一直留在同一个编译单元里。
//   ⚠ 输入的指数域为 31 时(本库读作 |x| ≥ 65536),主分支的移位量 30 − a_e 是在 32 位无符号里算的,成了一个很大的数,
//     product_f 右移得 0,out = 253622(≈ 0.98)、underflow = 0,而不是 0。本库里它的输入来自 common_fp_appx_fp16addfp16_out_fp16
//     (ops/softmax/softmax_get_exp.v),那个加法器的输出指数域到不了 31(饱和到 30),所以现在走不到。
//   全部 65536 个输入与 Lean 模型逐位对拍过(formal/cosim/run_fp2.sh;模型在 formal/AivadoFormal/FpConv.lean)。
//     与真正的 e^x 相比的最大相对误差(对全部负数输入用浮点数量的,不是证明):线性分支 2.5%,主分支 3.2%(输出的指数域 ≥ 1 时)。
`define EXP_NEG_LINEAR_THRESH 16'haa66 
module common_fp_exp_negative_fp16_comb(
    input  [16-1:0] in,         // fp16 < 0
    output          underflow,  // product_f > 253622(主分支结果太小);走主分支时 out 给 0
    output [20-1:0] out         // e^in 的近似,FP20 {s[19], e[18:13] 偏置 31, m[12:0]}
);

    wire [14-1:0] coef1 = 14'd11819;  // 2^13*(1/ln2)
    wire [18-1:0] coef2 = 18'd253622;

    wire          denormal = in[14:10] == 0;
    wire [11-1:0] a_m = {~denormal , in[9 : 0]};
    wire [5-1:0]  a_e = denormal ? 1 : in[14 : 10];

    wire [25-1:0] product = coef1 * a_m;

    wire [30-1:0] product_f = {product , 5'd0} >> (30 - a_e);
    assign underflow = product_f > 18'd253622;

    wire [20-1:0] add_out = coef2 - product_f;

// 线性分支:意图是 e^x ≈ 1 + x(x ≤ 0,即 1 − |x|)
// ⚠ 实际算出来的是 1 − |x|/2:b_m_1 是 (1 − |x|) 的 Q14 定点数(15 位),落在 [0.5, 1) 时最高的 1 在 bit13,
//   它正是 FP20 的隐含位,尾数应取 b_m_1[12:0];下面取的是 b_m_1[13:1](把隐含位也放进了尾数)。
//   sdk/baremetal/examples/acc_softmax_verify.c 的逐位移植用的是同一个切片,所以软硬件对拍是一致的。
//   以上是按位推出来的,也有证明(FpConv.lean 的 expNeg_linear:输出 = 1 − ⌊q/2⌋/2^14,q = |x| 的 Q14 定点值)。
//   量出来的:这一支离 e^x 最大差 2.5%(|x| 接近 0.05 时,输出偏大);如果尾数取 b_m_1[12:0],最大差是 0.13%。
//   这是有意的近似还是笔误,仍然不知道;逐元素的误差传到 softmax 的输出上是多少,没有量。
    wire          whether_linear = in < `EXP_NEG_LINEAR_THRESH;
    wire [15-1:0] b_m_1 = 15'h4000 - ({a_m, 4'd0} >> (15 - a_e));
    wire [20-1:0] add_out_1 = b_m_1[14] ? {1'b0, 6'h1f, 13'd0} : ( b_m_1[0] ? {1'b0, 6'h1e, b_m_1[13:1]} + 1 : {1'b0, 6'h1e, b_m_1[13:1]});

    assign out = whether_linear ? add_out_1 : (underflow ? 0 : add_out);
endmodule
