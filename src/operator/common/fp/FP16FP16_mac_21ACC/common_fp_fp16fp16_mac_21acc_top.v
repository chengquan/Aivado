//=================================================================
// common_fp_fp16fp16_mac_21acc_top —— 固定 21 路的 FP16×FP16 乘加:out_o = Σ a_i[k] × b_i[k](k = 0..20),结果 FP20。
//   子库 FP16FP16_mac_21ACC 的顶层(本子库的模块名前缀是 FFM_21ACC_)。
//   被 ops/filter/filter_s1_cal.v 例化(1D 卷积的 21 抽头乘加);那里 vld_o 和两个标志悬空。
//
// 与 common_fp_fp16fp16_mac_top 的关系:数格式、解包、截断、饱和规则都相同(见那个文件的文件头),差别只有
//   · 路数 21 以字面量写死(只有 common_fp_ffm_21acc_input_processing 用参数 ACC_NUM = 21);
//   · 21 不是 2 的幂:指数比较用 common_fp_ffm_21acc_exp_compare_21in(16 路 + 4 路 + 第 21 路),
//     加法树用 common_fp_ffm_21acc_adder_tree_21in(16 路树 + 4 路树 + 第 21 路,内部 4 级寄存器);
//   · 本模块上挂了 (* use_dsp="yes" *)。
//
// 流水(vld_i → vld_o 共 TOTAL_DELAY = $clog2(21)+2 = 7 拍;ELEM_defines.vh 的 `FP16FP16_MAC_21ACC_DELAY 是同一个数)
//   common_fp_ffm_21acc_input_processing  组合
//   common_fp_ffm_21acc_pip1_processing   1 拍
//   common_fp_ffm_21acc_pip2_processing   5 拍(加法树 4 拍 + 输出寄存 1 拍)
//   common_fp_ffm_21acc_pip3_processing   1 拍
//   信号后缀 _p12 / _p23 = 第 1→2 级、第 2→3 级之间的寄存后信号。
//
// 握手:同 common_fp_fp16fp16_mac_top —— 没有 ready / 使能;vld_i 只是把当拍的输入门成 0;vld_o 是 vld_i 打 7 拍;
//   只有 vld 这条移位寄存器带(异步)复位。
//
// 宏:`FP16FP16_MAC_21ACC_ADD_R_DW(保护位数,TOP_defines.vh 里是 5);`FP16FP16_MAC_21ACC_Out_Width_FP20(选 out_o 的位宽,
//   TOP_defines.vh 定义,ELEM_defines.vh 在没人定义时也会补上)。`FP16FP16_MAC_21ACC_Out_Width_FP16 仓库里没有任何地方定义。
//   WIDTH / GUARD_DW / ADD_L_DW 写成了模块体内的 parameter,例化处没有覆盖它们。
//=================================================================
`include "TOP_defines.vh"

(*use_dsp="yes" *)
module common_fp_fp16fp16_mac_21acc_top(
    input              clk,          // 时钟
    input              rst_n,        // 复位,低有效

    input  [16*21-1:0] a_i,          // FP16
    input  [16*21-1:0] b_i,          // FP16
    input              vld_i,        // 为 0 的那一拍把输入当 0 算

    output             vld_o,        // vld_i 延迟 TOTAL_DELAY 拍,与 out_o 同拍
    output             overflow_o,   // 结果指数 ≥ 63,输出已饱和;与输出同拍
    output             underflow_o,  // 结果指数 ≤ 0,输出已清零;和恰为 0 时也可能为 1
`ifdef FP16FP16_MAC_21ACC_Out_Width_FP16
    output [16-1:0]    out_o         // FP16 输出;这个分支的宏仓库里没有定义
`elsif FP16FP16_MAC_21ACC_Out_Width_FP20
    output [20-1:0]    out_o         // Σ a×b,FP20 {s[19], e[18:13] 偏置 31, m[12:0]}
`endif
);

parameter  WIDTH       = 23;                            // 22 位尾数乘积 + 1 位符号
parameter  GUARD_DW    = `FP16FP16_MAC_21ACC_ADD_R_DW;  // 对阶前尾数右侧补的保护位数(宏值 5)
parameter  ADD_L_DW    = 0;                             // 尾数左侧补 0 的位数,恒 0
localparam OUT_WIDTH   = WIDTH + GUARD_DW + ADD_L_DW + $clog2(21);
localparam PIP2_DELAY  = $clog2(21);
localparam TOTAL_DELAY = 0 + 1 + PIP2_DELAY + 1;

wire [5*21-1:0]  a_exp;
wire [21-1:0]    a_sign;
wire [11*21-1:0] a_man;

wire [5*21-1:0]  b_exp;
wire [21-1:0]    b_sign;
wire [11*21-1:0] b_man;

wire [6*21-1:0]         shift_num_p12;
wire [6-1:0]            exp_max_p12;
wire [(WIDTH-1)*21-1:0] c_man;
wire [21-1:0]           c_sign;

wire [6-1:0]         exp_max_p23;
wire                 sign;
wire [OUT_WIDTH-1:0] add_result;

reg [TOTAL_DELAY-1:0] vld;

integer i;
always @(posedge clk or negedge rst_n)
    if (!rst_n)
        vld <= 'b0;
    else begin
        vld[0] <= vld_i;
        for (i = 0; i < TOTAL_DELAY - 1; i = i + 1) begin
            vld[i+1] <= vld[i];
        end
    end

assign vld_o = vld[TOTAL_DELAY-1];

common_fp_ffm_21acc_input_processing u_ffm_21acc_input_processing(
    .clk      (clk),

    .vld_i    (vld_i),
    .a_i      (a_i),
    .b_i      (b_i),

    .a_exp_o  (a_exp),
    .a_sign_o (a_sign),
    .a_man_o  (a_man),

    .b_exp_o  (b_exp),
    .b_man_o  (b_man),
    .b_sign_o (b_sign)
);


common_fp_ffm_21acc_pip1_processing u_ffm_21acc_pip1_processing(
    .clk         (clk),

    .a_exp_i     (a_exp),
    .a_sign_i    (a_sign),
    .a_man_i     (a_man),

    .b_exp_i     (b_exp),
    .b_sign_i    (b_sign),
    .b_man_i     (b_man),

    .exp_max_o   (exp_max_p12),
    .shift_num_o (shift_num_p12),
    .c_man_o     (c_man),
    .c_sign_o    (c_sign)
);

common_fp_ffm_21acc_pip2_processing #(
    .WIDTH    (WIDTH),
    .ADD_L_DW (ADD_L_DW),
    .GUARD_DW      (GUARD_DW))
u_ffm_21acc_pip2_processing(
    .rst_n        (rst_n),
    .clk          (clk),
    .shift_num_i  (shift_num_p12),
    .exp_max_i    (exp_max_p12),
    .c_man_i      (c_man),
    .c_sign_i     (c_sign),
    .exp_max_o    (exp_max_p23),
    .sign_o       (sign),
    .add_result_o (add_result)
);

common_fp_ffm_21acc_pip3_processing #(
    .WIDTH    (WIDTH),
    .GUARD_DW (GUARD_DW),
    .ADD_L_DW      (ADD_L_DW))
u_ffm_21acc_pip3_processing(
    .clk          (clk),
    .sign_i       (sign),
    .add_result_i (add_result),
    .exp_max_i    (exp_max_p23),
    .overflow_o   (overflow_o),
    .underflow_o  (underflow_o),
    .result_o     (out_o)
    );

endmodule
