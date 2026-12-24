`include "mx_fmt.vh"

//=================================================================
// mx_core_mac —— 权重数据拍的乘加:块内点积(mx_core_dot)→ 按 T_max - T 右移对齐 → 累加,行末出这一行的累加值。
//   上级:mx_shell(实例 u_core_mac)。下级:mx_core_dot u_core_dot(ROWS × 64 路块内点积,DL 拍)。
//   参数:WT_FMT_SET(编进来的权重格式,原样传给 mx_core_dot;随它变的位宽和延迟见 mx_fmt.vh)、
//     ROWS(阵列行数 = 一遍权重流同时服务的 token 数)。
//   算术与 models/mx/mx_gemv_ref.py / mx_mac_ref.py 逐位一致:ACC = Σ (P << 16) >>> min(T_max - T, 63),
//   行值 = ACC × 2^(T_max - e2off),e2off 在 mx_post 里减。T_max >= T 由行内取大保证;T_max < T 是控制错,
//   置 shift_neg(mx_fsm 记进 ierr)。累加器 ACC_W 位:只编 MXINT8 / MXFP4 时 48 位(|ACC| < 2^44,formal Mx.lean mxAcc_fits_48);
//   编进 NVFP4 时 64 位(|P| < 2^34,左移 16 位后 256 块之和 < 2^58;48 位放不下,MxNv.lean)。
//   阵列的每一行(组里的每个 token)激活、T、T_max 各不相同,所以移位和累加每行一份;
//   权重拍(含 MXFP6 的变速箱)、拍的位置、NVFP4 的块缩放和流水的有效位所有行共用。第 r 行的端口在 [宽·r +: 宽]。
//
//   数据拍的摆法:MXFP4 / NVFP4 一拍 64 个元素 = 两块(块号 2·dj、2·dj+1,dj = 数据拍号);MXINT8 一拍 32 个 = 一块(块号 dj)。
//   MXFP6 E2M3(编进时):6 位元素不整除 256,4 块(128 个元素 = 768 位)放 3 个数据拍,元素 j 在这 3 拍拼成的 768 位的 [6j+5:6j]。
//     入口的变速箱(第 1 节)收第 0 拍不出、收第 1 拍出前 64 个元素({第 1 拍低 128 位, 第 0 拍})、收第 2 拍出后 64 个
//     ({第 2 拍, 第 1 拍高 128 位}),每个都是 384 位、两块,之后和 MXFP4 一样走(点积拍号 e 递增,块号 2e、2e+1,激活缓存行 e)。
//     3 个 DRAM 拍出 2 个点积拍,点积一拍吃一个,所以不会堵;K 必须是 128 的倍数(mx_fsm 起跑检查)。顺序和双射:formal MxF6.lean。
//   tbuf 的一格就是一块:OCP MX 的地址 {行号奇偶, 块号 / 32}、格号 = 块号 % 32;NVFP4 一个缩放拍只管 16 块,
//   地址 {行号奇偶, 块号 / 16}、格号 = 块号 % 16。NVFP4 的 {d, sm} 在 nbuf 的同一地址、同一格号(所有行共用),随数据拍送给 mx_core_dot(nv_sc)。
//   流水(拍号从收下数据拍那拍算 0;DL = mx_core_dot 的延迟,5,编进 NVFP4 时 6):
//     0     给激活缓存读地址(MXFP4 / NVFP4:行 dj;MXINT8:行 dj/2,dj 的奇偶选半行;MXFP6:行 e,只在出点积拍的那两拍)
//     1     d1:寄存权重拍与位置;激活缓存的数据出来;按块号读 tbuf 得每行两块的 T(t0c / t1c);进 mx_core_dot
//     DL    旁带(first / last / T,与点积同延 DL 拍)的第 DL-2 级:提前一拍取 T_max(tm_use),算移位量 sh0 / sh1,夹到 [0, 63]
//     DL+1  移位级:点积 P0 / P1 出来,左移 16 位再右移 sh;行末拍在这一拍弹出 tmax FIFO
//     DL+2  累加级:行的第一拍从 0 加起
//     DL+3  行末拍:row_vld = 1,row_acc / row_tmax / row_nan 是这一行的结果
//   取 T_max 提前一拍:这一拍移位级若正好是某行的末拍,它会弹出 FIFO,下一拍的拍属于下一行 → 用 FIFO 里的下一项。
//   下一项此时一定已经写进去了:行的 T_max 在最后一个缩放拍之后 3 拍入队,而该行第一个数据拍到这一级至少还要 DL 拍
//   (formal MxFlow.lean mxt_entry_ready;DL = 6 的版本在 MxNv.lean)。
//   没有反压:入口(mx_dma_rd)按输出 FIFO 的信用收拍。
//
//   文件结构:1. 进点积的拍(MXFP6 的变速箱)  2. d1:寄存、取激活与 T  3. 点积与旁带
//             4. 每行一份:移位量(提前一拍)、移位级、累加级  5. 行结果的有效位
//=================================================================
module mx_core_mac
#(
    parameter [15:0] WT_FMT_SET = 16'h1080,  // 编进来的权重格式:MXINT8 | MXFP4
    parameter        ROWS       = 1,             // 阵列行数
    parameter        NLANE      = 1,             // 读口一拍几个 256 位半拍(mx_shell 的 RD_DW / 256):1,或 2(两份乘加)
    parameter        LANE       = 0,             // NLANE = 2 时这一份是低半(0)还是高半(1);只用于 MXFP6 的点积拍号(见第 1 节)
    parameter        KMAX_LOG2  = 13,            // K 的上限 2^KMAX_LOG2(mx_shell 传下来)
    parameter        BW         = KMAX_LOG2 - 4, // 行内拍号的位数(派生)
    parameter        SAW        = KMAX_LOG2 - 5, // 块号的位数(派生)
    parameter        ABW        = KMAX_LOG2 - 6  // 激活缓存行号的位数(派生)
)
(
    input                                      clk,        // 算子时钟
    input                                      rst_n,      // 异步复位,低有效
    input  [`MX_FW(WT_FMT_SET)-1:0]            fmt,        // 格式旗标(mx_fmt.vh):[0] 是 MXINT8,NVFP4 / MXFP6 各一位(编进时才有)

    // ---- 数据拍(mx_fsm 给位置,数据是读响应)----
    input                                      dat_take,   // 收下一个数据拍
    input                                      dat_first,  // 是这一行的第一个数据拍
    input                                      row_end,    // 是这一行的最后一拍
    input                                      row_odd,    // 行号奇偶
    input  [BW-1:0]                            dat_idx,    // 数据拍号 dj
    input  [255:0]                             wt_beat,    // 数据拍:64 个 4 位码、32 个 int8,或 MXFP6 一组三拍中的一拍

    // ---- 激活缓存(mx_buf_act)----
    output [ABW-1:0]                           ab_raddr,   // 读的行号(数据拍那拍给)
    input  [ROWS*512-1:0]                      ab_rdata,   // 每行一整行 64 个 MXINT8(下一拍出来)

    // ---- 块指数(mx_core_scale)----
    output [`MX_SIW(WT_FMT_SET, KMAX_LOG2):0]  tb_raddr,   // tbuf / nbuf 读地址 {行号奇偶, 缩放拍号}
    input  [ROWS*288-1:0]                      tb_rdata,   // 每行 32 格的 T(一格一块,见 mx_core_scale)
    input  [16*18-1:0]                         nb_rdata,   // NVFP4:16 块的 {d1, d0, sm1, sm0}(所有行共用)
    input  [ROWS*`MX_QW(WT_FMT_SET)-1:0]       tm_head,    // 每行 tmax FIFO 队头
    input  [ROWS*`MX_QW(WT_FMT_SET)-1:0]       tm_next,    // 每行队头的下一项
    output                                     tm_pop,     // 一行的最后一个数据拍到了移位级:弹出

    // ---- 行结果(mx_post)----
    output reg                                 row_vld,    // 一拍:row_acc / row_tmax / row_nan 是一整行的结果
    output [ROWS*`MX_ACC_W(WT_FMT_SET)-1:0]    row_acc,    // 每行的定点累加值(有符号)
    output [ROWS*9-1:0]                        row_tmax,   // 每行的 T_max
    output                                     row_nan,    // 这一行有 NaN:NVFP4 的块缩放、E4M3 的元素(权重的性质,各行相同;没编进时恒 0)
    output [31:0]                              row_scale,  // FP8 按通道:这一行的 FP32 行缩放(各行相同;没编进时恒 0)
    output [ROWS*3-1:0]                        row_flg,    // E5M2 每行(每个 token)的 {+Inf, -Inf, Inf×0 的 NaN} 旗标;没编进时恒 0
    output reg                                 shift_neg   // 一拍:某一行的移位量为负(T_max < T,控制错)
);

localparam HAS_NV = `MX_HAS_NV(WT_FMT_SET);
localparam HAS_F6 = `MX_HAS_F6(WT_FMT_SET);
localparam FB_NV  = `MX_FB_NV(WT_FMT_SET);
localparam FB_F6  = `MX_FB_F6(WT_FMT_SET);
localparam HAS_F8 = `MX_HAS_F8(WT_FMT_SET);
localparam HAS_M8 = `MX_HAS_M8(WT_FMT_SET);
localparam FB_F8  = `MX_FB_F8(WT_FMT_SET);
localparam FB_M8  = `MX_FB_M8(WT_FMT_SET);
localparam HAS_M5 = `MX_HAS_M5(WT_FMT_SET);
localparam FB_M5  = `MX_FB_M5(WT_FMT_SET);
localparam WW     = `MX_WW(WT_FMT_SET);
localparam QW     = `MX_QW(WT_FMT_SET);
localparam PW     = `MX_PW(WT_FMT_SET);
localparam ACC_W  = `MX_ACC_W(WT_FMT_SET);
localparam DL     = `MX_DOT_LAT(WT_FMT_SET);  // 旁带与 mx_core_dot 同延迟
localparam NV_BIT = HAS_NV ? 9 : 0;           // tmax 队头里 NVFP4 的 NaN 旗标的位号(没编进时不用,取 0 免得越界)

localparam signed [ACC_W-1:0] ACC_ZERO = 0;    // 有符号的 0:放进条件表达式里不改变另一支 >>> 的有符号性

wire is_i8 = fmt[0];                 // 权重是 MXINT8
wire is_nv = HAS_NV & fmt[FB_NV];    // 权重是 NVFP4(没编进 NVFP4 时恒 0)
wire is_f6 = HAS_F6 & fmt[FB_F6];    // 权重是 MXFP6 E2M3(没编进 MXFP6 时恒 0)
wire is_f8 = HAS_F8 & fmt[FB_F8];    // 权重是 FP8 E4M3 按通道(没编进时恒 0)
wire is_m8 = HAS_M8 & fmt[FB_M8];    // 权重是 MXFP8 E4M3(没编进时恒 0)
wire is_m5 = HAS_M5 & fmt[FB_M5];    // 权重是 MXFP8 E5M2(没编进时恒 0)
wire is_b8 = is_i8 | is_f8 | is_m8 | is_m5;  // 元素一个字节、一拍一块:用激活缓存这一行的一半,只有块 0

//=== 1. 进点积的拍(MXFP6 的变速箱)=========================================
wire          in_v;      // 这一拍有一个点积拍进 d1
wire          in_first;  // 它是这一行的第一个点积拍
wire [SAW-1:0] in_blk;   // 它第一块的块号
wire [WW-1:0] in_w;      // 它的权重

generate
    if (HAS_F6)
    begin: g_gb
        reg  [1:0]   gb_ph;     // 下一个数据拍是一组三拍里的第几拍
        reg  [ABW-1:0] gb_e;    // 下一个点积拍号(= 激活缓存的行)
        reg          gb_first;  // 这一行还没出过点积拍
        reg  [255:0] gb_h0;     // 第 0 拍
        reg  [127:0] gb_h1;     // 第 1 拍的高 128 位
        wire [1:0]   ph   = dat_first ? 2'd0 : gb_ph;  // 这一拍是第几拍(行的第一个数据拍是一组的第 0 拍)
        wire         emit = dat_take & (ph != 2'd0);   // 第 1、2 拍各出一个点积拍

        always @(posedge clk or negedge rst_n)
            if (~rst_n)
            begin
                gb_ph    <= 2'd0;
                gb_e     <= {ABW{1'b0}};
                gb_first <= 1'b0;
            end
            else if (dat_take & is_f6)
            begin
                gb_ph    <= (ph == 2'd2) ? 2'd0 : ph + 2'd1;
                gb_e     <= dat_first ? {ABW{1'b0}} : emit ? gb_e + 1'b1 : gb_e;
                gb_first <= dat_first;
            end
        always @(posedge clk)
            if (dat_take & is_f6)
            begin
                if (ph == 2'd0) gb_h0 <= wt_beat;
                if (ph == 2'd1) gb_h1 <= wt_beat[255:128];
            end

        assign in_v     = is_f6 ? emit : dat_take;
        assign in_first = is_f6 ? gb_first : dat_first;
        //   NLANE = 2(读口 512 位):MXFP6 按 4 块一组(3 个 256 位拍)分给两份 —— 第 2q 组进低半、第 2q+1 组进高半
        //   (models/mx/mx_gemv_ref.py pack_weights dw=512),这一份自己数的点积拍号 gb_e 的第 1 位以上是组号 q,
        //   全局的点积拍号 = {q, LANE, gb_e[0]}(块号 2·它、激活缓存的行就是它)。NLANE = 1 时就是 gb_e。
        wire [ABW-1:0] gb_eg;
        if (NLANE == 2)
        begin: g_eg2
            assign gb_eg = {gb_e[ABW-2:1], LANE[0], gb_e[0]};
        end
        else
        begin: g_eg1
            assign gb_eg = gb_e;
        end
        assign in_blk   = is_f6 ? {gb_eg, 1'b0} : is_b8 ? dat_idx[SAW-1:0] : {dat_idx[ABW-1:0], 1'b0};
        assign in_w     = ~is_f6      ? {128'b0, wt_beat}
                        : (ph == 2'd1) ? {wt_beat[127:0], gb_h0}
                        :                {wt_beat, gb_h1};
        assign ab_raddr = is_f6 ? gb_eg : is_b8 ? dat_idx[SAW-1:1] : dat_idx[ABW-1:0];
    end
    else
    begin: g_nogb
        assign in_v     = dat_take;
        assign in_first = dat_first;
        assign in_blk   = is_b8 ? dat_idx[SAW-1:0] : {dat_idx[ABW-1:0], 1'b0};
        assign in_w     = wt_beat;
        assign ab_raddr = is_b8 ? dat_idx[SAW-1:1] : dat_idx[ABW-1:0];
    end
endgenerate

//=== 2. d1:寄存、取激活与 T =================================================
reg          d1_v;      // 点积拍有效
reg          d1_first;  // 行的第一个点积拍
reg          d1_last;   // 行的最后一拍
reg          d1_half;   // MXINT8:用激活缓存这一行的哪一半
reg          d1_p;      // 行号奇偶
reg [SAW-1:0] d1_blk;   // 这一拍第一块的块号
reg [WW-1:0] d1_w;      // 权重拍

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        d1_v     <= 0;
        d1_first <= 0;
        d1_last  <= 0;
        d1_half  <= 0;
        d1_p     <= 0;
        d1_blk   <= 0;
    end
    else
    begin
        d1_v     <= in_v;
        d1_first <= in_first;
        d1_last  <= row_end;
        d1_half  <= dat_idx[0];
        d1_p     <= row_odd;
        d1_blk   <= in_blk;
    end
always @(posedge clk)
    d1_w <= in_w;

// tbuf 的地址和格号(见文件头):OCP MX 一个缩放拍 32 块,NVFP4 16 块
wire [4:0] tl0;  // 第一块的格号
generate
    if (HAS_NV)
    begin: g_tb_nv
        assign tb_raddr = is_nv ? {d1_p, d1_blk[SAW-1:4]} : {d1_p, 1'b0, d1_blk[SAW-1:5]};
        assign tl0      = is_nv ? {1'b0, d1_blk[3:0]} : d1_blk[4:0];
    end
    else
    begin: g_tb_mx
        assign tb_raddr = {d1_p, d1_blk[SAW-1:5]};
        assign tl0      = d1_blk[4:0];
    end
endgenerate
wire [4:0] tl1 = tl0 + 5'd1;  // 第二块的格号(只有 MXFP4 / NVFP4 / MXFP6 用)

wire [ROWS*512-1:0] a_lanes;  // 每行进点积的 64 个激活
wire [ROWS*9-1:0]   t0c;      // 每行第一块的 T
wire [ROWS*9-1:0]   t1c;      // 每行第二块的 T

genvar gr;
generate
    for (gr = 0; gr < ROWS; gr = gr + 1)
    begin: lanes
        wire [511:0] ab = ab_rdata[512*gr +: 512];
        assign a_lanes[512*gr +: 512] = is_b8 ? {256'b0, d1_half ? ab[511:256] : ab[255:0]}  // MXINT8 / E4M3:半行 32 个
                                              : ab;                                          // 其余格式:整行 64 个
        assign t0c[9*gr +: 9] = tb_rdata[288*gr + 9*tl0 +: 9];
        assign t1c[9*gr +: 9] = tb_rdata[288*gr + 9*tl1 +: 9];
    end
endgenerate

// NVFP4:四个 16 lane 组的 {d, sm}(nbuf 一格 = {d1[17:14], d0[13:10], sm1[9:5], sm0[4:0]}),所有行共用
wire [4*9-1:0] nv_sc;
generate
    if (HAS_NV)
    begin: g_sc_nv
        wire [17:0] nb0 = nb_rdata[18*tl0[3:0] +: 18];  // 第一块的格
        wire [17:0] nb1 = nb_rdata[18*tl1[3:0] +: 18];  // 第二块的格
        assign nv_sc = {nb1[17:14], nb1[9:5], nb1[13:10], nb1[4:0], nb0[17:14], nb0[9:5], nb0[13:10], nb0[4:0]};
    end
    else
    begin: g_sc_mx
        assign nv_sc = {(4*9){1'b0}};
    end
endgenerate

//=== 3. 点积与旁带 ==========================================================
wire               dot_v;  // P0 / P1 有效
wire [ROWS*PW-1:0] P0;     // 每行第一块的点积
wire [ROWS*PW-1:0] P1;     // 每行第二块的点积(MXINT8 / E4M3 时恒 0)
wire               dot_nan;  // 块 0 里有 NaN 元素(FP8 元素,各行共用)
wire [ROWS-1:0]    dot_pinf; // E5M2:每行这一拍 +Inf / -Inf / Inf×0
wire [ROWS-1:0]    dot_ninf;
wire [ROWS-1:0]    dot_znan;

mx_core_dot #
(
    .WT_FMT_SET (WT_FMT_SET),
    .ROWS       (ROWS)
) u_core_dot
(
    .clk     (clk),
    .rst_n   (rst_n),
    .in_vld  (d1_v),
    .fmt     (fmt),
    .w       (d1_w),
    .a       (a_lanes),
    .nv_sc   (nv_sc),
    .out_vld (dot_v),
    .P0      (P0),
    .P1      (P1),
    .out_nan (dot_nan),
    .out_pinf(dot_pinf),
    .out_ninf(dot_ninf),
    .out_znan(dot_znan)
);

// 旁带:与 mx_core_dot 同延迟(DL 拍);有效位和行首 / 行末所有行共用,T 每行一份(在第 4 节)
reg [DL-1:0] sb_v;
reg [DL-1:0] sb_first;
reg [DL-1:0] sb_last;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        sb_v <= {DL{1'b0}};
    else
        sb_v <= {sb_v[DL-2:0], d1_v};
always @(posedge clk)
begin
    sb_first <= {sb_first[DL-2:0], d1_first};
    sb_last  <= {sb_last[DL-2:0], d1_last};
end
wire x_first = sb_first[DL-1];
wire x_last  = sb_last[DL-1];

assign tm_pop = dot_v & x_last;

// 移位级、累加级的有效位与行首 / 行末(共用)
reg sh_v;      // c0 / c1 有效
reg sh_first;  // 行的第一个数据拍
reg sh_last;   // 行的最后一拍

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        sh_v     <= 0;
        sh_first <= 0;
        sh_last  <= 0;
    end
    else
    begin
        sh_v     <= dot_v;
        sh_first <= x_first;
        sh_last  <= x_last;
    end

//=== 4. 每行一份:移位量(提前一拍,在旁带第 DL-2 级算)、移位级、累加级 ====
wire [ROWS-1:0] neg;  // 每行这一拍的移位量为负
wire [ROWS-1:0] nan;  // 每行的 NaN 旗标(各行相同)
wire [31:0]     rs_r0;  // 第 0 行队头里的 FP8 行缩放(各行相同;没编进 FP8 按通道时恒 0)

generate
    for (gr = 0; gr < ROWS; gr = gr + 1)
    begin: row
        // 这一行的 T 跟着点积走 DL 拍
        reg [8:0] sb_t0 [0:DL-1];
        reg [8:0] sb_t1 [0:DL-1];
        integer si;
        always @(posedge clk)
        begin
            sb_t0[0] <= t0c[9*gr +: 9];
            sb_t1[0] <= t1c[9*gr +: 9];
            for (si = 1; si < DL; si = si + 1)
            begin
                sb_t0[si] <= sb_t0[si-1];
                sb_t1[si] <= sb_t1[si-1];
            end
        end

        // 移位量
        wire [QW-1:0] tm_use = tm_pop ? tm_next[QW*gr +: QW] : tm_head[QW*gr +: QW];  // [8:0] T_max;NVFP4 另有 [9] NaN 旗标
        wire [9:0]    dd0 = {1'b0, tm_use[8:0]} - {1'b0, sb_t0[DL-2]};
        wire [9:0]    dd1 = {1'b0, tm_use[8:0]} - {1'b0, sb_t1[DL-2]};
        reg  [5:0]    sh0;       // 第一块的右移量
        reg  [5:0]    sh1;       // 第二块的右移量
        reg  [QW-1:0] pre_tmax;  // 这一拍用的 T_max(和 NaN 旗标)
        always @(posedge clk)
        begin
            sh0      <= dd0[9] ? 6'd0 : (dd0 > 10'd63) ? 6'd63 : dd0[5:0];
            sh1      <= dd1[9] ? 6'd0 : (dd1 > 10'd63) ? 6'd63 : dd1[5:0];
            pre_tmax <= tm_use;
        end
        assign neg[gr] = dd0[9] | (~is_b8 & dd1[9]);

        // 移位级
        wire signed [PW-1:0]    p0  = P0[PW*gr +: PW];
        wire signed [PW-1:0]    p1  = P1[PW*gr +: PW];
        //   累加器的预移位 G = 16;E5M2 是 11(mx_fmt.vh),只有块 0
        wire signed [ACC_W-1:0] p0x = {{(ACC_W-PW){p0[PW-1]}}, p0};
        wire signed [ACC_W-1:0] p0w = (HAS_M5 && is_m5) ? (p0x <<< 11) : (p0x <<< 16);
        wire signed [ACC_W-1:0] p1w = {{(ACC_W-PW){p1[PW-1]}}, p1} <<< 16;
        reg  signed [ACC_W-1:0] c0;       // 第一块对齐后的值
        reg  signed [ACC_W-1:0] c1;       // 第二块对齐后的值
        reg         [QW-1:0]    sh_tmax;  // 行的 T_max(和 NaN 旗标)
        always @(posedge clk)
        begin
            c0      <= p0w >>> sh0;
            c1      <= (is_b8 ? ACC_ZERO : (p1w >>> sh1));
            sh_tmax <= pre_tmax;
        end

        // 累加级
        reg  signed [ACC_W-1:0] acc;   // 行的定点累加值
        reg         [QW-1:0]    tmax;  // 行的 T_max(和 NaN 旗标)
        wire signed [ACC_W-1:0] accn = (sh_first ? ACC_ZERO : acc) + c0 + c1;
        always @(posedge clk or negedge rst_n)
            if (~rst_n)
            begin
                acc  <= ACC_ZERO;
                tmax <= {QW{1'b0}};
            end
            else if (sh_v)
            begin
                acc  <= accn;
                tmax <= sh_tmax;
            end
        assign row_acc[ACC_W*gr +: ACC_W] = acc;

        // E5M2 的 ±Inf 旗标:跟着点积走到移位级(和 c0 同拍),在累加级并进本行(每行一份)
        if (HAS_M5)
        begin: g_flg
            reg [2:0] sh_f;   // 移位级这一拍的 {+Inf, -Inf, Inf×0}
            reg [2:0] rf;     // 本行到目前为止
            always @(posedge clk)
                sh_f <= {dot_pinf[gr], dot_ninf[gr], dot_znan[gr]};
            always @(posedge clk or negedge rst_n)
                if (~rst_n)
                    rf <= 3'b000;
                else if (sh_v)
                    rf <= ({3{~sh_first}} & rf) | sh_f;
            assign row_flg[3*gr +: 3] = rf;
        end
        else
        begin: g_noflg
            assign row_flg[3*gr +: 3] = 3'b000;
        end
        assign row_tmax[9*gr +: 9]        = tmax[8:0];
        assign nan[gr]                    = HAS_NV & tmax[NV_BIT];  // NVFP4 的 NaN 块缩放旗标在 [9](mx_fmt.vh 的 MX_QW)
        if (gr == 0)
        begin: g_r0
            if (HAS_F8)
            begin: f8
                assign rs_r0 = tmax[QW-1 -: 32];
            end
            else
            begin: no_f8
                assign rs_r0 = 32'd0;
            end
        end
    end
endgenerate

// FP8 元素(E4M3 / E5M2)的 NaN 码(权重的性质,各行共用):跟着点积走到移位级(和 c0 同拍),在累加级并进本行
generate
    if (`MX_HAS_FP8E(WT_FMT_SET))
    begin: g_row_e4
        reg sh_nan;  // 移位级这一拍的块有 NaN 元素
        reg row_en;  // 本行到目前为止有 NaN 元素
        always @(posedge clk)
            sh_nan <= dot_nan;
        always @(posedge clk or negedge rst_n)
            if (~rst_n)
                row_en <= 1'b0;
            else if (sh_v)
                row_en <= (~sh_first & row_en) | sh_nan;
        assign row_nan = nan[0] | row_en;
    end
    else
    begin: g_row
        assign row_nan = nan[0];
    end
endgenerate

// FP8 按通道的行缩放:队头的最高 32 位(各行相同,第 0 行在第 4 节里把它接到 rs_r0)
assign row_scale = rs_r0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        shift_neg <= 1'b0;
    else
        shift_neg <= sb_v[DL-2] & (|neg);

//=== 5. 行结果的有效位 ======================================================
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        row_vld <= 1'b0;
    else
        row_vld <= sh_v & sh_last;

endmodule
