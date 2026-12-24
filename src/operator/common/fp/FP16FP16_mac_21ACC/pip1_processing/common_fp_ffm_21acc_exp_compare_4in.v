// common_fp_ffm_21acc_exp_compare_4in —— 4 路指数比较(纯组合):oexp_max = 最大指数,oshift 的第 k 段 = oexp_max − 第 k 路指数。
//   就是一个 common_fp_exp_compare_unit_4in,外面包了总线的拆和拼。
//   由 common_fp_ffm_21acc_exp_compare_21in 例化(管第 16..19 路)。
//   另外四个子库共用的 shared/common_fp_exp_compare_4in 功能相同,写法不同(线名、实例名)。
module common_fp_ffm_21acc_exp_compare_4in#(parameter WIDTH = 5)(  // WIDTH:每个指数的位宽,由上层传入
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

wire [WIDTH-1:0] iexp_0 = exp[0];
wire [WIDTH-1:0] iexp_1 = exp[1];
wire [WIDTH-1:0] iexp_2 = exp[2];
wire [WIDTH-1:0] iexp_3 = exp[3];
wire [WIDTH-1:0] shift_0;
wire [WIDTH-1:0] shift_1;
wire [WIDTH-1:0] shift_2;
wire [WIDTH-1:0] shift_3;

assign shift[ 0] = shift_0;
assign shift[ 1] = shift_1;
assign shift[ 2] = shift_2;
assign shift[ 3] = shift_3;

common_fp_exp_compare_unit_4in #(WIDTH)u_compare(
   .iexp_0 (iexp_0),
    .iexp_1   (iexp_1),
    .iexp_2   (iexp_2),
    .iexp_3   (iexp_3),
    .oexp_max (oexp_max),
    .oshift_0 (shift_0),
    .oshift_1 (shift_1),
    .oshift_2 (shift_2),
    .oshift_3 (shift_3)
);
endmodule
