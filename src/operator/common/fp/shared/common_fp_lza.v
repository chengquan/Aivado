// common_fp_lza —— 前导零计数(名字叫 lza,做的是计数,不是预测)。纯组合。
//   zero_cnt_o = dat_i 最高的那个 1 上面有几个 0;all_zero_o = (dat_i 全 0)。
//   dat_i 全 0 时 zero_cnt_o = WIDTH-1(与「只有 bit0 为 1」时相同),调用处靠 all_zero_o 区分。
//   由 common_fp_ffm_pip3_processing、common_fp_ffm_21acc_pip3_processing、common_fp_fim_pip3_processing 例化。
//   FP16FP16_mac、FP16FP16_mac_21ACC、FPCINT_mac 三个子库共用这一份。
//   Tout_FP20_acc 的 common_fp_fp20_ta_lza 代码相同、只多一行 include,是单独一份;
//   Tout_FP16_acc / Tout_FP16_square_acc 的 common_fp_ta_lza / common_fp_tsa_lza 是另一种接口。
module common_fp_lza
#(
    parameter WIDTH = 10  // dat_i 的位宽
)
(
    input      [WIDTH-1:0]         dat_i,       // 和的绝对值(无符号)
    output reg                     all_zero_o,  // dat_i 全 0
    output reg [$clog2(WIDTH)-1:0] zero_cnt_o   // dat_i 最高的 1 上面有几个 0;全 0 时给 WIDTH-1
);

reg [$clog2(WIDTH)-1:0] msb_idx;
integer i;
always @(*)
begin
    all_zero_o = dat_i == {WIDTH{1'b0}};
    msb_idx = 0;
    for (i = 0; i < WIDTH; i = i + 1) begin
        if (dat_i[i]) begin
            msb_idx = i;
        end
    end
    zero_cnt_o = WIDTH - 1 - msb_idx;
end

endmodule
