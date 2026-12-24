// common_fp_appx_fp16addfp16_out_fp16(输出寄存 1 拍)/ common_fp_appx_fp16addfp16_out_fp16_comb(纯组合)—— 两个 FP16 相加,结果 FP16,截断。
//   两个模块的组合逻辑相同;寄存版把 out / overflow / underflow 各打 1 拍,没有复位,没有 valid。
//   FP16:[15] 符号,[14:10] 指数(偏置 15),[9:0] 尾数。
//   · 指数域为 0 的操作数(零和次正规数)尾数当 0;指数域全 1 不做特殊处理。
//   · 对阶:{1, 尾数} 右侧补 1 个保护位,指数小的一方右移指数差,移出去的位丢弃。
//   · 结果的符号取绝对值大的一方(先比指数域、再比尾数;都相等取 A 的)。规格化后取最高 1 之后的 10 位,不舍入。
//   · 指数 ≥ 31 → overflow,输出 {s, 5'd30, 10'h3ff};指数 ≤ 0 → underflow,输出 {s, 0, 0}(不产生次正规数)。
//     两数相消得 0 时走的也是 underflow 这一支(underflow = 1)。
//   例化:寄存版 —— group/elem 的 elem_dat2buf.v 和 filter_s1_cal.v、ops/softmax/softmax_get_exp.v;
//         _comb 版 —— ops/conv 的 conv_post_bn_calc.v、conv_post_res_calc.v 和 conv_core_acc_fp.v、
//         ops/gemm/gemm_gelu.v。
//   ops/conv/tb/fp16_stubs_for_int8_sim.v 里有 _comb 版的同名桩,改端口要一起改。
//   本文件两节:1. common_fp_appx_fp16addfp16_out_fp16(寄存版);2. common_fp_appx_fp16addfp16_out_fp16_comb(组合版)。
//   每节内部的顺序:解包 → 定结果符号 → 对阶 → 加 / 减 → 数前导零 → 规格化 → 饱和 / 下溢。
//=== 1. common_fp_appx_fp16addfp16_out_fp16:寄存版(组合逻辑 + 输出寄存 1 拍)===
module common_fp_appx_fp16addfp16_out_fp16(
    input               clk,       // 时钟
    input      [16-1:0] A,         // FP16 加数 {s[15], e[14:10] 偏置 15, m[9:0]}
    input      [16-1:0] B,         // FP16 加数
    output reg [16-1:0] out,       // A + B,FP16,截断;寄存 1 拍
    output reg          overflow,  // 结果指数 ≥ 31,out 已饱和成 {s, 30, 3ff}
    output reg          underflow  // 结果指数 ≤ 0(含相消得 0),out 清成 {s, 0, 0}
    );

reg [6:0]  e_A, e_B, e_R, e_max;
reg [10:0] fract_a, fract_b;
reg [11:0] fract_a_align, fract_b_align;
reg [12:0] fract_r, fract_r_tmp;
reg [4:0]  shift_cnt;

reg [3:0] zero_cnt;

reg signA;
reg signB;
reg signR;

reg [9:0] result_m;

wire hidden_bit_a = |A[14:10];
wire hidden_bit_b = |B[14:10];
always @(*)
begin
    signA    = A[15];
    signB    = B[15];
    e_A      = {2'd0, A[14:10]};
    e_B      = {2'd0, B[14:10]};
    fract_a  = hidden_bit_a ? {1'b1, A[9 : 0]} : 11'b0;
    fract_b  = hidden_bit_b ? {1'b1, B[9 : 0]} : 11'b0;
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
        fract_r[12] : zero_cnt = 0 ;
        fract_r[11] : zero_cnt = 1 ;
        fract_r[10] : zero_cnt = 2 ;
        fract_r[9]  : zero_cnt = 3 ;
        fract_r[8]  : zero_cnt = 4 ;
        fract_r[7]  : zero_cnt = 5 ;
        fract_r[6]  : zero_cnt = 6 ;
        fract_r[5]  : zero_cnt = 7 ;
        fract_r[4]  : zero_cnt = 8 ;
        fract_r[3]  : zero_cnt = 9 ;
        fract_r[2]  : zero_cnt = 10;
        fract_r[1]  : zero_cnt = 11;
        fract_r[0]  : zero_cnt = 12;
        default     : zero_cnt = 13;
    endcase

always @(*)
    if (fract_r != 'd0) begin
        fract_r_tmp = fract_r << zero_cnt;
        result_m    = fract_r_tmp[11 -: 10];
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
    tp_overflow   = $signed(e_R) >= 31;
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
        out <= {signR, 5'd0, 10'd0};               // if tp_underflow,return 0
    else if (tp_overflow)
        out <= {signR, 5'd30, 10'b11_1111_1111};   // if tp_overflow,return fp16's max number: 65504
    else
        out <= {signR, e_R[4 : 0], result_m};
end
endmodule

//=== 2. common_fp_appx_fp16addfp16_out_fp16_comb:组合版(与第 1 节的组合逻辑逐段对应)===
module common_fp_appx_fp16addfp16_out_fp16_comb(
    input      [16-1:0] A,         // FP16 加数 {s[15], e[14:10] 偏置 15, m[9:0]}
    input      [16-1:0] B,         // FP16 加数
    output reg [16-1:0] out,       // A + B,FP16,截断
    output reg          overflow,  // 结果指数 ≥ 31,out 已饱和成 {s, 30, 3ff}
    output reg          underflow  // 结果指数 ≤ 0(含相消得 0),out 清成 {s, 0, 0}
);

reg [6:0]  e_A, e_B, e_R, e_max;
reg [10:0] fract_a, fract_b;
reg [11:0] fract_a_align, fract_b_align;
reg [12:0] fract_r, fract_r_tmp;
reg [4:0]  shift_cnt;

reg [3:0] zero_cnt;

reg signA;
reg signB;
reg signR;

reg [9:0] result_m;

wire hidden_bit_a = |A[14:10];
wire hidden_bit_b = |B[14:10];
always @(*)
begin
    signA    = A[15];
    signB    = B[15];
    e_A      = {2'd0, A[14:10]};
    e_B      = {2'd0, B[14:10]};
    fract_a  = hidden_bit_a ? {1'b1, A[9 : 0]} : 11'b0;
    fract_b  = hidden_bit_b ? {1'b1, B[9 : 0]} : 11'b0;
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
        fract_r[12] : zero_cnt = 0 ;
        fract_r[11] : zero_cnt = 1 ;
        fract_r[10] : zero_cnt = 2 ;
        fract_r[9]  : zero_cnt = 3 ;
        fract_r[8]  : zero_cnt = 4 ;
        fract_r[7]  : zero_cnt = 5 ;
        fract_r[6]  : zero_cnt = 6 ;
        fract_r[5]  : zero_cnt = 7 ;
        fract_r[4]  : zero_cnt = 8 ;
        fract_r[3]  : zero_cnt = 9 ;
        fract_r[2]  : zero_cnt = 10;
        fract_r[1]  : zero_cnt = 11;
        fract_r[0]  : zero_cnt = 12;
        default     : zero_cnt = 13;
    endcase

always @(*)
    if (fract_r != 'd0) begin
        fract_r_tmp = fract_r << zero_cnt;
        result_m    = fract_r_tmp[11 -: 10];
        e_R         = e_max + 1 - zero_cnt;
    end
    else begin
        e_R         = 'd0;
        fract_r_tmp = fract_r;
        result_m    = fract_r;
    end

always @(*)
begin
    overflow   = $signed(e_R) >= 31;
    underflow  = $signed(e_R) <= 0;
    if (underflow)
        out = {signR, 5'd0, 10'd0};               // if underflow,return 0
    else if (overflow)
        out = {signR, 5'd30, 10'b11_1111_1111};   // if overflow,return fp16's max number: 65504
    else
        out = {signR , e_R[4 : 0] , result_m};
end
endmodule
