// common_fp_tsa_exp_compare_tout —— 按 TOUT 选一棵指数比较树(纯组合):exp_max_o = TOUT 个指数里的最大值,
//   shift_num_o 的第 k 段 = exp_max_o − 第 k 路指数(对阶时该路尾数的右移量)。exp_i / shift_num_o 的第 0 路在低位。
//   TOUT = 4 / 8 / 16 / 32 / 64 分别例化 common_fp_exp_compare_4in / 8in / 16in / 32in / 64in。
//   由本子库对阶之前的那一级例化。
//   FP16FP16_mac、Tout_FP16_acc、Tout_FP16_square_acc、Tout_FP20_acc 四个子库各有一份;差别只有参数顺序和
//   WIDTH 默认值(FP16FP16_mac 那份 TOUT 在前、WIDTH 默认 6),以及一个实例名(Tout_FP16_square_acc 那份见文件内说明)。
`include "TOP_defines.vh"
module common_fp_tsa_exp_compare_tout
#(
    parameter WIDTH = 5,     // 每个指数的位宽,例化处显式传入
    parameter TOUT  = 16  // 路数,只支持 4 / 8 / 16 / 32 / 64
)(
    input  [WIDTH*TOUT-1:0] exp_i,       // TOUT 路指数,每路 WIDTH 位,第 0 路在低位
    output [WIDTH-1:0]      exp_max_o,   // TOUT 路里最大的指数;TOUT 不在支持的档位时没有驱动
    output [WIDTH*TOUT-1:0] shift_num_o  // 每路 WIDTH 位:exp_max_o − 该路指数(对阶右移量)
);

generate
    if (TOUT == 32) begin:exp_compare_32in
        common_fp_exp_compare_32in #(WIDTH) u_compare_32in(
            .iexp     (exp_i),
            .oexp_max (exp_max_o),
            .oshift   (shift_num_o)
        );
    end
    else if (TOUT == 64) begin:exp_compare_64in
        common_fp_exp_compare_64in #(WIDTH) u_compare_64in(
            .iexp     (exp_i),
            .oexp_max (exp_max_o),
            .oshift   (shift_num_o)
        );
    end
    else if (TOUT == 16) begin:exp_compare_16in
        common_fp_exp_compare_16in #(WIDTH) u_compare_16in(
            .iexp     (exp_i),
            .oexp_max (exp_max_o),
            .oshift   (shift_num_o)
        );
    end
    else if (TOUT == 8) begin:exp_compare_8in
        common_fp_exp_compare_8in #(WIDTH) u_compare_8in(
            .iexp     (exp_i),
            .oexp_max (exp_max_o),
            .oshift   (shift_num_o)
        );
    end
    else if (TOUT == 4) begin:exp_compare_4in
        // 实例名是 u_compare_8in,例化的是 4 路比较(另外三个子库这里叫 u_compare_4in)。
        common_fp_exp_compare_4in #(WIDTH) u_compare_8in(
            .iexp     (exp_i),
            .oexp_max (exp_max_o),
            .oshift   (shift_num_o)
        );
    end
    // ⚠ 没有 else:TOUT 不是上面五个值时不例化任何比较树,exp_max_o / shift_num_o 没有驱动。
endgenerate

endmodule
