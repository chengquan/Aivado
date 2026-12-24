`include "MATRIX_defines.vh"
//=================================================================
// ln_fp20_recip_sqrt —— FP20 的平方根倒数 1/sqrt(in)。5 级流水(输入后第 5 拍出结果),没有 valid,也不用 rst_n。
//   谁例化它:LN/stage1/ln_variance_calculation.v(求 1/σ)和 Softmax/softmax_s1_top.v(对 sum² 求,得到 1/sum)。
//   文件放在 LN/stage1/ 下,但 Softmax 也用它:DISABLE_LN 时仍然要编译这个文件。
//   它例化:common_fp_appx_extra3bit_fp20multfp20_out_fp20 ×3(u1、u2、u4)、common_fp_appx_fp20addfp20_out_fp20(u3)。
//
//   FP20 = 1 位符号 + 6 位指数(偏置 31)+ 13 位尾数。输入按正数处理(符号位 in[19] 不参与计算)。
//   算法是下面那段 C(Quake 的快速平方根倒数,一次牛顿迭代)的 FP20 版,魔数 Q_rsqrt_num = 20'h5CDB6:
//     拍 1   y0 = 魔数 - (in 的位模式 >> 1);half_in = in / 2(指数减 1;指数为 0 时改成尾数右移 1 位)
//     拍 2   y0²                         拍 3   half_in × y0²
//     拍 4   1.5 - half_in × y0²          拍 5   out = y0 × (1.5 - half_in × y0²)
//   sdk/baremetal/examples/acc_softmax_verify.c 里有照这几步写的 C 参考模型。
//   全部 2^20 个输入与 Lean 模型逐位对拍过(formal/cosim/run_fp2.sh;模型是 formal/AivadoFormal/Softmax.lean 的 recipSqrt)。
//   量到的精度(与 1/sqrt(in) 比,浮点数算的):输入的指数域在 2..59 时最多差 0.21%;指数域 60 / 61 / 62 时最多差 4.2% / 8.4% / 14.4%;
//   指数域为 1(最小的一档正规数)时最多差 48% —— 这时 half_in 的指数域减成 0,
//   appx_extra3bit 把它当次正规数(隐含位没了、尾数只取高 3 位),它就不再是 in/2。指数域 60~62 那一头的原因没有追。
//   Softmax 给的是 Σ²(Σ ≥ 1),在准的那一段;LN 给的是方差,极小或极大时会走到两头。
//   `ifdef LN_PROBE:仿真打印。
//=================================================================

/*
float Q rsqrt( float number)
{
    long i;
    float x2, y;const float threehalfs = 1.5F;x2 = number *0.5F;
    y = number ;
    i = *( long *) &y;
    i = 0x5f3759df - ( i >> 1 );
    y =*( float * ) &i;
    y = y * ( threehalfs - ( x2 * y * y ) );
    
    return y;
}
*/

module ln_fp20_recip_sqrt
(
    input         clk,    // 时钟
    input         rst_n,  // 复位,低有效
    input  [19:0] in,     // FP20,按正数处理(不看符号位)
    output [19:0] out     // 1/sqrt(in),FP20,比 in 晚 5 拍
);

parameter Q_rsqrt_num = 20'h5_CDB6;
// (float32 版的魔数是 32'h5F3759DF,见文件头的 C 代码)

`ifdef LN_PROBE
always @(posedge clk) if (in != 20'b0) $display("[rsqrt] in=%h out=%h", in, out);
`endif
parameter FP20_1p5 = 20'b0_011111_10000_0000_0000;


//////////////////////////////////////////////////////

wire [19:0] in_shr1;
assign in_shr1 = {2'b0, in[18:1]};

////////////  clk 1 ///////////////

reg [19:0] y0_clk1;
    always @(posedge clk)
        y0_clk1 <= Q_rsqrt_num - in_shr1;

reg [19:0] half_in;
    always @(posedge clk)
    begin
        if (in[18:13] == 6'd0) begin
          half_in[19] <= 0;
          half_in[18:13] <= 0;
          half_in[12:0] <= in[12:0] >> 1;
        end
        else begin
          half_in[19] <= 0;
          half_in[18:13] <= in[18:13] - 1'b1;
          half_in[12:0] <= in[12:0];
        end
    end
////////////  clk 2 ///////////////

wire [19:0] y0_sq_clk2;

common_fp_appx_extra3bit_fp20multfp20_out_fp20 u1
(
    .clk (clk),
    .A   (y0_clk1),
    .B   (y0_clk1),
    .out (y0_sq_clk2)
);

reg [19:0] half_in_clk2, y0_clk2;
always @(posedge clk)
begin
    half_in_clk2 <= half_in;
    y0_clk2 <= y0_clk1;
end

////////////  clk 3 ///////////////
wire [19:0] half_in_y0_sq_clk3;
common_fp_appx_extra3bit_fp20multfp20_out_fp20 u2
(
    .clk (clk),
    .A   (half_in_clk2),
    .B   (y0_sq_clk2),
    .out (half_in_y0_sq_clk3)
);

reg [19:0] y0_clk3;
always @(posedge clk)
begin
    y0_clk3 <= y0_clk2;
end


////////////  clk 4 ///////////////
wire [19:0] newton_factor_clk4;
common_fp_appx_fp20addfp20_out_fp20 u3
(
    .clk (clk),
    .A   (FP20_1p5),
    .B   ({1'b1, half_in_y0_sq_clk3[18:0]}),
    .out (newton_factor_clk4)
);

reg [19:0] y0_clk4;
always @(posedge clk)
begin
    y0_clk4 <= y0_clk3;
end

////////////  clk 5 ///////////////
common_fp_appx_extra3bit_fp20multfp20_out_fp20 u4
(
    .clk (clk),
    .A   (y0_clk4),
    .B   (newton_factor_clk4),
    .out (out)
);

endmodule
