// common_fp_exp_compare_unit_2in —— 2 输入指数比较单元(纯组合):
//   oexp_max = max(iexp_0, iexp_1);oshift_k = oexp_max − iexp_k(较大的那一路为 0)。
//   diff_01 = iexp_0 − iexp_1 − 1(多一位),最高位 compare_01 = (iexp_0 ≤ iexp_1);两路相等时选 iexp_1,两个 oshift 都是 0。
//   被多路指数比较(*exp_compare_*in)用来合并两个分组的最大值。
//   六个子库共用这一份。
module common_fp_exp_compare_unit_2in#(parameter WIDTH = 5)(  // WIDTH:每个指数的位宽,由上层传入
    input  [WIDTH-1:0] iexp_0,    // 第 0 路指数(无符号)
    input  [WIDTH-1:0] iexp_1,    // 第 1 路指数(无符号)
    output [WIDTH-1:0] oexp_max,  // 两路里较大的指数(相等时取 iexp_1)
    output [WIDTH-1:0] oshift_0,  // oexp_max − iexp_0,较大的那一路为 0
    output [WIDTH-1:0] oshift_1   // oexp_max − iexp_1,较大的那一路为 0
);

wire [WIDTH:0]   diff_01;      // different between iexp_0 and iexp_1
wire [WIDTH-1:0] inv_iexp_1;
wire             compare_01 = diff_01[WIDTH];
wire [WIDTH-1:0] pos_diff_01;  // postive of the diff_01

assign inv_iexp_1 = ~iexp_1;

assign diff_01 = {1'b0, iexp_0} + {1'b1, inv_iexp_1};

assign pos_diff_01 = compare_01 ? (~diff_01[WIDTH-1:0]) : (diff_01[WIDTH-1:0] + 1'b1);

assign oexp_max = compare_01 ? iexp_1 : iexp_0;

assign oshift_0 = compare_01 ? pos_diff_01 : 0;
assign oshift_1 = compare_01 ? 0           : pos_diff_01;
endmodule
