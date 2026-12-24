// common_fp_ffm_21acc_pip2_processing —— FP16FP16_mac_21ACC 第 2 级:对阶 + 加法树 + 取绝对值。从输入到输出 $clog2(21) = 5 拍。
//   与 common_fp_ffm_pip2_processing 相同,只是路数写死成 21,加法树换成 common_fp_ffm_21acc_adder_tree_21in(4 拍):
//   c_man_i 左侧补 ADD_L_DW 个 0、右侧补 GUARD_DW 个 0 → common_fp_ffm_21acc_alignment 逻辑右移 → 按 c_sign_i 转成补码
//   → 加法树 → common_fp_comp2orig 转回「符号 + 绝对值」→ 输出寄存 1 拍。
//   exp_max_i 经 DELAY = 5 级延迟线与数据对齐后从 exp_max_o 送出。
//   由 common_fp_fp16fp16_mac_21acc_top 例化。rst_n 端口没有用到。
`include "TOP_defines.vh"

module common_fp_ffm_21acc_pip2_processing #(
    parameter WIDTH = 23,  // 尾数乘积位宽 + 1 位符号(顶层传 23)
              ADD_L_DW = 10,  // 尾数左侧补 0 的位数(顶层传 0)
              GUARD_DW = 10   // 尾数右侧补的保护位数(顶层传宏,值 5)
)(
input                                               clk,          // 时钟
input                                               rst_n,        // 没有用到

input      [6-1:0]                                  exp_max_i,    // 最大指数和(6 位,带两份偏置 30),来自 pip1
input      [6*21-1:0]                               shift_num_i,  // 每路 6 位对阶右移量,来自 pip1
input      [(WIDTH-1)*21-1:0]                       c_man_i,      // 每路 WIDTH-1 位无符号尾数乘积
input      [21-1:0]                                 c_sign_i,     // 每路乘积的符号
output     [6-1:0]                                  exp_max_o,    // exp_max_i 延迟到与 add_result_o 同拍
output reg                                          sign_o,       // 和的符号,1 = 负;寄存
output reg [WIDTH+ADD_L_DW+GUARD_DW+$clog2(21)-1:0] add_result_o  // 和的绝对值(定点,无符号);寄存
);

localparam OUT_WIDTH = WIDTH + ADD_L_DW + GUARD_DW + $clog2(21);
localparam DELAY     = $clog2(21);
localparam ADD_DW    = ADD_L_DW + GUARD_DW;

reg  [(WIDTH+ADD_DW)*21-1:0]   c_man_shift_tree_in;  // include sign bit
wire [(WIDTH-1+ADD_DW)*21-1:0] c_man_align_i;        // no signed
wire [(WIDTH-1+ADD_DW)*21-1:0] c_man_align_o;
wire [OUT_WIDTH-1:0]           tree_acc;
wire                           sign;
wire [OUT_WIDTH-1:0]           sum_unsig;

genvar i;
generate
    // ⚠ 分支条件看的是宏 `FP16FP16_MAC_21ACC_ADD_R_DW,下面拼接用的是参数 GUARD_DW。顶层把这个参数设成了同一个宏,现在两者相等;
    //   只覆盖参数而不改宏,会选错分支。
    if (`FP16FP16_MAC_21ACC_ADD_R_DW == 0) begin
        for (i = 0; i < 21; i = i + 1) begin
            assign c_man_align_i[(WIDTH-1+ADD_DW)*i +: (WIDTH-1+ADD_DW)] = {{ADD_L_DW{1'b0}}, c_man_i[(WIDTH-1)*i +: (WIDTH-1)]}; // no sign
        end
    end
    else begin
        for (i = 0; i < 21; i = i + 1) begin
            assign c_man_align_i[(WIDTH-1+ADD_DW)*i +: (WIDTH-1+ADD_DW)] = {{ADD_L_DW{1'b0}}, c_man_i[(WIDTH-1)*i +: (WIDTH-1)], {GUARD_DW{1'b0}}}; // no sign
        end
    end
endgenerate

integer j;
always @(*)
begin
    for (j = 0; j < 21; j = j + 1) begin
        c_man_shift_tree_in[(WIDTH+ADD_DW)*j +: (WIDTH+ADD_DW)] = c_sign_i[j] ? ({1'b1, ~c_man_align_o[(WIDTH-1+ADD_DW)*j +: (WIDTH-1+ADD_DW)]} + 1'b1) :
                                                                                {1'b0,   c_man_align_o[(WIDTH-1+ADD_DW)*j +: (WIDTH-1+ADD_DW)]};
    end
end

reg [6-1:0] exp_max_dly [DELAY-1 : 0];
integer k;
always @(posedge clk)
begin
    sign_o         <= sign;
    add_result_o   <= sum_unsig;
    exp_max_dly[0] <= exp_max_i;
    for (k = 0; k < DELAY - 1; k = k + 1) begin
        exp_max_dly[k+1] <= exp_max_dly[k];
    end
end

assign exp_max_o = exp_max_dly[DELAY-1];

common_fp_ffm_21acc_alignment #(
    .WIDTH (WIDTH - 1 + ADD_DW)  // no sign
) u_ffm_21acc_alignment(
    .dat_i       (c_man_align_i),
    .shift_num_i (shift_num_i),
    .dat_o       (c_man_align_o)
);

common_fp_ffm_21acc_adder_tree_21in #(
    .DW (WIDTH + ADD_DW)
)u_ffm_21acc_adder_tree_21in(
    .clk   (clk),
    .dat   (c_man_shift_tree_in),
    .dat_o (tree_acc)
);

common_fp_comp2orig #(
    .DW (OUT_WIDTH)
) u_ffm_comp2orig
(
    .dat_i  (tree_acc),
    .sign_o (sign),
    .dat_o  (sum_unsig)
);
endmodule
