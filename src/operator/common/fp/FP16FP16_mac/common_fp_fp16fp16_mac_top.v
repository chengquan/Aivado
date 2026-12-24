//=================================================================
// common_fp_fp16fp16_mac_top —— TOUT 路 FP16×FP16 乘加:out_o = Σ a_i[k] × b_i[k](k = 0..TOUT-1),结果 FP20。
//   子库 FP16FP16_mac 的顶层(本子库的模块名前缀是 FFM_)。
//   被 ops/gemm/core/gemm_two_col_mac.v 例化两份(u0 / u1);那里 vld_i 接 1'b1,vld_o 和两个标志悬空。
//
// 数格式
//   FP16(a_i / b_i,每路 16 位,第 0 路在低位):[15] 符号,[14:10] 指数(偏置 15),[9:0] 尾数。
//   FP20(out_o):[19] 符号,[18:13] 指数(偏置 31),[12:0] 尾数。
//   · 指数域为 0:隐含位取 0、指数按 1 算(次正规数照常参与运算);指数域全 1(Inf / NaN)不做特殊处理,当普通数用。
//   · 截断,不舍入:对阶右移移出去的位直接丢,规格化后取最高 1 之后的 13 位。
//   · 指数 ≥ 63 → 饱和成最大有限数 {s, 6'd62, 13'h1fff};指数 ≤ 0 → {s, 0, 0}(不产生次正规数);和为 0 → 20'd0。
//
// 流水(vld_i → vld_o 共 TOTAL_DELAY = $clog2(TOUT)+2 拍;TOUT = 4 / 8 / 16 / 32 → 4 / 5 / 6 / 7 拍)
//   common_fp_ffm_input_processing   组合   解包;vld_i=0 时把符号 / 指数 / 尾数清 0
//   common_fp_ffm_pip1_processing    1 拍   指数相加(6 位,带两份偏置)、求最大指数和各路右移量;11×11 无符号尾数相乘
//   common_fp_ffm_pip2_processing    $clog2(TOUT) 拍   补保护位 → 对阶右移 → 原码转补码 → 加法树 → 转回原码
//   common_fp_ffm_pip3_processing    1 拍   数前导零、左移规格化、算指数、饱和
//   信号后缀 _p12 / _p23 = 第 1→2 级、第 2→3 级之间的寄存后信号。
//
// 握手:没有 ready / 使能,流水线每拍都在走。vld_i 只是把当拍的输入门成 0;vld_o 是 vld_i 打 TOTAL_DELAY 拍。
//   只有 vld 这条移位寄存器带(异步)复位,数据寄存器不复位。overflow_o / underflow_o 与 out_o 同拍。
//
// 参数 / 宏
//   TOUT       路数。common_fp_ffm_exp_compare_tout 只有 4 / 8 / 16 / 32 / 64 这几档。
//   WIDTH / GUARD_DW / ADD_L_DW   写成了模块体内的 parameter,例化处没有覆盖它们:WIDTH = 23(22 位乘积 + 符号位);
//              GUARD_DW = `FP16FP16_MAC_ADD_R_DW(对阶前在尾数右侧补的保护位数,TOP_defines.vh 里是 5);ADD_L_DW = 0。
//   `FP16FP16_MAC_Out_Width_FP20   选 out_o 的位宽,TOP_defines.vh 里定义的是这一个。`FP16FP16_MAC_Out_Width_FP16
//              那个分支仓库里没有任何地方定义。两个都不定义时端口表里没有 out_o。
//   `FP16FP16_MAC_BUF_ADD_OUT      加法树哪几层后面打拍,见 common_fp_ffm_adder_tree.v。
//=================================================================
`include "TOP_defines.vh"

module common_fp_fp16fp16_mac_top #(
    parameter TOUT = 16  // # of FP16 lanes (== systolic array TOUT). Always passed by the instantiating module (the default is unused).
)(
    input                clk,          // 时钟
    input                rst_n,        // 复位,低有效

    input  [16*TOUT-1:0] a_i,          // FP16
    input  [16*TOUT-1:0] b_i,          // FP16
    input                vld_i,        // 为 0 的那一拍把输入当 0 算

    output               vld_o,        // vld_i 延迟 TOTAL_DELAY 拍,与 out_o 同拍
    output               overflow_o,   // 结果指数 ≥ 63,输出已饱和;与输出同拍
    output               underflow_o,  // 结果指数 ≤ 0,输出已清零;和恰为 0 时也可能为 1
`ifdef FP16FP16_MAC_Out_Width_FP16
    output [16-1:0]      out_o         // FP16 输出;这个分支的宏仓库里没有定义
`elsif FP16FP16_MAC_Out_Width_FP20
    output [20-1:0]      out_o         // Σ a×b,FP20 {s[19], e[18:13] 偏置 31, m[12:0]}
`endif
);
parameter  WIDTH       = 23;                      // 22 位尾数乘积 + 1 位符号
parameter  GUARD_DW    = `FP16FP16_MAC_ADD_R_DW;  // 对阶前尾数右侧补的保护位数(宏值 5)
parameter  ADD_L_DW    = 0;                       // 尾数左侧补 0 的位数,恒 0
localparam OUT_WIDTH   = WIDTH + GUARD_DW + ADD_L_DW + $clog2(TOUT);
localparam PIP2_DELAY  = $clog2(TOUT);
localparam TOTAL_DELAY = 0 + 1 + PIP2_DELAY + 1;

wire [5*TOUT-1:0]  a_exp;
wire [TOUT-1:0]    a_sign;
wire [11*TOUT-1:0] a_man;

wire [5*TOUT-1:0]  b_exp;
wire [TOUT-1:0]    b_sign;
wire [11*TOUT-1:0] b_man;

wire [6*TOUT-1:0]         shift_num_p12;
wire [6-1:0]              exp_max_p12;
wire [(WIDTH-1)*TOUT-1:0] c_man;
wire [TOUT-1:0]           c_sign;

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
        // ⚠ 上界写的是 <=:最后一次迭代写 vld[TOTAL_DELAY],超出了 vld 的位宽。其余五个子库的顶层同一处写的是 <。
        //   按标准这次越界的写没有效果:Vivado 2025.2 综合(TOUT = 4,报 Synth 8-324,vld 是 4 级触发器链)和
        //   Icarus 11.0 都是这样,vld_o 正常。
        //   但仿真器 Verilator 5.038 在 TOTAL_DELAY 是 2 的幂时(TOUT = 4 → 4,TOUT = 64 → 8)把越界的下标绕回 0,
        //   盖掉上面那句 vld[0] <= vld_i,仿真里 vld_o 恒为 0;TOUT = 8 / 16 / 32 不受影响。唯一的例化处不接 vld_o。
        //   (见 formal/README.md 第 4 节。)
        for (i = 0; i <= TOTAL_DELAY - 1; i = i + 1) begin
            vld[i+1] <= vld[i];
        end
    end

assign vld_o = vld[TOTAL_DELAY-1];

common_fp_ffm_input_processing #(.TOUT(TOUT)) u_ffm_input_processing(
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


common_fp_ffm_pip1_processing #(.TOUT(TOUT)) u_ffm_pip1_processing(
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

common_fp_ffm_pip2_processing #(
    .TOUT     (TOUT),
    .WIDTH    (WIDTH),
    .ADD_L_DW (ADD_L_DW),
    .GUARD_DW      (GUARD_DW))
u_ffm_pip2_processing(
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

common_fp_ffm_pip3_processing #(
    .TOUT     (TOUT),
    .WIDTH    (WIDTH),
    .GUARD_DW (GUARD_DW),
    .ADD_L_DW      (ADD_L_DW))
u_ffm_pip3_processing(
    .clk          (clk),
    .sign_i       (sign),
    .add_result_i (add_result),
    .exp_max_i    (exp_max_p23),
    .overflow_o   (overflow_o),
    .underflow_o  (underflow_o),
    .result_o     (out_o)
    );

endmodule
