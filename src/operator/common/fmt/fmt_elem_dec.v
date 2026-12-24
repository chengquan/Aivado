//=================================================================
// fmt_elem_dec -- 一个权重元素码 → 预移位的整数值 wv 与高位移位标志 wh(纯组合),元素整数值 = wv × 2^(16·wh)。
//   上级:fmt_block_mac(每个 lane 一个)、GEMM 的 MX 档 mx_core_dot(64 个 lane,只编 MXINT8 + MXFP4)。下级:无。
//   参数:WT_FMT_SET(编进来的权重格式,acc_fmt.vh);掩码里没有的元素种类不生成译码逻辑。
//
// 元素真值 = wq × 2^we × 2^-F,F 只由元素种类决定(E2M1 1、INT8 6、E4M3 9、E5M2 16、E3M2 4、E2M3 3),
//   在累加器的指数里统一扣掉(见 fmt_row_acc)。码字段 S / E / M 的定义见 OCP MX v1.0 §5.3:
//   元素   wq(有符号)                                 we
//   E2M1   ±{0,1,2,3,4,6,8,12}                         0
//   INT8   int8                                        0
//   E3M2   E=0: ±M;否则 ±(4+M) << (E-1)(<= 448)      0
//   E2M3   E=0: ±M;否则 ±(8+M) << (E-1)(<= 60)       0
//   E4M3   E=0: ±M;否则 ±(8+M)                        E=0: 0;否则 E-1(0..14)
//   E5M2   E=0: ±M;否则 ±(4+M)                        E=0: 0;否则 E-1(0..29)
// 只有 FP8 元素有特殊值:E4M3 S.1111.111 = NaN;E5M2 S.11111.00 = ±Inf,S.11111.{01,10,11} = NaN。
//   特殊元素 wq = 0,由 nan / inf 旗标带出。
// 输出:wv = wq << (we mod 16)、wh = we ≥ 16。FP8 的尾数只有 4 位,先在这里移(4 位进、18 位出的小移位器),
//   |wv| < 2^18 放得进 DSP 的乘法口;乘积之后只剩「再移 16 位或不移」(只有 E5M2 的 we 会 ≥ 16)。
//   比对乘积做 0 ~ 29 位的桶形移位省得多(每列 32 个 lane)。
// 符号放在哪(SGN_ON_ACT):编进了 FP8 元素时 wv 有 19 位,浮点元素的 wv 只放绝对值,符号由 sgn 带出,
//   fmt_block_mac 把它乘到 8 位激活上(9 位取负,比 19 位取负省);没编 FP8 时 wv 只有 10 位,在 wv 上取负更省,
//   sgn 恒 0。INT8 的 wv 总是自带符号。
//=================================================================
module fmt_elem_dec #
(
    parameter [15:0] WT_FMT_SET = 16'h3FB0  // 编进来的权重格式(默认 = acc_fmt.vh 的 FMT_SET_LIB)
)
(
    input             [3:0] fmt,   // 权重格式编码(acc_fmt.vh 的 ACC_FMT_*)
    input             [7:0] code,  // 元素码,低位对齐:FP4 用 [3:0],FP6 用 [5:0],其余 [7:0]
    output reg signed [18:0] wv,   // 预移位的整数值 wq << (we mod 16);SGN_ON_ACT 时浮点元素只放绝对值
    output                   wh,   // 还要再左移 16 位(we ≥ 16,只有 E5M2)
    output reg               nan,  // 这个元素是 NaN
    output reg               inf,  // 这个元素是 ±Inf
    output                   sgn   // 要乘到激活上的符号(SGN_ON_ACT 时 = 浮点元素的符号,否则恒 0)
);
`include "fmt/acc_fmt.vh"   // 经 +incdir+operator/common 找到(整树收集 RTL 的脚本都带这一条,不必各加 common/fmt)

    localparam SGN_ON_ACT = |(WT_FMT_SET & FMT_SET_FP8ELEM);  // 编进了 FP8:符号挪到激活上

    // ---- 元素种类;掩码里只有一种时是常数 ----
    wire is_int8 = fmt_in(WT_FMT_SET, FMT_SET_I8ELEM, fmt);
    wire is_e2m1 = fmt_in(WT_FMT_SET, FMT_SET_E2M1,   fmt);
    wire is_e3m2 = fmt_in(WT_FMT_SET, FMT_SET_E3M2,   fmt);
    wire is_e2m3 = fmt_in(WT_FMT_SET, FMT_SET_E2M3,   fmt);
    wire is_e4m3 = fmt_in(WT_FMT_SET, FMT_SET_E4M3,   fmt);
    wire is_e5m2 = fmt_in(WT_FMT_SET, FMT_SET_E5M2,   fmt);

    reg        [8:0]  mag;  // 浮点元素尾数的绝对值
    reg        [4:0]  we;   // 左移量(只有 FP8 元素非 0)
    reg        [17:0] wvm;  // |wv|
    reg               es;   // 元素符号

    always @(*) begin
        mag = 9'd0;
        we  = 5'd0;
        nan = 1'b0;
        inf = 1'b0;
        es  = 1'b0;
        if (is_e2m1) begin
            es  = code[3];
            case (code[2:0])
                3'd0:    mag = 9'd0;
                3'd1:    mag = 9'd1;
                3'd2:    mag = 9'd2;
                3'd3:    mag = 9'd3;
                3'd4:    mag = 9'd4;
                3'd5:    mag = 9'd6;
                3'd6:    mag = 9'd8;
                default: mag = 9'd12;
            endcase
        end else if (is_e3m2) begin
            es  = code[5];
            mag = (code[4:2] == 3'd0) ? {7'd0, code[1:0]} : ({6'd0, 1'b1, code[1:0]} << (code[4:2] - 3'd1));
        end else if (is_e2m3) begin
            es  = code[5];
            mag = (code[4:3] == 2'd0) ? {6'd0, code[2:0]} : ({5'd0, 1'b1, code[2:0]} << (code[4:3] - 2'd1));
        end else if (is_e4m3) begin
            es  = code[7];
            if (code[6:0] == 7'h7F) begin
                nan = 1'b1;
            end else if (code[6:3] == 4'd0) begin
                mag = {6'd0, code[2:0]};
            end else begin
                mag = {5'd0, 1'b1, code[2:0]};
                we  = {1'b0, code[6:3]} - 5'd1;
            end
        end else if (is_e5m2) begin
            es  = code[7];
            if (code[6:2] == 5'h1F) begin
                nan = (code[1:0] != 2'd0);
                inf = (code[1:0] == 2'd0);
            end else if (code[6:2] == 5'd0) begin
                mag = {7'd0, code[1:0]};
            end else begin
                mag = {6'd0, 1'b1, code[1:0]};
                we  = code[6:2] - 5'd1;
            end
        end
        wvm = (is_e4m3 | is_e5m2) ? ({14'd0, mag[3:0]} << we[3:0]) : {9'd0, mag};
        if (is_int8)               wv = {{11{code[7]}}, code};
        else if (SGN_ON_ACT | ~es) wv =  $signed({1'b0, wvm});
        else                       wv = -$signed({1'b0, wvm});
    end
    assign wh  = we[4];
    assign sgn = SGN_ON_ACT & es;
endmodule
