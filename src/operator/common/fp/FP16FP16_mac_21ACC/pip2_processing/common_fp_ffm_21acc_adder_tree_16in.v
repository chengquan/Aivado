// common_fp_ffm_21acc_adder_tree_16in —— 16 路 DW 位有符号数的二叉加法树,输出 DW+$clog2(16) 位。
//   与 common_fp_ffm_adder_tree 同一结构,只是路数写死成 16,打拍开关是字面量 "1111":4 层每层后面都打拍,
//   从输入到输出 4 拍(common_fp_tree_pipe_reg,无复位)。
//   由 common_fp_ffm_21acc_adder_tree_21in 例化。
`include "TOP_defines.vh"

module common_fp_ffm_21acc_adder_tree_16in
#(
    parameter DW = 20  // 每个加数的位宽(补码,含符号位)
)
(
    input                      clk,   // 时钟
    input  [16*DW-1:0]         dat,   // 每路 DW 位补码,第 0 路在低位
    output [DW+$clog2(16)-1:0] dat_o  // 16 路之和,补码;晚 4 拍
);
genvar i, j;
generate
    for (i = 0; i < $clog2(16); i = i + 1)
    begin:loop_i
        wire [16/(1<<i)*(DW+i)-1:0]     add_in;
        wire [16/(2<<i)*((DW+1)+i)-1:0] add_out;
        wire [16/(2<<i)*((DW+1)+i)-1:0] add_out_buffered;

        if (i == 0)
            begin
                assign add_in = dat;
            end
        else
            begin
                assign add_in = loop_i[i-1].add_out_buffered;
            end

        for (j = 0; j < 16 / (2 << i); j = j + 1)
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

        for (j = 0; j < 16 / (2 << i); j = j + 1)
        begin:BUF_ADD_OUT
            // 打拍开关:把字符串当位向量用。字符串每个字符占 8 位,最右边的字符在最低 8 位;
            // 右移 8*k 位再 &1,取到的是「从右数第 k 个字符」ASCII 码的最低位:'1'(8'h31)→ 1,'0'(8'h30)→ 0。
            // k = 总层数-i-1:最右边的字符管最后一层(出结果的那个加法器),往左依次管更靠近输入的层;
            // 字符串比层数短时,够不着的层取到 0,不打拍。
            if( ("1111">>(8*($clog2(16)-i-1))) & 1 )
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

assign dat_o = loop_i[$clog2(16)-1].add_out_buffered;

endmodule
