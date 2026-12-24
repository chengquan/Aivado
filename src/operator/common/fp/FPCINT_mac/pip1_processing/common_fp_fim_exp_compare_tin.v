// common_fp_fim_exp_compare_tin —— 按 TIN 选一棵指数比较树:exp_max_o = TIN 个指数里的最大值,
//   shift_num_o 的第 k 段 = exp_max_o − 第 k 路指数(对阶时该路尾数的右移量)。exp_i / shift_num_o 的第 0 路在低位。
//   TIN = 8 / 16 / 32 / 64 / 128 / 256 分别例化 common_fp_fim_exp_compare_8in … 256in。
//   与另外四个子库的 *_exp_compare_Tout 不同,这里的比较树带寄存器:结果相对输入晚 1 拍(TIN==256 时晚 2 拍)。
//   各 *_defines.vh 里 `base_Tin 的取值是 8 / 16 / 32 / 64,没有 128 和 256。
//   由 common_fp_fim_pip1_processing 例化。
`include "TOP_defines.vh"
module common_fp_fim_exp_compare_tin#(
    parameter WIDTH = 5,  // 每个指数的位宽(common_fp_fim_pip1_processing 传 EXP_DW)
              TIN   = 16  // per-op reduction length (was global `base_Tin)
)(
    input                  clk,         // 时钟
    input  [WIDTH*TIN-1:0] exp_i,       // TIN 路指数,每路 WIDTH 位,第 0 路在低位
    output [WIDTH-1:0]     exp_max_o,   // 最大的指数,晚 1 拍(TIN=256 晚 2 拍);TIN 不支持时没有驱动
    output [WIDTH*TIN-1:0] shift_num_o  // 每路 WIDTH 位:exp_max_o − 该路指数(对阶右移量),与 exp_max_o 同拍
);

generate
    if (TIN == 8) begin:exp_compare_8in
        common_fp_fim_exp_compare_8in #(WIDTH) u_compare_8in(
            .clk      (clk),
            .iexp     (exp_i),
            .oexp_max (exp_max_o),
            .oshift   (shift_num_o)
        );
    end
    else if (TIN == 16) begin:exp_compare_16in
        common_fp_fim_exp_compare_16in #(WIDTH) u_compare_16in(
            .clk      (clk),
            .iexp     (exp_i),
            .oexp_max (exp_max_o),
            .oshift   (shift_num_o)
        );
    end
    else if (TIN == 32) begin:exp_compare_32in
        common_fp_fim_exp_compare_32in #(WIDTH) u_compare_32in(
            .clk      (clk),
            .iexp     (exp_i),
            .oexp_max (exp_max_o),
            .oshift   (shift_num_o)
        );
    end
    else if (TIN == 64) begin:exp_compare_64in
        common_fp_fim_exp_compare_64in #(WIDTH) u_compare_64in(
            .clk      (clk),
            .iexp     (exp_i),
            .oexp_max (exp_max_o),
            .oshift   (shift_num_o)
        );
    end
    else if (TIN == 128) begin:exp_compare_128in
        common_fp_fim_exp_compare_128in #(WIDTH) u_compare_128in(
            .clk      (clk),
            .iexp     (exp_i),
            .oexp_max (exp_max_o),
            .oshift   (shift_num_o)
        );
    end
    else if (TIN == 256) begin:exp_compare_256in
        common_fp_fim_exp_compare_256in #(WIDTH) u_compare_256in(
            .clk      (clk),
            .iexp     (exp_i),
            .oexp_max (exp_max_o),
            .oshift   (shift_num_o)
        );
    end
    // ⚠ 没有 else:TIN 不是上面六个值时不例化任何比较树,exp_max_o / shift_num_o 没有驱动
    //   (缺分支时 exp_max_o 悬空 = 0 → FP20 指数下溢 → conv 输出≈0,见 common_fp_fim_exp_compare_8in.v 文件头)。
endgenerate

endmodule
