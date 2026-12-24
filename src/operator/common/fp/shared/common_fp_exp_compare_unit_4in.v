// common_fp_exp_compare_unit_4in ——
//   4 输入指数比较单元(纯组合):oexp_max = 四个指数里的最大值,oshift_k = oexp_max − iexp_k。
//   先算六对两两之差:diff_ab = iexp_a − iexp_b − 1(多一位),最高位 compare_ab = (iexp_a ≤ iexp_b),
//   pos_diff_ab = |iexp_a − iexp_b|;再由 common_fp_compare_logic_4in(实例 u_cl)按 {compare_01, compare_12, compare_23, compare_30}
//   选出最大的一路和另外三路到它的差。
//   六个子库共用这一份。
module common_fp_exp_compare_unit_4in#(parameter WIDTH = 5)(
    input [WIDTH-1:0] iexp_0,  // 第 0 路指数(无符号)
     input  [WIDTH-1:0] iexp_1,    // 第 1 路指数(无符号)
     input  [WIDTH-1:0] iexp_2,    // 第 2 路指数(无符号)
     input  [WIDTH-1:0] iexp_3,    // 第 3 路指数(无符号)
     output [WIDTH-1:0] oexp_max,  // 四路里最大的指数
     output [WIDTH-1:0] oshift_0,  // oexp_max − iexp_0,最大的那一路为 0
     output [WIDTH-1:0] oshift_1,  // oexp_max − iexp_1,最大的那一路为 0
     output [WIDTH-1:0] oshift_2,  // oexp_max − iexp_2,最大的那一路为 0
     output [WIDTH-1:0] oshift_3   // oexp_max − iexp_3,最大的那一路为 0
);
wire [WIDTH:0] diff_01;  // different between iexp_0 and iexp_1
wire [WIDTH:0] diff_12;
wire [WIDTH:0] diff_23;
wire [WIDTH:0] diff_30;
wire [WIDTH:0] diff_02;
wire [WIDTH:0] diff_13;

wire [WIDTH-1:0] inv_iexp_0;
wire [WIDTH-1:0] inv_iexp_1;
wire [WIDTH-1:0] inv_iexp_2;
wire [WIDTH-1:0] inv_iexp_3;

assign inv_iexp_0 = ~iexp_0;
assign inv_iexp_1 = ~iexp_1;
assign inv_iexp_2 = ~iexp_2;
assign inv_iexp_3 = ~iexp_3;

assign diff_01 = {1'b0, iexp_0} + {1'b1, inv_iexp_1};
assign diff_12 = {1'b0, iexp_1} + {1'b1, inv_iexp_2};
assign diff_23 = {1'b0, iexp_2} + {1'b1, inv_iexp_3};
assign diff_30 = {1'b0, iexp_3} + {1'b1, inv_iexp_0};
assign diff_02 = {1'b0, iexp_0} + {1'b1, inv_iexp_2};
assign diff_13 = {1'b0, iexp_1} + {1'b1, inv_iexp_3};

wire compare_01 = diff_01[WIDTH];
wire compare_12 = diff_12[WIDTH];
wire compare_23 = diff_23[WIDTH];
wire compare_30 = diff_30[WIDTH];
wire compare_02 = diff_02[WIDTH];
wire compare_13 = diff_13[WIDTH];

wire [WIDTH-1:0] pos_diff_01;  // postive of the diff_01
wire [WIDTH-1:0] pos_diff_12;
wire [WIDTH-1:0] pos_diff_23;
wire [WIDTH-1:0] pos_diff_30;
wire [WIDTH-1:0] pos_diff_02;
wire [WIDTH-1:0] pos_diff_13;

assign pos_diff_01 = compare_01 ? (~diff_01[WIDTH-1:0]) : (diff_01[WIDTH-1:0] + 1'b1);
assign pos_diff_12 = compare_12 ? (~diff_12[WIDTH-1:0]) : (diff_12[WIDTH-1:0] + 1'b1);
assign pos_diff_23 = compare_23 ? (~diff_23[WIDTH-1:0]) : (diff_23[WIDTH-1:0] + 1'b1);
assign pos_diff_30 = compare_30 ? (~diff_30[WIDTH-1:0]) : (diff_30[WIDTH-1:0] + 1'b1);
assign pos_diff_02 = compare_02 ? (~diff_02[WIDTH-1:0]) : (diff_02[WIDTH-1:0] + 1'b1);
assign pos_diff_13 = compare_13 ? (~diff_13[WIDTH-1:0]) : (diff_13[WIDTH-1:0] + 1'b1);

wire [3:0] compare = {compare_01, compare_12, compare_23, compare_30};
common_fp_compare_logic_4in #(WIDTH) u_cl(
.compare     (compare),
.iexp_0      (iexp_0),
.iexp_1      (iexp_1),
.iexp_2      (iexp_2),
.iexp_3      (iexp_3),
.pos_diff_01 (pos_diff_01),
.pos_diff_12 (pos_diff_12),
.pos_diff_23 (pos_diff_23),
.pos_diff_30 (pos_diff_30),
.pos_diff_02 (pos_diff_02),
.pos_diff_13 (pos_diff_13),
.compare_02  (compare_02),
.compare_13  (compare_13),
.oexp_max    (oexp_max),
.oshift_0    (oshift_0),
.oshift_1    (oshift_1),
.oshift_2    (oshift_2),
.oshift_3    (oshift_3)
);


endmodule
