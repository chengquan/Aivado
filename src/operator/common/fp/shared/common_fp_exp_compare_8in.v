// common_fp_exp_compare_8in —— 8 路指数比较(纯组合):oexp_max = 最大指数,oshift 的第 k 段 = oexp_max − 第 k 路指数。
//   两个 common_fp_exp_compare_unit_4in 各管 4 路,一个 common_fp_exp_compare_unit_2in 在两个组内最大值之间再比一次;
//   某一路的 oshift = 组内的差 + 该组最大值到全局最大值的差。
//   由各子库的 *_exp_compare_Tout 在 TOUT==8 时例化。
//   FP16FP16_mac、Tout_FP16_acc、Tout_FP16_square_acc、Tout_FP20_acc 四个子库共用这一份。
//   FPCINT_mac 用自己的 common_fp_fim_exp_compare_8in:输出寄存 1 拍,合并两组用的也是 4 输入单元。
module common_fp_exp_compare_8in #(parameter WIDTH = 5)(  // WIDTH:每个指数的位宽,由上层传入
    input  [WIDTH*8-1:0] iexp,      // 8 路指数,每路 WIDTH 位,第 0 路在低位

    output [WIDTH-1:0]   oexp_max,  // 8 路里最大的指数
    output [WIDTH*8-1:0] oshift     // 每路 WIDTH 位:oexp_max − 该路指数(对阶右移量)
);

wire [WIDTH-1:0] exp   [8-1 : 0];
wire [WIDTH-1:0] shift [8-1 : 0];

genvar i;
generate
    for (i = 0 ; i < 8 ; i = i + 1) begin: exp_2D
        assign exp[i][WIDTH-1 : 0] = iexp[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

generate
    for (i = 0 ; i < 8 ; i = i + 1) begin: shift_2D
        assign oshift[(WIDTH*i+(WIDTH-1)) : WIDTH*i] = shift[i][WIDTH-1 : 0];
    end
endgenerate


wire [WIDTH-1:0] iexp_00 = exp[0];
wire [WIDTH-1:0] iexp_01 = exp[1];
wire [WIDTH-1:0] iexp_02 = exp[2];
wire [WIDTH-1:0] iexp_03 = exp[3];
wire [WIDTH-1:0] iexp_04 = exp[4];
wire [WIDTH-1:0] iexp_05 = exp[5];
wire [WIDTH-1:0] iexp_06 = exp[6];
wire [WIDTH-1:0] iexp_07 = exp[7];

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

wire [WIDTH-1:0] max_shift_0;
wire [WIDTH-1:0] max_shift_1;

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

common_fp_exp_compare_unit_2in #(WIDTH) u_compare_2in_0(
            .iexp_0   (exp_max_0),
            .iexp_1   (exp_max_1),
            .oexp_max (oexp_max),
            .oshift_0 (max_shift_0),
            .oshift_1 (max_shift_1)
);

assign shift[ 0] = shift_00 + max_shift_0;
assign shift[ 1] = shift_01 + max_shift_0;
assign shift[ 2] = shift_02 + max_shift_0;
assign shift[ 3] = shift_03 + max_shift_0;
assign shift[ 4] = shift_04 + max_shift_1;
assign shift[ 5] = shift_05 + max_shift_1;
assign shift[ 6] = shift_06 + max_shift_1;
assign shift[ 7] = shift_07 + max_shift_1;

endmodule
