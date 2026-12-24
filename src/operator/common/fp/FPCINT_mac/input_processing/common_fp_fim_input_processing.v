// common_fp_fim_input_processing —— FPCINT_mac 的输入解包(输出寄存 1 拍)。
//   a 每路拆成指数 EXP_DW 位和 MAN_DW+2 位补码尾数({隐含位, 尾数} 按符号位取负);b(INT_DW 位补码整数)原样送出。
//   指数域为 0:隐含位取 0、指数输出 1。vld_i=0 时写进寄存器的是全 0。
//   由 common_fp_fpcint_mac_top 例化。
`include "TOP_defines.vh"
module common_fp_fim_input_processing#(
    parameter TIN = 16,  // 路数
              INT_DW = 4,       // b 每路整数的位宽(补码)
              EXP_DW = 5,       // a 的指数位宽
              MAN_DW = 10       // a 的尾数位宽(不含隐含位)
)(
    input                                  clk,      // 时钟

    input                                  vld_i,    // 为 0 时这一拍寄存进去的是 0
    input      [(1+EXP_DW+MAN_DW)*TIN-1:0] a_i,      // 每路浮点 {s, e[EXP_DW], m[MAN_DW]},第 0 路在低位
    input      [INT_DW*TIN-1:0]            b_i,      // 每路 INT_DW 位补码整数,第 0 路在低位

    output reg [EXP_DW*TIN-1:0]            a_exp_o,  // 每路 EXP_DW 位指数域;为 0 时给 1;寄存
    output reg [(MAN_DW+1+1)*TIN-1:0]      a_man_o,  // 每路 MAN_DW+2 位补码尾数 ±{隐含位, 尾数};寄存

    output reg [INT_DW*TIN-1:0]            b_man_o   // b_i 原样寄存 1 拍
);

wire [(1+EXP_DW+MAN_DW)-1:0] a[TIN-1 : 0];
wire [INT_DW-1:0]            b        [TIN-1 : 0];
reg                          hidden_bit    [TIN-1 : 0];
reg  [EXP_DW-1:0]            a_exp    [TIN-1 : 0];
reg  [(MAN_DW+1+1)-1:0]      a_man  [TIN-1 : 0];
reg  [INT_DW-1:0]            b_man    [TIN-1 : 0];

genvar i;
generate
    for (i = 0; i < TIN; i = i + 1) begin
        assign a[i] = a_i[(1+EXP_DW+MAN_DW)*i +: (1+EXP_DW+MAN_DW)];
        assign b[i] = b_i[INT_DW*i  +: INT_DW];
    end
endgenerate

integer j;
always @(posedge clk) begin
    for (j = 0; j < TIN; j = j + 1) begin
        a_man_o[(MAN_DW+1+1)*j +: (MAN_DW+1+1)] <= a_man[j];
        a_exp_o[EXP_DW*j  +: EXP_DW]            <= a_exp[j];
        b_man_o[INT_DW*j  +: INT_DW]            <= b_man[j];
    end
end

always @(*) begin
    for (j = 0; j < TIN; j = j + 1) begin
        hidden_bit[j] = |a[j][(1+EXP_DW+MAN_DW)-1-1 -: EXP_DW];
    end
end
always @(*)
    if (vld_i) begin
        for (j = 0; j < TIN; j = j + 1) begin
            a_exp [j] = hidden_bit[j] ? a[j][(1+EXP_DW+MAN_DW)-1-1 -: EXP_DW] : 1;
            a_man [j] = a[j][(1+EXP_DW+MAN_DW)-1] ? -{hidden_bit[j], a[j][0 +: MAN_DW]} : {hidden_bit[j], a[j][0 +: MAN_DW]};
            b_man [j] = b[j];
        end
    end
    else begin
        for (j = 0; j < TIN; j = j + 1) begin
            a_exp [j] = 'b0;
            a_man [j] = 'b0;
            b_man [j] = 'b0;
        end
    end

endmodule
