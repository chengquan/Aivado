`include "mx_fmt.vh"

//=================================================================
// mx_core_dot —— 一拍权重(256 位;编进 MXFP6 时 384 位)与 ROWS 行激活(每行 64 个 MXINT8)的块内点积,
//   固定延迟 LAT(5;编进 NVFP4 时 6),无反压。
//   上级:mx_core_mac(实例 u_core_dot)。下级:fmt_elem_dec × 64(lane[i].u_elem_dec,共享格式库的元素译码,组合)。
//   参数:WT_FMT_SET(编进来的权重格式,acc_fmt.vh 位号;由 mx_shell 经 mx_core_mac 传下来,与 mx_csr 的 FMT_SET_WT 同一个数)、
//     ROWS(阵列行数 = 一遍权重流同时服务的 token 数,>= 1)。随 WT_FMT_SET 变的位宽和延迟见 mx_fmt.vh。
//
//   权重拍的四种格式(fmt 旗标见 mx_fmt.vh:[0] 是 MXINT8,NVFP4 / MXFP6 各一位(编进时才有),都是 0 = MXFP4):
//     MXFP4  64 个 4 位码,第 i 个在 [4i+3:4i];码 = s<<3 | e<<1 | m,按整数取 qw = ±{0,1,2,3,4,6,8,12}(真值 = qw × 2^-1)。
//            lane 0..31 是块 0,32..63 是块 1。
//     NVFP4  码和摆法同 MXFP4(元素同是 E2M1);另外每 16 个 lane 一个 E4M3 块缩放 sm · 2^se,由 nv_sc 给(见下)。
//     MXINT8 32 个 int8,第 i 个在 [8i+7:8i](真值 = qw × 2^-6)。只有块 0;lane 32..63 的权重当 0。
//     MXFP6  E2M3:64 个 6 位码,第 i 个在 [6i+5:6i](384 位,mx_core_mac 的变速箱从 3 个 DRAM 拍拼成 2 个这样的拍);
//            码 = s<<5 | e<<3 | m,qw = ±M(e = 0)或 ±(8+M) << (e-1),|qw| <= 60(真值 = qw × 2^-3)。lane 0..31 是块 0,32..63 是块 1。
//   元素码 → qw 由 fmt_elem_dec 译(这几种格式下它的 wv 就是 qw,|qw| <= 128,取低 9 位不丢位)。权重只译一次,ROWS 行共用。
//   激活 a:ROWS 行,第 r 行在 [512r+511:512r],行内第 i 个 int8 在 [8i+7:8i],由 mx_core_mac 按格式摆好(MXINT8 权重时只用 lane 0..31)。
//   nv_sc:NVFP4 的四个 16 lane 组(lane 16j..16j+15)各自的 {对齐量 d_j(4 位), 带号尾数 sm_j(5 位)},第 j 组在 [9j+8:9j];
//     d_j = se_j − min(同一块两组的 se),由 mx_core_scale 算好存在 nbuf 里。它只跟权重有关,ROWS 行共用。其余格式不看。
//   输出:第 r 行的 P0 / P1 = 块 0 / 块 1 的精确整数结果,各 PW 位(mx_fmt.vh 的 MX_PW),第 r 行在 [PW·r +: PW]
//     (块的真值 = P × 2^(T − e2base),T、e2base 见 mx_core_scale / mx_post):
//     MXINT8 / MXFP4 / MXFP6:P = Σ 32 个 qw·qa;|qw| <= 128、|qa| <= 128 → 单个乘积 <= 2^14,32 个之和 |P| <= 2^19,21 位有符号够。
//     NVFP4:P = H0·sm0·2^d0 + H1·sm1·2^d1,H0 / H1 = 块里前 / 后 16 个 lane 的和(|H| <= 16·12·128)。
//            它就是两半的精确值除以 2^min(se0, se1)(formal FmtLib.lean nv_combine_exact),|P| < 2^34(nv_combine_fits),
//            所以编进 NVFP4 时 P 有 35 位。
//
//   流水(每级一个寄存器):① 输入寄存(权重已译成 9 位有符号整数,一份)② 64·ROWS 个乘积 ③ 每 4 个相加 64→16
//     ④ 16→4(每 16 个 lane 一个和)⑤ 4→2(每块剩 1 个);编进 NVFP4 时 ⑤ 同时把 4 个 16 lane 的和各乘 sm,
//     ⑥ NVFP4 按 d 左移、两半相加,其余格式取 ⑤ 的块和。②–⑥ 每行一份。in_vld 进,LAT 拍后 out_vld 出;乘积那一级让综合工具放进 DSP。
//
//   文件结构:1. 元素译码  2. 输入寄存与 NVFP4 缩放的延迟线(共用)  3. 每行一份:块内点积 ②–⑤、NVFP4 的块缩放 ⑥  4. 有效位
//=================================================================
module mx_core_dot
#(
    parameter [15:0] WT_FMT_SET = 16'h1080,  // 编进来的权重格式:MXINT8 | MXFP4
    parameter        ROWS       = 1          // 阵列行数
)
(
    input                                    clk,      // 算子时钟
    input                                    rst_n,    // 异步复位,低有效(只复位有效位的移位寄存器)
    input                                    in_vld,   // 这一拍的 w / a / nv_sc 有效
    input  [`MX_FW(WT_FMT_SET)-1:0]          fmt,      // 格式旗标(见文件头),一次调用内不变
    input  [`MX_WW(WT_FMT_SET)-1:0]          w,        // 一拍权重(64 个 4 位码、32 个 int8,或 64 个 6 位码)
    input  [ROWS*512-1:0]                    a,        // ROWS 行 × 64 个 MXINT8 激活
    input  [4*9-1:0]                         nv_sc,    // NVFP4:四个 16 lane 组的 {d, sm}(其余格式不看)
    output                                   out_vld,  // in_vld 延迟 LAT 拍
    output [ROWS*`MX_PW(WT_FMT_SET)-1:0]     P0,       // 每行块 0 的结果,精确整数(有符号)
    output [ROWS*`MX_PW(WT_FMT_SET)-1:0]     P1,       // 每行块 1 的结果(MXINT8 / E4M3 时恒 0)
    output                                   out_nan,  // 块 0 里有 NaN 元素(E4M3 / E5M2;没编进时恒 0),和 P0 同拍,各行共用
    output [ROWS-1:0]                        out_pinf, // E5M2:块 0 里 ±Inf 元素乘了同号的非 0 激活(这一行 +Inf),每行一位;没编进时恒 0
    output [ROWS-1:0]                        out_ninf, // E5M2:±Inf 元素乘了异号的非 0 激活(这一行 -Inf)
    output [ROWS-1:0]                        out_znan  // E5M2:±Inf 元素乘了 0 激活(这一行 NaN)
);
`include "fmt/acc_fmt.vh"   // 经 +incdir+operator/common 找到

localparam HAS_NV = `MX_HAS_NV(WT_FMT_SET);
localparam HAS_F6 = `MX_HAS_F6(WT_FMT_SET);
localparam FB_NV  = `MX_FB_NV(WT_FMT_SET);
localparam FB_F6  = `MX_FB_F6(WT_FMT_SET);
localparam HAS_F8 = `MX_HAS_F8(WT_FMT_SET);
localparam HAS_M8 = `MX_HAS_M8(WT_FMT_SET);
localparam HAS_E4 = `MX_HAS_E4(WT_FMT_SET);
localparam HAS_M5 = `MX_HAS_M5(WT_FMT_SET);
localparam HAS_F8E = `MX_HAS_FP8E(WT_FMT_SET);
localparam FB_M5  = `MX_FB_M5(WT_FMT_SET);
localparam FB_F8  = `MX_FB_F8(WT_FMT_SET);
localparam FB_M8  = `MX_FB_M8(WT_FMT_SET);
localparam PW     = `MX_PW(WT_FMT_SET);
localparam LAT    = `MX_DOT_LAT(WT_FMT_SET);
localparam WQ     = `MX_WQ(WT_FMT_SET);   // lane 的整数 qw 的位数
localparam AQW    = `MX_AQW(WT_FMT_SET);  // 进乘法的激活位数
localparam PRSH   = `MX_PRSH(WT_FMT_SET); // E5M2 的乘积之后再左移 16 位多出来的位数
localparam PRW    = WQ + AQW + PRSH;     // 乘积的位数
localparam S3W    = PRW + 2;             // ③ 4 个乘积之和
localparam S4W    = PRW + 4;             // ④ 16 个之和;⑤ 块和也是这么宽(|P| 的界见文件头)

wire is_i8 = fmt[0];                 // 权重是 MXINT8
wire is_nv = HAS_NV & fmt[FB_NV];    // 权重是 NVFP4(没编进 NVFP4 时恒 0)
wire is_f6 = HAS_F6 & fmt[FB_F6];    // 权重是 MXFP6 E2M3(没编进 MXFP6 时恒 0)
wire is_f8 = HAS_F8 & fmt[FB_F8];    // 权重是 FP8 E4M3 按通道(没编进时恒 0)
wire is_m8 = HAS_M8 & fmt[FB_M8];    // 权重是 MXFP8 E4M3(没编进时恒 0)
wire is_m5 = HAS_M5 & fmt[FB_M5];    // 权重是 MXFP8 E5M2(没编进时恒 0)
wire is_b8 = is_i8 | is_f8 | is_m8 | is_m5;  // 元素一个字节、一拍一块(MXINT8、三种 FP8)

//=== 1. 元素译码 ============================================================
wire        [3:0]    wt_fmt;       // 共享格式库的格式编码(NVFP4 的元素同是 E2M1,按 MXFP4 译)
wire signed [WQ-1:0] wdec [0:63];  // 64 个 lane 的 qw
wire        [63:0]   lane_nan;     // 这个 lane 的元素是 NaN(只有 E4M3 的码有)
wire        [63:0]   lane_sgn;     // 这个 lane 的元素的符号要乘到激活上(只有编进 FP8 元素时;见文件头)
wire        [63:0]   lane_inf;     // 这个 lane 的元素是 ±Inf(只有 E5M2 的码有)
wire        [63:0]   lane_wh;      // 这个 lane 的乘积还要再左移 16 位(只有 E5M2,指数 >= 16)

genvar g;
generate
    if (HAS_F8E)
    begin: g_wf_e4
        assign wt_fmt = is_i8 ? ACC_FMT_MXINT8 : is_f8 ? ACC_FMT_FP8_E4M3 : is_m8 ? ACC_FMT_MXFP8_E4M3
                      : is_m5 ? ACC_FMT_MXFP8_E5M2 : is_f6 ? ACC_FMT_MXFP6_E2M3 : ACC_FMT_MXFP4;
    end
    else if (HAS_F6)
    begin: g_wf_f6
        assign wt_fmt = is_i8 ? ACC_FMT_MXINT8 : is_f6 ? ACC_FMT_MXFP6_E2M3 : ACC_FMT_MXFP4;
    end
    else
    begin: g_wf_mx
        assign wt_fmt = is_i8 ? ACC_FMT_MXINT8 : ACC_FMT_MXFP4;
    end

    for (g = 0; g < 64; g = g + 1)
    begin: lane
        wire        [7:0]  code;  // 这个 lane 的元素码:E2M1 低 4 位;E2M3 低 6 位;MXINT8 / E4M3 一个字节,lane 32..63 给 0
        wire        [7:0]  cf;    // 不是字节元素时的码:E2M1(MXFP4 / NVFP4)或 E2M3(MXFP6)
        wire signed [18:0] wv;    // 译出的整数值(这几种格式下就是 qw)
        if (HAS_F6)
        begin: f6
            assign cf = is_f6 ? {2'b0, w[6*g+5 -: 6]} : {4'b0, w[4*g+3 -: 4]};
        end
        else
        begin: mx
            assign cf = {4'b0, w[4*g+3 -: 4]};
        end
        if (g < 32)
        begin: lo
            assign code = is_b8 ? w[8*g+7 -: 8] : cf;
        end
        else
        begin: hi
            assign code = is_b8 ? 8'd0 : cf;
        end

        fmt_elem_dec #
        (
            .WT_FMT_SET (WT_FMT_SET)
        ) u_elem_dec
        (
            .fmt  (wt_fmt),
            .code (code),
            .wv   (wv),
            .wh   (lane_wh[g]),   // 只有 E5M2 有
            .nan  (lane_nan[g]),  // 只有 FP8 元素有特殊值(E4M3 只有 NaN)
            .inf  (lane_inf[g]),  // 只有 E5M2 有
            .sgn  (lane_sgn[g])   // 没编进 FP8 元素时恒 0
        );

        assign wdec[g] = wv[WQ-1:0];
    end
endgenerate

//=== 2. 输入寄存与 NVFP4 缩放的延迟线(共用)================================
// ① 输入寄存:权重一份(连同要乘到激活上的符号),ROWS 行共用
reg signed [WQ-1:0] wq [0:63];
reg        [63:0]   whq;   // E5M2:乘积再左移 16 位(共用)
reg        [63:0]   infq;  // E5M2:这个 lane 的元素是 ±Inf(共用;只看块 0 的 32 个)
integer i;
always @(posedge clk)
begin
    for (i = 0; i < 64; i = i + 1)
        wq[i] <= wdec[i];
    whq  <= HAS_M5 ? lane_wh : 64'd0;
    infq <= HAS_M5 ? lane_inf : 64'd0;
end

// nv_sc 跟着数据走:sm 在 ⑤ 用(比输入晚 4 拍),d 在 ⑥ 用(晚 5 拍)。没编进 NVFP4 时没有这条线
wire [4*9-1:0] sc_sm;  // ⑤ 用的那一拍
wire [4*9-1:0] sc_d;   // ⑥ 用的那一拍
generate
    if (HAS_NV)
    begin: g_sc
        reg [4*9-1:0] sc_sr [0:4];
        always @(posedge clk)
        begin
            sc_sr[0] <= nv_sc;
            for (i = 1; i < 5; i = i + 1)
                sc_sr[i] <= sc_sr[i-1];
        end
        assign sc_sm = sc_sr[3];
        assign sc_d  = sc_sr[4];
    end
    else
    begin: g_nosc
        assign sc_sm = {(4*9){1'b0}};
        assign sc_d  = {(4*9){1'b0}};
    end
endgenerate

//=== 3. 每行一份:块内点积 ②–⑤、NVFP4 的块缩放 ⑥ ===========================
genvar gr;
generate
    for (gr = 0; gr < ROWS; gr = gr + 1)
    begin: row
        // ① 这一行的激活;编进 E4M3 时浮点元素的符号在这里乘上(9 位,-(-128) = 128 也放得下;见文件头)
        reg signed [AQW-1:0] aq [0:63];
        integer j;
        if (HAS_F8E)
        begin: g_aq_e4
            always @(posedge clk)
                for (j = 0; j < 64; j = j + 1)
                    aq[j] <= lane_sgn[j] ? -$signed({a[512*gr + 8*j + 7], a[512*gr + 8*j +: 8]})
                                         :  $signed({a[512*gr + 8*j + 7], a[512*gr + 8*j +: 8]});
        end
        else
        begin: g_aq
            always @(posedge clk)
                for (j = 0; j < 64; j = j + 1)
                    aq[j] <= a[512*gr + 8*j +: 8];
        end

        // ② 乘积
        (* use_dsp = "yes" *) reg signed [PRW-1:0] pr [0:63];
        if (HAS_M5)
        begin: g_pr_m5
            //   E5M2 的元素值 = wv · 2^16(wh = 1 时):乘积之后左移,不放进乘法器(DSP 的口只有 27 × 18)
            always @(posedge clk)
                for (j = 0; j < 64; j = j + 1)
                    pr[j] <= whq[j] ? ((wq[j] * aq[j]) <<< 16) : (wq[j] * aq[j]);
        end
        else
        begin: g_pr
            always @(posedge clk)
                for (j = 0; j < 64; j = j + 1)
                    pr[j] <= wq[j] * aq[j];
        end

        //   E5M2 的 ±Inf 元素(和激活有关,每行一份):乘同号的非 0 激活 → +Inf,异号 → -Inf,乘 0 → NaN;只看块 0(字节格式只有块 0)。
        //   aq 已经带上了元素的符号,所以「同号」就是 aq > 0。和乘积同拍(②)算,跟着走到 P 那一拍。
        if (HAS_M5)
        begin: g_inf
            reg [2:0] fl2;
            integer   fj;
            reg       fp, fn, fz;
            always @(*)
            begin
                fp = 1'b0; fn = 1'b0; fz = 1'b0;
                for (fj = 0; fj < 32; fj = fj + 1)
                begin
                    fp = fp | (infq[fj] & (aq[fj] > 0));
                    fn = fn | (infq[fj] & (aq[fj] < 0));
                    fz = fz | (infq[fj] & (aq[fj] == 0));
                end
            end
            always @(posedge clk)
                fl2 <= {fp, fn, fz};
            reg [2:0] fl_sr [0:LAT-3];
            integer   fk;
            always @(posedge clk)
            begin
                fl_sr[0] <= fl2;
                for (fk = 1; fk < LAT-2; fk = fk + 1)
                    fl_sr[fk] <= fl_sr[fk-1];
            end
            assign out_pinf[gr] = fl_sr[LAT-3][2];
            assign out_ninf[gr] = fl_sr[LAT-3][1];
            assign out_znan[gr] = fl_sr[LAT-3][0];
        end
        else
        begin: g_noinf
            assign out_pinf[gr] = 1'b0;
            assign out_ninf[gr] = 1'b0;
            assign out_znan[gr] = 1'b0;
        end

        // ③ 每 4 个一组相加:64 → 16(每块 8 个)
        reg signed [S3W-1:0] s3 [0:15];
        always @(posedge clk)
            for (j = 0; j < 16; j = j + 1)
                s3[j] <= pr[4*j] + pr[4*j+1] + pr[4*j+2] + pr[4*j+3];

        // ④ 16 → 4(每 16 个 lane 一个和,每块 2 个)
        reg signed [S4W-1:0] s4 [0:3];
        always @(posedge clk)
            for (j = 0; j < 4; j = j + 1)
                s4[j] <= s3[4*j] + s3[4*j+1] + s3[4*j+2] + s3[4*j+3];

        // ⑤ 4 → 2(每块 1 个)
        reg signed [S4W-1:0] p0_q;
        reg signed [S4W-1:0] p1_q;
        always @(posedge clk)
        begin
            p0_q <= s4[0] + s4[1];
            p1_q <= s4[2] + s4[3];
        end

        if (HAS_NV)
        begin: g_nv
            // ⑤ 每个 16 lane 的和乘带号尾数:|H| <= 24576、|sm| <= 15 → |H·sm| < 2^19,20 位有符号
            reg signed [19:0] hs [0:3];
            always @(posedge clk)
                for (j = 0; j < 4; j = j + 1)
                    hs[j] <= s4[j] * $signed(sc_sm[9*j +: 5]);

            // ⑥ NVFP4:各半按 d(<= 14)左移、两半相加;其余格式:⑤ 的块和(符号扩展)
            wire signed [PW-1:0] h0 = {{(PW-20){hs[0][19]}}, hs[0]};
            wire signed [PW-1:0] h1 = {{(PW-20){hs[1][19]}}, hs[1]};
            wire signed [PW-1:0] h2 = {{(PW-20){hs[2][19]}}, hs[2]};
            wire signed [PW-1:0] h3 = {{(PW-20){hs[3][19]}}, hs[3]};
            reg  signed [PW-1:0] p0_nv;
            reg  signed [PW-1:0] p1_nv;
            always @(posedge clk)
            begin
                p0_nv <= is_nv ? (h0 <<< sc_d[5  +: 4]) + (h1 <<< sc_d[14 +: 4]) : $signed({{(PW-S4W){p0_q[S4W-1]}}, p0_q});
                p1_nv <= is_nv ? (h2 <<< sc_d[23 +: 4]) + (h3 <<< sc_d[32 +: 4]) : $signed({{(PW-S4W){p1_q[S4W-1]}}, p1_q});
            end
            assign P0[PW*gr +: PW] = p0_nv;
            assign P1[PW*gr +: PW] = p1_nv;
        end
        else
        begin: g_mx
            assign P0[PW*gr +: PW] = p0_q;
            assign P1[PW*gr +: PW] = p1_q;
        end
    end
endgenerate

//=== 4. 有效位与 E4M3 的 NaN 旗标 ===========================================
// 块 0 的 NaN 元素:权重的性质,各行共用;和 ① 同拍算,跟着数据走 LAT 拍
generate
    if (HAS_F8E)
    begin: g_nan_e4
        reg [LAT-1:0] nan_sr;
        always @(posedge clk)
            nan_sr <= {nan_sr[LAT-2:0], (is_f8 | is_m8 | is_m5) & (|lane_nan[31:0])};
        assign out_nan = nan_sr[LAT-1];
    end
    else
    begin: g_nan_none
        assign out_nan = 1'b0;
    end
endgenerate

reg [LAT-1:0] vld_sr;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        vld_sr <= {LAT{1'b0}};
    else
        vld_sr <= {vld_sr[LAT-2:0], in_vld};
assign out_vld = vld_sr[LAT-1];

endmodule
