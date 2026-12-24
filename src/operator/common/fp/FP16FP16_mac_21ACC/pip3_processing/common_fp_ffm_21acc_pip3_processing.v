// common_fp_ffm_21acc_pip3_processing —— FP16FP16_mac_21ACC 第 3 级:规格化并打包成 FP20(输出寄存 1 拍)。
//   add_result_i 是和的绝对值(OUT_WIDTH 位),sign_i 是符号,exp_max_i 是对阶用的最大指数(a、b 指数之和,带两份 FP16 偏置)。
//   common_fp_lza 数前导零 → 左移 zero_cnt 位规格化 → 取最高 1 之后的 13 位作尾数(截断)。
//   指数:result_e = exp_max_i + ADD_L_DW + 2 − zero_cnt − 30 + $clog2(21) + 31(30 = 两份 FP16 偏置,31 = FP20 偏置)。
//   result_e ≥ 63 → {s, 6'd62, 13'h1fff};result_e ≤ 0 → {s, 0, 0};和为 0(all_zero)→ 20'd0。
//   ⚠ overflow_o / underflow_o 只按 result_e 算,不看 all_zero:和恰为 0 时输出被强制成 0,
//     两个标志却是把 zero_cnt = OUT_WIDTH-1 代进指数公式得到的值。
//   `FP16FP16_MAC_21ACC_Out_Width_FP16 分支(输出 FP16)对应的宏仓库里没有任何地方定义。MINUS_WIDTH 恒为 0。
//   由 common_fp_fp16fp16_mac_21acc_top 例化。与 common_fp_ffm_pip3_processing 相同,只是路数写死成 21、宏换成 21ACC 的那一组。
`include "TOP_defines.vh"

module common_fp_ffm_21acc_pip3_processing
#(
    parameter WIDTH = 23,  // 尾数乘积位宽 + 1 位符号(顶层传 23)
              GUARD_DW = 10,  // 尾数右侧补的保护位数(顶层传宏,值 5)
              ADD_L_DW = 10   // 尾数左侧补 0 的位数(顶层传 0)
)(
input                                               clk,           // 时钟
input                                               sign_i,        // 和的符号,来自 pip2
input      [WIDTH+GUARD_DW+ADD_L_DW+$clog2(21)-1:0] add_result_i,  // 和的绝对值(定点,无符号),来自 pip2
input      [6-1:0]                                  exp_max_i,     // 最大指数和(带两份 FP16 偏置 30),与 add_result_i 同拍

output reg                                          overflow_o,    // 结果指数 ≥ 63,result_o 已饱和;寄存
output reg                                          underflow_o,   // 结果指数 ≤ 0,result_o 已清零;和恰为 0 时也可能为 1

`ifdef FP16FP16_MAC_21ACC_Out_Width_FP16
output reg [16-1:0]                                 result_o       // FP16 输出;这个分支的宏仓库里没有定义
`elsif FP16FP16_MAC_21ACC_Out_Width_FP20
output reg [20-1:0]                                 result_o       // FP20 {s[19], e[18:13] 偏置 31, m[12:0]};寄存 1 拍
`endif
);

localparam ADD_DW      = GUARD_DW + ADD_L_DW;
localparam OUT_WIDTH   = WIDTH + ADD_DW + $clog2(21);
localparam MINUS_WIDTH = 0;

wire [OUT_WIDTH-MINUS_WIDTH-1:0]         add_result = add_result_i[OUT_WIDTH-1 : MINUS_WIDTH];
wire [$clog2(OUT_WIDTH-MINUS_WIDTH)-1:0] zero_cnt;
wire                                     all_zero;

`ifdef FP16FP16_MAC_21ACC_Out_Width_FP16
reg [8-1:0]                     result_e_unbiased;
reg [8-1:0]                     result_e;
reg [16-1:0]                    result;
reg [10-1:0]                    result_m;
`elsif FP16FP16_MAC_21ACC_Out_Width_FP20
reg [8-1:0]                     result_e_unbiased;
reg [8-1:0]                     result_e;
reg [20-1:0]                    result;
reg [13-1:0]                    result_m;
`endif
reg                             result_s;
reg                             underflow, overflow;
reg [OUT_WIDTH-MINUS_WIDTH-1:0] add_result_norm;

`ifdef FP16FP16_MAC_21ACC_Out_Width_FP16
    always @(*)
    begin
        result_e_unbiased   = exp_max_i + ADD_L_DW + 8'd2 - zero_cnt - 8'd30 + $clog2(21);
        add_result_norm = add_result << zero_cnt;

        result_e = result_e_unbiased + 8'd15;
        result_m = add_result_norm[OUT_WIDTH-MINUS_WIDTH-1-1 -: 10];
        result_s = sign_i;

        overflow   = $signed(result_e) >= 31;
        underflow  = $signed(result_e) <= 0;

        if (underflow)
            result = {result_s, 5'd0, 10'd0};
        else if (overflow)
            result = {result_s, 5'd30, 10'h3ff};
        else
            result = {result_s, result_e[4 : 0] , result_m};
    end

    always @(posedge clk)
    begin
        overflow_o  <= overflow;
        underflow_o <= underflow;
        if (all_zero)
            result_o <= 16'd0;
        else
            result_o <= result;
    end

`elsif FP16FP16_MAC_21ACC_Out_Width_FP20
    always @(*)
    begin
        result_e_unbiased   = exp_max_i + ADD_L_DW + 8'd2 - zero_cnt - 8'd30 + $clog2(21);
        add_result_norm = add_result << zero_cnt;

        result_e = result_e_unbiased + 8'd31;
        result_m = add_result_norm[OUT_WIDTH-MINUS_WIDTH-1-1 -: 13];
        result_s = sign_i;

        overflow   = $signed(result_e) >= 63;
        underflow  = $signed(result_e) <= 0;

        if (underflow)
            result = {result_s, 6'd0, 13'd0};
        else if (overflow)
            result = {result_s, 6'd62, 13'h1fff};
        else
            result = {result_s, result_e[5 : 0] , result_m};
    end

    always @(posedge clk)
    begin
        overflow_o  <= overflow;
        underflow_o <= underflow;
        if (all_zero)
            result_o <= 20'd0;
        else
            result_o <= result;
    end
`endif

common_fp_lza#(
    .WIDTH (OUT_WIDTH - MINUS_WIDTH)
) u_ffm_lza
(
    .dat_i      (add_result),
    .all_zero_o (all_zero),
    .zero_cnt_o (zero_cnt)
);
endmodule
