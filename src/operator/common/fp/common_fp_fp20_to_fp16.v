// common_fp_fp20_to_fp16(输出寄存 1 拍)/ common_fp_fp20_to_fp16_comb(纯组合)—— FP20 → FP16,四舍五入;两个模块的组合逻辑相同。
//   FP20:[19] 符号,[18:13] 指数 e(偏置 31),[12:0] 尾数。FP16:[15] 符号,[14:10] 指数(偏置 15),[9:0] 尾数。
//   · e < 6(值 < 2^-25)   → 16'd0,符号丢掉。
//   · 6 ≤ e < 17           → 输出次正规数:{1, 尾数} 右移 17−e 位,按被移掉的最高位四舍五入;进位进到头时变成最小的规格化数。
//   · 17 ≤ e < 47          → 指数 −16,尾数取高 10 位,按被丢掉的最高位(FP20_i_f[2])四舍五入;尾数进位溢出时指数再 +1。
//   · e ≥ 47(值 ≥ 2^16)   → 饱和:{s, 5'd30, 10'h3ff}。
//   ⚠ e = 46 且尾数进位溢出时,输出的是 {s, 5'h1f, 10'd0}(Inf 的位型)而不是饱和值,见代码里的说明。
//     全部 2^20 个输入里有 8 个走到这里(逐个跑过,formal/cosim/run_fp2.sh)。
//   ⚠ 模块体内的 4 个 parameter(i_e_width 等)改了也得不到别的格式:位域切片和各个阈值(6 / 17 / 47 / 15 / 16)是写死的。
//   ⚠ 组合块里 denorm_shift / round_bit / mant_with_hidden / mant_denorm 不是每个分支都赋值;综合出来是不是锁存器,没有验证。
//   common_fp_fp20_to_fp16 的 rst_n 端口没有用到。寄存器没有复位,没有 valid。
//   例化:common_fp_fp20_to_fp16 —— ops/conv/core/conv_core_acc_fp.v 和 ops/gemm/core/gemm_accumulation_delay2clk.v(这两处是位置关联,
//         端口顺序 clk, rst_n, FP20_i, FP16_o 不能动)、ops/chpool/chpool_mean_acc.v;
//         common_fp_fp20_to_fp16_comb —— ops/filter/filter_s1_cal.v、ops/ln/stage2/ln_calculation.v(位置关联)、
//         ops/softmax/softmax_s2_top.v。

module common_fp_fp20_to_fp16 (
    input               clk,     // 时钟
    input               rst_n,   // 没有用到
    input      [20-1:0] FP20_i,  // FP20 {s[19], e[18:13] 偏置 31, m[12:0]}
    output reg [16-1:0] FP16_o   // FP16,按绝对值四舍五入;寄存 1 拍
);

    parameter i_e_width = 6;   // 输入指数位宽 6;只定线宽,改了不换格式
    parameter i_m_width = 13;  // 输入尾数位宽 13;只定线宽,改了不换格式
    parameter o_e_width = 5;   // 输出指数位宽 5;只定线宽,改了不换格式
    parameter o_m_width = 10;  // 输出尾数位宽 10;只定线宽,改了不换格式


    wire [20-1:0] FP20_i_tmp = FP20_i;

    wire                 FP20_i_s = FP20_i_tmp[19];
    wire [i_e_width-1:0] FP20_i_e = FP20_i_tmp[18-:6];
    wire [i_m_width-1:0] FP20_i_f = FP20_i_tmp[12:0];

    reg                 FP16_o_s;
    reg [o_e_width-1:0] FP16_o_e;
    reg [o_m_width-1:0] FP16_o_m;
    reg [3:0]           denorm_shift;
    reg                 round_bit;
    reg [i_m_width:0]   mant_with_hidden;  // Used to store shifted data
    reg [i_m_width:0]   mant_denorm;       // Used to store shifted data

    always @(*) begin
        if (FP20_i_e < 6) begin // fp20 < 2^(-25): less than half of the smallest FP16 subnormal (2^-24)
            FP16_o_s = 0;
            FP16_o_e = 0;
            FP16_o_m = 0;
        end
        else if (FP20_i_e >= 47) begin // fp20>=2^16
            FP16_o_s = FP20_i_s;
            FP16_o_e = 5'b11110;
            FP16_o_m = 10'b1111_1111_11;
        end
        else begin
            FP16_o_s = FP20_i_s;
            if (FP20_i_e >= 17) begin
                round_bit = FP20_i_f[2];
                if (round_bit) begin
                    FP16_o_m = FP20_i_f[(i_m_width-1)-:o_m_width] + 1;
                    // ⚠ 尾数进位到指数之后没有再查饱和:FP20_i_e = 46、尾数高 10 位全 1、舍入位为 1 时,FP16_o_e = 31、FP16_o_m = 0,
                    //   即 {s, 5'h1f, 10'd0}(Inf 的位型),而不是饱和值 {s, 5'd30, 10'h3ff};上面的饱和判断只看 FP20_i_e >= 47。
                    //   在仿真里复现了(全部 2^20 个输入跑了一遍,正负各 4 个输入走到这里)。
                    //   按本库自己的读法(指数域 31 是普通的数)这个位型是 65536,离输入不到半个最低位,舍入本身是对的;
                    //   按 IEEE 半精度的读法它是 Inf。另外输入再大一点(FP20_i_e = 47)输出的是 65504,比它小 —— 这一处不单调。
                    FP16_o_e = (&FP20_i_f[(i_m_width-1)-:o_m_width]) ? (FP20_i_e - 15) : (FP20_i_e - 16);
                end
                else begin
                    FP16_o_m = FP20_i_f[(i_m_width-1)-:o_m_width];
                    FP16_o_e = FP20_i_e - 16;
                end
            end
            else begin
                FP16_o_e = 0;
                denorm_shift = 17 - FP20_i_e;
                mant_with_hidden = {1'b1, FP20_i_f};
                round_bit = mant_with_hidden[2+denorm_shift];
                if (round_bit) begin
                    mant_denorm = (mant_with_hidden >> denorm_shift) + 4'b1000;
                    FP16_o_m = mant_denorm[(i_m_width-1)-:o_m_width];
                    FP16_o_e = (|mant_denorm[(i_m_width-1)-:o_m_width]) ? 0 : 1;
                end
                else begin
                    mant_denorm = (mant_with_hidden >> denorm_shift);
                    FP16_o_m = mant_denorm[(i_m_width-1)-:o_m_width];
                end
            end
        end
    end

    always @(posedge clk)
    begin
        FP16_o <= {FP16_o_s, FP16_o_e, FP16_o_m};
    end

endmodule



module common_fp_fp20_to_fp16_comb (
    input  [20-1:0] FP20_i,  // FP20 {s[19], e[18:13] 偏置 31, m[12:0]}
    output [16-1:0] FP16_o   // FP16,按绝对值四舍五入
);
    parameter i_e_width = 6;   // 输入指数位宽 6;只定线宽,改了不换格式
    parameter i_m_width = 13;  // 输入尾数位宽 13;只定线宽,改了不换格式
    parameter o_e_width = 5;   // 输出指数位宽 5;只定线宽,改了不换格式
    parameter o_m_width = 10;  // 输出尾数位宽 10;只定线宽,改了不换格式
    wire                 FP20_i_s = FP20_i[19];
    wire [i_e_width-1:0] FP20_i_e = FP20_i[18-:6];
    wire [i_m_width-1:0] FP20_i_f = FP20_i[12:0];

    reg                 FP16_o_s;
    reg [o_e_width-1:0] FP16_o_e;
    reg [o_m_width-1:0] FP16_o_m;
    reg [3:0]           denorm_shift;
    reg                 round_bit;
    reg [i_m_width:0]   mant_with_hidden;  // Used to store shifted data
    reg [i_m_width:0]   mant_denorm;       // Used to store shifted data

    always @(*) begin
        if (FP20_i_e < 6) begin // fp20 < 2^(-25): less than half of the smallest FP16 subnormal (2^-24)
            FP16_o_s = 0;
            FP16_o_e = 0;
            FP16_o_m = 0;
        end
        else if (FP20_i_e >= 47) begin // fp20>=2^16
            FP16_o_s = FP20_i_s;
            FP16_o_e = 5'b11110;
            FP16_o_m = 10'b1111_1111_11;
        end
        else begin
            FP16_o_s = FP20_i_s;
            if (FP20_i_e >= 17) begin
                round_bit = FP20_i_f[2];
                if (round_bit) begin
                    FP16_o_m = FP20_i_f[(i_m_width-1)-:o_m_width] + 1;
                    // ⚠ 尾数进位到指数之后没有再查饱和:FP20_i_e = 46、尾数高 10 位全 1、舍入位为 1 时,FP16_o_e = 31、FP16_o_m = 0,
                    //   即 {s, 5'h1f, 10'd0}(Inf 的位型),而不是饱和值 {s, 5'd30, 10'h3ff};上面的饱和判断只看 FP20_i_e >= 47。
                    //   在仿真里复现了(全部 2^20 个输入跑了一遍,正负各 4 个输入走到这里)。
                    //   按本库自己的读法(指数域 31 是普通的数)这个位型是 65536,离输入不到半个最低位,舍入本身是对的;
                    //   按 IEEE 半精度的读法它是 Inf。另外输入再大一点(FP20_i_e = 47)输出的是 65504,比它小 —— 这一处不单调。
                    FP16_o_e = (&FP20_i_f[(i_m_width-1)-:o_m_width]) ? (FP20_i_e - 15) : (FP20_i_e - 16);
                end
                else begin
                    FP16_o_m = FP20_i_f[(i_m_width-1)-:o_m_width];
                    FP16_o_e = FP20_i_e - 16;
                end
            end
            else begin
                FP16_o_e = 0;
                denorm_shift = 17 - FP20_i_e;
                mant_with_hidden = {1'b1, FP20_i_f};
                round_bit = mant_with_hidden[2+denorm_shift];
                if (round_bit) begin
                    mant_denorm = (mant_with_hidden >> denorm_shift) + 4'b1000;
                    FP16_o_m = mant_denorm[(i_m_width-1)-:o_m_width];
                    FP16_o_e = (|mant_denorm[(i_m_width-1)-:o_m_width]) ? 0 : 1;
                end
                else begin
                    mant_denorm = (mant_with_hidden >> denorm_shift);
                    FP16_o_m = mant_denorm[(i_m_width-1)-:o_m_width];
                end
            end
        end
    end

    assign FP16_o = {FP16_o_s, FP16_o_e, FP16_o_m};

endmodule
