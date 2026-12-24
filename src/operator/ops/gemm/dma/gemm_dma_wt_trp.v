`include "MATRIX_defines.vh"

//=================================================================
// gemm_dma_wt_trp —— TRP 模式的权重 loader:发权重读命令,把读回来的拍写进 WT BUF(一行 = 一个 key token 的 TOUT 个输入通道),
//   并上报写到了哪一行。
//   上级:gemm_dma_wt_top(实例 u_trp)。下级:common_misc_hs_fifo u_resp_skid(16 深,仅定义 TRP_WT_DRAIN 时)。
//   主要参数:TOUT(一行 = TOUT 个 FP16)、S_WT_BUF_LOG2BITS(WT BUF 容量,决定行号位宽)、AXI_BURST_LEN(一条命令的拍数)。
//   与 gemm_dma_wt_f2w 是同一种结构的两个模式(循环次序和写地址不同);源自 ops/conv/dma/convfp_dma_wt.v + convfp_wt2buf.v,基本是重写。
//
//   读命令(内 → 外):cmd_chin(输入通道组,0..k_groups-1,偏移 += wt_gstride)
//     → cmd_burst(burst 序号,0..(wt_rows-1)>>log2_AXI_BURST_LEN,偏移 += 一个满 burst 的字节数)。
//     每条命令恒读满 AXI_BURST_LEN 拍;wt_rows 不是整 burst 时最后一个 burst 多读:最后一个真 token 组里多读的拍写成 0,
//     整组都多读的 token 组不写(一批只占 ⌈wt_rows/TOUT⌉·k_pad 行,见第 4 段)。
//     rd_req_pkt = {拍数-1, wt_base, 偏移},MCIF 读 基址+偏移。
//   响应流的次序就是命令的次序:burst 序号(外)→ 输入通道组 → burst 内的 AXI_BURST_LEN 拍(一拍 = 一个 key token)。
//   写侧计数器(内 → 外),每收一拍最内层走一步:
//     tok(组内 token 号,0..TOUT-1)→ tok_grp(burst 内的 token 组,0..AXI_BURST_LEN/TOUT-1,行偏移 += k_pad)
//     → chin(输入通道组,行偏移 += TOUT)→ burst(burst 序号,行偏移 += AXI_BURST_LEN·k_groups)。
//     beat 另数 burst 内的拍,只用来判断是否超出 wt_rows。
//   写行号 = 四项之和 = (G·k_groups + chin)·TOUT + tok,G = 全局 token 组号:
//     每个(token 组, 输入通道组)占连续 TOUT 行(用到 k_pad = k_groups·TOUT)。
//
//   握手:
//     读命令  rd_req_vld = cmd_vld(start & mode 置位,最后一条命令被收下时清);cmd_last 是那一拍(组合),上层据此追加 bias 读。
//     读响应  只在 mode = 1 且不是 bias 那一拍时收(bias_resp_phase 那一拍归上层)。默认 rd_resp_rdy = mode & working,
//             收下即写;定义 TRP_WT_DRAIN 时先进 16 深 skid FIFO(rd_resp_rdy = FIFO 不满),working 时出队,done 晚一拍。
//     写口    收下(出队)的下一拍 wt_wr_en / wt_wr_addr / wt_wr_data 有效。
//     进度    一个 burst 序号的全部输入通道组写完时 wr_wt_addr_updt 打一拍,wr_wt_addr_dma = 刚写的那一行
//             (最后一个 burst 报最后一个真 token 组的末行)。
//     done    最后一个 burst 收完的那一拍(TRP_WT_DRAIN 时晚一拍);working 由 start & mode 置位、done 清。
//     busy    = cmd_vld | working。
//
//   宏(没有任何构建定义它们;都是 TRP 卡死时的备选修法,故意留着,见 docs/rtl-cleanup/2026-12-05-B2.md):
//     TRP_MODEHOLD   响应的 vld / rdy 不再与 mode 相与:mode 先于写侧收完被清掉时,尾部的拍仍能被收下
//                    (与 matrix_group.v 里同名宏的那一半配合)。
//     TRP_WT_DRAIN   响应先进 skid FIFO,见上。
//     TRP_OP_MUTEX   start & mode 那一拍把读命令的计数器清零(写侧计数器没有这一条,是有意还是遗漏未核实)。
//
//   文件结构:1. 读命令计数与命令包  2. 响应入口与 working  3. 写侧计数器  4. done、越界判断  5. BUF 写口与进度上报
//=================================================================
module gemm_dma_wt_trp
#(
    parameter TOUT                 = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_WT_BUF_LOG2BITS    = 16,                        // WT BUF 总容量 = 2^本值 bit,上层可设(默认 2^16)
    parameter LOG2_TOUT            = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW               = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_WIDTH      = (`s_MAX_WT_DW * TOUT),     // WT BUF 一行的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_DEPTH      = ((1 << S_WT_BUF_LOG2BITS) / S_WT_BRAM_WIDTH / `s_WT_BRAM_NUM),  // WT BUF 总行数 = 总位数 / 行宽(偶 / 奇两个 bank 各一半)
    parameter S_LOG2_WT_BRAM_DEPTH = $clog2(S_WT_BRAM_DEPTH),   // WT BUF 行地址位宽
    parameter AXI_BURST_LEN        = `AXI_BURST_LEN,            // 一条读命令的拍数(默认 128)
    parameter log2_AXI_BURST_LEN   = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch       = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel    = `log2_Matrix_pixel         // token 数 / head 数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                     clk,              // 时钟
    input                                     rst_n,            // 复位,低有效
    input                                     start,            // 批 的启动脉冲,一拍;与 mode 同为 1 才启动本 loader
    input                                     mode,             // 1 = TRP 模式(= abt_mode),本 loader 是当前的那一个
    output                                    busy,             // = cmd_vld | working:命令没发完或写侧没收完
    output                                    done,             // 最后一拍权重被收下的那一拍,一拍脉冲(TRP_WT_DRAIN 时晚 1 拍)

    // 形状与地址(CSR)
    input      [log2_Matrix_ch-1:0]           k_pad,             // 输入通道数(TOUT 的倍数),也是一个 token 组在 WT BUF 里占的行数
    input      [log2_Matrix_pixel-1:0]        wt_rows,       // key token 数(CSR n);最后一个 burst 里超出它的拍写 0、整组超出的不写
    input      [log2_Matrix_ch-LOG2_TOUT-1:0] k_groups,    // 输入通道组数 = ceil(k_pad / TOUT)
    input      [32-1:0]                       wt_base,     // 本 批 的权重基址(字节)
    input      [32-1:0]                       wt_gstride,   // 相邻输入通道组的地址步长(字节,CSR wt_gstride)

    // 读命令 → MCIF(经 gemm_dma_wt_top 选通)
    output                                    rd_req_vld,       // = cmd_vld
    input                                     rd_req_rdy,       // MCIF 读请求就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0] rd_req_pkt,       // {len = AXI_BURST_LEN-1, wt_base, 偏移}
    output                                    cmd_last,         // 最后一条权重命令被收下的那一拍(组合)

    // 读响应 ← MCIF
    input                                     bias_resp_phase,  // 1 = 上层在等 bias 那一拍,这一拍不归本 loader
    input                                     rd_resp_vld,      // MCIF 读响应有效
    output                                    rd_resp_rdy,      // 默认 = mode & working;TRP_MODEHOLD 时不与 mode;TRP_WT_DRAIN 时 working 换成 FIFO 不满
    input      [AXI_DW-1:0]                   rd_resp_pkt,      // 一拍:一个 key token 对一个输入通道组的 TOUT 个 FP16

    // → WT BUF
    output reg                                wt_wr_en,         // 写使能:每收下一拍,下一拍写一行
    output reg [S_LOG2_WT_BRAM_DEPTH-1:0]     wt_wr_addr,       // 写行号 = (token 组号·k_groups + chin)·TOUT + 组内 token 号
    output reg [AXI_DW-1:0]                   wt_wr_data,       // 一个 key token 的 TOUT 个输入通道权重(FP16);越界拍为 0
    output reg                                wr_wt_addr_updt,  // 一拍:一个 burst 序号的全部输入通道组已写完
    output reg [S_LOG2_WT_BRAM_DEPTH-1:0]     wr_wt_addr_dma    // = 这个 burst 最后写的那一行;其余拍为 0
);

wire go = start & mode;  // 本 loader 启动
// ⚠ wt_rows 是 log2_Matrix_pixel 位,这里用 log2_Matrix_ch 定宽;两个宏现在相等。
wire [log2_Matrix_ch-1:0]    wt_rows_minus1 = wt_rows - 1;
wire [log2_Matrix_pixel-1:0] bursts_minus1 = wt_rows_minus1 >> log2_AXI_BURST_LEN;  // burst 个数 - 1

//=== 1. 读命令计数与命令包:cmd_chin(内)→ cmd_burst(外) ====================
reg                         cmd_vld;
reg [log2_Matrix_ch-1:0]    cmd_chin;
reg [32-1:0]                cmd_chin_ofs;
reg [log2_Matrix_pixel-1:0] cmd_burst;
reg [32-1:0]                cmd_burst_ofs;

wire cmd_fire = rd_req_vld & rd_req_rdy & mode;  // 一条权重命令被收下
wire cmd_chin_last = (cmd_chin == k_groups - 1);
wire cmd_burst_last = (cmd_burst == bursts_minus1);
assign cmd_last = cmd_fire & cmd_chin_last & cmd_burst_last;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        cmd_chin      <= 0;
        cmd_chin_ofs  <= 0;
        cmd_burst     <= 0;
        cmd_burst_ofs <= 0;
    end
`ifdef TRP_OP_MUTEX
    else if (go)
    begin
        cmd_chin      <= 0;
        cmd_chin_ofs  <= 0;
        cmd_burst     <= 0;
        cmd_burst_ofs <= 0;
    end
`endif
    else if (cmd_fire)
    begin
        cmd_chin     <= cmd_chin_last ? 0 : cmd_chin + 1;
        cmd_chin_ofs <= cmd_chin_last ? 0 : cmd_chin_ofs + wt_gstride;
        if (cmd_chin_last)
        begin
            cmd_burst     <= cmd_burst_last ? 0 : cmd_burst + 1;
            cmd_burst_ofs <= cmd_burst_last ? 0 : cmd_burst_ofs + (AXI_BURST_LEN * AXI_DW / 8);
        end
    end

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        cmd_vld <= 1'b0;
    else if (go)
        cmd_vld <= 1'b1;
    else if (cmd_last)
        cmd_vld <= 1'b0;

wire [log2_AXI_BURST_LEN-1:0] cmd_len = AXI_BURST_LEN - 1;  // 恒读满一个 burst
assign rd_req_vld = cmd_vld;
assign rd_req_pkt = {cmd_len, wt_base, cmd_burst_ofs + cmd_chin_ofs};

//=== 2. 响应入口(可选 skid FIFO)与 working ==================================
reg               working;
wire              scat_rdy;     // 写侧能收:working,或 skid FIFO 不满
wire              resp_vld;     // 交给写侧的响应 vld
wire              consume;      // 写侧本拍处理一拍
wire [AXI_DW-1:0] consume_pkt;  // 那一拍的数据

`ifdef TRP_MODEHOLD
assign resp_vld    = rd_resp_vld & (mode | scat_rdy) & ~bias_resp_phase;
assign rd_resp_rdy = scat_rdy;
`else
assign resp_vld    = rd_resp_vld & mode & ~bias_resp_phase;
assign rd_resp_rdy = mode & scat_rdy;
`endif

`ifdef TRP_WT_DRAIN
// 不定义时 rd_resp_rdy = working:多读的尾巴拍若在 done 清掉 working 之后才到,会停在共享的读数据总线上。
//   定义时响应先进 skid FIFO,写侧在 working 时出队,done 按「处理完」算。
wire skid_out_vld;
common_misc_hs_fifo #(
    .DATA_WIDTH      (AXI_DW),
    .FIFO_DEPTH      (16),
    .log2_FIFO_DEPTH (4)
) u_resp_skid
(
    .clk          (clk),
    .rst_n        (rst_n),
    .data_in_vld  (resp_vld),
    .data_in      (rd_resp_pkt),
    .data_in_rdy  (scat_rdy),
    .data_out_vld (skid_out_vld),
    .data_out     (consume_pkt),
    .data_out_rdy (working)
);
assign consume = skid_out_vld & working;
`else
assign scat_rdy    = working;
assign consume     = resp_vld & scat_rdy;
assign consume_pkt = rd_resp_pkt;
`endif

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else if (go)
        working <= 1'b1;
    else if (done)
        working <= 1'b0;

assign busy = cmd_vld | working;

//=== 3. 写侧计数器:tok → tok_grp → chin → burst ==============================
reg [log2_AXI_BURST_LEN-1:0]           beat;
reg [LOG2_TOUT-1:0]                    tok;
reg [log2_AXI_BURST_LEN-LOG2_TOUT-1:0] tok_grp;
reg [32-1:0]                           tok_grp_ofs;
reg [log2_Matrix_ch-1:0]               chin;
reg [32-1:0]                           chin_ofs;
reg [log2_Matrix_pixel-1:0]            burst;
reg [32-1:0]                           burst_ofs;

wire beat_last = (beat == cmd_len);
wire tok_last = (tok == TOUT - 1);
wire tok_grp_last = (tok_grp == AXI_BURST_LEN / TOUT - 1);
wire chin_last = (chin == k_groups - 1);
wire burst_last = (burst == bursts_minus1);

wire tok_wrap = consume & tok_last;           // 一个 token 组收完
wire tok_grp_wrap = tok_wrap & tok_grp_last;  // 一个输入通道组的一个 burst 收完
wire chin_wrap = tok_grp_wrap & chin_last;    // 一个 burst 序号的全部输入通道组收完
wire burst_wrap = chin_wrap & burst_last;     // 全部收完

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        beat        <= 0;
        tok         <= 0;
        tok_grp     <= 0;
        tok_grp_ofs <= 0;
        chin        <= 0;
        chin_ofs    <= 0;
        burst       <= 0;
        burst_ofs   <= 0;
    end
    else if (consume)
    begin
        beat <= beat_last ? 0 : beat + 1;
        tok  <= tok_last ? 0 : tok + 1;
        if (tok_wrap)
        begin
            tok_grp     <= tok_grp_last ? 0 : tok_grp + 1;
            tok_grp_ofs <= tok_grp_last ? 0 : tok_grp_ofs + k_pad;
        end
        if (tok_grp_wrap)
        begin
            chin     <= chin_last ? 0 : chin + 1;
            chin_ofs <= chin_last ? 0 : chin_ofs + TOUT;
        end
        if (chin_wrap)
        begin
            burst     <= burst_last ? 0 : burst + 1;
            burst_ofs <= burst_last ? 0 : burst_ofs + AXI_BURST_LEN * k_groups;
        end
    end

//=== 4. done、越界判断 ======================================================
`ifdef TRP_WT_DRAIN
reg done_r;  // 按出队算,晚一拍:working 清零时 FIFO 已经取空
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        done_r <= 1'b0;
    else
        done_r <= burst_wrap;
assign done = done_r;
`else
assign done = burst_wrap;
`endif

wire        out_of_range = burst_last & (beat > wt_rows_minus1[log2_AXI_BURST_LEN-1:0]);  // 最后一个 burst 里超出 wt_rows 的拍
wire [31:0] wr_row = tok + tok_grp_ofs + chin_ofs + burst_ofs;
// 最后一个 burst 里整组都超出 wt_rows 的 token 组不写(改进清单 §23):
//   命令恒读满 AXI_BURST_LEN 拍;多读的那几组若也写成 0,一批要占 (AXI_BURST_LEN/TOUT)·k_pad 行。
//   WT BUF 不是环,行号超出深度就截掉高位、绕回去盖掉前面的真权重(n = 16、k = 1024 时整批输出全 0,
//   k > 64 的 abt 只要 n ≤ 128 也一样)。所以只写 ⌈n/TOUT⌉ 个 token 组,一批占 ⌈n/TOUT⌉·k_pad 行,和 aw 同一个式子;
//   最后一个真组里 n 之后的拍仍写 0(阵列整组算,补的列不能是旧数)。
wire [log2_AXI_BURST_LEN-LOG2_TOUT-1:0] last_tok_grp = wt_rows_minus1[log2_AXI_BURST_LEN-1:LOG2_TOUT];  // 最后一个 burst 里最后一个真 token 组
wire        grp_beyond = burst_last & (tok_grp > last_tok_grp);
// 进度:最后一个 burst 报最后一个真 token 组的末行(多读的组没写,报 wr_row 会让读侧以为写到了更后面)
wire [31:0] last_real_row = (TOUT - 1) + last_tok_grp * k_pad + chin_ofs + burst_ofs;

//=== 5. BUF 写口与进度上报 ==================================================
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wt_wr_en <= 1'b0;
    else
        wt_wr_en <= consume & ~grp_beyond;

always @(posedge clk)
begin
    wt_wr_addr <= wr_row;
    wt_wr_data <= out_of_range ? 0 : consume_pkt;
end

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_wt_addr_updt <= 0;
    else
        wr_wt_addr_updt <= chin_wrap;

always @(posedge clk)
    wr_wt_addr_dma <= ~chin_wrap ? 0 : burst_last ? last_real_row : wr_row;

endmodule
