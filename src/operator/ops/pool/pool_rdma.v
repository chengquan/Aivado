`include "POOL_defines.vh"

//=================================================================
// pool_rdma —— 读命令发生器:按 tile 的顺序把整幅输入特征图的读 burst 命令逐个发给 mcif。
//               只发命令,不碰读数据(读数据由 pool_1d_dat2buf 接,它按同样的顺序自己再数一遍)。
//
//   谁例化它:pool_top(实例 u_rdma)。本模块不例化别的模块。
//
//   接口:pool2mcif_rd_req_vld / rdy / pd,pd = {cmd_len[`POOL_log2AXI_BURST_LEN], cmd_address[32]},cmd_len = 拍数−1。
//     vld = pool_rdma_working:start 的下一拍起一直为 1,最后一个命令握手后落下。
//     pd 是组合给出的;每次握手发出一个命令并推进计数器。
//
//   顺序(由内到外的计数器):
//     w_burst_cnt  当前行的第几个 burst(一行的列数超过 16 时分成多个)
//     h_ky_cnt     高度 tile 内的第几行(0..in_height_now−1)
//     split_w_cnt  第几个宽度 tile        split_h_cnt  第几个高度 tile        ch_cnt  第几个通道组
//     in_width_now / in_height_now = 当前 tile 的输入列数 / 行数(按 tile 序号在 first / middle / last 里三选一)。
//
//   地址:cmd_address = base + ch_cnt·surface_stride + (h_bias + h_ky_cnt)·line_stride + w_bias·PIXEL_DATA_BYTES
//     h_bias = 当前高度 tile 在整幅图里的起始行;w_bias = 当前宽度 tile 的起始列 + w_burst_cnt×16。
//     相邻 tile 重叠 overlap_y 行 / overlap_x 列,起始位置用组合乘法现算。
//     ch_cnt_bias、h_ky_cnt_bias 是随计数器累加出来的 ch_cnt·surface_stride、h_ky_cnt·line_stride。
//   长度:一行的最后一个 burst 是 in_width_now[3:0]−1,其余是 15。
//
//   参数:PIXEL_DATA_BYTES = 一个像素的字节数(= TOUT,每通道 8 位)。
//=================================================================
module pool_rdma
#(
    parameter TOUT             = `POOL_Tout,                       // 每拍并行通道数(= 一个像素的字节数),由 pool_top 逐级传下
    parameter LOG2_TOUT        = `POOL_log2Tout,                   // log2(TOUT),定通道组计数的位宽
    parameter PIXEL_DATA_BYTES = ((TOUT * `POOL_MAX_DAT_DW) >> 3)  // 一个像素的字节数 = TOUT(每通道 8 位),算地址用
)
(
    input                                 clk,                           // 时钟
    input                                 rst_n,                         // 复位,低有效

    // from CSR
    input                                 start,                         // pool_start 脉冲(宽 1 拍),置起本级的 working
    input  [31:0]                         feature_in_base_addr,          // 输入特征图基地址(字节),CSR reg 3
    input  [31:0]                         feature_in_surface_stride_in,  // 输入相邻通道组的地址跨度(字节),CSR reg 4
    input  [31:0]                         feature_in_line_stride_in,     // 输入相邻行的地址跨度(字节),CSR reg 5
    input  [`POOL_log2_CH-LOG2_TOUT-1:0]    CH_in_div_Tout,                // ceil(ch_in/Tout)

    input  [`POOL_log2_W-1:0]               split_w_num,                   // 宽度方向 tile 数,CSR reg 12
    input  [`POOL_log2_W-1:0]               first_width_in,                // 第一个宽度 tile 的输入列数,CSR reg 13
    input  [`POOL_log2_W-1:0]               middle_width_in,               // 中间宽度 tile 的输入列数,CSR reg 14
    input  [`POOL_log2_W-1:0]               last_width_in,                 // 最后一个宽度 tile 的输入列数,CSR reg 15

    input  [`POOL_log2_H-1:0]               split_h_num,                   // 高度方向 tile 数,CSR reg 31;须等于 h_out
    input  [`POOL_log2_H-1:0]               first_height_in,               // 第一个高度 tile 的输入行数,CSR reg 32
    input  [`POOL_log2_H-1:0]               middle_height_in,              // 中间高度 tile 的输入行数,CSR reg 33
    input  [`POOL_log2_H-1:0]               last_height_in,                // 最后一个高度 tile 的输入行数,CSR reg 34

    input  [`POOL_log2_K-1:0]               overlap_x,                     // 相邻宽度 tile 重叠的输入列数,CSR reg 35
    input  [`POOL_log2_K-1:0]               overlap_y,                     // 相邻高度 tile 重叠的输入行数,CSR reg 36

    // rd CMD to MCIF
    output                                pool2mcif_rd_req_vld,          // = pool_rdma_working,start 下一拍起到最后一个命令握手
    input                                 pool2mcif_rd_req_rdy,          // MCIF 读请求:就绪
    output [`POOL_log2AXI_BURST_LEN+64-1:0] pool2mcif_rd_req_pd            // 读命令 {len = 拍数−1, 基址[31:0], 偏移[31:0]},组合给出(MCIF 发 基址 + 偏移)
);
reg [`POOL_log2_W-1:0] split_w_cnt;
reg [`POOL_log2_W-1:0] in_width_now;
always @(*)
begin
    case (split_w_cnt)
                0: in_width_now = first_width_in;
    split_w_num - 1: in_width_now = last_width_in;
          default: in_width_now = middle_width_in;
    endcase
end

reg  [`POOL_log2_W-1:0] w_burst_cnt;
wire                  w_burst_cnt_will_update_now = pool2mcif_rd_req_vld & pool2mcif_rd_req_rdy;
wire                  w_burst_cnt_is_max_now = (w_burst_cnt == ((in_width_now - 1) >> `POOL_log2AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
    begin
        w_burst_cnt <= 0;
    end
    else
        if (w_burst_cnt_will_update_now)
        begin
            if (w_burst_cnt_is_max_now)
            begin
                w_burst_cnt <= 0;
            end
            else
            begin
                w_burst_cnt <= w_burst_cnt + 1;
            end
        end
end

reg [`POOL_log2_H-1:0] split_h_cnt;
// ⚠ h_ky_cnt 只有 `POOL_log2_K = 4 位,和它比较的 in_height_now−1 是 12 位:一个高度 tile 超过 16 行时计数器永远数不到头。
//   ops/pool 各级的 h_ky_cnt 都是这个位宽。是否有配置会用到超过 16 行的 tile,未验证。
reg [`POOL_log2_K-1:0] h_ky_cnt;
reg [31:0]           h_ky_cnt_bias;
reg [`POOL_log2_H-1:0] in_height_now;
always @(*)
begin
    case (split_h_cnt)
                0: in_height_now = first_height_in;
    split_h_num - 1: in_height_now = last_height_in;
          default: in_height_now = middle_height_in;
    endcase
end


wire h_ky_cnt_will_update_now = w_burst_cnt_will_update_now & w_burst_cnt_is_max_now;
wire h_ky_cnt_is_max_now = (h_ky_cnt == in_height_now - 1);
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
    begin
        h_ky_cnt <= 0;
        h_ky_cnt_bias <= 0;
    end
    else
        if (h_ky_cnt_will_update_now)
        begin
            if (h_ky_cnt_is_max_now)
            begin
                h_ky_cnt <= 0;
                h_ky_cnt_bias <= 0;
            end
            else
            begin
                h_ky_cnt <= h_ky_cnt + 1;
                h_ky_cnt_bias <= h_ky_cnt_bias + feature_in_line_stride_in;
            end
        end
end

wire split_w_cnt_will_update_now = h_ky_cnt_will_update_now & h_ky_cnt_is_max_now;
wire split_w_cnt_is_max_now = (split_w_cnt == split_w_num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        split_w_cnt <= 'd0;
    else
        if (split_w_cnt_will_update_now)
        begin
            if (split_w_cnt_is_max_now)
                split_w_cnt <= 'd0;
            else
                split_w_cnt <= split_w_cnt + 'd1;
        end

wire split_h_cnt_will_update_now = split_w_cnt_will_update_now & split_w_cnt_is_max_now;
wire split_h_cnt_is_max_now = (split_h_cnt == (split_h_num - 1));
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
    begin
        split_h_cnt <= 0;
    end
    else
        if (split_h_cnt_will_update_now)
        begin
            if (split_h_cnt_is_max_now)
            begin
                split_h_cnt <= 0;
            end
            else
            begin
                split_h_cnt <= split_h_cnt + 1;
            end
        end
end

reg  [`POOL_log2_CH-LOG2_TOUT-1:0] ch_cnt;
reg  [31:0]                      ch_cnt_bias;
wire                             ch_cnt_will_update_now = split_h_cnt_will_update_now & split_h_cnt_is_max_now;
wire                             ch_cnt_is_max_now = (ch_cnt == CH_in_div_Tout - 1);
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
    begin
        ch_cnt <= 0;
        ch_cnt_bias <= 0;
    end
    else
        if (ch_cnt_will_update_now)
        begin
            if (ch_cnt_is_max_now)
            begin
                ch_cnt <= 0;
                ch_cnt_bias <= 0;
            end
            else
            begin
                ch_cnt <= ch_cnt + 1;
                ch_cnt_bias <= ch_cnt_bias + feature_in_surface_stride_in;
            end
        end
end

reg  pool_rdma_working;
wire done;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        pool_rdma_working <= 1'b0;
    else
        if (start)
            pool_rdma_working <= 1'b1;
        else
            if (done)
                pool_rdma_working <= 1'b0;

assign pool2mcif_rd_req_vld = pool_rdma_working;
assign done = ch_cnt_will_update_now & ch_cnt_is_max_now;

wire [`POOL_log2_W-1:0] w_bias = ((split_w_cnt == 0) ? 0 : ((split_w_cnt - 1) * (middle_width_in - overlap_x) + first_width_in - overlap_x)) + {w_burst_cnt, {`POOL_log2AXI_BURST_LEN{1'b0}}};
wire [`POOL_log2_H-1:0] h_bias = ((split_h_cnt == 0) ? 0 : ((split_h_cnt - 1) * (middle_height_in - overlap_y) + first_height_in - overlap_y));

// ⚠ in_width_now 是 16 的整数倍时,in_width_now[3:0]-1 靠减法回绕、再截成 4 位得到 15。数值是对的,
//   但只在 burst 最大拍数恰好是 2^`POOL_log2AXI_BURST_LEN 时成立。
wire [`POOL_log2AXI_BURST_LEN-1:0] cmd_len = w_burst_cnt_is_max_now ? (in_width_now[`POOL_log2AXI_BURST_LEN-1:0] - 1) : (`POOL_AXI_BURST_LEN - 1);
wire [31:0]                      cmd_ofs = ch_cnt_bias + (h_bias * feature_in_line_stride_in + h_ky_cnt_bias) + w_bias * PIXEL_DATA_BYTES;

// 与其它算子相同的读命令包 {len, 基址, 偏移}。
assign pool2mcif_rd_req_pd = {cmd_len, feature_in_base_addr, cmd_ofs};

endmodule
