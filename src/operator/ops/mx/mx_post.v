`include "MATRIX_defines.vh"
`include "mx_fmt.vh"

//=================================================================
// mx_post —— 行结果的后处理与写回:定点累加值转 FP16,16 个拼一拍,进输出 FIFO,一拍发一笔写。
//   上级:mx_shell(实例 u_post)。下级:fmt_acc_to_fp16 × ROWS(row[r].u_acc_to_fp16,共享格式库的定点 → FP16,AW = 行累加的位数,5 拍);
//     编进 NVFP4 时每行另有 fmt_out_scale(row[r].g_osc.u_out_scale,乘张量缩放,3 拍)。
//   主要参数:WT_FMT_SET(编进来的权重格式,见 mx_fmt.vh)、ROWS(阵列行数)、DW(数据宽,只支持 256)、
//     log2_AXI_BURST_LEN(写请求包里拍数字段的位宽,宏)。
//
//   转 FP16:行值 = row_acc × 2^e2,e2 = row_tmax - e2off;OCP MX 的 e2off = 254 + 6 + G(16) + F(元素真值 = qw × 2^-F:MXINT8 6、MXFP4 1、E2M3 3),
//     即 MXINT8 282、MXFP4 277、MXFP6 E2M3 279(编进时);NVFP4 的块缩放不带 127 的偏置,e2off = 127 + 6 + 9 + 1 + G = 159。
//     就近舍入、平局取偶,上溢 → ±Inf(与 models/mx/mx_gemv_ref.py 的 int_to_fp16 逐位一致)。
//     阵列每一行(组里的每个 token)一个转换器,同一拍进、同一拍出;每行拼自己的一拍。
//   NVFP4(编进时):转之前乘张量缩放 out_scale(FP32,CSR 的 mode 组;所有行同一个):|row_acc| 留最高 26 位、丢掉的位并进最低位,
//     乘 24 位有效数,再一次舍入到 FP16;行里有 NaN 块缩放、或缩放是 NaN / Inf 时出 NaN / ±Inf(fmt_out_scale 的文件头)。
//     NaN 块缩放是权重的性质,一组里各行相同(row_nan 一位)。与 models/mx/mx_mac_ref.py 的 row_output 逐位一致。
//     这一路多 4 拍(乘 3 拍、按特殊值改写 1 拍),其余格式在同一颗 bit 里也走这 4 拍(不乘),所以拍数只随掩码变、不随格式变。
//   组:token 按 ROWS 个一组,第 k 组是 token k·ROWS .. k·ROWS + gn - 1,gn = min(ROWS, nt - k·ROWS)。
//     mx_fsm / mx_dma_rd 用同样的分法:一组的激活读进来以后,整个权重流只读一遍。
//   输出布局:token t 的第 g 组输出(16 个,一拍)写到 out_base + t·out_tstride + g·out_gstride。
//   输出 FIFO 4 深,每项是一组 token 的同一拍输出(ROWS 拍拼在一起);credit_ok = FIFO 里不超过 2 项,
//     mx_dma_rd 只在 credit_ok 时收权重拍(流水里同时最多 1 项输出在路上,所以 FIFO 不会溢出;formal/AivadoFormal/MxFlow.lean)。
//   写回:FIFO 非空就发。一项按组内 token 0..gn-1 依次写,每拍输出两笔请求 —— 先命令 {1, 地址, nonposted, 拍数 - 1 = 0, 32'd0},
//     再数据 {0, 一拍};一项的 gn 拍都写完才弹出。没满的组(最后一组)多出的行不写。
//     整个调用的最后一笔是 nonposted,它的完成脉冲 wr_rsp_complete 就是 done(在 mx_fsm 里)。
//
//   文件结构:1. 转 FP16 与拼拍  2. 输出 FIFO  3. 写回请求
//=================================================================
module mx_post
#(
    parameter [15:0] WT_FMT_SET         = 16'h1080,            // 编进来的权重格式:MXINT8 | MXFP4
    parameter        ROWS               = 1,                   // 阵列行数
    parameter        DW                 = 256,                 // 数据宽(一拍 16 个 FP16),只支持 256
    parameter        log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN  // 写请求包里「拍数 - 1」字段的位宽(宏,7)
)
(
    input                                   clk,          // 算子时钟
    input                                   rst_n,        // 异步复位,低有效
    input                                   go,           // 一拍:本次调用开始(mx_fsm)

    // ---- 配置(mx_fsm 锁存)----
    input  [`MX_FW(WT_FMT_SET)-1:0]         fmt,          // 格式旗标(mx_fmt.vh);定 e2off
    input  [31:0]                           out_scale,    // NVFP4 的张量缩放(FP32 位型;没编进 NVFP4 时恒 0、不用)
    input  [31:0]                           out_base,     // 输出首地址
    input  [31:0]                           out_gstride,  // 输出组距
    input  [31:0]                           out_tstride,  // 输出 token 距
    input  [15:0]                           nt,           // token 数(>= 1)
    input  [15:0]                           out_beats,    // 一个 token 的输出拍数 N/16

    // ---- 行结果(mx_core_mac)----
    input                                   row_vld,      // 一拍:一行的结果
    input  [ROWS*`MX_ACC_W(WT_FMT_SET)-1:0] row_acc,      // 每行(组里每个 token)的定点累加值(有符号)
    input  [ROWS*9-1:0]                     row_tmax,     // 每行的 T_max
    input                                   row_nan,      // 这一行有 NaN:NVFP4 的块缩放、E4M3 的元素(各行相同)
    input  [31:0]                           row_scale,    // FP8 按通道:这一行的 FP32 行缩放(各行相同;没编进时恒 0、不用)
    input  [ROWS*3-1:0]                     row_flg,      // E5M2:每行的 {+Inf, -Inf, Inf×0 的 NaN}(没编进时恒 0)
    output                                  credit_ok,    // 输出 FIFO 里不超过 2 拍:可以收权重拍

    // ---- MCIF 写 ----
    output                                  wr_req_vld,   // 写请求有效(输出 FIFO 非空)
    input                                   wr_req_rdy,   // MCIF 收下
    output [2+log2_AXI_BURST_LEN+32+DW-1:0] wr_req_pkt    // 最高位 1 = 命令,0 = 数据(低 DW 位)
);

localparam L      = log2_AXI_BURST_LEN;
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
localparam HAS_SP = HAS_NV || HAS_F8 || HAS_M8 || HAS_M5;  // 有特殊结果(NaN / Inf)的格式编进来了:走 fmt_out_scale 和改写的一拍
localparam ACC_W  = `MX_ACC_W(WT_FMT_SET);

wire is_i8 = fmt[0];                 // 权重是 MXINT8
wire is_nv = HAS_NV & fmt[FB_NV];    // 权重是 NVFP4(没编进 NVFP4 时恒 0)
wire is_f6 = HAS_F6 & fmt[FB_F6];    // 权重是 MXFP6 E2M3(没编进 MXFP6 时恒 0)
wire is_f8 = HAS_F8 & fmt[FB_F8];    // 权重是 FP8 E4M3 按通道(没编进时恒 0)
wire is_m8 = HAS_M8 & fmt[FB_M8];    // 权重是 MXFP8 E4M3(没编进时恒 0)
wire is_m5 = HAS_M5 & fmt[FB_M5];    // 权重是 MXFP8 E5M2(没编进时恒 0)

//=== 1. 转 FP16 与拼拍 ======================================================
wire [8:0] e2off;  // 见文件头
generate
    if (HAS_F8 || HAS_M8 || HAS_M5)
    begin: g_e2_e4
        //   E4M3 的两种(F = 9;FP8 按通道 T = SA + 127,MXFP8 T = SA + SW):254 + 6 + 9 + 16 = 285;
        //   E5M2(F = 16,累加器预移位 G = 11):254 + 6 + 16 + 11 = 287
        assign e2off = is_nv ? 9'd159 : is_i8 ? 9'd282 : is_f6 ? 9'd279 : (is_f8 | is_m8) ? 9'd285 : is_m5 ? 9'd287 : 9'd277;
    end
    else if (HAS_F6)
    begin: g_e2_f6
        assign e2off = is_nv ? 9'd159 : is_i8 ? 9'd282 : is_f6 ? 9'd279 : 9'd277;
    end
    else
    begin: g_e2_mx
        assign e2off = is_nv ? 9'd159 : is_i8 ? 9'd282 : 9'd277;
    end
endgenerate

wire [ROWS-1:0]     cv_v;      // 每行一个 FP16 结果(各行同一拍)
wire [ROWS*256-1:0] pk_beats;  // 每行正在拼的一拍
reg  [3:0]          pk_cnt;    // 已经拼了几个
reg                 pk_push;   // 一拍:拼满 16 个,压进输出 FIFO

genvar gr;
generate
    for (gr = 0; gr < ROWS; gr = gr + 1)
    begin: row
        wire signed [11:0]      e2 = $signed({3'b0, row_tmax[9*gr +: 9]}) - $signed({3'b0, e2off});
        wire        [15:0]      cv_h;   // 这一行的 FP16 结果
        wire                    cvt_v;  // 转换器的结果(还没按特殊值改写)
        wire        [15:0]      cvt_h;
        wire                    o_v;    // 张量缩放之后有效
        wire signed [ACC_W-1:0] o_acc;  // 缩放后的累加值
        wire signed [11:0]      o_e2;   // 缩放后的指数
        wire        [1:0]       o_sp;   // 特殊结果 {是特殊值, 是 Inf(否则 NaN)}
        wire                    o_spn;  // 特殊结果是 -Inf
        wire        [2:0]       o_flg;  // 不乘缩放的格式(MXFP8)留下的行旗标 {nan, pinf, ninf}

        // NVFP4 的张量缩放、FP8 按通道的行缩放;MXFP8 不乘缩放,只让 NaN 元素的行旗标跟着走(都没编进时直通)
        if (HAS_SP)
        begin: g_osc
            fmt_out_scale u_out_scale
            (
                .clk     (clk),
                .rst_n   (rst_n),
                .in_vld  (row_vld),
                .use_osc (is_nv | is_f8),
                .acc     (row_acc[ACC_W*gr +: ACC_W]),
                .e2      (e2),
                .flg     ({row_nan | row_flg[3*gr], row_flg[3*gr+2], row_flg[3*gr+1]}),  // {nan, pinf, ninf}:NaN 来自 NVFP4 的块缩放、FP8 的元素和 E5M2 的 Inf×0
                .osc     (is_f8 ? row_scale : out_scale),
                .out_vld (o_v),
                .out_acc (o_acc),
                .out_e2  (o_e2),
                .out_sp  (o_sp),
                .out_spn (o_spn),
                .out_flg (o_flg)              // use_osc = 0 时原样带出(MXFP8 的 NaN 行)
            );
        end
        else
        begin: g_no_osc
            assign o_v   = row_vld;
            assign o_acc = row_acc[ACC_W*gr +: ACC_W];
            assign o_e2  = e2;
            assign o_sp  = 2'b00;
            assign o_spn = 1'b0;
            assign o_flg = 3'b000;
        end

        fmt_acc_to_fp16 #
        (
            .AW (ACC_W)
        ) u_acc_to_fp16
        (
            .clk     (clk),
            .rst_n   (rst_n),
            .in_vld  (o_v),
            .acc     (o_acc),
            .e2      (o_e2),
            .out_vld (cvt_v),
            .out_h   (cvt_h)
        );

        // NVFP4 / E4M3:特殊结果跟转换器走 5 拍,再用一拍改写成 NaN / ±Inf(和 common/fmt/fmt_row_acc.v 的最后一拍相同)
        //   不乘缩放的行(MXFP8)由 o_flg 的 nan 位给 NaN
        if (HAS_SP)
        begin: g_special
            reg [2:0]  sp_sr [0:4];  // {o_sp, o_spn}
            wire       f_nan = o_flg[2] | (o_flg[1] & o_flg[0]);  // 行旗标:NaN
            wire       f_inf = ~f_nan & (o_flg[1] | o_flg[0]);    // 行旗标:±Inf(o_flg[0] = -Inf)
            reg        sp_v;
            reg [15:0] sp_h;
            integer    k;
            always @(posedge clk)
            begin
                //   不乘缩放的行(MXFP8)按行旗标改写:NaN(nan,或 +Inf 和 -Inf 都有)优先,其次 ±Inf;乘缩放的行由 fmt_out_scale 给 o_sp
                sp_sr[0] <= {o_sp[1] | f_nan | f_inf, f_nan ? 1'b0 : (f_inf | o_sp[0]), f_inf ? o_flg[0] : o_spn};
                for (k = 1; k < 5; k = k + 1)
                    sp_sr[k] <= sp_sr[k-1];
                sp_h <= sp_sr[4][2] ? (sp_sr[4][1] ? (sp_sr[4][0] ? 16'hFC00 : 16'h7C00) : 16'h7E00) : cvt_h;
            end
            always @(posedge clk or negedge rst_n)
                if (~rst_n)
                    sp_v <= 1'b0;
                else
                    sp_v <= cvt_v;
            assign cv_v[gr] = sp_v;
            assign cv_h     = sp_h;
        end
        else
        begin: g_no_special
            assign cv_v[gr] = cvt_v;
            assign cv_h     = cvt_h;
        end

        reg [255:0] pk_beat;  // 这一行正在拼的一拍
        always @(posedge clk or negedge rst_n)
            if (~rst_n)
                pk_beat <= 256'b0;
            else if (cv_v[gr])
                pk_beat[16*pk_cnt +: 16] <= cv_h;
        assign pk_beats[256*gr +: 256] = pk_beat;
    end
endgenerate

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        pk_cnt  <= 4'd0;
        pk_push <= 1'b0;
    end
    else
    begin
        pk_push <= 1'b0;
        if (go)
            pk_cnt <= 4'd0;
        else if (cv_v[0])
        begin
            pk_cnt <= pk_cnt + 4'd1;
            if (pk_cnt == 4'd15)
                pk_push <= 1'b1;
        end
    end

//=== 2. 输出 FIFO(4 深,每项 ROWS 拍)======================================
reg  [ROWS*256-1:0] of_mem [0:3];
reg  [2:0]          of_wp;
reg  [2:0]          of_rp;
wire [2:0]          of_cnt = of_wp - of_rp;
wire                of_pop;

assign credit_ok = (of_cnt <= 3'd2);

always @(posedge clk)
    if (pk_push)
        of_mem[of_wp[1:0]] <= pk_beats;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        of_wp <= 0;
        of_rp <= 0;
    end
    else
    begin
        if (pk_push)
            of_wp <= of_wp + 3'd1;
        if (of_pop)
            of_rp <= of_rp + 3'd1;
    end

//=== 3. 写回请求 ============================================================
localparam W_CMD = 1'b0, W_DAT = 1'b1;
localparam RW    = (ROWS > 1) ? $clog2(ROWS) : 1;  // 组内行号位宽
reg          w_st;     // 下一笔发命令还是数据
reg [15:0]   w_g;      // 这一组 token 的第几拍输出
reg [RW-1:0] w_r;      // 组内第几个 token
reg [15:0]   w_t0;     // 这一组的第一个 token
reg [31:0]   w_addr;   // 这一拍的写地址
reg [31:0]   w_gaddr;  // 这一组第一个 token、第 w_g 拍的写地址
reg [31:0]   w_tbase;  // 这一组第一个 token 的输出首地址

wire                 of_ne   = (of_cnt != 3'd0);                          // FIFO 里有输出
wire [15:0]          w_left  = nt - w_t0;                                 // 从这一组起还剩几个 token
wire [15:0]          w_gn    = (w_left < ROWS) ? w_left : ROWS;           // 这一组的 token 数
wire                 w_rlast = ({{(16-RW){1'b0}}, w_r} == w_gn - 16'd1);  // 组内最后一个 token
wire                 w_glast = (w_g == out_beats - 16'd1);                // 这一组的最后一拍输出
wire                 w_last  = (w_left == w_gn) & w_glast & w_rlast;      // 整个调用的最后一拍:nonposted
wire [31:0]          w_tnext = w_tbase + out_tstride * ROWS;              // 下一组的输出首地址
wire [2+L+32+DW-1:0] w_cmd   = {1'b1, {(DW-32){1'b0}}, w_addr, w_last, {L{1'b0}}, 32'd0};
wire [2+L+32+DW-1:0] w_dat   = {1'b0, {(L+33){1'b0}}, of_mem[of_rp[1:0]][256*w_r +: 256]};
wire                 w_hs    = wr_req_vld & wr_req_rdy;

assign wr_req_vld = of_ne;
assign wr_req_pkt = (w_st == W_CMD) ? w_cmd : w_dat;
assign of_pop     = w_hs & (w_st == W_DAT) & w_rlast;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        w_st    <= W_CMD;
        w_g     <= 0;
        w_r     <= 0;
        w_t0    <= 0;
        w_addr  <= 0;
        w_gaddr <= 0;
        w_tbase <= 0;
    end
    else if (go)
    begin
        w_st    <= W_CMD;
        w_g     <= 0;
        w_r     <= 0;
        w_t0    <= 0;
        w_addr  <= out_base;
        w_gaddr <= out_base;
        w_tbase <= out_base;
    end
    else if (w_hs)
    begin
        if (w_st == W_CMD)
            w_st <= W_DAT;
        else
        begin
            w_st <= W_CMD;
            if (~w_rlast)                 // 组内下一个 token,同一拍输出
            begin
                w_r    <= w_r + 1'b1;
                w_addr <= w_addr + out_tstride;
            end
            else if (~w_glast)            // 这一组的下一拍输出
            begin
                w_r     <= 0;
                w_g     <= w_g + 16'd1;
                w_gaddr <= w_gaddr + out_gstride;
                w_addr  <= w_gaddr + out_gstride;
            end
            else                          // 这一组写完:下一组
            begin
                w_r     <= 0;
                w_g     <= 16'd0;
                w_t0    <= w_t0 + ROWS;
                w_tbase <= w_tnext;
                w_gaddr <= w_tnext;
                w_addr  <= w_tnext;
            end
        end
    end

endmodule
