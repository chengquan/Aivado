// common_fp_exp_compare_16in —— 16 路指数比较(纯组合):
//   oexp_max = 最大指数,oshift 的第 k 段 = oexp_max − 第 k 路指数(对阶时该路的右移量)。iexp / oshift 的第 0 路在低位。
//   四个 common_fp_exp_compare_unit_4in 各管 4 路,第五个在四个组内最大值之间再比一次;
//   某一路的 oshift = 组内的差 + 该组最大值到全局最大值的差。
//   FP16FP16_mac、FP16FP16_mac_21ACC、Tout_FP16_acc、Tout_FP16_square_acc、Tout_FP20_acc 五个子库直接用;
//   FPCINT_mac 的寄存版 common_fp_fim_exp_compare_16in 是它外面包一级寄存器。
//   上一层:common_fp_exp_compare_32in / 64in、各子库按路数选择的那一层(*_exp_compare_Tout)、21 路比较。
module common_fp_exp_compare_16in #(parameter WIDTH = 5)(
    input      [WIDTH*16-1:0] iexp,      // 16 路指数,每路 WIDTH 位,第 0 路在低位

    output reg [WIDTH-1:0]    oexp_max,  // 16 路里最大的指数
    output reg [WIDTH*16-1:0] oshift     // 每路 WIDTH 位:oexp_max − 该路指数(对阶右移量)
);

wire [WIDTH-1:0]    exp   [16-1 : 0];
wire [WIDTH-1:0]    shift [16-1 : 0];
wire [WIDTH-1:0]    oexp_max_tmp;
wire [WIDTH*16-1:0] oshift_tmp;
genvar i;
generate
    for (i = 0 ; i < 16 ; i = i + 1) begin: exp_2D
        assign exp[i][WIDTH-1 : 0] = iexp[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

generate
    for (i = 0 ; i < 16 ; i = i + 1) begin: shift_2D
        assign oshift_tmp[(WIDTH*i+(WIDTH-1)) : WIDTH*i] = shift[i][WIDTH-1 : 0];
    end
endgenerate

always @(*)
begin
    oexp_max = oexp_max_tmp;
    oshift   = oshift_tmp;
end

wire [WIDTH-1:0] iexp_00 = exp[0];
wire [WIDTH-1:0] iexp_01 = exp[1];
wire [WIDTH-1:0] iexp_02 = exp[2];
wire [WIDTH-1:0] iexp_03 = exp[3];
wire [WIDTH-1:0] iexp_04 = exp[4];
wire [WIDTH-1:0] iexp_05 = exp[5];
wire [WIDTH-1:0] iexp_06 = exp[6];
wire [WIDTH-1:0] iexp_07 = exp[7];
wire [WIDTH-1:0] iexp_08 = exp[8];
wire [WIDTH-1:0] iexp_09 = exp[9];
wire [WIDTH-1:0] iexp_10 = exp[10];
wire [WIDTH-1:0] iexp_11 = exp[11];
wire [WIDTH-1:0] iexp_12 = exp[12];
wire [WIDTH-1:0] iexp_13 = exp[13];
wire [WIDTH-1:0] iexp_14 = exp[14];
wire [WIDTH-1:0] iexp_15 = exp[15];

wire [WIDTH-1:0] shift_00;
wire [WIDTH-1:0] shift_01;
wire [WIDTH-1:0] shift_02;
wire [WIDTH-1:0] shift_03;
wire [WIDTH-1:0] exp_max_0;

wire [WIDTH-1:0] shift_04;
wire [WIDTH-1:0] shift_05;
wire [WIDTH-1:0] shift_06;
wire [WIDTH-1:0] shift_07;
wire [WIDTH-1:0] exp_max_1;

wire [WIDTH-1:0] shift_08;
wire [WIDTH-1:0] shift_09;
wire [WIDTH-1:0] shift_10;
wire [WIDTH-1:0] shift_11;
wire [WIDTH-1:0] exp_max_2;

wire [WIDTH-1:0] shift_12;
wire [WIDTH-1:0] shift_13;
wire [WIDTH-1:0] shift_14;
wire [WIDTH-1:0] shift_15;
wire [WIDTH-1:0] exp_max_3;

wire [WIDTH-1:0] max_shift_0;
wire [WIDTH-1:0] max_shift_1;
wire [WIDTH-1:0] max_shift_2;
wire [WIDTH-1:0] max_shift_3;

common_fp_exp_compare_unit_4in #(WIDTH)u_compare_0(
   .iexp_0 (iexp_00),
    .iexp_1   (iexp_01),
    .iexp_2   (iexp_02),
    .iexp_3   (iexp_03),
    .oexp_max (exp_max_0),
    .oshift_0 (shift_00),
    .oshift_1 (shift_01),
    .oshift_2 (shift_02),
    .oshift_3 (shift_03)
);


common_fp_exp_compare_unit_4in #(WIDTH)u_compare_1(
   .iexp_0 (iexp_04),
    .iexp_1   (iexp_05),
    .iexp_2   (iexp_06),
    .iexp_3   (iexp_07),
    .oexp_max (exp_max_1),
    .oshift_0 (shift_04),
    .oshift_1 (shift_05),
    .oshift_2 (shift_06),
    .oshift_3 (shift_07)
);

common_fp_exp_compare_unit_4in #(WIDTH)u_compare_2(
   .iexp_0 (iexp_08),
    .iexp_1   (iexp_09),
    .iexp_2   (iexp_10),
    .iexp_3   (iexp_11),
    .oexp_max (exp_max_2),
    .oshift_0 (shift_08),
    .oshift_1 (shift_09),
    .oshift_2 (shift_10),
    .oshift_3 (shift_11)
);


common_fp_exp_compare_unit_4in #(WIDTH)u_compare_3(
   .iexp_0 (iexp_12),
    .iexp_1   (iexp_13),
    .iexp_2   (iexp_14),
    .iexp_3   (iexp_15),
    .oexp_max (exp_max_3),
    .oshift_0 (shift_12),
    .oshift_1 (shift_13),
    .oshift_2 (shift_14),
    .oshift_3 (shift_15)
);

common_fp_exp_compare_unit_4in #(WIDTH)u_compare_4(
   .iexp_0 (exp_max_0),
    .iexp_1   (exp_max_1),
    .iexp_2   (exp_max_2),
    .iexp_3   (exp_max_3),
    .oexp_max (oexp_max_tmp),
    .oshift_0 (max_shift_0),
    .oshift_1 (max_shift_1),
    .oshift_2 (max_shift_2),
    .oshift_3 (max_shift_3)
);

assign shift[ 0] = shift_00 + max_shift_0;
assign shift[ 1] = shift_01 + max_shift_0;
assign shift[ 2] = shift_02 + max_shift_0;
assign shift[ 3] = shift_03 + max_shift_0;
assign shift[ 4] = shift_04 + max_shift_1;
assign shift[ 5] = shift_05 + max_shift_1;
assign shift[ 6] = shift_06 + max_shift_1;
assign shift[ 7] = shift_07 + max_shift_1;
assign shift[ 8] = shift_08 + max_shift_2;
assign shift[ 9] = shift_09 + max_shift_2;
assign shift[10] = shift_10 + max_shift_2;
assign shift[11] = shift_11 + max_shift_2;
assign shift[12] = shift_12 + max_shift_3;
assign shift[13] = shift_13 + max_shift_3;
assign shift[14] = shift_14 + max_shift_3;
assign shift[15] = shift_15 + max_shift_3;

endmodule
