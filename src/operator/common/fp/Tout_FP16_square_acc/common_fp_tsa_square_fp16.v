// common_fp_tsa_square_fp16 —— Tout_FP16_square_acc 第 1 级(输出寄存 1 拍):解包并求尾数的平方。
//   每路:指数域为 0 → 隐含位取 0、指数按 1;fract_o = {隐含位, 10 位尾数} 自乘,22 位;exp_o 是原指数(没有乘 2)。符号位不用。
//   vld_i=0 时指数和尾数按 0 处理。
//   由 common_fp_fp16_square_tout_acc 例化。
`include "TOP_defines.vh"

module common_fp_tsa_square_fp16 #(
    parameter TOUT = 16  // 路数
)(
    input                    clk,     // 时钟
    input      [16*TOUT-1:0] fp16_i,  // TOUT 个 FP16,第 0 路在低位;符号位不用
    input                    vld_i,   // 为 0 时这一拍按 0 处理

    output reg [TOUT*5-1:0]  exp_o,   // 每路 5 位原指数(指数域 0 给 1),没有乘 2;寄存
    output reg [TOUT*22-1:0] fract_o  // 每路 22 位 {隐含位, 尾数}²;寄存
);

reg [5*TOUT-1:0]  fp16_e;
reg [11*TOUT-1:0] fp16_m;

integer j;
reg [TOUT-1:0] hidden_bit;
always @(*)
begin
    for (j = 0; j < TOUT; j = j + 1) begin
        hidden_bit[j] = |fp16_i[16*j+10 +: 5];
    end
end

always @(*)
    if (vld_i) begin
        for (j = 0; j < TOUT; j = j + 1) begin
            fp16_e[5*j  +: 5]  = hidden_bit[j] ? fp16_i[16*j+10 +: 5] : 1;
            fp16_m[11*j +: 11] = {hidden_bit[j], fp16_i[16*j    +: 10]};
        end
    end
    else begin
        for (j = 0; j < TOUT; j = j + 1) begin
            fp16_e[5*j  +: 5]  = 5'd0;
            fp16_m[11*j +: 11] = 11'h0;
        end
    end

integer i;
always @(posedge clk)
begin
    for (i = 0; i < TOUT; i = i + 1) begin
        exp_o[5*i +: 5]     <= fp16_e[5*i +: 5];
        fract_o[22*i +: 22] <= fp16_m[11*i +: 11] * fp16_m[11*i +: 11];
    end
end

endmodule
