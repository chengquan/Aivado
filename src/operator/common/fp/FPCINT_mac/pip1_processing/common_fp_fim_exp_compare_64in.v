// common_fp_fim_exp_compare_64in —— 64 路指数比较:oexp_max = 最大指数,oshift 的第 k 段 = oexp_max − 第 k 路指数。
//   结果相对输入晚 1 拍(寄存器在最底层的 common_fp_fim_exp_compare_16in 里,本层是组合逻辑)。
//   两个 common_fp_fim_exp_compare_32in 各管一半,一个 common_fp_exp_compare_unit_2in 在两个半区最大值之间再比一次。
//   由 common_fp_fim_exp_compare_tin(TIN==64)和 common_fp_fim_exp_compare_128in 例化。
//   另外四个子库共用的 shared/common_fp_exp_compare_64in 是另一种拆法(四个 16 路 + 一个 4 输入单元),纯组合。
module common_fp_fim_exp_compare_64in #(parameter WIDTH = 5)(  // WIDTH:每个指数的位宽,由上层传入
    input                 clk,       // 时钟
    input  [WIDTH*64-1:0] iexp,      // 64 路指数,每路 WIDTH 位,第 0 路在低位
    output [WIDTH-1:0]    oexp_max,  // 64 路里最大的指数,比输入晚 1 拍
    output [WIDTH*64-1:0] oshift     // 每路 WIDTH 位:oexp_max − 该路指数(对阶右移量),比输入晚 1 拍
);
wire [WIDTH-1:0] shift [63 : 0];

genvar i;
generate
    for (i = 0 ; i < 64 ; i = i + 1) begin: shift_2D
        assign oshift[(WIDTH*i+(WIDTH-1)) : WIDTH*i] = shift[i];
    end
endgenerate

wire [WIDTH*32-1:0] iexp_0_31 = iexp[WIDTH*32-1 : 0];
wire [WIDTH*32-1:0] iexp_32_63 = iexp[WIDTH*64-1 : WIDTH*32];

wire [WIDTH*32-1:0] oshift_0_31;
wire [WIDTH*32-1:0] oshift_32_63;

wire [WIDTH-1:0] oshift_0_31_2D [31 : 0];
wire [WIDTH-1:0] oshift_32_63_2D [31 : 0];

generate
    for (i = 0 ; i < 32 ; i = i + 1) begin: shift_0_31_2D
        assign oshift_0_31_2D[i] = oshift_0_31[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

generate
    for (i = 0 ; i < 32 ; i = i + 1) begin: shift_32_63_2D
        assign oshift_32_63_2D[i] = oshift_32_63[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

wire [WIDTH-1:0] oexp_max_0;
wire [WIDTH-1:0] oexp_max_1;

wire [WIDTH-1:0] max_shift_0;
wire [WIDTH-1:0] max_shift_1;

common_fp_fim_exp_compare_32in #(WIDTH) u_compare_32in_0(
    .clk      (clk),
    .iexp     (iexp_0_31),
    .oexp_max (oexp_max_0),
    .oshift   (oshift_0_31)
);

common_fp_fim_exp_compare_32in #(WIDTH) u_compare_32in_1(
    .clk      (clk),
    .iexp     (iexp_32_63),
    .oexp_max (oexp_max_1),
    .oshift   (oshift_32_63)
);

common_fp_exp_compare_unit_2in #(WIDTH) u_compare_2in_0(
            .iexp_0   (oexp_max_0),
            .iexp_1   (oexp_max_1),
            .oexp_max (oexp_max),
            .oshift_0 (max_shift_0),
            .oshift_1 (max_shift_1)
);

generate
    for (i = 0 ; i < 32 ; i = i + 1) begin: shift_o
        assign shift[i] = oshift_0_31_2D[i] + max_shift_0;
        assign shift[i+32] = oshift_32_63_2D[i] + max_shift_1;
    end
endgenerate

endmodule
