//=================================================================
// mx_core_quant_elem —— 16 个 FP16 激活 → MXINT8 元素(纯组合)。
//   上级:mx_core_quant(实例 u_elem)。下级:无。参数:无。
//
//   一个块 = 32 个激活,共享一个指数 X(mx_core_quant 求出,本模块的输入 x)。
//   每个元素(与 models/mx/mx_gemv_ref.py 的 act_quant 逐位一致):
//     sig = e != 0 ? {1, f} : {0, f}            11 位有效数,次正规数保留
//     ee  = max(e, 1)                            e = 5 位偏置指数;31 不特殊处理(Inf / NaN 按普通数算)
//     r   = X + 19 - ee
//     m   = r <= 0 ? sig << -r : RNE(sig / 2^r)  就近舍入、平局取偶
//     q   = s ? -min(m, 128) : min(m, 127)       所以 x ≈ q * 2^(X - 6)
//   r 的范围:块内非零元素有 r >= -6(次正规的最大元素),r >= 13 时结果必为 0;零元素 sig = 0,结果 0。
//   所以这里把 r 夹到 [-6, 13]:左移最多 6 位,右移最多 13 位,结果不变。
//=================================================================
module mx_core_quant_elem
(
    input        [16*16-1:0] h,  // 16 个 FP16,第 i 个在 [16i+15:16i]
    input signed [7:0]       x,  // 块的共享指数 X(-24..16;全零块的 X 无所谓,结果都是 0)
    output       [16*8-1:0]  q   // 16 个 MXINT8 元素,第 i 个在 [8i+7:8i]
);

genvar i;
generate
    for (i = 0; i < 16; i = i + 1)
    begin: lane
        wire        s = h[16*i+15];
        wire [4:0]  e = h[16*i+14 -: 5];
        wire [9:0]  f = h[16*i+9  -: 10];
        wire [10:0] sig = {(e != 5'd0), f};
        wire [4:0]  ee = (e == 5'd0) ? 5'd1 : e;
        // r = X + 19 - ee,9 位有符号足够(-12..34)
        wire signed [8:0] r_raw = {x[7], x} + 9'sd19 - $signed({4'b0, ee});
        wire signed [8:0] r = (r_raw < -9'sd6) ? -9'sd6 : (r_raw > 9'sd13) ? 9'sd13 : r_raw;
        // 左移:sig << -r(-r ∈ 0..6),最多 17 位
        wire [2:0]  lsh = (r < 0) ? -r[2:0] : 3'd0;
        wire [16:0] mlft = {6'b0, sig} << lsh;
        // 右移 + 就近舍入:{sig, 13 个 0} >> r,高 11 位是商,第 12 位是 guard,其余是 sticky
        wire [3:0]  rsh = (r > 0) ? r[3:0] : 4'd0;
        wire [23:0] t = {sig, 13'b0} >> rsh;
        wire [10:0] qt = t[23:13];
        wire        grd = t[12];
        wire        stk = |t[11:0];
        wire [11:0] mrgt = {1'b0, qt} + {11'b0, grd & (stk | qt[0])};
        wire [16:0] m = (r <= 0) ? mlft : {5'b0, mrgt};
        wire [7:0]  mag = s ? ((m > 17'd128) ? 8'd128 : m[7:0]) : ((m > 17'd127) ? 8'd127 : m[7:0]);
        assign q[8*i+7 -: 8] = s ? (~mag + 8'd1) : mag;
    end
endgenerate

endmodule
