// common_fp_compare_logic_4in —— common_fp_exp_compare_unit_4in 的选择逻辑(纯组合),由它例化(实例 u_cl)。
//   输入:compare = {compare_01, compare_12, compare_23, compare_30},每一位 compare_ab = (iexp_a ≤ iexp_b);
//         compare_02 / compare_13 是两条对角线的比较,只在环上四位定不出最大值的两种情况(4'b0101、4'b1010)里用;
//         pos_diff_ab = |iexp_a − iexp_b|。
//   输出:oexp_max = 四路里的最大值,oshift_k = oexp_max − iexp_k(最大的那一路为 0)。
//   四路全相等时 compare = 4'b1111,走 default,四个 oshift 都是 0。
//   六个子库共用这一份。
module common_fp_compare_logic_4in #(parameter WIDTH = 5)(  // WIDTH:每个指数的位宽,由上层传入
input      [3:0]       compare,      // {compare_01, compare_12, compare_23, compare_30},每位 = (前一路 ≤ 后一路)
input      [WIDTH-1:0] iexp_0,       // 第 0 路指数(无符号)
input      [WIDTH-1:0] iexp_1,       // 第 1 路指数(无符号)
input      [WIDTH-1:0] iexp_2,       // 第 2 路指数(无符号)
input      [WIDTH-1:0] iexp_3,       // 第 3 路指数(无符号)
input      [WIDTH-1:0] pos_diff_01,  // |iexp_0 − iexp_1|
input      [WIDTH-1:0] pos_diff_12,  // |iexp_1 − iexp_2|
input      [WIDTH-1:0] pos_diff_23,  // |iexp_2 − iexp_3|
input      [WIDTH-1:0] pos_diff_30,  // |iexp_3 − iexp_0|
input      [WIDTH-1:0] pos_diff_02,  // |iexp_0 − iexp_2|
input      [WIDTH-1:0] pos_diff_13,  // |iexp_1 − iexp_3|
input                  compare_02,   // (iexp_0 ≤ iexp_2),只在环上四位定不出最大值时用
input                  compare_13,   // (iexp_1 ≤ iexp_3),只在环上四位定不出最大值时用
output reg [WIDTH-1:0] oexp_max,     // 四路里最大的指数
output reg [WIDTH-1:0] oshift_0,     // oexp_max − iexp_0,最大的那一路为 0
output reg [WIDTH-1:0] oshift_1,     // oexp_max − iexp_1,最大的那一路为 0
output reg [WIDTH-1:0] oshift_2,     // oexp_max − iexp_2,最大的那一路为 0
output reg [WIDTH-1:0] oshift_3      // oexp_max − iexp_3,最大的那一路为 0
);
always @(*) begin
    case (compare)
         4'b0000: begin
              oexp_max = iexp_0; // 到不了:要求 0>1>2>3>0;四路全相等走 default
                oshift_0 = 0;
                oshift_1 = 0;
                oshift_2 = 0;
                oshift_3 = 0;
          end
          4'b0001: begin
              oexp_max = iexp_0;
                oshift_0 = 0;
                oshift_1 = pos_diff_01;
                oshift_2 = pos_diff_02;
                oshift_3 = pos_diff_30;
          end
          4'b0010: begin
              oexp_max = iexp_3;
                oshift_0 = pos_diff_30;
                oshift_1 = pos_diff_13;
                oshift_2 = pos_diff_23;
                oshift_3 = 0;
          end
          4'b0011: begin
              oexp_max = iexp_0;
                oshift_0 = 0;
                oshift_1 = pos_diff_01;
                oshift_2 = pos_diff_02;
                oshift_3 = pos_diff_30;
          end
          4'b0100: begin
              oexp_max = iexp_2;
                oshift_0 = pos_diff_02;
                oshift_1 = pos_diff_12;
                oshift_2 = 0;
                oshift_3 = pos_diff_23;
          end
          4'b0101: begin
              oexp_max = compare_02 ? iexp_2      : iexp_0      ;
                oshift_0 = compare_02 ? pos_diff_02 : 0           ;
                oshift_1 = compare_02 ? pos_diff_12 : pos_diff_01 ;
                oshift_2 = compare_02 ? 0           : pos_diff_02 ;
                oshift_3 = compare_02 ? pos_diff_23 : pos_diff_30 ;
          end
          4'b0110: begin
              oexp_max = iexp_3;
                oshift_0 = pos_diff_30;
                oshift_1 = pos_diff_13;
                oshift_2 = pos_diff_23;
                oshift_3 = 0;
          end
          4'b0111: begin
              oexp_max = iexp_0;
                oshift_0 = 0;
                oshift_1 = pos_diff_01;
                oshift_2 = pos_diff_02;
                oshift_3 = pos_diff_30;
          end
          4'b1000: begin
              oexp_max = iexp_1;
                oshift_0 = pos_diff_01;
                oshift_1 = 0;
                oshift_2 = pos_diff_12;
                oshift_3 = pos_diff_13;
          end
          4'b1001: begin
              oexp_max = iexp_1;
                oshift_0 = pos_diff_01;
                oshift_1 = 0;
                oshift_2 = pos_diff_12;
                oshift_3 = pos_diff_13;
          end
          4'b1010: begin
              oexp_max = compare_13 ? iexp_3      : iexp_1      ;
                oshift_0 = compare_13 ? pos_diff_30 : pos_diff_01 ;
                oshift_1 = compare_13 ? pos_diff_13 : 0           ;
                oshift_2 = compare_13 ? pos_diff_23 : pos_diff_12 ;
                oshift_3 = compare_13 ? 0           : pos_diff_13 ;
          end
          4'b1011: begin
              oexp_max = iexp_1;
                oshift_0 = pos_diff_01;
                oshift_1 = 0;
                oshift_2 = pos_diff_12;
                oshift_3 = pos_diff_13;
          end
          4'b1100: begin
              oexp_max = iexp_2;
                oshift_0 = pos_diff_02;
                oshift_1 = pos_diff_12;
                oshift_2 = 0;
                oshift_3 = pos_diff_23;
          end
          4'b1101: begin
              oexp_max = iexp_2;
                oshift_0 = pos_diff_02;
                oshift_1 = pos_diff_12;
                oshift_2 = 0;
                oshift_3 = pos_diff_23;
          end
          4'b1110: begin
              oexp_max = iexp_3;
                oshift_0 = pos_diff_30;
                oshift_1 = pos_diff_13;
                oshift_2 = pos_diff_23;
                oshift_3 = 0;
          end
          default: begin
              oexp_max = iexp_0;
                oshift_0 = 0;
                oshift_1 = 0;
                oshift_2 = 0;
                oshift_3 = 0;
          end
     endcase
end
endmodule
