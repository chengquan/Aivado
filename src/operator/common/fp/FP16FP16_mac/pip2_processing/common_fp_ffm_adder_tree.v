// common_fp_ffm_adder_tree —— TOUT 路(2 的幂)DW 位有符号数的二叉加法树,每过一层位宽加 1,输出 DW+$clog2(TOUT) 位。
//   第 i 层(i=0 最靠近输入)有 TOUT/2^(i+1) 个 common_fp_add;该层后面打不打拍由字符串宏 `FP16FP16_MAC_BUF_ADD_OUT
//   决定(读法见 generate 里的说明)。TOP_defines.vh 里是 "111110":最后一层不打拍,其余各层打拍,
//   树内共 $clog2(TOUT)-1 级寄存器(common_fp_tree_pipe_reg,无复位)。
//   common_fp_ffm_pip2_processing 的 exp_max 延迟线和顶层的 TOTAL_DELAY 是按「树内 $clog2(TOUT)-1 拍」写死的,不跟着这个宏变。
//   由 common_fp_ffm_pip2_processing 例化。
//   另外四个子库各有一份同样结构的树(FIM_ / TA_ / TSA_ / common_fp_fp20_ta_adder_tree),差别在路数参数名、用哪个打拍宏、
//   实例名和 generate 标签,FP20_TA_ 那份还多一个 rst_n;common_fp_ffm_21acc_adder_tree_16in / _4in 是把路数写死的同一结构。
`include "TOP_defines.vh"

module common_fp_ffm_adder_tree
#(
    parameter TOUT = 16,  // 加数个数,必须是 2 的幂
    parameter DW   = 20      // 每个加数的位宽(补码,含符号位)
)
(
    input                        clk,   // 时钟
    input  [TOUT*DW-1:0]         dat,   // 每路 DW 位补码,第 0 路在低位
    output [DW+$clog2(TOUT)-1:0] dat_o  // 总和,补码;默认打拍串下晚 $clog2(TOUT)-1 拍
);
localparam LOG2_TOUT = $clog2(TOUT);
genvar i, j;
generate
    for (i = 0; i < LOG2_TOUT; i = i + 1)
    begin:loop_i
        wire [TOUT/(1<<i)*(DW+i)-1:0]     add_in;
        wire [TOUT/(2<<i)*((DW+1)+i)-1:0] add_out;
        wire [TOUT/(2<<i)*((DW+1)+i)-1:0] add_out_buffered;

        if (i == 0)
            begin
                assign add_in = dat;
            end
        else
            begin
                assign add_in = loop_i[i-1].add_out_buffered;
            end

        for (j = 0; j < TOUT / (2 << i); j = j + 1)
        begin
            common_fp_add #
            (
                .DW (DW + i)
            )u_ffm_add
            (
                .A (add_in[(DW+i)*(2*j) +: (DW+i)]),
                .B (add_in[(DW+i)*(2*j+1) +: (DW+i)]),
                .C (add_out[ ((DW+1)+i)*j +:((DW+1)+i) ])
            );
        end

        for (j = 0; j < TOUT / (2 << i); j = j + 1)
        begin:FP16INT4_MAC_BUF_ADD_OUT
            // 打拍开关:把字符串当位向量用。字符串每个字符占 8 位,最右边的字符在最低 8 位;
            // 右移 8*k 位再 &1,取到的是「从右数第 k 个字符」ASCII 码的最低位:'1'(8'h31)→ 1,'0'(8'h30)→ 0。
            // k = 总层数-i-1:最右边的字符管最后一层(出结果的那个加法器),往左依次管更靠近输入的层;
            // 字符串比层数短时,够不着的层取到 0,不打拍。
            // (外层标签 FP16INT4_MAC_BUF_ADD_OUT 是 FPCINT_mac 那棵树里的名字;这里看的宏是 `FP16FP16_MAC_BUF_ADD_OUT。)
            if ( (`FP16FP16_MAC_BUF_ADD_OUT >> (8 * (LOG2_TOUT - i - 1))) & 1 )
                begin
                    common_fp_tree_pipe_reg #
                    (
                        .DW ((DW + 1) + i)
                    )u_ffm_tree_pipe_reg
                    (
                        .clk (clk),

                        .D   (add_out[((DW+1)+i)*j+:((DW+1)+i)]),
                        .Q   (add_out_buffered[((DW+1)+i)*j+:((DW+1)+i)])
                    ); // delay 1 clk
                end
            else
                begin
                    assign add_out_buffered[((DW+1)+i)*j+:((DW+1)+i)] = add_out[((DW+1)+i)*j+:((DW+1)+i)];
                end
        end

    end
endgenerate

assign dat_o = loop_i[LOG2_TOUT-1].add_out_buffered;

endmodule
