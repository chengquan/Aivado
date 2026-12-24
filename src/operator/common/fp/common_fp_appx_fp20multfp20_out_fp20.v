// 本文件有三个模块,都是两个 FP20 相乘、结果 FP20、截断:
//   common_fp_appx_fp20multfp20_out_fp20            输出寄存 1 拍;没有标志端口。
//   common_fp_appx_fp20multfp20_out_fp20_comb       纯组合;clk 端口没有用到。
//   common_fp_appx_extra3bit_fp20multfp20_out_fp20  输出寄存 1 拍,带 overflow / underflow;额外处理次正规的操作数和次正规的结果。
//   FP20:[19] 符号,[18:13] 指数(偏置 31),[12:0] 尾数。寄存器都没有复位,没有 valid。
//
//   前两个模块(组合逻辑相同):
//   · 任一操作数的指数域为 0(零或次正规数)→ 输出 20'd0(符号也清掉)。指数域全 1 不做特殊处理。
//   · 否则 {1, 尾数} × {1, 尾数} 得 28 位;最高位为 1 时指数多加 1。取最高 1 之后的 13 位,不舍入。
//   · 指数 = eA + eB − 31(乘积进位时 −30);≥ 63 → {s, 6'd62, 13'h1fff};≤ 0 → {s, 0, 0}。
//
//   common_fp_appx_extra3bit_fp20multfp20_out_fp20:
//   · 次正规操作数(指数域为 0)只取尾数的高 3 位参与运算(隐含位 0),尾数 [9:8] == 2'b11 时在这 3 位的最低位上加 1;指数按 1 算。
//   · 乘积最高的 1 可能落在 bit27 … bit20,逐位判断后规格化;都不是 → 指数、尾数取 0。
//   · 规格化后指数 ≤ 0 → 输出次正规数:指数域 0,尾数右移(移 13 位以上得 0)。
//   · underflow = 结果的指数和尾数都是 0;overflow = 指数 ≥ 63,输出 {s, 6'd62, 13'h1fff}。
//
//   例化:common_fp_appx_fp20multfp20_out_fp20 —— ops/filter/filter_s2_compare.v、group/matrix 的 chpool_mean_acc.v / ln_mean_acc.v /
//         ln_variance_acc.v / ln_calculation.v / softmax_s2_top.v / gemm_accumulation_delay2clk.v,以及 softmax_s1_top.v
//         (那一处是位置关联,端口顺序 clk, A, B, out 不能动);
//         _comb —— ops/filter/filter_s1_cal.v;extra3bit —— ops/ln/stage1/ln_fp20_recip_sqrt.v(3 处)。
module common_fp_appx_fp20multfp20_out_fp20
(
    input             clk,  // 时钟
    input      [19:0] A,    // FP20 乘数 {s[19], e[18:13] 偏置 31, m[12:0]}
    input      [19:0] B,    // FP20 乘数
    output reg [19:0] out   // A × B,FP20,截断;任一指数域为 0 时为 0;寄存 1 拍
);
    reg [19:0] result;
    reg [5:0]  expA, expB;
    reg [12:0] manA, manB;
    reg [27:0] man_r;
    reg [7:0]  result_e;
    reg [12:0] result_m;
    reg        result_s;

    always @(*) begin
        expA     = A[18:13];
        expB     = B[18:13];
        manA     = A[12:0];
        manB     = B[12:0];
        man_r    = ({1'b1, manA} * {1'b1, manB});

        result_e = man_r[27] ? (({2'b00, expA} + {2'b00, expB}) - 8'd30) :
                               (({2'b00, expA} + {2'b00, expB}) - 8'd31);                // exponent
        result_m = man_r[27] ? man_r[26-:13] : man_r[25-:13];     // mantissa

        result_s   = A[19] ^ B[19];                             // sign

        if ($signed(result_e) <= 0)
            result = {result_s , 6'd0 , 13'd0};               // if underflow,return 0
        else if ($signed(result_e) >= 63)
            result = {result_s , 6'd62 , 13'b1_1111_1111_1111};   // if overflow,return FP20's max finite number {e=62, m=all 1}
        else
            result = {result_s , result_e[5 : 0] , result_m};
    end

always @(posedge clk)
    if (expA == 0 || expB == 0)
        out <= 20'd0;
    else
        out <= result;
endmodule




module common_fp_appx_fp20multfp20_out_fp20_comb
(
    input             clk,  // 没有用到(本模块纯组合)
    input      [19:0] A,    // FP20 乘数 {s[19], e[18:13] 偏置 31, m[12:0]}
    input      [19:0] B,    // FP20 乘数
    output reg [19:0] out   // A × B,FP20,截断;任一指数域为 0 时为 0
);
    reg [19:0] result;
    reg [5:0]  expA, expB;
    reg [12:0] manA, manB;
    reg [27:0] man_r;
    reg [7:0]  result_e;
    reg [12:0] result_m;
    reg        result_s;

    always @(*) begin
        expA     = A[18:13];
        expB     = B[18:13];
        manA     = A[12:0];
        manB     = B[12:0];
        man_r    = ({1'b1, manA} * {1'b1, manB});

        result_e = man_r[27] ? (({2'b00, expA} + {2'b00, expB}) - 8'd30) :
                               (({2'b00, expA} + {2'b00, expB}) - 8'd31);                // exponent
        result_m = man_r[27] ? man_r[26-:13] : man_r[25-:13];     // mantissa

        result_s   = A[19] ^ B[19];                             // sign

        if ($signed(result_e) <= 0)
            result = {result_s , 6'd0 , 13'd0};               // if underflow,return 0
        else if ($signed(result_e) >= 63)
            result = {result_s , 6'd62 , 13'b1_1111_1111_1111};   // if overflow,return FP20's max finite number {e=62, m=all 1}
        else
            result = {result_s , result_e[5 : 0] , result_m};
    end

always @(*)
    if (expA == 0 || expB == 0)
        out = 20'd0;
    else
        out = result;

endmodule


module common_fp_appx_extra3bit_fp20multfp20_out_fp20
(
    input               clk,       // 时钟
    input      [20-1:0] A,         // FP20 乘数,可以是次正规数
    input      [20-1:0] B,         // FP20 乘数,可以是次正规数
    output reg [20-1:0] out,       // A × B,FP20,截断,可能是次正规数;寄存 1 拍
    output reg          overflow,  // 结果指数 ≥ 63,out 已饱和;寄存
    output reg          underflow  // 结果的指数和尾数全 0;寄存
    );
    reg [20-1:0]  result;
    reg [6+2-1:0] expA, expB;
    reg [13-1:0]  manA, manB;
    reg [13:0]    fracA_tmp, fracB_tmp, fracA, fracB;
    reg [6+2-1:0] e_a, e_b;
    reg [28-1:0]  man_r;
    reg [6+2-1:0] result_e_tmp;
    reg [6+2-1:0] result_e;
    reg [13:0]    result_m_tmp0;
    reg [13-1:0]  result_m_tmp1;
    reg [13-1:0]  result_m;
    reg [4:0]     r_cnt;
    reg           result_s;

    reg tp_overflow;
    reg tp_underflow;

    always @(*) begin
        expA     = A[20-1-1 -: 6];
        expB     = B[20-1-1 -: 6];
        manA     = A[0      +: 13];
        manB     = B[0      +: 13];

        fracA_tmp = (expA == 0) ? {1'b0, manA[12:10], 10'd0} : {1'b1, manA};
        fracB_tmp = (expB == 0) ? {1'b0, manB[12:10], 10'd0} : {1'b1, manB};
        if (expA == 0) fracA = (manA[9:8] == 2'b11) ? fracA_tmp + 11'b1000_0000_000 : fracA_tmp;
        else fracA = fracA_tmp;
        if (expB == 0) fracB = (manB[9:8] == 2'b11) ? fracB_tmp + 11'b1000_0000_000 : fracB_tmp;
        else fracB = fracB_tmp;
        e_a   = (expA == 0) ? expA - 30 : expA - 31;
        e_b   = (expB == 0) ? expB - 30 : expB - 31;
        man_r = (fracA * fracB);

        case (1'b1)
            man_r[27]: begin
                result_e_tmp = e_a + e_b + 32;
                result_m_tmp0 = man_r[27-:14];
            end
            man_r[26]: begin
                result_e_tmp = e_a + e_b + 31;
                result_m_tmp0 = man_r[26-:14];
            end
            man_r[25]: begin
                result_e_tmp = e_a + e_b + 30;
                result_m_tmp0 = man_r[25-:14];
            end
            man_r[24]: begin
                result_e_tmp = e_a + e_b + 29;
                result_m_tmp0 = man_r[24-:14];
            end
            man_r[23]: begin
                result_e_tmp = e_a + e_b + 28;
                result_m_tmp0 = man_r[23-:14];
            end
            man_r[22]: begin
                result_e_tmp = e_a + e_b + 27;
                result_m_tmp0 = man_r[22-:14];
            end
            man_r[21]: begin
                result_e_tmp = e_a + e_b + 26;
                result_m_tmp0 = man_r[21-:14];
            end
            man_r[20]: begin
                result_e_tmp = e_a + e_b + 25;
                result_m_tmp0 = man_r[20-:14];
            end
            default: begin
                result_e_tmp = 0;
                result_m_tmp0 = 0;
            end
        endcase

        if ($signed(result_e_tmp) <= 0) begin
            result_e = 0;
            result_m_tmp1 = result_m_tmp0[13-:13];
            r_cnt = 0 - $signed(result_e_tmp);
            if ($signed(result_e_tmp) <= -13) result_m = 0;
            else result_m = result_m_tmp1 >> r_cnt;
        end
        else begin
            result_e = result_e_tmp;
            result_m = result_m_tmp0[12:0];
        end

        result_s   = A[20-1] ^ B[20-1];                             // sign
        tp_overflow   = $signed(result_e) >= 63;
        tp_underflow  = {result_e, result_m} == 0;

        if (tp_underflow)
            result = {result_s , 6'd0 , 13'd0};               // if underflow,return 0
        else if (tp_overflow)
            result = {result_s , 6'd62 , 13'h1fff};   // if overflow,return FP20's max finite number {e=62, m=all 1}
        else
            result = {result_s , result_e[6-1 : 0] , result_m};
    end

    always @(posedge clk) begin
       out <= result;
       overflow <= tp_overflow;
       underflow <= tp_underflow;
    end

endmodule
