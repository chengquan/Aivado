`include "MATRIX_defines.vh"
`include "acc_dbg.vh"

//=================================================================
// gemm_dat2buf —— 激活读响应接收:MCIF 回来的每一拍先进 skid FIFO,再按与激活读命令(gemm_dma_dat_top 的 u_dma_dat)相同的循环顺序算出
//   DAT BUF 的写地址写进去,并把「已经装到第几行」报给 gemm_buf_dat_ack。
//   上级:gemm_dma_dat_top。下级:common_misc_hs_fifo u_resp_skid(256 深)、common_misc_vld_shift shift(1 拍)。
//   主要参数:TOUT(一拍 = 一行 = TOUT 个 FP16)、S_DAT_BUF_LOG2BITS(DAT BUF 容量,决定写地址位宽)、AXI_BURST_LEN(一个 burst 的拍数)。
//   对应 conv 的 ops/conv/dma/conv_dma_dat2buf.v;conv 那边 rd_resp_rdy = working、经 conv_dma_dat_line 行缓存拼行;这里一拍就是一行(S_TIN = TOUT),
//     直接写,另加了响应 skid FIFO。
//
//   循环(内 → 外):len_cnt(burst 内的拍)→ chin(通道组)→ w_burst_cnt(burst 序号)→ hin。
//   写地址 dma2buf_DAT_wr_addr = chin·act_per_wt·m + hin·m + w_burst_cnt·AXI_BURST_LEN + len_cnt
//     (用三个累加的偏移 chin_bias / hin_bias / w_burst_cnt_bias 实现,没有乘法器)。
//   握手:rd_resp_rdy = FIFO 不满(与 working 无关,响应随到随收);rd_fifo_pop = 响应握手成功那一拍。
//     FIFO 出队 = skid_out_vld & working;出队的下一拍 dma2buf_DAT_wr_en 有效(地址、数据同拍寄存)。
//   进度:每收完一个 hin 的全部拍,wr_dat_rows_updt 打一拍脉冲、wr_dat_rows = 已经装完的 A 行数 (hin+1)·m(比计数器晚 1 拍)。
//   dma_dat_done:最后一个 hin 的最后一拍出队那一拍(组合)为 1,下一拍 working 清零。
//
//   宏:TRP_OP_MUTEX  —— 定义时四个计数器及偏移在 start 那拍同步清零。
//       TRP_DAT_DRAIN —— 定义时 done 之后继续把 FIFO 里剩下的拍出队丢弃(不写 BUF),直到 FIFO 空。
//       ⚠ 它和 matrix_group.v 里的 TRP_DAT_IDLE_DRAIN 是两个不同的开关(名字相近,别混)。
//   ⚠ FIFO 深度 256 是写死的常数,没有跟 AXI_BURST_LEN 绑定。
//
//   文件结构:1. 四层计数器  2. BUF 写口与进度上报  3. done、调试探针与调试计数器  4. working / 排空 / 响应 skid FIFO
//=================================================================
module gemm_dat2buf
#(
    parameter TOUT                  = 16,                                           // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_DAT_BUF_LOG2BITS    = 20,                                              // DAT BUF 总容量 = 2^本值 bit,上层可设(默认 2^20)
    parameter LOG2_TOUT             = $clog2(TOUT),                                    // log2(TOUT),随 TOUT 算出
    parameter S_TIN                 = TOUT,                                            // 输入并行度,恒 = TOUT(matrix 没有独立的 Tin)
    parameter S_DAT_BRAM_DEPTH      = ((1 << S_DAT_BUF_LOG2BITS) / S_TIN / `MAX_DAT_DW / `s_DAT_BRAM_NUM),  // DAT BUF 行数 = 总位数 / 一行(S_TIN 个 FP16)(Tout16 时 4096)
    parameter S_LOG2_DAT_BRAM_DEPTH = $clog2(S_DAT_BRAM_DEPTH),                        // DAT BUF 块内行地址位宽
    parameter S_LOG2_DAT_BUF_DEPTH  = (S_LOG2_DAT_BRAM_DEPTH + `s_log2_DAT_BRAM_NUM),  // DAT BUF 行地址位宽 = 块内地址位宽 + 块号位宽(块数恒 1)
    parameter AXI_BURST_LEN         = `AXI_BURST_LEN,                                  // 一条读 / 写命令最多几拍(默认 128)
    parameter MAX_DAT_DW            = `MAX_DAT_DW,                                     // 一个数据元素的位宽(FP16 = 16)
    parameter Tb                    = `Tb,                                             // 数据宽的倍数,宏 Tb 恒为 1
    parameter log2_AXI_BURST_LEN    = `log2_AXI_BURST_LEN,                             // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch        = `log2_Matrix_ch,                                 // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel     = `log2_Matrix_pixel                               // token 数 / head 数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                     clk,                  // 时钟
    input                                     rst_n,                // 复位,低有效
    input                                     start,                // 启动脉冲,一拍

    // from CSR
    input      [log2_Matrix_pixel-1:0]        m,                  // W 维大小 = m(CSR m),激活 token 数
    input      [log2_Matrix_pixel-1:0]        act_per_wt,                  // H 维大小 = 一次 批 的 A head 数(CSR act_per_wt_minus1 + 1)
    input      [log2_Matrix_ch-LOG2_TOUT-1:0] k_groups,        // 输入通道组数 = ceil(k_pad / TOUT)
    // to CSR
    output                                    dma_dat_done,         // 激活收完:最后一拍出 skid FIFO 的那一拍,一拍脉冲(组合)

    // rd response from MCIF
    input                                     rd_resp_vld,          // MCIF 读响应(数据):有效
    output                                    rd_resp_rdy,          // = 激活 skid FIFO 不满(与 working 无关)
    input      [MAX_DAT_DW*TOUT*Tb-1:0]       rd_resp_pkt,          // 一拍读数据:一个 token 的一个通道组(TOUT 个 FP16)
    output                                    rd_fifo_pop,          // 每收下一拍给一拍,归还 MCIF 的读 credit

    // dat to BUF
    output reg                                dma2buf_DAT_wr_en,    // DAT BUF 写使能,一拍写一行;在 skid FIFO 出队的下一拍
    output reg [S_LOG2_DAT_BUF_DEPTH-1:0]     dma2buf_DAT_wr_addr,  // DAT BUF 写行号 = chin·act_per_wt·m + hin·m + win
    output reg [S_TIN*MAX_DAT_DW*Tb-1:0]      dma2buf_DAT_wr_data,  // 一个 token 的一个通道组:TOUT 个 FP16,原样来自读响应

    // row information to BUF
    output                                    wr_dat_rows_updt,     // 一拍:又一个 head 的数据全部写进了 DAT BUF
    output     [2*log2_Matrix_pixel-1:0]      wr_dat_rows           // 至今装完的 A 行数 = (head 号 + 1)·m,与 _updt 同拍有效
);
reg [log2_Matrix_pixel+log2_Matrix_pixel-1:0] Hin_x_Win;  // 一个输入通道组占的行数 = m·act_per_wt,打一拍
always @(posedge clk)
    Hin_x_Win <= m * act_per_wt;

//=== 1. 四层计数器:len_cnt → chin → w_burst_cnt → hin ====================
wire [log2_AXI_BURST_LEN-1:0] len_cur;
reg  [log2_AXI_BURST_LEN-1:0] len_cnt;
// 响应 skid FIFO(第 4 段的 u_resp_skid):读响应只要 FIFO 不满就收下,本模块在 working 时从 FIFO 取。
//   激活拍不会停在 MCIF 的共享读数据通道上挡住别人;dma_dat_done 按「处理完」算,working 清零时 FIFO 里没有剩拍。
//   FIFO 满时才对 MCIF 反压。
wire                          skid_out_vld;
wire [MAX_DAT_DW*TOUT*Tb-1:0] skid_out_pkt;
wire                          skid_in_rdy;
wire                          len_cnt_will_update_now = skid_out_vld & working;  // 从 skid FIFO 处理一拍(working 门控出队)
wire                          len_cnt_is_max_now = (len_cnt == len_cur);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        len_cnt <= 0;
`ifdef TRP_OP_MUTEX
else if (start)  // per-op reset: shared TRP/F2W data scatter, tiled TRP leaves dirty -> AV data load fails
    len_cnt <= 0;
`endif
else
    if (len_cnt_will_update_now)
    begin
        if (len_cnt_is_max_now)
            len_cnt <= 0;
        else
            len_cnt <= len_cnt + 1;
    end

reg  [log2_Matrix_ch-1:0] chin;
reg  [32-1:0]             chin_bias;
wire                      chin_will_update_now = len_cnt_will_update_now & len_cnt_is_max_now;
wire                      chin_is_max_now = (chin == k_groups - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        chin <= 0;
        chin_bias <= 0;
    end
`ifdef TRP_OP_MUTEX
else if (start)
begin
    chin <= 0;
    chin_bias <= 0;
end
`endif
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
            chin_bias <= chin_bias + Hin_x_Win;
        end
    end
end

reg  [log2_Matrix_pixel-log2_AXI_BURST_LEN-1:0] w_burst_cnt;
reg  [log2_Matrix_pixel-1:0] w_burst_cnt_bias;
wire                         w_burst_cnt_will_update_now = chin_will_update_now & chin_is_max_now;
wire                         w_burst_cnt_is_max_now = (w_burst_cnt == ((m - 1) >> log2_AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        w_burst_cnt <= 0;
        w_burst_cnt_bias <= 0;
    end
`ifdef TRP_OP_MUTEX
else if (start)
begin
    w_burst_cnt <= 0;
    w_burst_cnt_bias <= 0;
end
`endif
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
            w_burst_cnt_bias <= w_burst_cnt_bias + AXI_BURST_LEN;
        end
    end
end

reg  [log2_Matrix_pixel-1:0] hin;
reg  [32-1:0]                hin_bias;
wire                         hin_will_update_now = w_burst_cnt_will_update_now & w_burst_cnt_is_max_now;
wire                         hin_is_max_now = (hin == act_per_wt - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        hin <= 0;
        hin_bias <= 0;
    end
`ifdef TRP_OP_MUTEX
else if (start)
begin
    hin <= 0;
    hin_bias <= 0;
end
`endif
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
            hin_bias <= hin_bias + m;
        end
    end
end

assign len_cur = w_burst_cnt_is_max_now ? (m[log2_AXI_BURST_LEN-1:0] - 1) : (AXI_BURST_LEN - 1);


//=== 2. BUF 写口与进度上报 ==================================================
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dma2buf_DAT_wr_en <= 1'b0;
    else
        dma2buf_DAT_wr_en <= len_cnt_will_update_now;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dma2buf_DAT_wr_addr <= 0;
    else
        dma2buf_DAT_wr_addr <= (chin_bias + hin_bias) + (w_burst_cnt_bias + len_cnt);
//  即 chin·m·act_per_wt + hin·m + w_burst_cnt·AXI_BURST_LEN + len_cnt(各项用上面累加的 *_bias 代替乘法)

always @(posedge clk)
    dma2buf_DAT_wr_data <= skid_out_pkt;  // 与 len_cnt_will_update_now 同拍出队的那一拍


// hin_bias 就是 hin·m,装完这个 head 之后的行数 = hin_bias + m。
wire [2*log2_Matrix_pixel-1:0] rows_after_hin = hin_bias + m;
common_misc_vld_shift #
(
   .DATA_WIDTH (1 + 2 * log2_Matrix_pixel),
   .DEPTH      (1)
) u_vld_shift
(
   .clk      (clk),
   .rst_n    (rst_n),
   .data_in  ({hin_will_update_now, rows_after_hin}),
   .data_out ({wr_dat_rows_updt, wr_dat_rows})
);

//=== 3. done、调试探针与调试计数器 ==========================================
reg working;
assign dma_dat_done = hin_will_update_now & hin_is_max_now;
// 调试探针(只在定义 ACC_DBG 时引到 ILA):本模块的 working / done 与读响应握手,和 op 级的模式位对照着看。
`ACC_DBG_PROBE wire dbg_datbufWk   = working;
`ACC_DBG_PROBE wire dbg_datbufDone = dma_dat_done;
`ACC_DBG_PROBE wire dbg_datbufRvld = rd_resp_vld;
`ACC_DBG_PROBE wire dbg_datbufRrdy = rd_resp_rdy;
// 调试计数器:收到的拍、处理的拍、start、done 的次数,以及 chin / w_burst_cnt 停在哪 —— 区分多发命令、计数错和提前清零。
reg [15:0] dbg_rx_r, dbg_proc_r; reg [7:0] dbg_start_r, dbg_done_r;
always @(posedge clk or negedge rst_n) if (~rst_n) begin dbg_rx_r <= 0; dbg_proc_r <= 0; dbg_start_r <= 0; dbg_done_r <= 0; end
else begin
    if (rd_resp_vld & rd_resp_rdy) dbg_rx_r <= dbg_rx_r + 1;
    if (len_cnt_will_update_now) dbg_proc_r <= dbg_proc_r + 1;
    if (start)        dbg_start_r <= dbg_start_r + 1;
    if (dma_dat_done) dbg_done_r <= dbg_done_r + 1;
end
`ACC_DBG_PROBE wire [15:0] dbg_datbufRx     = dbg_rx_r;    // 进 FIFO 总拍
`ACC_DBG_PROBE wire [15:0] dbg_datbufProc   = dbg_proc_r;  // 处理总拍
`ACC_DBG_PROBE wire [7:0]  dbg_datbufStart  = dbg_start_r; // start 次数
`ACC_DBG_PROBE wire [7:0]  dbg_datbufDoneC  = dbg_done_r;  // done 次数
`ACC_DBG_PROBE wire [15:0] dbg_datbufChin   = chin;
`ACC_DBG_PROBE wire [15:0] dbg_datbufK      = w_burst_cnt;
`ACC_DBG_PROBE wire        dbg_datbufSkidOV = skid_out_vld;

//=== 4. working / 排空 / 响应 skid FIFO =====================================
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (dma_dat_done)
                working <= 1'b0;

`ifdef TRP_DAT_DRAIN
// A_SMAX-tail drain: dma_dat_done clears `working` when the DATA count maxes, but a preceding
//   TRP shares this data-DMA; if its residual makes hin_is_max assert while A_SMAX beats are still in
//   flight, working=0 stops the skid-FIFO drain -> FIFO saturates -> rready=0 -> RLAST orphaned on the
//   shared R bus -> axi_router3 (formerly: mixed PS/PL platform, removed 2026-12-09) drain-locks on slave A
//   -> the pending PS-DDR weight read is refused
//   forever -> deadlock. Fix: after done keep POPPING the FIFO until empty (dat_drain). Drained beats are
//   DISCARDED because the buffer write (dma2buf_DAT_wr_en=len_cnt_will_update_now, gated by `working`)
//   does NOT fire during drain, so data counters/addresses never over-advance. Off by default.
reg dat_drain;
always @(posedge clk or negedge rst_n)
    if (~rst_n)             dat_drain <= 1'b0;
    else if (dma_dat_done)  dat_drain <= 1'b1;
    else if (~skid_out_vld) dat_drain <= 1'b0;
wire dat_out_rdy = working | dat_drain;
`else
wire dat_out_rdy = working;
`endif
assign rd_resp_rdy = skid_in_rdy;   // FIFO 不满就收
assign rd_fifo_pop = rd_resp_vld & rd_resp_rdy;  // 拍进 FIFO 即还 mcif credit
common_misc_hs_fifo #(
    .DATA_WIDTH      (MAX_DAT_DW * TOUT * Tb),
    .FIFO_DEPTH      (256),
    .log2_FIFO_DEPTH (8)
) u_resp_skid
(
    .clk          (clk),
    .rst_n        (rst_n),
    .data_in_vld  (rd_resp_vld),
    .data_in      (rd_resp_pkt),
    .data_in_rdy  (skid_in_rdy),
    .data_out_vld (skid_out_vld),
    .data_out     (skid_out_pkt),
    .data_out_rdy (dat_out_rdy)  // = working;定义 TRP_DAT_DRAIN 时再或上 dat_drain(排空,不写 BUF)
);


endmodule
