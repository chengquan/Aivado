// common_fp_appx_fp16multfp16_out_fp16(输出寄存 1 拍)/ common_fp_appx_fp16multfp16_out_fp16_comb(纯组合)—— 两个 FP16 相乘,结果 FP16,截断。
//   两个模块的组合逻辑相同;寄存版把 out / overflow / underflow 各打 1 拍,没有复位,没有 valid。
//   FP16:[15] 符号,[14:10] 指数(偏置 15),[9:0] 尾数。
//   · 任一操作数的指数域为 0(零或次正规数)→ 输出 16'd0(符号也清掉)。指数域全 1 不做特殊处理。
//   · 否则 {1, 尾数} × {1, 尾数} 得 22 位;最高位为 1 时指数多加 1。取最高 1 之后的 10 位,不舍入。
//   · 指数 = eA + eB − 15(乘积进位时 −14);≥ 31 → overflow,输出 {s, 5'd30, 10'h3ff};≤ 0 → underflow,输出 {s, 0, 0}。
//     overflow / underflow 只按指数算:输出因为操作数指数域为 0 被清成 0 的时候,两个标志仍按指数公式给值。
//   例化:寄存版 —— ops/elem/elem_dat2buf.v;
//         _comb 版 —— ops/conv 的 conv_post_bn_calc.v、conv_post_res_calc.v、
//         ops/gemm 的 gemm_gelu.v 和 DMA/gemm_int4_dequant.v、fpga/zcu102_psddr/sim_int4_dequant/s_int4_dequant_ref.v。
//   ops/conv/tb/fp16_stubs_for_int8_sim.v 里有 _comb 版的同名桩,改端口要一起改。

module common_fp_appx_fp16multfp16_out_fp16
(
    input             clk,       // 时钟
    input      [15:0] A,         // FP16 乘数 {s[15], e[14:10] 偏置 15, m[9:0]}
    input      [15:0] B,         // FP16 乘数
    output reg [15:0] out,       // A × B,FP16,截断;任一指数域为 0 时为 0;寄存 1 拍
    output reg        overflow,  // 结果指数 ≥ 31,out 已饱和;不看操作数是否为 0
    output reg        underflow  // 结果指数 ≤ 0,out 已清零;不看操作数是否为 0
);

    reg [15:0] result;
    reg [4:0]  expA, expB;
    reg [9:0]  manA, manB;
    reg [21:0] man_r;
    reg [6:0]  result_e;
    reg [9:0]  result_m;
    reg        result_s;
    reg        tp_overflow;
    reg        tp_underflow;

    always @(*) begin
        expA     = A[14:10];
        expB     = B[14:10];
        manA     = A[9:0];
        manB     = B[9:0];
        man_r    = ({1'b1, manA} * {1'b1, manB});

        result_e = man_r[21] ? (({2'b00, expA} + {2'b00, expB}) - 7'd14) :
                               (({2'b00, expA} + {2'b00, expB}) - 7'd15);                // exponent
        result_m = man_r[21] ? man_r[20-:10] : man_r[19-:10];     // mantissa

        result_s   = A[15] ^ B[15];                             // sign
        tp_overflow   = $signed(result_e) >= 31;
        tp_underflow  = $signed(result_e) <= 0;

        if ($signed(result_e) <= 0)
            result = {result_s , 5'd0 , 10'd0};               // if underflow,return 0
        else if ($signed(result_e) >= 31)
            result = {result_s , 5'd30 , 10'b11_1111_1111};   // if overflow,return fp16's max number: 65504
        else
            result = {result_s , result_e[4 : 0] , result_m};
    end

always @(posedge clk)
    if (expA == 0 || expB == 0)
        out <= 16'd0;
    else
        out <= result;

always @(posedge clk)
    begin
        overflow  <= tp_overflow;
        underflow <= tp_underflow;
    end
endmodule


module common_fp_appx_fp16multfp16_out_fp16_comb
(
    input      [15:0] A,         // FP16 乘数 {s[15], e[14:10] 偏置 15, m[9:0]}
    input      [15:0] B,         // FP16 乘数
    output reg [15:0] out,       // A × B,FP16,截断;任一指数域为 0 时为 0
    output reg        overflow,  // 结果指数 ≥ 31,out 已饱和;不看操作数是否为 0
    output reg        underflow  // 结果指数 ≤ 0,out 已清零;不看操作数是否为 0
    );
    reg [15:0] result;
    reg [4:0]  expA, expB;
    reg [9:0]  manA, manB;
    reg [21:0] man_r;
    reg [6:0]  result_e;
    reg [9:0]  result_m;
    reg        result_s;

    always @(*) begin
        expA     = A[14:10];
        expB     = B[14:10];
        manA     = A[9:0];
        manB     = B[9:0];
        man_r    = ({1'b1, manA} * {1'b1, manB});

        result_e = man_r[21] ? (({2'b00, expA} + {2'b00, expB}) - 7'd14) :
                               (({2'b00, expA} + {2'b00, expB}) - 7'd15);                // exponent
        result_m = man_r[21] ? man_r[20-:10] : man_r[19-:10];     // mantissa

        result_s   = A[15] ^ B[15];                             // sign
        overflow   = $signed(result_e) >= 31;
        underflow  = $signed(result_e) <= 0;

        if ($signed(result_e) <= 0)
            result = {result_s , 5'd0 , 10'd0};               // if underflow,return 0
        else if ($signed(result_e) >= 31)
            result = {result_s , 5'd30 , 10'b11_1111_1111};   // if overflow,return fp16's max number: 65504
        else
            result = {result_s , result_e[4 : 0] , result_m};
    end

always @(*)
    if (expA == 0 || expB == 0)
        out = 16'd0;
    else
        out = result;

endmodule
