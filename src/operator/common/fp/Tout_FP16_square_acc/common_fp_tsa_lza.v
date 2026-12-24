// common_fp_tsa_lza —— 前导零计数(名字叫 lza,做的是计数,不是预测)。纯组合。
//   zero_cnt_o = add_result_i 最高的那个 1 上面有几个 0;all_zero_o = (add_result_i 全 0)。
//   ⚠ 参数 WIDTH 不含加法树带来的位宽增长:输入实际是 WIDTH + LOG2_TOUT 位(另外四个子库的 lza 里 WIDTH 就是输入位宽)。
//   zero_cnt_o 固定 6 位;输入全 0 时 zero_cnt_o = 0。端口是旧式写法(端口名列表 + 模块体内声明)。
//   由 common_fp_tsa_add_result_2_fp20 例化。
//   Tout_FP16_acc 与 Tout_FP16_square_acc 两个子库各有一份,除模块名前缀外代码相同。
`include "TOP_defines.vh"
module common_fp_tsa_lza #(parameter WIDTH = 11 + 1 + 16,  // WIDTH:输入位宽减 LOG2_TOUT(不含加法树增长的位)
    TOUT = 16, LOG2_TOUT = $clog2(TOUT))  // TOUT:路数;LOG2_TOUT:log2(TOUT),加法树增长的位数
(add_result_i, all_zero_o, zero_cnt_o);

localparam OUT_WIDTH = WIDTH + LOG2_TOUT;

input      [OUT_WIDTH-1:0] add_result_i;  // WIDTH+LOG2_TOUT 位非负数(和的绝对值或平方和)
output reg                 all_zero_o;    // add_result_i 全 0
output reg [6-1:0]         zero_cnt_o;    // 最高的 1 上面有几个 0;全 0 时给 0

integer i;
always @(*)
begin
    all_zero_o = add_result_i == 0;
    zero_cnt_o = 0;
    for (i = 0; i < OUT_WIDTH; i = i + 1) begin
        if (add_result_i[i]) begin
            zero_cnt_o = OUT_WIDTH - 1 - i;
        end
    end
end

endmodule
