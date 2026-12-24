// common_fp_fim_exp_compare_8in —— 8 路指数比较,输出寄存 1 拍:oexp_max = 最大指数,oshift 的第 k 段 = oexp_max − 第 k 路指数。
//   结构镜像 common_fp_fim_exp_compare_16in:2 组 ×4 输入的局部 max+shift,再用 1 个 4in 单元
//   合并 2 个组 max(未用的两路喂同值,不影响 max;只取 oshift_0/1)。
//   由 common_fp_fim_exp_compare_tin 在 TIN==8 时例化。另外四个子库共用的 shared/common_fp_exp_compare_8in 是纯组合的,合并两组用 2 输入单元。
//   common_fp_fim_exp_compare_tin 必须有 TIN==8 分支:没有的话 base_Tin=8 时最大指数(exp_max_o)悬空=0
//   → FP20 指数下溢 → conv 输出≈0。
module common_fp_fim_exp_compare_8in #(parameter WIDTH = 5)(  // WIDTH:每个指数的位宽,由上层传入
    input                    clk,       // 时钟
    input      [WIDTH*8-1:0] iexp,      // 8 路指数,每路 WIDTH 位,第 0 路在低位

    output reg [WIDTH-1:0]   oexp_max,  // 8 路里最大的指数,寄存 1 拍
    output reg [WIDTH*8-1:0] oshift     // 每路 WIDTH 位:oexp_max − 该路指数(对阶右移量),寄存 1 拍
);

wire [WIDTH-1:0]   exp   [8-1 : 0];
wire [WIDTH-1:0]   shift [8-1 : 0];
wire [WIDTH-1:0]   oexp_max_tmp;
wire [WIDTH*8-1:0] oshift_tmp;
genvar i;
generate
    for (i = 0 ; i < 8 ; i = i + 1) begin: exp_2D
        assign exp[i][WIDTH-1 : 0] = iexp[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

generate
    for (i = 0 ; i < 8 ; i = i + 1) begin: shift_2D
        assign oshift_tmp[(WIDTH*i+(WIDTH-1)) : WIDTH*i] = shift[i][WIDTH-1 : 0];
    end
endgenerate

always @(posedge clk)
begin
    oexp_max <= oexp_max_tmp;
    oshift   <= oshift_tmp;
end

wire [WIDTH-1:0] iexp_00 = exp[0];
wire [WIDTH-1:0] iexp_01 = exp[1];
wire [WIDTH-1:0] iexp_02 = exp[2];
wire [WIDTH-1:0] iexp_03 = exp[3];
wire [WIDTH-1:0] iexp_04 = exp[4];
wire [WIDTH-1:0] iexp_05 = exp[5];
wire [WIDTH-1:0] iexp_06 = exp[6];
wire [WIDTH-1:0] iexp_07 = exp[7];

wire [WIDTH-1:0] shift_00, shift_01, shift_02, shift_03, exp_max_0;
wire [WIDTH-1:0] shift_04, shift_05, shift_06, shift_07, exp_max_1;

wire [WIDTH-1:0] max_shift_0, max_shift_1, max_shift_2, max_shift_3;

common_fp_exp_compare_unit_4in #(WIDTH)u_compare_0(
    .iexp_0   (iexp_00),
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
    .iexp_0   (iexp_04),
    .iexp_1   (iexp_05),
    .iexp_2   (iexp_06),
    .iexp_3   (iexp_07),
    .oexp_max (exp_max_1),
    .oshift_0 (shift_04),
    .oshift_1 (shift_05),
    .oshift_2 (shift_06),
    .oshift_3 (shift_07)
);

// 合并 2 个组 max:未用的两路喂 exp_max_0/1(不改变 max;只取 oshift_0/1)。
common_fp_exp_compare_unit_4in #(WIDTH)u_compare_2(
    .iexp_0   (exp_max_0),
    .iexp_1   (exp_max_1),
    .iexp_2   (exp_max_0),
    .iexp_3   (exp_max_1),
    .oexp_max (oexp_max_tmp),
    .oshift_0 (max_shift_0),
    .oshift_1 (max_shift_1),
    .oshift_2 (max_shift_2),
    .oshift_3 (max_shift_3)
);

assign shift[0] = shift_00 + max_shift_0;
assign shift[1] = shift_01 + max_shift_0;
assign shift[2] = shift_02 + max_shift_0;
assign shift[3] = shift_03 + max_shift_0;
assign shift[4] = shift_04 + max_shift_1;
assign shift[5] = shift_05 + max_shift_1;
assign shift[6] = shift_06 + max_shift_1;
assign shift[7] = shift_07 + max_shift_1;

endmodule
