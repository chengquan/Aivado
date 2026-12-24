// common_fp_fp20_ta_pip1 —— Tout_FP20_acc 第 1 级,纯组合(本模块没有 clk)。
//   解包(指数域为 0:隐含位取 0、指数按 1;vld_i=0 时全部按 0 处理)→ common_fp_fp20_ta_exp_compare_tout 求最大指数和各路右移量
//   → 尾数右侧补 GUARD_DW 个 0 → common_fp_fp20_ta_alignment 逻辑右移 → 每路一个 common_fp_fp20_ta_orig2comp 按符号转成补码(多 1 位)。
//   DW 是整个浮点数的位宽(FP20 时是 20),MAN_DW = DW − EXP_DW − 1。
//   由 common_fp_fp20_tout_acc 例化。
`include "TOP_defines.vh"

module common_fp_fp20_ta_pip1#(
    parameter
              GUARD_DW = 19,    // 尾数右侧补的保护位数;默认值无意义,顶层传宏值 5
              DW       = 16,    // 整个浮点数的位宽(FP20 = 20)
              EXP_DW   = 5,     // 指数位宽
              TOUT     = 16  // 混合档透传
)(
    input                                          vld_i,           // 为 0 时这一拍按 0 处理
    input  [DW*TOUT-1:0]                           dat_i,           // TOUT 路浮点,每路 DW 位 {s, e, m},第 0 路在低位
    output [EXP_DW-1:0]                            exp_max_o,       // TOUT 路里最大的指数,组合输出
    output [((DW-EXP_DW-1+1)+1+GUARD_DW)*TOUT-1:0] adder_tree_in_o  // 每路 MAN_DW+2+GUARD_DW 位补码:对阶后的 ±尾数,组合输出
);
localparam ADD_DW = GUARD_DW;
localparam MAN_DW = DW - EXP_DW - 1;

integer j;
reg [TOUT-1:0] hidden_bit;
always @(*)
begin
    for (j = 0; j < TOUT; j = j + 1) begin
        hidden_bit[j] = |dat_i[DW*j+MAN_DW +: EXP_DW];
    end
end

reg [TOUT-1:0]            sign;
reg [EXP_DW*TOUT-1:0]     exp;
reg [(MAN_DW+1)*TOUT-1:0] fract;
always @(*)
    if (vld_i) begin
        for (j = 0; j < TOUT; j = j + 1) begin
            sign[j]                           = dat_i[DW*j+DW-1 +: 1];
            exp[EXP_DW*j  +: EXP_DW]          = hidden_bit[j] ? dat_i[DW*j+MAN_DW +: EXP_DW] : 1;
            fract[(MAN_DW+1)*j +: (MAN_DW+1)] = {hidden_bit[j], dat_i[DW*j        +: MAN_DW]};
        end
    end
    else begin
        for (j = 0; j < TOUT; j = j + 1) begin
            sign[j]                           = 0;
            exp[EXP_DW*j  +: EXP_DW]          = 0;
            fract[(MAN_DW+1)*j +: (MAN_DW+1)] = 0;
        end
    end

wire [EXP_DW*TOUT-1:0] shift_num;

common_fp_fp20_ta_exp_compare_tout #(
    .WIDTH (EXP_DW),
    .TOUT  (TOUT))
u_fp20_ta_exp_compare_tout(
    .exp_i       (exp),
    .exp_max_o   (exp_max_o),
    .shift_num_o (shift_num)
);

wire [((MAN_DW+1)+ADD_DW)*TOUT-1:0] align_i;

generate
    genvar i;
    // ⚠ 分支条件看的是宏 `Tout_ACC_ADD_R_DW,下面拼接用的是参数 GUARD_DW。顶层把这个参数设成了同一个宏,现在两者相等;
    //   只覆盖参数而不改宏,会选错分支。
    if (`Tout_ACC_ADD_R_DW == 0) begin
        for (i = 0; i < TOUT; i = i + 1) begin
            assign align_i[((MAN_DW+1)+ADD_DW)*i +: ((MAN_DW+1)+ADD_DW)] = {fract[(MAN_DW+1)*i +: (MAN_DW+1)]}; // no sign
        end
    end
    else begin
        for (i = 0; i < TOUT; i = i + 1) begin
            assign align_i[((MAN_DW+1)+ADD_DW)*i +: ((MAN_DW+1)+ADD_DW)] = {fract[(MAN_DW+1)*i +: (MAN_DW+1)], {GUARD_DW{1'b0}}}; // no sign
        end
    end
endgenerate

wire [((MAN_DW+1)+ADD_DW)*TOUT-1:0] align_o;
common_fp_fp20_ta_alignment #(
    .DW     ((MAN_DW + 1) + ADD_DW),
    .EXP_DW (EXP_DW),
    .TOUT   (TOUT)
)u_alignment(
    .dat_i       (align_i),
    .shift_num_i (shift_num),
    .dat_o       (align_o)
);


generate
    genvar k;
    for (k = 0; k < TOUT; k = k + 1)
    begin:comp
        common_fp_fp20_ta_orig2comp#(
            .DW ((MAN_DW + 1) + ADD_DW)
        )u_fp20_ta_orig2comp(
            .dat_i  (align_o[((MAN_DW+1)+ADD_DW)*k +: ((MAN_DW+1)+ADD_DW)]),
            .sign_i (sign[k]),
            .dat_o  (adder_tree_in_o[((MAN_DW+1)+1+ADD_DW)*k +: ((MAN_DW+1)+1+ADD_DW)])
        );
    end
endgenerate

endmodule
