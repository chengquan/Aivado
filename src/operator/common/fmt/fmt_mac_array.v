//=================================================================
// fmt_mac_array -- 低精度权重的乘加阵列:TOUT 个输出通道列并排,每拍处理一个 token 的一块(32 个输入通道)。
//   属于共享格式库 common/fmt/,供任何「激活 MXINT8 × 低精度权重」的算子例化;上级由例化它的算子决定
//   (典型的是 DMA → BUF → FSM → 本阵列 → 输出 FIFO → 写回 这套骨架)。
//   下级:fmt_block_mac × TOUT(u_block_mac,块点积 + 块缩放)、fmt_row_acc × TOUT(u_row_acc,行累加 + 输出缩放 + 转 FP16)。
//   参数:TOUT(输出通道列数)、WT_FMT_SET(编进来的权重格式,acc_fmt.vh)。
//
// 每拍的输入(上级从 DAT BUF / WT BUF 读出、对齐后送来):
//   act / sa    这个 token 的 32 个 MXINT8 激活和它们的 E8M0 块缩放,所有列共用
//   wt / sw     每列一块权重(第 c 列在 wt[256c +: 256]、sw[16c +: 16],摆法见 fmt_block_mac)
//   tmax        每列这一行(token × 输出通道)的最大块指数,一行内不变,由上级在第一块之前算好
//   osc         每列的输出缩放(FP32;NVFP4 与按张量的 FP8 各列相同,按通道的 FP8 是各自的行缩放)
//   first/last  这一块是不是本行(沿 K 方向)第一块 / 最后一块
// 输出:每行最后一块进来后 ACC_LAT 拍(见 fmt_row_acc),out_vld 拉高一拍,out_h 是 TOUT 个 FP16(第 c 列在 [16c +: 16])。
// 乘法器:每列 32 个(10 位 × 8 位),共 32·TOUT 个;输入并行度 = 32(一块),与总线位宽无关。
//=================================================================
module fmt_mac_array #
(
    parameter        TOUT       = 16,       // 输出通道列数
    parameter [15:0] WT_FMT_SET = 16'h3FB0  // 编进来的权重格式(默认 = acc_fmt.vh 的 FMT_SET_LIB)
)
(
    input                  clk,      // 算子时钟
    input                  rst_n,    // 异步复位,低有效
    input  [3:0]           fmt,      // 权重格式编码(ACC_FMT_*),一次调用内不变
    input                  in_vld,   // 这一拍有一块
    input                  first,    // 本行第一块
    input                  last,     // 本行最后一块
    input  [255:0]         act,      // 32 个 MXINT8 激活
    input  [7:0]           sa,       // 激活块的 E8M0 缩放
    input  [TOUT*256-1:0]  wt,       // 每列 32 个权重元素码
    input  [TOUT*16-1:0]   sw,       // 每列的权重块缩放
    input  [TOUT*10-1:0]   tmax,     // 每列本行的最大块指数
    input  [TOUT*32-1:0]   osc,      // 每列的输出缩放(FP32 位型)
    output                 out_vld,  // 一行的 TOUT 个结果有效
    output [TOUT*16-1:0]   out_h,    // TOUT 个 FP16 结果
    output                 ierr      // 某列出现 tmax < T(控制错,电平)
);
    localparam COL_LAT = 7;  // fmt_block_mac 的延迟

    //---------------------------------------------------------------
    // 旁带延迟 COL_LAT 拍,与列输出同拍
    //---------------------------------------------------------------
    reg [COL_LAT-1:0] first_sr;
    reg [COL_LAT-1:0] last_sr;
    reg [TOUT*10-1:0] tmax_sr [0:COL_LAT-1];
    reg [TOUT*32-1:0] osc_sr  [0:COL_LAT-1];
    integer i;
    always @(posedge clk) begin
        first_sr   <= {first_sr[COL_LAT-2:0], first};
        last_sr    <= {last_sr[COL_LAT-2:0], last};
        tmax_sr[0] <= tmax;
        osc_sr[0]  <= osc;
        for (i = 1; i < COL_LAT; i = i + 1) begin
            tmax_sr[i] <= tmax_sr[i-1];
            osc_sr[i]  <= osc_sr[i-1];
        end
    end

    //---------------------------------------------------------------
    // TOUT 列
    //---------------------------------------------------------------
    wire [TOUT-1:0] col_v;     // 各列块结果有效
    wire [TOUT-1:0] acc_v;     // 各列行结果有效
    wire [TOUT-1:0] acc_ierr;  // 各列控制错
    genvar c;
    generate
        for (c = 0; c < TOUT; c = c + 1) begin : col
            wire signed [44:0] p;  // 块结果
            wire        [9:0]  t;  // 块指数
            wire        [2:0]  f;  // 块旗标
            fmt_block_mac #(
                .WT_FMT_SET (WT_FMT_SET)
            ) u_block_mac (
                .clk        (clk),
                .rst_n      (rst_n),
                .in_vld     (in_vld),
                .fmt        (fmt),
                .wt         (wt[256*c +: 256]),
                .act        (act),
                .sa         (sa),
                .sw         (sw[16*c +: 16]),
                .out_vld    (col_v[c]),
                .P          (p),
                .T          (t),
                .flg        (f)
            );
            fmt_row_acc #(
                .WT_FMT_SET (WT_FMT_SET)
            ) u_row_acc (
                .clk        (clk),
                .rst_n      (rst_n),
                .fmt        (fmt),
                .in_vld     (col_v[c]),
                .first      (first_sr[COL_LAT-1]),
                .last       (last_sr[COL_LAT-1]),
                .P          (p),
                .T          (t),
                .flg        (f),
                .tmax       (tmax_sr[COL_LAT-1][10*c +: 10]),
                .osc        (osc_sr[COL_LAT-1][32*c +: 32]),
                .out_vld    (acc_v[c]),
                .out_h      (out_h[16*c +: 16]),
                .ierr       (acc_ierr[c])
            );
        end
    endgenerate
    assign out_vld = acc_v[0];
    assign ierr    = |acc_ierr;
endmodule
