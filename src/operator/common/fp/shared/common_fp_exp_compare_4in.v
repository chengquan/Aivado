// common_fp_exp_compare_4in —— 4 路指数比较(纯组合):oexp_max = 最大指数,oshift 的第 k 段 = oexp_max − 第 k 路指数。
//   就是一个 common_fp_exp_compare_unit_4in,外面包了总线的拆和拼;iexp / oshift 是 4 段 WIDTH 位拼成的总线,第 0 路在低位。
//   由各子库的 *_exp_compare_Tout 在 TOUT==4 时例化。
//   FP16FP16_mac、Tout_FP16_acc、Tout_FP16_square_acc、Tout_FP20_acc 四个子库共用这一份。
//   FP16FP16_mac_21ACC 用自己的 common_fp_ffm_21acc_exp_compare_4in(给 21 路比较用):写法不同、功能相同。
module common_fp_exp_compare_4in #(parameter WIDTH = 5)(  // WIDTH:每个指数的位宽,由上层传入
    input  [WIDTH*4-1:0] iexp,      // 4 路指数,每路 WIDTH 位,第 0 路在低位

    output [WIDTH-1:0]   oexp_max,  // 4 路里最大的指数
    output [WIDTH*4-1:0] oshift     // 每路 WIDTH 位:oexp_max − 该路指数(对阶右移量)
);

wire [WIDTH-1:0] exp   [4-1 : 0];
wire [WIDTH-1:0] shift [4-1 : 0];

genvar i;
generate
    for (i = 0 ; i < 4 ; i = i + 1) begin: exp_2D
        assign exp[i][WIDTH-1 : 0] = iexp[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

generate
    for (i = 0 ; i < 4 ; i = i + 1) begin: shift_2D
        assign oshift[(WIDTH*i+(WIDTH-1)) : WIDTH*i] = shift[i][WIDTH-1 : 0];
    end
endgenerate


wire [WIDTH-1:0] iexp_00 = exp[0];
wire [WIDTH-1:0] iexp_01 = exp[1];
wire [WIDTH-1:0] iexp_02 = exp[2];
wire [WIDTH-1:0] iexp_03 = exp[3];


wire [WIDTH-1:0] shift_00;
wire [WIDTH-1:0] shift_01;
wire [WIDTH-1:0] shift_02;
wire [WIDTH-1:0] shift_03;

common_fp_exp_compare_unit_4in #(WIDTH)u_compare_0(
   .iexp_0 (iexp_00),
    .iexp_1   (iexp_01),
    .iexp_2   (iexp_02),
    .iexp_3   (iexp_03),
    .oexp_max (oexp_max),
    .oshift_0 (shift_00),
    .oshift_1 (shift_01),
    .oshift_2 (shift_02),
    .oshift_3 (shift_03)
);

assign shift[ 0] = shift_00;
assign shift[ 1] = shift_01;
assign shift[ 2] = shift_02;
assign shift[ 3] = shift_03;

endmodule
