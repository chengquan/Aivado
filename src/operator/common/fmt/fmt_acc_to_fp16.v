//=================================================================
// fmt_acc_to_fp16 -- 定点累加值 acc × 2^e2 → FP16(就近舍入、平局取偶;上溢 → ±Inf;acc = 0 → +0)。
//   上级:fmt_row_acc(AW = 64)、GEMM 的 MX 档 mx_post(AW = 48)。下级:无。参数:AW(acc 的位宽)。固定延迟 5 拍(③ 拆成两拍),无反压。
//   与 models/mx/mx_gemv_ref.py 的 int_to_fp16 逐位一致。
//
//   ① 取符号和绝对值 m(|acc| < 2^(AW-1))
//   ② nb = m 的位数(0..AW-1)
//   ③ u = nb - 1 + e2(最高位的真指数);drop = u >= -14 ? nb - 11 : -24 - e2
//      drop > 0:右移 drop 位,留 guard / sticky;drop <= 0:左移 -drop 位(此时 -drop <= 10)
//   ④ 舍入;进位到 2^11 时右移一位、指数加一;< 1024 是次正规;偏置指数 >= 31 → Inf
//=================================================================
module fmt_acc_to_fp16 #
(
    parameter AW = 64  // acc 的位宽
)
(
    input                   clk,      // 算子时钟
    input                   rst_n,    // 异步复位,低有效
    input                   in_vld,   // 这一拍的 acc / e2 有效
    input  signed [AW-1:0]  acc,      // 一行的定点累加值(|acc| < 2^(AW-1))
    input  signed [11:0]    e2,       // 结果 = acc × 2^e2
    output reg              out_vld,  // in_vld 延迟 5 拍
    output reg    [15:0]    out_h     // FP16 结果
);
    localparam MW  = AW - 1;            // 绝对值的位数
    localparam NBW = $clog2(AW);        // 位数 nb(0..MW)的位宽
    localparam RSW = $clog2(AW + 1);    // 右移量的位宽(要放得下 AW)
    localparam [RSW-1:0] RSH_MAX = AW;  // 右移量上限:移 AW 位已全部移出

    //---------------------------------------------------------------
    // ① 符号与绝对值
    //---------------------------------------------------------------
    reg                v1;
    reg                s1;
    reg                z1;
    reg       [MW-1:0] m1;
    reg signed [11:0]  e1;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) v1 <= 1'b0;
        else        v1 <= in_vld;
    always @(posedge clk) begin
        s1 <= acc[AW-1];
        z1 <= (acc == {AW{1'b0}});
        m1 <= acc[AW-1] ? (~acc[MW-1:0] + {{(MW-1){1'b0}}, 1'b1}) : acc[MW-1:0];  // |acc| < 2^MW
        e1 <= e2;
    end

    //---------------------------------------------------------------
    // ② 位数
    //---------------------------------------------------------------
    reg [NBW-1:0] nb_c;
    integer k;
    always @(*) begin
        nb_c = {NBW{1'b0}};
        for (k = 0; k < MW; k = k + 1)
            if (m1[k]) nb_c = k[NBW-1:0] + {{(NBW-1){1'b0}}, 1'b1};
    end
    reg                v2;
    reg                s2;
    reg                z2;
    reg       [MW-1:0] m2;
    reg signed [11:0]  e2r;
    reg      [NBW-1:0] nb2;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) v2 <= 1'b0;
        else        v2 <= v1;
    always @(posedge clk) begin
        s2  <= s1;
        z2  <= z1;
        m2  <= m1;
        e2r <= e1;
        nb2 <= nb_c;
    end

    //---------------------------------------------------------------
    // ③a 移位量:drop = u >= -14 ? nb - 11 : -24 - e2(u = nb - 1 + e2 是最高位的真指数)
    //---------------------------------------------------------------
    wire signed [12:0] nbs  = $signed({{(13-NBW){1'b0}}, nb2});
    wire signed [12:0] u    = nbs - 13'sd1 + e2r;
    wire signed [12:0] drop = (u >= -13'sd14) ? (nbs - 13'sd11) : (-13'sd24 - e2r);
    reg                 va;
    reg                 sa;
    reg                 za;
    reg                 rgt;
    reg        [MW-1:0] ma;
    reg       [RSW-1:0] rsh;
    reg           [3:0] lsh;
    reg  signed  [12:0] lea;  // 商的最低位的指数 = e2 + drop
    always @(posedge clk or negedge rst_n)
        if (~rst_n) va <= 1'b0;
        else        va <= v2;
    always @(posedge clk) begin
        sa  <= s2;
        za  <= z2;
        ma  <= m2;
        rgt <= (drop > 0);
        rsh <= (drop >= AW) ? RSH_MAX : (drop > 0) ? drop[RSW-1:0] : {RSW{1'b0}};
        lsh <= (drop < 0) ? (-drop[3:0]) : 4'd0;  // <= 10
        lea <= e2r + drop;
    end

    //---------------------------------------------------------------
    // ③b 移位:右移留 guard / sticky,或左移
    //---------------------------------------------------------------
    wire [MW+AW-1:0] t = {ma, {AW{1'b0}}} >> rsh;  // [MW+AW-1:AW] 商,[AW-1] guard,[AW-2:0] sticky
    reg                v3;
    reg                s3;
    reg                z3;
    reg                g3;
    reg                k3;
    reg        [11:0]  q3;
    reg signed [12:0]  le3;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) v3 <= 1'b0;
        else        v3 <= va;
    always @(posedge clk) begin
        s3  <= sa;
        z3  <= za;
        q3  <= rgt ? t[AW+11:AW] : (ma[11:0] << lsh);
        g3  <= rgt ? t[AW-1] : 1'b0;
        k3  <= rgt ? (|t[AW-2:0]) : 1'b0;
        le3 <= lea;
    end

    //---------------------------------------------------------------
    // ④ 舍入与打包
    //---------------------------------------------------------------
    wire        [11:0] qr  = q3 + {11'b0, g3 & (k3 | q3[0])};
    wire               ovc = qr[11];                                   // 进位到 2^11
    wire        [10:0] qn  = ovc ? qr[11:1] : qr[10:0];
    wire signed [12:0] be  = le3 + (ovc ? 13'sd1 : 13'sd0) + 13'sd25;  // 偏置指数(最高位在第 10 位时)
    always @(posedge clk or negedge rst_n)
        if (~rst_n) out_vld <= 1'b0;
        else        out_vld <= v3;
    always @(posedge clk) begin
        if (z3)                 out_h <= 16'h0000;
        else if (~qn[10])       out_h <= {s3, 5'd0, qn[9:0]};  // 次正规(此时 le3 = -24)
        else if (be >= 13'sd31) out_h <= {s3, 5'h1F, 10'd0};   // 上溢 → Inf
        else                    out_h <= {s3, be[4:0], qn[9:0]};
    end
endmodule
