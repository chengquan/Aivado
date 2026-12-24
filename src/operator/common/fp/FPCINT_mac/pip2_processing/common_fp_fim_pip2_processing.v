// common_fp_fim_pip2_processing —— FPCINT_mac 第 2 级:对阶 + 加法树 + 取绝对值。`Mode_C_delay2 下从输入到输出 $clog2(TIN)+1 拍。
//   c_man_i(每路 MULT_O_DW 位补码乘积)右侧补 GUARD_DW 个 0 → common_fp_fim_alignment 算术右移
//   → 寄存 1 拍(只在 `Mode_C_delay2 下;否则直通)→ common_fp_fim_adder_tree(`FP16INT4_MAC_BUF_ADD_OUT = "1111110" 时 $clog2(TIN)-1 拍)
//   → common_fp_fim_comp2orig 转成「符号 + 绝对值」→ 输出寄存 1 拍(sign_o / add_result_o)。
//   exp_max_i 经 DELAY 级延迟线与数据对齐后从 exp_max_o 送出。
//   参数默认值(例如 MAN_DW = 15)没有意义,common_fp_fpcint_mac_top 例化时全部显式传参。
//   由 common_fp_fpcint_mac_top 例化。
`include "TOP_defines.vh"

module common_fp_fim_pip2_processing #(
    parameter TIN = 16,  // 路数
              INT_DW   = 4,     // b 每路整数的位宽
              EXP_DW   = 5,     // 指数位宽
              MAN_DW   = 15,    // a 的尾数位宽;默认 15 没有意义,顶层传 10
              GUARD_DW = 10     // 尾数右侧补的保护位数(顶层传宏,值 5)
)(
input                                    clk,                           // 时钟

input      [EXP_DW-1:0]                  exp_max_i,                     // 最大指数,来自 pip1

input      [EXP_DW*TIN-1:0]              shift_num_i,                   // 每路 EXP_DW 位对阶右移量,来自 pip1
input      [(MAN_DW+1+1+INT_DW)*TIN-1:0] c_man_i,                       // 每路 MAN_DW+2+INT_DW 位补码乘积
output reg [EXP_DW-1:0]                  exp_max_o,                     // exp_max_i 延迟到与 add_result_o 同拍
output reg                               sign_o,                        // 和的符号,1 = 负;寄存
output reg [(MAN_DW+1+1+INT_DW)+GUARD_DW+$clog2(TIN)-1:0] add_result_o  // 和的绝对值(定点,无符号);寄存
);

localparam MULT_O_DW = (MAN_DW + 1 + 1 + INT_DW);
localparam TREE_O_DW = MULT_O_DW + GUARD_DW + $clog2(TIN);

`ifdef Mode_C_delay2
    localparam DELAY = $clog2(TIN) + 1;
`else
    localparam DELAY = $clog2(TIN);
`endif

wire [(MULT_O_DW+GUARD_DW)*TIN-1:0] c_man_align_i;  // signed
wire [(MULT_O_DW+GUARD_DW)*TIN-1:0] c_man_align_o;
wire [TREE_O_DW-1:0]                tree_acc;
wire                                sign;
wire [TREE_O_DW-1:0]                sum_unsig;

genvar i;
generate
    // ⚠ 分支条件看的是宏 `FP16INT4_MAC_ADD_R_DW,下面拼接用的是参数 GUARD_DW。顶层把这个参数设成了同一个宏,现在两者相等;
    //   只覆盖参数而不改宏,会选错分支。
    if (`FP16INT4_MAC_ADD_R_DW == 0) begin
        for (i = 0; i < TIN; i = i + 1) begin
            assign c_man_align_i[(MULT_O_DW+GUARD_DW)*i +: (MULT_O_DW+GUARD_DW)] = {c_man_i[MULT_O_DW*i +: MULT_O_DW]};
        end
    end
    else begin
        for (i = 0; i < TIN; i = i + 1) begin
            assign c_man_align_i[(MULT_O_DW+GUARD_DW)*i +: (MULT_O_DW+GUARD_DW)] = {c_man_i[MULT_O_DW*i +: MULT_O_DW], {GUARD_DW{1'b0}}};
        end
    end
endgenerate

integer k;
reg [EXP_DW-1:0] exp_max [DELAY-1 : 0];

always @(posedge clk)
    begin
        exp_max[0] <= exp_max_i;
        for (k = 0; k < DELAY - 1; k = k + 1) begin
            exp_max[k+1] <= exp_max[k];
        end
    end

always @(*)
    exp_max_o = exp_max[DELAY-1];

always @(posedge clk)
begin
    sign_o       <= sign;
    add_result_o <= sum_unsig;
end

common_fp_fim_alignment #(
    .TIN    (TIN),
    .DW     (MULT_O_DW + GUARD_DW),
    .EXP_DW (EXP_DW)
) u_alignment(
    .dat_i       (c_man_align_i),
    .shift_num_i (shift_num_i),
    .dat_o       (c_man_align_o)
);

reg  [(MULT_O_DW+GUARD_DW)*TIN-1:0] c_man_shift_tree_in_buffered;         // include sign bit
wire [(MULT_O_DW+GUARD_DW)*TIN-1:0] c_man_shift_tree_in = c_man_align_o;  // include sign bit

`ifdef Mode_C_delay2
    always @(posedge clk)
        c_man_shift_tree_in_buffered <= c_man_shift_tree_in;
`else
    always @(*)
        c_man_shift_tree_in_buffered = c_man_shift_tree_in;
`endif

common_fp_fim_adder_tree#(
    .TIN (TIN),
    .DW  (MULT_O_DW + GUARD_DW)
)u_adder_tree(
    .clk   (clk),
    .dat   (c_man_shift_tree_in_buffered),
    .dat_o (tree_acc)
);

common_fp_fim_comp2orig#(
    .DW (TREE_O_DW)
) u_comp2orig
(
    .dat_i  (tree_acc),
    .sign_o (sign),
    .dat_o  (sum_unsig)
);
endmodule
