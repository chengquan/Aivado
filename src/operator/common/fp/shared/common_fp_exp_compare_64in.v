// common_fp_exp_compare_64in —— 64 路指数比较(纯组合):oexp_max = 最大指数,oshift 的第 k 段 = oexp_max − 第 k 路指数。
//   四个 common_fp_exp_compare_16in 各管 16 路,一个 common_fp_exp_compare_unit_4in 在四个区最大值之间再比一次;
//   某一路的 oshift = 区内的差 + 该区最大值到全局最大值的差。
//   只在各子库 *_exp_compare_Tout 的 TOUT==64 分支里例化;各 *_defines.vh 里 `Tout 的取值是 4 / 8 / 16 / 32,没有 64。
//   FP16FP16_mac、Tout_FP16_acc、Tout_FP16_square_acc、Tout_FP20_acc 四个子库共用这一份。
//   FPCINT_mac 用自己的 common_fp_fim_exp_compare_64in:结构不同(两个 32 路 + 一个 2 输入单元),带 clk。
module common_fp_exp_compare_64in #(parameter WIDTH = 5)(  // WIDTH:每个指数的位宽,由上层传入
    input  [WIDTH*64-1:0] iexp,      // 64 路指数,每路 WIDTH 位,第 0 路在低位
    output [WIDTH-1:0]    oexp_max,  // 64 路里最大的指数
    output [WIDTH*64-1:0] oshift     // 每路 WIDTH 位:oexp_max − 该路指数(对阶右移量)
);
wire [WIDTH-1:0] shift [63 : 0];

genvar i;
generate
    for (i = 0 ; i < 64 ; i = i + 1) begin: shift_2D
        assign oshift[(WIDTH*i+(WIDTH-1)) : WIDTH*i] = shift[i];
    end
endgenerate

wire [WIDTH*16-1:0] iexp_0_15 = iexp[WIDTH*16-1 : 0];
wire [WIDTH*16-1:0] iexp_16_31 = iexp[WIDTH*32-1 : WIDTH*16];
wire [WIDTH*16-1:0] iexp_32_47 = iexp[WIDTH*48-1 : WIDTH*32];
wire [WIDTH*16-1:0] iexp_48_63 = iexp[WIDTH*64-1 : WIDTH*48];

wire [WIDTH*16-1:0] oshift_0_15;
wire [WIDTH*16-1:0] oshift_16_31;
wire [WIDTH*16-1:0] oshift_32_47;
wire [WIDTH*16-1:0] oshift_48_63;

wire [WIDTH-1:0] oshift_0_15_2D  [15 : 0];
wire [WIDTH-1:0] oshift_16_31_2D [15 : 0];
wire [WIDTH-1:0] oshift_32_47_2D [15 : 0];
wire [WIDTH-1:0] oshift_48_63_2D [15 : 0];

generate
    for (i = 0 ; i < 16 ; i = i + 1) begin: shift_2D_shift
        assign oshift_0_15_2D[i] = oshift_0_15 [WIDTH*i +: WIDTH];
        assign oshift_16_31_2D[i] = oshift_16_31[WIDTH*i +: WIDTH];
        assign oshift_32_47_2D[i] = oshift_32_47[WIDTH*i +: WIDTH];
        assign oshift_48_63_2D[i] = oshift_48_63[WIDTH*i +: WIDTH];
    end
endgenerate

wire [WIDTH-1:0] oexp_max_0;
wire [WIDTH-1:0] oexp_max_1;
wire [WIDTH-1:0] oexp_max_2;
wire [WIDTH-1:0] oexp_max_3;

wire [WIDTH-1:0] max_shift_0;
wire [WIDTH-1:0] max_shift_1;
wire [WIDTH-1:0] max_shift_2;
wire [WIDTH-1:0] max_shift_3;

common_fp_exp_compare_16in #(WIDTH) u_compare_16in_0(
    .iexp     (iexp_0_15),
    .oexp_max (oexp_max_0),
    .oshift   (oshift_0_15)
);

common_fp_exp_compare_16in #(WIDTH) u_compare_16in_1(
    .iexp     (iexp_16_31),
    .oexp_max (oexp_max_1),
    .oshift   (oshift_16_31)
);

common_fp_exp_compare_16in #(WIDTH) u_compare_16in_2(
    .iexp     (iexp_32_47),
    .oexp_max (oexp_max_2),
    .oshift   (oshift_32_47)
);

common_fp_exp_compare_16in #(WIDTH) u_compare_16in_3(
    .iexp     (iexp_48_63),
    .oexp_max (oexp_max_3),
    .oshift   (oshift_48_63)
);

common_fp_exp_compare_unit_4in #(WIDTH)u_compare_0(
    .iexp_0   (oexp_max_0),
    .iexp_1   (oexp_max_1),
    .iexp_2   (oexp_max_2),
    .iexp_3   (oexp_max_3),
    .oexp_max (oexp_max),
    .oshift_0 (max_shift_0),
    .oshift_1 (max_shift_1),
    .oshift_2 (max_shift_2),
    .oshift_3 (max_shift_3)
);

generate
    for (i = 0 ; i < 16 ; i = i + 1) begin: shift_o
        assign shift[i] = oshift_0_15_2D[i]  + max_shift_0;
        assign shift[i+16] = oshift_16_31_2D[i] + max_shift_1;
        assign shift[i+32] = oshift_32_47_2D[i] + max_shift_2;
        assign shift[i+48] = oshift_48_63_2D[i] + max_shift_3;
    end
endgenerate

endmodule
