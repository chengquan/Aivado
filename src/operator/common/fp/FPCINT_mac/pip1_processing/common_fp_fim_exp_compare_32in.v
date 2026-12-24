// common_fp_fim_exp_compare_32in —— 32 路指数比较:oexp_max = 最大指数,oshift 的第 k 段 = oexp_max − 第 k 路指数。
//   结果相对输入晚 1 拍:寄存器在下面两个 common_fp_fim_exp_compare_16in 里,本层是组合逻辑。
//   两个 16 路各管一半,一个 common_fp_exp_compare_unit_2in 在两个半区最大值之间再比一次;oshift = 半区内的差 + 半区之间的差。
//   由 common_fp_fim_exp_compare_tin(TIN==32)和 common_fp_fim_exp_compare_64in 例化。
//   与另外四个子库共用的 shared/common_fp_exp_compare_32in 相比只多一个往下传的 clk 口。
module common_fp_fim_exp_compare_32in #(parameter WIDTH = 5)(  // WIDTH:每个指数的位宽,由上层传入
    input                 clk,       // 时钟
    input  [WIDTH*32-1:0] iexp,      // 32 路指数,每路 WIDTH 位,第 0 路在低位
    output [WIDTH-1:0]    oexp_max,  // 32 路里最大的指数,比输入晚 1 拍
    output [WIDTH*32-1:0] oshift     // 每路 WIDTH 位:oexp_max − 该路指数(对阶右移量),比输入晚 1 拍
);
wire [WIDTH-1:0] shift [32-1 : 0];

genvar i;
generate
    for (i = 0 ; i < 32 ; i = i + 1) begin: shift_2D
        assign oshift[(WIDTH*i+(WIDTH-1)) : WIDTH*i] = shift[i];
    end
endgenerate

wire [WIDTH*16-1:0] iexp_0_15 = iexp[WIDTH*16-1 : 0];
wire [WIDTH*16-1:0] iexp_16_31 = iexp[WIDTH*32-1 : WIDTH*16];

wire [WIDTH*16-1:0] oshift_0_15;
wire [WIDTH*16-1:0] oshift_16_31;

wire [WIDTH-1:0] oshift_0_15_2D  [16-1 : 0];
wire [WIDTH-1:0] oshift_16_31_2D [16-1 : 0];

generate
    for (i = 0 ; i < 16 ; i = i + 1) begin: shift_0_15_2D
        assign oshift_0_15_2D[i] = oshift_0_15[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

generate
    for (i = 0 ; i < 16 ; i = i + 1) begin: shift_16_31_2D
        assign oshift_16_31_2D[i] = oshift_16_31[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

wire [WIDTH-1:0] oexp_max_0;
wire [WIDTH-1:0] oexp_max_1;

wire [WIDTH-1:0] max_shift_0;
wire [WIDTH-1:0] max_shift_1;

common_fp_fim_exp_compare_16in #(WIDTH) u_compare_16in_0(
    .clk      (clk),
    .iexp     (iexp_0_15),
    .oexp_max (oexp_max_0),
    .oshift   (oshift_0_15)
);

common_fp_fim_exp_compare_16in #(WIDTH) u_compare_16in_1(
    .clk      (clk),
    .iexp     (iexp_16_31),
    .oexp_max (oexp_max_1),
    .oshift   (oshift_16_31)
);

common_fp_exp_compare_unit_2in #(WIDTH) u_compare_2in_0(
            .iexp_0   (oexp_max_0),
            .iexp_1   (oexp_max_1),
            .oexp_max (oexp_max),
            .oshift_0 (max_shift_0),
            .oshift_1 (max_shift_1)
);

generate
    for (i = 0 ; i < 16 ; i = i + 1) begin: shift_o
        assign shift[i] = oshift_0_15_2D[i] + max_shift_0;
        assign shift[i+16] = oshift_16_31_2D[i] + max_shift_1;
    end
endgenerate

endmodule
