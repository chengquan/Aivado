// common_fp_ffm_21acc_exp_compare_21in —— 21 路指数比较(纯组合):oexp_max = 最大指数,oshift 的第 k 段 = oexp_max − 第 k 路指数。
//   第 0..15 路 → common_fp_exp_compare_16in;第 16..19 路 → common_fp_ffm_21acc_exp_compare_4in;
//   两个结果先用一个 common_fp_exp_compare_unit_2in 合并,合并出的最大值再与第 20 路比一次。
//   前 20 路的 oshift = 组内的差 + 两次合并里本侧的差(三段相加);第 20 路只有最后一次比较的差。
//   由 common_fp_ffm_21acc_pip1_processing 例化(WIDTH 传 6;本文件的默认值 4 用不到)。
module common_fp_ffm_21acc_exp_compare_21in #(parameter WIDTH = 4)(  // WIDTH:每个指数的位宽;common_fp_ffm_21acc_pip1_processing 传 6,默认 4 用不到
    input  [WIDTH*21-1:0] iexp,      // 21 路指数,每路 WIDTH 位,第 0 路在低位
    output [WIDTH-1:0]    oexp_max,  // 21 路里最大的指数
    output [WIDTH*21-1:0] oshift     // 每路 WIDTH 位:oexp_max − 该路指数(对阶右移量)
);
wire [WIDTH-1:0] shift [21-1 : 0];
wire [WIDTH-1:0] exp_20 = iexp[WIDTH*21-1 -: WIDTH];

genvar i;
generate
    for (i = 0; i < 21; i = i + 1) begin: shift_2D
        assign oshift[(WIDTH*i+(WIDTH-1)) : WIDTH*i] = shift[i];
    end
endgenerate

wire [WIDTH*16-1:0] iexp_0_15 = iexp[WIDTH*16-1 : 0];
wire [WIDTH*4-1:0]  iexp_16_19 = iexp[WIDTH*20-1 : WIDTH*16];

wire [WIDTH*16-1:0] oshift_0_15;
wire [WIDTH*4-1:0]  oshift_16_19;

wire [WIDTH-1:0] oshift_0_15_2D  [16-1 : 0];
wire [WIDTH-1:0] oshift_16_19_2D [4-1  : 0];

generate
    for (i = 0 ; i < 16 ; i = i + 1) begin: shift_0_15_2D
        assign oshift_0_15_2D[i] = oshift_0_15[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

generate
    for (i = 0 ; i < 4 ; i = i + 1) begin: shift_16_19_2D
        assign oshift_16_19_2D[i] = oshift_16_19[(WIDTH*i+(WIDTH-1)) : WIDTH*i];
    end
endgenerate

wire [WIDTH-1:0] oexp_max_00;
wire [WIDTH-1:0] oexp_max_01;

wire [WIDTH-1:0] max_shift_00;
wire [WIDTH-1:0] max_shift_01;
wire [WIDTH-1:0] max_shift_10;
wire [WIDTH-1:0] max_shift_11;

common_fp_exp_compare_16in #(WIDTH) u_compare_16in_0(
    .iexp     (iexp_0_15),
    .oexp_max (oexp_max_00),
    .oshift   (oshift_0_15)
);

common_fp_ffm_21acc_exp_compare_4in #(WIDTH) u_compare_4in_1(
    .iexp     (iexp_16_19),
    .oexp_max (oexp_max_01),
    .oshift   (oshift_16_19)
);

wire [WIDTH-1:0] oexp_max_tmp;

common_fp_exp_compare_unit_2in #(WIDTH) u_compare_2in_0(
            .iexp_0   (oexp_max_00),
            .iexp_1   (oexp_max_01),
            .oexp_max (oexp_max_tmp),
            .oshift_0 (max_shift_00),
            .oshift_1 (max_shift_01)
);

common_fp_exp_compare_unit_2in #(WIDTH) u_compare_2in_1(
            .iexp_0   (oexp_max_tmp),
            .iexp_1   (exp_20),
            .oexp_max (oexp_max),
            .oshift_0 (max_shift_10),
            .oshift_1 (max_shift_11)
);

generate
    for (i = 0 ; i < 16 ; i = i + 1) begin: shift_o1
        assign shift[i] = oshift_0_15_2D[i] + max_shift_00 + max_shift_10;
    end
endgenerate

generate
    for (i = 0 ; i < 4 ; i = i + 1) begin: shift_o2
        assign shift[i+16] = oshift_16_19_2D[i] + max_shift_01 + max_shift_10;
    end
endgenerate

    assign shift[20] = max_shift_11;

endmodule
