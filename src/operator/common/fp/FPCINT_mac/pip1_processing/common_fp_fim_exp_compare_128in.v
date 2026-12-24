// common_fp_fim_exp_compare_128in —— 128 路指数比较:oexp_max = 最大指数,oshift 的第 k 段 = oexp_max − 第 k 路指数。
//   结果相对输入晚 1 拍(寄存器在最底层的 common_fp_fim_exp_compare_16in 里,本层是组合逻辑)。
//   两个 common_fp_fim_exp_compare_64in 各管一半,一个 common_fp_exp_compare_unit_2in 在两个半区最大值之间再比一次。
//   只在 common_fp_fim_exp_compare_tin 的 TIN==128 分支里例化;各 *_defines.vh 里 `base_Tin 的取值是 8 / 16 / 32 / 64,没有 128。
module common_fp_fim_exp_compare_128in #(parameter WIDTH = 5)(  // WIDTH:每个指数的位宽,由上层传入
    input                  clk,       // 时钟
    input  [WIDTH*128-1:0] iexp,      // 128 路指数,每路 WIDTH 位,第 0 路在低位
    output [WIDTH-1:0]     oexp_max,  // 128 路里最大的指数,比输入晚 1 拍
    output [WIDTH*128-1:0] oshift     // 每路 WIDTH 位:oexp_max − 该路指数(对阶右移量),比输入晚 1 拍
);
wire [WIDTH-1:0] shift [128-1 : 0];

genvar i;
generate
    for (i = 0 ; i < 128 ; i = i + 1) begin: shift_2D
        assign oshift[(WIDTH*i+(WIDTH-1)) : WIDTH*i] = shift[i];
    end
endgenerate

wire [WIDTH*64-1:0] iexp_0_63 = iexp[WIDTH*64-1 : 0];
wire [WIDTH*64-1:0] iexp_64_127 = iexp[WIDTH*128-1 : WIDTH*64];

wire [WIDTH*64-1:0] oshift_0_63;
wire [WIDTH*64-1:0] oshift_64_127;

wire [WIDTH-1:0] oshift_0_63_2D [64-1 : 0];
wire [WIDTH-1:0] oshift_64_127_2D [64-1 : 0];

generate
    // 下面两个 generate 标签(shift_0_31_2D / shift_32_63_2D)沿用了 64 路那份的名字;这里拆的是第 0..63 路和第 64..127 路。
    for (i = 0 ; i < 64 ; i = i + 1) begin: shift_0_31_2D
        assign oshift_0_63_2D[i] = oshift_0_63[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

generate
    for (i = 0 ; i < 64 ; i = i + 1) begin: shift_32_63_2D
        assign oshift_64_127_2D[i] = oshift_64_127[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

wire [WIDTH-1:0] oexp_max_0;
wire [WIDTH-1:0] oexp_max_1;

wire [WIDTH-1:0] max_shift_0;
wire [WIDTH-1:0] max_shift_1;

common_fp_fim_exp_compare_64in #(WIDTH) u_compare_64in_0(
    .clk      (clk),
    .iexp     (iexp_0_63),
    .oexp_max (oexp_max_0),
    .oshift   (oshift_0_63)
);

common_fp_fim_exp_compare_64in #(WIDTH) u_compare_64in_1(
    .clk      (clk),
    .iexp     (iexp_64_127),
    .oexp_max (oexp_max_1),
    .oshift   (oshift_64_127)
);

common_fp_exp_compare_unit_2in #(WIDTH) u_compare_2in_0(
            .iexp_0   (oexp_max_0),
            .iexp_1   (oexp_max_1),
            .oexp_max (oexp_max),
            .oshift_0 (max_shift_0),
            .oshift_1 (max_shift_1)
);

generate
    for (i = 0 ; i < 64 ; i = i + 1) begin: shift_o
        assign shift[i] = oshift_0_63_2D[i] + max_shift_0;
        assign shift[i+64] = oshift_64_127_2D[i] + max_shift_1;
    end
endgenerate

endmodule
