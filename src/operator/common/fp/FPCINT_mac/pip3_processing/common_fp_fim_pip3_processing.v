// common_fp_fim_pip3_processing —— FPCINT_mac 第 3 级:规格化、乘 scale、打包成 FP20。当前(非 `Mode_A_delay0)从输入到输出 2 拍。
//   add_result_i 是和的绝对值(TREE_O_DW 位),sign_i 是符号,exp_max_i 是对阶用的最大指数,wt_scale_i 是已对齐的 scale。
//   第 1 拍:common_fp_lza 数前导零,fract = 左移规格化后的和;product = scale 的尾数({1, MAN_DW 位},隐含位恒 1)× fract;
//           result_e_tmp = exp_max_i − zero_cnt + 1 + INT_DW + LOG2_TIN + scale_e + 1。
//   第 2 拍:product 最高位为 1 → 指数再 +1,尾数取它下面的 13 位;否则尾数再往下错一位。截断,不舍入。
//           result_e ≥ 63 → {s, 6'd62, 13 位全 1};result_e ≤ 0 → {s, 0, 0};和为 0 或 scale 的指数域为 0 → 全 0。
//   ⚠ 指数公式里的常数是按「输入指数偏置 15(EXP_DW=5)、输出 FP20 偏置 31」凑出来的(两份输入偏置 30 与 31 差 1),
//     没有用 EXP_DW 表达。EXP_DW / MAN_DW 虽然是参数,别的取值没有验证过。
//   overflow_o / underflow_o 只按 result_e 算,不看「和为 0 / scale 为 0」。
//   由 common_fp_fpcint_mac_top 例化。

`include "TOP_defines.vh"
module common_fp_fim_pip3_processing #(
    parameter TIN = 16,  // 路数
              LOG2_TIN = $clog2(TIN),  // log2(TIN),进指数公式;不要单独覆盖
              INT_DW   = 4,            // b 每路整数的位宽
              EXP_DW   = 5,            // 指数位宽;指数公式只对 5 成立
              MAN_DW   = 10,           // a / scale 的尾数位宽(不含隐含位)
              GUARD_DW = 10            // 尾数右侧补的保护位数(顶层传宏,值 5)
)(
input                              clk,                                  // 时钟
input                              sign_i,                               // 和的符号,来自 pip2
input      [(MAN_DW+1+INT_DW)+GUARD_DW+$clog2(TIN)+1-1:0] add_result_i,  // 和的绝对值(定点,无符号),来自 pip2
input      [EXP_DW-1:0]            exp_max_i,                            // 最大指数,与 add_result_i 同拍
input      [(1+EXP_DW+MAN_DW)-1:0] wt_scale_i,                           // scale 浮点数,格式同 a,隐含位恒按 1;已与和对齐

output reg                         overflow_o,                           // 结果指数 ≥ 63,result_o 已饱和;寄存
output reg                         underflow_o,                          // 结果指数 ≤ 0,result_o 已清零;不看和 / scale 是否为 0
output reg [(1+6+13)-1:0]          result_o                              // FP20
);

localparam TREE_O_DW = (MAN_DW + 1 + 1 + INT_DW) + GUARD_DW + LOG2_TIN;

wire [$clog2(TREE_O_DW)-1:0] zero_cnt;
wire                         all_zero;
reg                          all_zero_buffered;

reg signed [6+2-1:0]      result_e;
reg signed [6+2-1:0]      result_e_tmp;
reg        [(1+6+13)-1:0] result;
reg        [13-1:0]       result_m;
reg                       result_s;

reg [TREE_O_DW+MAN_DW+1-1:0] product;
reg                          underflow, overflow;

wire [EXP_DW-1:0]   scale_e = wt_scale_i[(1+EXP_DW+MAN_DW)-1-1 -: EXP_DW];
wire [MAN_DW+1-1:0] scale_f = {1'b1, wt_scale_i[0 +: MAN_DW]};
wire                scale_s = wt_scale_i[(1+EXP_DW+MAN_DW)-1];
reg  [EXP_DW-1:0]   scale_e_dly;

wire [TREE_O_DW-1:0] fract = add_result_i << zero_cnt;

// ⚠ 下面两个分支里的 $signed({1'b1, -zero_cnt}) 只在 zero_cnt≠0 时等于 −zero_cnt;zero_cnt=0 时得到 −2^n(n = zero_cnt 的位宽)。
//   zero_cnt 到不了 0:每路乘积的绝对值 ≤ 2047×8,补 5 个保护位后 < 2^19,TIN 路之和 < 2^(TREE_O_DW−2),
//   所以前导零至少 2 个(和为 0 时 zero_cnt = TREE_O_DW−1)。MAN_DW = 10、INT_DW = 4、GUARD_DW = 5 这一档有机器检查的证明:
//   formal/AivadoFormal/FpCint.lean 的 fimSum_bound / fimZc_ne_zero。换位宽要重新核。
`ifdef Mode_A_delay0
    always @(*)
    begin
        result_e_tmp      = $signed({1'b0, exp_max_i}) + $signed({1'b1, -zero_cnt}) + 1 + INT_DW + $signed({1'b0, LOG2_TIN}) + $signed({1'b0, scale_e}) + 1;
        product           = scale_f * fract;
        result_s          = sign_i ^ scale_s;
        all_zero_buffered = all_zero;
        scale_e_dly       = scale_e;
    end

`else
    always @(posedge clk)
    begin
        result_e_tmp      <= $signed({1'b0, exp_max_i}) + $signed({1'b1, -zero_cnt}) + 1 + INT_DW + $signed({1'b0, LOG2_TIN}) + $signed({1'b0, scale_e}) + 1;
        product           <= scale_f * fract;
        result_s          <= sign_i ^ scale_s;
        all_zero_buffered <= all_zero;
        scale_e_dly       <= scale_e;
    end
`endif

always @(*)
    begin
        result_e   = product[TREE_O_DW+MAN_DW+1-1] ? result_e_tmp + 1 : result_e_tmp;
        result_m   = product[TREE_O_DW+MAN_DW+1-1] ? product[TREE_O_DW+MAN_DW+1-1-1 -: 13] : product[TREE_O_DW+MAN_DW+1-1-1-1 -: 13];
        overflow   = $signed(result_e) >= $signed({2'b00, {6{1'b1}}});
        underflow  = $signed(result_e) <= 0;
        if (underflow)
            result = {result_s, {6{1'b0}}, {13{1'b0}}};
        else if (overflow)
            result = {result_s, {{(6-1){1'b1}}, 1'b0}, {13{1'b1}}};
        else
            result = {result_s, result_e[6-1 : 0], result_m};
    end

always @(posedge clk)
    begin
        overflow_o  <= overflow;
        underflow_o <= underflow;
        if (all_zero_buffered || scale_e_dly == 0)
            result_o <= {(1+6+13){1'b0}};
        else
            result_o <= result;
    end

common_fp_lza#(
    .WIDTH (TREE_O_DW)
) u_lza
(
    .dat_i      (add_result_i),
    .all_zero_o (all_zero),
    .zero_cnt_o (zero_cnt)
);
endmodule
