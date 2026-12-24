// common_fp_appx_fp20addfp20_out_fp20(输出寄存 1 拍)/ common_fp_appx_fp20addfp20_out_fp20_comb(纯组合)—— 两个 FP20 相加,结果 FP20,截断。
//   算法与 common_fp_appx_fp16addfp16_out_fp16.v 相同,只是换成 FP20 的位域。寄存版把 out / overflow / underflow 各打 1 拍,
//   没有复位,没有 valid。_comb 版的 clk 端口没有用到。
//   FP20:[19] 符号,[18:13] 指数(偏置 31),[12:0] 尾数。
//   · 指数域为 0 的操作数(零和次正规数)尾数当 0;指数域全 1 不做特殊处理。
//   · 对阶:{1, 尾数} 右侧补 1 个保护位,指数小的一方右移指数差,移出去的位丢弃。
//   · 结果的符号取绝对值大的一方(先比指数域、再比尾数;都相等取 A 的)。规格化后取最高 1 之后的 13 位,不舍入。
//   · 指数 ≥ 63 → overflow,输出 {s, 6'd62, 13'h1fff};指数 ≤ 0 → underflow,输出 {s, 0, 0}(不产生次正规数)。
//     两数相消得 0 时走的也是 underflow 这一支(underflow = 1)。
//   例化:寄存版 —— ops/filter/filter_s1_cal.v、ops/ln 的 ln_fp20_recip_sqrt.v / ln_variance_calculation.v / ln_calculation.v;
//         _comb 版 —— ops/conv/core/conv_core_acc_fp.v、ops/gemm/core/gemm_accumulation_delay2clk.v、
//         ops/filter 的 filter_s1_cal.v / filter_s2_acc25.v / filter_s2_cal_a.v / filter_s2_cal_b.v、
//         group/matrix 的 chpool_mean_acc.v / ln_mean_acc.v / ln_variance_acc.v / softmax_s1_cal.v。
//   本文件两节:1. common_fp_appx_fp20addfp20_out_fp20(寄存版);2. common_fp_appx_fp20addfp20_out_fp20_comb(组合版)。
//   每节内部的顺序:解包 → 定结果符号 → 对阶 → 加 / 减 → 数前导零 → 规格化 → 饱和 / 下溢。
//=== 1. common_fp_appx_fp20addfp20_out_fp20:寄存版(组合逻辑 + 输出寄存 1 拍)===
module common_fp_appx_fp20addfp20_out_fp20(
    input               clk,       // 时钟
    input      [20-1:0] A,         // FP20 加数 {s[19], e[18:13] 偏置 31, m[12:0]}
    input      [20-1:0] B,         // FP20 加数
    output reg [20-1:0] out,       // A + B,FP20,截断;寄存 1 拍
    output reg          overflow,  // 结果指数 ≥ 63,out 已饱和成 {s, 62, 1fff}
    output reg          underflow  // 结果指数 ≤ 0(含相消得 0),out 清成 {s, 0, 0}
    );

reg [7:0]  e_A, e_B, e_R, e_max;
reg [13:0] fract_a, fract_b;
reg [14:0] fract_a_align, fract_b_align;
reg [15:0] fract_r, fract_r_tmp;
reg [5:0]  shift_cnt;

reg [4:0] zero_cnt;

reg signA;
reg signB;
reg signR;

reg [12:0] result_m;

wire hidden_bit_a = |A[18:13];
wire hidden_bit_b = |B[18:13];
always @(*)
begin
    signA    = A[19];
    signB    = B[19];
    e_A      = {2'd0, A[18:13]};
    e_B      = {2'd0, B[18:13]};
    fract_a  = hidden_bit_a ? {1'b1, A[12 : 0]} : 14'b0;
    fract_b  = hidden_bit_b ? {1'b1, B[12 : 0]} : 14'b0;
end

always @(*)
    if (e_A > e_B)                  // sign
        signR = signA;
    else if (e_A < e_B)
        signR = signB;
    else  begin
        if (fract_a >= fract_b)
            signR = signA;
        else
            signR = signB;
    end

always @(*)
    if (e_A < e_B) begin           // align fractions
        shift_cnt    = e_B - e_A;
        fract_a_align = {fract_a, 1'b0} >> shift_cnt;
        fract_b_align = {fract_b, 1'b0};
        e_max        = e_B;
    end
    else if (e_B < e_A) begin
        shift_cnt    = e_A - e_B;
        fract_a_align = {fract_a, 1'b0};
        fract_b_align = {fract_b, 1'b0} >> shift_cnt;
        e_max        = e_A;
    end
    else begin
        shift_cnt    = 'b0;
        fract_a_align = {fract_a, 1'b0};
        fract_b_align = {fract_b, 1'b0};
        e_max        = e_A;
    end

always @(*)
    if (signA == signB) begin      // add fractions
        fract_r = fract_a_align + fract_b_align;
    end
    else begin
        if (fract_a_align >= fract_b_align)
            fract_r = fract_a_align - fract_b_align;
        else
            fract_r = fract_b_align - fract_a_align;
    end

always @(*)
    case (1'b1)
        fract_r[15] : zero_cnt = 0 ;
        fract_r[14] : zero_cnt = 1 ;
        fract_r[13] : zero_cnt = 2 ;
        fract_r[12] : zero_cnt = 3 ;
        fract_r[11] : zero_cnt = 4 ;
        fract_r[10] : zero_cnt = 5 ;
        fract_r[9]  : zero_cnt = 6 ;
        fract_r[8]  : zero_cnt = 7 ;
        fract_r[7]  : zero_cnt = 8 ;
        fract_r[6]  : zero_cnt = 9 ;
        fract_r[5]  : zero_cnt = 10;
        fract_r[4]  : zero_cnt = 11;
        fract_r[3]  : zero_cnt = 12;
        fract_r[2]  : zero_cnt = 13;
        fract_r[1]  : zero_cnt = 14;
        fract_r[0]  : zero_cnt = 15;
        default     : zero_cnt = 16;
    endcase

always @(*)
    if (fract_r != 'd0) begin
        fract_r_tmp = fract_r << zero_cnt;
        result_m    = fract_r_tmp[14 -: 13];
        e_R         = e_max + 1 - zero_cnt;
    end
    else begin
        e_R         = 'd0;
        fract_r_tmp = fract_r;
        result_m    = fract_r;
    end

reg tp_overflow, tp_underflow;
always @(*)
begin
    tp_overflow   = $signed(e_R) >= 63;
    tp_underflow  = $signed(e_R) <= 0;
end

always @(posedge clk)
begin
    overflow  <= tp_overflow;
    underflow <= tp_underflow;
end

always @(posedge clk)
begin
    if (tp_underflow)
        out <= {signR, 6'd0, 13'd0};               // if tp_underflow,return 0
    else if (tp_overflow)
        out <= {signR, 6'd62, 13'h1fff};   // if overflow,return FP20's max finite number {e=62, m=all 1}
    else
        out <= {signR, e_R[5 : 0], result_m};
end
endmodule





//=== 2. common_fp_appx_fp20addfp20_out_fp20_comb:组合版(与第 1 节的组合逻辑逐段对应)===
module common_fp_appx_fp20addfp20_out_fp20_comb(
    input               clk,       // 没有用到(本模块纯组合)
    input      [20-1:0] A,         // FP20 加数 {s[19], e[18:13] 偏置 31, m[12:0]}
    input      [20-1:0] B,         // FP20 加数
    output reg [20-1:0] out,       // A + B,FP20,截断
    output reg          overflow,  // 结果指数 ≥ 63,out 已饱和成 {s, 62, 1fff}
    output reg          underflow  // 结果指数 ≤ 0(含相消得 0),out 清成 {s, 0, 0}
    );

reg [7:0]  e_A, e_B, e_R, e_max;
reg [13:0] fract_a, fract_b;
reg [14:0] fract_a_align, fract_b_align;
reg [15:0] fract_r, fract_r_tmp;
reg [5:0]  shift_cnt;

reg [4:0] zero_cnt;

reg signA;
reg signB;
reg signR;

reg [12:0] result_m;

wire hidden_bit_a = |A[18:13];
wire hidden_bit_b = |B[18:13];
always @(*)
begin
    signA    = A[19];
    signB    = B[19];
    e_A      = {2'd0, A[18:13]};
    e_B      = {2'd0, B[18:13]};
    fract_a  = hidden_bit_a ? {1'b1, A[12 : 0]} : 14'b0;
    fract_b  = hidden_bit_b ? {1'b1, B[12 : 0]} : 14'b0;
end

always @(*)
    if (e_A > e_B)                  // sign
        signR = signA;
    else if (e_A < e_B)
        signR = signB;
    else  begin
        if (fract_a >= fract_b)
            signR = signA;
        else
            signR = signB;
    end

always @(*)
    if (e_A < e_B) begin           // align fractions
        shift_cnt    = e_B - e_A;
        fract_a_align = {fract_a, 1'b0} >> shift_cnt;
        fract_b_align = {fract_b, 1'b0};
        e_max        = e_B;
    end
    else if (e_B < e_A) begin
        shift_cnt    = e_A - e_B;
        fract_a_align = {fract_a, 1'b0};
        fract_b_align = {fract_b, 1'b0} >> shift_cnt;
        e_max        = e_A;
    end
    else begin
        shift_cnt    = 'b0;
        fract_a_align = {fract_a, 1'b0};
        fract_b_align = {fract_b, 1'b0};
        e_max        = e_A;
    end

always @(*)
    if (signA == signB) begin      // add fractions
        fract_r = fract_a_align + fract_b_align;
    end
    else begin
        if (fract_a_align >= fract_b_align)
            fract_r = fract_a_align - fract_b_align;
        else
            fract_r = fract_b_align - fract_a_align;
    end

always @(*)
    case (1'b1)
        fract_r[15] : zero_cnt = 0 ;
        fract_r[14] : zero_cnt = 1 ;
        fract_r[13] : zero_cnt = 2 ;
        fract_r[12] : zero_cnt = 3 ;
        fract_r[11] : zero_cnt = 4 ;
        fract_r[10] : zero_cnt = 5 ;
        fract_r[9]  : zero_cnt = 6 ;
        fract_r[8]  : zero_cnt = 7 ;
        fract_r[7]  : zero_cnt = 8 ;
        fract_r[6]  : zero_cnt = 9 ;
        fract_r[5]  : zero_cnt = 10;
        fract_r[4]  : zero_cnt = 11;
        fract_r[3]  : zero_cnt = 12;
        fract_r[2]  : zero_cnt = 13;
        fract_r[1]  : zero_cnt = 14;
        fract_r[0]  : zero_cnt = 15;
        default     : zero_cnt = 16;
    endcase

always @(*) begin
    if (fract_r != 'd0) begin
        fract_r_tmp = fract_r << zero_cnt;
        result_m    = fract_r_tmp[14 -: 13];
        e_R         = e_max + 1 - zero_cnt;
    end
    else begin
        e_R         = 'd0;
        fract_r_tmp = fract_r;
        result_m    = fract_r;
    end
end
always @(*)
begin
    if (($signed(e_R) <= 0)) begin
        out = {signR, 6'd0, 13'd0}; // if underflow,return 0
        overflow = 0;
        underflow = 1;
    end
    else if (($signed(e_R) >= 63)) begin
        out = {signR, 6'd62, 13'h1fff}; // if overflow,return FP20's max finite number {e=62, m=all 1}
        overflow = 1;
        underflow = 0;
    end
    else begin
        out = {signR, e_R[5 : 0], result_m};
        overflow = 0;
        underflow = 0;
    end
end


endmodule
