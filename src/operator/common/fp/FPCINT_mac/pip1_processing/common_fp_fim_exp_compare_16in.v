// common_fp_fim_exp_compare_16in —— 16 路指数比较,寄存版(结果晚 1 拍),只有 FPCINT_mac 子库用:
//   组合比较就是 shared/common_fp_exp_compare_16in(oexp_max = 最大指数,oshift = 每路的对阶右移量),这里只把两个结果寄存 1 拍。

//   上一层:本子库的 32 路 / 256 路比较(common_fp_fim_exp_compare_32in / 256in)和按路数选择的那一层(common_fp_fim_exp_compare_tin)。
module common_fp_fim_exp_compare_16in #(parameter WIDTH = 5)(
    input                     clk,       // 时钟
    input      [WIDTH*16-1:0] iexp,      // 16 路指数,每路 WIDTH 位,第 0 路在低位

    output reg [WIDTH-1:0]    oexp_max,  // 16 路里最大的指数,晚 1 拍
    output reg [WIDTH*16-1:0] oshift     // 每路 WIDTH 位:oexp_max − 该路指数(对阶右移量),晚 1 拍
);

wire [WIDTH-1:0]    oexp_max_comb;  // 组合比较的结果
wire [WIDTH*16-1:0] oshift_comb;

common_fp_exp_compare_16in #(
    .WIDTH    (WIDTH)
) u_compare (
    .iexp     (iexp),           // 16 路指数
    .oexp_max (oexp_max_comb),  // 最大指数
    .oshift   (oshift_comb)     // 每路右移量
);

always @(posedge clk)
begin
    oexp_max <= oexp_max_comb;
    oshift   <= oshift_comb;
end

endmodule
