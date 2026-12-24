//=================================================================
// fmt_row_acc -- 一个输出通道的行累加与输出:块结果 (P, T) 按行内最大指数 tmax 对齐累加,
//   行末乘输出缩放(NVFP4 / FP8)、转 FP16、按特殊值旗标改写。
//   上级:fmt_mac_array(每列一个)。下级:fmt_out_scale(u_out_scale,掩码里有 NVFP4 或 FP8 时)、
//   fmt_acc_to_fp16(u_acc_to_fp16)。
//   参数:WT_FMT_SET(编进来的权重格式)。
//   与 models/mx/mx_mac_ref.py 的 accumulate / row_output 逐位一致。
//
// 算术:
//   ACC = Σ (P << G) >>> min(tmax - T, 63)   64 位;G = 16,E5M2 元素为 11
//   y   = ACC × 2^e2,e2 = tmax - e2base - G;e2base = 260 + F(OCP MX、FP8),143(NVFP4)
//   tmax 由上级在这一行第一块之前算好,随每一拍送来(一行内不变);tmax < T 是控制错,置 ierr。
// 输出缩放(NVFP4 的张量缩放、FP8 的行缩放):见 fmt_out_scale。
// 特殊值:nan 或 (pinf 且 ninf) → 0x7E00;pinf / ninf → ±Inf;带输出缩放时的组合规则见 fmt_out_scale。
//
// 流水:A1 移位量与预移位 A2 对齐右移 A3 累加 →(fmt_out_scale OSC_LAT 拍)→ fmt_acc_to_fp16 5 拍 → 改写 1 拍。
//   总延迟 ACC_LAT = 3 + OSC_LAT + 6(从最后一块进来到 out_vld);OSC_LAT = 3,掩码里没有输出缩放的格式时为 0。
//=================================================================
module fmt_row_acc #
(
    parameter [15:0] WT_FMT_SET = 16'h3FB0  // 编进来的权重格式(默认 = acc_fmt.vh 的 FMT_SET_LIB)
)
(
    input                 clk,      // 算子时钟
    input                 rst_n,    // 异步复位,低有效
    input         [3:0]   fmt,      // 权重格式编码(ACC_FMT_*),一次调用内不变
    input                 in_vld,   // 这一拍有一块
    input                 first,    // 这一块是本行第一块
    input                 last,     // 这一块是本行最后一块
    input  signed [44:0]  P,        // 块结果(fmt_block_mac)
    input         [9:0]   T,        // 块指数
    input         [2:0]   flg,      // 块旗标 {nan, pinf, ninf}
    input         [9:0]   tmax,     // 本行最大块指数
    input         [31:0]  osc,      // 本行的输出缩放(FP32 位型;NVFP4 = 张量缩放,FP8 = 行缩放)
    output                out_vld,  // 一行的结果有效
    output reg    [15:0]  out_h,    // FP16 结果
    output reg            ierr      // tmax < T 出现过(电平,复位清)
);
`include "fmt/acc_fmt.vh"   // 经 +incdir+operator/common 找到(整树收集 RTL 的脚本都带这一条,不必各加 common/fmt)

    localparam HAS_OSC = |(WT_FMT_SET & FMT_SET_OSCALE);  // 有要乘输出缩放的格式

    wire is_nv   = fmt_in(WT_FMT_SET, FMT_SET_BLK16,  fmt);
    wire is_e5m2 = fmt_in(WT_FMT_SET, FMT_SET_E5M2,   fmt);
    wire is_e4m3 = fmt_in(WT_FMT_SET, FMT_SET_E4M3,   fmt);
    wire is_int8 = fmt_in(WT_FMT_SET, FMT_SET_I8ELEM, fmt);
    wire is_e3m2 = fmt_in(WT_FMT_SET, FMT_SET_E3M2,   fmt);
    wire is_e2m3 = fmt_in(WT_FMT_SET, FMT_SET_E2M3,   fmt);
    wire use_osc = fmt_in(WT_FMT_SET, FMT_SET_OSCALE, fmt);

    // 指数偏移再加 G((260 + F 或 143)+ G),所以 e2 = tmax - e2base
    wire [8:0] e2base = is_nv   ? 9'd159   // 143,G 16
                      : is_e5m2 ? 9'd287   // F 16,G 11
                      : is_e4m3 ? 9'd285   // F 9, G 16
                      : is_int8 ? 9'd282   // F 6, G 16
                      : is_e3m2 ? 9'd280   // F 4, G 16
                      : is_e2m3 ? 9'd279   // F 3, G 16
                      :           9'd277;  // E2M1:F 1,G 16

    //---------------------------------------------------------------
    // A1 移位量、预移位
    //---------------------------------------------------------------
    wire        [10:0] dd = {1'b0, tmax} - {1'b0, T};
    wire signed [63:0] p64 = {{19{P[44]}}, P};
    reg         [5:0]  a1_sh;
    reg  signed [63:0] a1_p;
    reg                a1_v;
    reg                a1_first;
    reg                a1_last;
    reg                a1_neg;
    reg         [2:0]  a1_f;
    reg         [9:0]  a1_tmax;
    reg         [31:0] a1_osc;
    always @(posedge clk) begin
        a1_sh    <= dd[10] ? 6'd0 : (dd > 11'd63) ? 6'd63 : dd[5:0];
        a1_p     <= is_e5m2 ? (p64 <<< 11) : (p64 <<< 16);
        a1_first <= first;
        a1_last  <= last;
        a1_f     <= flg;
        a1_tmax  <= tmax;
        a1_osc   <= osc;
    end
    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin
            a1_v   <= 1'b0;
            a1_neg <= 1'b0;
        end else begin
            a1_v   <= in_vld;
            a1_neg <= in_vld & dd[10];
        end

    //---------------------------------------------------------------
    // A2 对齐右移
    //---------------------------------------------------------------
    reg signed [63:0] a2_c;
    reg               a2_v;
    reg               a2_first;
    reg               a2_last;
    reg        [2:0]  a2_f;
    reg        [9:0]  a2_tmax;
    reg        [31:0] a2_osc;
    always @(posedge clk) begin
        a2_c     <= a1_p >>> a1_sh;
        a2_first <= a1_first;
        a2_last  <= a1_last;
        a2_f     <= a1_f;
        a2_tmax  <= a1_tmax;
        a2_osc   <= a1_osc;
    end
    always @(posedge clk or negedge rst_n)
        if (~rst_n) a2_v <= 1'b0;
        else        a2_v <= a1_v;

    //---------------------------------------------------------------
    // A3 累加(旗标按行 OR);行末那一拍 acc_done = 1
    //---------------------------------------------------------------
    reg signed [63:0] acc;
    reg        [2:0]  acc_f;
    reg        [9:0]  acc_tmax;
    reg        [31:0] acc_osc;
    reg               acc_done;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin
            acc      <= 64'sd0;
            acc_f    <= 3'd0;
            acc_tmax <= 10'd0;
            acc_osc  <= 32'd0;
            acc_done <= 1'b0;
        end else begin
            acc_done <= a2_v & a2_last;
            if (a2_v) begin
                acc      <= (a2_first ? 64'sd0 : acc) + a2_c;
                acc_f    <= (a2_first ? 3'd0 : acc_f) | a2_f;
                acc_tmax <= a2_tmax;
                acc_osc  <= a2_osc;
            end
        end
    wire signed [11:0] e2 = $signed({2'b0, acc_tmax}) - $signed({3'b0, e2base});

    //---------------------------------------------------------------
    // 输出缩放(掩码里没有 NVFP4 / FP8 时不生成)
    //---------------------------------------------------------------
    wire               o_v;    // 缩放后有效
    wire signed [63:0] o_acc;  // 缩放后的累加值
    wire signed [11:0] o_e2;   // 缩放后的指数
    wire        [1:0]  o_sp;   // 缩放带来的特殊结果:{是特殊值, 是 Inf}
    wire               o_spn;  // 特殊结果是 -Inf
    wire        [2:0]  o_f;    // 留给改写一拍的行旗标
    generate
        if (HAS_OSC) begin : g_osc
            fmt_out_scale u_out_scale (
                .clk     (clk),
                .rst_n   (rst_n),
                .in_vld  (acc_done),
                .use_osc (use_osc),
                .acc     (acc),
                .e2      (e2),
                .flg     (acc_f),
                .osc     (acc_osc),
                .out_vld (o_v),
                .out_acc (o_acc),
                .out_e2  (o_e2),
                .out_sp  (o_sp),
                .out_spn (o_spn),
                .out_flg (o_f)
            );
        end else begin : g_no_osc
            assign o_v   = acc_done;
            assign o_acc = acc;
            assign o_e2  = e2;
            assign o_sp  = 2'b00;
            assign o_spn = 1'b0;
            assign o_f   = acc_f;
        end
    endgenerate

    //---------------------------------------------------------------
    // 转 FP16;特殊值信息跟 5 拍;最后一拍按特殊值改写
    //---------------------------------------------------------------
    wire        cv_v;  // 转换结果有效
    wire [15:0] cv_h;  // 转换结果
    fmt_acc_to_fp16 #(
        .AW      (64)
    ) u_acc_to_fp16 (
        .clk     (clk),
        .rst_n   (rst_n),
        .in_vld  (o_v),
        .acc     (o_acc),
        .e2      (o_e2),
        .out_vld (cv_v),
        .out_h   (cv_h)
    );
    reg [5:0] sp_sr [0:4];  // {o_sp, o_spn, o_f}
    integer i;
    always @(posedge clk) begin
        sp_sr[0] <= {o_sp, o_spn, o_f};
        for (i = 1; i < 5; i = i + 1) sp_sr[i] <= sp_sr[i-1];
    end
    wire [5:0] sp = sp_sr[4];
    reg        ov;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) ov <= 1'b0;
        else        ov <= cv_v;
    always @(posedge clk)
        if (sp[5])                        out_h <= sp[4] ? (sp[3] ? 16'hFC00 : 16'h7C00) : 16'h7E00;
        else if (sp[2] | (sp[1] & sp[0])) out_h <= 16'h7E00;
        else if (sp[1])                   out_h <= 16'h7C00;
        else if (sp[0])                   out_h <= 16'hFC00;
        else                              out_h <= cv_h;
    assign out_vld = ov;

    always @(posedge clk or negedge rst_n)
        if (~rst_n)      ierr <= 1'b0;
        else if (a1_neg) ierr <= 1'b1;
endmodule
