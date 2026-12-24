//=================================================================
// common_fp_fpcint_mac_top —— 浮点 × 整数的 TIN 路乘加,再乘一个浮点系数,结果 FP20:
//     out_o = wt_scale_i × Σ a_i[k] × b_i[k](k = 0..TIN-1)
//   子库 FPCINT_mac 的顶层(本子库的模块名前缀是 FIM_;FP_ 开头的叶子模块在 ../shared/ 里,几个子库共用)。
//
//   被 ops/conv/core/conv_core_col_pair.v 例化两份(u0 / u1);那里 wt_scale_i 接常数 16'h3c00(FP16 的 1.0)、vld_i 接 1'b1,
//   vld_o 和两个标志没有连。
//
// 数格式
//   a_i:浮点,每路 1+EXP_DW+MAN_DW 位(默认 5 / 10,即 FP16:[15] 符号,[14:10] 指数偏置 15,[9:0] 尾数);第 0 路在低位。
//   b_i:每路 INT_DW 位二进制补码整数(默认 4 位)。
//   wt_scale_i:与 a_i 同格式的一个浮点数。
//   out_o:FP20 —— [19] 符号,[18:13] 指数(偏置 31),[12:0] 尾数;位宽写死,不随参数变。
//   · a 的指数域为 0:隐含位取 0、指数按 1 算;指数域全 1 不做特殊处理。
//   · wt_scale 的隐含位恒取 1(不支持次正规的 scale);scale 的指数域为 0 时输出全 0。
//   · 全程补码:尾数在入口就转成补码,对阶是算术右移(向 −∞ 取整)—— 与 FP16FP16_mac 的「原码对阶再转补码」不同。
//   · 结果尾数截断,不舍入;指数 ≥ 63 → {s, 6'd62, 13 位全 1};指数 ≤ 0 → {s, 0, 0};和为 0 → 全 0。
//
// 流水(当前是 `Mode_C_delay2:vld_i → vld_o 共 TOTAL_DELAY = $clog2(TIN)+6 拍;TIN = 8 / 16 / 32 / 64 → 9 / 10 / 11 / 12 拍)
//   common_fp_fim_input_processing   1 拍   解包,尾数转成 MAN_DW+2 位补码
//   common_fp_fim_pip1_processing    2 拍   指数比较(比较树内部 1 拍 + 输出 1 拍);有符号乘法,乘积寄存 2 拍
//   common_fp_fim_pip2_processing    $clog2(TIN)+1 拍   补保护位 → 算术右移对阶 → 寄存 1 拍 → 加法树 → 取绝对值 → 寄存 1 拍
//   common_fp_fim_pip3_processing    2 拍   规格化、乘 scale 的尾数(1 拍)→ 再规格化 1 位、截断、饱和(1 拍)
//   wt_scale_i 在本文件里延迟 DELAY = $clog2(TIN)+4 拍,与进入 pip3 的和对齐。
//   信号后缀 _p12 / _p23 = 第 1→2 级、第 2→3 级之间的寄存后信号。
//
// 握手:没有 ready / 使能,流水线每拍都在走。vld_i 只是把当拍的输入门成 0;vld_o 是 vld_i 打 TOTAL_DELAY 拍。
//   只有 vld 这条移位寄存器带(异步)复位。overflow_o / underflow_o 与 out_o 同拍。
//
// 参数 / 宏
//   TIN        路数。common_fp_fim_exp_compare_tin 只有 8 / 16 / 32 / 64 / 128 / 256 这几档。
//   EXP_DW / MAN_DW / INT_DW   输入格式。⚠ common_fp_fim_pip3_processing 的指数公式是按 EXP_DW=5 凑的常数(见那个文件)。
//   `Mode_C_delay2   TOP_defines.vh 里定义的是这一个:pip2 的加法树入口和 pip3 中间各多 1 拍。
//              `Mode_B_delay1(只有 pip3 中间那拍)和 `Mode_A_delay0(两拍都没有)仓库里没有任何地方定义;
//              三个都不定义时 TOTAL_DELAY 没有声明。
//   `FP16INT4_MAC_ADD_R_DW      对阶前在乘积右侧补的保护位数(TOP_defines.vh 里是 5)。
//   `FP16INT4_MAC_BUF_ADD_OUT   加法树哪几层后面打拍,见 common_fp_fim_adder_tree.v。
//=================================================================
`include "TOP_defines.vh"

module common_fp_fpcint_mac_top#(
    parameter EXP_DW = 5,  // a_i / wt_scale_i 的指数位宽;pip3 的指数公式只对 5 成立
              MAN_DW = 10,        // a_i / wt_scale_i 的尾数位宽(不含隐含位)
              INT_DW = 4,         // b_i 每路整数的位宽(补码)
              TIN    = 16  // per-op input parallelism / reduction length (was global `base_Tin)
)(
    input                              clk,          // 时钟
    input                              rst_n,        // 复位,低有效

    input  [(1+EXP_DW+MAN_DW)*TIN-1:0] a_i,          // FP
    input  [INT_DW*TIN-1:0]            b_i,          // INT
    input                              vld_i,        // 为 0 的那一拍把输入当 0 算;调用处接 1
    input  [(1+EXP_DW+MAN_DW)-1:0]     wt_scale_i,   // 浮点系数,格式同 a_i,隐含位恒按 1;调用处接 1.0

    output                             vld_o,        // vld_i 延迟 TOTAL_DELAY 拍,与 out_o 同拍
    output                             underflow_o,  // 结果指数 ≤ 0,输出已清零;和恰为 0 时也可能为 1
    output                             overflow_o,   // 结果指数 ≥ 63,输出已饱和;与输出同拍
    output [(1+6+13)-1:0]              out_o         // FP20
);
localparam MULT_O_DW  = (MAN_DW + 1 + 1 + INT_DW);
localparam GUARD_DW   = `FP16INT4_MAC_ADD_R_DW;
localparam TREE_O_DW  = MULT_O_DW + GUARD_DW + $clog2(TIN);
localparam PIP2_DELAY = $clog2(TIN);

`ifdef Mode_C_delay2
    localparam TOTAL_DELAY = 1 + 2 + PIP2_DELAY + 1 + 2;
`elsif Mode_B_delay1
    localparam TOTAL_DELAY = 1 + 2 + PIP2_DELAY + 1 + 1;
`elsif Mode_A_delay0
    localparam TOTAL_DELAY = 1 + 2 + PIP2_DELAY + 1;
`endif

`ifdef Mode_C_delay2
    localparam DELAY = 1 + 2 + PIP2_DELAY + 1;
`else
    localparam DELAY = 1 + 2 + PIP2_DELAY;
`endif

wire [EXP_DW*TIN-1:0]       a_exp;
wire [(MAN_DW+1+1)*TIN-1:0] a_man;
wire [INT_DW*TIN-1:0]       b_man;

wire [EXP_DW-1:0] exp_max_p12;
wire [EXP_DW-1:0] exp_max_p23;

wire [EXP_DW*TIN-1:0]    shift_num_p12;
wire [MULT_O_DW*TIN-1:0] c_man;

wire                 sign;
wire [TREE_O_DW-1:0] add_result;

reg [TOTAL_DELAY-1:0] vld;

integer i, j;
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

reg  [(1+EXP_DW+MAN_DW)-1:0] wt_scale_dly [DELAY-1 : 0];
wire [(1+EXP_DW+MAN_DW)-1:0] wt_scale;
always @(posedge clk)
    begin
        wt_scale_dly[0] <= wt_scale_i;
        for (j = 0; j < DELAY - 1; j = j + 1) begin
            wt_scale_dly[j+1] <= wt_scale_dly[j];
        end
    end
assign wt_scale = wt_scale_dly[DELAY-1];

common_fp_fim_input_processing #(
    .TIN    (TIN),
    .INT_DW (INT_DW),
    .EXP_DW (EXP_DW),
    .MAN_DW (MAN_DW)
)u_input_processing(
    .clk     (clk),
    .vld_i   (vld_i),
    .a_i     (a_i),
    .b_i     (b_i),
    .a_exp_o (a_exp),
    .a_man_o (a_man),
    .b_man_o (b_man)
);

common_fp_fim_pip1_processing #(
    .TIN    (TIN),
    .INT_DW (INT_DW),
    .EXP_DW (EXP_DW),
    .MAN_DW (MAN_DW)
)u_pip1_processing(
    .clk         (clk),
    .a_exp_i     (a_exp),
    .a_man_i     (a_man),
    .b_man_i     (b_man),
    .exp_max_o   (exp_max_p12),
    .shift_num_o (shift_num_p12),
    .c_man_o     (c_man)
);

common_fp_fim_pip2_processing #(
    .TIN      (TIN),
    .INT_DW   (INT_DW),
    .EXP_DW   (EXP_DW),
    .MAN_DW   (MAN_DW),
    .GUARD_DW (GUARD_DW)
)u_pip2_processing(
    .clk          (clk),
    .exp_max_i    (exp_max_p12),
    .shift_num_i  (shift_num_p12),
    .c_man_i      (c_man),
    .exp_max_o    (exp_max_p23),
    .sign_o       (sign),
    .add_result_o (add_result)
);

common_fp_fim_pip3_processing #(
    .TIN      (TIN),
    .INT_DW   (INT_DW),
    .EXP_DW   (EXP_DW),
    .MAN_DW   (MAN_DW),
    .GUARD_DW (GUARD_DW)
)u_pip3_processing(
    .clk          (clk),
    .sign_i       (sign),
    .add_result_i (add_result),
    .exp_max_i    (exp_max_p23),
    .wt_scale_i   (wt_scale),
    .underflow_o  (underflow_o),
    .overflow_o   (overflow_o),
    .result_o     (out_o)
);
endmodule
