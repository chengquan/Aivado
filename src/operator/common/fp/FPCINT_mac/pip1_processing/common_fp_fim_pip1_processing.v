// common_fp_fim_pip1_processing —— FPCINT_mac 第 1 级,从输入到输出 2 拍。
//   指数:common_fp_fim_exp_compare_tin 求最大指数和各路右移量。TIN≠256 时比较树内部寄存 1 拍,这里再寄存 1 拍;
//         TIN==256 时比较树自己已经是 2 拍,这里直通。
//   尾数:每路一个 common_fp_fim_multiplier(有符号,(MAN_DW+2) 位 × INT_DW 位),乘积寄存 2 拍与指数对齐。
//   由 common_fp_fpcint_mac_top 例化。
`include "TOP_defines.vh"

module common_fp_fim_pip1_processing #(
    parameter TIN = 16,  // 路数
              EXP_DW = 5,       // a 的指数位宽
              MAN_DW = 10,      // a 的尾数位宽(不含隐含位)
              INT_DW = 4        // b 每路整数的位宽(补码)
)(
    input                                    clk,          // 时钟

    input      [EXP_DW*TIN-1:0]              a_exp_i,      // 每路 EXP_DW 位指数,来自解包
    input      [(MAN_DW+1+1)*TIN-1:0]        a_man_i,      // 每路 MAN_DW+2 位补码尾数,来自解包
    input      [INT_DW*TIN-1:0]              b_man_i,      // 每路 INT_DW 位补码整数

    output reg [EXP_DW-1:0]                  exp_max_o,    // TIN 路里最大的指数;比输入晚 2 拍
    output reg [EXP_DW*TIN-1:0]              shift_num_o,  // 每路 EXP_DW 位:最大指数 − 该路指数;晚 2 拍

    output reg [(MAN_DW+1+1+INT_DW)*TIN-1:0] c_man_o       // 每路 MAN_DW+2+INT_DW 位补码乘积 a×b;晚 2 拍
);

reg  [(MAN_DW+1+1+INT_DW)*TIN-1:0] c_man_tmp;
wire [(MAN_DW+1+1+INT_DW)*TIN-1:0] c_man;
wire [EXP_DW-1:0]                  exp_max;
wire [EXP_DW*TIN-1:0]              shift_num;


always @(posedge clk)
    begin
        c_man_tmp  <= c_man;
        c_man_o    <= c_man_tmp;
    end

common_fp_fim_exp_compare_tin #(.WIDTH(EXP_DW), .TIN(TIN))
u_fim_exp_compare_tin(
    .clk         (clk),
    .exp_i       (a_exp_i),
    .exp_max_o   (exp_max),
    .shift_num_o (shift_num)
);
generate
    if (TIN == 256) begin
        always @(*)
        begin
            exp_max_o   = exp_max;
            shift_num_o = shift_num;
        end
    end
    else begin
        always @(posedge clk)
        begin
            exp_max_o   <= exp_max;
            shift_num_o <= shift_num;
        end
    end
endgenerate

generate
    genvar i;
    for (i = 0; i < TIN; i = i + 1)
    begin:mul
        common_fp_fim_multiplier
        #(
            .DWa (MAN_DW + 1 + 1),
            .DWb (INT_DW)
        )
        u_fim_multiplier
        (
            .a (a_man_i[i*(MAN_DW+1+1)        +: (MAN_DW+1+1)]),
            .b (b_man_i[i*INT_DW              +: INT_DW]),
            .r (c_man  [i*(MAN_DW+1+1+INT_DW) +: (MAN_DW+1+1+INT_DW)])
        );
    end
endgenerate

endmodule
