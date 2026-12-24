`include "CONV_defines.vh"
`include "acc_dbg.vh"
//=================================================================
// conv_dma_dat_cmd —— 激活的读命令发生器。被 conv_dma_dat 例化。
//
//   四层计数器(内 → 外),每步发一条读命令:
//     tout_slice_cnt  一个 Tin 组里的第几个 Tout 片(最后一个 Tin 组只发 CHin_res_Tin_div_Tout_minus1+1 片,其余 TIN/TOUT 片)
//     chin            第几个 Tin 组(0..CHin_div_Tin-1)
//     w_burst_cnt     一行按 AXI_BURST_LEN 个像素切成的第几段
//     hin             行(0..Hin-1)
//   偏移地址 = tout_slice_cnt*surface_stride_in + chin*surface_stride_in*(TIN/TOUT)
//            + hin*line_stride_in + w_burst_cnt*AXI_BURST_LEN*PIXEL_DATA_BYTES
//     (四项各用一个 *_bias 寄存器累加出来,这里的 bias 是地址偏移,不是偏置项)。
//   命令长度(拍数-1):一行的最后一段 = Win 的低 log2_AXI_BURST_LEN 位减 1,其余段 = AXI_BURST_LEN-1。
//     Win 是 AXI_BURST_LEN 的整数倍时,这个减 1 靠位宽回绕得到 AXI_BURST_LEN-1。
//   rd_req_pkt = {len, dat_base_addr[32], 偏移[32]};rd_req_vld = working(start 置位,最后一条命令发出后清零)。
//
//   ⚠ 这套计数器必须和 conv_dma_dat2buf 里收数据的那一套逐层对应(层次、上限都一样),改一边要改另一边。
//   dbg3_* / dbg4_* 是 ILA 探针(`ACC_DBG_PROBE),不参与功能。
//=================================================================
module conv_dma_dat_cmd #
(
    parameter TOUT               = 8,                    // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT          = $clog2(TOUT),         // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter TIN                = 16,                   // 输入通道并行度(conv_top 传)
    parameter LOG2_TIN           = $clog2(TIN),          // log2(TIN);分组靠移位,TIN 须是 2 的幂
    parameter DAT_DW             = 8,                    // 激活位宽:INT8 档 8,FP 档 16
    parameter Tb                 = 1,                    // 并行份数,恒 1
    parameter log2_CH            = `log2_CH,             // 通道数 / 通道号的位宽
    parameter log2_H             = `log2_H,              // 高度 / 行号的位宽
    parameter log2_W             = `log2_W,              // 宽度 / 列号的位宽
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,  // 读写命令长度字段的位宽(128 拍 → 7)
    parameter AXI_BURST_LEN      = `AXI_BURST_LEN        // 一条读写命令最多几拍(128)
)
(
    input                                 clk,                           // 时钟
    input                                 rst_n,                         // 复位,低有效
    // from CSR
    input                                 start,                         // 启动脉冲,一拍
    input  [log2_W-1:0]                   Win,                           // 输入宽度,像素(CSR reg3)
    input  [log2_H-1:0]                   Hin,                           // 输入高度,像素(CSR reg4)
    input  [log2_CH-LOG2_TOUT-1:0]        CHin_res_Tin_div_Tout_minus1,  // 最后一个 Tin 组有几个 Tout 片,减 1
    input  [log2_CH-LOG2_TIN-1:0]         CHin_div_Tin,                  // 输入通道的 Tin 组数 = ceil(CHin / TIN)
    input  [31:0]                         dat_base_addr,                 // 输入特征图在 DRAM 的基址,字节(CSR reg10)
    input  [31:0]                         surface_stride_in,             // 输入面间距:相邻两组 TOUT 通道相隔几字节(CSR reg29)
    input  [31:0]                         line_stride_in,                // 输入行间距,字节(CSR reg30)

    // rd CMD to MCIF
    output                                rd_req_vld,                    // MCIF 读请求:有效
    input                                 rd_req_rdy,                    // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] rd_req_pkt                     // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}
);

localparam BASE_TIN_DIV_TOUT = TIN / TOUT;
// INT8 外部 DRAM 激活按 DAT_DW(8)×TOUT 紧密打包(=TOUT 字节/像素),与写回(conv_post_top 的 u_activation_wdma)写出一致。
// 原写死 `MAX_DAT_DW(16)(FP16 值)→ 2×TOUT 字节步长,仅当 Win>AXI_BURST_LEN(32) 触发 w_burst_cnt_bias 时暴露。
localparam PIXEL_DATA_BYTES = (DAT_DW * TOUT * Tb) >> 3;

wire [log2_CH-LOG2_TOUT:0] tout_slice_cnt_max;
reg  [log2_CH-LOG2_TOUT:0] tout_slice_cnt;
reg  [31:0]                tout_slice_cnt_bias;
wire                       tout_slice_cnt_will_update_now = rd_req_vld & rd_req_rdy;
wire                       tout_slice_cnt_is_max_now = (tout_slice_cnt == tout_slice_cnt_max);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        tout_slice_cnt <= 0;
        tout_slice_cnt_bias <= 0;
    end
    else
    begin
        if (tout_slice_cnt_will_update_now)
        begin
            if (tout_slice_cnt_is_max_now)
            begin
                tout_slice_cnt <= 0;
                tout_slice_cnt_bias <= 0;
            end
            else
            begin
                tout_slice_cnt <= tout_slice_cnt + 1;
                tout_slice_cnt_bias <= tout_slice_cnt_bias + surface_stride_in;
            end
        end
    end


reg  [log2_CH-1:0] chin;
reg  [31:0]        chin_bias;
wire               chin_will_update_now;
wire               chin_is_max_now;
assign chin_will_update_now = tout_slice_cnt_will_update_now & tout_slice_cnt_is_max_now;
assign chin_is_max_now = (chin == CHin_div_Tin - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        chin <= 0;
        chin_bias <= 0;
    end
    else
    begin
        if (chin_will_update_now)
        begin
            if (chin_is_max_now)
            begin
                chin <= 0;
                chin_bias <= 0;
            end
            else
            begin
                chin <= chin + 1;
                chin_bias <= chin_bias + surface_stride_in * BASE_TIN_DIV_TOUT;
            end
        end
    end

reg  [log2_W-log2_AXI_BURST_LEN-1:0] w_burst_cnt;
reg  [31:0]                          w_burst_cnt_bias;
wire                                 w_burst_cnt_will_update_now = chin_will_update_now & chin_is_max_now;
wire                                 w_burst_cnt_is_max_now = (w_burst_cnt == ((Win - 1) >> log2_AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        w_burst_cnt <= 0;
        w_burst_cnt_bias <= 0;
    end
    else
    begin
        if (w_burst_cnt_will_update_now)
        begin
            if (w_burst_cnt_is_max_now)
            begin
                w_burst_cnt <= 0;
                w_burst_cnt_bias <= 0;
            end
            else
            begin
                w_burst_cnt <= w_burst_cnt + 1;
                w_burst_cnt_bias <= w_burst_cnt_bias + AXI_BURST_LEN * PIXEL_DATA_BYTES;
            end
        end
    end


reg  [log2_H-1:0] hin;
reg  [31:0]       hin_bias;
wire              hin_will_update_now;
wire              hin_is_max_now;
assign hin_will_update_now = w_burst_cnt_will_update_now & w_burst_cnt_is_max_now;
assign hin_is_max_now = (hin == Hin - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        hin <= 0;
        hin_bias <= 0;
    end
    else
    begin
        if (hin_will_update_now)
        begin
            if (hin_is_max_now)
            begin
                hin <= 0;
                hin_bias <= 0;
            end
            else
            begin
                hin <= hin + 1;
                hin_bias <= hin_bias + line_stride_in;
            end
        end
    end

reg  working;
wire done;
assign done = hin_will_update_now & hin_is_max_now;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (done)
                working <= 1'b0;

assign tout_slice_cnt_max = chin_is_max_now ? CHin_res_Tin_div_Tout_minus1 : (BASE_TIN_DIV_TOUT - 1);

assign rd_req_vld = working;

wire [log2_AXI_BURST_LEN-1:0] Win_res_burstlen_minus_1 = Win[log2_AXI_BURST_LEN-1:0] - 1;
wire [log2_AXI_BURST_LEN-1:0] cmd_len = w_burst_cnt_is_max_now ? Win_res_burstlen_minus_1 : (AXI_BURST_LEN - 1);

wire [31:0] cmd_addr = (tout_slice_cnt_bias + chin_bias) + (hin_bias + w_burst_cnt_bias);
// ila3:逐级钉 bit23 注入点 —— dat_base_addr(=reg10 路由到 conv_dma_dat_cmd)+ cmd_addr(offset 累加器)
`ACC_DBG_PROBE wire [31:0] dbg3_datbase = dat_base_addr;
`ACC_DBG_PROBE wire [31:0] dbg3_cmdaddr = cmd_addr;
// ila4:累加器内部 —— 钉哪个计数器过迭代/边界读错(冻结态 cmd_addr 未复位=计数器卡大值)
`ACC_DBG_PROBE wire [log2_CH-LOG2_TOUT:0]       dbg4_tin        = tout_slice_cnt;
`ACC_DBG_PROBE wire [log2_CH-1:0]               dbg4_chin       = chin;
`ACC_DBG_PROBE wire [log2_H-1:0]                dbg4_hin        = hin;
`ACC_DBG_PROBE wire [log2_W-log2_AXI_BURST_LEN-1:0] dbg4_wburst = w_burst_cnt;
`ACC_DBG_PROBE wire [log2_CH-LOG2_TOUT:0]       dbg4_toutmax    = tout_slice_cnt_max;
`ACC_DBG_PROBE wire [log2_CH-LOG2_TIN-1:0]      dbg4_chindivtin = CHin_div_Tin;
`ACC_DBG_PROBE wire [log2_CH-LOG2_TOUT-1:0]     dbg4_chres      = CHin_res_Tin_div_Tout_minus1;
`ACC_DBG_PROBE wire                             dbg4_chinismax  = chin_is_max_now;
`ACC_DBG_PROBE wire                             dbg4_tinismax   = tout_slice_cnt_is_max_now;
`ACC_DBG_PROBE wire                             dbg4_hinismax   = hin_is_max_now;

assign rd_req_pkt = {cmd_len, dat_base_addr, cmd_addr};

endmodule
