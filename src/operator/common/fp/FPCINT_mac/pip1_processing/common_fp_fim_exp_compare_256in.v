// common_fp_fim_exp_compare_256in —— 256 路指数比较:oexp_max = 最大指数,oshift 的第 k 段 = oexp_max − 第 k 路指数。
//   结果相对输入晚 2 拍(其余各档晚 1 拍,common_fp_fim_pip1_processing 对 TIN==256 单独处理)。
//   第一级:16 个 common_fp_fim_exp_compare_16in 各管 16 路(1 拍);第二级:再一个 common_fp_fim_exp_compare_16in 在 16 个组内最大值之间比(又 1 拍)。
//   第一级的 oshift 延迟 1 拍后与第二级的 oshift 相加。
//   只在 common_fp_fim_exp_compare_tin 的 TIN==256 分支里例化;各 *_defines.vh 里 `base_Tin 的取值是 8 / 16 / 32 / 64,没有 256。
module common_fp_fim_exp_compare_256in #(parameter WIDTH = 5)(  // WIDTH:每个指数的位宽,由上层传入
    input                  clk,       // 时钟
    input  [WIDTH*256-1:0] iexp,      // 256 路指数,每路 WIDTH 位,第 0 路在低位
    output [WIDTH-1:0]     oexp_max,  // 256 路里最大的指数,比输入晚 2 拍
    output [WIDTH*256-1:0] oshift     // 每路 WIDTH 位:oexp_max − 该路指数(对阶右移量),比输入晚 2 拍
);

wire [WIDTH*256-1:0] oshift_0;
reg  [WIDTH*256-1:0] oshift_0_dly;
wire [WIDTH*16-1:0]  oshift_1;
wire [WIDTH*16-1:0]  oexp_max_tmp;
genvar i, j, k;
generate
    for (i = 0; i < 16; i = i + 1)
    begin:i_
        common_fp_fim_exp_compare_16in#(WIDTH)
        u_fim_exp_compare_16in(
            .clk      (clk),
            .iexp     (iexp[16*WIDTH*i +: 16*WIDTH]),
            .oexp_max (oexp_max_tmp[WIDTH*i +: WIDTH]),
            .oshift   (oshift_0[16*WIDTH*i +: 16*WIDTH])
        );
    end
endgenerate

always @(posedge clk)
    oshift_0_dly <= oshift_0;

common_fp_fim_exp_compare_16in#(WIDTH)
u1_FIM_exp_compare_16in(
    .clk      (clk),
    .iexp     (oexp_max_tmp),
    .oexp_max (oexp_max),
    .oshift   (oshift_1)
);


generate
    for (j = 0; j < 16; j = j + 1)
    begin:j_
        for (k = 0; k < 16; k = k + 1)
        begin:k_
            assign oshift[(j*WIDTH*16 + WIDTH*k) +: WIDTH] = oshift_1[j*WIDTH +: WIDTH] + oshift_0_dly[(j*WIDTH*16 + WIDTH*k) +: WIDTH];
        end
    end
endgenerate


endmodule
