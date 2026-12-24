//=================================================================
// fmt_block_mac -- 一个输出通道的块点积列:每拍一块(32 个权重元素 × 32 个 MXINT8 激活),
//   出这一块的精确整数结果 P 与指数 T(块真值 = P × 2^(T - e2base),e2base 见 fmt_row_acc)。
//   上级:fmt_mac_array(TOUT 列并排,激活共享)。下级:fmt_elem_dec × 32(u_elem_dec)。
//   参数:WT_FMT_SET(编进来的权重格式);固定延迟 LAT = 7,无反压。
//   与 models/mx/mx_mac_ref.py 的 block_dot / block_scale 逐位一致。
//
// 输入摆法:
//   wt   32 个元素码,第 i 个在 [b·i +: b],b = 4(MXFP4 / NVFP4)、6(MXFP6)、8(其余)
//   act  32 个 int8 激活,第 i 个在 [8i +: 8];sa = 这 32 个激活的 E8M0 块缩放
//   sw   OCP MX:[7:0] = 权重块的 E8M0 缩放;NVFP4:[7:0] / [15:8] = 元素 0..15 / 16..31 那两个 16 块的 E4M3 缩放;
//        FP8 按通道 / 按张量:不用
// 块缩放:
//   OCP MX   P = Σ wq·qa << we,                 T = sa + sw[7:0];sw = 0xFF 是 NaN
//   NVFP4    E4M3 缩放码 → sm × 2^(se-9)(sm = M 或 8+M,带号;se = 0 或 E-1;0x7F / 0xFF 是 NaN)
//            m = min(se0, se1),P = P0·sm0 << (se0-m) + P1·sm1 << (se1-m),T = sa + m(块缩放真乘,不是移位)
//   FP8      P 同 OCP MX,T = sa + 127(缩放在行末由 fmt_out_scale 乘)
// 旗标 flg = {nan, pinf, ninf}:NaN 元素、Inf × 0、缩放 NaN → nan;Inf 乘积按符号进 pinf / ninf。
// 位宽(内部 PW,按编进来的格式取最宽的一档):E5M2 |P| < 2^44 → 45;NVFP4 |P'| < 2^34 → 36;E4M3 |P| < 2^30 → 31;
//   其余(INT8 / FP6 / E2M1)|P| < 2^21 → 22。上界见 formal/AivadoFormal/FmtLib.lean 的 fmt_block_P_fits、nv_combine_fits。
//   端口 P 固定 45 位(符号扩展),各种裁剪下与 fmt_row_acc 的接口不变。
// 乘法:元素在 fmt_elem_dec 里已经预移位成 wv(|wv| < 2^18);编进 FP8 时浮点元素的符号先乘到激活上
//   (qa' = ±qa,9 位;见 fmt_elem_dec 的 SGN_ON_ACT),乘积 wv·qa' 进 DSP;E5M2 的 we ≥ 16 时乘积再左移 16 位。
//
// 流水:① 译码寄存 ② 32 个乘积(DSP)③ E5M2 的 16 位移 ④ 32 → 8 ⑤ 8 → 2(两个 16 元素半块)⑥ 块缩放乘法 / 两半相加
//       ⑦ 块缩放对齐相加(NVFP4)。
//=================================================================
module fmt_block_mac #
(
    parameter [15:0] WT_FMT_SET = 16'h3FB0  // 编进来的权重格式(默认 = acc_fmt.vh 的 FMT_SET_LIB)
)
(
    input                   clk,      // 算子时钟
    input                   rst_n,    // 异步复位,低有效(只复位有效位链)
    input                   in_vld,   // 这一拍的输入有效
    input           [3:0]   fmt,      // 权重格式编码(ACC_FMT_*),一次调用内不变
    input           [255:0] wt,       // 32 个权重元素码(摆法见文件头)
    input           [255:0] act,      // 32 个 MXINT8 激活
    input           [7:0]   sa,       // 激活块的 E8M0 缩放
    input           [15:0]  sw,       // 权重块缩放(摆法见文件头)
    output                  out_vld,  // in_vld 延迟 LAT 拍
    output signed   [44:0]  P,        // 块结果(精确整数,符号扩展到 45 位)
    output          [9:0]   T,        // 块指数
    output          [2:0]   flg       // {nan, pinf, ninf}
);
`include "fmt/acc_fmt.vh"   // 经 +incdir+operator/common 找到(整树收集 RTL 的脚本都带这一条,不必各加 common/fmt)

    localparam LAT     = 7;                                       // 固定延迟
    localparam HAS_FP8  = |(WT_FMT_SET & FMT_SET_FP8ELEM);        // 有 E4M3 / E5M2 元素:wv 宽到 19 位
    localparam HAS_E5M2 = |(WT_FMT_SET & FMT_SET_E5M2);           // 有 E5M2 元素:乘积后还有 16 位的移位
    localparam HAS_NV   = |(WT_FMT_SET & FMT_SET_BLK16);          // 有 NVFP4:要块缩放乘法
    localparam PW       = HAS_E5M2 ? 45 : HAS_NV ? 36 : HAS_FP8 ? 31 : 22;  // 内部 P 的位宽
    localparam PRW      = HAS_FP8 ? 26 : 19;                      // 一个乘积 wv·qa 的位宽(不小于 wv 的 19 位)

    wire is_nv  = fmt_in(WT_FMT_SET, FMT_SET_BLK16,   fmt);
    wire is_pc  = fmt_in(WT_FMT_SET, FMT_SET_CHANNEL, fmt);
    wire is_fp4 = fmt_in(WT_FMT_SET, FMT_SET_E2M1,    fmt);
    wire is_fp6 = fmt_in(WT_FMT_SET, FMT_SET_E3M2 | FMT_SET_E2M3, fmt);

    //---------------------------------------------------------------
    // ① 元素译码,寄存
    //---------------------------------------------------------------
    wire signed [18:0] dv [0:31];  // 各 lane 的预移位整数值
    wire        [31:0] dh;         // 各 lane 还要再左移 16 位
    wire        [31:0] dnan;       // 各 lane 是 NaN
    wire        [31:0] dinf;       // 各 lane 是 Inf
    wire        [31:0] dsgn;       // 各 lane 要乘到激活上的符号(没编 FP8 时恒 0)
    genvar gi;
    generate
        for (gi = 0; gi < 32; gi = gi + 1) begin : lane
            wire [7:0] code = is_fp4 ? {4'd0, wt[4*gi +: 4]}
                            : is_fp6 ? {2'd0, wt[6*gi +: 6]}
                            :          wt[8*gi +: 8];
            fmt_elem_dec #(
                .WT_FMT_SET (WT_FMT_SET)
            ) u_elem_dec (
                .fmt        (fmt),
                .code       (code),
                .wv         (dv[gi]),
                .wh         (dh[gi]),
                .nan        (dnan[gi]),
                .inf        (dinf[gi]),
                .sgn        (dsgn[gi])
            );
        end
    endgenerate

    reg signed [18:0] wv1 [0:31];
    reg        [31:0] wh1;
    reg signed [8:0]  aq1 [0:31];  // 激活,已乘上 dsgn(-(-128) = 128 要 9 位)
    reg        [31:0] nan1;
    reg        [31:0] inf1;
    integer i;
    always @(posedge clk) begin
        for (i = 0; i < 32; i = i + 1) begin
            wv1[i] <= dv[i];
            aq1[i] <= dsgn[i] ? -$signed({act[8*i+7], act[8*i +: 8]})
                              :  $signed({act[8*i+7], act[8*i +: 8]});
        end
        wh1  <= dh;
        nan1 <= dnan;
        inf1 <= dinf;
    end

    //---------------------------------------------------------------
    // 块指数与缩放(和数据并行走,延迟补到 LAT)
    //---------------------------------------------------------------
    // e4m3s -- NVFP4 的 E4M3 块缩放码拆成 {nan, se[3:0], sm[4:0]}(sm 带号)
    function [9:0] e4m3s;
        input [7:0] c;  // E4M3 缩放码
        reg   [3:0] m;
        begin
            m     = (c[6:3] == 4'd0) ? {1'b0, c[2:0]} : {1'b1, c[2:0]};
            e4m3s = {(c[6:0] == 7'h7F),
                     (c[6:3] == 4'd0) ? 4'd0 : (c[6:3] - 4'd1),
                     c[7] ? -{1'b0, m} : {1'b0, m}};
        end
    endfunction
    wire [9:0] s0     = e4m3s(sw[7:0]);
    wire [9:0] s1     = e4m3s(sw[15:8]);
    wire [3:0] nv_m   = (s0[8:5] < s1[8:5]) ? s0[8:5] : s1[8:5];
    wire [9:0] t_c    = is_nv ? ({2'b0, sa} + {6'b0, nv_m})
                      : is_pc ? ({2'b0, sa} + 10'd127)
                      :         ({2'b0, sa} + {2'b0, sw[7:0]});
    wire       snan_c = is_nv ? (s0[9] | s1[9]) : (~is_pc & (sw[7:0] == 8'hFF));

    reg              [9:0] t_sr    [0:LAT-1];
    reg                    snan_sr [0:LAT-1];
    reg signed       [4:0] sm0_sr  [0:4];   // NVFP4 两个半块的带号尾数,⑥ 用
    reg signed       [4:0] sm1_sr  [0:4];
    reg              [3:0] d0_sr   [0:5];   // NVFP4 两个半块的对齐量 se - m,⑦ 用
    reg              [3:0] d1_sr   [0:5];
    reg                    nv_sr   [0:5];
    always @(posedge clk) begin
        t_sr[0]    <= t_c;
        snan_sr[0] <= snan_c;
        for (i = 1; i < LAT; i = i + 1) begin
            t_sr[i]    <= t_sr[i-1];
            snan_sr[i] <= snan_sr[i-1];
        end
        sm0_sr[0] <= s0[4:0];
        sm1_sr[0] <= s1[4:0];
        d0_sr[0]  <= s0[8:5] - nv_m;
        d1_sr[0]  <= s1[8:5] - nv_m;
        nv_sr[0]  <= is_nv;
        for (i = 1; i < 5; i = i + 1) begin
            sm0_sr[i] <= sm0_sr[i-1];
            sm1_sr[i] <= sm1_sr[i-1];
        end
        for (i = 1; i < 6; i = i + 1) begin
            d0_sr[i] <= d0_sr[i-1];
            d1_sr[i] <= d1_sr[i-1];
            nv_sr[i] <= nv_sr[i-1];
        end
    end

    //---------------------------------------------------------------
    // ② 乘积;lane 旗标
    //---------------------------------------------------------------
    (* use_dsp = "yes" *) reg signed [PRW-1:0] pr2 [0:31];
    reg        [31:0] wh2;
    reg        [31:0] nan2;
    reg        [31:0] pinf2;
    reg        [31:0] ninf2;
    always @(posedge clk)
        for (i = 0; i < 32; i = i + 1) begin
            pr2[i]   <= wv1[i] * aq1[i];
            wh2[i]   <= wh1[i];
            nan2[i]  <= nan1[i] | (inf1[i] & (aq1[i] == 9'sd0));
            pinf2[i] <= inf1[i] & (aq1[i] != 9'sd0) & ~aq1[i][8];  // aq1 已带元素符号
            ninf2[i] <= inf1[i] & (aq1[i] != 9'sd0) &  aq1[i][8];
        end

    //---------------------------------------------------------------
    // ③ E5M2 的 we ≥ 16 时左移 16 位(没编进 E5M2 时不生成);旗标归约
    //---------------------------------------------------------------
    reg signed [PW-1:0] ps3 [0:31];
    reg        [2:0]    f3;
    generate
        if (HAS_E5M2) begin : g_hi_shift
            always @(posedge clk)
                for (i = 0; i < 32; i = i + 1)
                    ps3[i] <= $signed({{(PW-PRW){pr2[i][PRW-1]}}, pr2[i]}) <<< (wh2[i] ? 16 : 0);
        end else begin : g_no_shift
            always @(posedge clk)
                for (i = 0; i < 32; i = i + 1)
                    ps3[i] <= $signed({{(PW-PRW){pr2[i][PRW-1]}}, pr2[i]});
        end
    endgenerate
    always @(posedge clk)
        f3 <= {|nan2, |pinf2, |ninf2};

    //---------------------------------------------------------------
    // ④ 32 → 8 ⑤ 8 → 2(lane 0..15 / 16..31 各一个)
    //---------------------------------------------------------------
    reg signed [PW-1:0] s4 [0:7];
    reg signed [PW-1:0] h5 [0:1];
    reg        [2:0]    f4;
    reg        [2:0]    f5;
    always @(posedge clk) begin
        for (i = 0; i < 8; i = i + 1) s4[i] <= ps3[4*i] + ps3[4*i+1] + ps3[4*i+2] + ps3[4*i+3];
        for (i = 0; i < 2; i = i + 1) h5[i] <= s4[4*i] + s4[4*i+1] + s4[4*i+2] + s4[4*i+3];
        f4 <= f3;
        f5 <= f4;
    end

    //---------------------------------------------------------------
    // ⑥ 块缩放:OCP MX / FP8 两半相加;NVFP4 两半各乘带号尾数(没编进 NVFP4 时不生成乘法器)
    // ⑦ NVFP4 按 se - m 对齐后相加
    //---------------------------------------------------------------
    reg signed [PW-1:0] p6;
    reg signed [PW-1:0] n6a;
    reg signed [PW-1:0] n6b;
    reg signed [PW-1:0] p7;
    reg        [2:0]    f6;
    reg        [2:0]    f7;
    generate
        if (HAS_NV) begin : g_nv_mul
            always @(posedge clk) begin
                n6a <= h5[0] * sm0_sr[4];
                n6b <= h5[1] * sm1_sr[4];
            end
        end else begin : g_no_nv
            always @(posedge clk) begin
                n6a <= {PW{1'b0}};
                n6b <= {PW{1'b0}};
            end
        end
    endgenerate
    always @(posedge clk) begin
        p6 <= h5[0] + h5[1];
        f6 <= f5;
        p7 <= nv_sr[5] ? ((n6a <<< d0_sr[5]) + (n6b <<< d1_sr[5])) : p6;
        f7 <= f6 | {snan_sr[LAT-2], 2'b00};
    end
    generate
        if (PW < 45) begin : g_sext
            assign P = {{(45-PW){p7[PW-1]}}, p7};
        end else begin : g_full
            assign P = p7;
        end
    endgenerate
    assign T   = t_sr[LAT-1];
    assign flg = f7;

    reg [LAT-1:0] vld_sr;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) vld_sr <= {LAT{1'b0}};
        else        vld_sr <= {vld_sr[LAT-2:0], in_vld};
    assign out_vld = vld_sr[LAT-1];
endmodule
